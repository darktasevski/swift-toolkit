//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import AVFoundation
import Foundation
import ReadiumShared

/// Each call arrives on the main actor, synchronously, as the synthesizer sets the state it reports.
public protocol PublicationSpeechSynthesizerDelegate: AnyObject {
    /// Called when the synthesizer's state is updated.
    @MainActor
    func publicationSpeechSynthesizer(_ synthesizer: PublicationSpeechSynthesizer, stateDidChange state: PublicationSpeechSynthesizer.State)

    /// Called when an `error` occurs while speaking `utterance`.
    @MainActor
    func publicationSpeechSynthesizer(_ synthesizer: PublicationSpeechSynthesizer, utterance: PublicationSpeechSynthesizer.Utterance, didFailWithError error: PublicationSpeechSynthesizer.Error)
}

/// `PublicationSpeechSynthesizer` orchestrates the rendition of a `Publication` by iterating through its content,
/// splitting it into individual utterances using a `ContentTokenizer`, then using a `TTSEngine` to read them aloud.
@MainActor
public class PublicationSpeechSynthesizer: Loggable {
    public typealias EngineFactory = @MainActor () -> TTSEngine
    public typealias TokenizerFactory = (_ defaultLanguage: Language?) -> ContentTokenizer

    /// Returns whether the `publication` can be played with a `PublicationSpeechSynthesizer`.
    public static func canSpeak(publication: Publication) -> Bool {
        publication.content() != nil
    }

    public enum Error: Swift.Error {
        /// Underlying `TTSEngine` error.
        case engine(TTSError)
    }

    /// User configuration for the text-to-speech engine.
    public struct Configuration: Equatable {
        /// Language overriding the publication one.
        public var defaultLanguage: Language?

        /// Identifier for the voice used to speak the utterances.
        public var voiceIdentifier: String?

        public init(
            defaultLanguage: Language? = nil,
            voiceIdentifier: String? = nil
        ) {
            self.defaultLanguage = defaultLanguage
            self.voiceIdentifier = voiceIdentifier
        }
    }

    /// An utterance is an arbitrary text (e.g. sentence) extracted from the publication, that can be synthesized by
    /// the TTS engine.
    public struct Utterance: Equatable {
        /// Text to be spoken.
        public let text: String
        /// Locator to the utterance in the publication.
        public let locator: Locator
        /// Language of this utterance, if it dffers from the default publication language.
        public let language: Language?
    }

    /// Represents a state of the `PublicationSpeechSynthesizer`.
    public enum State: Equatable {
        /// The synthesizer is completely stopped and must be (re)started from a given locator.
        case stopped

        /// The synthesizer is paused at the given utterance.
        case paused(Utterance)

        /// The TTS engine is synthesizing the associated utterance.
        /// `range` will be regularly updated while the utterance is being played.
        case playing(Utterance, range: Locator?)

        var isPlaying: Bool {
            switch self {
            case .stopped, .paused:
                return false
            case .playing:
                return true
            }
        }
    }

    /// Current state of the `PublicationSpeechSynthesizer`.
    public private(set) var state: State = .stopped {
        didSet {
            if oldValue.isPlaying != state.isPlaying {
                audioSession.user(audioSessionUser, didChangePlaying: state.isPlaying)
            }

            delegate?.publicationSpeechSynthesizer(self, stateDidChange: state)
        }
    }

    /// Current configuration of the `PublicationSpeechSynthesizer`.
    ///
    /// Changes are not immediate, they will be applied for the next utterance.
    public var config: Configuration

    public weak var delegate: PublicationSpeechSynthesizerDelegate?

    private let publication: Publication
    private let audioSession: AudioSessionManaging
    private let engineFactory: EngineFactory
    private let tokenizerFactory: TokenizerFactory

    /// Creates a `PublicationSpeechSynthesizer` using the given `TTSEngine` factory.
    ///
    /// Returns null if the publication cannot be synthesized.
    ///
    /// - Parameters:
    ///   - publication: Publication which will be iterated through and synthesized.
    ///   - config: Initial TTS configuration.
    ///   - audioSessionConfig: Configuration of the audio session used to play
    ///     the utterances.
    ///   - audioSession: Audio session manager used to coordinate playback.
    ///   - engineFactory: Factory to create an instance of `TtsEngine`. Defaults to `AVTTSEngine`.
    ///   - tokenizerFactory: Factory to create a `ContentTokenizer` which will be used to
    ///     split each `ContentElement` item into smaller chunks. Splits by sentences by default.
    ///   - delegate: Optional delegate.
    public init?(
        publication: Publication,
        config: Configuration = Configuration(),
        audioSessionConfig: AudioSession.Configuration = .init(
            category: .playback,
            mode: .spokenAudio,
            routeSharingPolicy: .longFormAudio
        ),
        audioSession: AudioSessionManaging = AudioSession.shared,
        engineFactory: @escaping EngineFactory = { AVTTSEngine() },
        tokenizerFactory: @escaping TokenizerFactory = defaultTokenizerFactory,
        delegate: PublicationSpeechSynthesizerDelegate? = nil
    ) {
        guard Self.canSpeak(publication: publication) else {
            return nil
        }

        self.publication = publication
        self.config = config
        self.audioSession = audioSession
        audioSessionUser = AudioSessionUser(config: audioSessionConfig)
        self.engineFactory = engineFactory
        self.tokenizerFactory = tokenizerFactory
        self.delegate = delegate
    }

    /// Isolated, so the session ends before the synthesizer is freed.
    isolated deinit {
        audioSession.end(for: audioSessionUser)
    }

    /// The default content tokenizer will split the `Content.Element` items into individual sentences.
    public nonisolated static let defaultTokenizerFactory: TokenizerFactory = { defaultLanguage in
        makeTextContentTokenizer(
            defaultLanguage: defaultLanguage,
            contextSnippetLength: 50,
            textTokenizerFactory: { language in
                makeDefaultTextTokenizer(unit: .sentence, language: language)
            }
        )
    }

    private var currentTask: Task<Void, Never>?

    /// Set by `start(from:)` until an utterance plays, which may be one a later skip asked for.
    private var owesSessionStart = false

    private lazy var engine: TTSEngine = engineFactory()

    /// List of synthesizer voices supported by the TTS engine.
    public var availableVoices: [TTSVoice] {
        engine.availableVoices
    }

    /// Returns the first voice with the given `identifier` supported by the TTS `engine`.
    ///
    /// This can be used to restore the user selected voice after storing it in the user defaults.
    /// Asynchronous because finding a voice can wait on another process.
    public func voiceWithIdentifier(_ identifier: String) async -> TTSVoice? {
        if let voice = lastUsedVoice, voice.identifier == identifier {
            return voice
        }
        let voice = await engine.voiceWithIdentifier(identifier)
        lastUsedVoice = voice
        return voice
    }

    /// Cache for the last requested voice, for performance.
    private var lastUsedVoice: TTSVoice?

    /// (Re)starts the synthesizer from the given locator or the beginning of the publication.
    ///
    /// The audio session comes on once there is an utterance to speak, and before the engine speaks
    /// it: a start that finds none interrupts no other app's audio.
    public func start(from startLocator: Locator? = nil) {
        owesSessionStart = true

        currentTask?.cancel()
        publicationIterator = publication.content(from: startLocator)?.iterator()
        self.startLocator = startLocator
        pendingMoves.append(.step(.forward))
        replaceTask { await self.finishMovesAndPlay() }
    }

    /// Stops the synthesizer.
    ///
    /// Use `start()` to restart it.
    public func stop() {
        currentTask?.cancel()
        // Cleared before the delegate hears `.stopped`, so a delegate that restarts keeps its iterator.
        publicationIterator = nil
        state = .stopped
    }

    /// Interrupts a played utterance.
    ///
    /// Use `resume()` to restart the playback from the same utterance, or to finish the move to
    /// another one that this interrupted.
    public func pause() {
        currentTask?.cancel()
        if case let .playing(utterance, range: _) = state {
            state = .paused(utterance)
        }
    }

    /// Resumes an utterance interrupted with `pause()`, or the move to another one that it interrupted.
    public func resume() {
        guard case let .paused(utterance) = state else {
            return
        }
        if pendingMoves.isEmpty {
            replaceTask { await self.play(utterance) }
        } else {
            replaceTask { await self.finishMovesAndPlay() }
        }
    }

    /// Pauses or resumes the playback of the current utterance.
    public func pauseOrResume() {
        switch state {
        case .stopped: return
        case .playing: pause()
        case .paused: resume()
        }
    }

    /// Skips to the previous utterance.
    public func previous() {
        skip(.backward)
    }

    /// Skips to the next utterance.
    public func next() {
        skip(.forward)
    }

    /// Moves the cursor now when the utterance is already loaded, and otherwise adds a pending move,
    /// so each skip moves one utterance even when the next skip supersedes its playback.
    ///
    /// While the automatic advance loads, a skip counts from the utterance that ended, which `state`
    /// still names.
    private func skip(_ direction: Direction) {
        currentTask?.cancel()
        if pendingMoves.isEmpty, let utterance = utterances.next(direction) {
            // Reported before the task it replaces returns, which a voice lookup can hold up: a pause
            // meanwhile keeps the utterance the cursor is on.
            report(utterance)
            replaceTask { await self.play(utterance) }
        } else {
            if pendingMoves != [.advance] {
                pendingMoves.append(.step(direction))
            } else if direction == .forward {
                pendingMoves = [.step(.forward)]
            } else {
                // The advance may have moved the iterator already, so it is made, then taken back.
                pendingMoves += [.takeBackAdvance, .step(.backward)]
            }
            replaceTask { await self.finishMovesAndPlay() }
        }
    }

    /// Starts `work` once the playback task it replaces has returned, so one task at a time uses
    /// the content iterator and the engine. A task cancelled while it waits does nothing.
    private func replaceTask(_ work: @escaping @MainActor () async -> Void) {
        let replaced = currentTask
        replaced?.cancel()
        currentTask = Task {
            await replaced?.value
            guard !Task.isCancelled else {
                return
            }
            await work()
        }
    }

    /// `Content.Iterator` used to iterate through the `publication`.
    private var publicationIterator: ContentIterator? {
        didSet {
            utterances = CursorList()
            iteratorOverrun = nil
            pendingMoves = []
            startLocator = nil
        }
    }

    /// Utterances for the current publication `ContentElement` item.
    private var utterances: CursorList<Utterance> = CursorList()

    /// The side of the element in `utterances` that the iterator is on, after moving over elements
    /// with nothing to speak. `nil` when it is on that element.
    private var iteratorOverrun: Direction?

    /// Moves asked for and not made yet, oldest first. `state` keeps the utterance they leave, and
    /// a task that is superseded leaves them to the next one.
    private var pendingMoves: [Move] = []

    private enum Move: Equatable {
        /// A start or a skip.
        case step(Direction)
        /// The move to the next utterance once one was spoken to its end.
        case advance
        /// Returns to the utterance the advance left, if the advance found another one.
        case takeBackAdvance

        var direction: Direction {
            switch self {
            case let .step(direction): return direction
            case .advance: return .forward
            case .takeBackAdvance: return .backward
            }
        }
    }

    /// Where `start(from:)` asked to start, until the first utterances are loaded.
    private var startLocator: Locator?

    /// Makes the pending moves, then plays the utterance the last one leads to, or stops when it runs
    /// off the publication. A move that runs off leaves the cursor in place for the next one.
    private func finishMovesAndPlay() async {
        var landed: Utterance?
        while let move = pendingMoves.first {
            landed = await nextUtterance(move.direction)
            // A command that superseded this task owns the state now.
            guard !Task.isCancelled else {
                return
            }
            pendingMoves.removeFirst()
            if landed == nil, move == .advance, pendingMoves.first == .takeBackAdvance {
                pendingMoves.removeFirst()
            }
        }
        if let landed {
            await play(landed)
        } else {
            state = .stopped
        }
    }

    /// Reports `utterance` as the one playing, once, with the audio session on before that.
    private func report(_ utterance: Utterance) {
        if owesSessionStart {
            owesSessionStart = false
            audioSession.start(with: audioSessionUser, isPlaying: false)
        }
        if state != .playing(utterance, range: nil) {
            state = .playing(utterance, range: nil)
        }
    }

    /// Plays the given `utterance` with the TTS `engine`.
    private func play(_ utterance: Utterance) async {
        guard !Task.isCancelled else {
            return
        }
        report(utterance)

        let voiceOrLanguage = await voiceOrLanguage(for: utterance)
        // A command that superseded this task during the voice lookup owns the engine now.
        guard !Task.isCancelled else {
            return
        }

        let result = await engine.speak(
            TTSUtterance(
                text: utterance.text,
                delay: 0,
                voiceOrLanguage: voiceOrLanguage
            ),
            onSpeakRange: { [weak self] range in
                // A word boundary refines the utterance being played; one reported after a pause,
                // a stop or a skip reached the engine changes nothing.
                guard let self = self, case let .playing(playing, _) = self.state, playing == utterance else {
                    return
                }

                self.state = .playing(
                    utterance,
                    range: utterance.locator.copy(
                        text: { text in
                            guard
                                let highlight = text.highlight,
                                highlight.startIndex <= range.lowerBound, highlight.endIndex >= range.upperBound
                            else {
                                return
                            }
                            text = text[range]
                        }
                    )
                )
            }
        )

        guard !Task.isCancelled else {
            return
        }

        switch result {
        case .success:
            pendingMoves.append(.advance)
            await finishMovesAndPlay()
        case let .failure(error):
            state = .paused(utterance)
            delegate?.publicationSpeechSynthesizer(self, utterance: utterance, didFailWithError: .engine(error))
        }
    }

    /// Returns the user selected voice if it's compatible with the utterance language. Otherwise, falls back on
    /// the languages.
    private func voiceOrLanguage(for utterance: Utterance) async -> Either<TTSVoice, Language> {
        if
            let identifier = config.voiceIdentifier,
            let voice = await voiceWithIdentifier(identifier),
            utterance.language == nil || utterance.language?.removingRegion() == voice.language.removingRegion()
        {
            return .left(voice)
        } else {
            return .right(utterance.language
                ?? config.defaultLanguage
                ?? publication.metadata.language
                ?? Language.current)
        }
    }

    /// Gets the next utterance in the given `direction`, or null when reaching the beginning or the end.
    private func nextUtterance(_ direction: Direction) async -> Utterance? {
        guard let utterance = utterances.next(direction) else {
            if await loadNextUtterances(direction) {
                return await nextUtterance(direction)
            }
            return nil
        }
        return utterance
    }

    /// Loads the utterances for the next publication `ContentElement` item in the given `direction`.
    ///
    /// A task cancelled meanwhile still stores them, since the iterator has moved on to that item, and
    /// gets `false`: the move is the next task's to make.
    ///
    /// A load that finds only elements with nothing to speak keeps `utterances`, and the next one the
    /// other way passes over their element.
    private func loadNextUtterances(_ direction: Direction) async -> Bool {
        do {
            let iterator = publicationIterator
            var nextUtterances: [Utterance] = []
            while nextUtterances.isEmpty {
                guard
                    !Task.isCancelled,
                    let content = try await iterator?.next(direction),
                    // A start or a stop replaces the iterator.
                    iterator === publicationIterator
                else {
                    return false
                }

                let overrun = iteratorOverrun
                if overrun == nil, !utterances.isEmpty {
                    iteratorOverrun = direction
                }

                nextUtterances = try tokenize(content)
                    .flatMap { utterances(for: $0) }

                if !nextUtterances.isEmpty, let overrun, overrun != direction {
                    // Back on the element in `utterances`.
                    iteratorOverrun = nil
                    nextUtterances = []
                }
            }

            utterances = CursorList(
                list: nextUtterances,
                startIndex: {
                    switch direction {
                    case .forward: return Self.resumeIndex(from: startLocator, in: nextUtterances)
                    case .backward: return nextUtterances.count - 1
                    }
                }()
            )
            iteratorOverrun = nil
            startLocator = nil

            return !Task.isCancelled

        } catch {
            log(.error, error)
            return false
        }
    }

    /// Splits a publication `ContentElement` item into smaller chunks using the provided tokenizer.
    ///
    /// This is used to split a paragraph into sentences, for example.
    func tokenize(_ element: ContentElement) throws -> [ContentElement] {
        let tokenizer = tokenizerFactory(config.defaultLanguage ?? publication.metadata.language)
        return try tokenizer(element)
    }

    /// Splits a publication `ContentElement` item into the utterances to be spoken.
    private func utterances(for element: ContentElement) -> [Utterance] {
        func utterance(text: String, locator: Locator, language: Language? = nil) -> Utterance? {
            guard text.contains(where: { $0.isLetter || $0.isNumber }) else {
                return nil
            }

            return Utterance(
                text: text,
                locator: locator,
                language: language
                    // If the language is the same as the one declared globally in the publication,
                    // we omit it. This way, the app can customize the default language used in the
                    // configuration.
                    .takeIf { $0 != publication.metadata.language }
            )
        }

        switch element {
        case let element as TextContentElement:
            return element.segments
                .compactMap { segment in
                    utterance(text: segment.text, locator: segment.locator, language: segment.language)
                }

        case let element as TextualContentElement:
            guard let text = element.text.takeIf({ !$0.isEmpty }) else {
                return []
            }
            return Array(ofNotNil: utterance(text: text, locator: element.locator))

        default:
            return []
        }
    }

    // MARK: - Audio session

    private let audioSessionUser: AudioSessionUser

    private final class AudioSessionUser: ReadiumShared.AudioSessionUser {
        let audioConfiguration: AudioSession.Configuration

        init(config: AudioSession.Configuration) {
            audioConfiguration = config
        }

        func play() {}
    }
}

private enum Direction {
    case forward, backward
}

private extension CursorList {
    mutating func next(_ direction: Direction) -> Element? {
        switch direction {
        case .forward:
            return next()
        case .backward:
            return previous()
        }
    }
}

private extension ContentIterator {
    func next(_ direction: Direction) async throws -> ContentElement? {
        switch direction {
        case .forward:
            return try await next()
        case .backward:
            return try await previous()
        }
    }
}

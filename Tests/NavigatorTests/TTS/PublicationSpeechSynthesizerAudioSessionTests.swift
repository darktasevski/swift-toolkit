//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumNavigator
import ReadiumShared
import Testing

/// `start(from:)` starts the audio session once it has found an utterance, so the session is active by
/// the time that utterance reaches the engine, and stays off when there is none. It starts before the
/// synthesizer reports that it plays, since the session drops a report from anyone but its user.
@MainActor
struct PublicationSpeechSynthesizerAudioSessionTests {
    /// Each start turns the session on once, whichever utterances follow it.
    @Test func eachStartStartsTheAudioSessionBeforeItsFirstUtterance() async throws {
        let events = Events()
        let synthesizer = try makeSynthesizer(events: events)
        defer { synthesizer.stop() }

        synthesizer.start()
        try await waitUntil { events.all.count >= 3 }
        synthesizer.next()
        try await waitUntil { events.all.count >= 4 }
        synthesizer.pause()
        synthesizer.start()
        try await waitUntil { events.all.count >= 7 }

        #expect(events.all == ["session", "playing", "speak", "speak", "session", "playing", "speak"])
    }

    /// A skip replaces a start that has not found its utterance yet, and still speaks.
    @Test func aSkipThatReplacesAPendingStartStartsTheAudioSession() async throws {
        let events = Events()
        let synthesizer = try makeSynthesizer(events: events)
        defer { synthesizer.stop() }

        synthesizer.start()
        synthesizer.next()
        try await waitUntil { events.all.contains("speak") }

        #expect(events.all == ["session", "playing", "speak"])
    }

    /// A start that finds nothing to speak leaves the audio session off, so it interrupts no other
    /// app's audio.
    @Test func aStartWithNothingToSpeakStartsNoAudioSession() async throws {
        let audioSession = RecordingAudioSession()
        let delegate = StateRecordingDelegate()
        let synthesizer = try #require(PublicationSpeechSynthesizer(
            publication: makePublication(body: ""),
            audioSession: audioSession,
            engineFactory: { SilentTTSEngine() },
            delegate: delegate
        ))

        synthesizer.start()
        try await waitUntil { !delegate.states.isEmpty }

        #expect(delegate.states == [.stopped])
        #expect(audioSession.starts == 0)
    }

    /// The synthesizer ends its session from its deinit, before the release returns.
    @Test func releasingTheSynthesizerEndsTheAudioSession() throws {
        let audioSession = RecordingAudioSession()
        var synthesizer: PublicationSpeechSynthesizer? = try #require(PublicationSpeechSynthesizer(
            publication: makePublication(),
            audioSession: audioSession,
            engineFactory: { SilentTTSEngine() }
        ))
        weak var released = synthesizer

        synthesizer = nil

        #expect(released == nil, "the release freed the synthesizer")
        #expect(audioSession.ends == 1)
    }

    /// Started, then paused, then released: the paused utterance holds nothing past the release.
    @Test func releasingAPausedSynthesizerEndsTheAudioSession() async throws {
        let events = Events()
        let audioSession = RecordingAudioSession()
        var synthesizer: PublicationSpeechSynthesizer? = try #require(PublicationSpeechSynthesizer(
            publication: makePublication(),
            audioSession: audioSession,
            engineFactory: { SilentTTSEngine(events: events) }
        ))
        weak var released = synthesizer

        synthesizer?.start()
        try await waitUntil { events.all == ["speak"] }
        try #require(audioSession.starts == 1, "precondition: the start started the session")
        synthesizer?.pause()
        for _ in 0 ..< 20 {
            await Task.yield()
        }

        synthesizer = nil

        #expect(released == nil, "the release freed the synthesizer")
        #expect(audioSession.ends == 1)
    }
}

// MARK: - Helpers

/// The order in which the session and the engine are reached.
@MainActor
private final class Events {
    private(set) var all: [String] = []

    func record(_ event: String) {
        all.append(event)
    }
}

@MainActor
private func makeSynthesizer(events: Events) throws -> PublicationSpeechSynthesizer {
    try #require(PublicationSpeechSynthesizer(
        publication: makePublication(body: "<p>One sentence. Another follows it.</p>"),
        audioSession: RecordingAudioSession(events: events),
        engineFactory: { SilentTTSEngine(events: events) }
    ))
}

private func makePublication(body: String = "<p>One sentence.</p>") -> Publication {
    Publication(
        manifest: Manifest(
            metadata: Metadata(conformsTo: [.epub], title: "Synthesizer session", languages: ["en"]),
            readingOrder: [Link(href: "chapter.xhtml", mediaType: .xhtml)]
        ),
        container: SingleResourceContainer(
            resource: DataResource(string: "<html><body>\(body)</body></html>"),
            at: AnyURL(string: "chapter.xhtml")!
        ),
        servicesBuilder: PublicationServicesBuilder(content: DefaultContentService.makeFactory(
            resourceContentIteratorFactories: [HTMLResourceContentIterator.Factory()]
        ))
    )
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0 ..< 200 where !condition() {
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    try #require(condition())
}

@MainActor
private final class StateRecordingDelegate: PublicationSpeechSynthesizerDelegate {
    private(set) var states: [PublicationSpeechSynthesizer.State] = []

    func publicationSpeechSynthesizer(_: PublicationSpeechSynthesizer, stateDidChange state: PublicationSpeechSynthesizer.State) {
        states.append(state)
    }

    func publicationSpeechSynthesizer(_: PublicationSpeechSynthesizer, utterance _: PublicationSpeechSynthesizer.Utterance, didFailWithError _: PublicationSpeechSynthesizer.Error) {}
}

private final class RecordingAudioSession: AudioSessionManaging {
    private(set) var starts = 0
    private(set) var ends = 0
    private let events: Events?

    init(events: Events? = nil) {
        self.events = events
    }

    func start(with _: AudioSessionUser, isPlaying _: Bool) {
        starts += 1
        events?.record("session")
    }

    func end(for _: AudioSessionUser) {
        ends += 1
    }

    func user(_: AudioSessionUser, didChangePlaying isPlaying: Bool) {
        if isPlaying {
            events?.record("playing")
        }
    }
}

/// Speaks nothing; each utterance lasts until the synthesizer cancels it.
@MainActor
private final class SilentTTSEngine: TTSEngine {
    private let events: Events?

    init(events: Events? = nil) {
        self.events = events
    }

    var availableVoices: [TTSVoice] {
        []
    }

    func voiceWithIdentifier(_: String) -> TTSVoice? {
        nil
    }

    func speak(
        _: TTSUtterance,
        onSpeakRange _: @escaping (Range<String.Index>) -> Void
    ) async -> Result<Void, TTSError> {
        events?.record("speak")
        let (held, _) = AsyncStream<Never>.makeStream()
        for await _ in held {}
        return .success(())
    }
}

//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import AVFoundation
import Foundation
import ReadiumShared

/// Status of a played media resource.
public enum MediaPlaybackState: Hashable, Sendable {
    case paused
    case loading
    case playing
}

/// Holds metadata about a played media resource.
public struct MediaPlaybackInfo: Equatable, Sendable {
    /// Index of the current resource in the `readingOrder`.
    public let resourceIndex: Int

    /// Indicates whether the resource is currently playing or not.
    public let state: MediaPlaybackState

    /// Current playback position in the resource, in seconds.
    public let time: Double

    /// Duration in seconds of the resource, if known.
    public let duration: Double?

    /// Progress in the resource, from 0 to 1.
    public var progress: Double {
        guard let duration = duration else {
            return 0
        }
        return time / duration
    }

    public init(
        resourceIndex: Int = 0,
        state: MediaPlaybackState = .loading,
        time: Double = 0,
        duration: Double? = nil
    ) {
        self.resourceIndex = resourceIndex
        self.state = state
        self.time = time
        self.duration = duration
    }
}

@MainActor public protocol AudioNavigatorDelegate: NavigatorDelegate {
    /// Called when the playback updates.
    func navigator(_ navigator: AudioNavigator, playbackDidChange info: MediaPlaybackInfo)

    /// Called when the navigator finished playing the current resource.
    /// Returns whether the next resource should be played. Default is true.
    func navigator(_ navigator: AudioNavigator, shouldPlayNextResource info: MediaPlaybackInfo) -> Bool

    /// Asked at the moment playback would start, for every start: a `play()`, the restart after a
    /// seek or a jump made while playing, and the advance to the next resource. A refused start
    /// leaves the navigator paused where it was. Default is true.
    func navigatorShouldStartPlayback(_ navigator: AudioNavigator) -> Bool

    /// Called when the ranges of buffered media data change.
    /// Warning: They may be discontinuous.
    func navigator(_ navigator: AudioNavigator, loadedTimeRangesDidChange ranges: [Range<Double>])

    /// Called periodically with audio level data for visualization.
    /// - Parameters:
    ///   - navigator: The audio navigator.
    ///   - levels: Audio level data containing normalized levels (0.0 to 1.0).
    func navigator(_ navigator: AudioNavigator, didUpdateAudioLevels levels: AudioLevelData)

    /// Called when silence skip state changes (started/stopped skipping).
    func navigator(_ navigator: AudioNavigator, silenceSkipStateChanged isSkipping: Bool)

    /// Called after a silence gap was hard-skipped.
    func navigator(_ navigator: AudioNavigator, didSkipSilence duration: TimeInterval)

    /// Called with time saved delta during speed-up (per buffer).
    func navigator(_ navigator: AudioNavigator, didAccumulateTimeSaved delta: TimeInterval)
}

public extension AudioNavigatorDelegate {
    func navigator(_ navigator: AudioNavigator, playbackDidChange info: MediaPlaybackInfo) {}

    func navigator(_ navigator: AudioNavigator, shouldPlayNextResource info: MediaPlaybackInfo) -> Bool {
        true
    }

    func navigatorShouldStartPlayback(_ navigator: AudioNavigator) -> Bool {
        true
    }

    func navigator(_ navigator: AudioNavigator, loadedTimeRangesDidChange ranges: [Range<Double>]) {}

    func navigator(_ navigator: AudioNavigator, didUpdateAudioLevels levels: AudioLevelData) {}

    func navigator(_ navigator: AudioNavigator, silenceSkipStateChanged isSkipping: Bool) {}

    func navigator(_ navigator: AudioNavigator, didSkipSilence duration: TimeInterval) {}

    func navigator(_ navigator: AudioNavigator, didAccumulateTimeSaved delta: TimeInterval) {}
}

/// Navigator for audio-based publications such as:
///
/// * Readium Audiobook
/// * ZAB (Zipped Audio Book)
@MainActor
public final class AudioNavigator: Navigator, Configurable, AudioSessionUser, Loggable {
    public weak var delegate: AudioNavigatorDelegate?

    /// Factory for creating audio playback engines.
    public typealias EngineFactory = @MainActor () -> any AudioPlaybackEngine

    public struct Configuration {
        /// Initial set of setting preferences.
        public var preferences: AudioPreferences

        /// Provides default fallback values and ranges for the user settings.
        public var defaults: AudioDefaults

        /// Interval between two updates of the playback state.
        public var playbackRefreshInterval: TimeInterval

        /// Custom configuration for the audio session.
        public var audioSession: AudioSession.Configuration

        /// Factory to create the audio playback engine.
        /// Defaults to `AVPlayerEngine` for backwards compatibility.
        public var engineFactory: EngineFactory?

        /// The source file URL for the publication.
        /// Required for `EnhancedAudioEngine` which needs direct file access.
        /// For standalone audio files (MP3, etc.), this should be the file URL.
        /// For packaged audiobooks (LCP, etc.), this should be the container URL.
        public var sourceURL: URL?

        public init(
            preferences: AudioPreferences = AudioPreferences(),
            defaults: AudioDefaults = AudioDefaults(),
            playbackRefreshInterval: TimeInterval = 0.5,
            audioSession: AudioSession.Configuration = .init(
                category: .playback,
                mode: .spokenAudio,
                routeSharingPolicy: .longFormAudio
            ),
            engineFactory: EngineFactory? = nil,
            sourceURL: URL? = nil
        ) {
            self.preferences = preferences
            self.defaults = defaults
            self.playbackRefreshInterval = playbackRefreshInterval
            self.audioSession = audioSession
            self.engineFactory = engineFactory
            self.sourceURL = sourceURL
        }
    }

    public nonisolated let publication: Publication
    private let initialLocation: Locator?
    private let config: Configuration
    private let audioSession: AudioSessionManaging

    public var audioConfiguration: AudioSession.Configuration {
        config.audioSession
    }

    /// The audio playback engine used by this navigator.
    public let engine: any AudioPlaybackEngine

    public init(
        publication: Publication,
        initialLocation: Locator? = nil,
        config: Configuration = Configuration(),
        audioSession: AudioSessionManaging = AudioSession.shared
    ) {
        self.publication = publication
        self.initialLocation = initialLocation
        self.config = config
        self.audioSession = audioSession

        let durations = publication.readingOrder.map { $0.duration ?? 0 }
        let totalDuration = durations.reduce(0, +)

        self.durations = durations
        self.totalDuration = (totalDuration > 0) ? totalDuration : nil

        settings = AudioSettings(
            preferences: config.preferences,
            defaults: config.defaults
        )

        // Create the audio engine using the factory or default to AVPlayerEngine
        if let factory = config.engineFactory {
            engine = factory()
        } else {
            engine = AVPlayerEngine(timeUpdateInterval: config.playbackRefreshInterval)
        }

        // Set initial engine settings
        engine.volume = Float(settings.volume)
        engine.rate = Float(settings.speed)

        // Set up engine delegate
        engine.delegate = self
    }

    /// Isolated, so the session ends before the navigator is freed: an end posted from here could
    /// reach a later user allocated at the same address.
    isolated deinit {
        playTask?.cancel()
        audioSession.end(for: self)
        engine.stop()
    }

    /// Explicitly closes the navigator and releases all resources.
    ///
    /// Call this method before releasing the navigator to ensure proper cleanup.
    /// While deinit will also clean up resources, calling close() explicitly
    /// guarantees synchronous cleanup and is recommended for deterministic behavior.
    public func close() {
        isClosed = true
        playTask?.cancel()
        playTask = nil
        owedRestart = nil
        audioSession.end(for: self)
        engine.stop()
    }

    /// Returns whether the resource is currently playing or not.
    public var state: MediaPlaybackState {
        MediaPlaybackState(engine.state)
    }

    /// Current playback info.
    public var playbackInfo: MediaPlaybackInfo {
        MediaPlaybackInfo(
            resourceIndex: resourceIndex,
            state: state,
            time: currentTime,
            duration: resourceDuration
        )
    }

    /// Index of the current resource in the reading order.
    private var resourceIndex: Int = 0

    /// Starting time of the current resource, in the reading order.
    private var resourceStartingTime: Double? {
        durations[..<resourceIndex].reduce(0, +)
    }

    /// Duration in seconds in the current resource.
    private var resourceDuration: Double? {
        if let duration = engine.duration {
            return duration
        } else {
            return publication.readingOrder[resourceIndex].duration
        }
    }

    /// Total duration in the publication.
    public private(set) var totalDuration: Double?

    /// Durations indexed by reading order position.
    private let durations: [Double]

    public var currentTime: Double {
        engine.currentTime
    }

    /// Whether an asset is currently loaded in the engine.
    private var hasLoadedAsset: Bool = false

    private var playTask: Task<Void, Never>? {
        willSet {
            playTask?.cancel()
        }
    }

    /// The start owed once the seeks and jumps in flight have all settled, as one restart however
    /// many overlap. Set only while one is in flight. A pause or a close cancels it as it cancels
    /// `playTask`.
    private var owedRestart: OwedRestart?
    private var isClosed = false
    private var navigationsInFlight = 0

    private enum OwedRestart {
        /// Owed by a seek or a jump that began while the engine played or buffered: a jump that
        /// fails to land cancels it.
        case ifEveryNavigationLands
        /// Asked by `play()` while a restart was owed: the user's own start, which plays either way.
        case regardless
    }

    /// Counts a seek or a jump in flight, owing a restart when it begins while the engine plays or
    /// buffers.
    private func beginNavigation() {
        navigationsInFlight += 1
        if owedRestart == nil, state.isSetToPlay {
            owedRestart = .ifEveryNavigationLands
        }
    }

    /// Ends a seek or a jump, and plays the owed restart once none is left in flight.
    private func endNavigation(landed: Bool) {
        navigationsInFlight -= 1
        if !landed, owedRestart == .ifEveryNavigationLands {
            owedRestart = nil
        }
        guard navigationsInFlight == 0, owedRestart != nil else { return }
        owedRestart = nil
        play()
    }

    /// Preloads the first resource to make duration available without starting playback.
    ///
    /// Call this after initialization to show duration in the UI before the user presses play. After
    /// a load that failed, it loads that resource again.
    public func preload() async {
        guard !hasLoadedAsset else { return }
        await loadCurrentLocation()
    }

    /// Loads the resource a failed load was for, or else the one the navigator opens at.
    private func loadCurrentLocation() async {
        if let location = currentLocation ?? initialLocation {
            await go(to: location, options: NavigatorGoOptions(animated: false))
        } else if let link = publication.readingOrder.first {
            await go(to: link, options: NavigatorGoOptions(animated: false))
        }
    }

    /// Resumes or start the playback.
    ///
    /// The engine starts in a task, which a later `pause()` cancels. The delegate's
    /// `navigatorShouldStartPlayback(_:)` is asked when the task starts and again once the first
    /// resource has loaded, so a start meets the answer of the moment it would play. The audio
    /// session comes on only once that last answer admits the start, and before the engine plays:
    /// a refused start interrupts no other app's audio. Neither does a play after a load that threw:
    /// it loads that resource again, and ends there if the load throws again. `AVPlayerEngine`'s load
    /// never throws, so with it a play of an unreadable resource still turns the session on.
    ///
    /// A play at the end of a resource leaves the session as it is, if the engine answers
    /// `AudioPlaybackEngine.isAtEnd`. It goes on to the next resource, whose own start turns the
    /// session on, if there is one and the delegate's `navigator(_:shouldPlayNextResource:)` allows it.
    /// `AVPlayerEngine` does not answer, so with it a play at the end still turns the session on.
    ///
    /// A play asked while a seek or a jump owes a restart joins it, and starts once they settle.
    public func play() {
        if owedRestart != nil {
            owedRestart = .regardless
            return
        }
        playTask = Task { @MainActor in
            defer { clearPlayTaskIfCurrent() }
            guard !Task.isCancelled, shouldStartPlayback() else { return }

            if !hasLoadedAsset {
                await loadCurrentLocation()
            }
            guard !Task.isCancelled, hasLoadedAsset, shouldStartPlayback() else { return }
            if !engine.isAtEnd {
                audioSession.start(with: self, isPlaying: false)
            }
            // Apply speed before starting playback (not applied when paused)
            engine.rate = Float(settings.speed)
            engine.play()
        }
    }

    /// Pauses the playback, and cancels a start still pending: a play whose first resource is
    /// loading, the restart owed while seeks or jumps are in flight, or an advance to the next
    /// resource.
    public func pause() {
        playTask = nil
        owedRestart = nil
        engine.pause()
    }

    private func shouldStartPlayback() -> Bool {
        delegate?.navigatorShouldStartPlayback(self) ?? true
    }

    /// Ends a start task that ran to its end. Only the current task is uncancelled, since replacing
    /// `playTask` cancels the one it replaces.
    private func clearPlayTaskIfCurrent() {
        if !Task.isCancelled {
            playTask = nil
        }
    }

    /// Toggles the playback. A start still pending counts as playing, so the toggle cancels it: the
    /// engine is paused while a seek or a jump made while playing is in flight, but it owes a restart.
    public func playPause() {
        if state.isSetToPlay || playTask != nil || owedRestart != nil {
            pause()
        } else {
            play()
        }
    }

    /// Seeks to the given time in the current resource.
    public func seek(to time: Double) async {
        beginNavigation()
        // The engine's own pause: a seek keeps a start that is still pending.
        engine.pause()

        await engine.seek(to: time)

        endNavigation(landed: true)
    }

    /// Seeks relatively from the current time in the current resource.
    public func seek(by delta: Double) async {
        await seek(to: currentTime + delta)
    }

    private lazy var mediaLoader = PublicationMediaLoader(publication: publication)

    private func playbackDidChange(_ time: Double? = nil) {
        if let time = time {
            let locator = makeLocator(forTime: time)
            currentLocation = locator
            Task { @MainActor in
                delegate?.navigator(self, locationDidChange: locator)
            }
        }

        makePlaybackInfo(forTime: time) { info in
            self.delegate?.navigator(self, playbackDidChange: info)
        }
    }

    /// A deadlock can occur when loading HTTP assets and creating the playback info from the main thread.
    /// To fix this, this is an asynchronous operation.
    private func makePlaybackInfo(forTime time: Double? = nil, completion: @escaping @MainActor (MediaPlaybackInfo) -> Void) {
        DispatchQueue.global(qos: .userInteractive).async {
            let info = MediaPlaybackInfo(
                resourceIndex: self.resourceIndex,
                state: self.state,
                time: time ?? self.currentTime,
                duration: self.resourceDuration
            )

            DispatchQueue.main.async {
                completion(info)
            }
        }
    }

    private func makeLocator(forTime time: Double) -> Locator {
        let link = publication.readingOrder[resourceIndex]

        var progression: Double?
        if let duration = resourceDuration, duration > 0 {
            progression = resourceDuration.map { time / max($0, 1) }
        }

        var totalProgression: Double? = nil
        if let totalDuration = totalDuration, totalDuration > 0, let startingTime = resourceStartingTime {
            totalProgression = (startingTime + time) / totalDuration
        }

        return Locator(
            href: link.url(),
            mediaType: link.mediaType ?? MediaType("audio/*")!,
            title: link.title,
            locations: Locator.Locations(
                fragments: ["t=\(time)"],
                progression: progression,
                totalProgression: totalProgression
            )
        )
    }

    // MARK: - Navigator

    public private(set) var currentLocation: Locator?

    public func go(to locator: Locator, options: NavigatorGoOptions) async -> Bool {
        // A jump suspended across `close()` would load its file again.
        guard !isClosed else { return false }
        // Checked first, so a jump that cannot land leaves playback alone.
        guard let newResourceIndex = publication.readingOrder.firstIndexWithHREF(locator.href) else {
            return false
        }
        beginNavigation()
        var landed = false
        defer { endNavigation(landed: landed) }
        // The engine's own pause: `play()`'s first jump runs inside the start task it would cancel.
        engine.pause()

        let link = publication.readingOrder[newResourceIndex]

        do {
            currentLocation = locator
            // Loads resource
            if !hasLoadedAsset || resourceIndex != newResourceIndex {
                log(.info, "Starts playing \(link.href)")
                let asset = try mediaLoader.makeAsset(for: link)
                // A load that throws may already have dropped the previous resource.
                hasLoadedAsset = false
                // For engines that need direct file access (like EnhancedAudioEngine),
                // use the sourceURL from configuration. This is necessary because
                // Readium's virtual URL scheme doesn't work with AVAudioFile.
                try await engine.load(asset, originalFileURL: config.sourceURL)
                hasLoadedAsset = true
                resourceIndex = newResourceIndex
                await delegate?.navigator(self, loadedTimeRangesDidChange: [])
            }

            // Seeks to time
            let time = locator.locations.time?.begin ?? ((resourceDuration ?? 0) * (locator.locations.progression ?? 0))

            let finished = await engine.seek(to: time)
            if finished {
                await delegate?.navigator(self, didJumpTo: locator)
            }

            landed = true
            return true

        } catch {
            log(.error, error)
            return false
        }
    }

    public func go(to link: Link, options: NavigatorGoOptions) async -> Bool {
        guard let locator = await publication.locate(link) else {
            return false
        }
        return await go(to: locator, options: options)
    }

    /// Indicates whether the navigator can go to the next content portion
    /// (e.g. page or audiobook resource).
    public var canGoForward: Bool {
        publication.readingOrder.indices.contains(resourceIndex + 1)
    }

    /// Indicates whether the navigator can go to the next content portion
    /// (e.g. page or audiobook resource).
    public var canGoBackward: Bool {
        publication.readingOrder.indices.contains(resourceIndex - 1)
    }

    public func goForward(options: NavigatorGoOptions) async -> Bool {
        await goToResourceIndex(resourceIndex + 1, options: options)
    }

    public func goBackward(options: NavigatorGoOptions) async -> Bool {
        await goToResourceIndex(resourceIndex - 1, options: options)
    }

    @discardableResult
    private func goToResourceIndex(_ index: Int, options: NavigatorGoOptions) async -> Bool {
        guard publication.readingOrder.indices ~= index else {
            return false
        }
        return await go(to: publication.readingOrder[index], options: options)
    }

    // MARK: - Configurable

    public private(set) var settings: AudioSettings

    public func submitPreferences(_ preferences: AudioPreferences) {
        settings = AudioSettings(
            preferences: preferences,
            defaults: config.defaults
        )

        engine.volume = Float(settings.volume)

        // We don't directly change engine rate when paused, as it would start playback.
        // The rate is applied when play() is called.
        if state != .paused {
            engine.rate = Float(settings.speed)
        }

        // Apply enhancement settings if engine supports them
        if let enhancedEngine = engine as? EnhancedAudioPlaybackEngine {
            enhancedEngine.enhancementConfiguration = settings.enhancement
        }
    }

    public func editor(of preferences: AudioPreferences) -> AudioPreferencesEditor {
        AudioPreferencesEditor(
            initialPreferences: preferences,
            defaults: config.defaults
        )
    }

    /// Sets the silence skip configuration on the audio engine.
    ///
    /// - Parameter config: The silence skip configuration.
    public func setSilenceSkipConfiguration(_ config: SilenceSkipConfiguration) {
        if let enhancedEngine = engine as? EnhancedAudioEngine {
            enhancedEngine.silenceSkipConfiguration = config
        }
    }
}

// MARK: - AudioPlaybackEngineDelegate

extension AudioNavigator: AudioPlaybackEngineDelegate {
    public func engine(_ engine: any AudioPlaybackEngine, didUpdateTime time: Double) {
        playbackDidChange(time)
    }

    public func engine(_ engine: any AudioPlaybackEngine, didChangeState engineState: AudioEnginePlaybackState) {
        switch engineState {
        case .stopped, .paused:
            audioSession.user(self, didChangePlaying: false)
        case .loading, .playing:
            audioSession.user(self, didChangePlaying: true)
        }
        playbackDidChange()
    }

    public func engineDidFinishPlaying(_ engine: any AudioPlaybackEngine) {
        shouldPlayNextResource { [weak self] playNext in
            guard let self, playNext else { return }
            // Kept as the pending start, so a pause made while the next resource loads cancels it.
            playTask = Task {
                defer { self.clearPlayTaskIfCurrent() }
                guard await self.goForward(), !Task.isCancelled else { return }
                self.play()
            }
        }
    }

    public func engine(_ engine: any AudioPlaybackEngine, didUpdateLoadedTimeRanges ranges: [Range<Double>]) {
        Task { @MainActor in
            delegate?.navigator(self, loadedTimeRangesDidChange: ranges)
        }
    }

    public func engine(_ engine: any AudioPlaybackEngine, didUpdateAudioLevels levels: AudioLevelData) {
        Task { @MainActor in
            delegate?.navigator(self, didUpdateAudioLevels: levels)
        }
    }

    public func engine(_ engine: any AudioPlaybackEngine, silenceSkipStateChanged isSkipping: Bool) {
        Task { @MainActor in
            delegate?.navigator(self, silenceSkipStateChanged: isSkipping)
        }
    }

    public func engine(_ engine: any AudioPlaybackEngine, didSkipSilence duration: TimeInterval) {
        Task { @MainActor in
            delegate?.navigator(self, didSkipSilence: duration)
        }
    }

    public func engine(_ engine: any AudioPlaybackEngine, didAccumulateTimeSaved delta: TimeInterval) {
        Task { @MainActor in
            delegate?.navigator(self, didAccumulateTimeSaved: delta)
        }
    }

    private func shouldPlayNextResource(completion: @escaping (Bool) -> Void) {
        guard let delegate = delegate else {
            completion(true)
            return
        }

        makePlaybackInfo { info in
            completion(delegate.navigator(self, shouldPlayNextResource: info))
        }
    }
}

// MARK: - Private Extensions

private extension MediaPlaybackState {
    init(_ engineState: AudioEnginePlaybackState) {
        switch engineState {
        case .stopped, .paused:
            self = .paused
        case .loading:
            self = .loading
        case .playing:
            self = .playing
        }
    }

    /// Whether the engine plays, or buffers and plays once it can: `.loading` is a stall, never a
    /// pause.
    var isSetToPlay: Bool {
        switch self {
        case .loading, .playing:
            true
        case .paused:
            false
        }
    }
}

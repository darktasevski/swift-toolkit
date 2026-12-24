//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import AVFoundation
@testable import ReadiumNavigator
import ReadiumShared
import XCTest

@MainActor
final class AudioNavigatorAudioSessionTests: XCTestCase {
    /// The session starts once the first resource has loaded, so the wait polls rather than yields.
    func testPlayStartsInjectedAudioSession() async throws {
        let audioSession = RecordingAudioSessionManager()
        let (navigator, _) = makeNavigator(audioSession: audioSession)

        navigator.play()
        for _ in 0 ..< 200 where audioSession.startCount == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(audioSession.startCount, 1)
    }

    /// The play made once the resource can be read is the positive control: the same navigator then
    /// starts the session.
    func testAFirstLoadThatFailsStartsNoAudioSession() async throws {
        let audioSession = RecordingAudioSessionManager()
        let fileURL = temporaryFileURL()
        let navigator = makeEnhancedNavigator(audioSession: audioSession, sourceURL: fileURL)
        let delegate = StartAskCountingDelegate()
        navigator.delegate = delegate
        defer { navigator.close() }

        navigator.play()
        try await waitUntil { delegate.askCount > 0 }
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(navigator.engine.state, .stopped, "precondition: nothing is loaded")
        XCTAssertEqual(audioSession.startCount, 0)

        try writeSilence(to: fileURL)
        navigator.play()
        try await waitUntil { audioSession.startCount > 0 }

        XCTAssertEqual(audioSession.startCount, 1)
    }

    /// A load that fails has already dropped the resource loaded before it, so the next play has
    /// nothing to play until a load succeeds, as the last one here does.
    func testAPlayAfterALaterLoadFailedStartsNoAudioSession() async throws {
        let audioSession = RecordingAudioSessionManager()
        let fileURL = temporaryFileURL()
        try writeSilence(to: fileURL)
        let navigator = makeEnhancedNavigator(audioSession: audioSession, sourceURL: fileURL)
        await navigator.preload()
        XCTAssertEqual(navigator.engine.state, .paused, "precondition: the first resource loaded")
        try FileManager.default.removeItem(at: fileURL)
        let landed = await navigator.goForward(options: NavigatorGoOptions())
        XCTAssertFalse(landed, "precondition: the second resource failed to load")
        let delegate = StartAskCountingDelegate()
        navigator.delegate = delegate
        defer { navigator.close() }

        navigator.play()
        try await waitUntil { delegate.askCount > 0 }
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(navigator.engine.state, .stopped, "precondition: nothing is loaded")
        XCTAssertEqual(audioSession.startCount, 0)

        try writeSilence(to: fileURL)
        navigator.play()
        try await waitUntil { audioSession.startCount > 0 }

        XCTAssertEqual(audioSession.startCount, 1)
    }

    /// The play made after a seek back is the positive control: the same navigator then starts the
    /// session and opens the output, which activates the session on a device.
    func testAPlayAtTheEndOfTheLastResourceStartsNoAudioSession() async throws {
        let audioSession = RecordingAudioSessionManager()
        let (navigator, delegate) = try await makeEnhancedNavigatorAtTheEnd(ofResource: 1, audioSession: audioSession)
        defer { navigator.close() }
        let audioEngine = try XCTUnwrap(navigator.engine as? EnhancedAudioEngine).audioEngine
        func hasOutput() -> Bool {
            audioEngine.attachedNodes.contains { $0 is AVAudioOutputNode }
        }

        navigator.play()
        try await waitUntil { delegate.finishCount > 0 }
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(audioSession.startCount, 0)
        XCTAssertFalse(hasOutput())
        XCTAssertEqual(navigator.state, .paused)

        await navigator.seek(to: 0)
        navigator.play()
        try await waitUntil { audioSession.playingChanges.contains(true) }

        XCTAssertEqual(audioSession.startCount, 1)
        XCTAssertTrue(hasOutput())
    }

    /// The first play, heard to the end, is the positive control: it starts the session once.
    func testAPlayAfterTheLastResourceWasHeardStartsNoAudioSessionAgain() async throws {
        let audioSession = RecordingAudioSessionManager()
        let (navigator, delegate) = try await makeEnhancedNavigatorAtTheEnd(ofResource: 1, audioSession: audioSession)
        defer { navigator.close() }
        await navigator.seek(to: 0)
        navigator.play()
        try await waitUntil(polls: 3000) { delegate.finishCount == 1 }
        XCTAssertEqual(audioSession.startCount, 1, "precondition: the last resource was played")

        navigator.play()
        try await waitUntil { delegate.finishCount == 2 }
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(audioSession.startCount, 1)
        XCTAssertEqual(audioSession.endCount, 0, "a session already on is left on")
        XCTAssertEqual(navigator.state, .paused)
    }

    func testAToggleAtTheEndOfTheLastResourceStartsNoAudioSession() async throws {
        let audioSession = RecordingAudioSessionManager()
        let (navigator, delegate) = try await makeEnhancedNavigatorAtTheEnd(ofResource: 1, audioSession: audioSession)
        defer { navigator.close() }

        navigator.playPause()
        try await waitUntil { delegate.finishCount > 0 }
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(audioSession.startCount, 0)
        XCTAssertEqual(navigator.state, .paused)
    }

    func testAPlayAtTheEndOfAnEarlierResourcePlaysTheNextInAStartedAudioSession() async throws {
        let audioSession = RecordingAudioSessionManager()
        let (navigator, _) = try await makeEnhancedNavigatorAtTheEnd(ofResource: 0, audioSession: audioSession)
        defer { navigator.close() }

        navigator.play()
        try await waitUntil { audioSession.playingChanges.contains(true) }

        XCTAssertEqual(navigator.playbackInfo.resourceIndex, 1)
        XCTAssertEqual(audioSession.startCount, 1)
    }

    func testAPlayJustBeforeTheEndPlaysInAStartedAudioSession() async throws {
        let audioSession = RecordingAudioSessionManager()
        let (navigator, _) = try await makeEnhancedNavigatorAtTheEnd(ofResource: 1, audioSession: audioSession)
        defer { navigator.close() }
        await navigator.seek(to: 0.9)

        navigator.play()
        try await waitUntil { audioSession.playingChanges.contains(true) }

        XCTAssertEqual(audioSession.startCount, 1)
    }

    func testEngineStateChangesUseInjectedAudioSession() {
        let audioSession = RecordingAudioSessionManager()
        let (navigator, engine) = makeNavigator(audioSession: audioSession)

        engine.sendState(.playing)
        engine.sendState(.paused)

        XCTAssertEqual(audioSession.playingChanges, [true, false])
        _ = navigator
    }

    func testCloseEndsInjectedAudioSession() {
        let audioSession = RecordingAudioSessionManager()
        let (navigator, _) = makeNavigator(audioSession: audioSession)

        navigator.close()

        XCTAssertEqual(audioSession.endCount, 1)
    }

    func testCloseStopsPlaybackEngineSynchronously() {
        let audioSession = RecordingAudioSessionManager()
        let (navigator, engine) = makeNavigator(audioSession: audioSession)

        navigator.close()

        XCTAssertEqual(engine.stopCount, 1)
    }

    func testNavigatorIsReleasedAfterExplicitClose() {
        let audioSession = RecordingAudioSessionManager()
        weak var weakNavigator: AudioNavigator?

        autoreleasepool {
            var navigator: AudioNavigator? = makeNavigator(audioSession: audioSession).navigator
            weakNavigator = navigator
            navigator?.close()
            navigator = nil
        }

        XCTAssertNil(weakNavigator)
    }

    /// A navigator released without `close()` ends its session and stops its engine from its
    /// deinit, once each, before the release returns. The app's audiobook view only pauses, so
    /// this is the path that ends its playback.
    func testReleaseWithoutCloseEndsSessionAndStopsEngine() {
        let audioSession = RecordingAudioSessionManager()
        weak var weakNavigator: AudioNavigator?
        var engine: RecordingAudioPlaybackEngine?

        autoreleasepool {
            var made: (navigator: AudioNavigator, engine: RecordingAudioPlaybackEngine)? =
                makeNavigator(audioSession: audioSession)
            weakNavigator = made?.navigator
            engine = made?.engine
            made = nil
        }

        XCTAssertNil(weakNavigator, "the release freed the navigator")
        XCTAssertEqual(audioSession.endCount, 1)
        XCTAssertEqual(engine?.stopCount, 1)
    }

    /// The host's own path: played, then paused, then released. The start task has ended by then,
    /// so nothing holds the navigator past the release.
    func testReleaseAfterPlayAndPauseEndsSessionAndStopsEngine() async throws {
        let audioSession = RecordingAudioSessionManager()
        var made: (navigator: AudioNavigator, engine: RecordingAudioPlaybackEngine)? =
            makeNavigator(audioSession: audioSession)
        let engine = try XCTUnwrap(made?.engine)
        weak var weakNavigator = made?.navigator

        made?.navigator.play()
        for _ in 0 ..< 200 where audioSession.startCount == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(audioSession.startCount, 1, "precondition: the play started")
        made?.navigator.pause()
        for _ in 0 ..< 20 {
            await Task.yield()
        }

        made = nil

        XCTAssertNil(weakNavigator, "the release freed the navigator")
        XCTAssertEqual(audioSession.endCount, 1)
        XCTAssertEqual(engine.stopCount, 1)
    }

    /// Two resources read from `sourceURL` by the real engine, which drops its file before a load
    /// that fails, and then ignores a play.
    private func makeEnhancedNavigator(
        audioSession: RecordingAudioSessionManager,
        sourceURL: URL
    ) -> AudioNavigator {
        let publication = Publication(
            manifest: Manifest(
                metadata: Metadata(title: "Test Audiobook"),
                readingOrder: (0 ..< 2).map { Link(href: "track\($0).mp3", mediaType: .mp3, duration: 60) }
            )
        )
        return AudioNavigator(
            publication: publication,
            config: AudioNavigator.Configuration(engineFactory: { EnhancedAudioEngine() }, sourceURL: sourceURL),
            audioSession: audioSession
        )
    }

    /// Paused at the end of a resource, by a seek past it, with the session not started yet.
    private func makeEnhancedNavigatorAtTheEnd(
        ofResource index: Int,
        audioSession: RecordingAudioSessionManager
    ) async throws -> (navigator: AudioNavigator, delegate: StartAskCountingDelegate) {
        let fileURL = temporaryFileURL()
        try writeSilence(to: fileURL)
        let navigator = makeEnhancedNavigator(audioSession: audioSession, sourceURL: fileURL)
        let delegate = StartAskCountingDelegate()
        navigator.delegate = delegate
        let landed = await navigator.go(to: navigator.publication.readingOrder[index], options: NavigatorGoOptions())
        XCTAssertTrue(landed, "precondition: the resource loaded")
        await navigator.seek(to: 60)
        XCTAssertEqual(navigator.currentTime, navigator.engine.duration, "precondition: at the end")
        XCTAssertEqual(audioSession.startCount, 0, "precondition: nothing has played yet")
        return (navigator, delegate)
    }

    private func waitUntil(polls: Int = 200, _ condition: () -> Bool) async throws {
        for _ in 0 ..< polls where !condition() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), "precondition: the awaited step happened")
    }

    private func temporaryFileURL() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func writeSilence(to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100))
        buffer.frameLength = 44100
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }

    private func makeNavigator(
        audioSession: RecordingAudioSessionManager
    ) -> (navigator: AudioNavigator, engine: RecordingAudioPlaybackEngine) {
        let engine = RecordingAudioPlaybackEngine()
        let publication = Publication(
            manifest: Manifest(
                metadata: Metadata(title: "Test Audiobook"),
                readingOrder: [Link(href: "track.mp3", mediaType: .mp3, duration: 60)]
            )
        )
        let config = AudioNavigator.Configuration(engineFactory: { engine })
        let navigator = AudioNavigator(
            publication: publication,
            config: config,
            audioSession: audioSession
        )
        return (navigator, engine)
    }
}

/// Shows that a start task has run, since the navigator asks as it begins, and that the engine
/// reported the end of a resource.
@MainActor
private final class StartAskCountingDelegate: AudioNavigatorDelegate {
    private(set) var askCount = 0
    private(set) var finishCount = 0

    func navigatorShouldStartPlayback(_: AudioNavigator) -> Bool {
        askCount += 1
        return true
    }

    func navigator(_: AudioNavigator, shouldPlayNextResource _: MediaPlaybackInfo) -> Bool {
        finishCount += 1
        return true
    }

    func navigator(_: any Navigator, presentError _: NavigatorError) {}
}

private final class RecordingAudioSessionManager: AudioSessionManaging {
    private(set) var startCount = 0
    private(set) var endCount = 0
    private(set) var playingChanges: [Bool] = []

    func start(with user: AudioSessionUser, isPlaying: Bool) {
        startCount += 1
    }

    func end(for user: AudioSessionUser) {
        endCount += 1
    }

    func user(_ user: AudioSessionUser, didChangePlaying isPlaying: Bool) {
        playingChanges.append(isPlaying)
    }
}

@MainActor
private final class RecordingAudioPlaybackEngine: AudioPlaybackEngine {
    weak var delegate: AudioPlaybackEngineDelegate?

    private(set) var state: AudioEnginePlaybackState = .stopped
    private(set) var currentTime: Double = 0
    private(set) var duration: Double? = 60
    var volume: Float = 1
    var rate: Float = 1
    private(set) var stopCount = 0

    func load(_ asset: AVURLAsset, originalFileURL: URL?) async throws {}

    func play() {
        sendState(.playing)
    }

    func pause() {
        sendState(.paused)
    }

    func seek(to time: Double) async -> Bool {
        currentTime = time
        return true
    }

    func stop() {
        stopCount += 1
        state = .stopped
    }

    func sendState(_ state: AudioEnginePlaybackState) {
        self.state = state
        delegate?.engine(self, didChangeState: state)
    }
}

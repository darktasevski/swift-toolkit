//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import AVFoundation
@testable import ReadiumNavigator
import Synchronization
import UIKit
import XCTest

/// An output whose route was lost can report itself running and render nothing.
///
/// XCTest, because these tests block the main actor, which would time out the Swift Testing suites
/// that run beside each other.
@MainActor
final class EnhancedAudioEngineTests: XCTestCase {
    // MARK: Loads

    /// On a device, opening the output activates the audio session and stops other apps' audio.
    func testALoadLeavesTheOutputToThePlay() async throws {
        let engine = EnhancedAudioEngine()
        engine.volume = 0
        defer { engine.stop() }
        /// Read without `mainMixerNode` or `outputNode`, which create the output.
        func hasOutput() -> Bool {
            engine.audioEngine.attachedNodes.contains { $0 is AVAudioOutputNode }
        }

        try await engine.load(silence(sampleRate: 22050, channels: 1), originalFileURL: nil)

        XCTAssertEqual(engine.state, .paused)
        XCTAssertFalse(hasOutput())

        engine.play()

        XCTAssertEqual(engine.state, .playing)
        XCTAssertTrue(hasOutput())
    }

    func testALaterFilePlaysInItsOwnFormat() async throws {
        let fixture = try await EngineFixture.playing()
        fixture.engine.pause()
        try await fixture.engine.load(silence(sampleRate: 44100, channels: 2), originalFileURL: nil)
        await fixture.engine.seek(to: 10)

        fixture.engine.play()

        let player = try XCTUnwrap(fixture.engine.audioEngine.attachedNodes.lazy.compactMap { $0 as? AVAudioPlayerNode }.first)
        let format = player.outputFormat(forBus: 0)
        XCTAssertEqual(format.sampleRate, 44100)
        XCTAssertEqual(format.channelCount, 2)
        try await fixture.assertPlays(from: 10)
    }

    private func silence(sampleRate: Double, channels: AVAudioChannelCount) throws -> AVURLAsset {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels))
        let frames = AVAudioFrameCount(sampleRate * 30)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        return AVURLAsset(url: url)
    }

    // MARK: Outputs that render

    func testPlaysFromTheSeekedTime() async throws {
        let fixture = try await EngineFixture()
        await fixture.engine.seek(to: 10)

        fixture.engine.play()

        XCTAssertEqual(fixture.engine.state, .playing)
        try await fixture.assertPlays(from: 10)
    }

    func testASeekWhilePlayingPlaysOn() async throws {
        let fixture = try await EngineFixture.playing()

        await fixture.engine.seek(to: 10)

        XCTAssertEqual(fixture.engine.state, .playing)
        XCTAssertEqual(fixture.states, [.paused, .playing, .playing])
        try await fixture.assertPlays(from: 10)
    }

    func testASkipPlaysOnFromTheNewTime() async throws {
        let fixture = try await EngineFixture.playing()

        fixture.engine.pause()
        await fixture.engine.seek(to: 10)
        fixture.engine.play()

        XCTAssertEqual(fixture.engine.state, .playing)
        XCTAssertEqual(fixture.states, [.paused, .playing, .paused, .playing])
        try await fixture.assertPlays(from: 10)
    }

    func testAResumePlaysOnFromThePause() async throws {
        let fixture = try await EngineFixture.playing()
        await fixture.engine.seek(to: 10)
        try await fixture.assertPlays(from: 10)
        fixture.engine.pause()
        let pausedTime = fixture.engine.currentTime
        // Past the seek, so a pause that forgets what was played since fails.
        XCTAssertGreaterThan(pausedTime, 10.1)

        fixture.engine.play()

        XCTAssertEqual(fixture.engine.state, .playing)
        try await fixture.assertPlays(from: pausedTime)
    }

    func testPauseStopsTheHardwareAndKeepsTheTime() async throws {
        let fixture = try await EngineFixture.playing()
        await fixture.engine.seek(to: 10)

        fixture.engine.pause()

        XCTAssertFalse(fixture.engine.audioEngine.isRunning)
        XCTAssertEqual(fixture.engine.currentTime, 10, accuracy: 2)
    }

    // MARK: Outputs that render nothing

    /// The pause, seek and play that a skip makes.
    func testASkipOnAStalledOutputPlaysOn() async throws {
        let fixture = try await EngineFixture.playing()
        try await fixture.stallOutput()

        // Shorter than the stall, so waiting on the stalled output cannot pass.
        fixture.engine.outputWait = .seconds(2)
        fixture.engine.pause()
        await fixture.engine.seek(to: 10)
        fixture.engine.play()

        XCTAssertEqual(fixture.engine.state, .playing)
        try await fixture.assertPlays(from: 10)
    }

    func testAPlayWhoseOutputRendersNothingEndsPausedAndTheNextOnePlays() async throws {
        let fixture = try await EngineFixture.playing()
        fixture.engine.pause()
        await fixture.engine.seek(to: 10)
        try fixture.engine.audioEngine.start()
        try await fixture.stallOutput()

        fixture.engine.outputWait = .milliseconds(500)
        fixture.engine.play()

        XCTAssertEqual(fixture.engine.state, .paused)
        XCTAssertEqual(fixture.engine.currentTime, 10)
        XCTAssertEqual(fixture.states, [.paused, .playing, .paused, .paused])
        XCTAssertFalse(fixture.engine.audioEngine.isRunning)

        fixture.engine.outputWait = .seconds(5)
        fixture.engine.play()

        XCTAssertEqual(fixture.engine.state, .playing)
        try await fixture.assertPlays(from: 10)
    }

    /// AVFAudio waits five seconds of its own the first time a node's render time is read, so the stall
    /// outlasts that and not a second wait after it.
    func testAFirstPlayWhoseOutputRendersNothingEndsPaused() async throws {
        let fixture = try await EngineFixture()
        await fixture.engine.seek(to: 10)
        try fixture.engine.audioEngine.start()
        try await fixture.stallOutput(seconds: 8)

        fixture.engine.play()

        XCTAssertEqual(fixture.engine.state, .paused)
        XCTAssertEqual(fixture.engine.currentTime, 10)
        XCTAssertEqual(fixture.states, [.paused, .paused])
    }

    func testASeekWhilePlayingWhoseOutputRendersNothingEndsPaused() async throws {
        let fixture = try await EngineFixture.playing()
        try await fixture.stallOutput()

        fixture.engine.outputWait = .milliseconds(500)
        await fixture.engine.seek(to: 10)

        XCTAssertEqual(fixture.engine.state, .paused)
        XCTAssertEqual(fixture.engine.currentTime, 10)
        XCTAssertEqual(fixture.states, [.paused, .playing, .paused])
    }

    /// The system stops the audio engine when the route's format changes.
    func testASeekWhilePlayingOnAStoppedAudioEngineEndsPaused() async throws {
        let fixture = try await EngineFixture.playing()
        fixture.engine.audioEngine.stop()

        await fixture.engine.seek(to: 10)

        XCTAssertEqual(fixture.engine.state, .paused)
        XCTAssertEqual(fixture.engine.currentTime, 10)
        XCTAssertEqual(fixture.states, [.paused, .playing, .paused])
    }

    // MARK: Playback that stops by itself

    func testTheTimePlayedSurvivesTheSystemStoppingTheAudioEngine() async throws {
        let fixture = try await EngineFixture.playing()
        await fixture.engine.seek(to: 10)
        try await fixture.waitUntil { fixture.engine.currentTime > 11.2 }

        fixture.engine.audioEngine.stop()

        XCTAssertGreaterThan(fixture.engine.currentTime, 10.5)
        // Sooner than a stalled output is given up on.
        try await fixture.waitUntil(within: .seconds(3)) { fixture.engine.state == .paused }
        XCTAssertEqual(fixture.states.last, .paused)
        let stoppedTime = fixture.engine.currentTime
        XCTAssertGreaterThan(stoppedTime, 10.5)

        fixture.engine.play()

        XCTAssertEqual(fixture.engine.state, .playing)
        try await fixture.assertPlays(from: stoppedTime)
    }

    func testPlaybackWhoseOutputStopsRenderingEndsPaused() async throws {
        let fixture = try await EngineFixture.playing()
        await fixture.engine.seek(to: 10)
        fixture.engine.outputWait = .seconds(2)
        try await fixture.waitUntil { fixture.engine.currentTime > 13 }
        XCTAssertEqual(fixture.engine.state, .playing)
        try await fixture.stallOutput()

        try await fixture.waitUntil { fixture.engine.state == .paused }

        XCTAssertGreaterThan(fixture.engine.currentTime, 12.9)
        XCTAssertEqual(fixture.states.last, .paused)
        // The end of the file, which the output reaches once the stall is over, reports paused too.
        XCTAssertEqual(fixture.finishes, 0)
        XCTAssertLessThan(fixture.engine.currentTime, 20)
    }

    func testTheTimeIsReportedWhilePlaying() async throws {
        let fixture = try await EngineFixture()
        await fixture.engine.seek(to: 10)
        fixture.engine.play()

        try await fixture.waitUntil { fixture.times.count >= 4 }

        let first = try XCTUnwrap(fixture.times.first)
        XCTAssertEqual(first, 11, accuracy: 1)
        XCTAssertGreaterThan(try XCTUnwrap(fixture.times.last), first)
    }

    /// A scroll or a drag runs the main run loop in the tracking mode for as long as it lasts.
    func testTheTimeIsReportedDuringADrag() async throws {
        let fixture = try await EngineFixture.playing()
        let countBefore = fixture.times.count

        trackMainRunLoop(for: 2.2)
        // The updates made meanwhile are waiting for the main actor, which this test held.
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertGreaterThanOrEqual(fixture.times.count, countBefore + 3)
    }

    private func trackMainRunLoop(for seconds: TimeInterval) {
        // `UIApplication` makes the tracking mode a common one, and these tests run without it.
        CFRunLoopAddCommonMode(CFRunLoopGetMain(), CFRunLoopMode(RunLoop.Mode.tracking.rawValue as CFString))
        let end = Date(timeIntervalSinceNow: seconds)
        while Date() < end {
            RunLoop.main.run(mode: .tracking, before: end)
        }
    }

    func testASkipBackAfterTheEndPlaysFromThere() async throws {
        let fixture = try await EngineFixture(seconds: 4)
        fixture.engine.play()
        let start = ContinuousClock.now
        var latestTime = 0.0
        try await fixture.waitUntil {
            latestTime = max(latestTime, fixture.engine.currentTime)
            return fixture.finishes == 1
        }
        // Heard to its end, and not only handed over to be played.
        XCTAssertGreaterThan(ContinuousClock.now - start, .milliseconds(3500))
        XCTAssertLessThanOrEqual(latestTime, 4)
        try await Task.sleep(nanoseconds: 1_000_000_000)

        XCTAssertEqual(fixture.engine.currentTime, 4, accuracy: 0.01)
        XCTAssertEqual(fixture.states, [.paused, .playing, .paused])
        XCTAssertFalse(fixture.engine.audioEngine.isRunning)

        await fixture.engine.seek(to: 0.5)
        XCTAssertEqual(fixture.engine.currentTime, 0.5, accuracy: 0.01)
        fixture.engine.play()

        XCTAssertEqual(fixture.engine.state, .playing)
        XCTAssertEqual(fixture.finishes, 1)
        try await fixture.assertPlays(from: 0.5)
    }

    /// A stopped player reports its segment as done, wherever it was in it.
    func testAPlayerStoppedBeforeTheEndDoesNotFinishTheFile() async throws {
        let fixture = try await EngineFixture.playing()
        await fixture.engine.seek(to: 10)
        try await fixture.assertPlays(from: 10)

        try fixture.player.stop()
        // Sooner than a stalled output is given up on.
        try await fixture.waitUntil(within: .seconds(3)) { fixture.engine.state == .paused }

        XCTAssertEqual(fixture.finishes, 0)
        XCTAssertEqual(fixture.engine.currentTime, 10, accuracy: 2)
        XCTAssertEqual(fixture.states.last, .paused)
    }

    func testAPlayerStoppedJustBeforeTheEndDoesNotFinishTheFile() async throws {
        let fixture = try await EngineFixture(seconds: 4)
        await fixture.engine.seek(to: 2.2)
        fixture.engine.play()
        try await fixture.waitUntil { fixture.engine.currentTime > 2.4 }

        try fixture.player.stop()
        try await fixture.waitUntil(within: .seconds(3)) { fixture.engine.state == .paused }

        XCTAssertEqual(fixture.finishes, 0)
        XCTAssertLessThan(fixture.engine.currentTime, 4)
    }

    /// A download cut short keeps the length in its header.
    func testAFileThatHoldsLessThanItClaimsFinishesWhereItsAudioEnds() async throws {
        let fixture = try await EngineFixture { try EngineFixture.writeStep(claimedFrames: 30 * 44100, to: $0) }
        XCTAssertEqual(fixture.engine.duration, 30)

        fixture.engine.play()
        try await fixture.waitUntil(within: .seconds(10)) { fixture.engine.state == .paused }

        XCTAssertEqual(fixture.finishes, 1)
        XCTAssertTrue(fixture.engine.isAtEnd)
    }

    func testASkipPastTheEndFinishesThere() async throws {
        let fixture = try await EngineFixture(seconds: 3)
        fixture.engine.play()
        fixture.engine.pause()

        await fixture.engine.seek(to: 20)
        XCTAssertEqual(fixture.engine.currentTime, 3, accuracy: 0.01)
        fixture.engine.play()
        try await Task.sleep(nanoseconds: 1_000_000_000)

        XCTAssertEqual(fixture.finishes, 1)
        XCTAssertEqual(fixture.engine.state, .paused)
        XCTAssertEqual(fixture.engine.currentTime, 3, accuracy: 0.01)
        XCTAssertFalse(fixture.engine.audioEngine.isRunning)

        await fixture.engine.seek(to: 0.5)
        fixture.engine.play()

        XCTAssertEqual(fixture.engine.state, .playing)
        XCTAssertEqual(fixture.finishes, 1)
        try await fixture.assertPlays(from: 0.5)
    }

    /// Starting the audio engine can activate the audio session, which interrupts other apps.
    func testAPlayAtTheEndFinishesWithoutStartingTheAudioEngine() async throws {
        let fixture = try await EngineFixture(seconds: 3)
        object_setClass(fixture.engine.audioEngine, UnstartableAudioEngine.self)
        await fixture.engine.seek(to: 1)
        XCTAssertFalse(fixture.engine.isAtEnd)
        fixture.engine.play()
        XCTAssertEqual(fixture.engine.state, .paused, "precondition: a play that needs the audio engine fails")

        await fixture.engine.seek(to: 20)
        XCTAssertTrue(fixture.engine.isAtEnd)
        fixture.engine.play()

        XCTAssertEqual(fixture.finishes, 1)
        XCTAssertEqual(fixture.engine.state, .paused)
    }

    func testASeekWhilePlayingPastTheEndFinishesThere() async throws {
        let fixture = try await EngineFixture.playing()

        await fixture.engine.seek(to: 40)

        XCTAssertEqual(fixture.finishes, 1)
        XCTAssertEqual(fixture.engine.state, .paused)
        XCTAssertEqual(fixture.engine.currentTime, 30, accuracy: 0.01)
        XCTAssertEqual(fixture.states, [.paused, .playing, .paused])
        XCTAssertFalse(fixture.engine.audioEngine.isRunning)
    }

    /// 793,804 frames is a length whose duration in seconds converts back to one frame less.
    func testASkipPastTheEndPlaysNoLeftoverFrame() async throws {
        let fixture = try await EngineFixture(seconds: 793_804 / 22050)
        let duration = try XCTUnwrap(fixture.engine.duration)
        XCTAssertEqual(Int(duration * 22050), 793_803)

        await fixture.engine.seek(to: 60)
        fixture.engine.play()

        XCTAssertEqual(fixture.finishes, 1)
        XCTAssertFalse(fixture.states.contains(.playing))
    }

    func testASkipBeforeTheStartPlaysFromIt() async throws {
        let fixture = try await EngineFixture.playing()
        await fixture.engine.seek(to: 5)
        fixture.engine.pause()

        await fixture.engine.seek(to: -10)
        XCTAssertEqual(fixture.engine.currentTime, 0)
        fixture.engine.play()

        XCTAssertEqual(fixture.engine.state, .playing)
        try await fixture.assertPlays(from: 0)
    }

    // MARK: Files longer than one segment

    /// The player node counts a segment's frames in 32 bits, 27 hours at 44.1 kHz.
    func testAFileLongerThanOneSegmentCanHoldPlays() async throws {
        let frames = Int64(UInt32.max) + 44100
        let fixture = try await EngineFixture { try EngineFixture.writeStepAndHole(frames: frames, to: $0) }
        XCTAssertEqual(try XCTUnwrap(fixture.engine.duration), Double(frames) / 44100, accuracy: 0.001)
        let heard = HeardSteps()
        try heard.listen(to: fixture.player)

        fixture.engine.play()

        try await fixture.assertPlays(from: 0)
        // The tap reports in whole buffers, behind the player's clock.
        try await fixture.waitUntil { !heard.steps.isEmpty }
        XCTAssertEqual(heard.steps, [16])
    }

    func testAFileThatClaimsAnImplausibleLengthDoesNotLoad() async throws {
        do {
            _ = try await EngineFixture { try EngineFixture.writeStep(claimedFrames: (1 << 42) + 1, to: $0) }
            XCTFail("The file was loaded")
        } catch EnhancedAudioEngineError.audioFileLoadFailed {}
    }

    func testAFileWithoutAValidSampleRateDoesNotLoad() async throws {
        for sampleRate in [0, Double.nan] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
            defer { try? FileManager.default.removeItem(at: url) }
            try EngineFixture.writeStep(claimedFrames: 44100, sampleRate: sampleRate, to: url)

            // Not through a fixture, which connects the nodes after the load.
            do {
                try await EnhancedAudioEngine().load(AVURLAsset(url: url), originalFileURL: url)
                XCTFail("A file at \(sampleRate) Hz was loaded")
            } catch EnhancedAudioEngineError.audioFileLoadFailed {}
        }
    }

    func testSegmentsPlayBackToBackAndFinishOnce() async throws {
        let fixture = try await EngineFixture { try EngineFixture.writeSteps(16, to: $0) }
        // 1.1 seconds, so that no segment ends where a step does.
        fixture.engine.segmentFrameLimit = 24255
        let heard = HeardSteps()
        try heard.listen(to: fixture.player)
        await fixture.engine.seek(to: 0.5)

        fixture.engine.play()
        try await fixture.waitUntil { fixture.engine.state == .paused }
        try await Task.sleep(nanoseconds: 1_000_000_000)

        XCTAssertEqual(fixture.finishes, 1)
        XCTAssertEqual(heard.steps, Array(3 ... 16))
    }

    func testASeekWhileSegmentsAreQueuedPlaysOnlyFromTheNewTime() async throws {
        let fixture = try await EngineFixture { try EngineFixture.writeSteps(16, to: $0) }
        fixture.engine.segmentFrameLimit = 24255
        let heard = HeardSteps()
        try heard.listen(to: fixture.player)
        fixture.engine.play()
        // In the second segment, with two more queued.
        try await fixture.waitUntil { fixture.engine.currentTime > 1.3 }

        await fixture.engine.seek(to: 0.5)
        try await fixture.waitUntil { fixture.engine.state == .paused }
        try await Task.sleep(nanoseconds: 1_000_000_000)

        XCTAssertEqual(fixture.finishes, 1)
        let steps = heard.stepsWithoutGaps
        // The seek comes at step 6, or a little later on a slow host, but never at the end.
        let lastBeforeSeek = min(max(steps.count - 14, 1), 10)
        XCTAssertEqual(steps, Array(1 ... lastBeforeSeek) + Array(3 ... 16))
    }

    func testAResumeWhileSegmentsAreQueuedPlaysTheRestOnce() async throws {
        let fixture = try await EngineFixture { try EngineFixture.writeSteps(16, to: $0) }
        fixture.engine.segmentFrameLimit = 24255
        let heard = HeardSteps()
        try heard.listen(to: fixture.player)
        fixture.engine.play()
        try await fixture.waitUntil { fixture.engine.currentTime > 1.3 }

        fixture.engine.pause()
        fixture.engine.play()
        try await fixture.waitUntil { fixture.engine.state == .paused }
        try await Task.sleep(nanoseconds: 1_000_000_000)

        XCTAssertEqual(fixture.finishes, 1)
        XCTAssertEqual(heard.stepsWithoutGaps, Array(1 ... 16))
    }

    func testAPlayerStoppedBeforeTheLastSegmentEndsPaused() async throws {
        let fixture = try await EngineFixture()
        fixture.engine.segmentFrameLimit = 22050 * 10
        fixture.engine.play()
        try await fixture.assertPlays(from: 0)

        try fixture.player.stop()
        // Sooner than a stalled output is given up on.
        try await fixture.waitUntil(within: .seconds(3)) { fixture.engine.state == .paused }

        XCTAssertEqual(fixture.finishes, 0)
    }

    // MARK: Silence skipping

    func testAPauseDuringASilenceIsNotSkipped() async throws {
        let fixture = try await pausedEarlyInASilence()
        let pausedTime = fixture.engine.currentTime

        try await Task.sleep(nanoseconds: 8_000_000_000)
        fixture.engine.play()
        try await fixture.waitUntil { fixture.isSpeedingUp || fixture.skippedSilences > 0 }

        XCTAssertEqual(fixture.skippedSilences, 0)
        XCTAssertLessThan(fixture.engine.currentTime, pausedTime + 5)
    }

    /// Pauses into the silence, and before it has lasted the 0.4 seconds after which it is sped up. A
    /// busy host can miss that moment, so it is tried again.
    private func pausedEarlyInASilence() async throws -> EngineFixture {
        for _ in 1 ... 10 {
            let fixture = try await EngineFixture()
            fixture.engine.silenceSkipConfiguration = SilenceSkipConfiguration(enabled: true)
            fixture.engine.play()
            try await fixture.waitUntil { fixture.engine.currentTime > 0.25 }
            fixture.engine.pause()
            // A speed-up is reported in a later task.
            try await Task.sleep(nanoseconds: 100_000_000)
            if !fixture.isSpeedingUp {
                return fixture
            }
        }
        throw SetupError.timedOut
    }
}

@MainActor
private final class EngineFixture: AudioPlaybackEngineDelegate {
    let engine = EnhancedAudioEngine()
    private(set) var states: [AudioEnginePlaybackState] = []
    private(set) var finishes = 0
    private(set) var times: [Double] = []
    private(set) var isSpeedingUp = false
    private(set) var skippedSilences = 0
    private let stall = OutputStall()
    private let fileURL: URL

    static func playing() async throws -> EngineFixture {
        let fixture = try await EngineFixture()
        fixture.engine.play()
        guard fixture.engine.state == .playing else {
            throw SetupError.didNotPlay
        }
        return fixture
    }

    convenience init(seconds: Double = 30) async throws {
        try await self.init { try Self.writeSilence(seconds: seconds, to: $0) }
    }

    init(writeFile: (URL) throws -> Void) async throws {
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
        try writeFile(fileURL)
        engine.volume = 0
        engine.delegate = self

        try await engine.load(AVURLAsset(url: fileURL), originalFileURL: fileURL)
        // Before the stall node, since it disconnects every input of the main mixer.
        engine.connectGraphIfNeeded()
        let mixer = engine.audioEngine.mainMixerNode
        let node = stall.makeNode()
        engine.audioEngine.attach(node)
        engine.audioEngine.connect(node, to: mixer, fromBus: 0, toBus: mixer.nextAvailableInputBus, format: nil)
    }

    var player: AVAudioPlayerNode {
        get throws {
            try XCTUnwrap(engine.audioEngine.attachedNodes.lazy.compactMap { $0 as? AVAudioPlayerNode }.first)
        }
    }

    isolated deinit {
        engine.stop()
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Holds the next render callback. The default ends before AVFAudio's own five-second wait would
    /// raise, so a start that uses that wait fails an assertion instead of ending the test process.
    func stallOutput(seconds: TimeInterval = 4) async throws {
        stall.request(seconds: seconds)
        try await waitUntil { stall.hasBegun }
        XCTAssertTrue(engine.audioEngine.isRunning)
    }

    func assertPlays(from time: Double, file: StaticString = #filePath, line: UInt = #line) async throws {
        // A start can report a time just before its own, by the few buffers it schedules ahead.
        XCTAssertGreaterThan(engine.currentTime, time - 0.1, file: file, line: line)
        XCTAssertLessThan(engine.currentTime, time + 2, file: file, line: line)
        try await waitUntil { engine.currentTime > time + 0.2 }
    }

    func waitUntil(within limit: Duration = .seconds(30), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + limit
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw SetupError.timedOut
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private static func writeSilence(seconds: Double, to url: URL) throws {
        try write(frames: Int((seconds * 22050).rounded()), to: url) { _ in 0 }
    }

    /// Writes a quarter of a second at each of the levels that `HeardSteps` reads back, from 1 up.
    static func writeSteps(_ count: Int, to url: URL) throws {
        let framesPerStep = 22050 / 4
        try write(frames: count * framesPerStep, to: url) { frame in
            Float(frame / framesPerStep + 1) * HeardSteps.level
        }
    }

    private static func write(frames: Int, to url: URL, sample: (Int) -> Float) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        for frame in 0 ..< frames {
            samples[frame] = sample(frame)
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }

    /// Writes a second at step 16, then silence that is a hole in the file, so that hours of it take no
    /// disk space.
    static func writeStepAndHole(frames: Int64, to url: URL) throws {
        try writeStep(claimedFrames: frames, to: url)
        let file = try FileHandle(forWritingTo: url)
        let written = try file.seekToEnd()
        try file.truncate(atOffset: written + UInt64(frames - 44100))
        try file.close()
    }

    /// Writes 44100 frames of 8-bit mono PCM at step 16, in a file whose header claims `claimedFrames`.
    static func writeStep(claimedFrames: Int64, sampleRate: Double = 44100, to url: URL) throws {
        func bytes(_ value: some FixedWidthInteger) -> Data {
            withUnsafeBytes(of: value.bigEndian) { Data($0) }
        }
        var header = Data("caff".utf8) + bytes(UInt16(1)) + bytes(UInt16(0))
        header += Data("desc".utf8) + bytes(Int64(32))
        header += bytes(sampleRate.bitPattern) + Data("lpcm".utf8) + bytes(UInt32(0))
        // Bytes per packet, frames per packet, channels, bits per channel.
        for value: UInt32 in [1, 1, 1, 8] {
            header += bytes(value)
        }
        // The chunk's size counts its four-byte edit count.
        header += Data("data".utf8) + bytes(claimedFrames + 4) + bytes(UInt32(0))
        // Half of full scale in 8 bits, which is step 16.
        try (header + Data(repeating: 64, count: 44100)).write(to: url)
    }

    func engine(_ engine: any AudioPlaybackEngine, didUpdateTime time: Double) {
        times.append(time)
    }

    func engine(_ engine: any AudioPlaybackEngine, didChangeState state: AudioEnginePlaybackState) {
        states.append(state)
    }

    func engineDidFinishPlaying(_ engine: any AudioPlaybackEngine) {
        finishes += 1
    }

    func engine(_ engine: any AudioPlaybackEngine, silenceSkipStateChanged isSkipping: Bool) {
        isSpeedingUp = isSkipping
    }

    func engine(_ engine: any AudioPlaybackEngine, didSkipSilence duration: TimeInterval) {
        skippedSilences += 1
    }
}

private enum SetupError: Error {
    case didNotPlay, timedOut
}

/// Has no stored properties, so that a live `AVAudioEngine` can take this class.
private final class UnstartableAudioEngine: AVAudioEngine {
    override func start() throws {
        throw SetupError.didNotPlay
    }
}

/// The levels a player node plays, in order, each listed once for as long as it lasts.
private final class HeardSteps: Sendable {
    static let level: Float = 1 / 32

    private let heard = Mutex<[Int]>([])

    /// Without the silence before the first step and after the last. A gap between steps reads as 0.
    var steps: [Int] {
        Array(heard.withLock { $0 }.trimmingPrefix { $0 == 0 }.reversed().trimmingPrefix { $0 == 0 }.reversed())
    }

    /// A pause or a seek can leave a gap, which is no defect there.
    var stepsWithoutGaps: [Int] {
        steps.filter { $0 != 0 }.reduce(into: []) { result, step in
            if step != result.last {
                result.append(step)
            }
        }
    }

    nonisolated func listen(to player: AVAudioPlayerNode) {
        player.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            guard let samples = buffer.floatChannelData?[0] else { return }
            self.heard.withLock { heard in
                for frame in 0 ..< Int(buffer.frameLength) {
                    let step = Int((samples[frame] / Self.level).rounded())
                    if step != heard.last {
                        heard.append(step)
                    }
                }
            }
        }
    }
}

/// Blocks the render thread inside one callback, so the audio engine runs and completes no cycle.
private final class OutputStall: Sendable {
    private struct State {
        var requested: TimeInterval?
        var hasBegun = false
    }

    private let state = Mutex(State())

    var hasBegun: Bool {
        state.withLock { $0.hasBegun }
    }

    func request(seconds: TimeInterval) {
        state.withLock { $0 = State(requested: seconds) }
    }

    nonisolated func makeNode() -> AVAudioSourceNode {
        AVAudioSourceNode { isSilence, _, _, buffers in
            let seconds = self.state.withLock { state -> TimeInterval? in
                guard let seconds = state.requested else { return nil }
                state = State(requested: nil, hasBegun: true)
                return seconds
            }
            if let seconds {
                Thread.sleep(forTimeInterval: seconds)
            }
            isSilence.pointee = true
            for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                memset(buffer.mData, 0, Int(buffer.mDataByteSize))
            }
            return noErr
        }
    }
}

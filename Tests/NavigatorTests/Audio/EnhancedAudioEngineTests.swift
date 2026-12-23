//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import AVFoundation
@testable import ReadiumNavigator
import Synchronization
import Testing

/// An output whose route was lost can report itself running and render nothing. AVFAudio's own wait
/// for it raises an exception after five seconds, so these stalls end sooner: a start that uses that
/// wait plays late here, and fails an assertion instead of ending the test process.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct EnhancedAudioEngineTests {
    /// The positive control for the stalled starts: the same file plays, from the time it was given.
    @Test func playsFromTheSeekedTime() async throws {
        let fixture = try await EngineFixture()
        await fixture.engine.seek(to: 10)

        fixture.engine.play()

        #expect(fixture.engine.state == .playing)
        #expect((9.9 ..< 12).contains(fixture.engine.currentTime))
        try await fixture.waitUntil { fixture.engine.currentTime > 10.2 }
    }

    @Test func aPlayWhoseOutputRendersNothingEndsPaused() async throws {
        let fixture = try await EngineFixture()
        fixture.engine.play()
        try #require(fixture.engine.state == .playing)
        fixture.engine.pause()
        await fixture.engine.seek(to: 10)
        try await fixture.stallOutput()

        fixture.engine.play()

        #expect(fixture.engine.state == .paused)
        #expect(fixture.engine.currentTime == 10)
        #expect(fixture.states.last == .paused)
    }

    @Test func aSeekWhilePlayingWhoseOutputRendersNothingEndsPaused() async throws {
        let fixture = try await EngineFixture()
        fixture.engine.play()
        try #require(fixture.engine.state == .playing)
        try await fixture.stallOutput()

        await fixture.engine.seek(to: 10)

        #expect(fixture.engine.state == .paused)
        #expect(fixture.engine.currentTime == 10)
        #expect(fixture.states.last == .paused)
    }

    @Test func playsAgainOnceTheOutputRenders() async throws {
        let fixture = try await EngineFixture()
        fixture.engine.play()
        try #require(fixture.engine.state == .playing)
        fixture.engine.pause()
        await fixture.engine.seek(to: 10)
        try await fixture.stallOutput()
        fixture.engine.play()
        try #require(fixture.engine.state == .paused)

        fixture.engine.play()

        #expect(fixture.engine.state == .playing)
        try await fixture.waitUntil { fixture.engine.currentTime > 10.2 }
    }
}

@MainActor
private final class EngineFixture: AudioPlaybackEngineDelegate {
    let engine = EnhancedAudioEngine()
    private(set) var states: [AudioEnginePlaybackState] = []
    private let stall = OutputStall()
    private let fileURL: URL

    init() async throws {
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
        try Self.writeSilence(seconds: 30, to: fileURL)
        engine.volume = 0
        engine.delegate = self

        try await engine.load(AVURLAsset(url: fileURL), originalFileURL: fileURL)
        // After the load, which disconnects every input of the main mixer.
        let mixer = engine.audioEngine.mainMixerNode
        let node = stall.makeNode()
        engine.audioEngine.attach(node)
        engine.audioEngine.connect(node, to: mixer, fromBus: 0, toBus: mixer.nextAvailableInputBus, format: nil)
    }

    isolated deinit {
        engine.stop()
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Holds the next render cycle for longer than a start waits for one.
    func stallOutput() async throws {
        engine.outputWait = .milliseconds(500)
        stall.request()
        try await waitUntil { self.stall.isHolding }
        #expect(engine.audioEngine.isRunning)
    }

    func waitUntil(_ condition: () -> Bool) async throws {
        while !condition() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private static func writeSilence(seconds: Double, to url: URL) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 1))
        let frames = AVAudioFrameCount(seconds * format.sampleRate)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }

    func engine(_ engine: any AudioPlaybackEngine, didUpdateTime time: Double) {}

    func engine(_ engine: any AudioPlaybackEngine, didChangeState state: AudioEnginePlaybackState) {
        states.append(state)
    }

    func engineDidFinishPlaying(_ engine: any AudioPlaybackEngine) {}
}

/// Blocks the render thread for one cycle, so the engine runs and completes none.
private final class OutputStall: Sendable {
    private enum Phase {
        case rendering, requested, holding
    }

    private let phase = Mutex(Phase.rendering)

    var isHolding: Bool {
        phase.withLock { $0 == .holding }
    }

    func request() {
        phase.withLock { $0 = .requested }
    }

    nonisolated func makeNode() -> AVAudioSourceNode {
        AVAudioSourceNode { isSilence, _, _, buffers in
            let holds = self.phase.withLock { phase in
                guard phase == .requested else { return false }
                phase = .holding
                return true
            }
            if holds {
                Thread.sleep(forTimeInterval: 2)
                self.phase.withLock { $0 = .rendering }
            }
            isSilence.pointee = true
            for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                memset(buffer.mData, 0, Int(buffer.mDataByteSize))
            }
            return noErr
        }
    }
}

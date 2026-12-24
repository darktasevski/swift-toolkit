//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import AVFoundation
import os
@testable import ReadiumNavigator
import ReadiumShared
import Testing

/// A system voice lookup waits on the speech daemon, which can take over a minute to answer. The
/// engine makes it off the main thread, so a reader that starts read-aloud stays responsive.
@MainActor
struct AVTTSEngineVoiceLookupTests {
    @Test
    func anUtteranceCancelledDuringItsVoiceLookupIsNeverCreated() async {
        let lookup = RecordedLookup(cancelsCaller: true)
        let delegate = RecordingEngineDelegate()
        let engine = AVTTSEngine(delegate: delegate, synthesizer: FinishingSpeechSynthesizer(), lookUpVoice: lookup.run)
        let speaking = Task {
            await engine.speak(
                TTSUtterance(text: "A sentence.", delay: 0, voiceOrLanguage: .right(Language(code: .bcp47("en-GB")))),
                onSpeakRange: { _ in }
            )
        }
        lookup.caller.withLock { $0 = speaking }

        _ = await speaking.value

        #expect(lookup.calls == [.init(request: .language("en-GB"), onMainThread: false)])
        #expect(delegate.utterances == 0)
    }

    @Test
    func anUtteranceSpeaksWithTheVoiceItsLookupFound() async {
        let voice = AVSpeechSynthesisVoice()
        let synthesizer = FinishingSpeechSynthesizer()
        let engine = AVTTSEngine(synthesizer: synthesizer, lookUpVoice: { _ in voice })

        _ = await engine.speak(
            TTSUtterance(text: "A sentence.", delay: 0, voiceOrLanguage: .right(Language(code: .bcp47("en-GB")))),
            onSpeakRange: { _ in }
        )

        #expect(synthesizer.spokenVoices.count == 1)
        #expect(synthesizer.spokenVoices.first === voice)
    }

    @Test
    func aSavedVoiceIsLookedUpOffTheMainThread() async {
        let lookup = RecordedLookup(cancelsCaller: false)
        let engine = AVTTSEngine(synthesizer: FinishingSpeechSynthesizer(), lookUpVoice: lookup.run)

        let voice = await engine.voiceWithIdentifier("test.voice")

        #expect(voice == nil)
        #expect(lookup.calls == [.init(request: .identifier("test.voice"), onMainThread: false)])
    }
}

/// Finds no voice, and records each request and the thread it ran on.
private final class RecordedLookup: Sendable {
    struct Call: Equatable {
        let request: AVTTSEngine.VoiceRequest
        let onMainThread: Bool
    }

    let caller = OSAllocatedUnfairLock<Task<Result<Void, TTSError>, Never>?>(uncheckedState: nil)
    private let cancelsCaller: Bool
    private let recorded = OSAllocatedUnfairLock<[Call]>(initialState: [])

    init(cancelsCaller: Bool) {
        self.cancelsCaller = cancelsCaller
    }

    var calls: [Call] {
        recorded.withLock { $0 }
    }

    var run: AVTTSEngine.VoiceLookup {
        { request in
            self.recorded.withLock { $0.append(Call(request: request, onMainThread: Thread.isMainThread)) }
            if self.cancelsCaller {
                self.caller.withLock { $0?.cancel() }
            }
            return nil
        }
    }
}

private final class RecordingEngineDelegate: AVTTSEngineDelegate {
    private(set) var utterances = 0

    func avTTSEngine(_: AVTTSEngine, didCreateUtterance _: AVSpeechUtterance) {
        utterances += 1
    }
}

/// Speaks nothing, and reports each utterance as started and finished the way the system does.
private final class FinishingSpeechSynthesizer: AVSpeechSynthesizer {
    private(set) var spokenVoices: [AVSpeechSynthesisVoice?] = []

    override func speak(_ utterance: AVSpeechUtterance) {
        spokenVoices.append(utterance.voice)
        delegate?.speechSynthesizer?(self, didStart: utterance)
        delegate?.speechSynthesizer?(self, didFinish: utterance)
    }
}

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
        let speaking = Task { await engine.speak(utterance(.right(english)), onSpeakRange: { _ in }) }
        lookup.caller.withLock { $0 = speaking }

        _ = await speaking.value

        #expect(lookup.calls == [.init(request: .language("en-GB"), onMainThread: false)])
        #expect(delegate.utterances == 0)
    }

    /// The caller is cancelled while the host decides, and the host admits speech all the same.
    @Test
    func anUtteranceCancelledWhileTheHostDecidesIsNotSpoken() async {
        let caller = OSAllocatedUnfairLock<Task<Result<Void, TTSError>, Never>?>(uncheckedState: nil)
        let synthesizer = FinishingSpeechSynthesizer()
        let engine = AVTTSEngine(
            synthesizer: synthesizer,
            lookUpVoice: { _ in nil },
            admitsSpeech: {
                caller.withLock { $0?.cancel() }
                return true
            }
        )
        let speaking = Task { await engine.speak(utterance(.right(english)), onSpeakRange: { _ in }) }
        caller.withLock { $0 = speaking }

        _ = await speaking.value

        #expect(synthesizer.spokenVoices.isEmpty)
    }

    /// The host stops admitting speech while the lookup runs, as an app lock does.
    @Test
    func anUtteranceRefusedAfterItsVoiceLookupIsNotSpoken() async {
        let admits = OSAllocatedUnfairLock(initialState: true)
        let synthesizer = FinishingSpeechSynthesizer()
        let engine = AVTTSEngine(
            synthesizer: synthesizer,
            lookUpVoice: { _ in
                admits.withLock { $0 = false }
                return nil
            },
            admitsSpeech: { admits.withLock { $0 } }
        )

        _ = await engine.speak(utterance(.right(english)), onSpeakRange: { _ in })

        #expect(synthesizer.spokenVoices.isEmpty)
    }

    /// The voice the user chose is looked up by its identifier, not by its language.
    @Test(arguments: [true, false])
    func anUtteranceSpeaksWithTheVoiceItsLookupFound(isChosen: Bool) async {
        let voice = AVSpeechSynthesisVoice()
        let requests = OSAllocatedUnfairLock<[AVTTSEngine.VoiceRequest]>(initialState: [])
        let synthesizer = FinishingSpeechSynthesizer()
        let engine = AVTTSEngine(synthesizer: synthesizer, lookUpVoice: { request in
            requests.withLock { $0.append(request) }
            return voice
        })
        let chosen = TTSVoice(
            identifier: "test.voice",
            language: english,
            name: "Test voice",
            gender: .unspecified,
            quality: nil
        )

        _ = await engine.speak(utterance(isChosen ? .left(chosen) : .right(english)), onSpeakRange: { _ in })

        #expect(requests.withLock { $0 } == [isChosen ? .identifier("test.voice") : .language("en-GB")])
        #expect(synthesizer.spokenVoices.count == 1)
        #expect(synthesizer.spokenVoices.allSatisfy { $0 === voice })
    }

    @Test
    func aSavedVoiceIsLookedUpOffTheMainThread() async {
        let lookup = RecordedLookup(cancelsCaller: false)
        let engine = AVTTSEngine(synthesizer: FinishingSpeechSynthesizer(), lookUpVoice: lookup.run)

        let voice = await engine.voiceWithIdentifier("test.voice")

        #expect(voice == nil)
        #expect(lookup.calls == [.init(request: .identifier("test.voice"), onMainThread: false)])
    }

    @Test
    func aSavedVoiceThatIsInstalledIsFound() async {
        let installed = AVSpeechSynthesisVoice()
        let engine = AVTTSEngine(synthesizer: FinishingSpeechSynthesizer(), lookUpVoice: { _ in installed })

        let voice = await engine.voiceWithIdentifier("test.voice")

        #expect(voice != nil)
    }

    private let english = Language(code: .bcp47("en-GB"))

    private func utterance(_ voiceOrLanguage: Either<TTSVoice, Language>) -> TTSUtterance {
        TTSUtterance(text: "A sentence.", delay: 0, voiceOrLanguage: voiceOrLanguage)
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

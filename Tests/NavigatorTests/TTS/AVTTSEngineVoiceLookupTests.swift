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
    /// The caller is cancelled during the lookup, so the test never reaches the real synthesizer.
    @Test
    func anUtteranceCancelledDuringItsVoiceLookupIsNeverCreated() async {
        let lookup = RecordedLookup(cancelsCaller: true)
        let delegate = RecordingEngineDelegate()
        let engine = AVTTSEngine(delegate: delegate, lookUpVoice: lookup.run)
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
    func aSavedVoiceIsLookedUpOffTheMainThread() async {
        let lookup = RecordedLookup(cancelsCaller: false)
        let engine = AVTTSEngine(delegate: nil, lookUpVoice: lookup.run)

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

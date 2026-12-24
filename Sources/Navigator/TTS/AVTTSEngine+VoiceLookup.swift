//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import AVFoundation
import Foundation
import ReadiumShared

extension AVTTSEngine {
    /// The voice to look up: one the user chose, or the system's default for a language.
    enum VoiceRequest: Equatable, Sendable {
        case identifier(String)
        case language(String)

        init(_ voiceOrLanguage: Either<TTSVoice, Language>) {
            switch voiceOrLanguage {
            case let .left(voice):
                self = .identifier(voice.identifier)
            case let .right(language):
                self = .language(language.code.bcp47)
            }
        }
    }

    typealias VoiceLookup = @Sendable (VoiceRequest) -> AVSpeechSynthesisVoice?

    nonisolated static let systemVoice: VoiceLookup = { request in
        switch request {
        case let .identifier(identifier):
            return AVSpeechSynthesisVoice(identifier: identifier)
        case let .language(language):
            return AVSpeechSynthesisVoice(language: language)
        }
    }

    /// Finds a voice without holding the main thread, or a cooperative-pool one, while the speech
    /// daemon answers. The lookup cannot be interrupted: a cancelled caller still waits for it.
    func findVoice(_ request: VoiceRequest) async -> AVSpeechSynthesisVoice? {
        await withCheckedContinuation { continuation in
            Self.voiceLookupQueue.async { [lookUpVoice] in
                continuation.resume(returning: lookUpVoice(request))
            }
        }
    }

    /// Shared by every engine, so lookups stuck on the daemon hold one thread, not one each.
    private nonisolated static let voiceLookupQueue = DispatchQueue(
        label: "org.readium.swift-toolkit.navigator.AVTTSEngine.voiceLookup",
        qos: .userInitiated,
        autoreleaseFrequency: .workItem
    )
}

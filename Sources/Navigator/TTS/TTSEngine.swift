//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumShared

/// A text-to-speech engine synthesizes text utterances (e.g. sentence).
///
/// Implement this interface to support third-party engines with
/// ``PublicationSpeechSynthesizer``.
@MainActor
public protocol TTSEngine: AnyObject {
    /// List of available synthesizer voices.
    var availableVoices: [TTSVoice] { get }

    /// Returns the voice with given identifier, if it exists.
    ///
    /// Asynchronous because finding a voice can wait on another process.
    func voiceWithIdentifier(_ identifier: String) async -> TTSVoice?

    /// Synthesizes the given `utterance` and returns its status.
    ///
    /// `onSpeakRange` is called repeatedly, on the main actor, while the engine plays portions
    /// (e.g. words) of the utterance. When the calling task is cancelled the engine stops and
    /// returns; the synthesizer starts its next utterance only once it has.
    func speak(
        _ utterance: TTSUtterance,
        onSpeakRange: @escaping (Range<String.Index>) -> Void
    ) async -> Result<Void, TTSError>
}

public extension TTSEngine {
    func voiceWithIdentifier(_ identifier: String) async -> TTSVoice? {
        availableVoices.first { $0.identifier == identifier }
    }
}

public enum TTSError: Error {
    /// Tried to synthesize an utterance with an unsupported language.
    case languageNotSupported(language: Language, cause: Error?)

    /// Other engine-specific errors.
    case other(Error)
}

/// An utterance is an arbitrary text (e.g. sentence) that can be synthesized by the TTS engine.
public struct TTSUtterance {
    /// Text to be spoken.
    public let text: String

    /// Delay before speaking the utterance, in seconds.
    public let delay: TimeInterval

    /// Either an explicit voice or the language of the text. If a language is provided, the default voice for this
    /// language will be used.
    public let voiceOrLanguage: Either<TTSVoice, Language>

    public var language: Language {
        switch voiceOrLanguage {
        case let .left(voice):
            return voice.language
        case let .right(language):
            return language
        }
    }
}

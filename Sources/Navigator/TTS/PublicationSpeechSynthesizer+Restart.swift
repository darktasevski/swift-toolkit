//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import ReadiumShared

extension PublicationSpeechSynthesizer {
    /// Index of the utterance a start from `locator` resumes at, among the utterances of the first
    /// content element the iterator returned for it.
    ///
    /// A saved utterance locator names its sentence by its resource and `Locator.Text`: the
    /// tokenizer gives each sentence its highlight and the surrounding context. Any locator that
    /// matches no utterance starts at the element.
    static func resumeIndex(from locator: Locator?, in utterances: [Utterance]) -> Int {
        guard let locator else {
            return 0
        }
        return utterances.firstIndex {
            $0.locator.href.isEquivalentTo(locator.href) && $0.locator.text == locator.text
        } ?? 0
    }
}

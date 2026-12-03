//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import ReadiumShared

enum PDFUtteranceLocation {
    private static let sentenceIndexKey = "pdfSpeechSentenceIndex"

    static func indexed(
        _ utterances: [PublicationSpeechSynthesizer.Utterance],
        in page: Locator
    ) -> [PublicationSpeechSynthesizer.Utterance] {
        guard page.mediaType.matches(.pdf), page.locations.page != nil else {
            return utterances
        }

        return utterances.enumerated().map { index, utterance in
            .init(
                text: utterance.text,
                locator: utterance.locator.copy(locations: {
                    $0.otherLocations[sentenceIndexKey] = .integer(index)
                }),
                language: utterance.language
            )
        }
    }

    static func resumeIndex(
        from start: Locator?,
        in utterances: [PublicationSpeechSynthesizer.Utterance]
    ) -> Int {
        guard
            let start, start.mediaType.matches(.pdf),
            let page = start.locations.page,
            let index = start.locations.otherLocations[sentenceIndexKey]?.integer,
            utterances.indices.contains(index)
        else {
            return 0
        }

        // Check the text context in case a tokenizer or PDF change moved the sentence.
        let candidate = utterances[index].locator
        guard candidate.href == start.href, candidate.locations.page == page, candidate.text == start.text else {
            return 0
        }
        return index
    }
}

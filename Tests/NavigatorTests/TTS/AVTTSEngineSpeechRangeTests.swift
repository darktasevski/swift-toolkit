//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
@testable import ReadiumNavigator
import Testing

struct AVTTSEngineSpeechRangeTests {
    @Test
    func convertsUTF16WordRangeInASentenceWithCombiningMarks() {
        let word = "re\u{301}sume\u{301}"
        let sentence = "\(word)."
        let characterRange = (sentence as NSString).range(of: word)

        let range = AVTTSEngine.speechRange(characterRange, in: sentence)

        #expect(range.map { String(sentence[$0]) } == word)
    }
}

//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumNavigator
import ReadiumShared
import XCTest

/// How Readium CSS finds the tags it edits in a chapter, which a book controls.
final class ReadiumCSSSearchTests: XCTestCase {
    private let css = ReadiumCSS(
        layout: CSSLayout(language: Language(code: .bcp47("en"))),
        baseURL: HTTPURL(string: "https://readium/assets/")!
    )

    /// A search that starts over from each tag, or from each space inside one, takes seconds of
    /// processor time on these pages; one pass takes milliseconds.
    func testTheSearchTimeStaysInProportionToThePage() throws {
        func page(body: String) -> String {
            "<html><head></head>\(body)</html>"
        }
        let pages = [
            ("tags that never close", String(repeating: "<html <head <body ", count: 2000)),
            ("tags in a comment", page(body: "<!--" + String(repeating: "<body ", count: 6000) + "--><body></body>")),
            ("one tag with a long gap", page(body: "<body" + String(repeating: " ", count: 8000) + "></body>")),
        ]
        for (name, page) in pages {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            _ = try css.inject(in: page)
            let milliseconds = (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1_000_000
            XCTAssertLessThan(milliseconds, 500, name)
        }
    }

    func testAnUnclosedTagIsNotEdited() {
        XCTAssertNil(HTMLElement.head.locate(.start, in: "<html><head"))
        XCTAssertNil(HTMLElement.head.locate(.attributes, in: "<html><head <head "))
        XCTAssertFalse(HTMLElement.html.hasAttribute(anyOf: ["lang"], in: "<html lang='fr'"))
    }

    /// U+0600 forms one character with the `>` after it.
    func testATagWhoseEndJoinsTheCharacterBeforeItIsEdited() {
        let page = "<html><head data-a=\u{0600}></head></html>"
        XCTAssertEqual(HTMLElement.head.locate(.start, in: page), page.range(of: "</head>")?.lowerBound)
    }

    /// HTML allows a raw `<` in an attribute value.
    func testATagWithALessThanSignInAnAttributeIsEdited() throws {
        let page = "<html data-a='1<2'><head data-a='1<2'></head><body></body></html>"
        let edited = try css.inject(in: page)

        XCTAssertTrue(edited.contains("<head data-a='1<2'><link "), edited)
        XCTAssertTrue(edited.hasPrefix("<html xml:lang=\"en\" dir=\"ltr\" style="), edited)
    }

    func testTheDirAttributeIsRemovedFromEachRootTagOnly() {
        let rows = [
            ("<html dir=\"rtl\"><body class='a' dir='ltr' id='b'>", "<html><body class='a' id='b'>"),
            ("<HTML\n dir=\"\"><body>", "<HTML\n><body>"),
            ("<html a='1<2' dir='rtl'><p dir='rtl'>é</p>", "<html a='1<2'><p dir='rtl'>é</p>"),
            ("<html xdir='rtl'><body dir='a b'>", "<html xdir='rtl'><body dir='a b'>"),
        ]
        for (page, expected) in rows {
            XCTAssertEqual(css.willInject(in: page), expected)
        }
    }
}

//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import ReadiumShared
@testable import ReadiumStreamer
import Testing

/// A manifest item that an earlier spine item names as its `fallback` and that the spine also puts
/// in the reading order keeps its own spine position (EPUB 3.3 § 5.7.2), whatever the itemref order.
struct OPFParserSpineFallbackTests {
    let fixtures = Fixtures(path: "OPF")

    @Test func aFallbackTheSpineAlsoPlacesKeepsItsOwnPosition() throws {
        let sut = try parse("fallback-also-in-spine")

        #expect(sut.readingOrder == [
            Link(href: "EPUB/chapter1.xhtml", mediaType: .xhtml),
            Link(href: "EPUB/chapter2.xhtml", mediaType: .xhtml),
            Link(href: "EPUB/chapter3.xhtml", mediaType: .xhtml),
        ])
        #expect(sut.resources.isEmpty)
    }

    @Test func aBitmapFallbackTheSpineAlsoPlacesIsNotSwappedIn() throws {
        let sut = try parse("fallback-bitmap-also-in-spine")

        #expect(sut.readingOrder == [
            Link(href: "EPUB/page1.xhtml", mediaType: .xhtml),
            Link(href: "EPUB/page2.jpg", mediaType: .jpeg),
        ])
        #expect(sut.resources.isEmpty)
        #expect(!sut.metadata.conformsTo.contains(.divina))
    }

    /// A non-linear itemref puts nothing in the reading order, so its item is still the earlier
    /// item's alternate.
    @Test func aNonLinearFallbackIsStillAnAlternate() throws {
        let sut = try parse("fallback-non-linear-in-spine")

        #expect(sut.readingOrder == [
            Link(
                href: "EPUB/chapter1.xhtml",
                mediaType: .xhtml,
                alternates: [Link(href: "EPUB/chapter2.xhtml", mediaType: .xhtml)]
            ),
            Link(href: "EPUB/chapter3.xhtml", mediaType: .xhtml),
        ])
        #expect(sut.resources.isEmpty)
    }

    private func parse(_ name: String) throws -> OPFParser.Package {
        try OPFParser(
            baseURL: #require(RelativeURL(path: "EPUB/content.opf")),
            data: fixtures.data(at: "\(name).opf"),
            displayOptionsData: nil,
            encryptions: [:]
        ).parsePublication()
    }
}

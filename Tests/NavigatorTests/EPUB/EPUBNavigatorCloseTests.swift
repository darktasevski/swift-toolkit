//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
@testable import ReadiumNavigator
import ReadiumShared
import Testing

/// A closed EPUB navigator asks its publication for nothing, including the
/// reads it makes outside a web-view request.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct EPUBNavigatorCloseTests {
    /// The note read while open is the positive control: the same call reads the resource.
    @Test func aNotePopupReadsNothingOnceTheNavigatorIsClosed() async throws {
        let container = RecordingContainer(resources: [
            "chapter.xhtml": "<html><body><p>Text</p></body></html>",
            "notes.xhtml": "<html><body><aside id='n1'>A note</aside></body></html>",
        ])
        let publication = Publication(
            manifest: Manifest(
                metadata: Metadata(title: "Notes"),
                readingOrder: [Link(href: "chapter.xhtml", mediaType: .xhtml)]
            ),
            container: container
        )
        let navigator = try EPUBNavigatorViewController(publication: publication, initialLocation: nil, config: .init())
        let anchor = "<a epub:type=\"noteref\" href=\"notes.xhtml#n1\">1</a>"

        let whileOpen = await navigator.getNoteData(anchor: anchor, href: "notes.xhtml#n1")
        #expect(whileOpen != nil)
        let asked = container.asked

        await navigator.close()
        let afterClose = await navigator.getNoteData(anchor: anchor, href: "notes.xhtml#n1")

        #expect(afterClose == nil)
        #expect(container.asked == asked)
    }
}

/// Serves fixed documents and records each resource it was asked for.
private final class RecordingContainer: Container, @unchecked Sendable {
    private let resources: [String: String]
    private(set) var asked: [String] = []

    init(resources: [String: String]) {
        self.resources = resources
    }

    let sourceURL: AbsoluteURL? = nil

    var entries: Set<AnyURL> {
        Set(resources.keys.compactMap { AnyURL(string: $0) })
    }

    subscript(url: any URLConvertible) -> (any Resource)? {
        let path = url.anyURL.string
        asked.append(path)
        return resources[path].map { DataResource(string: $0) }
    }
}

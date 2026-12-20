//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import PDFKit
@testable import ReadiumNavigator
@testable import ReadiumShared
import Testing
import UIKit

/// A closed PDF navigator that is still on screen holds no document, and its
/// close returns only once no document is being opened: a host releases the
/// publication's file after it. A document service that never answers would
/// hang the run, so the test is bounded.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PDFNavigatorCloseTests {
    @Test func theCloseWaitsForADocumentBeingOpenedAndShowsNone() async throws {
        let gate = Gate()
        let service = GatedDocumentService(gate: gate)
        let href = try #require(AnyURL(string: "publication.pdf"))
        let publication = Publication(
            manifest: Manifest(
                metadata: Metadata(conformsTo: [.pdf], title: "Test"),
                readingOrder: [Link(href: href.string, mediaType: .pdf)]
            ),
            servicesBuilder: PublicationServicesBuilder(setup: {
                $0.setPDFDocumentServiceFactory { _ in service }
            })
        )
        let navigator = try PDFNavigatorViewController(publication: publication, initialLocation: nil)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        window.rootViewController = navigator
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        _ = navigator.view
        try await waitUntil { gate.entered == 1 }

        var returned = false
        let close = Task {
            await navigator.close()
            returned = true
        }
        await settle()
        #expect(!returned)

        gate.open()
        await close.value
        #expect(navigator.pdfView?.document == nil)
        await settle()
        #expect(navigator.pdfView?.document == nil)
        #expect(await service.removals == 1)
    }
}

/// Answers `cachedDocument` with a document once its gate opens.
private actor GatedDocumentService: PDFDocumentService {
    private let gate: Gate
    private let document: PDFKit.PDFDocument
    private(set) var removals = 0

    init(gate: Gate) {
        self.gate = gate
        let document = PDFKit.PDFDocument()
        document.insert(PDFPage(), at: 0)
        self.document = document
    }

    func openDocument<HREF: URLConvertible>(at _: HREF) async throws -> ReadiumShared.PDFDocument {
        document
    }

    func cachedDocument<HREF: URLConvertible>(at _: HREF) async -> ReadiumShared.PDFDocument? {
        await gate.wait()
        return document
    }

    func setCachedDocument<HREF: URLConvertible>(_: ReadiumShared.PDFDocument?, at _: HREF) async {}

    func removeCachedDocuments() async {
        removals += 1
    }
}

/// Holds its callers until opened.
@MainActor
private final class Gate {
    private(set) var entered = 0
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        entered += 1
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let resumed = waiters
        waiters = []
        resumed.forEach { $0.resume() }
    }
}

@MainActor
private func settle() async {
    for _ in 0 ..< 50 {
        await Task.yield()
    }
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    var polls = 0
    while !condition(), polls < 200 {
        try await Task.sleep(nanoseconds: 10_000_000)
        polls += 1
    }
    #expect(condition())
}

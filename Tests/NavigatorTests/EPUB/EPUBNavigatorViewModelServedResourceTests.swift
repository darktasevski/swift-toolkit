//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@_spi(Testing) @testable import ReadiumNavigator
import ReadiumShared
import Synchronization
import WebKit
import XCTest

@MainActor final class EPUBNavigatorViewModelServedResourceTests: XCTestCase {
    func testServingUsesClosedDocumentKindForRepairAndReturnsResolvedMediaType() async throws {
        let xhtmlHREF = RelativeURL(path: "chapter.xhtml")!
        let htmlHREF = RelativeURL(path: "chapter.html")!
        let binaryHREF = RelativeURL(path: "resource.unknown")!
        let links = [
            Link(href: xhtmlHREF.string, mediaType: .xhtml),
            Link(href: htmlHREF.string),
            Link(href: binaryHREF.string),
        ]
        let container = CompositeContainer([
            SingleResourceContainer(
                resource: DataResource(string: "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head></head><body>XHTML</body></html>"),
                at: xhtmlHREF.anyURL
            ),
            SingleResourceContainer(
                resource: DataResource(string: "<!doctype html><html><head></head><body>HTML</body></html>"),
                at: htmlHREF.anyURL
            ),
            SingleResourceContainer(
                resource: DataResource(data: Data([0x00, 0x01, 0x02])),
                at: binaryHREF.anyURL
            ),
        ])
        let publication = Publication(
            manifest: Manifest(
                metadata: Metadata(title: "Served resource policy test"),
                readingOrder: links
            ),
            container: container
        )
        let repairSpy = NavigatorRepairSpy()
        let viewModel = EPUBNavigatorViewModel(
            publication: publication,
            readingOrder: links,
            config: .init(xhtmlRepairTransform: { href, data in
                await repairSpy.repair(href: href, data: data)
            })
        )

        let optionalXHTMLResponse = await viewModel.serve(href: xhtmlHREF)
        let xhtmlResponse = try XCTUnwrap(optionalXHTMLResponse)
        XCTAssertEqual(xhtmlResponse.1.string, "application/xhtml+xml;charset=UTF-8")
        _ = try await xhtmlResponse.0.read().get()

        let optionalHTMLResponse = await viewModel.serve(href: htmlHREF)
        let htmlResponse = try XCTUnwrap(optionalHTMLResponse)
        XCTAssertEqual(htmlResponse.1, .html)
        _ = try await htmlResponse.0.read().get()

        let optionalBinaryResponse = await viewModel.serve(href: binaryHREF)
        let binaryResponse = try XCTUnwrap(optionalBinaryResponse)
        XCTAssertEqual(binaryResponse.1, .binary)
        _ = try await binaryResponse.0.read().get()

        let repairedHREFs = await repairSpy.repairedHREFs
        XCTAssertEqual(repairedHREFs, [xhtmlHREF, htmlHREF])
    }

    // MARK: - Content-Security-Policy

    /// The policy the offline-reading spec measured, written out so a change to the served header
    /// has to be made here as well.
    private static let publicationContentSecurityPolicy =
        "default-src readium: data:; style-src readium: data: 'unsafe-inline'; script-src 'unsafe-eval'; "
            + "connect-src 'none'; form-action 'none'; object-src readium:; base-uri 'none'; frame-src readium:"

    /// The stylesheet waits are handed the sources the served policy names, and none for a
    /// publication served from its own base URL, which carries no policy.
    func testTheStylesheetWaitsAreHandedThePolicysSourcesOnlyWhereItApplies() {
        let served = makeViewModel(documents: [
            ServedDocument(href: "chapter.html", mediaType: .html, content: Self.html(body: "<p>Chapter</p>")),
        ])
        XCTAssertEqual(served.publicationStylesheetSources, ["readium:", "data:"])

        let chapter = Link(href: "chapter.html", mediaType: .html)
        let remote = EPUBNavigatorViewModel(
            publication: Publication(manifest: Manifest(
                metadata: Metadata(title: "Remote publication"),
                links: [Link(href: "https://example.invalid/book/manifest.json", rels: [.`self`])],
                readingOrder: [chapter]
            )),
            readingOrder: [chapter],
            config: .init()
        )
        XCTAssertNotNil(remote.publicationBaseURL)
        XCTAssertNil(remote.publicationStylesheetSources)
    }

    func testEveryPublicationResponseCarriesTheContentSecurityPolicy() async throws {
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.xhtml", mediaType: .xhtml, content: Self.xhtml(body: "<p>Chapter</p>")),
            ServedDocument(href: "chapter.html", mediaType: .html, content: Self.html(body: "<p>Chapter</p>")),
            ServedDocument(href: "style.css", mediaType: .css, content: "p { margin: 0 }"),
        ])

        for href in ["chapter.xhtml", "chapter.html", "style.css"] {
            let response = try await respond(to: publicationURL(href, in: viewModel), from: viewModel)
            XCTAssertEqual(response.statusCode, 200, href)
            XCTAssertEqual(
                response.value(forHTTPHeaderField: "Content-Security-Policy"),
                Self.publicationContentSecurityPolicy,
                href
            )
        }
    }

    /// WebKit reads media in byte ranges; a partial response is served by its own path. Only a
    /// resource of known length, such as a file, is served in ranges.
    func testAPartialPublicationResponseCarriesTheContentSecurityPolicy() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("style.css")
        try Data("p { margin: 0 } body { margin: 0 }".utf8).write(to: fileURL)
        let viewModel = try makeViewModel(documents: [
            ServedDocument(href: "style.css", mediaType: .css, resource: FileResource(file: XCTUnwrap(FileURL(url: fileURL)))),
        ])
        var request = try URLRequest(url: publicationURL("style.css", in: viewModel))
        request.setValue("bytes=0-9", forHTTPHeaderField: "Range")

        let response = try await respond(to: request, from: viewModel)

        XCTAssertEqual(response.statusCode, 206)
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Security-Policy"), Self.publicationContentSecurityPolicy)
    }

    /// The asset route serves the navigator's own scripts and styles, which the policy would refuse.
    func testAnAssetResponseCarriesNoContentSecurityPolicy() async throws {
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.html", mediaType: .html, content: Self.html(body: "<p>Chapter</p>")),
        ])
        let assetURL = viewModel.assetsBaseURL.url.appendingPathComponent("scripts/readium-reflowable.js")

        let response = try await respond(to: assetURL, from: viewModel)

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.value(forHTTPHeaderField: "Access-Control-Allow-Origin"), "*")
        XCTAssertNil(response.value(forHTTPHeaderField: "Content-Security-Policy"))
    }

    // MARK: - Encoding

    /// A reflowable chapter is read in its own encoding and served as UTF-8, and the response says so,
    /// whatever the chapter declares. A resource the navigator does not edit keeps its type.
    func testAChapterInAnyEncodingIsServedAsUTF8() async throws {
        func xml(_ encoding: String) -> String {
            #"<?xml version="1.0" encoding="\#(encoding)"?><html xmlns="http://www.w3.org/1999/xhtml"><head><title>T</title></head><body><p>café Ł</p></body></html>"#
        }
        let markup = "<!doctype html><html><head><title>T</title></head><body><p>café</p></body></html>"
        let rows: [(name: String, mediaType: MediaType, data: Data?, text: String)] = [
            ("UTF-8 with no declaration", .html, markup.data(using: .utf8), "café"),
            ("UTF-16 with a byte order mark", .xhtml, xml("UTF-16").data(using: .utf16), "café Ł"),
            ("UTF-16 without one", .xhtml, xml("UTF-16").data(using: .utf16LittleEndian), "café Ł"),
            ("ISO 8859-2, declared", .xhtml, xml("ISO-8859-2").data(using: .isoLatin2), "café Ł"),
            ("Windows-1252 with no declaration", .html, markup.data(using: .windowsCP1252), "café"),
        ]
        for row in rows {
            let viewModel = try makeViewModel(documents: [
                ServedDocument(href: "chapter", mediaType: row.mediaType, data: XCTUnwrap(row.data, row.name)),
            ])
            let href = try XCTUnwrap(RelativeURL(path: "chapter"))
            let optionalResponse = await viewModel.serve(href: href)
            let served = try await XCTUnwrap(optionalResponse).0.read().get()
            XCTAssertTrue(String(decoding: served, as: UTF8.self).contains("<p>\(row.text)</p>"), row.name)

            let response = try await respond(to: publicationURL("chapter", in: viewModel), from: viewModel)
            XCTAssertEqual(
                response.value(forHTTPHeaderField: "Content-Type"),
                "\(row.mediaType.string);charset=UTF-8",
                row.name
            )
        }

        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "style.css", mediaType: MediaType("text/css;charset=iso-8859-1")!, content: "p { margin: 0 }"),
        ])
        let response = try await respond(to: publicationURL("style.css", in: viewModel), from: viewModel)
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Type"), "text/css;charset=ISO-8859-1")
    }

    // MARK: - Repair

    /// The host's repair runs where the resource is read, never on the main actor, so a long
    /// chapter does not hold up the reader's interface. Fixed layout, so that no Readium CSS step,
    /// which does need the main actor, follows it.
    func testTheRepairDoesNotWaitForTheMainActor() async throws {
        let viewModel = makeViewModel(layout: .fixed, documents: [
            ServedDocument(href: "page.html", mediaType: .html, content: Self.html(body: "<p>Page</p>")),
        ], config: .init(xhtmlRepairTransform: { _, data in data + Data("<!-- repaired -->".utf8) }))
        let relativeHREF = try XCTUnwrap(RelativeURL(path: "page.html"))
        let optionalResponse = await viewModel.serve(href: relativeHREF)
        nonisolated(unsafe) let resource = try XCTUnwrap(optionalResponse).0
        let read = Mutex<Data?>(nil)

        Task.detached {
            let data = try? await resource.read().get()
            read.withLock { $0 = data ?? Data() }
        }
        // Holds the main actor without suspending until the read is done, or for ten seconds.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        while read.withLock({ $0 }) == nil, clock.now < deadline {}

        let data = try XCTUnwrap(read.withLock { $0 }, "the read waited for the main actor")
        XCTAssertTrue(String(decoding: data, as: UTF8.self).hasSuffix("<!-- repaired -->"))
    }

    // MARK: - Fixtures

    private struct ServedDocument {
        let href: String
        let mediaType: MediaType
        let resource: Resource

        init(href: String, mediaType: MediaType, content: String) {
            self.init(href: href, mediaType: mediaType, data: Data(content.utf8))
        }

        init(href: String, mediaType: MediaType, data: Data) {
            self.init(href: href, mediaType: mediaType, resource: DataResource(data: data))
        }

        init(href: String, mediaType: MediaType, resource: Resource) {
            self.href = href
            self.mediaType = mediaType
            self.resource = resource
        }
    }

    private static func xhtml(head: String = "", body: String) -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter</title>\(head)</head><body>\(body)</body></html>
        """
    }

    private static func html(head: String = "", body: String) -> String {
        "<!doctype html><html><head><title>Chapter</title>\(head)</head><body>\(body)</body></html>"
    }

    private func makeViewModel(
        layout: ReadiumShared.Layout = .reflowable,
        documents: [ServedDocument],
        config: EPUBNavigatorViewController.Configuration = .init()
    ) -> EPUBNavigatorViewModel {
        let links = documents.map { Link(href: $0.href, mediaType: $0.mediaType) }
        let readingOrder = links.filter { $0.mediaType?.isHTML == true }
        let publication = Publication(
            manifest: Manifest(
                metadata: Metadata(title: "Served resources", layout: layout),
                readingOrder: readingOrder,
                resources: links.filter { $0.mediaType?.isHTML != true }
            ),
            container: CompositeContainer(documents.map {
                SingleResourceContainer(resource: $0.resource, at: RelativeURL(path: $0.href)!.anyURL)
            })
        )
        return EPUBNavigatorViewModel(publication: publication, readingOrder: readingOrder, config: config)
    }

    private func publicationURL(_ href: String, in viewModel: EPUBNavigatorViewModel) throws -> URL {
        try XCTUnwrap(viewModel.publicationBaseURL).url.appendingPathComponent(href)
    }

    /// Asks the view model's server for `url` the way WebKit does, and returns its response.
    private func respond(
        to url: URL,
        from viewModel: EPUBNavigatorViewModel
    ) async throws -> HTTPURLResponse {
        try await respond(to: URLRequest(url: url), from: viewModel)
    }

    private func respond(
        to request: URLRequest,
        from viewModel: EPUBNavigatorViewModel
    ) async throws -> HTTPURLResponse {
        let task = RecordingSchemeTask(request: request)
        viewModel.server.webView(WKWebView(), start: task)
        try await EPUBSpreadViewHosting.waitUntil { task.isSettled }
        XCTAssertNil(task.error)
        return try XCTUnwrap(task.response as? HTTPURLResponse)
    }
}

/// Records what a scheme handler answers a request with.
private final class RecordingSchemeTask: NSObject, WKURLSchemeTask, @unchecked Sendable {
    let request: URLRequest
    private let lock = NSLock()
    private var recordedResponse: URLResponse?
    private var recordedError: Error?
    private var settled = false

    init(request: URLRequest) {
        self.request = request
    }

    var response: URLResponse? {
        lock.withLock { recordedResponse }
    }

    var error: Error? {
        lock.withLock { recordedError }
    }

    var isSettled: Bool {
        lock.withLock { settled }
    }

    func didReceive(_ response: URLResponse) {
        lock.withLock { recordedResponse = response }
    }

    func didReceive(_ data: Data) {}

    func didFinish() {
        lock.withLock { settled = true }
    }

    func didFailWithError(_ error: any Error) {
        lock.withLock {
            recordedError = error
            settled = true
        }
    }
}

private actor NavigatorRepairSpy {
    private(set) var repairedHREFs: [RelativeURL] = []

    func repair(href: RelativeURL, data: Data) -> Data {
        repairedHREFs.append(href)
        return data
    }
}

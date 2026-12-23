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
        XCTAssertEqual(xhtmlResponse.1, .xhtml)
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

    /// What the reader sees of a chapter in each encoding, with the navigator's own edits around it.
    func testWebKitReadsAChapterInItsOwnEncoding() async throws {
        func xhtml(_ declaration: String?, _ text: String) -> String {
            (declaration.map { #"<?xml version="1.0" encoding="\#($0)"?>"# } ?? "")
                + #"<html xmlns="http://www.w3.org/1999/xhtml"><head><title>T</title></head><body><p>\#(text)</p></body></html>"#
        }
        func html(_ charset: String?, _ text: String) -> String {
            "<!doctype html><html><head>\(charset.map { "<meta charset='\($0)'>" } ?? "")<title>T</title></head><body><p>\(text)</p></body></html>"
        }
        func encoding(_ value: CFStringEncodings) -> String.Encoding {
            String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(value.rawValue)))
        }
        let rows: [(name: String, mediaType: MediaType, markup: String, encoding: String.Encoding, text: String)] = [
            ("UTF-8 HTML, undeclared", .html, html(nil, "café Ł"), .utf8, "café Ł"),
            ("UTF-8 HTML", .html, html("utf-8", "café Ł"), .utf8, "café Ł"),
            ("UTF-8 XHTML", .xhtml, xhtml("UTF-8", "café Ł"), .utf8, "café Ł"),
            ("UTF-16 with a byte order mark", .xhtml, xhtml("UTF-16", "café Ł"), .utf16, "café Ł"),
            ("UTF-16 without one", .xhtml, xhtml("UTF-16LE", "café Ł"), .utf16LittleEndian, "café Ł"),
            ("Big-endian UTF-16 without one", .xhtml, xhtml(nil, "café Ł"), .utf16BigEndian, "café Ł"),
            ("UTF-16 declared as ISO 8859-1", .xhtml, xhtml("ISO-8859-1", "café Ł"), .utf16, "café Ł"),
            ("UTF-8 with a byte order mark, declared as ISO 8859-1", .html, "\u{FEFF}" + html("iso-8859-1", "café Ł"), .utf8, "café Ł"),
            (
                "UTF-8 HTML that declares only a script's charset", .html,
                "<!doctype html><html><head><script charset='utf-8'></script></head><body><p>café Ł</p></body></html>",
                .utf8, "café Ł"
            ),
            ("GB2312", .xhtml, xhtml("GB2312", "中文"), encoding(.GB_18030_2000), "中文"),
            ("Big5", .xhtml, xhtml("Big5", "中文"), encoding(.big5), "中文"),
            ("Shift_JIS", .html, html("Shift_JIS", "日本語ソ"), .shiftJIS, "日本語ソ"),
            ("ISO-2022-JP", .html, html("ISO-2022-JP", "日本語"), .iso2022JP, "日本語"),
            ("EUC-KR", .xhtml, xhtml("EUC-KR", "한국어"), encoding(.EUC_KR), "한국어"),
            ("KOI8-R", .xhtml, xhtml("KOI8-R", "Глава"), encoding(.KOI8_R), "Глава"),
            ("ISO 8859-2", .html, html("ISO-8859-2", "café Ł"), .isoLatin2, "café Ł"),
            ("Windows-1252, undeclared", .html, html(nil, "“café”"), .windowsCP1252, "“café”"),
            ("Windows-1252 declared as ISO 8859-1", .xhtml, xhtml("ISO-8859-1", "“café”"), .windowsCP1252, "“café”"),
            ("Windows-1252 declared as UTF-8", .html, html("utf-8", "café, more"), .windowsCP1252, "caf\u{FFFD}, more"),
        ]
        for row in rows {
            for layout in [ReadiumShared.Layout.reflowable, .fixed] {
                let data = try XCTUnwrap(row.markup.data(using: row.encoding), row.name)
                let viewModel = makeViewModel(layout: layout, documents: [
                    ServedDocument(href: "chapter", mediaType: row.mediaType, data: data),
                ])
                let page = try await pageWebKitReads(at: "chapter", from: viewModel)
                XCTAssertEqual(page.text, row.text, "\(row.name), \(layout)")
                XCTAssertEqual(page.hasReadiumCSS, layout == .reflowable, "\(row.name), \(layout)")
            }
        }
    }

    /// Which declaration counts for WebKit after a long style. Every chapter here is valid UTF-8 byte for
    /// byte, so only its declaration can tell what it is.
    func testWebKitReadsAChapterWithALongStyleBeforeItsDeclaration() async throws {
        func html(_ head: String, _ text: String, style: String = "", body: String = "") -> String {
            let rules = String(repeating: "p { margin: 0 } ", count: 100)
            return "<!doctype html><html><head><style>\(rules)\(style)</style>\(head)</head><body><p>\(text)</p>\(body)</body></html>"
        }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let latin1 = "<meta charset='iso-8859-1'>"
        let gb2312 = "<meta http-equiv='Content-Type' content='text/html; charset=gb2312'>"
        let long = String(repeating: "text ", count: 220)
        // Another encoding named where WebKit does not take it from, and the UTF-8 text it then leaves alone.
        let undeclared: [(name: String, markup: String)] = [
            ("in a comment", html("<!-- \(latin1) -->", "café Ł")),
            ("in the style", html("", "café Ł", style: "/* \(latin1) */")),
            ("in the body", html("", "café Ł", body: latin1)),
            ("after the text of the body", "<html><head></head><body><p>café Ł</p>\(long)\(latin1)</body></html>"),
            ("in a meta with no http-equiv", html("<meta name='Content-Type' content='text/html; charset=utf-8'>", "café Ł")),
            ("in another attribute", html("<meta name='a' data-charset='iso-8859-1'>", "café Ł")),
            ("by an unknown name", html("<meta charset='x-unknown'>", "café Ł")),
            ("by a name and a slash", html("<meta charset=iso-8859-1/>", "café Ł")),
        ]
        let rows: [(name: String, markup: String, encoding: String.Encoding, text: String)] = [
            ("ISO-2022-JP", html("<meta charset='ISO-2022-JP'>", "日本語"), .iso2022JP, "日本語"),
            ("GB2312", html("<link rel='a'>\(gb2312)", "目录"), gb18030, "目录"),
            ("GB2312 after a tag in an attribute", html("<meta name='a' content='<b>x</b>'>\(gb2312)", "目录"), gb18030, "目录"),
        ] + undeclared.map { ("UTF-8, another encoding \($0.name)", $0.markup, .utf8, "café Ł") }
        for row in rows {
            let viewModel = try makeViewModel(documents: [
                ServedDocument(href: "chapter", mediaType: .html, data: XCTUnwrap(row.markup.data(using: row.encoding))),
            ])
            let page = try await pageWebKitReads(at: "chapter", from: viewModel)
            XCTAssertEqual(page.text, row.text, row.name)
            XCTAssertEqual(page.hasReadiumCSS, true, row.name)
        }
    }

    /// Markup that never closes, repeated, would take seconds of processor time to read again from
    /// each start.
    func testTheTimeToFindADeclarationStaysInProportionToTheChapter() {
        for markup in ["<!-- ", "<style>", "<meta "] {
            let data = Data(String(repeating: markup, count: 40000).utf8)
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            _ = EPUBChapterEncoding.prepared(data)
            let milliseconds = (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1_000_000
            XCTAssertLessThan(milliseconds, 500, markup)
        }
    }

    /// Half of a surrogate pair costs that character, not the page's styles.
    func testAUTF16ChapterWithAnUnpairedSurrogateKeepsItsTextAndStyles() async throws {
        let html = "<!doctype html><html><head></head><body><p>café #Ł</p></body></html>"
        let xhtml = #"<?xml version="1.0" encoding="UTF-16"?><html xmlns="http://www.w3.org/1999/xhtml"><head></head><body><p>café #Ł</p></body></html>"#
        func data(_ markup: String, bigEndian: Bool) -> Data {
            Data(markup.utf16.flatMap { unit in
                let unit = unit == 0x23 ? 0xD83D : unit
                let bytes = [UInt8(unit >> 8), UInt8(unit & 0xFF)]
                return bigEndian ? bytes : bytes.reversed()
            })
        }
        let rows: [(name: String, mediaType: MediaType, layout: ReadiumShared.Layout, data: Data)] = [
            ("little-endian, marked", .html, .reflowable, Data([0xFF, 0xFE]) + data(html, bigEndian: false)),
            ("big-endian, marked", .html, .reflowable, Data([0xFE, 0xFF]) + data(html, bigEndian: true)),
            ("little-endian", .html, .reflowable, data(html, bigEndian: false)),
            ("big-endian", .html, .reflowable, data(html, bigEndian: true)),
            // An XML parser takes no second byte order mark, and no CSS step rewrites a fixed page.
            ("marked fixed-layout XHTML", .xhtml, .fixed, Data([0xFF, 0xFE]) + data(xhtml, bigEndian: false)),
        ]
        for row in rows {
            let viewModel = makeViewModel(layout: row.layout, documents: [
                ServedDocument(href: "chapter", mediaType: row.mediaType, data: row.data),
            ])
            let page = try await pageWebKitReads(at: "chapter", from: viewModel)
            XCTAssertEqual(page.text, "café \u{FFFD}Ł", row.name)
            XCTAssertEqual(page.hasReadiumCSS, row.layout == .reflowable, row.name)
        }
    }

    /// The host's repair reads UTF-8 only, so it is handed a UTF-16 chapter as UTF-8.
    func testTheRepairIsHandedAUTF16ChapterAsUTF8() async throws {
        let markup = #"<?xml version="1.0" encoding="UTF-16"?><html xmlns="http://www.w3.org/1999/xhtml"><head/><body><p>café Ł</body></html>"#
        let viewModel = try makeViewModel(documents: [
            ServedDocument(href: "chapter", mediaType: .xhtml, data: XCTUnwrap(markup.data(using: .utf16))),
        ], config: .init(xhtmlRepairTransform: { _, data in
            Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "Ł</body>", with: "Ł</p></body>").utf8)
        }))

        let page = try await pageWebKitReads(at: "chapter", from: viewModel)

        XCTAssertEqual(page.text, "café Ł")
    }

    /// A repair reads UTF-8, which the bytes of ISO-2022-JP also are, and drops the escapes, since XML
    /// cannot hold them. So a chapter WebKit reads as ISO-2022-JP does not go to it.
    func testAChapterWebKitReadsAsISO2022JPIsNotHandedToTheRepair() async throws {
        func html(_ head: String, _ text: String) -> String {
            "<!doctype html><html><head>\(head)</head><body><p>\(text)</p></body></html>"
        }
        func xhtml(_ declaration: String, _ head: String, _ text: String) -> String {
            #"\#(declaration)<html xmlns="http://www.w3.org/1999/xhtml"><head>\#(head)</head><body><p>\#(text)</p></body></html>"#
        }
        let xml = "<?xml version='1.0' encoding='ISO-2022-JP'?>"
        let meta = "<meta http-equiv='Content-Type' content='text/html; charset=ISO-2022-JP'/>"
        let rows: [(name: String, mediaType: MediaType, markup: String, encoding: String.Encoding, text: String, repaired: Bool)] = [
            ("HTML", .html, html(meta, "日本語"), .iso2022JP, "日本語", false),
            ("HTML with the encoding's other label", .html, html("<meta charset='csISO2022JP'>", "日本語"), .iso2022JP, "日本語", false),
            ("XHTML", .xhtml, xhtml(xml, meta, "日本語"), .iso2022JP, "日本語", false),
            ("HTML in ASCII alone", .html, html(meta, "text"), .ascii, "text", true),
            ("HTML whose meta outranks its XML declaration", .html, xml + html("<meta charset='utf-8'>", "café \u{1B}$"), .utf8, "café $", true),
            ("UTF-8 whose byte order mark outranks its meta", .html, "\u{FEFF}" + html(meta, "café \u{1B}$"), .utf8, "café $", true),
            ("undeclared UTF-8 with an escape", .html, html("", "café \u{1B}$"), .utf8, "café $", true),
            // An XML parser reads no <meta>, so WebKit takes this chapter for UTF-8.
            ("XHTML with a meta alone", .xhtml, xhtml("", meta, "日本語"), .iso2022JP, "$BF|K\\8l(B", true),
        ]
        for row in rows {
            let href = "chapter"
            let repairs = Mutex(0)
            let viewModel = try makeViewModel(documents: [
                ServedDocument(href: href, mediaType: row.mediaType, data: XCTUnwrap(row.markup.data(using: row.encoding))),
            ], config: .init(xhtmlRepairTransform: { _, data in
                repairs.withLock { $0 += 1 }
                return Data(data.filter { $0 != 0x1B })
            }))
            let page = try await pageWebKitReads(at: href, from: viewModel)
            XCTAssertEqual(page.text, row.text, row.name)
            XCTAssertEqual(page.hasReadiumCSS, true, row.name)
            XCTAssertEqual(repairs.withLock { $0 } > 0, row.repaired, row.name)
        }
    }

    /// The CSS step runs on the main actor, and no repair, which reads UTF-8, comes before it for a
    /// chapter in Latin-1.
    func testALegacyChapterWithTagsThatNeverCloseIsServedWithoutHoldingTheMainActor() async throws {
        let markup = "<html>é" + String(repeating: "<html <head <body ", count: 2000)
        let data = try XCTUnwrap(markup.data(using: .isoLatin1))
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.html", mediaType: .html, data: data),
        ])
        let relativeHREF = try XCTUnwrap(RelativeURL(path: "chapter.html"))
        let optionalResponse = await viewModel.serve(href: relativeHREF)
        let resource = try XCTUnwrap(optionalResponse).0

        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        _ = try await resource.read().get()
        let milliseconds = (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1_000_000

        XCTAssertLessThan(milliseconds, 500)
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

    /// Loads the chapter in a web view and returns the text of its only paragraph, and whether the
    /// navigator's stylesheets are linked.
    private func pageWebKitReads(
        at href: String,
        from viewModel: EPUBNavigatorViewModel
    ) async throws -> (text: String?, hasReadiumCSS: Bool?) {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(viewModel.server, forURLScheme: viewModel.server.scheme)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 800), configuration: configuration)
        try webView.load(URLRequest(url: publicationURL(href, in: viewModel)))
        try await EPUBSpreadViewHosting.waitUntil { !webView.isLoading && webView.url != nil }
        let page = try await webView.callAsyncJavaScript(
            """
            return {
                text: document.querySelector("p")?.textContent ?? "no paragraph",
                hasReadiumCSS: document.querySelector('link[href*="ReadiumCSS-before"]') !== null,
            };
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? [String: Any]
        return (page?["text"] as? String, page?["hasReadiumCSS"] as? Bool)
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

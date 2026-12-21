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

    // MARK: - Resource hints

    private static let outsideHints = [
        #"<link rel="preconnect" href="https://hint-preconnect.example/"/>"#,
        #"<link rel="dns-prefetch" href="//hint-dns.example"/>"#,
        #"<link rel="prefetch" href="https://hint-prefetch.example/next.html"/>"#,
        #"<link rel="preload" as="font" href="https://hint-preload.example/font.woff2"/>"#,
        #"<link rel="modulepreload" href="https://hint-module.example/m.js"/>"#,
        #"<link rel="prerender" href="https://hint-prerender.example/"/>"#,
        #"<link href="https://hint-tokens.example/" rel="stylesheet PreConnect"/>"#,
        #"<link rel='preconnect' href='https://hint-single-quoted.example/'/>"#,
        #"<link rel="pre&#99;onnect" href="https&#58;//hint-escaped.example/"/>"#,
    ]

    private static let keptHeadLinks = [
        #"<link rel="preload" as="image" href="images/hint-inside.png"/>"#,
        #"<link rel="stylesheet" href="https://stylesheet.example/remote.css"/>"#,
        #"<link rel="stylesheet" href="style.css"/>"#,
    ]

    func testAnXHTMLDocumentLosesEveryResourceHintNamingAnOutsideHost() async throws {
        let head = (Self.outsideHints + Self.keptHeadLinks).joined(separator: "\n")
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.xhtml", mediaType: .xhtml, content: Self.xhtml(head: head, body: "<p>Chapter</p>")),
        ])

        let served = try await served("chapter.xhtml", from: viewModel)

        assertHintsRemoved(from: served)
    }

    func testAnHTMLDocumentLosesEveryResourceHintNamingAnOutsideHost() async throws {
        let head = (Self.outsideHints + Self.keptHeadLinks)
            .map { $0.replacingOccurrences(of: "/>", with: ">") }
            .joined(separator: "\n")
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.html", mediaType: .html, content: Self.html(head: head, body: "<p>Chapter</p>")),
        ])

        let served = try await served("chapter.html", from: viewModel)

        assertHintsRemoved(from: served)
    }

    /// An XHTML `<link>` may be written with an end tag; removing only its start tag would leave
    /// the document malformed.
    func testAHintWrittenWithAnEndTagLeavesNoStrayEndTag() async throws {
        let head = #"<link rel="preconnect" href="https://hint-preconnect.example/"></link><meta name="kept" content="1"/>"#
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.xhtml", mediaType: .xhtml, content: Self.xhtml(head: head, body: "<p>Chapter</p>")),
        ])

        let served = try await served("chapter.xhtml", from: viewModel)

        XCTAssertFalse(served.contains("hint-preconnect.example"))
        XCTAssertFalse(served.contains("</link>"))
        XCTAssertTrue(served.contains(#"<meta name="kept" content="1"/>"#))
    }

    private func assertHintsRemoved(from served: String, file: StaticString = #filePath, line: UInt = #line) {
        for host in [
            "hint-preconnect.example", "hint-dns.example", "hint-prefetch.example", "hint-preload.example",
            "hint-module.example", "hint-prerender.example", "hint-tokens.example", "hint-single-quoted.example",
            "hint-escaped.example",
        ] {
            XCTAssertFalse(served.contains(host), "\(host) is still named", file: file, line: line)
        }
        XCTAssertTrue(served.contains("images/hint-inside.png"), "a hint inside the publication was removed", file: file, line: line)
        // Not a hint, so it stays, with its host wrapped like any other `href`.
        XCTAssertTrue(
            served.contains(#"<link rel="stylesheet" href="x-hearth-outbound:https://stylesheet.example/remote.css""#),
            "a stylesheet link was removed or kept its host",
            file: file,
            line: line
        )
        XCTAssertTrue(served.contains(#"href="style.css""#), "a packaged stylesheet link was removed", file: file, line: line)
        XCTAssertTrue(served.contains("<p>Chapter</p>"), file: file, line: line)
    }

    // MARK: - Outbound links

    func testAnXHTMLDocumentServesItsOutboundLinksWrapped() async throws {
        let body = """
        <p><a id="plain" href="https://plain.example/a?x=1&amp;y=2#frag">plain</a></p>
        <p><a id="relative-scheme" href="//protocol-relative.example/p">protocol-relative</a></p>
        <p><a id="single" href='http://single-quoted.example/'>single-quoted</a></p>
        <p><a id="spaced" href = " https://spaced.example/ ">spaced</a></p>
        <p><a id="escaped" href="https&#58;&#x2F;/escaped.example/">escaped</a></p>
        <p><a id="lenient" href="https:lenient.example/a">lenient</a></p>
        <p><a id="other-scheme" href="gopher://other-scheme.example/">other scheme</a></p>
        <map name="m"><area id="area" shape="rect" coords="0,0,1,1" href="https://area.example/"/></map>
        <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink">
          <a id="svg-href" href="https://svg-href.example/"><text>svg</text></a>
          <a id="svg-xlink" xlink:href="https://svg-xlink.example/"><text>svg</text></a>
          <image id="svg-image" href="https://svg-image.example/i.png"/>
        </svg>
        <math xmlns="http://www.w3.org/1998/Math/MathML"><mi id="math" href="https://math.example/">x</mi></math>
        <p><a id="relative" href="chapter2.xhtml#note">relative</a></p>
        <p><a id="fragment" href="#note">fragment</a></p>
        <p><a id="javascript" href="javascript:void(0)">javascript</a></p>
        <p><a id="mailto" href="mailto:someone@mail.example">mailto</a></p>
        <p><a id="tel" href="tel:+15550100">tel</a></p>
        <p><a id="no-href">no href</a></p>
        <p><img id="image" src="https://image.example/i.png" alt=""/></p>
        <p>Visit https://text.example/ today.</p>
        """
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.xhtml", mediaType: .xhtml, content: Self.xhtml(body: body)),
        ])

        let served = try await served("chapter.xhtml", from: viewModel)

        assertOutboundLinksWrapped(in: served, areaEnd: "/>")
        XCTAssertTrue(served.contains(#"<a id="svg-href" href="x-hearth-outbound:https://svg-href.example/">"#))
        XCTAssertTrue(served.contains(#"<a id="svg-xlink" xlink:href="x-hearth-outbound:https://svg-xlink.example/">"#))
        // An `href` is wrapped on any element: whether an element is a link depends on its
        // namespace, which the pass does not track.
        XCTAssertTrue(served.contains(#"<image id="svg-image" href="x-hearth-outbound:https://svg-image.example/i.png"/>"#))
        XCTAssertTrue(served.contains(#"<mi id="math" href="x-hearth-outbound:https://math.example/">"#))
        XCTAssertTrue(served.contains(#"<img id="image" src="https://image.example/i.png" alt=""/>"#))
    }

    func testAnHTMLDocumentServesItsOutboundLinksWrapped() async throws {
        let body = """
        <p><A id="plain" HREF="https://plain.example/a?x=1&amp;y=2#frag">plain</A></p>
        <p><a id="relative-scheme" href="//protocol-relative.example/p">protocol-relative</a></p>
        <p><a id="single" href='http://single-quoted.example/'>single-quoted</a></p>
        <p><a id="spaced" href = " https://spaced.example/ ">spaced</a></p>
        <p><a id="escaped" href="https&#58;&#x2F;/escaped.example/">escaped</a></p>
        <p><a id="lenient" href="https:lenient.example/a">lenient</a></p>
        <p><a id="other-scheme" href="gopher://other-scheme.example/">other scheme</a></p>
        <p><a id="unquoted" href=https://unquoted.example/a>unquoted</a></p>
        <map name="m"><area id="area" shape="rect" coords="0,0,1,1" href="https://area.example/"></map>
        <p><a id="relative" href="chapter2.xhtml#note">relative</a></p>
        <p><a id="fragment" href="#note">fragment</a></p>
        <p><a id="javascript" href="javascript:void(0)">javascript</a></p>
        <p><a id="mailto" href="mailto:someone@mail.example">mailto</a></p>
        <p><a id="tel" href="tel:+15550100">tel</a></p>
        <p><a id="no-href">no href</a></p>
        <p>Visit https://text.example/ today.</p>
        <!-- <a id="commented" href="https://commented.example/">commented</a> -->
        <textarea><a id="textarea" href="https://textarea.example/">text</a></textarea>
        """
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.html", mediaType: .html, content: Self.html(body: body)),
        ])

        let served = try await served("chapter.html", from: viewModel)

        assertOutboundLinksWrapped(in: served, plainStart: #"<A id="plain" HREF="#, areaEnd: ">")
        XCTAssertTrue(served.contains(#"<a id="unquoted" href=x-hearth-outbound:https://unquoted.example/a>"#))
        // An HTML document has no skipped spans: a tag in a comment or in raw text is judged too.
        XCTAssertTrue(served.contains(#"<a id="commented" href="x-hearth-outbound:https://commented.example/">"#))
        XCTAssertTrue(served.contains(#"<a id="textarea" href="x-hearth-outbound:https://textarea.example/">"#))
    }

    /// WebKit looks up the host of any touched link, whatever its scheme.
    func testALinkWithAHostIsWrappedWhateverItsScheme() async throws {
        let body = #"""
        <p><a id="file" href="file://file-host.example/book.epub">file</a></p>
        <p><a id="file-backslashes" href="file:\\file-backslashes.example\book.epub">file</a></p>
        <p><a id="wrapper" href="x-hearth-outbound://wrapper-host.example/">wrapper</a></p>
        <p><a id="local-file" href="file:///Users/reader/book.epub">local file</a></p>
        """#
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.html", mediaType: .html, content: Self.html(body: body)),
        ])

        let served = try await served("chapter.html", from: viewModel)

        XCTAssertTrue(served.contains(#"<a id="file" href="x-hearth-outbound:file://file-host.example/book.epub">"#))
        XCTAssertTrue(served.contains(#"<a id="file-backslashes" href="x-hearth-outbound:file://file-backslashes.example/book.epub">"#))
        XCTAssertTrue(served.contains(#"<a id="wrapper" href="x-hearth-outbound:x-hearth-outbound://wrapper-host.example/">"#))
        XCTAssertTrue(served.contains(#"<a id="local-file" href="file:///Users/reader/book.epub">"#), "a file URL with no host was wrapped")
    }

    /// A special scheme reads a backslash before the query as a slash; inside the wrapper it would
    /// be part of the host.
    func testABackslashInALinkIsServedAsTheSlashItIsReadAs() async throws {
        let body = #"<p><a id="backslash" href="https:\\backslash.example\a\b?q=\x#f\y">backslash</a></p>"#
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.html", mediaType: .html, content: Self.html(body: body)),
        ])

        let served = try await served("chapter.html", from: viewModel)

        XCTAssertTrue(served.contains(#"<a id="backslash" href="x-hearth-outbound:https://backslash.example/a/b?q=\x#f\y">"#))
    }

    /// On the publication's own scheme, some WebKit versions read a backslash as either slash
    /// before a host, and one before an `@` as part of the user name.
    func testALinkWhoseHostABackslashHidesIsWrapped() async throws {
        let rows = [
            (#"\\two.example/"#, "x-hearth-outbound:readium://two.example/"),
            (#"/\slash-first.example/"#, "x-hearth-outbound:readium://slash-first.example/"),
            (#"\/slash-last.example/"#, "x-hearth-outbound:readium://slash-last.example/"),
            ("/\t\\tab.example/", "x-hearth-outbound:readium://tab.example/"),
            (#"//PUBLICATION\@user.example/"#, #"x-hearth-outbound:readium://PUBLICATION\@user.example/"#),
            (#"readium://PUBLICATION\@absolute.example/"#, #"x-hearth-outbound:readium://PUBLICATION\@absolute.example/"#),
            (#"\path.html"#, #"\path.html"#),
        ]
        let content = DocumentBox()
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.html", mediaType: .html, box: content),
        ])
        let publication = try XCTUnwrap(viewModel.publicationBaseURL?.url.host)
        func link(_ href: String) -> String {
            #"<a href=""# + href.replacingOccurrences(of: "PUBLICATION", with: publication) + #"">"#
        }
        content.set(Self.html(body: rows.map { link($0.0) + "x</a>" }.joined()))

        let served = try await served("chapter.html", from: viewModel)

        for (written, expected) in rows {
            XCTAssertTrue(served.contains(link(expected)), "\(written) is not served as \(expected)")
        }
    }

    /// The click bridge treats every MathML element with an `href` as a link, `<math>` included.
    func testALinkOnTheMathElementItselfIsWrapped() async throws {
        let body = #"<math xmlns="http://www.w3.org/1998/Math/MathML" href="https://math-element.example/"><mi>x</mi></math>"#
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.xhtml", mediaType: .xhtml, content: Self.xhtml(body: body)),
        ])

        let served = try await served("chapter.xhtml", from: viewModel)

        assertEveryMention(of: "https://math-element.example/", isWrappedIn: served)
    }

    /// `<!-->` and `<!--->` end where they start, and HTML reads a CDATA section outside SVG and
    /// MathML as a comment the first `>` ends: the links after them are elements. The pass does not
    /// decide which is which; it judges every tag.
    func testALinkAfterAnHTMLCommentOrCDATAThatEndsEarlyIsWrapped() async throws {
        let body = #"""
        <!--><a id="after-empty" href="https://after-empty.example/">e</a>
        <!---><a id="after-dash" href="https://after-dash.example/">d</a>
        <![CDATA[ x ]><a id="after-cdata" href="https://after-cdata.example/">c</a> ]]>
        <svg><text><![CDATA[ x > <a id="svg-cdata" href="https://svg-cdata.example/">s</a>]]></text></svg>
        <!-- a comment that would otherwise end the ones above -->
        """#
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.html", mediaType: .html, content: Self.html(body: body)),
        ])

        let served = try await served("chapter.html", from: viewModel)

        assertEveryMention(of: "https://after-empty.example/", isWrappedIn: served)
        assertEveryMention(of: "https://after-dash.example/", isWrappedIn: served)
        assertEveryMention(of: "https://after-cdata.example/", isWrappedIn: served)
        assertEveryMention(of: "https://svg-cdata.example/", isWrappedIn: served)
    }

    /// XML reads a CDATA section anywhere, so its text is left alone.
    func testACDATASectionInAnXHTMLDocumentIsText() async throws {
        let body = #"<p><![CDATA[ x > <a id="cdata" href="https://cdata.example/">c</a>]]></p>"#
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.xhtml", mediaType: .xhtml, content: Self.xhtml(body: body)),
        ])

        let served = try await served("chapter.xhtml", from: viewModel)

        XCTAssertTrue(served.contains(body))
    }

    /// An SVG content document is served for WebKit to render and holds links of its own.
    func testAnSVGDocumentServesItsOutboundLinksWrapped() async throws {
        let svg = #"""
        <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink">
          <a id="svg-document" xlink:href="https://svg-document.example/"><text>svg</text></a>
        </svg>
        """#
        let viewModel = makeViewModel(layout: .fixed, documents: [
            ServedDocument(href: "page.svg", mediaType: .svg, content: svg),
        ])

        let served = try await served("page.svg", from: viewModel)

        XCTAssertTrue(served.contains(#"<a id="svg-document" xlink:href="x-hearth-outbound:https://svg-document.example/">"#))
    }

    /// HTML decodes a numeric reference that lacks its semicolon, and `&quot` before a `&`.
    func testACharacterReferenceWithoutItsSemicolonIsDecoded() async throws {
        let body = #"""
        <iframe srcdoc="&#60a href=https://no-semicolon.example/&#62n&#60/a&#62"></iframe>
        <iframe srcdoc="&lt;a href=&quot;https://legacy-quot.example/&quot&gt;q&lt;/a&gt;"></iframe>
        """#
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.html", mediaType: .html, content: Self.html(body: body)),
        ])

        let served = try await served("chapter.html", from: viewModel)

        assertEveryMention(of: "https://no-semicolon.example/", isWrappedIn: served)
        assertEveryMention(of: "https://legacy-quot.example/", isWrappedIn: served)
    }

    private func assertOutboundLinksWrapped(
        in served: String,
        plainStart: String = #"<a id="plain" href="#,
        areaEnd: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let expected = [
            plainStart + #""x-hearth-outbound:https://plain.example/a?x=1&amp;y=2#frag">"#,
            // Made absolute first: `x-hearth-outbound://host/…` would keep a host.
            #"<a id="relative-scheme" href="x-hearth-outbound:readium://protocol-relative.example/p">"#,
            #"<a id="single" href='x-hearth-outbound:http://single-quoted.example/'>"#,
            #"<a id="spaced" href = "x-hearth-outbound:https://spaced.example/">"#,
            #"<a id="escaped" href="x-hearth-outbound:https://escaped.example/">"#,
            // The page's parser reads this as `https://lenient.example/a`, so it has a host.
            #"<a id="lenient" href="x-hearth-outbound:https://lenient.example/a">"#,
            #"<a id="other-scheme" href="x-hearth-outbound:gopher://other-scheme.example/">"#,
            #"<area id="area" shape="rect" coords="0,0,1,1" href="x-hearth-outbound:https://area.example/""# + areaEnd,
            #"<a id="relative" href="chapter2.xhtml#note">"#,
            ##"<a id="fragment" href="#note">"##,
            #"<a id="javascript" href="javascript:void(0)">"#,
            #"<a id="mailto" href="mailto:someone@mail.example">"#,
            #"<a id="tel" href="tel:+15550100">"#,
            #"<a id="no-href">"#,
            "<p>Visit https://text.example/ today.</p>",
        ]
        for fragment in expected {
            XCTAssertTrue(served.contains(fragment), "missing: \(fragment)", file: file, line: line)
        }
    }

    // MARK: - srcdoc documents

    /// The markup a `srcdoc` attribute holds is a document of its own, which the page's parser
    /// reads after decoding the attribute.
    func testTheMarkupASrcdocAttributeHoldsIsRewritten() async throws {
        let xhtmlBody = ##"""
        <iframe srcdoc="&lt;link rel=&quot;preconnect&quot; href=&quot;https://srcdoc-hint.example/&quot;/&gt;&lt;a href=&quot;https://srcdoc-link.example/a?x=1&amp;amp;y=2&quot;&gt;x&lt;/a&gt;&lt;iframe srcdoc=&quot;&amp;lt;a href=&amp;quot;https://srcdoc-deep.example/&amp;quot;&amp;gt;d&amp;lt;/a&amp;gt;&quot;&gt;&lt;/iframe&gt;"></iframe>
        """##
        let htmlBody = ##"""
        <iframe srcdoc='<link rel="preconnect" href="https://srcdoc-hint.example/"><a href="https://srcdoc-link.example/a">x</a>'></iframe>
        <iframe srcdoc="&lt;a href&equals;&quot;https&colon;//srcdoc-named.example/&quot;&gt;n&lt;/a&gt;"></iframe>
        <iframe srcdoc=&#60;a&#32;href=https://srcdoc-numeric.example/&#62;u&#60;/a&#62;></iframe>
        <IFRAME SRCDOC="&lt;a href=&quot;https://srcdoc-upper.example/&quot;&gt;U&lt;/a&gt;"></IFRAME>
        """##
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.xhtml", mediaType: .xhtml, content: Self.xhtml(body: xhtmlBody)),
            ServedDocument(href: "chapter.html", mediaType: .html, content: Self.html(body: htmlBody)),
        ])

        let servedXHTML = try await served("chapter.xhtml", from: viewModel)
        let servedHTML = try await served("chapter.html", from: viewModel)

        XCTAssertFalse(servedXHTML.contains("srcdoc-hint.example"))
        assertEveryMention(of: "https://srcdoc-link.example/", isWrappedIn: servedXHTML)
        assertEveryMention(of: "https://srcdoc-deep.example/", isWrappedIn: servedXHTML)

        XCTAssertFalse(servedHTML.contains("srcdoc-hint.example"))
        assertEveryMention(of: "https://srcdoc-link.example/", isWrappedIn: servedHTML)
        assertEveryMention(of: "//srcdoc-named.example/", isWrappedIn: servedHTML, as: "x-hearth-outbound:https://srcdoc-named.example/")
        assertEveryMention(of: "https://srcdoc-numeric.example/", isWrappedIn: servedHTML)
        assertEveryMention(of: "https://srcdoc-upper.example/", isWrappedIn: servedHTML)
    }

    /// Rewriting means writing the attribute back escaped. An attribute that needs no rewrite is
    /// not touched.
    func testASrcdocAttributeWithNothingToRewriteIsServedAsWritten() async throws {
        let frame = ##"<iframe srcdoc="&lt;p&gt;Caf&amp;eacute; &copy; &#233; &amp;amp;&lt;/p&gt;&lt;a href=&quot;chapter2.html&quot;&gt;i&lt;/a&gt;"></iframe>"##
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.html", mediaType: .html, content: Self.html(body: frame)),
        ])

        let served = try await served("chapter.html", from: viewModel)

        XCTAssertTrue(served.contains(frame))
    }

    /// `srcdoc` documents are followed eight deep; a frame in the eighth is served empty.
    func testASrcdocDocumentNestedDeeperThanEightIsServedEmpty() async throws {
        var document = #"<a href="https://depth-nine.example/">9</a>"#
        document = #"<a href="https://depth-eight.example/">8</a>"# + Self.srcdocFrame(document)
        for _ in 1 ... 7 {
            document = Self.srcdocFrame(document)
        }
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.html", mediaType: .html, content: Self.html(body: Self.srcdocFrame(document))),
        ])

        let served = try await served("chapter.html", from: viewModel)

        assertEveryMention(of: "https://depth-eight.example/", isWrappedIn: served)
        XCTAssertFalse(served.contains("depth-nine.example"), "the ninth document was served")
    }

    /// An `<iframe>` in MathML is both a frame and a link: its attributes are rewritten in the order
    /// they are written.
    func testAFrameInMathMLHasItsHrefAndSrcdocRewrittenInOrder() async throws {
        let frame = #"<iframe href="https://frame-href.example/" srcdoc="&lt;a href=&quot;https://frame-srcdoc.example/&quot;&gt;s&lt;/a&gt;"></iframe>"#
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.html", mediaType: .html, content: Self.html(body: "<math>\(frame)</math>")),
        ])

        let served = try await served("chapter.html", from: viewModel)

        assertEveryMention(of: "https://frame-href.example/", isWrappedIn: served)
        assertEveryMention(of: "https://frame-srcdoc.example/", isWrappedIn: served)
    }

    /// `<iframe srcdoc>` holding `document`, escaped as the attribute's parser expects.
    private static func srcdocFrame(_ document: String) -> String {
        let escaped = document
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
        return #"<iframe srcdoc=""# + escaped + #""></iframe>"#
    }

    /// `url` is in the served document, and only ever as the wrapped URL.
    private func assertEveryMention(
        of url: String,
        isWrappedIn served: String,
        as wrapped: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let wrapped = wrapped ?? "x-hearth-outbound:" + url
        let mentions = served.components(separatedBy: url).count - 1
        let wrappedMentions = served.components(separatedBy: wrapped).count - 1
        XCTAssertGreaterThan(wrappedMentions, 0, "\(url) is not served wrapped", file: file, line: line)
        XCTAssertEqual(mentions, wrappedMentions, "\(url) is also served unwrapped", file: file, line: line)
    }

    /// A link to the publication's own server is not outbound, however it is written.
    func testALinkToThePublicationsOwnOriginIsNotWrapped() async throws {
        let content = DocumentBox()
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.xhtml", mediaType: .xhtml, box: content),
        ])
        let own = try publicationURL("chapter2.xhtml", in: viewModel).absoluteString
        content.set(Self.xhtml(body: #"<p><a id="own" href="\#(own)">own</a></p>"#))

        let served = try await served("chapter.xhtml", from: viewModel)

        XCTAssertTrue(served.contains(#"<a id="own" href="\#(own)">"#))
    }

    /// Fixed-layout pages get no Readium CSS, and are still rewritten.
    func testAFixedLayoutDocumentIsRewrittenToo() async throws {
        let viewModel = makeViewModel(layout: .fixed, documents: [
            ServedDocument(
                href: "page.xhtml",
                mediaType: .xhtml,
                content: Self.xhtml(
                    head: #"<link rel="preconnect" href="https://hint-preconnect.example/"/>"#,
                    body: #"<p><a id="plain" href="https://plain.example/">plain</a></p>"#
                )
            ),
        ])

        let served = try await served("page.xhtml", from: viewModel)

        XCTAssertFalse(served.contains("hint-preconnect.example"))
        XCTAssertTrue(served.contains(#"<a id="plain" href="x-hearth-outbound:https://plain.example/">"#))
    }

    /// The rewrite runs where the resource is read, never on the main actor, so a long chapter
    /// does not hold up the reader's interface. Fixed layout, so that no Readium CSS step, which
    /// does need the main actor, follows the rewrite.
    func testTheRewriteDoesNotWaitForTheMainActor() async throws {
        try await assertAPageIsReadWhileTheMainActorIsHeld(config: .init())
    }

    /// Nor does the host's repair, which runs before the rewrite.
    func testTheRepairDoesNotWaitForTheMainActor() async throws {
        try await assertAPageIsReadWhileTheMainActorIsHeld(config: .init(xhtmlRepairTransform: { _, data in data }))
    }

    private func assertAPageIsReadWhileTheMainActorIsHeld(
        config: EPUBNavigatorViewController.Configuration,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let viewModel = makeViewModel(layout: .fixed, documents: [
            ServedDocument(
                href: "page.html",
                mediaType: .html,
                content: Self.html(body: #"<a href="https://plain.example/">plain</a>"#)
            ),
        ], config: config)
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

        let data = try XCTUnwrap(read.withLock { $0 }, "the read waited for the main actor", file: file, line: line)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("x-hearth-outbound:https://plain.example/"), file: file, line: line)
    }

    /// The rewrite reads markup. Anything else is served byte for byte.
    func testAStylesheetIsServedUnchanged() async throws {
        let stylesheet = #"/* <a href="https://plain.example/">x</a> <link rel="preconnect" href="https://hint.example/"> */"#
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "style.css", mediaType: .css, content: stylesheet),
        ])

        let served = try await served("style.css", from: viewModel)

        XCTAssertEqual(served, stylesheet)
    }

    /// The rewrite acts on ASCII markup only, so a document in a legacy 8-bit encoding has its
    /// links wrapped and every other byte passed on. Fixed layout, so that no Readium CSS step
    /// follows the rewrite.
    func testADocumentThatIsNotUTF8IsRewrittenWithoutDecodingIt() async throws {
        let original = #"<html><body><a href="https://plain.example/">caf\#u{E9}</a></body></html>"#
        let rewritten = #"<html><body><a href="x-hearth-outbound:https://plain.example/">caf\#u{E9}</a></body></html>"#
        let latin1 = try XCTUnwrap(original.data(using: .isoLatin1))
        XCTAssertNil(String(data: latin1, encoding: .utf8), "Setup: the fixture must not be UTF-8")
        let viewModel = makeViewModel(layout: .fixed, documents: [
            ServedDocument(href: "legacy.html", mediaType: .html, data: latin1),
        ])

        let served = try await servedData("legacy.html", from: viewModel)

        XCTAssertEqual(served, try XCTUnwrap(rewritten.data(using: .isoLatin1)))
    }

    /// WebKit reads a document as UTF-16 from its byte order mark, or, for XML, from the bytes of
    /// its declaration. Fixed layout, so that no Readium CSS step follows the rewrite.
    func testAUTF16DocumentIsRewrittenInItsOwnEncoding() async throws {
        let hint = #"<link rel="preconnect" href="https://hint-preconnect.example/"/>"#
        func document(head: String, href: String) -> String {
            #"<?xml version="1.0" encoding="UTF-16"?>"#
                + #"<html xmlns="http://www.w3.org/1999/xhtml"><head><title>T</title>\#(head)</head>"#
                + #"<body><a href="\#(href)">caf\#u{E9} \#u{1F4D6}</a></body></html>"#
        }
        let original = document(head: hint, href: "https://plain.example/")
        let rewritten = document(head: "", href: "x-hearth-outbound:https://plain.example/")

        for (name, encoding, mark) in Self.utf16Forms {
            let viewModel = try makeViewModel(layout: .fixed, documents: [
                ServedDocument(href: "page.xhtml", mediaType: .xhtml, data: Self.utf16(original, encoding, mark)),
            ])

            let served = try await servedData("page.xhtml", from: viewModel)

            XCTAssertEqual(served, try Self.utf16(rewritten, encoding, mark), name)
        }
    }

    /// Unpaired surrogates and an odd last byte included: nothing is decoded and written back.
    func testAUTF16DocumentWithNothingToRewriteIsServedAsWritten() async throws {
        let content = #"<?xml version="1.0"?><html><body><a href="chapter2.xhtml">inside</a></body></html>"#
        for (name, encoding, mark) in Self.utf16Forms {
            let malformedTail = Data([0x00, 0xD8, 0xD8, 0x00, 0x41])
            let original = try Self.utf16(content, encoding, mark) + malformedTail
            let viewModel = makeViewModel(layout: .fixed, documents: [
                ServedDocument(href: "page.xhtml", mediaType: .xhtml, data: original),
            ])

            let served = try await servedData("page.xhtml", from: viewModel)

            XCTAssertEqual(served, original, name)
        }
    }

    private static let utf16Forms: [(name: String, encoding: String.Encoding, mark: [UInt8])] = [
        ("little-endian with a byte order mark", .utf16LittleEndian, [0xFF, 0xFE]),
        ("big-endian with a byte order mark", .utf16BigEndian, [0xFE, 0xFF]),
        ("little-endian XML with no byte order mark", .utf16LittleEndian, []),
        ("big-endian XML with no byte order mark", .utf16BigEndian, []),
    ]

    private static func utf16(_ content: String, _ encoding: String.Encoding, _ mark: [UInt8]) throws -> Data {
        try Data(mark) + XCTUnwrap(content.data(using: encoding))
    }

    // MARK: - How the pass reads an XML document

    /// XML has no raw-text elements: what `title`, `style`, `script` and `textarea` hold is markup.
    func testAnXMLDocumentHasNoRawTextElements() async throws {
        let head = #"<title><link rel="preconnect" href="https://raw-title.example/"/></title>"#
        let body = #"""
        <style style="display:block"><a href="https://raw-style.example/">s</a></style>
        <script><a href="https://raw-script.example/">s</a></script>
        <textarea><a href="https://raw-textarea.example/">t</a></textarea>
        """#
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.xhtml", mediaType: .xhtml, content: Self.xhtml(head: head, body: body)),
        ])

        let served = try await served("chapter.xhtml", from: viewModel)

        XCTAssertFalse(served.contains("raw-title.example"))
        assertEveryMention(of: "https://raw-style.example/", isWrappedIn: served)
        assertEveryMention(of: "https://raw-script.example/", isWrappedIn: served)
        assertEveryMention(of: "https://raw-textarea.example/", isWrappedIn: served)
    }

    /// An XML comment ends at `-->` and nowhere else: `<!-->` opens one.
    func testAnXMLCommentEndsOnlyAtItsTerminator() async throws {
        let body = #"""
        <!--><a id="in-comment" href="https://in-comment.example/">c</a>-->
        <!--><style>--><a href="https://after-comment.example/">x</a>
        """#
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.xhtml", mediaType: .xhtml, content: Self.xhtml(body: body)),
        ])

        let served = try await served("chapter.xhtml", from: viewModel)

        XCTAssertTrue(served.contains(#"<!--><a id="in-comment" href="https://in-comment.example/">c</a>-->"#), "a comment's text was rewritten")
        assertEveryMention(of: "https://after-comment.example/", isWrappedIn: served)
    }

    /// An XML processing instruction ends at `?>`, not at the first `>`.
    func testAnXMLProcessingInstructionEndsAtItsTerminator() async throws {
        let head = #"<?x ><!--?><link rel="preconnect" href="https://after-instruction.example/"/><!-- -->"#
        let body = #"<p><?keep <a href="https://in-instruction.example/">?></p>"#
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.xhtml", mediaType: .xhtml, content: Self.xhtml(head: head, body: body)),
        ])

        let served = try await served("chapter.xhtml", from: viewModel)

        XCTAssertFalse(served.contains("after-instruction.example"))
        XCTAssertTrue(served.contains(body), "a processing instruction's text was rewritten")
    }

    /// A construct that does not end is not a reason to stop: what follows it is judged.
    func testAnXMLConstructThatNeverEndsLeavesNothingUnjudged() async throws {
        let openers = [
            "a comment": "<!-- open ",
            "a CDATA section": "<![CDATA[ open ",
            "a processing instruction": "<?open ",
            // Without the `>`, the link would be inside the tag, where no parser opens one.
            "an attribute value holding a >": #"<p title="open> "#,
        ]
        for (name, opener) in openers {
            let body = "<p>before</p>" + opener + #"<a href="https://after-open.example/">x</a>"#
            let viewModel = makeViewModel(documents: [
                ServedDocument(href: "chapter.xhtml", mediaType: .xhtml, content: Self.xhtml(body: body)),
            ])

            let served = try await served("chapter.xhtml", from: viewModel)

            XCTAssertTrue(served.contains(#"<a href="x-hearth-outbound:https://after-open.example/">"#), name)
        }
    }

    /// An internal subset can define an entity that holds a link or a tag, so the document is
    /// served without it. `]` and `>` inside a comment, an instruction or a literal do not end it.
    func testAnXMLDocumentIsServedWithoutItsInternalSubset() async throws {
        func document(subset: String) -> String {
            #"<?xml version="1.0"?>"# + "\n"
                + #"<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd" "# + subset + ">\n"
                + #"<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink">"#
                + #"<a id="entity" xlink:href="&host;"><text>e</text></a></svg>"#
        }
        let subset = #"""
        [
          <!ENTITY host "https://entity.example/">
          <!-- ]> -->
          <?instruction ]> ?>
          <!ENTITY quoted ']>'>
        ]
        """#
        let viewModel = makeViewModel(layout: .fixed, documents: [
            ServedDocument(href: "page.svg", mediaType: .svg, content: document(subset: subset)),
        ])

        let served = try await served("page.svg", from: viewModel)

        XCTAssertEqual(served, document(subset: ""))
    }

    /// The external identifier stays, since WebKit reads the XHTML entities by it; a `[` or a `>`
    /// in one of its literals starts no subset and ends no declaration.
    func testADocumentTypeDeclarationWithoutAnInternalSubsetIsServedAsWritten() async throws {
        let declarations = [
            #"<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.1//EN" "http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd">"#,
            #"<!DOCTYPE html SYSTEM "a[b>c">"#,
            #"<!DOCTYPE html SYSTEM 'a[b>c"'>"#,
        ]
        for declaration in declarations {
            let original = declaration
                + #"<html xmlns="http://www.w3.org/1999/xhtml"><head><title>T</title></head>"#
                + #"<body><a href="https://plain.example/">p</a></body></html>"#
            let viewModel = makeViewModel(layout: .fixed, documents: [
                ServedDocument(href: "page.xhtml", mediaType: .xhtml, content: original),
            ])

            let served = try await served("page.xhtml", from: viewModel)

            XCTAssertEqual(
                served,
                original.replacingOccurrences(of: #"href="https://"#, with: #"href="x-hearth-outbound:https://"#),
                declaration
            )
        }
    }

    /// An internal subset that never ends is not served: nothing in it has been judged.
    func testAnInternalSubsetThatNeverEndsIsNotServed() async throws {
        let prolog = #"<?xml version="1.0"?><!DOCTYPE svg "#
        let rest = #"[<!ENTITY host "https://entity.example/"><svg xmlns="http://www.w3.org/2000/svg"><a href="&host;"/></svg>"#
        let viewModel = makeViewModel(layout: .fixed, documents: [
            ServedDocument(href: "page.svg", mediaType: .svg, content: prolog + rest),
        ])

        let served = try await served("page.svg", from: viewModel)

        XCTAssertEqual(served, prolog)
    }

    /// An XML name starts with more than an ASCII letter.
    func testAnXMLElementIsJudgedWhateverItsNameStartsWith() async throws {
        let body = #"""
        <_m:mi xmlns:_m="http://www.w3.org/1998/Math/MathML" href="https://name-underscore.example/">x</_m:mi>
        <\#u{E9}:mi xmlns:\#u{E9}="http://www.w3.org/1998/Math/MathML" href="https://name-accent.example/">x</\#u{E9}:mi>
        """#
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.xhtml", mediaType: .xhtml, content: Self.xhtml(body: body)),
        ])

        let served = try await served("chapter.xhtml", from: viewModel)

        assertEveryMention(of: "https://name-underscore.example/", isWrappedIn: served)
        assertEveryMention(of: "https://name-accent.example/", isWrappedIn: served)
    }

    /// WebKit renders every XML media type as a document, with live XHTML-namespace elements.
    func testADocumentOfAnyXMLMediaTypeIsRewritten() async throws {
        let content = Self.xhtml(
            head: #"<link rel="preconnect" href="https://hint-preconnect.example/"/>"#,
            body: #"<p><a id="plain" href="https://plain.example/">plain</a></p>"#
        )
        for mediaType in ["application/xml", "text/xml", "text/xsl", "application/atom+xml", "application/x-dtbncx+xml"] {
            let viewModel = try makeViewModel(layout: .fixed, documents: [
                ServedDocument(href: "document.xml", mediaType: XCTUnwrap(MediaType(mediaType)), content: content),
            ])

            let served = try await served("document.xml", from: viewModel)

            XCTAssertFalse(served.contains("hint-preconnect.example"), mediaType)
            XCTAssertTrue(served.contains(#"<a id="plain" href="x-hearth-outbound:https://plain.example/">"#), mediaType)
        }
    }

    // MARK: - How the pass reads an HTML document

    /// An HTML document has no skipped spans: the pass does not decide where a comment or raw text
    /// ends, or which namespace an element is in, so every tag is judged. One document per row.
    func testEveryTagInAnHTMLDocumentIsJudged() async throws {
        let rows = [
            "a comment ended by --!>": #"<!-- x --!><a href="https://judged.example/">b</a><!-- y -->"#,
            "raw text in foreign content": #"<svg><style><a href="https://judged.example/">s</a></style></svg>"#,
            "a MathML link after an end tag the parser ignores":
                #"<math><mtext><div></math><mi href="https://judged.example/">x</mi></div></mtext></math>"#,
            "an attribute name that starts with =": #"<a =" href="https://judged.example/">e</a>"#,
            "a tag after a quote in a comment": #"<!-- <b title=" --><a href="https://judged.example/">q</a><!-- " -->"#,
            "raw text that never ends": #"<title><a href="https://judged.example/">t</a>"#,
            "script text": #"<script>write("<a href='https://judged.example/'>s</a>")</script>"#,
        ]
        for (name, body) in rows {
            let viewModel = makeViewModel(documents: [
                ServedDocument(href: "chapter.html", mediaType: .html, content: Self.html(body: body)),
            ])

            let served = try await served("chapter.html", from: viewModel)

            XCTAssertEqual(served.components(separatedBy: "x-hearth-outbound:https://judged.example/").count, 2, name)
            XCTAssertEqual(served.components(separatedBy: "https://judged.example/").count, 2, name)
        }
    }

    /// A `srcdoc` document is read as HTML whatever its parent is.
    func testEveryTagInASrcdocDocumentIsJudged() async throws {
        let body = Self.srcdocFrame(#"<!-- <a href="https://srcdoc-comment.example/">c</a> -->"#)
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.xhtml", mediaType: .xhtml, content: Self.xhtml(body: body)),
        ])

        let served = try await served("chapter.xhtml", from: viewModel)

        assertEveryMention(of: "https://srcdoc-comment.example/", isWrappedIn: served)
    }

    /// `&nvgt;`, `&nvlt;` and `&bne;` decode to an ASCII character and a combining mark, so they
    /// can end a tag or give an attribute its value in the document a `srcdoc` attribute holds.
    func testANamedReferenceThatDecodesToASCIIAndAMarkIsDecoded() async throws {
        let frame = #"<iframe srcdoc="&lt;a href=https://marked.example/&nvgt;n&lt;/a&gt;&lt;p title&bne;x&gt;&nvlt;/p&gt;"></iframe>"#
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.html", mediaType: .html, content: Self.html(body: frame)),
        ])

        let served = try await served("chapter.html", from: viewModel)

        XCTAssertTrue(served.contains(
            #"<iframe srcdoc="&lt;a href=x-hearth-outbound:https://marked.example/>\#u{20D2}n&lt;/a>&lt;p title=\#u{20E5}x>&lt;\#u{20D2}/p>"></iframe>"#
        ))
    }

    /// A hint inside an earlier hint's attribute is not removed, since the earlier removal wins,
    /// and an attribute only the inner hint reached is still judged.
    func testAnAttributeOfAHintWhoseRemovalLosesIsStillJudged() throws {
        let document = #"<link rel=preconnect href=//a.example title="> <link rel=preconnect href=//b.example x="> <a id="q" href="https://leak.example/">L</a>"#
        let base = try publicationBaseURL()

        for syntax in [EPUBServedDocumentRewrite.Syntax.xml, .html] {
            let rewrite = EPUBServedDocumentRewrite(publicationBaseURL: base, syntax: syntax)

            let served = String(decoding: rewrite(Data(document.utf8)), as: UTF8.self)

            XCTAssertEqual(served, #" <a id="q" href="x-hearth-outbound:https://leak.example/">L</a>"#, "\(syntax)")
        }
    }

    // MARK: - The charset a judged document is served with

    /// The bytes the pass judges are the bytes WebKit decodes: the response states the encoding
    /// the document was read in, and the manifest's own `charset` is not sent.
    func testAJudgedDocumentIsServedWithTheCharsetItWasReadIn() async throws {
        let document = #"<?xml version="1.0"?><html xmlns="http://www.w3.org/1999/xhtml"><body><p>caf\#u{E9}</p></body></html>"#
        let latin1 = try XCTUnwrap(document.data(using: .isoLatin1))
        XCTAssertNil(String(data: latin1, encoding: .utf8), "Setup: the fixture must not be UTF-8")
        let viewModel = try makeViewModel(layout: .fixed, documents: [
            ServedDocument(href: "declared.xhtml", mediaType: XCTUnwrap(MediaType("application/xhtml+xml;charset=utf-16")), content: document),
            ServedDocument(href: "plain.html", mediaType: .html, content: document),
            ServedDocument(href: "marked.xhtml", mediaType: .xhtml, data: Self.utf16(document, .utf16LittleEndian, [0xFF, 0xFE])),
            ServedDocument(href: "unmarked.svg", mediaType: .svg, data: Self.utf16(document, .utf16BigEndian, [])),
            ServedDocument(href: "legacy.html", mediaType: .html, data: latin1),
            ServedDocument(href: "feed.xml", mediaType: XCTUnwrap(MediaType("application/atom+xml;profile=opds-catalog")), content: document),
        ])
        let expected = [
            "declared.xhtml": "application/xhtml+xml;charset=UTF-8",
            "plain.html": "text/html;charset=UTF-8",
            "marked.xhtml": "application/xhtml+xml;charset=UTF-16LE",
            "unmarked.svg": "image/svg+xml;charset=UTF-16BE",
            "legacy.html": "text/html;charset=WINDOWS-1252",
            "feed.xml": "application/atom+xml;charset=UTF-8",
        ]

        for (href, contentType) in expected {
            let response = try await respond(to: publicationURL(href, in: viewModel), from: viewModel)
            XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Type"), contentType, href)
        }
    }

    /// Only a document the pass judges has its charset stated for it.
    func testAResourceThePassDoesNotJudgeKeepsItsDeclaredMediaType() async throws {
        let viewModel = try makeViewModel(documents: [
            ServedDocument(href: "style.css", mediaType: XCTUnwrap(MediaType("text/css;charset=utf-16")), content: "p { margin: 0 }"),
        ])

        let response = try await respond(to: publicationURL("style.css", in: viewModel), from: viewModel)

        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Type"), "text/css;charset=UTF-16")
    }

    /// The charset is read from the whole document, so a judged document is served whole even
    /// when a byte range is asked for.
    func testAJudgedDocumentIsServedWholeWhenARangeIsAskedFor() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("page.xhtml")
        try Data(Self.xhtml(body: "<p>Chapter</p>").utf8).write(to: fileURL)
        let viewModel = try makeViewModel(layout: .fixed, documents: [
            ServedDocument(href: "page.xhtml", mediaType: .xhtml, resource: FileResource(file: XCTUnwrap(FileURL(url: fileURL)))),
        ])
        var request = try URLRequest(url: publicationURL("page.xhtml", in: viewModel))
        request.setValue("bytes=0-9", forHTTPHeaderField: "Range")

        let response = try await respond(to: request, from: viewModel)

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Type"), "application/xhtml+xml;charset=UTF-8")
    }

    // MARK: - Embedded tabs and newlines

    /// A URL parser drops tabs and newlines wherever they are, so a scheme or its slashes written
    /// around one still name a host.
    func testATabOrNewlineInsideAURLDoesNotHideItsHost() async throws {
        let rows = [
            "a newline reference in the scheme": #"ht&#10;tps://judged.example/a"#,
            "a tab reference between the slashes": #"https:/&#9;/judged.example/a"#,
            "a carriage return reference before the slashes": #"https:&#13;//judged.example/a"#,
            "named references": #"h&Tab;ttps:&NewLine;//judged.example/a"#,
            "a literal newline in the scheme": "htt\nps://judged.example/a",
            "a literal tab after a protocol-relative slash": "/\t/judged.example/a",
        ]
        for (name, href) in rows {
            let viewModel = makeViewModel(documents: [
                ServedDocument(href: "chapter.html", mediaType: .html, content: Self.html(body: #"<a href="\#(href)">t</a>"#)),
            ])

            let served = try await served("chapter.html", from: viewModel)

            let scheme = href.hasPrefix("/") ? "readium" : "https"
            XCTAssertTrue(served.contains(#"<a href="x-hearth-outbound:\#(scheme)://judged.example/a">"#), name)
        }
    }

    // MARK: - Documents that are cut short or built to be costly

    /// Whatever byte a document ends at, a link whose tag is complete has been judged.
    func testADocumentCutAtAnyByteServesNoCompleteLinkUnjudged() throws {
        let document = #"""
        <?xml version="1.0"?><!DOCTYPE html [<!ENTITY e "v">]><html><head><title>T</title>
        <link rel="preconnect" href="https://cut-hint.example/"/></head><body>
        <!-- a comment --><![CDATA[ a section ]]><?an instruction?>
        <p title='single'>x</p><a id="1" href="https://cut-1.example/">1</a>
        <u x='open><b title="unclosed><a id="2" href="https://cut-2.example/">2</a>
        <iframe srcdoc="&lt;a href=&quot;https://cut-3.example/&quot;&gt;3&lt;/a&gt;"></iframe>
        <a id="4" href="https&#58;//cut-4.example/">4</a><i x=y z><a id="5" href=//cut-5.example/a>5</a>
        </body></html>
        """#
        let unjudged = [
            #"href="https://cut-hint.example/"/>"#,
            #"href="https://cut-1.example/">"#,
            #"href="https://cut-2.example/">"#,
            #"&quot;https://cut-3.example/&quot;&gt;3&lt;/a&gt;">"#,
            #"href="https&#58;//cut-4.example/">"#,
            "href=//cut-5.example/a>",
        ]
        for fragment in unjudged {
            XCTAssertTrue(document.contains(fragment), "Setup: \(fragment)")
        }
        let base = try publicationBaseURL()
        let bytes = Array(document.utf8)

        for syntax in [EPUBServedDocumentRewrite.Syntax.xml, .html] {
            let rewrite = EPUBServedDocumentRewrite(publicationBaseURL: base, syntax: syntax)
            for length in 0 ... bytes.count {
                let served = String(decoding: rewrite(Data(bytes[..<length])), as: UTF8.self)
                for fragment in unjudged where served.contains(fragment) {
                    XCTFail("\(syntax), cut at \(length): \(fragment)")
                }
            }
        }
    }

    /// A `>` in a quoted value lets tags overlap, so a document built to make each read long, or to
    /// have one `srcdoc` read from many tags, must cost no more than a few passes. The bound is
    /// seconds where a pass takes milliseconds and reading each tag to the end takes minutes.
    func testADocumentBuiltToBeReadManyTimesCostsAFewPasses() throws {
        let size = 64 * 1024
        func filled(with unit: String) -> String {
            String(repeating: unit, count: size / unit.utf8.count)
        }
        var nested = #"<a href="https://nested.example/">n</a>"#
        for _ in 1 ... 8 {
            let escaped = nested
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "<", with: "&lt;")
            nested = String(repeating: "<i ", count: 6) + #"srcdoc=""# + escaped + #"">"#
        }
        // Each depth decodes one level and exposes a `>` that completes every tag before it.
        var escapes = ["&gt;"]
        for _ in 3 ... 8 {
            escapes.append(escapes[escapes.count - 1].replacingOccurrences(of: "&", with: "&amp;"))
        }
        let rows = [
            "a start tag that never closes": filled(with: "<a "),
            "a tag name that never ends": filled(with: "<aaaa"),
            "an unquoted value that never ends": filled(with: "<a/x=y"),
            "quoted values that pair up to the end": filled(with: #"<a x=""#) + #"">"#,
            // Two reads run to the end, each opened after a `>` in the other's quoted value, and
            // every later tag reaches an attribute one of them read.
            "tags that each rejoin a read two tags back": filled(with: #"<a x=">'<a y='>""#),
            "a srcdoc read from many tags": nested,
            "tags that each own an href value running to the end": filled(with: "<a/href=") + ">",
            "tags that each own an outside href running to the end": filled(with: "<a/href=http:") + ">",
            "hints that each own a rel value running to the end": filled(with: "<link/rel=") + ">",
            "tags that each own a srcdoc value running to the end": filled(with: "<i/srcdoc=") + ">",
            "srcdoc values that nest at every depth":
                String(repeating: "<i/srcdoc=", count: 64) + "x" + escapes.reversed().joined() + ">",
        ]
        let base = try publicationBaseURL()

        for (name, document) in rows {
            for syntax in [EPUBServedDocumentRewrite.Syntax.xml, .html] {
                let rewrite = EPUBServedDocumentRewrite(publicationBaseURL: base, syntax: syntax)
                let elapsed = ContinuousClock().measure { _ = rewrite(Data(document.utf8)) }
                XCTAssertLessThan(elapsed, .seconds(3), "\(name), \(syntax)")
            }
        }
    }

    /// Three tags in different quote states can each own a `srcdoc` holding the same document, at
    /// every depth, so the documents a chapter holds could be read thousands of times over. Every
    /// byte a `srcdoc` document is read for counts against a budget, and past it a `srcdoc` is
    /// served empty, as one nested too deep is.
    func testSrcdocDocumentsOwnedThriceAtEveryDepthCostAFewPasses() throws {
        let rewrite = try EPUBServedDocumentRewrite(publicationBaseURL: publicationBaseURL(), syntax: .html)
        var served = Data()

        let elapsed = ContinuousClock().measure {
            served = rewrite(Data(Self.chapterWithSrcdocsOwnedThrice(around: String(repeating: "x", count: 4000)).utf8))
        }

        XCTAssertLessThan(elapsed, .seconds(3))
        XCTAssertTrue(String(decoding: served, as: UTF8.self).contains("<p>Chapter</p>"), "the chapter was not served")
    }

    /// A `srcdoc` past the budget is not read, so it must not be served either.
    func testASrcdocPastTheReadBudgetServesNoUnjudgedLink() throws {
        let chapter = Self.chapterWithSrcdocsOwnedThrice(around: String(repeating: "x", count: 4000))
            + Self.srcdocFrame(#"<a href="https://deep.example/">deep</a>"#)
        let rewrite = try EPUBServedDocumentRewrite(publicationBaseURL: publicationBaseURL(), syntax: .html)

        let served = String(decoding: rewrite(Data(chapter.utf8)), as: UTF8.self)

        XCTAssertTrue(served.contains("<p>Chapter</p>"), "the chapter was not served")
        assertNoLiveMention(of: "https://deep.example/", in: served, "a srcdoc past the budget")
    }

    /// Re-quoting writes a bare `<` as `&lt;`, and each `srcdoc` around it escapes that again, so
    /// three of them would serve it 12 times its size. What re-quoting writes counts against a
    /// budget, and past it a `srcdoc` is served empty.
    func testRequotingNestedSrcdocDocumentsDoesNotMultiplyTheChaptersSize() throws {
        var document = #"<a href="https://deep.example/">deep</a>"# + String(repeating: "<", count: 256 * 1024)
        for _ in 1 ... 3 {
            let escaped = document
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "\"", with: "&quot;")
            document = #"<iframe srcdoc=""# + escaped + #""></iframe>"#
        }
        let chapter = Data(Self.html(body: "<p>Chapter</p>" + document).utf8)
        let rewrite = try EPUBServedDocumentRewrite(publicationBaseURL: publicationBaseURL(), syntax: .html)

        let served = rewrite(chapter)

        XCTAssertLessThan(served.count, 8 * chapter.count)
        let text = String(decoding: served, as: UTF8.self)
        XCTAssertTrue(text.contains("<p>Chapter</p>"), "the chapter was not served")
        assertNoLiveMention(of: "https://deep.example/", in: text, "a srcdoc past the budget")
    }

    /// Each pass here removes one hint and so opens the next one. A document the passes do not
    /// settle still holds one, and is served empty, in UTF-16 too.
    func testADocumentThePassesDoNotSettleIsServedEmpty() throws {
        let rewrite = try EPUBServedDocumentRewrite(publicationBaseURL: publicationBaseURL(), syntax: .html)
        func chapter(chainedHints: Int) -> String {
            "<p>Chapter</p>" + String(repeating: "<", count: chainedHints)
                + (1 ... chainedHints).map { "link rel=preconnect href=https://e\($0).example/>" }.joined()
        }

        XCTAssertEqual(rewrite(Data(chapter(chainedHints: 3).utf8)), Data("<p>Chapter</p>".utf8))
        XCTAssertEqual(rewrite(Data(chapter(chainedHints: 4).utf8)), Data())
        let mark: [UInt8] = [0xFF, 0xFE]
        XCTAssertEqual(try rewrite(Self.utf16(chapter(chainedHints: 3), .utf16LittleEndian, mark)), try Self.utf16("<p>Chapter</p>", .utf16LittleEndian, mark))
        XCTAssertEqual(try rewrite(Self.utf16(chapter(chainedHints: 4), .utf16LittleEndian, mark)), Data(mark))
    }

    /// A chapter whose `document` nine levels of `srcdoc` hold, each owned by three tags.
    private static func chapterWithSrcdocsOwnedThrice(around document: String) -> String {
        func escaped(_ document: String) -> String {
            document
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "'", with: "&#39;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: " ", with: "&#32;")
        }
        var document = document
        for _ in 1 ... 9 {
            document = #"<a srcdoc="><b srcdoc='><c srcdoc="# + escaped(document) + #"'">"#
        }
        return "<p>Chapter</p>" + document
    }

    /// Every mention of `url` in the served document is the wrapped URL. There may be none.
    private func assertNoLiveMention(
        of url: String,
        in served: String,
        _ name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(
            served.components(separatedBy: url).count,
            served.components(separatedBy: "x-hearth-outbound:" + url).count,
            "\(name): \(url) is served unwrapped",
            file: file,
            line: line
        )
    }

    /// The pass judges tags a parser may never open, and an edit to one of them can change how the
    /// real tag around it reads: a removed hint takes the real closing quote with it, a re-quoted
    /// `srcdoc` swaps quote characters, a slash for a backslash ends an attribute name. Only
    /// bytes the pass finds nothing to change in are served.
    func testAnEditToATagNoParserOpensServesNoLiveOutsideLink() async throws {
        // Each row's text, so that serving nothing cannot pass.
        let rows: [(String, MediaType, String, String)] = [
            ("a removed hint", .html, Self.html(body: #"<a title="><link rel=preconnect href=https://e2.example/ q='"'> " href=https://evil.example/ >Tap here</a>"#), "Tap here"),
            ("a re-quoted srcdoc", .html, Self.html(body: #"<a title='><s srcdoc="&#39; href=https://evil.example/ x=&#39; <a href=https://other.example/>">'>text</a>"#), ">text<"),
            ("a slash for a backslash", .html, Self.html(body: #"<a title='><s href="https://x.example/' q\href=https://evil.example/ y="">text</a>"#), ">text<"),
            ("a removed hint inside a hint", .html, Self.html(head: #"<link rel=preconnect title="><link rel=preconnect href=https://e2.example/ q='"'> " href=https://evil.example/ >"#, body: "<p>Chapter</p>"), "<p>Chapter</p>"),
            ("a srcdoc in a well-formed XHTML chapter", .xhtml, Self.xhtml(body: #"<p>Chapter</p><iframe srcdoc="&lt;a title=&quot;>&lt;link rel=preconnect href=https://e2.example/ q='&quot;'> &quot; href=https://evil.example/ >Tap here&lt;/a>"/>"#), "<p>Chapter</p>"),
            ("a removed hint in SVG", .svg, #"<svg xmlns="http://www.w3.org/2000/svg"><a title="><link rel=preconnect href=https://e2.example/ q='"'> " href="https://evil.example/"><text y="20">Tap</text></a></svg>"#, ">Tap<"),
        ]
        for (name, mediaType, content, text) in rows {
            let href = mediaType == .svg ? "page.svg" : mediaType == .xhtml ? "page.xhtml" : "page.html"
            let viewModel = makeViewModel(layout: .fixed, documents: [
                ServedDocument(href: href, mediaType: mediaType, content: content),
            ])

            let served = try await served(href, from: viewModel)

            XCTAssertTrue(served.contains(text), "\(name): the document was not served")
            for host in ["https://evil.example/", "https://e2.example/", "https://other.example/"] {
                assertNoLiveMention(of: host, in: served, name)
            }
        }
    }

    private func publicationBaseURL() throws -> AbsoluteURL {
        let viewModel = makeViewModel(documents: [
            ServedDocument(href: "chapter.html", mediaType: .html, content: ""),
        ])
        return try XCTUnwrap(viewModel.publicationBaseURL)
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

        /// A document whose content is decided after the view model exists.
        init(href: String, mediaType: MediaType, box: DocumentBox) {
            self.href = href
            self.mediaType = mediaType
            resource = DataResource { .success(Data(box.get().utf8)) }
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
                metadata: Metadata(title: "Served document rewrite", layout: layout),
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

    private func servedData(_ href: String, from viewModel: EPUBNavigatorViewModel) async throws -> Data {
        let relativeHREF = try XCTUnwrap(RelativeURL(path: href))
        let optionalResponse = await viewModel.serve(href: relativeHREF)
        let response = try XCTUnwrap(optionalResponse)
        return try await response.0.read().get()
    }

    private func served(_ href: String, from viewModel: EPUBNavigatorViewModel) async throws -> String {
        let data = try await servedData(href, from: viewModel)
        return try XCTUnwrap(String(data: data, encoding: .utf8))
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

/// Holds a document's content for a resource that reads it when served.
private final class DocumentBox: @unchecked Sendable {
    private let lock = NSLock()
    private var content = ""

    func set(_ content: String) {
        lock.withLock { self.content = content }
    }

    func get() -> String {
        lock.withLock { content }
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

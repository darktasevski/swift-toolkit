//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumNavigator
import ReadiumShared
import WebKit
import XCTest

/// No page of a packaged publication reaches a host outside it, however the page came to ask.
@MainActor
final class EPUBSpreadViewOutsideLoadBlockTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        try await EPUBOutsideLoadBlock.prepare()
    }

    /// Each chapter asks for a connection the `Content-Security-Policy` does not cover. The host is
    /// a listener on this machine, which the data store's proxy does not cover either. The run
    /// without the block is the control: it shows that the chapter does connect.
    func testNoChapterReachesAnOutsideHostHoweverItAsks() async throws {
        func hint(_ host: String) -> String {
            "<link rel='preconnect' href='\(host)'/>"
        }
        let rows: [(name: String, mediaType: MediaType, chapter: (String) -> String, frame: (type: String, content: (String) -> String)?)] = [
            ("a resource hint", .xhtml, { Self.xhtml(head: hint($0)) }, nil),
            ("a hint an XSL transform builds", .xhtml, { host in
                ##"<?xml-stylesheet type="text/xsl" href="#s"?>"## + Self.xhtml(body: """
                <xsl:stylesheet xmlns:xsl="http://www.w3.org/1999/XSL/Transform" id="s" xml:id="s" version="1.0">
                <xsl:template match="/"><html xmlns="http://www.w3.org/1999/xhtml"><head><xsl:element name="link">
                <xsl:attribute name="rel">preconnect</xsl:attribute><xsl:attribute name="href">\(host)</xsl:attribute>
                </xsl:element></head><body>Built</body></html></xsl:template></xsl:stylesheet>
                """)
            }, nil),
            ("a hint Readium CSS uncovers in a comment", .xhtml, { host in
                Self.xhtml(body: #"<p>Chapter</p><!-- <body - dir=""->"# + hint(host) + " -->")
            }, nil),
            ("a hint in a srcdoc frame", .html, { host in
                "<!doctype html><html><body><iframe srcdoc=\"\(hint(host))\"></iframe></body></html>"
            }, nil),
            ("a hint in a frame with a mislabelled type", .html, { _ in
                "<!doctype html><html><body><iframe src='frame.dat'></iframe></body></html>"
            }, ("text/html,x", { "<!doctype html><html><head>\(hint($0))</head><body>Frame</body></html>" })),
        ]

        for row in rows {
            for isBlocked in [false, true] {
                let counter = try await ConnectionCounter.started()
                guard case let .hostPort(host, port) = counter.endpoint else {
                    return XCTFail("the counter has no host and port")
                }
                let address = "http://\(host):\(port)/"
                let spreadView = makeSpreadView(
                    mediaType: row.mediaType,
                    chapter: row.chapter(address),
                    frame: row.frame.map { ($0.type, $0.content(address)) },
                    blocksOutsideLoads: isBlocked
                )
                try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)

                if isBlocked {
                    try await ContinuousClock().sleep(for: .seconds(1))
                    XCTAssertEqual(counter.count, 0, row.name)
                } else {
                    do {
                        try await EPUBSpreadViewHosting.waitUntil { counter.count > 0 }
                    } catch {
                        XCTFail("Setup: \(row.name) makes no connection even without the block")
                    }
                }
            }
        }
    }

    /// The block does not cover the connection WebKit makes for a link's own click, so the click
    /// script has to see the link, inside a closed shadow root too. The control is a click the script
    /// leaves to WebKit.
    func testAClickOnALinkInAClosedShadowRootReachesNoHost() async throws {
        guard #available(iOS 27.0, *) else {
            throw XCTSkip("Before iOS 27 no script sees into a closed shadow root")
        }
        for isReported in [false, true] {
            let counter = try await ConnectionCounter.started()
            guard case let .hostPort(host, port) = counter.endpoint else {
                return XCTFail("the counter has no host and port")
            }
            let address = "http://\(host):\(port)/"
            let spreadView = makeSpreadView(
                mediaType: .html,
                chapter: "<!doctype html><html><body><a id='link' href='\(address)'>Link</a><div id='host'></div></body></html>"
            )
            let delegate = RecordingSpreadDelegate()
            spreadView.delegate = delegate
            try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
            if !isReported {
                spreadView.externalLinkActivationBridge.disableMessageHandler()
            }

            _ = try await spreadView.webView.callAsyncJavaScript(
                """
                const link = document.getElementById("link");
                document.getElementById("host").attachShadow({ mode: "closed" }).append(link);
                link.click();
                """,
                arguments: [:],
                in: nil,
                contentWorld: .page
            )
            try await EPUBSpreadViewHosting.waitUntil { delegate.externalURLs == [URL(string: address)!] }

            if isReported {
                try await ContinuousClock().sleep(for: .seconds(1))
                XCTAssertEqual(counter.count, 0)
            } else {
                do {
                    try await EPUBSpreadViewHosting.waitUntil { counter.count > 0 }
                } catch {
                    XCTFail("Setup: the click makes no connection even when WebKit handles it")
                }
            }
        }
    }

    /// The page the block lets through is the publication's own: its stylesheet, its image and its
    /// frame all load.
    func testThePublicationsOwnResourcesStillLoad() async throws {
        let spreadView = makeSpreadView(
            mediaType: .html,
            chapter: """
            <!doctype html><html><head><link rel="stylesheet" href="style.css"></head>
            <body><p id="styled">Chapter</p><img id="image" src="image.svg"><iframe id="frame" src="frame.dat"></iframe></body></html>
            """,
            frame: ("text/html", "<!doctype html><html><body>Frame</body></html>")
        )
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)

        let loaded = try await spreadView.webView.callAsyncJavaScript(
            """
            return [
                getComputedStyle(document.getElementById("styled")).textIndent,
                String(document.getElementById("image").naturalWidth),
                document.getElementById("frame").contentDocument?.body?.textContent ?? "none",
            ];
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? [String]

        XCTAssertEqual(loaded, ["7px", "9", "Frame"])
    }

    /// WebKit compiles the block asynchronously. A spread built before it is ready must not show
    /// the page without it.
    func testASpreadBuiltWithoutTheBlockLoadsNothing() {
        let prepared = EPUBOutsideLoadBlock.ruleList
        EPUBOutsideLoadBlock.ruleList = nil
        defer { EPUBOutsideLoadBlock.ruleList = prepared }

        let spreadView = makeSpreadView(mediaType: .html, chapter: "<!doctype html><html><body>Chapter</body></html>")

        guard case .failed = spreadView.readiness.state else {
            return XCTFail("the spread is \(spreadView.readiness.state)")
        }
        XCTAssertFalse(spreadView.webView.isLoading)
        XCTAssertNil(spreadView.webView.url)
    }

    /// A publication served from its own base URL loads from outside by definition.
    func testAPublicationServedFromItsOwnBaseURLIsNotBlocked() {
        let chapter = Link(href: "chapter.html", mediaType: .html)
        let viewModel = EPUBNavigatorViewModel(
            publication: Publication(manifest: Manifest(
                metadata: Metadata(title: "Remote publication"),
                links: [Link(href: "https://example.invalid/book/manifest.json", rels: [.`self`])],
                readingOrder: [chapter]
            )),
            readingOrder: [chapter],
            config: .init()
        )
        XCTAssertFalse(viewModel.blocksOutsideLoads)
    }

    // MARK: - Fixtures

    private static func xhtml(head: String = "", body: String = "<p>Chapter</p>") -> String {
        #"<html xmlns="http://www.w3.org/1999/xhtml"><head><title>T</title>\#(head)</head><body>\#(body)</body></html>"#
    }

    private func makeSpreadView(
        mediaType: MediaType,
        chapter: String,
        frame: (type: String, content: String)? = nil,
        blocksOutsideLoads: Bool = true
    ) -> EPUBReflowableSpreadView {
        let link = Link(href: EPUBSpreadViewHosting.chapterHREF, mediaType: mediaType)
        var resources = [
            (Link(href: "style.css", mediaType: .css), "p { text-indent: 7px !important }"),
            (Link(href: "image.svg", mediaType: .svg), #"<svg xmlns="http://www.w3.org/2000/svg" width="9" height="9"/>"#),
        ]
        if let frame {
            resources.append((Link(href: "frame.dat", mediaType: MediaType(frame.type)), frame.content))
        }
        let publication = Publication(
            manifest: Manifest(
                metadata: Metadata(title: "Outside loads", layout: .reflowable),
                readingOrder: [link],
                resources: resources.map(\.0)
            ),
            container: CompositeContainer(([(link, chapter)] + resources).map { link, content in
                SingleResourceContainer(resource: DataResource(string: content), at: RelativeURL(path: link.href)!.anyURL)
            })
        )
        let viewModel = EPUBNavigatorViewModel(
            publication: publication,
            readingOrder: [link],
            config: .init(),
            blocksOutsideLoads: blocksOutsideLoads
        )
        let spreadView = EPUBReflowableSpreadView(
            viewModel: viewModel,
            spread: .single(EPUBSingleSpread(resource: EPUBSpreadResource(index: 0, link: link))),
            scripts: [],
            animatedLoad: false
        )
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        return spreadView
    }
}

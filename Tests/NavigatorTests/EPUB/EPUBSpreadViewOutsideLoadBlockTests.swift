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
final class EPUBSpreadViewOutsideLoadBlockTests: EPUBSpreadViewTestCase {
    // Each chapter asks for a connection the `Content-Security-Policy` does not cover. The host is a
    // listener on this machine, which the data store's proxy does not cover either.

    func testAResourceHintReachesNoOutsideHost() async throws {
        try await assertConnectsOnlyWithoutTheBlock { Self.xhtml(head: Self.hint($0)) }
    }

    func testAHintAnXSLTransformBuildsReachesNoOutsideHost() async throws {
        try await assertConnectsOnlyWithoutTheBlock { host in
            ##"<?xml-stylesheet type="text/xsl" href="#s"?>"## + Self.xhtml(body: """
            <xsl:stylesheet xmlns:xsl="http://www.w3.org/1999/XSL/Transform" id="s" xml:id="s" version="1.0">
            <xsl:template match="/"><html xmlns="http://www.w3.org/1999/xhtml"><head><xsl:element name="link">
            <xsl:attribute name="rel">preconnect</xsl:attribute><xsl:attribute name="href">\(host)</xsl:attribute>
            </xsl:element></head><body>Built</body></html></xsl:template></xsl:stylesheet>
            """)
        }
    }

    func testAHintReadiumCSSUncoversInACommentReachesNoOutsideHost() async throws {
        try await assertConnectsOnlyWithoutTheBlock { host in
            Self.xhtml(body: #"<p>Chapter</p><!-- <body - dir=""->"# + Self.hint(host) + " -->")
        }
    }

    func testAHintInASrcdocFrameReachesNoOutsideHost() async throws {
        try await assertConnectsOnlyWithoutTheBlock(mediaType: .html) { host in
            "<!doctype html><html><body><iframe srcdoc=\"\(Self.hint(host))\"></iframe></body></html>"
        }
    }

    func testAHintInAFrameWithAMislabelledTypeReachesNoOutsideHost() async throws {
        try await assertConnectsOnlyWithoutTheBlock(
            mediaType: .html,
            frame: ("text/html,x", { "<!doctype html><html><head>\(Self.hint($0))</head><body>Frame</body></html>" })
        ) { _ in "<!doctype html><html><body><iframe src='frame.dat'></iframe></body></html>" }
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
            let address = try Self.address(of: counter)
            let delegate = RecordingSpreadDelegate()
            let spreadView = try await loadedSpreadView {
                makeSpreadView(
                    mediaType: .html,
                    chapter: "<!doctype html><html><body><a id='link' href='\(address)'>Link</a><div id='host'></div></body></html>"
                )
            }
            spreadView.delegate = delegate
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
                try await assertNoConnection(to: counter, from: spreadView)
            } else {
                try await assertConnection(to: counter, "the click connects when WebKit handles it")
            }
        }
    }

    /// A frame sandboxed without `allow-scripts` runs the click script but none of its listeners, so
    /// a link there would connect when it is activated. Such a frame shows nothing.
    func testAFrameThatRunsNoListenerShowsNothing() async throws {
        let link = "<a target='_blank' accesskey='k' href='https://example.invalid/'>Link</a>"
        let html = (type: "text/html", content: "<!doctype html><html><body>\(link)</body></html>")
        let svg = (type: "image/svg+xml", content: """
        <svg xmlns="http://www.w3.org/2000/svg"><foreignObject width="100" height="100">
        <a xmlns="http://www.w3.org/1999/xhtml" target="_blank" href="https://example.invalid/">Link</a></foreignObject></svg>
        """)
        let rows: [(attributes: String, frame: (type: String, content: String), links: Int)] = [
            ("", html, 1),
            ("", svg, 1),
            ("sandbox='allow-same-origin'", html, 0),
            ("sandbox='allow-same-origin allow-popups'", html, 0),
            ("sandbox='allow-same-origin'", svg, 0),
        ]
        for row in rows {
            let spreadView = try await loadedSpreadView {
                makeSpreadView(
                    mediaType: .html,
                    chapter: "<!doctype html><html><body><iframe \(row.attributes) src='frame.dat'></iframe></body></html>",
                    frame: row.frame
                )
            }
            let links = try await spreadView.webView.callAsyncJavaScript(
                #"return document.querySelector("iframe").contentDocument.querySelectorAll("*|a").length;"#,
                arguments: [:],
                in: nil,
                contentWorld: .page
            ) as? Int
            XCTAssertEqual(links, row.links, "\(row.frame.type) \(row.attributes)")
        }
    }

    /// The page the block lets through is the publication's own: its stylesheet, its image and its
    /// frame all load.
    func testThePublicationsOwnResourcesStillLoad() async throws {
        let spreadView = try await loadedSpreadView {
            makeSpreadView(
                mediaType: .html,
                chapter: """
                <!doctype html><html><head><link rel="stylesheet" href="style.css"></head>
                <body><p id="styled">Chapter</p><img id="image" src="image.svg"><iframe id="frame" src="frame.dat"></iframe></body></html>
                """,
                frame: ("text/html", "<!doctype html><html><body>Frame</body></html>")
            )
        }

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

    /// Compiling writes to disk. A store that cannot be written stands in for a full disk.
    func testAListAnEarlierLaunchStoredIsUsedWithoutCompiling() async throws {
        try await withNothingPrepared { directory in
            try await EPUBOutsideLoadBlock.prepare(in: WKContentRuleListStore(url: directory))
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)

            EPUBOutsideLoadBlock.ruleList = nil
            try await EPUBOutsideLoadBlock.prepare(in: WKContentRuleListStore(url: directory))

            XCTAssertNotNil(EPUBOutsideLoadBlock.ruleList)
        }
    }

    /// The reader's Retry prepares again after a failure.
    func testAPreparationThatFailedIsTriedAgain() async throws {
        try await withNothingPrepared { directory in
            do {
                try await EPUBOutsideLoadBlock.prepare(in: nil)
                XCTFail("Setup: there is no store to prepare from")
            } catch {
                XCTAssertNil(EPUBOutsideLoadBlock.ruleList)
            }

            try await EPUBOutsideLoadBlock.prepare(in: WKContentRuleListStore(url: directory))

            XCTAssertNotNil(EPUBOutsideLoadBlock.ruleList)
        }
    }

    /// The second caller has no store of its own, so only the preparation under way can give it a list.
    func testCallersShareThePreparationUnderWay() async throws {
        try await withNothingPrepared { directory in
            let first = Task { try await EPUBOutsideLoadBlock.prepare(in: WKContentRuleListStore(url: directory)) }
            let second = Task { try await EPUBOutsideLoadBlock.prepare(in: nil) }

            try await first.value
            try await second.value
        }
    }

    private func withNothingPrepared(_ body: (_ emptyStore: URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let prepared = EPUBOutsideLoadBlock.ruleList
        defer {
            EPUBOutsideLoadBlock.ruleList = prepared
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        EPUBOutsideLoadBlock.ruleList = nil
        try await body(directory)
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

    // MARK: - Connections

    /// The run without the block is the control: it shows that the chapter does connect.
    private func assertConnectsOnlyWithoutTheBlock(
        mediaType: MediaType = .xhtml,
        frame: (type: String, content: (String) -> String)? = nil,
        chapter: (String) -> String
    ) async throws {
        for isBlocked in [false, true] {
            let counter = try await ConnectionCounter.started()
            let address = try Self.address(of: counter)
            let spreadView = try await loadedSpreadView {
                makeSpreadView(
                    mediaType: mediaType,
                    chapter: chapter(address),
                    frame: frame.map { ($0.type, $0.content(address)) },
                    blocksOutsideLoads: isBlocked
                )
            }
            if isBlocked {
                try await assertNoConnection(to: counter, from: spreadView)
            } else {
                try await assertConnection(to: counter, "the chapter connects without the block")
            }
        }
    }

    private func assertConnection(to counter: ConnectionCounter, _ setup: String) async throws {
        do {
            try await EPUBSpreadViewHosting.waitUntil { counter.count > 0 }
        } catch {
            XCTFail("Setup: \(setup)")
        }
    }

    /// Waits for a connection the same page makes once its block is lifted, so on a slow machine an
    /// earlier one has had the time to arrive as well.
    private func assertNoConnection(to counter: ConnectionCounter, from spreadView: EPUBSpreadView) async throws {
        let later = try await ConnectionCounter.started()
        spreadView.webView.configuration.userContentController.removeAllContentRuleLists()
        _ = try await spreadView.webView.callAsyncJavaScript(
            """
            const hint = document.createElementNS("http://www.w3.org/1999/xhtml", "link");
            hint.rel = "preconnect";
            hint.href = address;
            document.documentElement.append(hint);
            """,
            arguments: ["address": Self.address(of: later)],
            in: nil,
            contentWorld: .page
        )
        try await assertConnection(to: later, "the page connects once the block is lifted")
        XCTAssertEqual(counter.count, 0)
    }

    private static func address(of counter: ConnectionCounter) throws -> String {
        guard case let .hostPort(host, port) = counter.endpoint else {
            throw XCTestError(.failureWhileWaiting)
        }
        return "http://\(host):\(port)/"
    }

    /// These suites are the proof that the block works, so a web process that stalls, which skips a
    /// test elsewhere, gets one more try here and then fails.
    private func loadedSpreadView(
        _ make: () -> EPUBReflowableSpreadView
    ) async throws -> EPUBReflowableSpreadView {
        let first = make()
        do {
            try await EPUBSpreadViewHosting.waitForDocumentLoad(in: first)
            return first
        } catch is XCTSkip {
            let second = make()
            do {
                try await EPUBSpreadViewHosting.waitForDocumentLoad(in: second)
            } catch is XCTSkip {
                XCTFail("The chapter did not load in two tries")
                throw XCTestError(.timeoutWhileWaiting)
            }
            return second
        }
    }

    // MARK: - Fixtures

    private static func hint(_ host: String) -> String {
        "<link rel='preconnect' href='\(host)'/>"
    }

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

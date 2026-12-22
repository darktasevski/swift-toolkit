//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumNavigator
import ReadiumShared
import UIKit
import WebKit
import XCTest

/// What the publication's Content-Security-Policy does to a loaded spread: the book's own script
/// does not run, and the navigator's still does.
@MainActor
final class EPUBSpreadViewContentPolicyTests: XCTestCase {
    /// A spread loads nothing until the block on outside loads is ready.
    override func setUp() async throws {
        try await super.setUp()
        try await EPUBOutsideLoadBlock.prepare()
    }

    private static let chapterHREF = "chapter.html"
    private static let facingHREF = "facing.html"

    /// Each vector sets its own attribute on the root element if it runs.
    private static let scriptVectors = [
        "inline-script", "external-script", "load-handler", "error-handler", "javascript-link", "javascript-frame",
    ]

    private static let scriptedChapter = """
    <!doctype html>
    <html><head>
    <script>document.documentElement.setAttribute("data-inline-script", "ran");</script>
    <script src="marker.js"></script>
    </head>
    <body onload="document.documentElement.setAttribute('data-load-handler', 'ran')">
    <p>Chapter</p>
    <img src="missing.png" alt="" onerror="document.documentElement.setAttribute('data-error-handler', 'ran')">
    <p><a id="javascript-link" href="javascript:void(document.documentElement.setAttribute('data-javascript-link', 'ran'))">link</a></p>
    <iframe src="javascript:void(parent.document.documentElement.setAttribute('data-javascript-frame', 'ran'))"></iframe>
    </body></html>
    """

    private static let markerScript = #"document.documentElement.setAttribute("data-external-script", "ran");"#

    func testNoBookScriptRunsOnACurrentPreloadedOrRebuiltSpread() async throws {
        let fixture = makeFixture(layout: .reflowable, chapter: Self.scriptedChapter)
        let current = EPUBReflowableSpreadView(viewModel: fixture.viewModel, spread: fixture.spread, scripts: [], animatedLoad: false)
        current.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        // A preloaded spread is a second view over the same view model.
        let preloaded = EPUBReflowableSpreadView(viewModel: fixture.viewModel, spread: fixture.spread, scripts: [], animatedLoad: false)
        preloaded.frame = CGRect(x: 0, y: 0, width: 600, height: 800)

        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: current)
        try await assertNoScriptVectorRan(in: current, "current")

        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: preloaded)
        try await assertNoScriptVectorRan(in: preloaded, "preloaded")

        // A rebuilt spread loads its document again.
        current.loadSpread()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: current)
        try await assertNoScriptVectorRan(in: current, "rebuilt")
    }

    private static let srcdocChapter = ##"""
    <!doctype html><html><body><p>Chapter</p>
    <iframe id="srcdoc" srcdoc='<link rel="preconnect" href="https://srcdoc-hint.invalid/"><script>document.documentElement.setAttribute("data-ran","1")</script><p id="text">Caf&amp;eacute; &amp;amp; &amp;lt;b&amp;gt; "quoted" it&#39;s</p><a id="external" href="https://example.invalid/srcdoc?a=1&amp;amp;b=2">e</a><a id="internal" href="chapter2.html">i</a><iframe id="nested" srcdoc="<a id=&amp;quot;deep&amp;quot; href=&amp;quot;https://example.invalid/deep&amp;quot;>d</a>"></iframe>'></iframe>
    </body></html>
    """##

    /// A book's `srcdoc` frame is a document WebKit asks the navigation policy about. It inherits
    /// the publication's policy, and shows what the book wrote.
    func testASrcdocFrameLoadsUnderThePolicyAsTheBookWroteIt() async throws {
        let fixture = makeFixture(layout: .reflowable, chapter: Self.srcdocChapter)
        let spreadView = EPUBReflowableSpreadView(viewModel: fixture.viewModel, spread: fixture.spread, scripts: [], animatedLoad: false)
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)

        let found = try await spreadView.webView.callAsyncJavaScript(
            """
            const deadline = performance.now() + 10000;
            const frame = () => document.getElementById("srcdoc").contentDocument;
            const deep = () => frame()?.getElementById("nested")?.contentDocument?.getElementById("deep");
            while (!deep() && performance.now() < deadline) {
                await new Promise(resolve => setTimeout(resolve, 20));
            }
            const child = frame();
            return {
                url: child?.URL ?? "none",
                text: child?.getElementById("text")?.textContent ?? "none",
                external: child?.getElementById("external")?.getAttribute("href") ?? "none",
                internal: child?.getElementById("internal")?.getAttribute("href") ?? "none",
                deep: deep()?.getAttribute("href") ?? "none",
                hints: String(child?.querySelectorAll("link").length ?? -1),
                scriptRan: child?.documentElement.getAttribute("data-ran") ?? "no",
            };
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? [String: String]

        XCTAssertEqual(found, [
            "url": "about:srcdoc",
            "text": #"Café & <b> "quoted" it's"#,
            "external": "https://example.invalid/srcdoc?a=1&b=2",
            "internal": "chapter2.html",
            "deep": "https://example.invalid/deep",
            "hints": "1",
            "scriptRan": "no",
        ])
    }

    /// A refresh is not the reader's: neither one to another document of the book nor one of the
    /// same document moves the spread off the document it loaded. Each would start a main-frame
    /// document of its own, which the document count records.
    func testARefreshInTheMainFrameLeavesTheSpreadOnItsDocument() async throws {
        for (name, refresh) in [("another document", "0;url=\(Self.facingHREF)"), ("the same document", "0")] {
            let chapter = #"<!doctype html><html><head><meta http-equiv="refresh" content="\#(refresh)"></head><body><p>Chapter</p></body></html>"#
            let fixture = makeFixture(layout: .reflowable, chapter: chapter)
            let spreadView = EPUBReflowableSpreadView(
                viewModel: fixture.viewModel,
                spread: fixture.spread,
                scripts: [EPUBSpreadViewHosting.mainFrameDocumentCounter],
                animatedLoad: false
            )
            spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
            let issuedGeneration = spreadView.readiness.generation
            try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)

            // The refresh is due at once; give WebKit time to act on it.
            try await ContinuousClock().sleep(for: .seconds(2))

            let documentCount = try await EPUBSpreadViewHosting.mainFrameDocumentCount(in: spreadView)
            XCTAssertEqual(documentCount, 1, "\(name): the refresh loaded")
            XCTAssertEqual(spreadView.readiness.generation, issuedGeneration, name)
            XCTAssertEqual(spreadView.webView.url?.lastPathComponent, Self.chapterHREF, name)
        }
    }

    /// The wrapper page evaluates into its iframe, whose document carries the policy.
    func testAOnePageFixedSpreadStillRunsTheWrappersScriptInItsPage() async throws {
        let fixture = makeFixture(layout: .fixed, chapter: "<!doctype html><html><body>Chapter</body></html>")
        let spreadView = EPUBFixedSpreadView(viewModel: fixture.viewModel, spread: fixture.spread, scripts: [], animatedLoad: false)
        let window = EPUBSpreadViewHosting.host(spreadView)
        defer {
            spreadView.removeFromSuperview()
            window.isHidden = true
        }

        try await waitForPageLinks([Self.chapterHREF], in: spreadView)
        try await EPUBSpreadViewHosting.waitForReady(in: spreadView)

        let result = await spreadView.evaluateScript("1 + 1", inHREF: AnyURL(string: Self.chapterHREF))
        XCTAssertEqual(try result.get() as? Int, 2)
    }

    func testATwoPageFixedSpreadStillRunsTheWrappersScriptInBothPages() async throws {
        let fixture = makeFixture(layout: .fixed, chapter: "<!doctype html><html><body>Chapter</body></html>", double: true)
        let spreadView = EPUBFixedSpreadView(viewModel: fixture.viewModel, spread: fixture.spread, scripts: [], animatedLoad: false)
        let window = EPUBSpreadViewHosting.host(spreadView)
        defer {
            spreadView.removeFromSuperview()
            window.isHidden = true
        }

        try await waitForPageLinks([Self.chapterHREF, Self.facingHREF], in: spreadView)
        try await EPUBSpreadViewHosting.waitForReady(in: spreadView)
    }

    // MARK: - Helpers

    /// Clicks the `javascript:` link, then reads every vector's marker. The click's own dispatch and
    /// the read that follows it are two round trips through the page, which a script that was going
    /// to run would have run within.
    private func assertNoScriptVectorRan(
        in spreadView: EPUBSpreadView,
        _ name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let clicked = try await spreadView.webView.callAsyncJavaScript(
            """
            const link = document.getElementById("javascript-link");
            link.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true }));
            await new Promise(resolve => setTimeout(resolve, 50));
            return link !== null;
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? Bool
        XCTAssertEqual(clicked, true, "Setup: the \(name) spread has no javascript link", file: file, line: line)

        let markers = try await spreadView.webView.callAsyncJavaScript(
            """
            const root = document.documentElement;
            return vectors.filter(vector => root.getAttribute("data-" + vector) !== null);
            """,
            arguments: ["vectors": Self.scriptVectors],
            in: nil,
            contentWorld: .page
        ) as? [String]
        XCTAssertEqual(markers, [], "book script ran on the \(name) spread", file: file, line: line)
    }

    /// Waits until every iframe's page holds the link the wrapper evaluates into it once loaded.
    private func waitForPageLinks(
        _ hrefs: [String],
        in spreadView: EPUBFixedSpreadView,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(30))
        var last: [String] = []
        while clock.now < deadline {
            last = try await spreadView.webView.callAsyncJavaScript(
                """
                return Array.from(document.querySelectorAll("iframe"))
                    .map(frame => frame.contentWindow?.readium?.link?.href)
                    .filter(href => typeof href === "string");
                """,
                arguments: [:],
                in: nil,
                contentWorld: .page
            ) as? [String] ?? []
            if last.sorted() == hrefs.sorted() {
                return
            }
            try await clock.sleep(for: .milliseconds(20))
        }
        XCTFail("the wrapper did not set each page's link: \(last)", file: file, line: line)
    }

    private func makeFixture(
        layout: ReadiumShared.Layout,
        chapter: String,
        double: Bool = false
    ) -> (viewModel: EPUBNavigatorViewModel, spread: EPUBSpread) {
        let link = Link(href: Self.chapterHREF, mediaType: .html)
        let facingLink = Link(href: Self.facingHREF, mediaType: .html)
        let readingOrder = double ? [link, facingLink] : [link]
        let publication = Publication(
            manifest: Manifest(
                metadata: Metadata(title: "Content policy", layout: layout),
                readingOrder: readingOrder,
                resources: [Link(href: "marker.js", mediaType: .javascript)]
            ),
            container: CompositeContainer(
                SingleResourceContainer(
                    resource: DataResource(string: chapter),
                    at: RelativeURL(path: Self.chapterHREF)!.anyURL
                ),
                SingleResourceContainer(
                    resource: DataResource(string: "<!doctype html><html><body>Facing</body></html>"),
                    at: RelativeURL(path: Self.facingHREF)!.anyURL
                ),
                SingleResourceContainer(
                    resource: DataResource(string: Self.markerScript),
                    at: RelativeURL(path: "marker.js")!.anyURL
                )
            )
        )
        let viewModel = EPUBNavigatorViewModel(
            publication: publication,
            readingOrder: readingOrder,
            config: .init(preferences: EPUBPreferences(spread: double ? .always : .never))
        )
        if double {
            // The view model enables spreads once it knows the view's size.
            viewModel.viewSizeWillChange(CGSize(width: 1200, height: 800))
        }
        let first = EPUBSpreadResource(index: 0, link: link)
        let spread: EPUBSpread = double
            ? .double(EPUBDoubleSpread(first: first, second: EPUBSpreadResource(index: 1, link: facingLink)))
            : .single(EPUBSingleSpread(resource: first))
        return (viewModel, spread)
    }
}

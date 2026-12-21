//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumNavigator
import ReadiumShared
import WebKit
import XCTest

/// The navigation policy is an allowlist: the load the spread issued, the publication in a child
/// frame and the documents the navigator itself creates load, a link activation is handed over,
/// and everything else is cancelled.
@MainActor
final class EPUBSpreadViewNavigationAdmissionTests: XCTestCase {
    /// Built the way `WebViewServer.serve(at:handler:)` builds a publication base.
    private let base = AnyURL(string: "readium://publication/")!.absoluteURL!

    private let everyType: [WKNavigationType] = [
        .linkActivated, .formSubmitted, .backForward, .reload, .formResubmitted, .other,
    ]

    private var automaticTypes: [WKNavigationType] {
        everyType.filter { $0 != .linkActivated }
    }

    private func admission(
        _ url: String?,
        _ type: WKNavigationType,
        mainFrame: Bool = true,
        issued: String? = nil
    ) throws -> EPUBSpreadView.NavigationAdmission {
        let url = try url.map { try XCTUnwrap(URL(string: $0), "Setup: \($0) is not a URL") }
        let issued = try issued.map { try XCTUnwrap(AnyURL(string: $0), "Setup: \($0) is not a URL") }
        return EPUBSpreadView.navigationAdmission(
            for: url,
            navigationType: type,
            isMainFrame: mainFrame,
            issuedMainFrameLoad: issued,
            publicationBaseURL: base
        )
    }

    // MARK: - Admitted

    func testAPublicationURLLoadsInAChildFrameForEveryAutomaticType() throws {
        for type in automaticTypes {
            XCTAssertEqual(
                try admission("readium://publication/chapter2.xhtml#note", type, mainFrame: false),
                .admit,
                "type \(type.rawValue)"
            )
        }
    }

    /// A refresh to another document, or of the same one, would change the reader's place behind
    /// the navigator's back. The spread's own load is the only main-frame load.
    func testInTheMainFrameOnlyTheLoadTheSpreadIssuedLoads() throws {
        let chapter = "readium://publication/chapter.xhtml"
        for type in automaticTypes {
            XCTAssertEqual(try admission(chapter, type, issued: chapter), .admit, "issued, type \(type.rawValue)")
            XCTAssertEqual(
                try admission("readium://publication/chapter2.xhtml", type, issued: chapter),
                .cancel,
                "another document, type \(type.rawValue)"
            )
            XCTAssertEqual(try admission(chapter, type), .cancel, "nothing issued, type \(type.rawValue)")
        }
    }

    /// The fixed-layout wrapper is loaded as an HTML string whose base is the publication base.
    func testTheWrapperLoadIsAdmitted() throws {
        XCTAssertEqual(try admission("readium://publication/", .other, issued: "readium://publication/"), .admit)
    }

    /// The wrapper empties its iframe with `about:blank` and shows a bitmap page from a `blob:`.
    func testTheWrappersOwnFrameDocumentsAreAdmitted() throws {
        XCTAssertEqual(try admission("about:blank", .other, mainFrame: false), .admit)
        XCTAssertEqual(
            try admission("blob:readium://publication/6f1c2a3e-0000-4000-8000-000000000000", .other, mainFrame: false),
            .admit
        )
    }

    /// A book's `<iframe srcdoc>` document. Its markup was rewritten when its parent was served.
    func testASrcdocDocumentLoadsInAChildFrameOnly() throws {
        for type in automaticTypes {
            XCTAssertEqual(try admission("about:srcdoc", type, mainFrame: false), .admit, "type \(type.rawValue)")
            XCTAssertEqual(try admission("about:srcdoc", type, mainFrame: true), .cancel, "type \(type.rawValue)")
        }
    }

    // MARK: - Link activations

    func testAnActivatedPublicationLinkTakesTheInternalPath() throws {
        for mainFrame in [true, false] {
            XCTAssertEqual(
                try admission("readium://publication/chapter2.xhtml#note", .linkActivated, mainFrame: mainFrame),
                .internalLink("chapter2.xhtml#note")
            )
        }
    }

    func testAnActivatedOutsideLinkTakesTheExternalPath() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/a?t=1"))
        for mainFrame in [true, false] {
            XCTAssertEqual(
                try admission("https://example.com/a?t=1", .linkActivated, mainFrame: mainFrame),
                .externalLink(url)
            )
        }
    }

    /// The app refuses a `mailto:` on the external path and says so; the policy does not pre-judge it.
    func testAnActivatedMailtoLinkTakesTheExternalPath() throws {
        let url = try XCTUnwrap(URL(string: "mailto:someone@example.com"))
        XCTAssertEqual(try admission("mailto:someone@example.com", .linkActivated), .externalLink(url))
    }

    // MARK: - Cancelled

    func testAnAutomaticNavigationOutsideThePublicationIsCancelled() throws {
        let outside = [
            "https://example.com/",
            "http://example.com/",
            "readium://other-publication/chapter.xhtml",
            "readium://assets/scripts/readium-reflowable.js",
            "mailto:someone@example.com",
            "javascript:void(0)",
            "data:text/html,<p>x</p>",
            "file:///etc/hosts",
            "x-hearth-outbound:https://example.com/",
        ]
        for url in outside {
            for type in automaticTypes {
                for mainFrame in [true, false] {
                    XCTAssertEqual(
                        try admission(url, type, mainFrame: mainFrame),
                        .cancel,
                        "\(url), type \(type.rawValue), mainFrame \(mainFrame)"
                    )
                }
            }
        }
    }

    func testANavigationWithoutAURLIsCancelled() throws {
        for type in everyType {
            XCTAssertEqual(try admission(nil, type), .cancel, "type \(type.rawValue)")
        }
    }

    /// Only the wrapper's iframe shows these; in the main frame they would replace the spread.
    func testAFrameDocumentInTheMainFrameIsCancelled() throws {
        XCTAssertEqual(try admission("about:blank", .other), .cancel)
        XCTAssertEqual(try admission("blob:readium://publication/6f1c2a3e-0000-4000-8000-000000000000", .other), .cancel)
    }

    // MARK: - Wrapped outbound links

    func testAnActivatedWrappedLinkIsUnwrappedBeforeTheCheck() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/a?t=1"))
        XCTAssertEqual(
            try admission("x-hearth-outbound:https://example.com/a?t=1", .linkActivated),
            .externalLink(url)
        )
    }

    func testAnActivatedWrappedPublicationLinkTakesTheInternalPath() throws {
        XCTAssertEqual(
            try admission("x-hearth-outbound:readium://publication/chapter2.xhtml", .linkActivated),
            .internalLink("chapter2.xhtml")
        )
    }

    /// One layer comes off. What is left is still wrapped, so it is not `http(s)` and the app's
    /// disclosure refuses it.
    func testALinkWrappedTwiceIsUnwrappedOnce() throws {
        let onceWrapped = try XCTUnwrap(URL(string: "x-hearth-outbound:https://example.com/"))
        XCTAssertEqual(
            try admission("x-hearth-outbound:x-hearth-outbound:https://example.com/", .linkActivated),
            .externalLink(onceWrapped)
        )
    }

    func testAWrappedJavascriptURLNeverLoads() throws {
        for type in everyType {
            for mainFrame in [true, false] {
                XCTAssertNotEqual(
                    try admission("x-hearth-outbound:javascript:void(0)", type, mainFrame: mainFrame),
                    .admit,
                    "type \(type.rawValue), mainFrame \(mainFrame)"
                )
            }
        }
    }

    // MARK: - The delegate

    /// What `webView(_:decidePolicyFor:decisionHandler:)` does with each decision: only `.admit`
    /// loads, and only a link activation reaches the delegate.
    func testOnlyAnAdmittedNavigationLoadsAndOnlyALinkReachesTheDelegate() throws {
        let spreadView = EPUBSpreadViewHosting.makeReflowableSpreadView(chapter: "<!doctype html><html><body>Chapter</body></html>")
        let delegate = RecordingSpreadDelegate()
        spreadView.delegate = delegate
        let external = try XCTUnwrap(URL(string: "https://example.com/a"))

        XCTAssertEqual(spreadView.navigationPolicy(for: .admit), .allow)
        XCTAssertEqual(spreadView.navigationPolicy(for: .cancel), .cancel)
        XCTAssertEqual(delegate.externalURLs, [])
        XCTAssertEqual(delegate.internalLinks, [])

        XCTAssertEqual(spreadView.navigationPolicy(for: .internalLink("chapter2.xhtml")), .cancel)
        XCTAssertEqual(spreadView.navigationPolicy(for: .externalLink(external)), .cancel)
        XCTAssertEqual(delegate.internalLinks, ["chapter2.xhtml"])
        XCTAssertEqual(delegate.externalURLs, [external])
    }

    /// A fixed-layout spread issues every load of its wrapper with one URL. When it issues a
    /// second before WebKit asks about the first, the first's admission must not use up the
    /// second's, or the current generation's load is cancelled and never fails. The issued load
    /// stays admitted until its own navigation starts; a reload after that is the book's.
    func testALoadIssuedBeforeTheLastWasAskedAboutIsAdmittedUntilItStarts() throws {
        let spreadView = EPUBSpreadViewHosting.makeFixedSpreadView(chapter: "<!doctype html><html><body>Page</body></html>")
        let wrapper = try XCTUnwrap(spreadView.viewModel.publicationBaseURL)
        let wrapperURL = wrapper.url
        // Real navigations of a web view the spread does not observe.
        let loader = WKWebView()
        let superseded = try XCTUnwrap(loader.loadHTMLString("", baseURL: nil))
        let current = try XCTUnwrap(loader.loadHTMLString("", baseURL: nil))
        func policy() -> WKNavigationActionPolicy {
            spreadView.navigationPolicy(for: wrapperURL, navigationType: .other, isMainFrame: true)
        }

        spreadView.issueMainFrameLoad(of: wrapper.anyURL) { superseded }
        spreadView.issueMainFrameLoad(of: wrapper.anyURL) { current }

        XCTAssertEqual(policy(), .allow, "the superseded load")
        XCTAssertEqual(policy(), .allow, "the current load")

        spreadView.webView(spreadView.webView, didStartProvisionalNavigation: superseded)
        XCTAssertEqual(policy(), .allow, "after the superseded load starts")

        spreadView.webView(spreadView.webView, didStartProvisionalNavigation: current)
        XCTAssertEqual(policy(), .cancel, "a reload after the current load starts")
    }

    /// A load WebKit starts no navigation for leaves no URL a refresh by the book could use.
    func testALoadThatStartsNoNavigationLeavesNothingAdmitted() throws {
        let spreadView = EPUBSpreadViewHosting.makeFixedSpreadView(chapter: "<!doctype html><html><body>Page</body></html>")
        let wrapper = try XCTUnwrap(spreadView.viewModel.publicationBaseURL)

        spreadView.issueMainFrameLoad(of: wrapper.anyURL) { nil }

        XCTAssertEqual(spreadView.navigationPolicy(for: wrapper.url, navigationType: .other, isMainFrame: true), .cancel)
    }
}

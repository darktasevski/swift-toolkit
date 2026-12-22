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

@MainActor
final class EPUBFixedPageAlignmentTests: XCTestCase {
    /// A spread loads nothing until the block on outside loads is ready.
    override func setUp() async throws {
        try await super.setUp()
        try await EPUBOutsideLoadBlock.prepare()
    }

    func testEnlargedPageCentersBetweenPortraitInsets() async throws {
        try await assertPagesCentered(
            EPUBSpreadViewHosting.makeFixedSpreadView(chapter: page("width=120, height=300")),
            size: CGSize(width: 393, height: 852),
            insets: UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        )
    }

    func testReducedPageCentersBetweenLandscapeInsets() async throws {
        try await assertPagesCentered(
            EPUBSpreadViewHosting.makeFixedSpreadView(chapter: page("width=300, height=400")),
            size: CGSize(width: 852, height: 393),
            insets: UIEdgeInsets(top: 0, left: 59, bottom: 20, right: 59)
        )
    }

    func testFacingPagesWithDifferentSizesShareTheSafeAreaCenter() async throws {
        let size = CGSize(width: 852, height: 393)
        let left = Link(href: "left.html", mediaType: .html)
        let right = Link(href: "right.html", mediaType: .html)
        let publication = Publication(
            manifest: Manifest(metadata: Metadata(title: "Facing pages", layout: .fixed), readingOrder: [left, right]),
            container: CompositeContainer(
                SingleResourceContainer(resource: DataResource(string: page("width=300, height=373")), at: left.url()),
                SingleResourceContainer(resource: DataResource(string: page("width=600, height=746")), at: right.url())
            )
        )
        let model = EPUBNavigatorViewModel(publication: publication, readingOrder: [left, right], config: .init())
        model.viewSizeWillChange(size)
        let pair = EPUBDoubleSpread(
            first: EPUBSpreadResource(index: 0, link: left),
            second: EPUBSpreadResource(index: 1, link: right)
        )
        try await assertPagesCentered(
            EPUBFixedSpreadView(viewModel: model, spread: .double(pair), scripts: [], animatedLoad: false),
            size: size,
            insets: UIEdgeInsets(top: 0, left: 59, bottom: 20, right: 59),
            selectors: ["#page-left", "#page-right"]
        )
    }

    func testOverflowingWidthFitPageStartsBelowTheTopInset() async throws {
        let size = CGSize(width: 393, height: 852)
        let insets = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        let link = Link(href: "tall.html", mediaType: .html)
        let publication = Publication(
            manifest: Manifest(metadata: Metadata(title: "Tall page", layout: .fixed), readingOrder: [link]),
            container: SingleResourceContainer(resource: DataResource(string: page("width=600, height=1300")), at: link.url())
        )
        let model = EPUBNavigatorViewModel(
            publication: publication,
            readingOrder: [link],
            config: .init(preferences: EPUBPreferences(fit: .width))
        )
        model.viewSizeWillChange(size)
        let spread = EPUBFixedSpreadView(
            viewModel: model,
            spread: .single(EPUBSingleSpread(resource: EPUBSpreadResource(index: 0, link: link))),
            scripts: [],
            animatedLoad: false
        )
        let frames = try await hostedFrames(of: spread, size: size, insets: insets, selectors: ["iframe"])
        let frame = try XCTUnwrap(frames.first)
        XCTAssertGreaterThan(frame.height, size.height - insets.top - insets.bottom, "the page must overflow")
        XCTAssertEqual(frame.minY, insets.top, accuracy: 1)
    }

    private func page(_ viewport: String) -> String {
        #"<html><head><meta name="viewport" content="\#(viewport)"></head><body></body></html>"#
    }

    private func assertPagesCentered(
        _ spread: EPUBFixedSpreadView,
        size: CGSize,
        insets: UIEdgeInsets,
        selectors: [String] = ["iframe"]
    ) async throws {
        let frames = try await hostedFrames(of: spread, size: size, insets: insets, selectors: selectors)
        for (selector, frame) in zip(selectors, frames) {
            XCTAssertEqual(frame.midY, CGRect(origin: .zero, size: size).inset(by: insets).midY, accuracy: 1, selector)
        }
    }

    private func hostedFrames(
        of spread: EPUBFixedSpreadView,
        size: CGSize,
        insets: UIEdgeInsets,
        selectors: [String]
    ) async throws -> [CGRect] {
        let delegate = RecordingSpreadDelegate()
        delegate.contentInset = insets
        spread.delegate = delegate
        let window = EPUBSpreadViewHosting.host(spread)
        defer {
            spread.removeFromSuperview()
            window.isHidden = true
            withExtendedLifetime(delegate) {}
        }
        spread.autoresizingMask = []
        spread.frame = CGRect(origin: .zero, size: size)
        spread.layoutIfNeeded()
        try await EPUBSpreadViewHosting.waitForReady(in: spread)

        var frames: [CGRect] = []
        for selector in selectors {
            let result = try await spread.webView.callAsyncJavaScript(
                "return document.querySelector(selector).getBoundingClientRect().toJSON()",
                arguments: ["selector": selector],
                in: nil,
                contentWorld: .page
            )
            try frames.append(spread.convertRectToNavigatorSpace(XCTUnwrap(CGRect(json: result))))
        }
        return frames
    }
}

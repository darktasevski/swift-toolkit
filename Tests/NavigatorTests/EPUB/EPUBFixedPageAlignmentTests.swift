//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumNavigator
import UIKit
import WebKit
import XCTest

@MainActor
final class EPUBFixedPageAlignmentTests: XCTestCase {
    func testEnlargedPageCentersBetweenPortraitInsets() async throws {
        try await assertPageCentered(
            viewport: "width=120, height=300",
            size: CGSize(width: 393, height: 852),
            insets: UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        )
    }

    func testReducedPageCentersBetweenLandscapeInsets() async throws {
        try await assertPageCentered(
            viewport: "width=300, height=400",
            size: CGSize(width: 852, height: 393),
            insets: UIEdgeInsets(top: 0, left: 59, bottom: 20, right: 59)
        )
    }

    private func assertPageCentered(viewport: String, size: CGSize, insets: UIEdgeInsets) async throws {
        let spread = EPUBSpreadViewHosting.makeFixedSpreadView(
            chapter: #"<html><head><meta name="viewport" content="\#(viewport)"></head><body></body></html>"#
        )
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

        let result = try await spread.webView.evaluateJavaScript(
            "document.querySelector('iframe').getBoundingClientRect().toJSON()"
        )
        let frame = try spread.convertRectToNavigatorSpace(XCTUnwrap(CGRect(json: result)))
        XCTAssertEqual(frame.midY, spread.bounds.inset(by: insets).midY, accuracy: 1)
    }
}

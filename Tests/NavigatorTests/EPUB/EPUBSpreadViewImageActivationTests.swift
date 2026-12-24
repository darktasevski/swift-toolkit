//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumNavigator
import ReadiumShared
import XCTest

/// A tap on an image hands its URL to the host app, which reads the image.
@MainActor
final class EPUBSpreadViewImageActivationTests: XCTestCase {
    /// The policy refuses an outside image, but its box can still be tapped. Handing its URL over
    /// would let the app load what the page was not allowed to.
    func testOnlyAnImageInThePublicationIsHandedToTheDelegate() throws {
        let spreadView = EPUBSpreadViewHosting.makeReflowableSpreadView(chapter: "<!doctype html><html><body>Chapter</body></html>")
        let delegate = RecordingSpreadDelegate()
        spreadView.delegate = delegate
        let packaged = try XCTUnwrap(spreadView.viewModel.publicationBaseURL).url.appendingPathComponent("images/a.png")

        for source in [
            "https://image.example/a.png",
            "http://192.168.1.5/a.png",
            "readium://another-publication/images/a.png",
            packaged.absoluteString,
        ] {
            spreadView.didActivateImage(["src": source])
        }

        XCTAssertEqual(delegate.imageURLs, [packaged])
    }
}

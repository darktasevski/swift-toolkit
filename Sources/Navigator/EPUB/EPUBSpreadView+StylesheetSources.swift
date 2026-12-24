//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import WebKit

/// The publication policy's stylesheet sources, as the page's stylesheet waits receive them.
extension EPUBSpreadView {
    /// The publication's stylesheet sources, nil where no policy applies.
    var publicationStylesheetSources: [String]? {
        viewModel.publicationStylesheetSources
    }

    /// `sources` as a script argument: `null` where no policy applies, which a stylesheet wait reads
    /// as refusing nothing.
    static func stylesheetSourcesArgument(_ sources: [String]?) -> Any {
        sources.map { $0 as Any } ?? NSNull()
    }

    /// Starts anchor tracking in `webView`'s page. `stylesheetSources` has no default, so no caller
    /// can leave the first report waiting on a stylesheet the policy refused.
    static func initAnchorTracking(
        in webView: WKWebView,
        anchorIds: [String],
        stylesheetSources: [String]?
    ) async throws {
        _ = try await webView.callAsyncJavaScript(
            "readium.initAnchorTracking(anchorIds, stylesheetSources);",
            arguments: ["anchorIds": anchorIds, "stylesheetSources": stylesheetSourcesArgument(stylesheetSources)],
            in: nil,
            contentWorld: .page
        )
    }
}

//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation

/// The `Content-Security-Policy` every publication response carries. It stops the book's own
/// script and limits every load to the publication.
///
/// - `script-src` names no source, so no script in the book starts. `'unsafe-eval'` is for the
///   fixed-layout wrapper, which evaluates into its iframe's page.
/// - `style-src` keeps the inline styles the navigator and the book write.
/// - `object-src` keeps a packaged `<object>` rendering; a remote one shows its fallback.
/// - `connect-src 'none'` stops `<a ping>`.
enum EPUBPublicationContentSecurityPolicy {
    /// - Parameter scheme: The scheme publication resources are served on.
    static func headerValue(scheme: String) -> String {
        [
            "default-src \(scheme): data:",
            "style-src \((stylesheetSources(scheme: scheme) + ["'unsafe-inline'"]).joined(separator: " "))",
            "script-src 'unsafe-eval'",
            "connect-src 'none'",
            "form-action 'none'",
            "object-src \(scheme):",
            "base-uri 'none'",
            "frame-src \(scheme):",
        ].joined(separator: "; ")
    }

    /// Where a `<link>` stylesheet may load from, each written as a URL's `protocol` reads. A
    /// readiness wait is handed this list: a stylesheet from anywhere else never gets a `sheet`.
    static func stylesheetSources(scheme: String) -> [String] {
        ["\(scheme):", "data:"]
    }
}

extension EPUBSpreadView {
    /// The publication's stylesheet sources, for the page's stylesheet waits.
    var publicationStylesheetSources: [String]? {
        viewModel.publicationStylesheetSources
    }

    /// `sources` as a script argument: `null` where no policy applies, which a stylesheet wait reads
    /// as refusing nothing.
    static func stylesheetSourcesArgument(_ sources: [String]?) -> Any {
        sources.map { $0 as Any } ?? NSNull()
    }
}

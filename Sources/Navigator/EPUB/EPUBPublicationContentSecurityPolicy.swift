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
            "style-src \(scheme): data: 'unsafe-inline'",
            "script-src 'unsafe-eval'",
            "connect-src 'none'",
            "form-action 'none'",
            "object-src \(scheme):",
            "base-uri 'none'",
            "frame-src \(scheme):",
        ].joined(separator: "; ")
    }
}

//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation

/// The host-less URL an outbound link is served as: `x-hearth-outbound:` plus the link's absolute
/// URL. WebKit looks up a touched link's host before any script or policy runs, and a wrapped URL
/// has none. `EPUBServedDocumentRewrite` wraps; `unwrap(_:)` runs wherever a link URL reaches
/// Swift, before the publication base judges it. Nothing serves the scheme, so a URL left wrapped
/// loads nothing.
enum EPUBOutboundLinkWrapper {
    static let scheme = "x-hearth-outbound"

    /// The URL `url` wraps, or `url` itself when it wraps none. Takes off one layer only.
    static func unwrap(_ url: URL) -> URL {
        let prefix = scheme + ":"
        let string = url.absoluteString
        guard
            string.count > prefix.count,
            string.prefix(prefix.count).lowercased() == prefix,
            let wrapped = URL(string: String(string.dropFirst(prefix.count)))
        else {
            return url
        }
        return wrapped
    }
}

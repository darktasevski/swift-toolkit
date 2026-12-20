//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumShared
import WebKit

extension EPUBSpreadView {
    /// What the navigation policy does with a navigation.
    enum NavigationAdmission: Equatable {
        /// The navigation loads.
        case admit
        /// A link into the publication: cancelled, and handed to the delegate as an internal link.
        case internalLink(String)
        /// A link out of the publication: cancelled, and handed to the delegate as an external URL.
        case externalLink(URL)
        /// Cancelled, and nobody is told.
        case cancel
    }

    /// Decides a navigation. The policy is an allowlist:
    ///
    /// - a link activation is never loaded; it is handed over as internal or external, after its
    ///   outbound wrapper comes off;
    /// - in the main frame, only the load the spread issued, `issuedMainFrameLoad`, loads. A
    ///   refresh or a reload is the book's, not the reader's, so it would change the reader's
    ///   place behind the navigator's back;
    /// - in a child frame, a URL of the publication loads;
    /// - `about:blank` and a `blob:` load in a child frame only. The fixed-layout wrapper empties
    ///   its iframe with the first and shows a bitmap page from the second;
    /// - `about:srcdoc`, a book's `<iframe srcdoc>` document, loads in a child frame only. It
    ///   inherits the publication's policy, and its markup was rewritten with its parent's;
    /// - anything else is cancelled.
    static func navigationAdmission(
        for url: URL?,
        navigationType: WKNavigationType,
        isMainFrame: Bool,
        issuedMainFrameLoad: AnyURL?,
        publicationBaseURL: AbsoluteURL
    ) -> NavigationAdmission {
        guard let url else {
            return .cancel
        }
        if navigationType == .linkActivated {
            let url = EPUBOutboundLinkWrapper.unwrap(url)
            if let relativeURL = publicationBaseURL.relativize(url) {
                return .internalLink(relativeURL.string)
            }
            return .externalLink(url)
        }
        if isMainFrame {
            return issuedMainFrameLoad?.isEquivalentTo(url) == true ? .admit : .cancel
        }
        if publicationBaseURL.relativize(url) != nil {
            return .admit
        }
        let isFrameDocument = ["about:blank", "about:srcdoc"].contains(url.absoluteString)
            || url.scheme?.lowercased() == "blob"
        return isFrameDocument ? .admit : .cancel
    }

    func navigationPolicy(for admission: NavigationAdmission) -> WKNavigationActionPolicy {
        switch admission {
        case .admit:
            return .allow
        case let .internalLink(href):
            delegate?.spreadView(self, didTapOnInternalLink: href, clickEvent: lastClick)
            return .cancel
        case let .externalLink(url):
            delegate?.spreadView(self, didTapOnExternalURL: url)
            return .cancel
        case .cancel:
            return .cancel
        }
    }
}

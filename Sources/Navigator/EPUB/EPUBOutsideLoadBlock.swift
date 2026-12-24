//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import CryptoKit
import WebKit

/// WebKit's own refusal of a page's loads from outside the publication.
///
/// WebKit checks a content rule list before a load connects, so nothing here reads the book: a page
/// built by a transform, a document the manifest mislabels and markup nobody foresaw are refused
/// alike. From iOS 18.5 and macOS 15.5 the list also covers a `<link rel="preconnect">` and the
/// lookup of a link's host when the link is touched, which a `Content-Security-Policy` does not
/// (WebKit bug 289572). It does not cover the connection a link's own click makes, which
/// `EPUBExternalLinkActivationBridge` prevents.
@MainActor
enum EPUBOutsideLoadBlock {
    /// Blocks every URL but those on the schemes a publication's page is served on: the
    /// navigator's own, and the three that hold no host. A later rule undoes an earlier one.
    static let source: String = {
        let served = ["readium", "data", "blob", "about"]
        let rules = [#"{"trigger":{"url-filter":".*"},"action":{"type":"block"}}"#]
            + served.map { #"{"trigger":{"url-filter":"^\#($0):"},"action":{"type":"ignore-previous-rules"}}"# }
        return "[" + rules.joined(separator: ",") + "]"
    }()

    /// Named for its rules, so that a list stored for other rules is never taken for it.
    static let identifier = "org.readium.epub.outside-load-block."
        + SHA256.hash(data: Data(source.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()

    /// The compiled list; `nil` until `prepare()` has loaded or compiled it once in this process.
    static var ruleList: WKContentRuleList?

    /// The preparation under way, which every caller waits for: on iOS 18, two compiles of one
    /// identifier can fail each other.
    private static var preparation: Task<Void, Error>?

    /// WebKit gave neither a list nor a reason.
    struct Unavailable: Error {}

    /// Makes the list ready. WebKit offers no synchronous way, so this runs before the first page is
    /// built.
    static func prepare(in store: WKContentRuleListStore? = .default()) async throws {
        guard ruleList == nil else {
            return
        }
        let preparation = preparation ?? Task {
            defer { self.preparation = nil }
            ruleList = try await storedOrCompiledList(in: store)
        }
        self.preparation = preparation
        try await preparation.value
    }

    /// A list an earlier launch stored is used as it is: compiling writes to disk, and a full disk
    /// would otherwise keep every publication from opening. WebKit recompiles a list an older
    /// version stored as it looks it up, and throws when it can give none.
    private static func storedOrCompiledList(in store: WKContentRuleListStore?) async throws -> WKContentRuleList {
        guard let store else {
            throw Unavailable()
        }
        if let stored = try? await store.contentRuleList(forIdentifier: identifier) {
            return stored
        }
        guard let compiled = try await store.compileContentRuleList(
            forIdentifier: identifier,
            encodedContentRuleList: source
        ) else {
            throw Unavailable()
        }
        return compiled
    }
}

public extension EPUBNavigatorViewController {
    /// Prepares WebKit's block on loads from outside a publication, which a navigator cannot show
    /// a packaged publication without. A navigator prepares it itself before its first page; a host
    /// that calls this first learns of a failure before it presents one.
    static func prepareOutsideLoadBlock() async throws {
        try await EPUBOutsideLoadBlock.prepare()
    }
}

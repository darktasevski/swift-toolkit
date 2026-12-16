//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumShared

/// Book content. The receiver owns any shaping beyond the bridge limit.
public struct EPUBPositionQuote: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let text: String

    public init?(_ text: String) {
        guard !text.isEmpty, text.utf16.count <= 128 else { return nil }
        self.text = text
    }

    public var description: String {
        "EPUBPositionQuote(<present=true>)"
    }

    public var debugDescription: String {
        description
    }

    public var customMirror: Mirror {
        Mirror(self, children: [])
    }
}

/// A reflow can change the first visible caret without a location change.
@MainActor public protocol EPUBPositionQuoteObserver: AnyObject {
    func navigator(_ navigator: EPUBNavigatorViewController, refreshedQuoteAt location: Locator)
}

/// An acknowledgement is for a physical frame and a particular successful response.
/// A lost reply must never let a subsequent read reuse the wrong text.
struct EPUBQuoteReceipt {
    let frame: String
    let capability: EPUBSpreadFrameCapability
    let token: String
    let quote: EPUBPositionQuote?

    func matches(_ id: String, _ expected: EPUBSpreadFrameCapability) -> Bool {
        frame == id && capability == expected
    }
}

public extension EPUBNavigatorViewController {
    func positionQuote(at location: Locator) -> EPUBPositionQuote? {
        currentLocation == location ? publishedQuote : nil
    }
}

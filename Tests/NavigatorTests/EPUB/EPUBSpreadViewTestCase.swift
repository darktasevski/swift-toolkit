//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumNavigator
import XCTest

/// The base of the suites that load a spread, which loads nothing until the block on outside loads is
/// ready. A navigator prepares it before it builds one; these build theirs directly.
@MainActor
class EPUBSpreadViewTestCase: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        try await EPUBOutsideLoadBlock.prepare()
    }
}

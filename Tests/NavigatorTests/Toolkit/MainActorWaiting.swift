//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import XCTest

/// A test case that waits for work on the main actor.
protocol MainActorWaiting {}

extension MainActorWaiting where Self: XCTestCase {
    /// Waits for `predicate`, checking it on every turn of the main actor so that a passing state is
    /// seen. The limit is a time and not a number of turns: turns go by faster than the work they
    /// wait for when that work runs elsewhere and the machine is busy.
    @MainActor
    func waitUntil(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ predicate: @MainActor () -> Bool
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(30))
        while clock.now < deadline {
            if predicate() {
                return
            }
            await Task.yield()
        }
        XCTFail("Condition did not become true", file: file, line: line)
    }
}

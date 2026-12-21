//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumNavigator

extension EPUBNetworkDeadEnd {
    /// The dead end of every fixture that does not observe what reaches it, opened as the
    /// navigator opens its own.
    static let fixture: EPUBNetworkDeadEnd = {
        do {
            return try EPUBNetworkDeadEnd()
        } catch {
            preconditionFailure("The test host could not open a loopback port: \(error)")
        }
    }()
}

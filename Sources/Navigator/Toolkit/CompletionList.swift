//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

/// Holds work until an owner completes initialization.
@MainActor
final class CompletionList {
    private var pending: [() -> Void]? = []

    func add(_ completion: @escaping () -> Void) {
        if pending != nil {
            pending?.append(completion)
        } else {
            completion()
        }
    }

    func complete() {
        guard let pending else { return }
        self.pending = nil
        for completion in pending {
            completion()
        }
    }
}

//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Network
import Synchronization
import XCTest

/// Counts the TCP connections made to a loopback port of its own.
final class ConnectionCounter: Sendable {
    let endpoint: NWEndpoint
    private let listener: NWListener
    private let accepted = Mutex(0)

    var count: Int {
        accepted.withLock { $0 }
    }

    private init(listener: NWListener, port: NWEndpoint.Port) {
        self.listener = listener
        endpoint = .hostPort(host: "127.0.0.1", port: port)
    }

    deinit {
        listener.cancel()
    }

    static func started() async throws -> ConnectionCounter {
        let listener = try NWListener(using: .tcp, on: .any)
        let port: NWEndpoint.Port? = await withCheckedContinuation { continuation in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready, .failed, .cancelled:
                    guard !resumed.withLock({ isResumed in defer { isResumed = true }; return isResumed }) else { return }
                    continuation.resume(returning: listener.port)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { $0.cancel() }
            listener.start(queue: .global())
        }
        let counter = try ConnectionCounter(listener: listener, port: XCTUnwrap(port, "the counter's listener did not start"))
        listener.newConnectionHandler = { [weak counter] connection in
            counter?.accepted.withLock { $0 += 1 }
            connection.cancel()
        }
        return counter
    }
}

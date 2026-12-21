//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Darwin
import Foundation
import Network

/// A loopback TCP port that accepts each connection and closes it at once.
///
/// A spread's data store names it as its only proxy, so a connection WebKit attempts to a public
/// host ends here. It closes rather than refuses: with a proxy port that refuses, WebKit leaves the
/// load hanging instead of failing it.
final class EPUBNetworkDeadEnd {
    struct SetupError: Error {
        /// The system call that failed.
        let call: String
        let code: Int32
    }

    /// Where the proxy connects.
    let endpoint: NWEndpoint

    private let source: DispatchSourceRead?

    /// Opens a port of its own on the loopback interface. The port is known when this returns, so
    /// a data store can name it before any web view exists.
    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard descriptor >= 0 else {
            throw SetupError(call: "socket", code: errno)
        }
        do {
            endpoint = try Self.listen(on: descriptor)
        } catch {
            close(descriptor)
            throw error
        }

        let source = DispatchSource.makeReadSource(
            fileDescriptor: descriptor,
            queue: DispatchQueue(label: "org.readium.navigator.network-dead-end")
        )
        source.setEventHandler {
            while true {
                let connection = accept(descriptor, nil, nil)
                guard connection >= 0 else { return }
                close(connection)
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.activate()
        self.source = source
    }

    /// A dead end someone else listens on, such as a test that counts what reaches it.
    init(endpoint: NWEndpoint) {
        self.endpoint = endpoint
        source = nil
    }

    deinit {
        source?.cancel()
    }

    /// Binds `descriptor` to a free loopback port, listens on it without blocking, and returns
    /// its endpoint.
    private static func listen(on descriptor: Int32) throws -> NWEndpoint {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)

        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, length) }
        }
        guard bound == 0 else {
            throw SetupError(call: "bind", code: errno)
        }
        guard Darwin.listen(descriptor, SOMAXCONN) == 0 else {
            throw SetupError(call: "listen", code: errno)
        }
        guard fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0 else {
            throw SetupError(call: "fcntl", code: errno)
        }
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard named == 0 else {
            throw SetupError(call: "getsockname", code: errno)
        }
        guard let port = NWEndpoint.Port(rawValue: UInt16(bigEndian: address.sin_port)), port.rawValue != 0 else {
            throw SetupError(call: "getsockname", code: 0)
        }
        return .hostPort(host: "127.0.0.1", port: port)
    }
}

//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Network
@testable import ReadiumNavigator
import ReadiumShared
import Synchronization
import UIKit
import WebKit
import XCTest

/// A spread's web view has no route to a public host: its data store's only proxy is an address a
/// connection to fails at once.
@MainActor
final class EPUBSpreadViewNetworkDeadEndTests: XCTestCase {
    private static let chapter = "<!doctype html><html><body><p>Chapter</p></body></html>"

    /// A spread of either layout is built with the navigator's own store, which keeps nothing and
    /// has one proxy, with no failover to a direct connection.
    func testEverySpreadUsesTheNavigatorsStoreWhoseOnlyProxyIsTheDeadEnd() {
        let spreadViews: [(String, EPUBSpreadView)] = [
            ("reflowable", EPUBSpreadViewHosting.makeReflowableSpreadView(chapter: Self.chapter)),
            ("fixed", EPUBSpreadViewHosting.makeFixedSpreadView(chapter: Self.chapter)),
        ]
        for (layout, spreadView) in spreadViews {
            let store = spreadView.webView.configuration.websiteDataStore

            XCTAssertTrue(store === spreadView.viewModel.websiteDataStore, layout)
            XCTAssertFalse(store.isPersistent, layout)
            XCTAssertEqual(store.proxyConfigurations.map(\.allowFailover), [false], layout)
        }
    }

    /// A publication served from its own base URL is not served under the policy, and keeps the
    /// default store.
    func testAPublicationServedFromItsOwnBaseURLKeepsTheDefaultStore() {
        let chapter = Link(href: "chapter.html", mediaType: .html)
        let viewModel = EPUBNavigatorViewModel(
            publication: Publication(manifest: Manifest(
                metadata: Metadata(title: "Remote publication"),
                links: [Link(href: "https://example.invalid/book/manifest.json", rels: [.`self`])],
                readingOrder: [chapter]
            )),
            readingOrder: [chapter],
            config: .init()
        )

        XCTAssertTrue(viewModel.websiteDataStore === WKWebsiteDataStore.default())
    }

    /// A connection to an outside name, from markup the served-document rewrite never read, goes
    /// to the dead end. The dead end is the test's, so the test counts what reaches it.
    func testAConnectionToAnOutsideNameReachesTheDeadEnd() async throws {
        let counter = try await ConnectionCounter.started()
        let spreadView = EPUBSpreadViewHosting.makeReflowableSpreadView(
            chapter: Self.chapter,
            networkDeadEnd: EPUBNetworkDeadEnd(endpoint: counter.endpoint)
        )
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)

        // A resource hint is not under the Content-Security-Policy, and one added after load
        // never went through the rewrite.
        _ = try await spreadView.webView.callAsyncJavaScript(
            """
            const hint = document.createElement("link");
            hint.rel = "preconnect";
            hint.href = "https://dead-end-hint.example/";
            document.head.appendChild(hint);
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )

        try await EPUBSpreadViewHosting.waitUntil { counter.count > 0 }
    }

    /// A connection to the dead end fails at once, and a process listening where it points
    /// receives nothing: one that did would read the outside host names the proxy is asked for.
    func testAConnectionToTheDeadEndFailsAndReachesNoListener() async throws {
        guard case let .hostPort(host, port) = EPUBNetworkDeadEnd.unreachable.endpoint else {
            return XCTFail("The dead end is not a host and a port")
        }
        let squatter = Squatter(host: "\(host)", port: port.rawValue)
        defer { squatter.close() }

        let outcome = try await Self.outcomeOfConnecting(to: EPUBNetworkDeadEnd.unreachable.endpoint)

        XCTAssertTrue(outcome.hasPrefix("failed"), outcome)
        XCTAssertEqual(squatter.acceptedCount(), 0)
    }

    /// `failed` and the state when a TCP connection to `endpoint` fails or waits, `ready` when it
    /// is made, `no answer` when neither happens within five seconds.
    private static func outcomeOfConnecting(to endpoint: NWEndpoint) async throws -> String {
        let outcome = Mutex<String?>(nil)
        let connection = NWConnection(to: endpoint, using: .tcp)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                outcome.withLock { $0 = $0 ?? "ready" }
            case .failed, .waiting:
                outcome.withLock { $0 = $0 ?? "failed: \(state)" }
            default:
                break
            }
        }
        connection.start(queue: .global())
        defer { connection.cancel() }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deadline {
            if let answer = outcome.withLock({ $0 }) {
                return answer
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return outcome.withLock { $0 } ?? "no answer"
    }
}

/// A TCP socket listening on an IPv4 address and port, if the system lets one.
private final class Squatter {
    private let descriptor: Int32

    init(host: String, port: UInt16) {
        descriptor = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        var reuse: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr(host)
        address.sin_port = port.bigEndian
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        _ = listen(descriptor, SOMAXCONN)
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
    }

    /// The connections queued for it, taken now.
    func acceptedCount() -> Int {
        var count = 0
        while true {
            let connection = accept(descriptor, nil, nil)
            guard connection >= 0 else { return count }
            count += 1
            Darwin.close(connection)
        }
    }

    func close() {
        Darwin.close(descriptor)
    }
}

/// Counts the TCP connections made to a loopback port of its own.
private final class ConnectionCounter: Sendable {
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
                    guard !resumed.withLock({ resumed in defer { resumed = true }; return resumed }) else { return }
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

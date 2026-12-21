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

/// A spread's web view has no route to a public host: its data store's only proxy is a loopback
/// port that accepts each connection and closes it.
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
            config: .init(),
            networkDeadEnd: .fixture
        )

        XCTAssertTrue(viewModel.websiteDataStore === WKWebsiteDataStore.default())
    }

    /// A connection to an outside name, from markup the served-document rewrite never read, goes
    /// to the dead end and nowhere else. The dead end is the test's, so the test counts what
    /// reaches it.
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
            hint.href = "https://dead-end-probe.example/";
            document.head.appendChild(hint);
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )

        try await EPUBSpreadViewHosting.waitUntil { counter.count > 0 }
    }

    /// The dead end closes what it accepts, so a load routed to it fails at once instead of
    /// waiting on a proxy that never answers.
    func testAConnectionToTheDeadEndIsClosedAtOnce() async throws {
        let deadEnd = try EPUBNetworkDeadEnd()

        let outcome = try await Self.outcomeOfConnecting(to: deadEnd.endpoint)

        XCTAssertEqual(outcome, "closed")
    }

    /// A released dead end gives its port back, also after it has served a connection: a
    /// navigator that leaked it would hold a descriptor, a thread or a port for every book opened.
    func testAReleasedDeadEndStopsListening() async throws {
        var deadEnd: EPUBNetworkDeadEnd? = try EPUBNetworkDeadEnd()
        let endpoint = try XCTUnwrap(deadEnd).endpoint
        let served = try await Self.outcomeOfConnecting(to: endpoint)
        XCTAssertEqual(served, "closed")

        deadEnd = nil

        // The socket closes on the dead end's queue, after the release returns.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(15))
        var outcome = served
        while outcome != "refused", clock.now < deadline {
            outcome = try await Self.outcomeOfConnecting(to: endpoint)
        }
        XCTAssertEqual(outcome, "refused")
    }

    /// The navigator opens the dead end and hands it to the view model, which alone keeps it
    /// open for as long as its store names the port.
    func testTheViewModelKeepsItsDeadEndOpen() async throws {
        weak var handedOver: EPUBNetworkDeadEnd?
        let (viewModel, endpoint) = try { () throws -> (EPUBNavigatorViewModel, NWEndpoint) in
            let deadEnd = try EPUBNetworkDeadEnd()
            handedOver = deadEnd
            let chapter = Link(href: "chapter.html", mediaType: .html)
            let viewModel = EPUBNavigatorViewModel(
                publication: Publication(manifest: Manifest(
                    metadata: Metadata(title: "Local publication"),
                    readingOrder: [chapter]
                )),
                readingOrder: [chapter],
                config: .init(),
                networkDeadEnd: deadEnd
            )
            return (viewModel, deadEnd.endpoint)
        }()

        XCTAssertNotNil(handedOver)
        let outcome = try await Self.outcomeOfConnecting(to: endpoint)
        XCTAssertEqual(outcome, "closed")
        withExtendedLifetime(viewModel) {}
    }

    /// What a TCP connection to `endpoint` meets: `closed` when it is accepted and closed,
    /// `refused` when nothing listens, `no answer` when neither happens within five seconds.
    private static func outcomeOfConnecting(to endpoint: NWEndpoint) async throws -> String {
        let outcome = Mutex<String?>(nil)
        let connection = NWConnection(to: endpoint, using: .tcp)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
                    outcome.withLock { $0 = $0 ?? (isComplete || error != nil ? "closed" : "data") }
                }
            case .waiting(.posix(.ECONNREFUSED)), .failed(.posix(.ECONNREFUSED)):
                outcome.withLock { $0 = $0 ?? "refused" }
            case .failed, .waiting:
                outcome.withLock { $0 = $0 ?? "not accepted: \(state)" }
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

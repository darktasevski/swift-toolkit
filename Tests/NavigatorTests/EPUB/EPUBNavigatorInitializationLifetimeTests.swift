//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumNavigator
import ReadiumShared
import UIKit
import XCTest

@MainActor
final class EPUBNavigatorInitializationLifetimeTests: XCTestCase {
    func testClosingReaderWhilePositionsAreLoadingReleasesNavigator() async throws {
        try await assertClosedNavigatorIsReleased(changeCSSSettings: false)
    }

    func testClosingReaderWithPendingCSSSettingsReleasesNavigator() async throws {
        try await assertClosedNavigatorIsReleased(changeCSSSettings: true)
    }

    func testClosingReaderWithPendingDecorationObservationReleasesNavigator() async throws {
        try await assertClosedNavigatorIsReleased(changeCSSSettings: false) { navigator in
            navigator.observeDecorationInteractions(inGroup: "epub-highlights") { _ in }
        }
    }

    func testClosingReaderWithPendingDecorationApplyReleasesNavigator() async throws {
        let href = try XCTUnwrap(RelativeURL(path: "chapter.html"))
        try await assertClosedNavigatorIsReleased(changeCSSSettings: false) { navigator in
            let decoration = Decoration(
                id: "highlight",
                locator: Locator(href: href, mediaType: .html),
                style: .highlight()
            )
            navigator.apply(decorations: [decoration], in: "epub-highlights")
            // Let the queue start while the window still owns the navigator.
            try await ContinuousClock().sleep(for: .milliseconds(100))
        }
    }

    func testOpenReaderRendersLatestDecorationAfterPositionsLoadAndAcrossObserverRegistration() async throws {
        // Another suite may have prepared the block, which the navigator has to do itself.
        EPUBOutsideLoadBlock.ruleList = nil
        let href = try XCTUnwrap(RelativeURL(path: "chapter.html"))
        let positionsRequested = expectation(description: "The positions service was called")
        let positions = HeldPositionsService(onRequest: { positionsRequested.fulfill() })
        defer { positions.release() }
        let publication = Publication(
            manifest: Manifest(
                metadata: Metadata(title: "Initialization lifetime"),
                readingOrder: [Link(href: href.string, mediaType: .html)]
            ),
            container: SingleResourceContainer(
                resource: DataResource(string: "<html><body><p id='target'>Sample text</p></body></html>"),
                at: href.anyURL
            ),
            servicesBuilder: PublicationServicesBuilder(positions: { _ in positions })
        )
        var renderedIDs: [String] = []
        let navigator = try EPUBNavigatorViewController(
            publication: publication,
            initialLocation: nil,
            config: .init(decorationTemplates: [.highlight: .init(layout: .bounds, element: { decoration in
                renderedIDs.append(decoration.id)
                return "<div data-test-decoration='\(decoration.id)'></div>"
            })])
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 800))
        window.rootViewController = navigator
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        navigator.loadViewIfNeeded()
        await fulfillment(of: [positionsRequested], timeout: 5)

        let locator = Locator(
            href: href,
            mediaType: .html,
            locations: .init(otherLocations: ["cssSelector": .string("#target")])
        )
        let group = "epub-highlights"
        navigator.apply(decorations: [Decoration(id: "initial", locator: locator, style: .highlight())], in: group)
        positions.release()
        let initial = try await waitForRenderedDecorations(["initial"], in: navigator)
        XCTAssertEqual(initial, ["initial"], "The pending decoration must render once positions are available")

        navigator.apply(decorations: [Decoration(id: "superseded", locator: locator, style: .highlight())], in: group)
        navigator.observeDecorationInteractions(inGroup: group) { _ in }
        navigator.apply(decorations: [Decoration(id: "latest", locator: locator, style: .highlight())], in: group)
        let latest = try await waitForRenderedDecorations(["latest"], in: navigator)
        XCTAssertEqual(latest, ["latest"], "The latest decoration must replace the previous decoration")
        XCTAssertFalse(renderedIDs.contains("superseded"), "Observer registration must not prevent the latest apply from superseding the older one")
    }

    private func waitForRenderedDecorations(
        _ expected: [String],
        in navigator: EPUBNavigatorViewController
    ) async throws -> [String] {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(30))
        var decorationIDs: [String] = []
        while clock.now < deadline {
            let result = await navigator.evaluateJavaScript(
                "Array.from(document.querySelectorAll('[data-test-decoration]'), node => node.dataset.testDecoration)"
            )
            if case let .success(value) = result, let ids = value as? [String] {
                decorationIDs = ids
                if ids == expected {
                    break
                }
            }
            try await clock.sleep(for: .milliseconds(20))
        }
        return decorationIDs
    }

    private func assertClosedNavigatorIsReleased(
        changeCSSSettings: Bool,
        beforeClose: ((EPUBNavigatorViewController) async throws -> Void)? = nil
    ) async throws {
        let positionsRequested = expectation(description: "The positions service was called")
        let positions = HeldPositionsService(onRequest: { positionsRequested.fulfill() })
        defer { positions.release() }

        let publication = Publication(
            manifest: Manifest(
                metadata: Metadata(title: "Initialization lifetime"),
                readingOrder: [Link(href: "chapter.html", mediaType: .html)]
            ),
            servicesBuilder: PublicationServicesBuilder(positions: { _ in positions })
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 800))
        var navigator: EPUBNavigatorViewController? = try EPUBNavigatorViewController(
            publication: publication,
            initialLocation: nil
        )
        window.rootViewController = navigator
        window.makeKeyAndVisible()
        navigator?.loadViewIfNeeded()
        await fulfillment(of: [positionsRequested], timeout: 5)

        if changeCSSSettings {
            navigator?.submitPreferences(EPUBPreferences(fontSize: 1.5))
        }

        if let beforeClose {
            try await beforeClose(XCTUnwrap(navigator))
        }

        weak var closedNavigator = navigator
        window.isHidden = true
        window.rootViewController = nil
        navigator = nil

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while closedNavigator != nil, clock.now < deadline {
            try await clock.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(closedNavigator, "The closed navigator stayed alive while the positions service was held")
    }
}

@MainActor
private final class HeldPositionsService: PositionsService {
    private let onRequest: () -> Void
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false

    init(onRequest: @escaping () -> Void) {
        self.onRequest = onRequest
    }

    nonisolated func positionsByReadingOrder() async -> ReadResult<[[Locator]]> {
        await waitForRelease()
        return .success([[]])
    }

    private func waitForRelease() async {
        guard !isReleased else { return }
        await withCheckedContinuation {
            waiters.append($0)
            onRequest()
        }
    }

    func release() {
        isReleased = true
        for waiter in waiters {
            waiter.resume()
        }
        waiters.removeAll()
    }
}

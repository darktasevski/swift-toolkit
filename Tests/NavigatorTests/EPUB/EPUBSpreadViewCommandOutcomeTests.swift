//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

@testable import ReadiumNavigator
import ReadiumShared
import UIKit
import WebKit
import XCTest

@MainActor
final class EPUBSpreadViewCommandOutcomeTests: XCTestCase {
    func testNavigatorForwardsNativeInputBeforeReportsAndExcludesSelection() throws {
        let fixture = makeFixture(layout: .reflowable)
        let locator = Locator(href: RelativeURL(path: "chapter.html")!.anyURL, mediaType: .html)
        let navigator = try EPUBNavigatorViewController(publication: fixture.viewModel.publication, initialLocation: locator)
        let delegate = NavigationInputDelegate()
        navigator.delegate = delegate
        let spread = makeReflowableSpreadView()
        spread.delegate = navigator
        spread.scrollViewWillBeginDragging(spread.scrollView)
        XCTAssertEqual(delegate.inputs, 1)
        navigator.spreadView(spread, selectionDidChange: Locator.Text(highlight: "selected"), in: 0, frame: .zero, domRange: nil)
        XCTAssertNotNil(navigator.currentSelection)
        spread.scrollViewWillBeginDragging(spread.scrollView)
        XCTAssertEqual(delegate.inputs, 1, "Selection dragging must not admit navigation")
    }

    /// A spread that has measured nothing yet, as one mid-reflow, leaves a
    /// selection in its resource to the published location of that resource.
    func testASelectionBeforeAnyMeasurementLocatesThePublishedLocation() throws {
        let fixture = makeFixture(layout: .reflowable)
        let locator = Locator(
            href: RelativeURL(path: "chapter.html")!.anyURL,
            mediaType: .html,
            locations: Locator.Locations(progression: 0.5)
        )
        let navigator = try EPUBNavigatorViewController(publication: fixture.viewModel.publication, initialLocation: locator)
        let spread = makeReflowableSpreadView()
        XCTAssertNil(spread.measuredPosition(), "Setup: the spread measured a position")

        navigator.spreadView(spread, selectionDidChange: Locator.Text(highlight: "selected"), in: 0, frame: .zero, domRange: nil)

        let selection = try XCTUnwrap(navigator.currentSelection, "The selection was dropped")
        XCTAssertTrue(selection.locator.href.isEquivalentTo(locator.href))
        XCTAssertEqual(selection.locator.locations.progression, 0.5)
    }

    /// A spread that has measured nothing, while the published location names
    /// another resource, keeps the selection and locates its own resource
    /// without a progression.
    func testASelectionBeforeAnyMeasurementWhileAnotherResourceIsPublishedLocatesItsResource() throws {
        let fixture = makeFixture(layout: .reflowable, double: true)
        let facing = Locator(
            href: RelativeURL(path: "facing.html")!.anyURL,
            mediaType: .html,
            locations: Locator.Locations(progression: 0.5)
        )
        let navigator = try EPUBNavigatorViewController(publication: fixture.viewModel.publication, initialLocation: facing)
        let spread = makeReflowableSpreadView()
        XCTAssertNil(spread.measuredPosition(), "Setup: the spread measured a position")

        navigator.spreadView(spread, selectionDidChange: Locator.Text(highlight: "selected"), in: 0, frame: .zero, domRange: nil)

        let selection = try XCTUnwrap(navigator.currentSelection, "The selection was dropped")
        XCTAssertTrue(selection.locator.href.isEquivalentTo(RelativeURL(path: "chapter.html")!.anyURL), "The selection locates \(selection.locator.href)")
        XCTAssertNil(selection.locator.locations.progression)
    }

    func testVoiceOverPageScrollAdmitsBeforeTurningPages() throws {
        let fixture = makeFixture(layout: .reflowable)
        let locator = Locator(href: RelativeURL(path: "chapter.html")!.anyURL, mediaType: .html)
        let navigator = try EPUBNavigatorViewController(publication: fixture.viewModel.publication, initialLocation: locator)
        let delegate = NavigationInputDelegate()
        navigator.delegate = delegate
        let directions: [UIAccessibilityScrollDirection] = [.next, .previous, .left, .right, .up, .down]
        for (index, direction) in directions.enumerated() {
            XCTAssertTrue(navigator.accessibilityScroll(direction))
            XCTAssertEqual(delegate.inputs, index + 1, "VoiceOver scroll \(direction.rawValue) must admit")
        }
    }

    func testNativeDragAdmitsPaginatedAndContinuousNavigation() {
        for scrolling in [false, true] {
            let spread = makeReflowableSpreadView(scroll: scrolling)
            let delegate = TestSpreadDelegate()
            spread.delegate = delegate
            spread.scrollViewWillBeginDragging(spread.scrollView)
            XCTAssertEqual(delegate.navigationInputs, 1)
            spread.scrollViewDidScroll(spread.scrollView)
            XCTAssertEqual(delegate.navigationInputs, 1, "Geometry is not another input")
        }
    }

    func testFreshReflowablePaginationImmediatelyAwaitsItsPageCommand() async {
        let spreadView = makeReflowableSpreadView(
            scroll: true,
            scripts: [activeAnimationFramesUserScript()]
        )
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        let (pagination, delegate) = makePagination(spreadView: spreadView)
        _ = delegate
        let hostWindow = EPUBSpreadViewHosting.host(pagination)
        defer { hostWindow.isHidden = true }

        let outcome = await pagination.goToIndex(
            0,
            location: .end,
            options: NavigatorGoOptions(animated: false)
        )

        XCTAssertEqual(outcome, .succeeded)
        XCTAssertTrue(spreadView.readiness.isCommandReady)
    }

    func testFreshFixedPaginationImmediatelyAwaitsItsPageCommand() async {
        let spreadView = makeFixedSpreadView(
            scripts: [activeAnimationFramesUserScript()]
        )
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        let (pagination, delegate) = makePagination(spreadView: spreadView)
        _ = delegate
        let hostWindow = EPUBSpreadViewHosting.host(pagination)
        defer { hostWindow.isHidden = true }

        let outcome = await pagination.goToIndex(
            0,
            location: .start,
            options: NavigatorGoOptions(animated: false)
        )

        XCTAssertEqual(outcome, .succeeded)
        XCTAssertTrue(spreadView.readiness.isCommandReady)
    }

    func testReplacementReflowableLoadStartsItsGenerationSynchronously() async throws {
        let spreadView = makeReflowableSpreadView()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
        let firstGeneration = spreadView.readiness.generation

        spreadView.loadSpread()

        XCTAssertEqual(spreadView.readiness.generation, firstGeneration + 1)
        XCTAssertEqual(
            spreadView.readiness.state,
            .loading(generation: firstGeneration + 1)
        )
    }

    func testCancellingLoadingLocationDoesNotApplyAfterInitialization() async throws {
        let spreadView = makeReflowableSpreadView(scroll: true)
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)

        let navigation = Task { @MainActor in
            await spreadView.go(to: .end, animated: false)
        }
        await Task.yield()
        navigation.cancel()

        let outcome = await navigation.value
        XCTAssertEqual(outcome, .cancelled)
        let offsetAfterCancellation = spreadView.scrollView.contentOffset

        try await initializeReflowableSpread(spreadView)

        XCTAssertEqual(spreadView.scrollView.contentOffset, offsetAfterCancellation)
    }

    func testCancellingOlderLoadingLocationDoesNotClearNewerLocation() async throws {
        let spreadView = makeReflowableSpreadView(scroll: true)
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)

        let olderNavigation = Task { @MainActor in
            await spreadView.go(to: .start, animated: false)
        }
        await Task.yield()
        let newerNavigation = Task { @MainActor in
            await spreadView.go(to: .end, animated: false)
        }
        await Task.yield()
        olderNavigation.cancel()

        let olderOutcome = await olderNavigation.value
        XCTAssertEqual(olderOutcome, .cancelled)
        try await initializeReflowableSpread(spreadView)

        let newerOutcome = await newerNavigation.value
        XCTAssertEqual(newerOutcome, .succeeded)
        XCTAssertEqual(
            spreadView.scrollView.contentOffset.y,
            spreadView.scrollView.contentSize.height - spreadView.scrollView.bounds.height,
            accuracy: 1
        )
    }

    func testSuccessfulReflowablePageTurnReturnsSucceededAndRemainsReady() async throws {
        let spreadView = makeReflowableSpreadView()
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await initializeReflowableSpread(spreadView)

        let outcome = await spreadView.go(
            to: .right,
            options: NavigatorGoOptions(animated: false)
        )

        XCTAssertEqual(outcome, .succeeded)
        XCTAssertTrue(spreadView.readiness.isCommandReady)
    }

    /// An animated turn's writer lease holds readiness in `.initializing`
    /// while it waits, and the scroll-quiet signal, not the fallback timer,
    /// ends that wait. The page scrolls instantly, so the signal's timing does
    /// not depend on how long WebKit animates.
    func testAnimatedReflowablePageTurnSettlesOnTheScrollQuietSignal() async throws {
        let spreadView = makeReflowableSpreadView()
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await initializeReflowableSpread(spreadView)
        try await makeSmoothScrollsInstant(in: spreadView)
        let coordinator = spreadView.scrollAnimationCoordinator

        let turn = Task { @MainActor in
            await spreadView.go(to: .right, options: NavigatorGoOptions(animated: true))
        }
        try await EPUBSpreadViewHosting.waitUntil { coordinator.hasPendingRequest }
        XCTAssertFalse(spreadView.readiness.isCommandReady, "The turn waited without holding readiness")
        let outcome = await turn.value

        XCTAssertEqual(outcome, .succeeded)
        XCTAssertEqual(coordinator.lastSettlementForTesting, .finished, "The fallback timer ended the wait")
    }

    func testReflowablePageTurnAtBoundaryReturnsBoundaryAndRemainsReady() async throws {
        let spreadView = makeReflowableSpreadView()
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await initializeReflowableSpread(spreadView)

        let outcome = await spreadView.go(
            to: .left,
            options: NavigatorGoOptions(animated: false)
        )

        XCTAssertEqual(outcome, .boundary)
        XCTAssertTrue(spreadView.readiness.isCommandReady)
    }

    func testAReflowablePageTurnAfterAMissedLandingReportsItsMeasuredPage() async throws {
        let (spreadView, delegate) = try await openObservedReflowableSpread()
        let observation = try XCTUnwrap(spreadView.builtLocationObservation)
        let scrollView = spreadView.scrollView
        let nextPageOffset = scrollView.contentOffset.x + scrollView.bounds.width
        let nextPageProgression = nextPageOffset / scrollView.contentSize.width
        let reportsBefore = delegate.reportedRanges.count

        // Drop one displacement without failing the script so the landing proof itself misses.
        _ = try await spreadView.webView.callAsyncJavaScript(
            """
            const scrollBy = window.scrollBy;
            window.scrollBy = () => { window.scrollBy = scrollBy; };
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )

        let missed = await spreadView.go(to: .right, options: NavigatorGoOptions(animated: false))

        XCTAssertEqual(missed, .failed)

        let next = await spreadView.go(to: .right, options: NavigatorGoOptions(animated: false))

        XCTAssertEqual(next, .succeeded)
        guard next == .succeeded else { return }
        try await EPUBSpreadViewHosting.waitUntil {
            observation.currentObservation != nil && !observation.hasObligation && !observation.isReading
        }
        let reported = try XCTUnwrap(delegate.reportedRanges.dropFirst(reportsBefore).last ?? nil)
        XCTAssertEqual(reported.lowerBound, nextPageProgression, accuracy: 0.001)
    }

    func testCancellingReflowablePageTurnReturnsCancelledAndInvalidatesReadiness() async throws {
        let spreadView = makeReflowableSpreadView()
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await initializeReflowableSpread(spreadView)

        let turn = Task { @MainActor in
            await spreadView.go(
                to: .right,
                options: NavigatorGoOptions(animated: true)
            )
        }
        try await EPUBSpreadViewHosting.waitUntil {
            if case .initializing(_, activeWriterLeases: 1) = spreadView.readiness.state {
                return true
            }
            return false
        }
        let expectedFailureGeneration = spreadView.readiness.generation
        turn.cancel()

        let outcome = await turn.value
        XCTAssertEqual(outcome, .cancelled)
        assertCommandCapabilityRevoked(
            in: spreadView,
            expectedGeneration: expectedFailureGeneration,
            "Cancelled page turn retained frame capability"
        )
    }

    func testPaginationCallerCancellationInvalidatesActualReflowableCommand() async throws {
        let spreadView = makeReflowableSpreadView(scroll: true)
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await initializeReflowableSpread(spreadView)

        let delegate = ReflowablePaginationDelegate(spreadView: spreadView)
        let pagination = PaginationView(
            frame: CGRect(x: 0, y: 0, width: 600, height: 800),
            preloadPreviousPositionCount: 0,
            preloadNextPositionCount: 0,
            isScrollEnabled: true
        )
        pagination.delegate = delegate
        pagination.reloadAtIndex(
            0,
            location: .start,
            pageCount: 1,
            readingProgression: .ltr
        )
        try await EPUBSpreadViewHosting.waitUntil { delegate.updateCount == 1 }
        try await blockAnimationFrames(in: spreadView)

        let navigation = Task { @MainActor in
            await pagination.goToIndex(
                0,
                location: .end,
                options: NavigatorGoOptions(animated: false)
            )
        }
        try await EPUBSpreadViewHosting.waitUntil {
            if case .initializing(_, activeWriterLeases: 1) = spreadView.readiness.state {
                return true
            }
            return false
        }
        let expectedFailureGeneration = spreadView.readiness.generation
        let offsetAtCancellation = spreadView.scrollView.contentOffset

        navigation.cancel()
        try await releaseAnimationFrames(in: spreadView)

        let outcome = await navigation.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(spreadView.scrollView.contentOffset, offsetAtCancellation)
        assertCommandCapabilityRevoked(
            in: spreadView,
            expectedGeneration: expectedFailureGeneration,
            "Pagination caller cancellation retained reflow capability"
        )
    }

    func testRapidReflowablePageTurnsSupersedeAndSerializePositionWriters() async throws {
        let spreadView = makeReflowableSpreadView()
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await initializeReflowableSpread(spreadView)
        try await blockAnimationFrames(in: spreadView)

        let first = Task { @MainActor in
            await spreadView.go(
                to: .right,
                options: NavigatorGoOptions(animated: false)
            )
        }
        try await EPUBSpreadViewHosting.waitUntil {
            spreadView.scrollView.contentOffset.x > 0
                && spreadView.readiness.state == .initializing(
                    generation: spreadView.readiness.generation,
                    activeWriterLeases: 1
                )
        }
        let latest = Task { @MainActor in
            await spreadView.go(
                to: .left,
                options: NavigatorGoOptions(animated: false)
            )
        }
        await Task.yield()

        if case let .initializing(_, activeWriterLeases) = spreadView.readiness.state {
            XCTAssertEqual(activeWriterLeases, 1)
        }
        try await releaseAnimationFrames(in: spreadView)
        let firstOutcome = await first.value
        let latestOutcome = await latest.value
        XCTAssertEqual(firstOutcome, .cancelled)
        XCTAssertEqual(latestOutcome, .succeeded)
        XCTAssertTrue(spreadView.readiness.isCommandReady)
        XCTAssertEqual(spreadView.scrollView.contentOffset.x, 0, accuracy: 1)
    }

    /// A turn superseded mid-settlement leaves nothing of its own, and the
    /// hand-off between the two reads nothing: the superseding turn's
    /// settlement measures its landing, and that is the one report.
    func testASupersedingTurnReportsOnlyWhereItLands() async throws {
        let (spreadView, delegate) = try await openObservedReflowableSpread()
        let observation = try XCTUnwrap(spreadView.builtLocationObservation)
        let reportsBefore = delegate.reportedRanges.count
        try await blockAnimationFrames(in: spreadView)

        let superseded = Task { @MainActor in
            await spreadView.go(to: .right, options: NavigatorGoOptions(animated: false))
        }
        try await EPUBSpreadViewHosting.waitUntil {
            spreadView.scrollView.contentOffset.x > 0 && !spreadView.readiness.isCommandReady
        }
        let secondPage = spreadView.scrollView.contentOffset.x
        let latest = Task { @MainActor in
            await spreadView.go(to: .right, options: NavigatorGoOptions(animated: false))
        }
        await Task.yield()
        try await releaseAnimationFrames(in: spreadView)
        let supersededOutcome = await superseded.value
        let latestOutcome = await latest.value
        XCTAssertEqual(supersededOutcome, .cancelled)
        XCTAssertEqual(latestOutcome, .succeeded)

        try await EPUBSpreadViewHosting.waitUntil {
            observation.currentObservation != nil && !observation.hasObligation && !observation.isReading
        }
        let scrollView = spreadView.scrollView
        XCTAssertGreaterThan(scrollView.contentOffset.x, secondPage, "Setup: the superseding turn did not move past the superseded one")
        let landing = scrollView.contentOffset.x / scrollView.contentSize.width
        let accepted = try XCTUnwrap(observation.currentObservation)
        XCTAssertEqual(accepted.sample.range.lowerBound, landing, accuracy: 0.001, "The accepted sample is not where the superseding turn landed")
        // The count is what tells a read accepted in the hand-off gap from the
        // landing's own report: both measure the landing.
        let reported = delegate.reportedRanges.dropFirst(reportsBefore)
        XCTAssertEqual(reported.count, 1, "The supersession reported something besides the landing")
        for range in reported {
            let range = try XCTUnwrap(range, "The supersession reported a page change with nothing to publish")
            XCTAssertEqual(range.lowerBound, landing, accuracy: 0.001, "The supersession reported \(range), not the landing")
        }
    }

    func testRapidReflowableLocationsSupersedeAndSerializePositionWriters() async throws {
        let spreadView = makeReflowableSpreadView(scroll: true)
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await initializeReflowableSpread(spreadView)
        try await blockAnimationFrames(in: spreadView)

        let first = Task { @MainActor in
            await spreadView.go(to: .start, animated: false)
        }
        try await EPUBSpreadViewHosting.waitUntil {
            if case .initializing(_, activeWriterLeases: 1) = spreadView.readiness.state {
                return true
            }
            return false
        }
        let latest = Task { @MainActor in
            await spreadView.go(to: .end, animated: false)
        }
        for _ in 0 ..< 20 {
            await Task.yield()
        }

        XCTAssertEqual(
            spreadView.readiness.state,
            .initializing(
                generation: spreadView.readiness.generation,
                activeWriterLeases: 1
            )
        )
        try await releaseAnimationFrames(in: spreadView)

        let firstOutcome = await first.value
        let latestOutcome = await latest.value
        XCTAssertEqual(firstOutcome, .cancelled)
        XCTAssertEqual(latestOutcome, .succeeded)
        XCTAssertTrue(spreadView.readiness.isCommandReady)
        XCTAssertEqual(
            spreadView.scrollView.contentOffset.y,
            spreadView.scrollView.contentSize.height - spreadView.scrollView.bounds.height,
            accuracy: 1
        )
    }

    func testReflowablePageTurnWaitsForExistingLayoutWriter() async throws {
        let spreadView = makeReflowableSpreadView()
        let delegate = TestSpreadDelegate()
        spreadView.delegate = delegate
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await initializeReflowableSpread(spreadView)
        try await blockAnimationFrames(in: spreadView)

        delegate.contentInset = UIEdgeInsets(top: 24, left: 0, bottom: 32, right: 0)
        spreadView.safeAreaInsetsDidChange()
        try await EPUBSpreadViewHosting.waitUntil {
            spreadView.readiness.state == .initializing(
                generation: spreadView.readiness.generation,
                activeWriterLeases: 1
            )
        }

        var turnOutcome: EPUBSpreadView.PageTurnOutcome?
        let turn = Task { @MainActor in
            let outcome = await spreadView.go(
                to: .right,
                options: NavigatorGoOptions(animated: false)
            )
            turnOutcome = outcome
            return outcome
        }
        for _ in 0 ..< 20 {
            await Task.yield()
        }

        XCTAssertEqual(
            spreadView.readiness.state,
            .initializing(
                generation: spreadView.readiness.generation,
                activeWriterLeases: 1
            )
        )
        XCTAssertNil(turnOutcome)

        try await releaseAnimationFrames(in: spreadView)
        let outcome = await turn.value
        XCTAssertEqual(outcome, .succeeded)
        XCTAssertTrue(spreadView.readiness.isCommandReady)
    }

    func testReflowableRuntimeInsetFailureNeverRepublishesReady() async throws {
        let spreadView = makeReflowableSpreadView(scroll: true)
        let delegate = TestSpreadDelegate()
        spreadView.delegate = delegate
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await initializeReflowableSpread(spreadView)
        try await makeLayoutStabilityCheckFail(in: spreadView)

        delegate.contentInset = UIEdgeInsets(top: 24, left: 0, bottom: 32, right: 0)
        spreadView.safeAreaInsetsDidChange()
        let mutationGeneration = spreadView.readiness.generation
        let outcome = await spreadView.readiness.waitForCommandReadiness(
            for: mutationGeneration,
            until: ContinuousClock.now.advanced(by: .seconds(2))
        )

        // A layout-stability failure is a genuine, current-generation miss, so
        // the wait resolves `.failed` for that exact generation rather than the
        // lifecycle `.invalidated` a teardown or replacement would produce.
        XCTAssertEqual(outcome, .failed(generation: mutationGeneration))
        assertCommandCapabilityRevoked(
            in: spreadView,
            expectedGeneration: mutationGeneration,
            "Failed runtime inset mutation republished command readiness"
        )
    }

    func testRuntimeCSSWaitsForTheForegroundAndAppliesOnlyTheNewestSnapshot() async throws {
        let budget = StabilityBudgetMintLog()
        let spreadView = makeReflowableSpreadView(stabilityBudget: budget.budget(milliseconds: 60000))
        defer { spreadView.clear() }
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await initializeReflowableSpread(spreadView)
        let (window, scene) = try await hostInScene(spreadView)
        defer { window.isHidden = true }
        let initialState = spreadView.readiness.state
        let initialDeadlines = budget.count(.ownCap)

        spreadView.sceneDidEnterBackground(Notification(name: UIScene.didEnterBackgroundNotification, object: scene))
        spreadView.applyCSSSettings("document.documentElement.dataset.cssProbe = 'old';")
        spreadView.applyCSSSettings("document.documentElement.dataset.cssProbe = (document.documentElement.dataset.cssProbe ?? '') + 'new';")

        let inactiveValue = try await cssProbe(in: spreadView)
        XCTAssertEqual(inactiveValue, "")
        XCTAssertEqual(spreadView.readiness.state, initialState)
        XCTAssertEqual(budget.count(.ownCap), initialDeadlines)

        spreadView.sceneWillEnterForeground(Notification(name: UIScene.willEnterForegroundNotification, object: scene))
        try await EPUBSpreadViewHosting.waitUntil {
            spreadView.readiness.isCommandReady && spreadView.readiness.state != initialState
        }
        let activeValue = try await cssProbe(in: spreadView)
        XCTAssertEqual(activeValue, "new")
        XCTAssertEqual(budget.count(.ownCap), initialDeadlines + 1)
    }

    func testRuntimeCSSInterruptedByTheBackgroundResettlesTheSameDocument() async throws {
        let budget = StabilityBudgetMintLog()
        let spreadView = makeReflowableSpreadView(stabilityBudget: budget.budget(milliseconds: 60000))
        defer { spreadView.clear() }
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await initializeReflowableSpread(spreadView)
        let (window, scene) = try await hostInScene(spreadView)
        defer { window.isHidden = true }
        let capability = try XCTUnwrap(spreadView.readiness.currentFrameCapability)
        let initialDeadlines = budget.count(.ownCap)
        try await blockAnimationFrames(in: spreadView)

        spreadView.applyCSSSettings("document.documentElement.dataset.cssProbe = 'applied';")
        let firstWrite = try await cssProbe(in: spreadView, waitingFor: "applied")
        XCTAssertEqual(firstWrite, "applied")
        let mutationGeneration = spreadView.readiness.generation

        spreadView.sceneDidEnterBackground(Notification(name: UIScene.didEnterBackgroundNotification, object: scene))
        _ = try await spreadView.webView.callAsyncJavaScript(
            """
            window.requestAnimationFrame = () => { throw new Error('test inactive renderer'); };
            for (const callback of window.__testAnimationFrames) {
                callback(performance.now());
            }
            window.__testAnimationFrames = [];
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        let inactiveOutcome = await spreadView.readiness.waitForCommandReadiness(
            for: mutationGeneration,
            until: ContinuousClock.now.advanced(by: .seconds(2))
        )
        XCTAssertEqual(inactiveOutcome, .timedOut)
        try await releaseAnimationFrames(in: spreadView)

        spreadView.sceneWillEnterForeground(Notification(name: UIScene.willEnterForegroundNotification, object: scene))
        try await EPUBSpreadViewHosting.waitUntil { spreadView.readiness.isCommandReady }
        XCTAssertEqual(
            spreadView.readiness.state,
            .ready(generation: mutationGeneration, frameCapability: capability)
        )
        let appliedValue = try await cssProbe(in: spreadView)
        XCTAssertEqual(appliedValue, "applied")
        XCTAssertEqual(budget.count(.ownCap), initialDeadlines + 2)
    }

    /// Another window's scene leaving says nothing about this spread's renderer.
    func testRuntimeCSSIgnoresAnotherSceneEnteringTheBackground() async throws {
        let spreadView = makeReflowableSpreadView()
        defer { spreadView.clear() }
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await initializeReflowableSpread(spreadView)
        let (window, _) = try await hostInScene(spreadView)
        defer { window.isHidden = true }
        let initialState = spreadView.readiness.state

        spreadView.sceneDidEnterBackground(Notification(name: UIScene.didEnterBackgroundNotification, object: NSObject()))
        spreadView.applyCSSSettings("document.documentElement.dataset.cssProbe = 'applied';")

        try await EPUBSpreadViewHosting.waitUntil {
            spreadView.readiness.isCommandReady && spreadView.readiness.state != initialState
        }
        let appliedValue = try await cssProbe(in: spreadView)
        XCTAssertEqual(appliedValue, "applied")
    }

    func testRuntimeCSSLayoutFailureInTheForegroundRevokesReadiness() async throws {
        let spreadView = makeReflowableSpreadView()
        defer { spreadView.clear() }
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await initializeReflowableSpread(spreadView)
        try await makeLayoutStabilityCheckFail(in: spreadView)

        spreadView.applyCSSSettings("document.documentElement.dataset.cssProbe = 'applied';")
        try await EPUBSpreadViewHosting.waitUntil {
            if case .failed = spreadView.readiness.state {
                return true
            }
            return false
        }
        XCTAssertNil(spreadView.readiness.currentFrameCapability)
    }

    func testCancelledReflowableMutationPreservesCapabilityForSuccessorLanding() async throws {
        let spreadView = makeReflowableSpreadView(scroll: true)
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await initializeReflowableSpread(spreadView)
        try await blockAnimationFrames(in: spreadView)

        let superseded = Task { @MainActor in
            await spreadView.go(to: .start, animated: false)
        }
        try await EPUBSpreadViewHosting.waitUntil {
            if case .initializing = spreadView.readiness.state {
                return true
            }
            return false
        }
        spreadView.acknowledgeCommandSupersession()
        superseded.cancel()
        try await releaseAnimationFrames(in: spreadView)

        let supersededOutcome = await superseded.value
        let successorOutcome = await spreadView.go(to: .end, animated: false)

        XCTAssertEqual(supersededOutcome, .cancelled)
        XCTAssertEqual(successorOutcome, .succeeded)
        XCTAssertTrue(spreadView.readiness.isCommandReady)
        XCTAssertEqual(
            spreadView.scrollView.contentOffset.y,
            spreadView.scrollView.contentSize.height - spreadView.scrollView.bounds.height,
            accuracy: 1
        )
    }

    func testUnacknowledgedReflowableCancellationInvalidatesCapability() async throws {
        let spreadView = makeReflowableSpreadView(scroll: true)
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await initializeReflowableSpread(spreadView)
        try await blockAnimationFrames(in: spreadView)

        let cancelled = Task { @MainActor in
            await spreadView.go(to: .start, animated: false)
        }
        try await EPUBSpreadViewHosting.waitUntil {
            if case .initializing = spreadView.readiness.state {
                return true
            }
            return false
        }
        let expectedFailureGeneration = spreadView.readiness.generation
        cancelled.cancel()
        try await releaseAnimationFrames(in: spreadView)

        let outcome = await cancelled.value
        XCTAssertEqual(outcome, .cancelled)
        assertCommandCapabilityRevoked(
            in: spreadView,
            expectedGeneration: expectedFailureGeneration,
            "Unacknowledged cancellation retained frame capability"
        )
    }

    func testFixedInitializationStabilityLeaseGatesReadiness() async throws {
        let spreadView = makeFixedSpreadView()
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
        try await EPUBSpreadViewHosting.waitForFixedResourceLoad(in: spreadView)
        try await blockAnimationFrames(in: spreadView)

        let generation = spreadView.readiness.generation
        let rootLease = try XCTUnwrap(spreadView.readiness.beginInitialization(
            for: generation,
            frameCapability: EPUBSpreadFrameCapability()
        ))
        let initialization = Task { @MainActor in
            await spreadView.initializeSpread()
        }
        try await EPUBSpreadViewHosting.waitUntil {
            spreadView.readiness.state == .initializing(
                generation: generation,
                activeWriterLeases: 2
            )
        }

        try await releaseAnimationFrames(in: spreadView)
        let initializationOutcome = await initialization.value
        spreadView.readiness.finishInitialization(
            rootLease,
            outcome: initializationOutcome
        )
        try await EPUBSpreadViewHosting.waitUntil { spreadView.readiness.isCommandReady }

        XCTAssertEqual(initializationOutcome, .succeeded)
    }

    func testReflowableInitializationWaitsForLateExternalStylesheet() async throws {
        let spreadView = makeReflowableSpreadView()
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
        try await enableAnimationFrames(in: spreadView)
        try await installDelayedStylesheet(in: spreadView, inChildFrame: false)
        let hostWindow = EPUBSpreadViewHosting.host(spreadView)
        defer { hostWindow.isHidden = true }

        try await scheduleDelayedStylesheet(in: spreadView, inChildFrame: false, waitScope: "readium")
        let outcome = try await initializeLoadedReflowableSpread(spreadView)
        try await assertWaitSawLateStylesheetPending(in: spreadView)
        let stylesheetReady = try await spreadView.webView.callAsyncJavaScript(
            "const link = document.getElementById('late-stylesheet'); return link.getAttribute('href') === 'late.css' && link.sheet !== null;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? Bool

        XCTAssertEqual(stylesheetReady, true)
        XCTAssertEqual(outcome, .succeeded)
        XCTAssertTrue(spreadView.readiness.isCommandReady)
    }

    func testFixedInitializationWaitsForLateExternalStylesheet() async throws {
        let spreadView = makeFixedSpreadView()
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
        try await EPUBSpreadViewHosting.waitForFixedResourceLoad(in: spreadView)
        try await enableAnimationFrames(in: spreadView)
        try await installDelayedStylesheet(
            in: spreadView,
            inChildFrame: true
        )
        let hostWindow = EPUBSpreadViewHosting.host(spreadView)
        defer { hostWindow.isHidden = true }

        try await scheduleDelayedStylesheet(
            in: spreadView,
            inChildFrame: true,
            waitScope: "spread"
        )
        let outcome = try await initializeLoadedFixedSpread(spreadView)
        try await assertWaitSawLateStylesheetPending(in: spreadView)
        let stylesheetReady = try await spreadView.webView.callAsyncJavaScript(
            "const link = document.querySelector('iframe').contentDocument.getElementById('late-stylesheet'); return link.getAttribute('href') === 'late.css' && link.sheet !== null;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? Bool

        XCTAssertEqual(stylesheetReady, true)
        XCTAssertEqual(outcome, .succeeded)
        XCTAssertTrue(spreadView.readiness.isCommandReady)
    }

    /// A stylesheet the publication's policy refuses never gets a `sheet`, yet its load is over.
    func testReflowableInitializationSettlesAStylesheetThePolicyRefuses() async throws {
        let spreadView = makeReflowableSpreadView()
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
        try await enableAnimationFrames(in: spreadView)
        try await installRefusedStylesheet(in: spreadView, inChildFrame: false)
        let hostWindow = EPUBSpreadViewHosting.host(spreadView)
        defer { hostWindow.isHidden = true }

        let outcome = try await initializeLoadedReflowableSpread(spreadView)

        XCTAssertEqual(outcome, .succeeded)
        XCTAssertTrue(spreadView.readiness.isCommandReady)
        try await assertRefusedStylesheetHasNoSheet(in: spreadView, inChildFrame: false)
    }

    /// A chapter's own link to an outside stylesheet is served wrapped, on a scheme the policy
    /// refuses as it refuses the host.
    func testReflowableInitializationSettlesAStylesheetTheRewriteWrapped() async throws {
        let spreadView = EPUBSpreadViewHosting.makeReflowableSpreadView(
            chapter: #"<!doctype html><html><head><link id="refused-stylesheet" rel="stylesheet" href="https://refused-stylesheet.invalid/remote.css"></head><body>Chapter</body></html>"#
        )
        spreadView.layoutIfNeeded()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
        try await enableAnimationFrames(in: spreadView)
        let href = try await spreadView.webView.callAsyncJavaScript(
            "return document.getElementById('refused-stylesheet').href;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? String
        XCTAssertEqual(href, "x-hearth-outbound:https://refused-stylesheet.invalid/remote.css", "Setup: the link was not wrapped")
        let hostWindow = EPUBSpreadViewHosting.host(spreadView)
        defer { hostWindow.isHidden = true }

        let outcome = try await initializeLoadedReflowableSpread(spreadView)

        XCTAssertEqual(outcome, .succeeded)
        XCTAssertTrue(spreadView.readiness.isCommandReady)
        try await assertRefusedStylesheetHasNoSheet(in: spreadView, inChildFrame: false)
    }

    func testFixedInitializationSettlesAStylesheetThePolicyRefuses() async throws {
        let spreadView = makeFixedSpreadView()
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
        try await EPUBSpreadViewHosting.waitForFixedResourceLoad(in: spreadView)
        try await enableAnimationFrames(in: spreadView)
        try await installRefusedStylesheet(in: spreadView, inChildFrame: true)
        let hostWindow = EPUBSpreadViewHosting.host(spreadView)
        defer { hostWindow.isHidden = true }

        let outcome = try await initializeLoadedFixedSpread(spreadView)

        XCTAssertEqual(outcome, .succeeded)
        XCTAssertTrue(spreadView.readiness.isCommandReady)
        try await assertRefusedStylesheetHasNoSheet(in: spreadView, inChildFrame: true)
    }

    /// The two-page wrapper is a separate bundle, and its wait asks the same predicate.
    func testTwoPageFixedInitializationSettlesAStylesheetThePolicyRefuses() async throws {
        let spreadView = makeFixedSpreadView(twoPages: true)
        spreadView.frame = CGRect(x: 0, y: 0, width: 1200, height: 800)
        spreadView.layoutIfNeeded()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
        try await EPUBSpreadViewHosting.waitForFixedResourceLoad(in: spreadView)
        try await enableAnimationFrames(in: spreadView)
        let isTwoPageWrapper = try await spreadView.webView.callAsyncJavaScript(
            "return document.getElementById('page-right') !== null;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? Bool
        XCTAssertEqual(isTwoPageWrapper, true, "Setup: the spread did not load the two-page wrapper")
        try await installRefusedStylesheet(in: spreadView, inChildFrame: true)
        let hostWindow = EPUBSpreadViewHosting.host(spreadView)
        defer { hostWindow.isHidden = true }

        let outcome = try await initializeLoadedFixedSpread(spreadView)

        XCTAssertEqual(outcome, .succeeded)
        XCTAssertTrue(spreadView.readiness.isCommandReady)
        try await assertRefusedStylesheetHasNoSheet(in: spreadView, inChildFrame: true)
    }

    /// Anchor tracking waits for every stylesheet before its first report, and gives up only after
    /// about 1.5 s. Started by the spread's own initialization, it settles a stylesheet the policy
    /// refuses at once, so the report is immediate.
    func testAnchorTrackingDoesNotWaitForAStylesheetThePolicyRefuses() async throws {
        let anchorID = "anchor-after-refused-stylesheet"
        let spreadView = makeReflowableSpreadView()
        let chapterURL = spreadView.spread.first.link.url(relativeTo: spreadView.viewModel.publicationBaseURL)
        spreadView.viewModel.updateVisibleAnchorTargets([chapterURL.normalized.string: [anchorID]])
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
        try await enableAnimationFrames(in: spreadView)
        let hostWindow = EPUBSpreadViewHosting.host(spreadView)
        defer { hostWindow.isHidden = true }
        try await installRefusedStylesheet(in: spreadView, inChildFrame: false)
        // Times the first report from the moment initialization starts anchor tracking.
        _ = try await spreadView.webView.callAsyncJavaScript(
            """
            const anchor = document.createElement('p');
            anchor.id = anchorID;
            anchor.textContent = 'Anchor';
            document.body.prepend(anchor);
            const initAnchorTracking = window.readium.initAnchorTracking;
            window.readium.initAnchorTracking = function () {
                window.anchorTrackingStartedAt = performance.now();
                return initAnchorTracking.apply(this, arguments);
            };
            const handler = webkit.messageHandlers.visibleAnchorChanged;
            window.firstAnchorReport = new Promise(resolve => {
                handler.postMessage = message => resolve({
                    anchorId: message.anchorId,
                    elapsed: performance.now() - window.anchorTrackingStartedAt,
                });
                setTimeout(() => resolve(null), 10000);
            });
            return true;
            """,
            arguments: ["anchorID": anchorID],
            in: nil,
            contentWorld: .page
        )

        let outcome = try await initializeLoadedReflowableSpread(spreadView)
        let report = try await spreadView.webView.callAsyncJavaScript(
            "return await window.firstAnchorReport;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? [String: Any]

        XCTAssertEqual(outcome, .succeeded)
        XCTAssertEqual(report?["anchorId"] as? String, anchorID)
        let elapsed = try XCTUnwrap(report?["elapsed"] as? Double)
        XCTAssertLessThan(elapsed, 700, "the first report waited for the refused stylesheet")
        try await assertRefusedStylesheetHasNoSheet(in: spreadView, inChildFrame: false)
    }

    func testUnavailableStylesheetUsesOneBudgetAndDoesNotPoisonReplacement() async throws {
        // Short for the allowance this test watches get SPENT — an unavailable
        // stylesheet never resolves, so the first initialization runs it out on
        // purpose and pays for it in wall time. Generous for the replacement,
        // which must genuinely succeed: a short allowance there expires before
        // a starved host can settle a real WKWebView, and asserting `.succeeded`
        // against it is exactly the machine-speed bet #1693 was about.
        let mintLog = StabilityBudgetMintLog()
        let spreadView = makeReflowableSpreadView(
            stabilityBudget: mintLog.budget(firstSharedAllowance: 1000, then: 60000)
        )
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
        try await enableAnimationFrames(in: spreadView)
        _ = try await spreadView.webView.callAsyncJavaScript(
            "const link = document.createElement('link'); link.rel = 'stylesheet'; document.head.append(link); return true;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )

        // Brackets `initializeSpread()` alone, WITHOUT `applySettings()`: the
        // content-inset re-layout that `applySettings()` triggers arms its own
        // allowance from inside a detached Task, so it lands at an unpredictable
        // point and would make any count here race it.
        let generation = spreadView.readiness.generation
        let rootLease = try XCTUnwrap(spreadView.readiness.beginInitialization(
            for: generation,
            frameCapability: EPUBSpreadFrameCapability()
        ))
        let mintsBefore = mintLog.totalCount()
        let sharedMintsBefore = mintLog.count(.sharedInitialization)
        let outcome = await spreadView.initializeSpread()
        let mintsDuringInitialization = mintLog.totalCount() - mintsBefore
        let sharedMintsDuringInitialization = mintLog.count(.sharedInitialization) - sharedMintsBefore
        spreadView.readiness.finishInitialization(rootLease, outcome: outcome)

        XCTAssertEqual(outcome, .failed)
        // The claim is a budget COUNT: an unavailable stylesheet must consume
        // exactly ONE shared stability allowance, never re-arm a fresh one per
        // rung. It used to be inferred from elapsed wall time against a ±250 ms
        // window, which also measured how loaded the host was — and that is
        // what failed on a busy machine while the behaviour it guards was
        // correct (#1693).
        //
        // Exactly one: `initializeSpread()` returns `.failed` the moment the
        // stylesheet wait gives up, which is before the anchor-tracking rung
        // and its independent own cap are reached. Counting the TOTAL rather
        // than only `.sharedInitialization` is what makes this sensitive — a
        // rung that re-armed would fall back through the `.ownCap` path, and a
        // shared-only count would not see the very regression this guards.
        XCTAssertEqual(
            mintsDuringInitialization,
            1,
            "Initialization armed \(mintsDuringInitialization) allowances "
                + "(\(mintLog.describeCounts())) — expected exactly one, the "
                + "shared budget the stylesheet wait spends"
        )
        // The total alone cannot tell WHICH allowance that was, so a mint site
        // mislabelled `.ownCap` would keep the count at 1 while silently
        // inverting what the assertion above means.
        XCTAssertEqual(
            sharedMintsDuringInitialization,
            1,
            "the one allowance initialization armed was not the shared budget "
                + "(\(mintLog.describeCounts()))"
        )

        spreadView.webView.configuration.userContentController.addUserScript(WKUserScript(
            source: "window.requestAnimationFrame = callback => setTimeout(() => callback(performance.now()), 0);",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        spreadView.loadSpread()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
        let replacementOutcome = try await initializeLoadedReflowableSpread(spreadView)

        XCTAssertEqual(replacementOutcome, .succeeded)
        XCTAssertTrue(spreadView.readiness.isCommandReady)
    }

    /// The navigation policy admits no main-frame load but the one the spread issued, so a reload of
    /// the wrapper it did not issue is cancelled and the spread stays ready on its document.
    func testAFixedMainFrameReloadTheSpreadDidNotIssueIsCancelled() async throws {
        let spreadView = makeFixedSpreadView(scripts: [
            WKUserScript(
                source: "window.requestAnimationFrame = callback => setTimeout(() => callback(performance.now()), 0);",
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            ),
            EPUBSpreadViewHosting.mainFrameDocumentCounter,
        ])
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        _ = try await initializeLoadedFixedSpread(spreadView)
        let firstGeneration = spreadView.readiness.generation
        let wrapperHTMLResult = try await spreadView.webView.callAsyncJavaScript(
            "return document.documentElement.outerHTML;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? String
        let wrapperHTML = try XCTUnwrap(wrapperHTMLResult)
        let hostWindow = EPUBSpreadViewHosting.host(spreadView)
        defer { hostWindow.isHidden = true }

        spreadView.webView.loadHTMLString(
            wrapperHTML,
            baseURL: spreadView.viewModel.publicationBaseURL.url
        )

        // Give WebKit time to load it, were it admitted.
        try await ContinuousClock().sleep(for: .seconds(2))
        let documentCount = try await EPUBSpreadViewHosting.mainFrameDocumentCount(in: spreadView)
        XCTAssertEqual(documentCount, 1, "the reload loaded")
        XCTAssertEqual(spreadView.readiness.generation, firstGeneration)
        XCTAssertTrue(spreadView.readiness.isCommandReady)
    }

    func testReflowableInitializationGatesReadinessAndAppliesLatestPendingLocation() async throws {
        let spreadView = makeReflowableSpreadView(scroll: true)
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
        try await enableAnimationFrames(in: spreadView)

        let olderNavigation = Task { @MainActor in
            await spreadView.go(to: .start, animated: false)
        }
        await Task.yield()
        let latestNavigation = Task { @MainActor in
            await spreadView.go(to: .end, animated: false)
        }
        await Task.yield()

        let generation = spreadView.readiness.generation
        let rootLease = try XCTUnwrap(spreadView.readiness.beginInitialization(
            for: generation,
            frameCapability: EPUBSpreadFrameCapability()
        ))
        spreadView.applySettings()
        XCTAssertEqual(
            spreadView.readiness.state,
            .initializing(generation: generation, activeWriterLeases: 2)
        )

        let initializationOutcome = await spreadView.initializeSpread()
        spreadView.readiness.finishInitialization(
            rootLease,
            outcome: initializationOutcome
        )
        try await EPUBSpreadViewHosting.waitUntil { spreadView.readiness.isCommandReady }

        let olderOutcome = await olderNavigation.value
        let latestOutcome = await latestNavigation.value
        XCTAssertEqual(initializationOutcome, .succeeded)
        XCTAssertEqual(olderOutcome, .succeeded)
        XCTAssertEqual(latestOutcome, .succeeded)
        XCTAssertGreaterThan(spreadView.scrollView.contentOffset.y, 0)
        XCTAssertEqual(
            spreadView.scrollView.contentOffset.y,
            spreadView.scrollView.contentSize.height - spreadView.scrollView.bounds.height,
            accuracy: 1
        )
    }

    /// An invalidation under an in-flight command is a lifecycle interruption —
    /// teardown, reload, or replacement — not a hard failure. It must surface as
    /// `.cancelled` so the caller's progression / cross-resource fallback never
    /// fights the incoming document, and must never surface as `.succeeded`.
    ///
    /// The pure mapping is pinned WebView-free by
    /// `EPUBNavigatorPageCommandOutcomeTests.testInvalidatedReadinessGateIsCancelledNotFailed`;
    /// this is the real-document end of the same contract.
    func testReflowableInvalidatedReadinessIsReportedAsCancelledNotFailed() async {
        let spreadView = makeReflowableSpreadView()
        spreadView.clear()
        _ = spreadView.readiness.beginLoading()

        let navigation = Task { @MainActor in
            await spreadView.go(to: .end, animated: false)
        }
        await Task.yield()
        spreadView.readiness.invalidate()

        let outcome = await navigation.value
        XCTAssertEqual(outcome, .cancelled)
    }

    func testFixedInvalidatedReadinessIsReportedAsCancelledNotFailed() async {
        let spreadView = makeFixedSpreadView()
        spreadView.clear()
        _ = spreadView.readiness.beginLoading()

        let navigation = Task { @MainActor in
            await spreadView.go(to: .start, animated: false)
        }
        await Task.yield()
        spreadView.readiness.invalidate()

        let outcome = await navigation.value
        XCTAssertEqual(outcome, .cancelled)
    }

    func testReflowableCancelledReadinessIsNotReportedAsFailure() async {
        let spreadView = makeReflowableSpreadView()
        spreadView.clear()
        _ = spreadView.readiness.beginLoading()

        let navigation = Task { @MainActor in
            await spreadView.go(to: .end, animated: false)
        }
        await Task.yield()
        navigation.cancel()

        let outcome = await navigation.value
        XCTAssertEqual(outcome, .cancelled)
    }

    // MARK: - Location observation

    // These spreads stay out of a view hierarchy and are initialized by hand,
    // so the bridge holds a capability only once a test hands one over. The
    // page still posts its own hints when it scrolls or resizes; no test below
    // relies on their absence.

    /// A spread ready before its frame registers keeps the obligation, and the
    /// hand-off reports it: the freed transport slot or the registration,
    /// whichever finds the frame selectable first, starts the read.
    func testARegistrationAfterReadinessReportsTheMeasuredViewport() async throws {
        let (spreadView, delegate) = try await loadObservedReflowableSpread()
        let capability = EPUBSpreadFrameCapability()
        let outcome = try await initializeLoadedReflowableSpread(spreadView, frameCapability: capability)
        XCTAssertEqual(outcome, .succeeded)
        try await EPUBSpreadViewHosting.waitUntil { spreadView.readiness.isCommandReady }
        let observation = try XCTUnwrap(spreadView.builtLocationObservation)
        XCTAssertTrue(observation.hasObligation, "A read refused for an unregistered frame dropped its obligation")
        XCTAssertFalse(observation.isReading)
        let reportsBefore = delegate.reportedRanges.count

        spreadView.locatorCommandBridge.setFrameCapability(capability)

        try await EPUBSpreadViewHosting.waitUntil { delegate.reportedRanges.count > reportsBefore }
        try assertReportsTheMeasuredStart(of: spreadView, to: delegate, under: capability, after: reportsBefore)
    }

    /// A frame that registers while initialization still holds readiness is
    /// not read, even once the hand-off frees the transport, until the spread
    /// becomes ready.
    func testARegistrationBeforeReadinessReportsOnceTheSpreadIsReady() async throws {
        let (spreadView, delegate) = try await loadObservedReflowableSpread()
        let registrations = RegistrationRecorder(spreadView.locatorCommandBridge)
        let freedSlots = FreedSlotRecorder(spreadView.locatorCommandBridge)
        let capability = EPUBSpreadFrameCapability()
        let rootLease = try XCTUnwrap(spreadView.readiness.beginInitialization(
            for: spreadView.readiness.generation,
            frameCapability: capability
        ))
        spreadView.locatorCommandBridge.setFrameCapability(capability)
        try await EPUBSpreadViewHosting.waitUntil { registrations.capabilities == [capability] && freedSlots.count > 0 }
        let observation = try XCTUnwrap(spreadView.builtLocationObservation)
        XCTAssertTrue(observation.hasObligation, "The registration asked for no measurement")
        XCTAssertFalse(observation.isReading, "A read started while initialization held readiness")
        XCTAssertNil(observation.currentObservation, "A read was accepted while initialization held readiness")
        XCTAssertEqual(delegate.pageChanges, 0)
        let reportsBefore = delegate.reportedRanges.count

        spreadView.applySettings()
        let outcome = await spreadView.initializeSpread()
        spreadView.readiness.finishInitialization(rootLease, outcome: outcome)
        XCTAssertEqual(outcome, .succeeded)

        try await EPUBSpreadViewHosting.waitUntil { delegate.reportedRanges.count > reportsBefore }
        try assertReportsTheMeasuredStart(of: spreadView, to: delegate, under: capability, after: reportsBefore)
    }

    /// A command that leaves the viewport where it was moves nothing a hint
    /// could report, yet its settlement alone measures the viewport again.
    func testACommandThatDoesNotMoveStillReportsItsSettledViewport() async throws {
        let (spreadView, delegate) = try await openObservedReflowableSpread()
        let observation = try XCTUnwrap(spreadView.builtLocationObservation)
        let before = try XCTUnwrap(observation.currentObservation)
        let reports = delegate.pageChanges

        let outcome = await spreadView.go(to: .start, animated: false)

        XCTAssertEqual(outcome, .succeeded)
        try await EPUBSpreadViewHosting.waitUntil { observation.currentObservation != nil }
        XCTAssertEqual(observation.currentObservation, before, "The command moved the viewport")
        XCTAssertGreaterThan(delegate.pageChanges, reports)
    }

    /// Admission revokes the accepted sample at once, before the command's
    /// writer moves readiness.
    func testACommandRevokesTheAcceptedSampleOnAdmission() async throws {
        guard #available(iOS 26.0, *) else {
            throw XCTSkip("Stopping a command between admission and its writer needs Task.immediate")
        }
        let (spreadView, _) = try await openObservedReflowableSpread()
        let observation = try XCTUnwrap(spreadView.builtLocationObservation)

        // Runs the command here up to its first suspension, so the writer task
        // it admitted has not started; a yield left that order to the executor.
        let command = Task.immediate { @MainActor in
            await spreadView.go(to: .start, animated: false)
        }

        XCTAssertTrue(spreadView.readiness.isCommandReady, "The command's writer had already moved readiness")
        XCTAssertNil(observation.currentObservation, "Admission kept the accepted sample")
        // Readiness is still ready, but the command has not taken its writer.
        observation.request()
        XCTAssertFalse(observation.isReading, "A read started while a command was pending")
        _ = await command.value
    }

    /// Only a registration ends a hand-off that failed twice; its re-issue
    /// alone does not.
    func testARegistrationEndsAMissingHandshake() async throws {
        let (spreadView, delegate) = try await openObservedReflowableSpread()
        let observation = try XCTUnwrap(spreadView.builtLocationObservation)
        let capability = try XCTUnwrap(spreadView.readiness.currentFrameCapability)
        let report = try XCTUnwrap(spreadView.locatorCommandBridge.onLocationTransportEvent)
        report(.handshakeFailed(capability))
        report(.handshakeFailed(capability))
        XCTAssertTrue(observation.isRegistrationMissing)
        observation.invalidate()
        observation.request()
        XCTAssertFalse(observation.isReading, "A read started while the hand-off was missing")
        let reportsBefore = delegate.reportedRanges.count

        spreadView.locatorCommandBridge.setFrameCapability(capability)

        // The hand-off's freed slot cannot read while it is missing, so only
        // the registration can bring this report.
        try await EPUBSpreadViewHosting.waitUntil { delegate.reportedRanges.count > reportsBefore }
        XCTAssertFalse(observation.isRegistrationMissing)
        try assertReportsTheMeasuredStart(of: spreadView, to: delegate, under: capability, after: reportsBefore)
    }

    /// A new document's hand-off gets a re-issue of its own, whatever the
    /// previous document spent.
    func testANewDocumentStartsWithItsOwnHandshakeReissue() async throws {
        let (spreadView, _) = try await openObservedReflowableSpread()
        let observation = try XCTUnwrap(spreadView.builtLocationObservation)
        let report = try XCTUnwrap(spreadView.locatorCommandBridge.onLocationTransportEvent)
        let first = try XCTUnwrap(spreadView.readiness.currentFrameCapability)
        report(.handshakeFailed(first))

        let generation = spreadView.readiness.beginLoading()
        let next = EPUBSpreadFrameCapability()
        _ = try XCTUnwrap(spreadView.readiness.beginInitialization(for: generation, frameCapability: next))
        report(.handshakeFailed(next))

        XCTAssertFalse(observation.isRegistrationMissing, "The previous document's re-issue was counted")
    }

    /// A same-document mutation revokes the sample while it runs, and the
    /// spread measures again once it is ready.
    func testAReadinessMutationRevokesTheSampleAndMeasuresOnceReady() async throws {
        let (spreadView, _) = try await openObservedReflowableSpread()
        let observation = try XCTUnwrap(spreadView.builtLocationObservation)

        let lease = try XCTUnwrap(spreadView.readiness.beginMutation())
        XCTAssertNil(observation.currentObservation, "A mutation kept the accepted sample")
        spreadView.readiness.finishMutation(lease, outcome: .succeeded)

        XCTAssertTrue(observation.isReading || observation.hasObligation, "Readiness asked for no measurement")
        try await EPUBSpreadViewHosting.waitUntil { observation.currentObservation != nil }
    }

    /// A hand-off that fails twice waits for a grant, and the grant re-issues
    /// it to the page.
    func testAHandshakeThatFailsTwiceWaitsForAGrantThatReissuesIt() async throws {
        let (spreadView, _) = try await openObservedReflowableSpread()
        let observation = try XCTUnwrap(spreadView.builtLocationObservation)
        let capability = try XCTUnwrap(spreadView.readiness.currentFrameCapability)
        let registrations = RegistrationRecorder(spreadView.locatorCommandBridge)
        let report = try XCTUnwrap(spreadView.locatorCommandBridge.onLocationTransportEvent)

        report(.handshakeFailed(capability))
        report(.handshakeFailed(capability))
        XCTAssertTrue(observation.isRegistrationMissing)

        report(.lateCompletion)
        XCTAssertFalse(observation.isRegistrationMissing, "The grant left the hand-off missing")
        try await EPUBSpreadViewHosting.waitUntil { registrations.capabilities.contains(capability) }
    }

    /// A read refused because another call holds the transport runs as soon as
    /// that call completes and frees it.
    func testAReadRefusedForAnOccupiedTransportRunsWhenTheSlotFrees() async throws {
        let (spreadView, _) = try await openObservedReflowableSpread()
        let observation = try XCTUnwrap(spreadView.builtLocationObservation)
        let bridge = spreadView.locatorCommandBridge
        let holder = bridge.readProgression(
            targetHREF: spreadView.viewModel.url(to: spreadView.spread.first.link),
            deadline: EPUBLocatorOperationDeadline(startingAt: bridge.deadlineScheduler.now(), budget: .seconds(5)),
            completion: { _ in }
        )
        XCTAssertEqual(holder, .started)

        observation.invalidate()
        observation.request()
        XCTAssertFalse(observation.isReading, "A read started beside the outstanding call")
        XCTAssertTrue(observation.hasObligation)

        try await EPUBSpreadViewHosting.waitUntil { observation.currentObservation != nil }
    }

    /// Native motion revokes the sample at once, whoever moved the content.
    func testANativeScrollRevokesTheAcceptedSample() async throws {
        let (spreadView, _) = try await openObservedReflowableSpread()
        let observation = try XCTUnwrap(spreadView.builtLocationObservation)
        let scrollView = spreadView.scrollView
        XCTAssertGreaterThan(scrollView.contentSize.width, scrollView.bounds.width * 2, "Setup: one page only")

        scrollView.contentOffset = CGPoint(x: scrollView.bounds.width, y: 0)

        XCTAssertNil(observation.currentObservation, "A scroll kept the accepted sample")
    }

    /// Native motion settles when a drag ends without deceleration, when the
    /// deceleration ends, or when a scrolling animation ends; a drag that will
    /// still decelerate has not settled.
    func testScrollEndCallbacksAskForAMeasurement() async throws {
        let (spreadView, _) = try await openObservedReflowableSpread()
        let observation = try XCTUnwrap(spreadView.builtLocationObservation)
        let scrollView = spreadView.scrollView

        observation.invalidate()
        spreadView.scrollViewDidEndDragging(scrollView, willDecelerate: true)
        XCTAssertFalse(observation.isReading || observation.hasObligation, "A decelerating drag asked before it settled")
        spreadView.scrollViewDidEndDecelerating(scrollView)
        XCTAssertTrue(observation.isReading || observation.hasObligation, "The deceleration's end asked for nothing")
        try await EPUBSpreadViewHosting.waitUntil { observation.currentObservation != nil && !observation.isReading }

        observation.invalidate()
        spreadView.scrollViewDidEndDragging(scrollView, willDecelerate: false)
        XCTAssertTrue(observation.isReading || observation.hasObligation, "A drag's end asked for nothing")
        try await EPUBSpreadViewHosting.waitUntil { observation.currentObservation != nil && !observation.isReading }

        observation.invalidate()
        spreadView.scrollViewDidEndScrollingAnimation(scrollView)
        XCTAssertTrue(observation.isReading || observation.hasObligation, "An animation's end asked for nothing")
    }

    // MARK: - Publication input

    /// A reflowable spread publishes exactly its accepted observation, and
    /// nothing once that observation is revoked.
    func testPublicationInputIsTheAcceptedObservation() async throws {
        let (spreadView, _) = try await openObservedReflowableSpread()
        let observation = try XCTUnwrap(spreadView.builtLocationObservation)
        let accepted = try XCTUnwrap(observation.currentObservation)

        XCTAssertEqual(spreadView.publicationInput(), EPUBSpreadPublicationInput(
            capability: accepted.sample.capability,
            stamp: accepted.stamp,
            progressions: [spreadView.spread.first.index: accepted.sample.range],
            quote: accepted.sample.quote
        ))

        observation.invalidate()
        XCTAssertNil(spreadView.publicationInput(), "A revoked observation stayed publishable")
    }

    /// Readiness alone is not publishable for a reflowable spread: it has
    /// measured nothing yet.
    func testAReadyReflowableSpreadWithoutAnAcceptedObservationPublishesNothing() async throws {
        let (spreadView, _) = try await loadObservedReflowableSpread()
        let outcome = try await initializeLoadedReflowableSpread(spreadView)
        XCTAssertEqual(outcome, .succeeded)
        try await EPUBSpreadViewHosting.waitUntil { spreadView.readiness.isCommandReady }

        XCTAssertNil(spreadView.publicationInput())
    }

    func testAnInitializationWhosePlacementJumpMissesKeepsTheSpreadHidden() async throws {
        let (spreadView, _) = try await loadObservedReflowableSpread()
        let generation = spreadView.readiness.generation
        _ = try await spreadView.webView.callAsyncJavaScript(
            """
            globalThis.__scrollWidthReads = 0;
            Object.defineProperty(document.scrollingElement, "scrollWidth", {
                get() {
                    globalThis.__scrollWidthReads += 1;
                    return 0;
                },
                configurable: true,
            });
            """,
            arguments: [:],
            in: nil,
            contentWorld: EPUBLocatorCommandBridge.contentWorld
        )

        // The unhosted WebView loaded before its spreadLoaded handler was installed.
        let hostWindow = EPUBSpreadViewHosting.host(spreadView)
        defer { hostWindow.isHidden = true }
        _ = try await spreadView.webView.callAsyncJavaScript(
            "webkit.messageHandlers.spreadLoaded.postMessage({});",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        try await EPUBSpreadViewHosting.waitUntil {
            spreadView.readiness.isCommandReady || spreadView.readiness.state == .failed(generation: generation)
        }

        let scrollWidthReads = try await spreadView.webView.callAsyncJavaScript(
            "return globalThis.__scrollWidthReads;",
            arguments: [:],
            in: nil,
            contentWorld: EPUBLocatorCommandBridge.contentWorld
        ) as? Int
        XCTAssertGreaterThan(
            try XCTUnwrap(scrollWidthReads), 0,
            "Setup: the initialization failed before its placement measured the page"
        )
        XCTAssertEqual(spreadView.readiness.state, .failed(generation: generation))
        XCTAssertEqual(spreadView.scrollView.alpha, 0, "The spread revealed itself without a proven placement")
    }

    /// A fixed spread publishes its full resources once ready, and tells its
    /// delegate so, since nothing else would.
    func testAFixedSpreadReportsItsPagesOnceReady() async throws {
        let spreadView = makeFixedSpreadView()
        let delegate = TestSpreadDelegate()
        spreadView.delegate = delegate
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
        try await EPUBSpreadViewHosting.waitForFixedResourceLoad(in: spreadView)
        try await enableAnimationFrames(in: spreadView)
        XCTAssertNil(spreadView.publicationInput(), "A loading fixed spread was publishable")
        XCTAssertEqual(delegate.pageChanges, 0)

        let outcome = try await initializeLoadedFixedSpread(spreadView)
        XCTAssertEqual(outcome, .succeeded)
        try await EPUBSpreadViewHosting.waitUntil { spreadView.readiness.isCommandReady }

        XCTAssertEqual(delegate.pageChanges, 1, "Readiness did not tell the delegate the pages changed")
        let capability = try XCTUnwrap(spreadView.readiness.currentFrameCapability)
        XCTAssertEqual(spreadView.publicationInput(), EPUBSpreadPublicationInput(
            capability: capability,
            stamp: nil,
            progressions: [spreadView.spread.first.index: 0 ... 1]
        ))
    }

    /// A ready double spread publishes each of its resources, not only the
    /// leading one.
    func testAReadyDoubleFixedSpreadPublishesBothResources() async throws {
        let fixture = makeFixture(layout: .fixed, double: true)
        let spreadView = EPUBFixedSpreadView(
            viewModel: fixture.viewModel,
            spread: fixture.spread,
            scripts: [],
            animatedLoad: false,
            stabilityBudget: Self.generousStabilityBudget
        )
        spreadView.frame = CGRect(x: 0, y: 0, width: 1200, height: 800)
        spreadView.layoutIfNeeded()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
        let capability = EPUBSpreadFrameCapability()
        let rootLease = try XCTUnwrap(spreadView.readiness.beginInitialization(
            for: spreadView.readiness.generation,
            frameCapability: capability
        ))
        spreadView.readiness.finishInitialization(rootLease, outcome: .succeeded)
        XCTAssertTrue(spreadView.readiness.isCommandReady, "Setup: the spread is not ready")

        XCTAssertEqual(spreadView.publicationInput(), EPUBSpreadPublicationInput(
            capability: capability,
            stamp: nil,
            progressions: [0: 0 ... 1, 1: 0 ... 1]
        ))
    }

    /// The stability allowance these tests build spread views with.
    ///
    /// Deliberately far wider than production's 5 s. The budget is a product
    /// decision about how long a reader waits for a page to settle; what these
    /// tests assert is the MECHANISM around it, and every one of them reaches
    /// that mechanism through a real WKWebView whose settle time is the host's
    /// to decide. Running them against the production allowance made the
    /// assertions bets on machine speed, and a loaded host lost those bets
    /// while the behaviour under test was correct (#1693). A test that wants to
    /// observe an allowance being SPENT asks for a short one explicitly.
    private nonisolated static let generousStabilityBudget = EPUBInitializationStabilityBudget(
        milliseconds: 60000,
        clock: .continuous
    )

    /// Counts stability allowances as they are minted, per purpose.
    ///
    /// Lets a test assert how many budgets a generation armed — the property
    /// "one budget, never re-armed per rung" actually claims — instead of
    /// inferring it from elapsed wall time, which measures host load as much as
    /// it measures re-arming.
    private final class StabilityBudgetMintLog: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [EPUBInitializationStabilityBudget.Purpose: Int] = [:]

        func record(_ purpose: EPUBInitializationStabilityBudget.Purpose) {
            lock.lock()
            defer { lock.unlock() }
            counts[purpose, default: 0] += 1
        }

        func count(_ purpose: EPUBInitializationStabilityBudget.Purpose) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return counts[purpose, default: 0]
        }

        /// Every allowance armed, whatever its purpose.
        ///
        /// The total is what "an initialization never re-arms per rung" has to
        /// be asserted against: a rung that re-armed would fall back through
        /// the `?? resolveInitializationStabilityDeadline(for: .ownCap)` path,
        /// so counting `.sharedInitialization` alone would miss precisely the
        /// regression this is here to catch.
        func totalCount() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return counts.values.reduce(0, +)
        }

        func describeCounts() -> String {
            lock.lock()
            defer { lock.unlock() }
            return counts
                .map { "\($0.key)=\($0.value)" }
                .sorted()
                .joined(separator: " ")
        }

        /// A budget of `milliseconds` that tallies every mint that passes
        /// through it.
        func budget(milliseconds: Int) -> EPUBInitializationStabilityBudget {
            budget(firstSharedAllowance: milliseconds, then: milliseconds)
        }

        /// A budget that hands the FIRST shared-initialization allowance
        /// `firstSharedAllowance` ms and every later one `then` ms.
        ///
        /// The two numbers answer two different needs that one number cannot.
        /// A test that wants to watch an allowance be SPENT — an unavailable
        /// stylesheet never resolves — pays that allowance in wall time, so it
        /// wants a short one. The initialization that follows must genuinely
        /// SUCCEED, and on a starved host a short allowance expires before a
        /// real WKWebView can settle, which is the machine-speed bet #1693 was
        /// about. Own caps are unaffected: they bound a hang, never a settle.
        func budget(
            firstSharedAllowance: Int,
            then laterAllowance: Int
        ) -> EPUBInitializationStabilityBudget {
            let clock = EPUBMonotonicClock.continuous
            return EPUBInitializationStabilityBudget(
                milliseconds: laterAllowance,
                clock: clock
            ) { [self] purpose in
                let isFirstShared = purpose == .sharedInitialization
                    && count(.sharedInitialization) == 0
                record(purpose)
                let milliseconds = isFirstShared ? firstSharedAllowance : laterAllowance
                return clock.now().advanced(by: .milliseconds(milliseconds))
            }
        }
    }

    private func makeReflowableSpreadView(
        scroll: Bool = false,
        scripts: [WKUserScript] = [],
        stabilityBudget: EPUBInitializationStabilityBudget = EPUBSpreadViewCommandOutcomeTests.generousStabilityBudget
    ) -> EPUBReflowableSpreadView {
        let fixture = makeFixture(layout: .reflowable, scroll: scroll)
        return EPUBReflowableSpreadView(
            viewModel: fixture.viewModel,
            spread: fixture.spread,
            scripts: scripts,
            animatedLoad: false,
            stabilityBudget: stabilityBudget
        )
    }

    private func makeFixedSpreadView(
        scripts: [WKUserScript] = [],
        stabilityBudget: EPUBInitializationStabilityBudget = EPUBSpreadViewCommandOutcomeTests.generousStabilityBudget,
        twoPages: Bool = false
    ) -> EPUBFixedSpreadView {
        let fixture = makeFixture(layout: .fixed, double: twoPages, spreadsEnabled: twoPages)
        return EPUBFixedSpreadView(
            viewModel: fixture.viewModel,
            spread: fixture.spread,
            scripts: scripts,
            animatedLoad: false,
            stabilityBudget: stabilityBudget
        )
    }

    private func makePagination(
        spreadView: EPUBSpreadView
    ) -> (PaginationView, SpreadPaginationDelegate) {
        let delegate = SpreadPaginationDelegate(spreadView: spreadView)
        let pagination = PaginationView(
            frame: CGRect(x: 0, y: 0, width: 600, height: 800),
            preloadPreviousPositionCount: 0,
            preloadNextPositionCount: 0,
            isScrollEnabled: true
        )
        pagination.delegate = delegate
        pagination.reloadAtIndex(
            0,
            location: .start,
            pageCount: 1,
            readingProgression: .ltr
        )
        return (pagination, delegate)
    }

    private func makeFixture(
        layout: ReadiumShared.Layout,
        scroll: Bool = false,
        double: Bool = false,
        spreadsEnabled: Bool = false
    ) -> (
        viewModel: EPUBNavigatorViewModel,
        spread: EPUBSpread
    ) {
        let href = RelativeURL(path: "chapter.html")!
        let secondHREF = RelativeURL(path: "facing.html")!
        let stylesheetHREF = RelativeURL(path: "late.css")!
        let link = Link(href: href.string, mediaType: .html)
        let secondLink = Link(href: secondHREF.string, mediaType: .html)
        let readingOrder = double ? [link, secondLink] : [link]
        let publication = Publication(
            manifest: Manifest(
                metadata: Metadata(title: "Spread command outcome", layout: layout),
                readingOrder: readingOrder,
                resources: [Link(href: stylesheetHREF.string, mediaType: .css)]
            ),
            container: CompositeContainer(
                SingleResourceContainer(
                    resource: DataResource(string: "<!doctype html><html><head><style>body{height:10000px}</style></head><body>Chapter</body></html>"),
                    at: href.anyURL
                ),
                SingleResourceContainer(
                    resource: DataResource(string: "<!doctype html><html><body>Facing</body></html>"),
                    at: secondHREF.anyURL
                ),
                SingleResourceContainer(
                    resource: DataResource(string: "body { letter-spacing: 0; }"),
                    at: stylesheetHREF.anyURL
                )
            )
        )
        let viewModel = EPUBNavigatorViewModel(
            publication: publication,
            readingOrder: readingOrder,
            config: .init(preferences: EPUBPreferences(scroll: scroll, spread: spreadsEnabled ? .always : nil))
        )
        if spreadsEnabled {
            // The view model enables spreads, and so the two-page wrapper, once it knows the view's size.
            viewModel.viewSizeWillChange(CGSize(width: 1200, height: 800))
        }
        let first = EPUBSpreadResource(index: 0, link: link)
        let spread: EPUBSpread = double
            ? .double(EPUBDoubleSpread(first: first, second: EPUBSpreadResource(index: 1, link: secondLink)))
            : .single(EPUBSingleSpread(resource: first))
        return (viewModel, spread)
    }

    private func enableAnimationFrames(in spreadView: EPUBSpreadView) async throws {
        _ = try await spreadView.webView.callAsyncJavaScript(
            "window.requestAnimationFrame = callback => setTimeout(() => callback(performance.now()), 0); return true;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
    }

    /// Page turns ask for a smooth scroll; this makes the page perform it at
    /// once, keeping the request itself.
    private func makeSmoothScrollsInstant(in spreadView: EPUBSpreadView) async throws {
        _ = try await spreadView.webView.callAsyncJavaScript(
            """
            const scrollBy = window.scrollBy.bind(window);
            window.scrollBy = options => scrollBy({ ...options, behavior: 'instant' });
            return true;
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
    }

    private func activeAnimationFramesUserScript() -> WKUserScript {
        WKUserScript(
            source: "window.requestAnimationFrame = callback => setTimeout(() => callback(performance.now()), 0);",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
    }

    private func installDelayedStylesheet(
        in spreadView: EPUBSpreadView,
        inChildFrame: Bool
    ) async throws {
        let result = try await spreadView.webView.callAsyncJavaScript(
            """
            const targetDocument = inChildFrame ? document.querySelector('iframe').contentDocument : document;
            const link = targetDocument.createElement('link');
            link.rel = 'stylesheet';
            link.id = 'late-stylesheet';
            targetDocument.head.append(link);
            return link.sheet === null;
            """,
            arguments: ["inChildFrame": inChildFrame],
            in: nil,
            contentWorld: .page
        ) as? Bool
        XCTAssertEqual(result, true)
    }

    /// Points the stylesheet `installDelayedStylesheet` added at `late.css` 1.5 s from now. Called
    /// just before initialization, so its wait starts with the stylesheet still pending. A clock
    /// delay: these tests make `requestAnimationFrame` a zero timeout, so a frame countdown delays
    /// nothing. `waitScope` is the global whose `isStylesheetSettled` the wait asks; it is wrapped
    /// to record whether the wait ever saw this stylesheet pending.
    private func scheduleDelayedStylesheet(
        in spreadView: EPUBSpreadView,
        inChildFrame: Bool,
        waitScope: String
    ) async throws {
        _ = try await spreadView.webView.callAsyncJavaScript(
            """
            const link = (inChildFrame ? document.querySelector('iframe').contentDocument : document).getElementById('late-stylesheet');
            const scope = window[waitScope];
            const isStylesheetSettled = scope.isStylesheetSettled;
            window.lateStylesheetSeenPending = false;
            scope.isStylesheetSettled = function (candidate, sources) {
                const settled = isStylesheetSettled.call(this, candidate, sources);
                if (candidate === link && !settled) {
                    window.lateStylesheetSeenPending = true;
                }
                return settled;
            };
            setTimeout(() => { link.href = 'late.css'; }, 1500);
            return true;
            """,
            arguments: ["inChildFrame": inChildFrame, "waitScope": waitScope],
            in: nil,
            contentWorld: .page
        )
    }

    /// The control for the late-stylesheet tests: a wait that started after the stylesheet loaded
    /// would pass them without having waited.
    private func assertWaitSawLateStylesheetPending(
        in spreadView: EPUBSpreadView,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let seenPending = try await spreadView.webView.callAsyncJavaScript(
            "return window.lateStylesheetSeenPending === true;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? Bool
        XCTAssertEqual(seenPending, true, "Setup: the wait never saw the late stylesheet pending", file: file, line: line)
    }

    /// Links a stylesheet on a host outside the publication, which the publication's
    /// Content-Security-Policy refuses without contacting the host. Waits for the refusal.
    private func installRefusedStylesheet(
        in spreadView: EPUBSpreadView,
        inChildFrame: Bool
    ) async throws {
        let refused = try await spreadView.webView.callAsyncJavaScript(
            """
            const targetDocument = inChildFrame ? document.querySelector('iframe').contentDocument : document;
            const refusal = new Promise(resolve => {
                targetDocument.addEventListener('securitypolicyviolation', event => resolve(event.blockedURI), { once: true });
                setTimeout(() => resolve(null), 10000);
            });
            const link = targetDocument.createElement('link');
            link.rel = 'stylesheet';
            link.id = 'refused-stylesheet';
            link.href = 'https://refused-stylesheet.invalid/remote.css';
            targetDocument.head.append(link);
            return await refusal;
            """,
            arguments: ["inChildFrame": inChildFrame],
            in: nil,
            contentWorld: .page
        ) as? String
        XCTAssertEqual(
            refused,
            "https://refused-stylesheet.invalid/remote.css",
            "Setup: the publication's policy did not refuse the stylesheet"
        )
    }

    /// The control for the two refused-stylesheet tests: readiness was reached without a `sheet`,
    /// not because the stylesheet settled some other way.
    private func assertRefusedStylesheetHasNoSheet(
        in spreadView: EPUBSpreadView,
        inChildFrame: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let hasNoSheet = try await spreadView.webView.callAsyncJavaScript(
            "return (inChildFrame ? document.querySelector('iframe').contentDocument : document).getElementById('refused-stylesheet').sheet === null;",
            arguments: ["inChildFrame": inChildFrame],
            in: nil,
            contentWorld: .page
        ) as? Bool
        XCTAssertEqual(hasNoSheet, true, file: file, line: line)
    }

    private func makeLayoutStabilityCheckFail(in spreadView: EPUBSpreadView) async throws {
        _ = try await spreadView.webView.callAsyncJavaScript(
            "window.requestAnimationFrame = () => { throw new Error('test layout stability failure'); }; return true;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
    }

    /// Hosts `spreadView` in a visible window and returns that window's scene, the one whose
    /// background and foreground the spread follows. Call it after initialization: a hosted spread
    /// enables its page messages and would initialize itself. Waits out the inset write the new
    /// window's safe area starts.
    private func hostInScene(_ spreadView: EPUBSpreadView) async throws -> (UIWindow, UIScene) {
        let window = EPUBSpreadViewHosting.host(spreadView)
        let scene = try XCTUnwrap(window.windowScene, "Setup: the host window has no scene")
        try await EPUBSpreadViewHosting.waitUntil { spreadView.readiness.isCommandReady }
        return (window, scene)
    }

    private func cssProbe(in spreadView: EPUBSpreadView, waitingFor expected: String? = nil) async throws -> String? {
        try await spreadView.webView.callAsyncJavaScript(
            """
            const root = document.documentElement;
            const current = () => root.dataset.cssProbe ?? '';
            if (!expected || current() === expected) return current();
            return await new Promise(resolve => {
                const observer = new MutationObserver(() => {
                    if (current() === expected) finish();
                });
                const finish = () => {
                    clearTimeout(timer);
                    observer.disconnect();
                    resolve(current());
                };
                const timer = setTimeout(finish, 10000);
                observer.observe(root, { attributeFilter: ['data-css-probe'] });
            });
            """,
            arguments: ["expected": expected as Any? ?? NSNull()],
            in: nil,
            contentWorld: .page
        ) as? String
    }

    private func blockAnimationFrames(in spreadView: EPUBSpreadView) async throws {
        _ = try await spreadView.webView.callAsyncJavaScript(
            "window.__testAnimationFrames = []; window.requestAnimationFrame = callback => { window.__testAnimationFrames.push(callback); return window.__testAnimationFrames.length; }; return true;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
    }

    private func releaseAnimationFrames(in spreadView: EPUBSpreadView) async throws {
        _ = try await spreadView.webView.callAsyncJavaScript(
            "const callbacks = window.__testAnimationFrames ?? []; window.__testAnimationFrames = []; window.requestAnimationFrame = callback => setTimeout(() => callback(performance.now()), 0); callbacks.forEach(callback => window.requestAnimationFrame(callback)); return true;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
    }

    private func initializeReflowableSpread(
        _ spreadView: EPUBReflowableSpreadView
    ) async throws {
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
        try await enableAnimationFrames(in: spreadView)
        let outcome = try await initializeLoadedReflowableSpread(spreadView)
        XCTAssertEqual(outcome, .succeeded)
        try await EPUBSpreadViewHosting.waitUntil { spreadView.readiness.isCommandReady }
    }

    /// A reflowable spread whose document has loaded, reporting to a delegate
    /// that counts its page changes.
    private func loadObservedReflowableSpread() async throws -> (EPUBReflowableSpreadView, TestSpreadDelegate) {
        let spreadView = makeReflowableSpreadView()
        let delegate = TestSpreadDelegate()
        spreadView.delegate = delegate
        spreadView.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        spreadView.layoutIfNeeded()
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
        try await enableAnimationFrames(in: spreadView)
        return (spreadView, delegate)
    }

    /// A ready, registered spread whose observation has accepted a sample and
    /// has no read or obligation left.
    private func openObservedReflowableSpread() async throws -> (EPUBReflowableSpreadView, TestSpreadDelegate) {
        let (spreadView, delegate) = try await loadObservedReflowableSpread()
        let capability = EPUBSpreadFrameCapability()
        let outcome = try await initializeLoadedReflowableSpread(spreadView, frameCapability: capability)
        XCTAssertEqual(outcome, .succeeded)
        try await EPUBSpreadViewHosting.waitUntil { spreadView.readiness.isCommandReady }
        spreadView.locatorCommandBridge.setFrameCapability(capability)
        let observation = try XCTUnwrap(spreadView.builtLocationObservation)
        try await EPUBSpreadViewHosting.waitUntil {
            observation.currentObservation != nil && !observation.hasObligation && !observation.isReading
        }
        return (spreadView, delegate)
    }

    /// The fixture opens at its start, on the first of several pages. The
    /// range is the one published when the delegate first heard of a page
    /// change after its first `reportsBefore` reports.
    private func assertReportsTheMeasuredStart(
        of spreadView: EPUBReflowableSpreadView,
        to delegate: TestSpreadDelegate,
        under capability: EPUBSpreadFrameCapability,
        after reportsBefore: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let accepted = try XCTUnwrap(spreadView.builtLocationObservation?.currentObservation, file: file, line: line)
        XCTAssertEqual(accepted.sample.capability, capability, file: file, line: line)
        let firstReport = try XCTUnwrap(
            delegate.reportedRanges.dropFirst(reportsBefore).first,
            "The spread reported no page change",
            file: file,
            line: line
        )
        let reported = try XCTUnwrap(
            firstReport,
            "The spread had nothing to publish when it reported its page change",
            file: file,
            line: line
        )
        XCTAssertEqual(reported, accepted.sample.range, "The spread publishes something it did not measure", file: file, line: line)
        XCTAssertEqual(reported.lowerBound, 0, file: file, line: line)
        XCTAssertGreaterThan(reported.upperBound, 0, file: file, line: line)
        XCTAssertLessThan(reported.upperBound, 1, file: file, line: line)
    }

    private func initializeLoadedReflowableSpread(
        _ spreadView: EPUBReflowableSpreadView,
        frameCapability: EPUBSpreadFrameCapability = EPUBSpreadFrameCapability()
    ) async throws -> EPUBSpreadReadiness.InitializationOutcome {
        let generation = spreadView.readiness.generation
        let rootLease = try XCTUnwrap(spreadView.readiness.beginInitialization(
            for: generation,
            frameCapability: frameCapability
        ))
        spreadView.applySettings()
        let outcome = await spreadView.initializeSpread()
        spreadView.readiness.finishInitialization(rootLease, outcome: outcome)
        return outcome
    }

    private func initializeLoadedFixedSpread(
        _ spreadView: EPUBFixedSpreadView
    ) async throws -> EPUBSpreadReadiness.InitializationOutcome {
        try await EPUBSpreadViewHosting.waitForDocumentLoad(in: spreadView)
        try await EPUBSpreadViewHosting.waitForFixedResourceLoad(in: spreadView)
        let generation = spreadView.readiness.generation
        let rootLease = try XCTUnwrap(spreadView.readiness.beginInitialization(
            for: generation,
            frameCapability: EPUBSpreadFrameCapability()
        ))
        let outcome = await spreadView.initializeSpread()
        spreadView.readiness.finishInitialization(rootLease, outcome: outcome)
        return outcome
    }

    /// Asserts the terminal disposition a genuinely failed — or unacknowledged
    /// cancelled — command must land in: the spread is no longer command-ready
    /// AND its frame-document capability is revoked, so no late frame can still
    /// be selected as the command target.
    ///
    /// The state case is `.failed`, not `.unavailable`: a current-generation
    /// failure is held distinctly from a teardown so callers can tell a genuine
    /// miss from an interruption. Both revoke identically — `.failed` admits no
    /// lease, mutation, or initialization, so readiness cannot be republished
    /// without a fresh load. Asserting the case is what pins that distinction:
    /// it goes red if a failure path reverts to invalidating the generation.
    ///
    /// Neither projection can fail independently today: `isCommandReady` and
    /// `currentFrameCapability` are both switches over the same `state`, and
    /// both return the negative for `.failed`. Letting a failed generation keep
    /// its capability would take two coordinated edits — that property's
    /// `.failed` arm AND `fail(ifCurrent:)`, which already clears the field. So
    /// they are defense in depth and a legible failure message, not independent
    /// catches; do not cite them as proof the capability is separately checked.
    ///
    /// The expected generation is pinned by the caller. Four sites read it from
    /// readiness before the failure lands; the synchronous page-turn script
    /// failure has no such window, so that site derives it from the single
    /// advance `beginMutation()` makes. Matching it here prevents an
    /// invalidate-then-fail regression from passing merely because it still
    /// lands in `.failed` with a newer identity.
    private func assertCommandCapabilityRevoked(
        in spreadView: EPUBSpreadView,
        expectedGeneration: EPUBSpreadReadiness.Generation,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertFalse(
            spreadView.readiness.isCommandReady,
            message,
            file: file,
            line: line
        )
        XCTAssertNil(
            spreadView.readiness.currentFrameCapability,
            message,
            file: file,
            line: line
        )
        guard case let .failed(actualGeneration) = spreadView.readiness.state else {
            return XCTFail(
                "\(message) — state=\(spreadView.readiness.state)",
                file: file,
                line: line
            )
        }
        XCTAssertEqual(
            actualGeneration,
            expectedGeneration,
            "\(message) — failed generation changed",
            file: file,
            line: line
        )
    }
}

@MainActor
private final class ReflowablePaginationDelegate: PaginationViewDelegate {
    let spreadView: EPUBReflowableSpreadView
    private(set) var updateCount = 0

    init(spreadView: EPUBReflowableSpreadView) {
        self.spreadView = spreadView
    }

    func paginationView(
        _ paginationView: PaginationView,
        pageViewAtIndex index: Int
    ) -> (UIView & PageView)? {
        index == 0 ? spreadView : nil
    }

    func paginationViewDidUpdateViews(_ paginationView: PaginationView) {
        updateCount += 1
    }

    func paginationView(
        _ paginationView: PaginationView,
        positionCountAtIndex index: Int
    ) -> Int {
        1
    }
}

@MainActor
private final class SpreadPaginationDelegate: PaginationViewDelegate {
    let spreadView: EPUBSpreadView

    init(spreadView: EPUBSpreadView) {
        self.spreadView = spreadView
    }

    func paginationView(
        _ paginationView: PaginationView,
        pageViewAtIndex index: Int
    ) -> (UIView & PageView)? {
        index == 0 ? spreadView : nil
    }

    func paginationViewDidUpdateViews(_ paginationView: PaginationView) {}

    func paginationView(
        _ paginationView: PaginationView,
        positionCountAtIndex index: Int
    ) -> Int {
        1
    }
}

@MainActor
private final class TestSpreadDelegate: @preconcurrency EPUBSpreadViewDelegate {
    var navigationInputs = 0
    func spreadViewWillBeginUserNavigation(_ spreadView: EPUBSpreadView) {
        navigationInputs += 1
    }

    var contentInset: UIEdgeInsets = .zero

    func spreadViewContentInset(_ spreadView: EPUBSpreadView) -> UIEdgeInsets {
        contentInset
    }

    func spreadViewDidLoad(_ spreadView: EPUBSpreadView) async {}
    func spreadView(_ spreadView: EPUBSpreadView, didTapOnExternalURL url: URL) {}
    func spreadView(_ spreadView: EPUBSpreadView, didTapOnInternalLink href: String, clickEvent: ClickEvent?) {}
    func spreadView(_ spreadView: EPUBSpreadView, didActivateDecoration id: Decoration.Id, inGroup group: DecorationGroup, frame: CGRect?, point: CGPoint?) {}
    func spreadView(_ spreadView: EPUBSpreadView, didActivateImageAt url: URL, altText: String?, caption: String?, attribution: String?) {}
    func spreadView(_ spreadView: EPUBSpreadView, selectionDidChange text: Locator.Text?, in resource: ReadingOrder.Index?, frame: CGRect, domRange: DOMRange?) {}
    var pageChanges = 0
    /// The first resource's published range at each page change, in order;
    /// `nil` when the spread had nothing to publish.
    private(set) var reportedRanges: [ClosedRange<Double>?] = []
    func spreadViewPagesDidChange(_ spreadView: EPUBSpreadView) {
        pageChanges += 1
        reportedRanges.append(spreadView.publicationInput()?.progressions[spreadView.spread.first.index])
    }

    func spreadView(_ spreadView: EPUBSpreadView, present viewController: UIViewController) {}
    func spreadView(_ spreadView: EPUBSpreadView, didReceive event: PointerEvent) {}
    func spreadView(_ spreadView: EPUBSpreadView, didReceive event: KeyEvent) {}
    func spreadViewDidTerminate() {}
}

/// Counts the freed-slot wake-ups a bridge reports, then hands every transport
/// event to the hook the spread installed, so the spread still hears them.
@MainActor
private final class FreedSlotRecorder {
    private(set) var count = 0

    init(_ bridge: EPUBLocatorCommandBridge) {
        let installed = bridge.onLocationTransportEvent
        bridge.onLocationTransportEvent = { [weak self] event in
            if event == .slotAvailable {
                self?.count += 1
            }
            installed?(event)
        }
    }
}

/// Records the capabilities a bridge reports registered, then hands each to
/// the hook the spread installed, so the spread still hears them.
@MainActor
private final class RegistrationRecorder {
    private(set) var capabilities: [EPUBSpreadFrameCapability] = []

    init(_ bridge: EPUBLocatorCommandBridge) {
        let installed = bridge.onFrameRegistered
        bridge.onFrameRegistered = { [weak self] capability in
            self?.capabilities.append(capability)
            installed?(capability)
        }
    }
}

@MainActor
private final class NavigationInputDelegate: EPUBNavigatorDelegate {
    var inputs = 0
    func navigatorWillBeginUserNavigation(_ navigator: EPUBNavigatorViewController) {
        inputs += 1
    }

    func navigator(_ navigator: Navigator, presentError error: NavigatorError) {}
}

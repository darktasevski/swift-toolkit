//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumShared
import UIKit
import WebKit

/// A view rendering a spread of resources with a fixed layout.
final class EPUBFixedSpreadView: EPUBSpreadView {
    private struct LayoutConfiguration: Equatable {
        let viewportSize: CGSize
        let insets: UIEdgeInsets
        let fit: String
    }

    /// Generation whose host wrapper has completed its one bootstrap.
    private var wrapperBootstrapGeneration: EPUBSpreadReadiness.Generation?
    /// URL to load in the iframe once the wrapper page is loaded.
    private var urlToLoad: URL?
    private var layoutMutation: EPUBLatestMutation<LayoutConfiguration>?
    private var layoutTask: Task<Void, Never>?
    private var bootstrapTask: Task<Void, Never>?

    private static let fixedScript = loadScript(named: "readium-fixed")

    required init(
        viewModel: EPUBNavigatorViewModel,
        spread: EPUBSpread,
        scripts: [WKUserScript],
        animatedLoad: Bool,
        stabilityBudget: EPUBInitializationStabilityBudget = .production
    ) {
        var scripts = scripts
        scripts.append(WKUserScript(source: Self.fixedScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))

        super.init(
            viewModel: viewModel,
            spread: spread,
            scripts: scripts,
            animatedLoad: animatedLoad,
            stabilityBudget: stabilityBudget
        )
    }

    override func setupWebView() {
        super.setupWebView()

        // Used to center the web view's content. Since the web view is centered by changing its frame directly, unclipping its bounds allows to see the overflowing content when zooming in.
        webView.clipsToBounds = false
        scrollView.clipsToBounds = false
        clipsToBounds = true

        // Required to have the page centered when zooming out. It also feels more natural.
        scrollView.bounces = true

        // Makes sure that we can see the superview's background color behind the iframe.
        webView.isOpaque = false
        webView.backgroundColor = UIColor.clear
        scrollView.backgroundColor = UIColor.clear

        // Loads the wrapper page into the web view.
        let spreadFile = "fxl-spread-\(viewModel.spreadEnabled ? "two" : "one")"
        if
            let wrapperPageURL = Bundle.module.url(forResource: spreadFile, withExtension: "html", subdirectory: "Assets"),
            var wrapperPage = try? String(contentsOf: wrapperPageURL, encoding: .utf8)
        {
            wrapperPage = wrapperPage.replacingOccurrences(
                of: "{{ASSETS_URL}}",
                with: viewModel.assetsBaseURL.string
            )

            // The publication's base URL is used to make sure we can access the resources through the iframe with JavaScript.
            issueMainFrameLoad(of: viewModel.publicationBaseURL.anyURL) {
                webView.loadHTMLString(
                    wrapperPage,
                    baseURL: viewModel.publicationBaseURL.url
                )
            }
        }
    }

    override func mainFrameLoadDidBegin(
        _ generation: EPUBSpreadReadiness.Generation
    ) {
        wrapperBootstrapGeneration = nil
        bootstrapTask?.cancel()
        bootstrapTask = nil
        layoutTask?.cancel()
        layoutTask = nil
    }

    override func clear() {
        bootstrapTask?.cancel()
        bootstrapTask = nil
        layoutTask?.cancel()
        layoutTask = nil
        super.clear()
    }

    /// A fixed spread's pages are publishable once it is ready, and nothing
    /// else tells the navigator so.
    override func readinessDidChange(_ state: EPUBSpreadReadiness.State) {
        if case .ready = state {
            delegate?.spreadViewPagesDidChange(self)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutSpread()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        layoutSpread()
    }

    /// Layouts the resource to fit its content in the bounds.
    private func layoutSpread() {
        guard wrapperBootstrapGeneration == readiness.generation else {
            return
        }

        var insets = delegate?.spreadViewContentInset(self) ?? .zero

        // Use the same insets on the left and right side (the largest one) to
        // keep the pages centered on the screen even if the notches are not
        // symmetrical.
        let horizontalInsets = max(insets.left, insets.right)
        insets.left = horizontalInsets
        insets.right = horizontalInsets

        let viewportSize = bounds.inset(by: insets).size
        let fitString = viewModel.settings.fit.rawValue
        let configuration = LayoutConfiguration(
            viewportSize: viewportSize,
            insets: insets,
            fit: fitString
        )
        guard configuration != layoutMutation?.latestValue else {
            return
        }
        if let layoutMutation {
            layoutMutation.update(configuration)
        } else {
            layoutMutation = EPUBLatestMutation(initialValue: configuration)
        }

        guard readiness.isCommandReady else {
            return
        }

        guard let writerLease = readiness.acquirePositionWriter() else {
            return
        }
        let predecessor = layoutTask
        predecessor?.cancel()
        layoutTask = Task { @MainActor [weak self] in
            await predecessor?.value
            guard let self else { return }
            let outcome: EPUBSpreadReadiness.MutationOutcome
            if Task.isCancelled {
                outcome = .superseded
            } else if await self.applyLatestLayout() {
                outcome = .succeeded
            } else {
                outcome = Task.isCancelled ? .superseded : .failed
            }
            self.readiness.finishMutation(writerLease, outcome: outcome)
        }
    }

    private func viewportScript(for configuration: LayoutConfiguration) -> String {
        """
        spread.setViewport(
            {'width': \(Int(configuration.viewportSize.width)), 'height': \(Int(configuration.viewportSize.height))},
            {'top': \(Int(configuration.insets.top)), 'left': \(Int(configuration.insets.left)), 'bottom': \(Int(configuration.insets.bottom)), 'right': \(Int(configuration.insets.right))},
            '\(configuration.fit)'
        );
        """
    }

    private func applyLatestLayout(
        stabilityDeadline: ContinuousClock.Instant? = nil
    ) async -> Bool {
        guard let layoutMutation else { return false }
        // Resolved once and shared by both stages. Letting each stage mint its own
        // `.ownCap` would hand the stability wait a fresh allowance after the viewport
        // call had already spent time — the re-arming that
        // `EPUBLocatorOperationDeadline` exists to make impossible.
        let deadline = stabilityDeadline ?? resolveInitializationStabilityDeadline(for: .ownCap)
        return await layoutMutation.applyLatest { [weak self] configuration in
            guard let self else { return false }
            guard await self.evaluateViewport(configuration, until: deadline) else { return false }
            return await self.waitForFixedLayoutStability(until: deadline)
        }
    }

    private func evaluateViewport(
        _ configuration: LayoutConfiguration,
        until deadline: ContinuousClock.Instant
    ) async -> Bool {
        do {
            // Watchdogged for the same reason the stability waits are: this runs under a writer
            // lease, and `evaluateJavaScript`'s completion handler is called by WebKit — a wedged
            // content process simply never calls it, stranding the lease so readiness never
            // publishes `.ready` and the spread stays hidden.
            return try await EPUBLocatorCommandWatchdog.run(
                until: EPUBLocatorOperationDeadline(expiringAt: deadline),
                clock: stabilityBudget.clock
            ) { [weak self] in
                guard let self else { return false }
                return await withCheckedContinuation { continuation in
                    self.webView.evaluateJavaScript(self.viewportScript(for: configuration)) { _, error in
                        if let error {
                            EPUBPageWorldLog.report(.fixedViewportFailed, withholding: error)
                            continuation.resume(returning: false)
                        } else {
                            continuation.resume(returning: true)
                        }
                    }
                }
            }
        } catch is EPUBLocatorCommandWatchdog.Expired {
            // Reported apart from a WebKit-signalled failure: one is a page that answered, one is
            // a page that stopped answering. The completion-handler arm above already returned
            // `false` for the former, so only this arm is new information.
            log(.warning, "Fixed viewport abandoned: deadline elapsed with the call suspended")
            return false
        } catch {
            // Unreachable today — the operation resolves its continuation with a `Bool` and never
            // throws, so `Expired` is the only verdict `run` can rethrow. Named rather than
            // collapsed into the arm above so a future throwing operation is not silently
            // misreported as a deadline expiry.
            EPUBPageWorldLog.report(.fixedViewportOperationFailed, withholding: error)
            return false
        }
    }

    private func waitForFixedLayoutStability(
        until deadline: ContinuousClock.Instant? = nil
    ) async -> Bool {
        let generation = readiness.generation
        guard case .documentAvailable = await readiness.waitForDocumentAvailability(for: generation) else {
            return false
        }

        let deadline = deadline ?? resolveInitializationStabilityDeadline(for: .ownCap)
        let remainingMilliseconds = stabilityBudget.remainingMilliseconds(until: deadline)
        guard remainingMilliseconds > 0 else { return false }

        do {
            // See the reflowable twin: the script's `performance.now()` budget cannot expire a
            // script that is not running, and this runs under a writer lease whose stranding
            // leaves the spread permanently hidden.
            let result = try await EPUBLocatorCommandWatchdog.run(
                until: EPUBLocatorOperationDeadline(expiringAt: deadline),
                clock: stabilityBudget.clock
            ) { [webView, publicationStylesheetSources] in
                try await webView.callAsyncJavaScript(
                    """
                    const absoluteDeadline = performance.now() + deadlineMilliseconds;
                    const beforeDeadline = () => performance.now() < absoluteDeadline;
                    const nextFrame = () => new Promise(resolve => requestAnimationFrame(resolve));
                    const cappedWait = new Promise(resolve => {
                        setTimeout(() => resolve(false), Math.max(0, absoluteDeadline - performance.now()));
                    });
                    // A stylesheet the publication's Content-Security-Policy refuses never gets a
                    // sheet, yet its load is over.
                    const policyRefuses = link => {
                        if (stylesheetSources === null) {
                            return false;
                        }
                        try {
                            return !stylesheetSources.includes(new URL(link.href).protocol);
                        } catch {
                            return false;
                        }
                    };
                    const stylesheetSettled = link => link.sheet !== null || policyRefuses(link);
                    const currentFramesAndDocuments = () => {
                        const frames = Array.from(document.querySelectorAll('iframe'));
                        const documents = frames.map(frame => frame.contentDocument);
                        if (frames.length === 0 || documents.some(child => child === null)) {
                            return null;
                        }
                        return {frames, documents};
                    };
                    const stabilityWork = async () => {
                        var loaded;
                        while (beforeDeadline()) {
                            loaded = currentFramesAndDocuments();
                            if (loaded && loaded.documents.every(child => {
                                const links = Array.from(child.querySelectorAll('link[rel~="stylesheet"]'));
                                return links.every(stylesheetSettled);
                            })) {
                                break;
                            }
                            await nextFrame();
                        }
                        if (!loaded || !beforeDeadline()) {
                            return false;
                        }
                        await Promise.all(loaded.documents.map(child => child.fonts?.ready));
                        if (!beforeDeadline()) {
                            return false;
                        }

                        var previous = null;
                        var stableFrames = 0;
                        for (let frameIndex = 0; frameIndex < 12 && stableFrames < 2 && beforeDeadline(); frameIndex += 1) {
                            await nextFrame();
                            loaded = currentFramesAndDocuments();
                            if (!loaded) {
                                return false;
                            }
                            const current = loaded.frames.flatMap((frame, index) => {
                                const child = loaded.documents[index];
                                const rect = frame.getBoundingClientRect();
                                return [
                                    rect.width,
                                    rect.height,
                                    child.documentElement.scrollWidth,
                                    child.documentElement.scrollHeight,
                                    child.body?.scrollWidth ?? 0,
                                    child.body?.scrollHeight ?? 0,
                                ];
                            });
                            if (previous !== null && current.every((value, index) => value === previous[index])) {
                                stableFrames += 1;
                            } else {
                                stableFrames = 0;
                            }
                            previous = current;
                        }
                        return stableFrames >= 2;
                    };
                    return await Promise.race([stabilityWork(), cappedWait]);
                    """,
                    arguments: [
                        "deadlineMilliseconds": remainingMilliseconds,
                        "stylesheetSources": Self.stylesheetSourcesArgument(publicationStylesheetSources),
                    ],
                    in: nil,
                    contentWorld: .page
                )
            }
            return
                !Task.isCancelled &&
                generation == readiness.generation &&
                result as? Bool == true
        } catch is EPUBLocatorCommandWatchdog.Expired {
            log(.warning, "Fixed layout stability abandoned: deadline elapsed with the call suspended")
            return false
        } catch is CancellationError {
            return false
        } catch {
            EPUBPageWorldLog.report(.fixedLayoutStabilityFailed, withholding: error)
            return false
        }
    }

    private var fixedQuote: (capability: EPUBSpreadFrameCapability, quote: EPUBPositionQuote?)?

    override func publicationInput() -> EPUBSpreadPublicationInput? {
        guard var input = super.publicationInput() else { return nil }
        if fixedQuote?.capability == input.capability {
            input.quote = fixedQuote?.quote
        }
        return input
    }

    override func initializeSpread() async -> EPUBSpreadReadiness.InitializationOutcome {
        let generation = readiness.generation
        guard let layoutLease = readiness.acquireWriterLease(for: generation) else {
            return .failed
        }
        let stabilityDeadline = resolveInitializationStabilityDeadline(for: .sharedInitialization)
        let succeeded = await applyLatestLayout(stabilityDeadline: stabilityDeadline)
        if succeeded, let capability = readiness.currentFrameCapability {
            let quote = await locatorCommandBridge.fixedPositionQuote(
                href: spread.first.link.url(), capability: capability,
                until: EPUBLocatorOperationDeadline(expiringAt: stabilityDeadline)
            )
            if generation == readiness.generation, capability == readiness.currentFrameCapability {
                fixedQuote = (capability, quote)
            }
        }
        readiness.finishInitialization(
            layoutLease,
            outcome: succeeded ? .succeeded : .failed
        )
        return succeeded ? .succeeded : .failed
    }

    override func loadSpread() {
        guard wrapperBootstrapGeneration == readiness.generation else {
            return
        }
        // We call this directly on the web view on purpose, because this needs
        // to be executed before the spread is loaded.
        let spreadJSON = spread.jsonString(
            forBaseURL: viewModel.publicationBaseURL,
            readingProgression: viewModel.readingProgression
        )
        webView.evaluateJavaScript("spread.load(\(spreadJSON));")
    }

    override func evaluateScript(_ script: String, inHREF href: AnyURL? = nil) async -> Result<Any, any Error> {
        let href = href?.string ?? ""
        let script = "spread.eval('\(href)', `\(script.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "`", with: "\\`"))`);"
        return await super.evaluateScript(script)
    }

    override func convertPointToNavigatorSpace(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: point.x * scrollView.zoomScale - scrollView.contentOffset.x + webView.frame.minX,
            y: point.y * scrollView.zoomScale - scrollView.contentOffset.y + webView.frame.minY
        )
    }

    override func convertRectToNavigatorSpace(_ rect: CGRect) -> CGRect {
        var rect = rect
        rect.origin = convertPointToNavigatorSpace(rect.origin)
        rect.size = CGSize(
            width: rect.width * scrollView.zoomScale,
            height: rect.height * scrollView.zoomScale
        )
        return rect
    }

    override func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        super.webView(webView, didFinish: navigation)

        guard
            let generation = currentMainFrameGeneration(for: navigation),
            wrapperBootstrapGeneration != generation
        else {
            return
        }

        wrapperBootstrapGeneration = generation
        layoutSpread()
        bootstrapTask?.cancel()
        bootstrapTask = Task { @MainActor [weak self] in
            guard let self, let layoutMutation else { return }
            // The wrapper bootstrap holds no writer lease, but a hang here is just as terminal:
            // `loadSpread()` is what follows, so a viewport call that never returns means the
            // spread never loads at all.
            let deadline = resolveInitializationStabilityDeadline(for: .ownCap)
            let succeeded = await layoutMutation.applyLatest { [weak self] configuration in
                guard let self else { return false }
                return await self.evaluateViewport(configuration, until: deadline)
            }
            guard
                succeeded,
                !Task.isCancelled,
                self.readiness.generation == generation,
                self.wrapperBootstrapGeneration == generation
            else {
                if !Task.isCancelled,
                   self.wrapperBootstrapGeneration == generation,
                   self.readiness.fail(ifCurrent: generation)
                {
                    self.locatorCommandBridge.invalidateDocument()
                }
                return
            }
            self.loadSpread()
        }
    }

    // MARK: - Location and progression

    override func go(
        to location: PageLocation,
        animated: Bool
    ) async -> PageCommandOutcome {
        // Fixed layout resources are always fully visible so we don't use the
        // location.
        let generation = readiness.generation
        switch await Self.readinessGateDisposition(
            for: readiness.waitForCommandReadiness(for: generation)
        ) {
        case .proceed:
            return .succeeded
        case .cancelled:
            return .cancelled
        case .failed:
            return .failed
        }
    }
}

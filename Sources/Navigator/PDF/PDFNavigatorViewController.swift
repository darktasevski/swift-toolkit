//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Combine
import Foundation
import PDFKit
import ReadiumShared
import UIKit

public protocol PDFNavigatorDelegate: VisualNavigatorDelegate,
    SelectableNavigatorDelegate, ViewportObservingNavigatorDelegate
{
    /// Called after the `PDFDocumentView` is created.
    ///
    /// Override to customize its behavior.
    func navigator(_ navigator: PDFNavigatorViewController, setupPDFView view: PDFDocumentView)
}

public extension PDFNavigatorDelegate {
    func navigator(_ navigator: PDFNavigatorViewController, setupPDFView view: PDFDocumentView) {}
}

/// A view controller used to render a PDF `Publication`.
open class PDFNavigatorViewController:
    InputObservableViewController,
    VisualNavigator, ViewportObservingNavigator, SelectableNavigator,
    Configurable, Loggable
{
    public struct Configuration {
        /// Initial set of setting preferences.
        public var preferences: PDFPreferences

        /// Provides default fallback values and ranges for the user settings.
        public var defaults: PDFDefaults

        /// Editing actions which will be displayed in the default text selection menu.
        ///
        /// The default set of editing actions is `EditingAction.defaultActions`.
        public var editingActions: [EditingAction]

        /// Controls custom action routing behavior for PDF text selection menus.
        ///
        /// When `true`, custom editing actions (created via `EditingAction(title:action:)`)
        /// will be routed up the responder chain to the parent view controller instead of
        /// being handled by PDFKit's PDFView. This is necessary for custom actions like
        /// "Highlight" to work properly, especially on iOS 16+ where they need to reach
        /// the view controller implementing the action.
        ///
        /// **Default**: `true` when custom actions are present, `false` otherwise.
        ///
        /// Set to `false` if you want to handle actions within the PDFView itself or
        /// need the legacy behavior.
        public var enableCustomActionRouting: Bool

        /// Controls whether to prevent PDFKit's default annotation context menu on iOS 16+.
        ///
        /// When `true`, blocks `UIEditMenuInteraction` instances that PDFKit automatically
        /// adds for showing annotation context menus (e.g., when tapping existing highlights).
        /// This is useful when you want to provide your own custom annotation UI.
        ///
        /// **Default**: `false` (preserves PDFKit's default annotation menus).
        ///
        /// Set to `true` if you're implementing custom annotation management and want to
        /// prevent PDFKit's built-in annotation menus from appearing.
        public var preventDefaultAnnotationMenu: Bool

        /// Receives selection text after the publication's copy rights authorize it.
        /// When `nil`, the navigator writes to the system pasteboard directly.
        public var copySelection: (@MainActor @Sendable (String) -> Void)?

        public init(
            preferences: PDFPreferences = PDFPreferences(),
            defaults: PDFDefaults = PDFDefaults(),
            editingActions: [EditingAction] = EditingAction.defaultActions,
            enableCustomActionRouting: Bool? = nil,
            preventDefaultAnnotationMenu: Bool = false,
            copySelection: (@MainActor @Sendable (String) -> Void)? = nil
        ) {
            self.preferences = preferences
            self.defaults = defaults
            self.editingActions = editingActions

            // Default to true if there are custom actions, false otherwise
            if let enableCustomActionRouting = enableCustomActionRouting {
                self.enableCustomActionRouting = enableCustomActionRouting
            } else {
                self.enableCustomActionRouting = editingActions.contains { action in
                    guard case .custom = action.kind else { return false }
                    return true
                }
            }

            self.preventDefaultAnnotationMenu = preventDefaultAnnotationMenu
            self.copySelection = copySelection
        }
    }

    enum Error: Swift.Error {
        /// The provided publication is restricted. Check that any DRM was
        /// properly unlocked using a Content Protection.
        case publicationRestricted

        case openPDFFailed
    }

    public weak var delegate: PDFNavigatorDelegate?
    public private(set) var pdfView: PDFDocumentView?
    private var pdfViewDefaultBackgroundColor: UIColor!

    public let publication: Publication
    private let initialLocation: Locator?
    private let config: Configuration
    private let editingActions: EditingActionsController
    /// Reading order index of the current resource.
    private var currentResourceIndex: Int?

    // Holds a reference to make sure they are not garbage-collected.
    private var tapGestureController: PDFTapGestureController?
    private var clickGestureController: PDFTapGestureController?
    private var swipeLeftGestureRecognizer: UISwipeGestureRecognizer?
    private var swipeRightGestureRecognizer: UISwipeGestureRecognizer?

    public init(
        publication: Publication,
        initialLocation: Locator?,
        config: Configuration = .init(),
        delegate: PDFNavigatorDelegate? = nil
    ) throws {
        guard !publication.isRestricted else {
            throw Error.publicationRestricted
        }

        self.publication = publication
        self.initialLocation = initialLocation
        self.config = config
        self.delegate = delegate
        editingActions = EditingActionsController(
            actions: config.editingActions,
            publication: publication,
            copySelection: config.copySelection
        )

        settings = PDFSettings(
            preferences: config.preferences,
            defaults: config.defaults,
            metadata: publication.metadata
        )

        super.init(nibName: nil, bundle: nil)

        editingActions.delegate = self
    }

    @available(*, deprecated, message: "The httpServer is not needed anymore.")
    public convenience init(
        publication: Publication,
        initialLocation: Locator?,
        config: Configuration = .init(),
        delegate: PDFNavigatorDelegate? = nil,
        httpServer: HTTPServer?
    ) throws {
        try self.init(publication: publication, initialLocation: initialLocation, config: config, delegate: delegate)
    }

    @available(*, unavailable)
    public required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override open func viewDidLoad() {
        super.viewDidLoad()

        Task {
            try? await didLoadPositions(publication.positionsByReadingOrder().get())
            resetPDFView(at: initialLocation)
        }
    }

    private var positionsByReadingOrder: [[Locator]]?

    private func didLoadPositions(_ positions: [[Locator]]?) {
        positionsByReadingOrder = positions ?? []
    }

    override open func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        // Hack to layout properly the first page when opening the PDF.
        if let pdfView = pdfView {
            pdfView.scaleFactor = pdfView.minScaleFactor
            if let page = pdfView.currentPage {
                pdfView.go(to: page.bounds(for: pdfView.displayBox), on: page)
            }
        }
    }

    override open func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)

        if let pdfView = pdfView {
            // Makes sure that the PDF is always properly scaled when rotating
            // the screen, if the user didn't set a custom zoom.
            let isAtScaleFactor = pdfView.isAtScaleFactor(for: settings.fit)

            coordinator.animate(alongsideTransition: { _ in
                self.updateScaleFactors(zoomToFit: isAtScaleFactor)

                // Reset the PDF view to update the spread if needed.
                if self.settings.spread == .auto {
                    self.resetPDFView(at: self.currentLocation)
                }
            })
        }
    }

    @available(iOS 13.0, *)
    override open func buildMenu(with builder: UIMenuBuilder) {
        editingActions.buildMenu(with: builder)
        super.buildMenu(with: builder)
    }

    private var resetTask: Task<Void, Never>? {
        willSet {
            resetTask?.cancel()
        }
    }

    private func resetPDFView(at locator: Locator?) {
        guard isViewLoaded else {
            return
        }

        resetTask = Task {
            await _resetPDFView(at: locator)
        }
    }

    private func _resetPDFView(at locator: Locator?) async {
        if let pdfView = pdfView {
            pdfView.removeFromSuperview()
            NotificationCenter.default.removeObserver(self)
        }

        currentResourceIndex = nil
        viewport = nil
        let pdfView = PDFDocumentView(
            frame: view.bounds,
            editingActions: editingActions,
            documentViewDelegate: self,
            enableCustomActionRouting: config.enableCustomActionRouting,
            preventDefaultAnnotationMenu: config.preventDefaultAnnotationMenu
        )
        self.pdfView = pdfView
        pdfView.delegate = self
        pdfView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(pdfView)

        // The loading indicator may have been added before viewDidLoad fired (e.g. go(to:)
        // called immediately after init). Re-stack it above the newly inserted PDFView.
        if let indicator = loadingIndicator {
            view.bringSubviewToFront(indicator)
        }

        tapGestureController = PDFTapGestureController(
            pdfView: pdfView,
            touchTypes: [.direct, .indirect],
            target: self,
            action: #selector(didTap)
        )
        clickGestureController = PDFTapGestureController(
            pdfView: pdfView,
            touchTypes: [.indirectPointer],
            target: self,
            action: #selector(didClick)
        )
        swipeLeftGestureRecognizer = recognizeSwipe(in: pdfView, direction: .left)
        swipeRightGestureRecognizer = recognizeSwipe(in: pdfView, direction: .right)

        apply(settings: settings, to: pdfView)
        delegate?.navigator(self, setupPDFView: pdfView)

        NotificationCenter.default.addObserver(self, selector: #selector(pageDidChange), name: .PDFViewPageChanged, object: pdfView)
        NotificationCenter.default.addObserver(self, selector: #selector(visiblePagesDidChange), name: .PDFViewVisiblePagesChanged, object: pdfView)
        NotificationCenter.default.addObserver(self, selector: #selector(selectionDidChange), name: .PDFViewSelectionChanged, object: pdfView)
        NotificationCenter.default.addObserver(self, selector: #selector(annotationWasHit), name: .PDFViewAnnotationHit, object: pdfView)

        if let locator = locator {
            await go(to: locator, isJump: false)
        } else if let link = publication.readingOrder.first {
            await go(to: link.url(), pageNumber: 0, isJump: false)
        } else {
            log(.error, "No initial location and empty reading order")
        }
    }

    private func apply(settings: PDFSettings, to pdfView: PDFView) {
        let isRTL = (settings.readingProgression == .rtl)

        pdfView.displaysAsBook = settings.offsetFirstPage

        let spread: Bool = {
            switch settings.spread {
            case .auto:
                return view.bounds.width > view.bounds.height
            case .never:
                return false
            case .always:
                return true
            }
        }()

        if settings.scroll {
            pdfView.displayDirection = settings.scrollAxis.displayDirection
            if spread, pdfView.displayDirection == .vertical {
                pdfView.displayMode = .twoUpContinuous
            } else {
                pdfView.displayMode = .singlePageContinuous
            }

        } else { // paginated
            if spread {
                pdfView.displayMode = .twoUp
            } else {
                pdfView.usePageViewController(true)
            }

            pdfView.displayDirection = .horizontal
        }

        var margins: UIEdgeInsets = .zero
        let pageSpacing = settings.pageSpacing
        if pdfView.displayDirection == .horizontal {
            if isRTL {
                margins.left = pageSpacing
            } else {
                margins.right = pageSpacing
            }
        } else {
            margins.bottom = pageSpacing
        }
        pdfView.pageBreakMargins = margins

        pdfView.displaysRTL = isRTL
        pdfView.displaysPageBreaks = true
        pdfView.autoScales = false

        if let scrollView = pdfView.firstScrollView {
            let showScrollbar = settings.visibleScrollbar
            scrollView.showsVerticalScrollIndicator = showScrollbar
            scrollView.showsHorizontalScrollIndicator = showScrollbar
        }

        if pdfViewDefaultBackgroundColor == nil {
            pdfViewDefaultBackgroundColor = pdfView.backgroundColor
        }
        pdfView.backgroundColor = settings.backgroundColor?.uiColor
            ?? pdfViewDefaultBackgroundColor

        let enableSwipes = !settings.scroll && spread
        swipeLeftGestureRecognizer?.isEnabled = enableSwipes
        swipeRightGestureRecognizer?.isEnabled = enableSwipes
    }

    @objc private func didTap(_ gesture: UITapGestureRecognizer) {
        let location = gesture.location(in: view)
        let pointer = Pointer.touch(TouchPointer(id: ObjectIdentifier(gesture)))
        let modifiers = KeyModifiers(flags: gesture.modifierFlags)
        Task {
            _ = await inputObservers.didReceive(PointerEvent(pointer: pointer, phase: .down, location: location, modifiers: modifiers))
            _ = await inputObservers.didReceive(PointerEvent(pointer: pointer, phase: .up, location: location, modifiers: modifiers))
        }

        delegate?.navigator(self, didTapAt: location)
    }

    @objc private func didClick(_ gesture: UITapGestureRecognizer) {
        let location = gesture.location(in: view)
        let pointer = Pointer.mouse(MousePointer(id: ObjectIdentifier(gesture), buttons: .main))
        let modifiers = KeyModifiers(flags: gesture.modifierFlags)
        Task {
            _ = await inputObservers.didReceive(PointerEvent(pointer: pointer, phase: .down, location: location, modifiers: modifiers))
            _ = await inputObservers.didReceive(PointerEvent(pointer: pointer, phase: .up, location: location, modifiers: modifiers))
        }

        delegate?.navigator(self, didTapAt: location)
    }

    private func recognizeSwipe(in view: UIView, direction: UISwipeGestureRecognizer.Direction) -> UISwipeGestureRecognizer {
        let recognizer = UISwipeGestureRecognizer(target: self, action: #selector(didSwipe))
        recognizer.direction = direction
        recognizer.numberOfTouchesRequired = 1
        view.addGestureRecognizer(recognizer)
        return recognizer
    }

    @objc private func didSwipe(_ gesture: UISwipeGestureRecognizer) {
        switch gesture.direction {
        case .left:
            Task { await goRight(options: .animated) }
        case .right:
            Task { await goLeft(options: .animated) }
        default:
            break
        }
    }

    @objc private func pageDidChange() {
        if let locator = currentPosition {
            delegate?.navigator(self, locationDidChange: locator)
        }
    }

    @objc private func visiblePagesDidChange() {
        // In paginated mode, we want to refresh the scale factors to properly
        // fit the newly visible pages. This is especially important for
        // paginated spreads.
        if !settings.scroll {
            updateScaleFactors(zoomToFit: true)
        }

        viewport = computeLocatorAndViewport().viewport
    }

    @discardableResult
    private func go(to locator: Locator, isJump: Bool) async -> Bool {
        let locator = publication.normalizeLocator(locator)

        let readingOrderIndex: Int? =
            if isPDFFile {
                0
            } else {
                publication.readingOrder.firstIndexWithHREF(locator.href)
            }

        guard let readingOrderIndex else {
            return false
        }

        return await go(
            to: publication.readingOrder[readingOrderIndex],
            pageNumber: pageNumber(
                for: locator,
                readingOrderIndex: readingOrderIndex
            ),
            isJump: isJump
        )
    }

    /// Historically, the reading order of a standalone PDF file contained a
    /// single link with the HREF `"/<asset filename>"`. This was fragile if
    /// the asset named changed, or was different on other devices.
    ///
    /// To avoid this, we now use a single link with the HREF
    /// `"publication.pdf"`. And to avoid breaking legacy locators, we match
    /// any HREF if the reading order contains a single link with the HREF
    /// `"publication.pdf"`.
    private lazy var isPDFFile: Bool =
        publication.readingOrder.count == 1 && publication.readingOrder[0].href == "publication.pdf"

    @discardableResult
    private func go<HREF: URLConvertible>(to href: HREF, pageNumber: Int?, isJump: Bool) async -> Bool {
        guard
            let pdfView = pdfView,
            let index = publication.readingOrder.firstIndexWithHREF(href)
        else {
            return false
        }

        if currentResourceIndex != index {
            showLoadingIndicator()
            defer { hideLoadingIndicator() }

            guard let document = await openDocument(at: href) else {
                log(.error, "Can't open PDF document at \(href)")
                return false
            }

            currentResourceIndex = index
            pdfView.document = document
            updateScaleFactors(zoomToFit: true)
        }

        guard let document = pdfView.document else {
            return false
        }
        if let pageNumber = pageNumber {
            let safePageNumber = min(max(0, pageNumber - 1), document.pageCount - 1)
            guard let page = document.page(at: safePageNumber) else {
                return false
            }
            pdfView.go(to: page)
        }
        if isJump, let delegate = delegate, let location = currentPosition {
            delegate.navigator(self, didJumpTo: location)
        }

        return true
    }

    private var isClosed = false
    private var documentOpensInFlight = 0
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []

    /// Permanently stops the navigator reading its publication, whether or
    /// not it is still on screen. Returns once it holds no document and no
    /// document is being opened; a later navigation loads nothing.
    ///
    /// `Publication.close()` does not do this: PDFKit opens the file itself,
    /// and the document on screen can read it again.
    public func close() async {
        isClosed = true
        resetTask = nil
        if documentOpensInFlight > 0 {
            await withCheckedContinuation { closeWaiters.append($0) }
        }
        pdfView?.document = nil
        currentResourceIndex = nil
        await publication.pdfDocumentService?.removeCachedDocuments()
    }

    private func documentOpenEnded() {
        documentOpensInFlight -= 1
        guard documentOpensInFlight == 0 else { return }
        let waiters = closeWaiters
        closeWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func openDocument<HREF: URLConvertible>(at href: HREF) async -> PDFKit.PDFDocument? {
        guard !isClosed else { return nil }
        documentOpensInFlight += 1
        defer { documentOpenEnded() }
        let service = publication.pdfDocumentService

        if let cached = await service?.cachedDocument(at: href) as? PDFKitDocumentProviding {
            return cached.pdfKitDocument
        }

        let factory = PDFKitPDFDocumentFactory()
        guard
            let resource = publication.get(href),
            let opened = try? await factory.open(resource: resource, at: href, password: nil) as? PDFKit.PDFDocument
        else {
            return nil
        }
        guard !isClosed else { return nil }

        await service?.setCachedDocument(opened, at: href)

        return opened
    }

    /// Updates the scale factors to match the currently visible pages.
    ///
    /// - Parameter zoomToFit: When true, the document will be zoomed to fit the
    ///   visible pages.
    private func updateScaleFactors(zoomToFit: Bool) {
        guard let pdfView = pdfView else {
            return
        }

        let scaleFactorToFit = pdfView.scaleFactor(for: settings.fit)

        if settings.scroll {
            // Allow zooming out to 25% in scroll mode.
            pdfView.minScaleFactor = 0.25
        } else {
            pdfView.minScaleFactor = scaleFactorToFit
        }

        pdfView.maxScaleFactor = 4.0

        if zoomToFit {
            pdfView.scaleFactor = scaleFactorToFit
        }
    }

    private func pageNumber(for locator: Locator, readingOrderIndex: Int) -> Int? {
        PDFPageNumberResolver.resolve(
            from: locator,
            readingOrderIndex: readingOrderIndex,
            positionsByReadingOrder: positionsByReadingOrder,
            documentPageCount: pdfView?.document?.pageCount
        )
    }

    private func locator(to pageNumber: Int) -> Locator? {
        guard
            let currentResourceIndex = currentResourceIndex,
            let readingOrderLink = publication.readingOrder.getOrNil(currentResourceIndex)
        else {
            return nil
        }

        let href = readingOrderLink.url().removingFragment()
        return Locator(
            href: href,
            mediaType: readingOrderLink.mediaType ?? .pdf,
            locations: .init(
                fragments: ["page=\(pageNumber)"]
            )
        )
    }

    private func locator(to page: PDFPage) -> Locator? {
        guard let document = pdfView?.document else {
            return nil
        }

        let index = document.index(for: page)
        guard index != NSNotFound else {
            return nil
        }

        return locator(to: index + 1)
    }

    private func link(to page: PDFPage) -> Link? {
        guard let locator = locator(to: page) else {
            return nil
        }

        let href = locator.href.replacingFragment(locator.locations.fragments.first)
        return Link(href: href.string, mediaType: locator.mediaType)
    }

    /// Returns the position locator of the current page.
    private var currentPosition: Locator? {
        guard
            let pdfView = pdfView,
            let currentResourceIndex = currentResourceIndex,
            let pageNumber = pdfView.currentPage?.pageRef?.pageNumber,
            let positionsByReadingOrder = positionsByReadingOrder
        else {
            return nil
        }
        return PDFViewportCalculator.computeLocator(
            currentPageNumber: pageNumber,
            currentResourceIndex: currentResourceIndex,
            readingOrder: publication.readingOrder,
            positionsByReadingOrder: positionsByReadingOrder
        )
    }

    // MARK: - Configurable

    public private(set) var settings: PDFSettings

    public func submitPreferences(_ preferences: PDFPreferences) {
        settings = PDFSettings(
            preferences: preferences,
            defaults: config.defaults,
            metadata: publication.metadata
        )
        resetPDFView(at: currentLocation)

        delegate?.navigator(self, presentationDidChange: presentation)
    }

    public func editor(of preferences: PDFPreferences) -> PDFPreferencesEditor {
        PDFPreferencesEditor(
            initialPreferences: preferences,
            metadata: publication.metadata,
            defaults: config.defaults
        )
    }

    // MARK: - ViewportObservingNavigator

    public private(set) var viewport: NavigatorViewport? {
        didSet {
            guard oldValue != viewport else { return }
            delegate?.navigator(self, viewportDidChange: viewport)
        }
    }

    private func computeLocatorAndViewport() -> (locator: Locator?, viewport: NavigatorViewport?) {
        guard
            let pdfView = pdfView,
            let currentResourceIndex = currentResourceIndex,
            let positionsByReadingOrder = positionsByReadingOrder,
            let document = pdfView.document,
            let currentPageNumber = pdfView.currentPage?.pageRef?.pageNumber
        else {
            return (nil, nil)
        }

        let visiblePageNumbers = extractVisiblePageNumbers(from: pdfView) ?? (currentPageNumber ... currentPageNumber)

        return PDFViewportCalculator.compute(
            currentPageNumber: currentPageNumber,
            visiblePageNumbers: visiblePageNumbers,
            pageCount: document.pageCount,
            currentResourceIndex: currentResourceIndex,
            readingOrder: publication.readingOrder,
            positionsByReadingOrder: positionsByReadingOrder
        )
    }

    private func extractVisiblePageNumbers(from pdfView: PDFDocumentView) -> ClosedRange<Int>? {
        let sorted = visiblePages(in: pdfView)
            .compactMap { $0.pageRef?.pageNumber }
            .sorted()
        guard
            let first = sorted.first,
            let last = sorted.last
        else {
            return nil
        }

        return first ... last
    }

    /// `PDFView.visiblePages` does not correctly account for the current
    /// zoom scale in scroll mode, returning pages that are outside the
    /// visible viewport. We filter each candidate page through PDFKit's own
    /// `convert(_:from:)`, which maps page bounds into view coordinates
    /// accounting for both scroll position and zoom, and discard any pages
    /// that don't actually intersect the view's visible bounds.
    private func visiblePages(in pdfView: PDFDocumentView) -> [PDFPage] {
        var pages = pdfView.visiblePages

        if settings.scroll {
            let viewBounds = pdfView.bounds
            pages = pages
                .filter { page in
                    let pageRectInView = pdfView.convert(page.bounds(for: pdfView.displayBox), from: page)
                    return pageRectInView.intersects(viewBounds)
                }
        }

        return pages
    }

    // MARK: - SelectableNavigator

    public var currentSelection: Selection? {
        editingActions.selection
    }

    public func clearSelection() {
        pdfView?.clearSelection()
    }

    // MARK: - User Selection

    @objc func selectionDidChange(_ note: Notification) {
        guard
            ensureSelectionIsAllowed(),
            let pdfView = pdfView,
            let selection = pdfView.currentSelection,
            let locator = currentLocation,
            let text = selection.string,
            let page = selection.pages.first
        else {
            editingActions.selection = nil
            return
        }

        // Build locator with anchor data
        var updatedLocator = locator.copy(text: { $0.highlight = text })

        // Extract and attach PDF anchor for precise repositioning
        if let anchorData = PDFAnchorExtractor.extractAnchor(from: selection, on: page) {
            updatedLocator = updatedLocator.copy(locations: { locations in
                var otherLocations = locations.otherLocations
                otherLocations["pdfAnchor"] = anchorData
                locations.otherLocations = otherLocations
            })
        }

        editingActions.selection = Selection(
            locator: updatedLocator,
            frame: pdfView.convert(selection.bounds(for: page), from: page)
                // Makes it slightly bigger to have more room when displaying a popover.
                .insetBy(dx: -8, dy: -8)
        )
    }

    @MainActor @objc private func annotationWasHit(_ notification: Notification) {
        guard let annotation = notification.userInfo?["PDFAnnotationHit"] as? PDFAnnotation else {
            return
        }

        // Get the decoration ID from the annotation
        guard let decorationId = annotation.value(forAnnotationKey: .name) as? String else {
            return
        }

        // Find the decoration and group that owns this annotation
        var foundDecoration: Decoration?
        var foundGroup: String?

        for (group, decorationList) in decorations {
            if let diffableDecoration = decorationList.first(where: { $0.decoration.id == decorationId }) {
                foundDecoration = diffableDecoration.decoration
                foundGroup = group
                break
            }
        }

        guard let decoration = foundDecoration, let group = foundGroup, let pdfView = pdfView else {
            return
        }

        // Get the bounds of the annotation in the view's coordinate space
        guard let page = annotation.page else {
            return
        }

        let annotationBounds = annotation.bounds
        let viewBounds = pdfView.convert(annotationBounds, from: page)

        let event = OnDecorationActivatedEvent(
            decoration: decoration,
            group: group,
            rect: viewBounds,
            point: nil
        )

        notifyDecorationActivated(event)
    }

    /// From iOS 13 to 15, the Share menu action is impossible to remove without
    /// resorting to complex method swizzling in the subviews of ``PDFView``.
    /// (https://stackoverflow.com/a/61361294)
    ///
    /// To prevent users from copying the text, we simply disable all text
    /// selection in this case.
    private func ensureSelectionIsAllowed() -> Bool {
        guard !editingActions.canCopy else {
            return true
        }

        if #available(iOS 13, *) {
            if #available(iOS 16, *) {
                // Do nothing, as the issue is solved since iOS 16.
            } else {
                if let pdfView = pdfView, pdfView.currentSelection != nil {
                    pdfView.clearSelection()
                }
                return false
            }
        }
        return true
    }

    // MARK: - Navigator

    public var presentation: VisualNavigatorPresentation {
        VisualNavigatorPresentation(
            readingProgression: settings.readingProgression,
            scroll: settings.scroll,
            axis: settings.scrollAxis
        )
    }

    public var readingProgression: ReadiumShared.ReadingProgression {
        ReadiumShared.ReadingProgression(presentation.readingProgression)
    }

    public var currentLocation: Locator? {
        currentPosition?.copy(text: { [weak self] in
            // Adds some context for bookmarking
            if let page = self?.pdfView?.currentPage {
                $0 = .init(highlight: String(page.string?.prefix(280) ?? ""))
            }
        })
    }

    public func go(to locator: Locator, options: NavigatorGoOptions) async -> Bool {
        await go(to: locator, isJump: true)
    }

    public func go(to link: Link, options: NavigatorGoOptions) async -> Bool {
        guard let locator = await publication.locate(link) else {
            return false
        }

        return await go(to: locator, options: options)
    }

    public func goForward(options: NavigatorGoOptions) async -> Bool {
        if let pdfView = pdfView, pdfView.canGoToNextPage {
            pdfView.goToNextPage(nil)
            return true
        }

        let nextIndex = (currentResourceIndex ?? -1) + 1
        guard
            publication.readingOrder.indices.contains(nextIndex),
            let nextPosition = positionsByReadingOrder?.getOrNil(nextIndex)?.first
        else {
            return false
        }

        return await go(to: nextPosition, options: options)
    }

    public func goBackward(options: NavigatorGoOptions) async -> Bool {
        if let pdfView = pdfView, pdfView.canGoToPreviousPage {
            pdfView.goToPreviousPage(nil)
            return true
        }

        let previousIndex = (currentResourceIndex ?? 0) - 1
        guard
            publication.readingOrder.indices.contains(previousIndex),
            let previousPosition = positionsByReadingOrder?.getOrNil(previousIndex)?.first
        else {
            return false
        }
        return await go(to: previousPosition, options: options)
    }

    // MARK: - Loading Indicator

    private weak var loadingIndicator: UIActivityIndicatorView?

    private func showLoadingIndicator() {
        loadingIndicator?.removeFromSuperview()
        loadingIndicator = view.addCenteredActivityIndicator()
    }

    private func hideLoadingIndicator() {
        loadingIndicator?.removeFromSuperview()
        loadingIndicator = nil
    }
}

extension PDFNavigatorViewController: PDFViewDelegate {
    public func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
        let url = url.addingSchemeWhenMissing("http")
        delegate?.navigator(self, presentExternalURL: url)
    }

    public func pdfViewParentViewController() -> UIViewController {
        self
    }
}

extension PDFNavigatorViewController: PDFDocumentViewDelegate {
    func pdfDocumentViewContentInset(_ pdfDocumentView: PDFDocumentView) -> UIEdgeInsets? {
        delegate?.navigatorContentInset(self)
    }

    func pdfDocumentView(_ pdfDocumentView: PDFDocumentView, shouldGoTo destination: PDFDestination) -> Bool {
        guard
            let page = destination.page,
            let link = link(to: page)
        else {
            return true
        }

        return delegate?.navigator(self, shouldNavigateToLink: link) ?? true
    }

    func pdfDocumentView(_ pdfDocumentView: PDFDocumentView, didGoTo destination: PDFDestination) {
        guard
            let page = destination.page,
            let locator = locator(to: page)
        else {
            return
        }

        delegate?.navigator(self, didJumpTo: locator)
    }
}

extension PDFNavigatorViewController: EditingActionsControllerDelegate {
    func editingActionsDidPreventCopy(_ editingActions: EditingActionsController) {
        delegate?.navigator(self, presentError: .copyForbidden)
    }

    func editingActions(_ editingActions: EditingActionsController, shouldShowMenuForSelection selection: Selection) -> Bool {
        delegate?.navigator(self, shouldShowMenuForSelection: selection) ?? true
    }

    func editingActions(_ editingActions: EditingActionsController, canPerformAction action: EditingAction, for selection: Selection) -> Bool {
        delegate?.navigator(self, canPerformAction: action, for: selection) ?? true
    }
}

extension PDFNavigatorViewController: UIGestureRecognizerDelegate {
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}

// MARK: - DecorableNavigator

extension PDFNavigatorViewController: DecorableNavigator {
    // MARK: - Highlight Appearance Constants

    /// Default tint color for highlights when no custom color is specified.
    private static var defaultHighlightTint: UIColor {
        .yellow
    }

    /// Alpha value for active (selected) highlights.
    private static var activeHighlightAlpha: CGFloat {
        0.5
    }

    /// Alpha value for inactive highlights.
    private static var inactiveHighlightAlpha: CGFloat {
        0.3
    }

    // MARK: - Associated Object Storage

    /// Storage for decorations by group name
    private var decorations: [String: [DiffableDecoration]] {
        get { objc_getAssociatedObject(self, &decorationsKey) as? [String: [DiffableDecoration]] ?? [:] }
        set { objc_setAssociatedObject(self, &decorationsKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    /// Storage for PDF annotations mapped by (group, decoration ID) composite key
    private var annotationsByKey: [DecorationKey: [PDFKit.PDFAnnotation]] {
        get { objc_getAssociatedObject(self, &annotationsKey) as? [DecorationKey: [PDFKit.PDFAnnotation]] ?? [:] }
        set { objc_setAssociatedObject(self, &annotationsKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    /// Storage for decoration interaction callbacks by group, with tokens for removal
    private var decorationCallbacks: [String: [(token: UUID, callback: OnActivatedCallback)]] {
        get { objc_getAssociatedObject(self, &callbacksKey) as? [String: [(token: UUID, callback: OnActivatedCallback)]] ?? [:] }
        set { objc_setAssociatedObject(self, &callbacksKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    public func supports(decorationStyle style: Decoration.Style.Id) -> Bool {
        // PDF supports highlight and underline decoration styles
        style == .highlight || style == .underline
    }

    public func apply(decorations newDecorations: [Decoration], in group: String) {
        // Thread safety: Associated object storage uses OBJC_ASSOCIATION_RETAIN_NONATOMIC,
        // which is not thread-safe. PDFKit also requires main thread access.
        // TODO: Consider adding @MainActor isolation when migrating to Swift 6.
        assert(Thread.isMainThread, "apply(decorations:in:) must be called on main thread")

        log(.debug, "PDF DecorableNavigator.apply called: \(newDecorations.count) decorations in group '\(group)'")

        guard let pdfView = pdfView, let document = pdfView.document else {
            log(.warning, "PDF DecorableNavigator.apply: pdfView or document is nil")
            return
        }

        // Normalize locators and convert to diffable decorations
        let target = newDecorations.map {
            var d = $0
            d.locator = publication.normalizeLocator(d.locator)
            return DiffableDecoration(decoration: d)
        }

        let source = decorations[group] ?? []
        decorations[group] = target

        // Calculate changes
        let changes = target.changesByHREF(from: source)

        // Apply changes to PDF annotations
        for (_, changeList) in changes {
            for change in changeList {
                switch change {
                case let .add(decoration):
                    addAnnotation(for: decoration, in: document, group: group)
                case let .remove(id):
                    removeAnnotation(withId: id, from: document, group: group)
                case let .update(decoration):
                    removeAnnotation(withId: decoration.id, from: document, group: group)
                    addAnnotation(for: decoration, in: document, group: group)
                }
            }
        }
    }

    /// Protocol conformance - registers a callback for decoration interactions.
    ///
    /// For cancellation support, use `observeDecorationInteractionsCancellable(inGroup:onActivated:)` instead.
    ///
    /// - Parameters:
    ///   - group: The decoration group to observe.
    ///   - onActivated: Callback invoked when a decoration in this group is tapped.
    ///
    /// - Important: Callers should use `[weak self]` in callbacks to avoid retain cycles.
    public func observeDecorationInteractions(
        inGroup group: String,
        onActivated: @escaping OnActivatedCallback
    ) {
        var callbacks = decorationCallbacks[group] ?? []
        callbacks.append((token: UUID(), callback: onActivated))
        decorationCallbacks[group] = callbacks
    }

    /// Observes decoration interactions with cancellation support.
    ///
    /// Returns an `AnyCancellable` that removes the callback when cancelled or deallocated.
    /// Store the cancellable to maintain the observation, or call `cancel()` to stop observing.
    ///
    /// - Parameters:
    ///   - group: The decoration group to observe.
    ///   - onActivated: Callback invoked when a decoration in this group is tapped.
    /// - Returns: A cancellable that removes the callback when deallocated or cancelled.
    ///
    /// ## Example
    /// ```swift
    /// private var cancellables = Set<AnyCancellable>()
    ///
    /// func setupHighlights() {
    ///     navigator.observeDecorationInteractionsCancellable(inGroup: "highlights") { [weak self] event in
    ///         self?.handleHighlightTapped(event)
    ///     }
    ///     .store(in: &cancellables)
    /// }
    /// ```
    ///
    /// - Important: Callers should still use `[weak self]` in callbacks to avoid retain cycles
    ///   if the cancellable is stored on the same object that holds the navigator.
    @discardableResult
    public func observeDecorationInteractionsCancellable(
        inGroup group: String,
        onActivated: @escaping OnActivatedCallback
    ) -> AnyCancellable {
        let token = UUID()
        var callbacks = decorationCallbacks[group] ?? []
        callbacks.append((token: token, callback: onActivated))
        decorationCallbacks[group] = callbacks

        return AnyCancellable { [weak self] in
            guard let self else { return }

            if Thread.isMainThread {
                var callbacks = self.decorationCallbacks[group] ?? []
                callbacks.removeAll { $0.token == token }
                self.decorationCallbacks[group] = callbacks.isEmpty ? nil : callbacks
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    var callbacks = self.decorationCallbacks[group] ?? []
                    callbacks.removeAll { $0.token == token }
                    self.decorationCallbacks[group] = callbacks.isEmpty ? nil : callbacks
                }
            }
        }
    }

    // MARK: - Private Helpers

    private func addAnnotation(for decoration: Decoration, in document: PDFKit.PDFDocument, group: String) {
        log(.debug, "addAnnotation: group='\(group)', id=\(decoration.id), position=\(decoration.locator.locations.position ?? -1), text=\(decoration.locator.text.highlight?.prefix(30) ?? "nil")")

        guard let page = findPage(for: decoration.locator, in: document) else {
            log(.warning, "Could not find page for decoration \(decoration.id) in group '\(group)' - position: \(decoration.locator.locations.position ?? -1)")
            return
        }

        let boundsArray = boundsForLines(for: decoration.locator, on: page)
        guard !boundsArray.isEmpty else {
            log(.warning, "Could not find bounds for decoration \(decoration.id) in group '\(group)' - text: '\(decoration.locator.text.highlight?.prefix(50) ?? "nil")'")
            return
        }

        log(.debug, "Creating \(boundsArray.count) PDF annotations for decoration \(decoration.id) in group '\(group)'")
        var createdAnnotations: [PDFKit.PDFAnnotation] = []
        for bounds in boundsArray {
            let annotation = createAnnotation(for: decoration.style, bounds: bounds, decorationId: decoration.id)
            page.addAnnotation(annotation)
            createdAnnotations.append(annotation)
        }

        let key = DecorationKey(group: group, id: decoration.id)
        annotationsByKey[key] = createdAnnotations
    }

    private func removeAnnotation(withId id: Decoration.Id, from document: PDFKit.PDFDocument, group: String) {
        let key = DecorationKey(group: group, id: id)
        guard let annotations = annotationsByKey[key] else {
            return
        }

        for annotation in annotations {
            guard let page = annotation.page else { continue }
            page.removeAnnotation(annotation)
        }

        annotationsByKey[key] = nil
    }

    private func createAnnotation(for style: Decoration.Style, bounds: CGRect, decorationId: Decoration.Id) -> PDFKit.PDFAnnotation {
        let annotation: PDFKit.PDFAnnotation

        // Extract highlight config if available
        let config = style.config as? Decoration.Style.HighlightConfig
        let tint = config?.tint ?? Self.defaultHighlightTint
        let isActive = config?.isActive ?? false
        let alpha = isActive ? Self.activeHighlightAlpha : Self.inactiveHighlightAlpha

        switch style.id {
        case .highlight:
            annotation = PDFKit.PDFAnnotation(bounds: bounds, forType: .highlight, withProperties: nil)
            annotation.color = tint.withAlphaComponent(alpha)

        case .underline:
            annotation = PDFKit.PDFAnnotation(bounds: bounds, forType: .underline, withProperties: nil)
            annotation.color = tint

        default:
            // Fallback to highlight for unknown styles
            annotation = PDFKit.PDFAnnotation(bounds: bounds, forType: .highlight, withProperties: nil)
            annotation.color = tint.withAlphaComponent(Self.inactiveHighlightAlpha)
        }

        // Store decoration ID for later lookup
        annotation.setValue(decorationId, forAnnotationKey: .name)

        return annotation
    }

    private func findPage(for locator: Locator, in document: PDFKit.PDFDocument) -> PDFKit.PDFPage? {
        let readingOrderIndex = isPDFFile ? 0 : (publication.readingOrder.firstIndexWithHREF(locator.href) ?? 0)
        guard let pageNumber = pageNumber(for: locator, readingOrderIndex: readingOrderIndex) else {
            return nil
        }

        // PDFKit uses 0-based indexing
        let pageIndex = pageNumber - 1
        return document.page(at: pageIndex)
    }

    /// Returns an array of CGRect bounds, one for each line of the highlighted text.
    /// This ensures precise highlighting that follows text flow across multiple lines.
    ///
    /// Uses PDFAnchorResolver for priority-based resolution:
    /// 1. Quads (pixel-perfect coordinates)
    /// 2. Character range (text offset based)
    /// 3. Context-aware text search (fallback)
    private func boundsForLines(for locator: Locator, on page: PDFKit.PDFPage) -> [CGRect] {
        // Use the anchor resolver for precise positioning
        let bounds = PDFAnchorResolver.resolveBounds(from: locator, on: page)

        if !bounds.isEmpty {
            return bounds
        }

        // Final fallback: return empty (don't show misleading default rectangle)
        log(.warning, "Could not resolve bounds for PDF highlight")
        return []
    }

    /// Notifies all registered callbacks for the decoration's group that the decoration was activated.
    private func notifyDecorationActivated(_ event: OnDecorationActivatedEvent) {
        guard let callbacks = decorationCallbacks[event.group] else {
            return
        }

        for (_, callback) in callbacks {
            callback(event)
        }
    }
}

/// Composite key for annotation storage to handle decoration IDs that may
/// be duplicated across different groups.
private struct DecorationKey: Hashable {
    let group: String
    let id: Decoration.Id
}

// Associated object keys for decoration storage
private var decorationsKey: UInt8 = 0
private var annotationsKey: UInt8 = 0
private var callbacksKey: UInt8 = 0

private extension Axis {
    var displayDirection: PDFDisplayDirection {
        switch self {
        case .vertical: return .vertical
        case .horizontal: return .horizontal
        }
    }
}

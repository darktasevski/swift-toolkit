//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import Network
import ReadiumShared
import UIKit
import WebKit

protocol EPUBNavigatorViewModelDelegate: AnyObject {
    /// Applies a runtime CSS settings change (font family, theme, font size,
    /// publisher styles) to every loaded spread. Each spread runs it as a
    /// generation-bound, latest-wins same-document mutation so it participates
    /// in the readiness authority rather than racing an in-flight command.
    func epubNavigatorViewModel(_ viewModel: EPUBNavigatorViewModel, applyCSSSettings script: String)
    func epubNavigatorViewModelInvalidatePaginationView(_ viewModel: EPUBNavigatorViewModel)
    func epubNavigatorViewModel(_ viewModel: EPUBNavigatorViewModel, didFailToLoadResourceAt href: RelativeURL, withError error: ReadError)
}

@MainActor final class EPUBNavigatorViewModel: Loggable {
    let publication: Publication
    let config: EPUBNavigatorViewController.Configuration
    let editingActions: EditingActionsController

    /// The base URL for the publication resources.
    private(set) var publicationBaseURL: AbsoluteURL!

    /// The sources the Content-Security-Policy on publication responses allows a stylesheet, or nil
    /// when the publication is served from its own base URL, without the policy.
    private(set) var publicationStylesheetSources: [String]?

    /// The base URL for Readium assets (CSS, scripts, etc.) and fonts.
    let assetsBaseURL: any AbsoluteURL

    /// The server used to serve publication resources and static assets to
    /// the web view.
    let server: WebViewServer

    /// The data store of every spread's web view. When the publication is served under the policy,
    /// it is the navigator's own and has no route to a public host: its only proxy is the dead end.
    let websiteDataStore: WKWebsiteDataStore

    /// Kept open for as long as a spread may name it.
    private let networkDeadEnd: EPUBNetworkDeadEnd

    /// Format sniffer used to infer the media type of resources served with
    /// the `server`.
    let formatSniffer: FormatSniffer

    weak var delegate: EPUBNavigatorViewModelDelegate?

    let readingOrder: ReadingOrder

    /// Cache of anchor-id lists per spine href. Keys are the result of
    /// ``pathOnlyKey(from:)`` applied to the caller's URL — scheme +
    /// authority stripped — so manifest-relative storage keys and absolute
    /// `readium://…` lookup keys collapse to the same bucket.
    /// Populated by ``updateVisibleAnchorTargets(_:)`` once the conformer's
    /// anchor-list build pipeline completes. Capped at
    /// ``AnchorTrackingLimits/maxAnchorIdsPerResource`` entries per resource
    /// and ``AnchorTrackingLimits/maxAnchorIdByteLength`` bytes per id —
    /// oversized entries are dropped at write time so neither the WebKit IPC
    /// marshaller nor the JS-side observer receives a pathological payload
    /// from a malicious publication.
    private var visibleAnchorTargets: [String: [String]] = [:]

    /// Returns the anchor-id list for the resource at `href`, or `nil` if no
    /// targets have been registered. Hashes a normalised path (O(path-length)
    /// string work) and does an O(1) dictionary read; not a hot-path concern
    /// at typical EPUB href lengths but not free.
    ///
    /// The lookup key strips scheme + authority from the normalised URL so
    /// the conformer (host app) can populate `visibleAnchorTargets` using
    /// manifest-relative hrefs (e.g. `OEBPS/c02.html` — the form
    /// `Chapter.startCfi` carries) while the fork looks up using absolute
    /// `readium://…` URLs built via `link.url(relativeTo: publicationBaseURL)`.
    /// Without this symmetry the fork's lookup misses, `anchorIds` returns
    /// `nil`, and JS-side `initAnchorTracking` is called with an empty
    /// array — the observer never installs and `visibleAnchorChanged`
    /// never fires. See the host-side counterpart in
    /// `ReaderFeature.State.normalizedBaseKey(_:)`.
    func anchorIds(forResourceAt href: AnyURL) -> [String]? {
        visibleAnchorTargets[Self.pathOnlyKey(from: href.normalized.string)]
    }

    /// Replaces the anchor-target cache. Caller is responsible for re-issuing
    /// `initAnchorTracking` against currently-loaded spreads — this method
    /// only updates storage. See ``EPUBNavigatorViewController/updateVisibleAnchorTargets(_:)``
    /// for the orchestrator.
    ///
    /// Storage keys are normalised through the same scheme+authority strip
    /// that ``anchorIds(forResourceAt:)`` applies to lookup queries — so
    /// callers that pass absolute or relative forms both resolve correctly,
    /// and the lookup is idempotent regardless of how the host built its
    /// keys.
    ///
    /// Passing `[:]` clears the cache (book-close / book-switch path).
    func updateVisibleAnchorTargets(_ targets: [String: [String]]) {
        // Single chokepoint for both list-size and per-id-length caps —
        // both `spreadDidLoad` and `EPUBNavigatorViewController.reinjectAnchorTracking`
        // read from this cache, so enforcing here means callers never see
        // an oversized payload. Empty-targets call (`[:]`) clears the cache,
        // which is the book-close / book-switch reset path.
        var normalised: [String: [String]] = [:]
        normalised.reserveCapacity(targets.count)
        for (rawKey, ids) in targets {
            guard ids.count <= AnchorTrackingLimits.maxAnchorIdsPerResource else { continue }
            guard ids.allSatisfy({ $0.utf8.count <= AnchorTrackingLimits.maxAnchorIdByteLength }) else { continue }
            normalised[Self.pathOnlyKey(from: rawKey)] = ids
        }
        visibleAnchorTargets = normalised
    }

    /// Strips `scheme://authority/` from a normalised URL string, returning
    /// the path-only form. Idempotent for relative inputs (no `://`
    /// separator), so callers can pass any URL shape and the lookup
    /// converges. Mirrors `ReaderFeature.State.normalizedBaseKey(_:)` in
    /// the host app — keep the two implementations in lock-step.
    ///
    /// `nonisolated` so unit tests on a non-`@MainActor` `XCTestCase` can
    /// exercise it directly. Mirrors the same pattern as
    /// `EPUBReflowableSpreadView.decodeVisibleAnchorBody`.
    nonisolated static func pathOnlyKey(from normalized: String) -> String {
        guard let schemeSep = normalized.range(of: "://") else {
            return normalized
        }
        let afterAuthority = normalized[schemeSep.upperBound...]
        guard let pathStart = afterAuthority.firstIndex(of: "/") else {
            return ""
        }
        return String(afterAuthority[afterAuthority.index(after: pathStart)...])
    }

    convenience init(
        publication: Publication,
        readingOrder: ReadingOrder,
        config: EPUBNavigatorViewController.Configuration,
        networkDeadEnd: EPUBNetworkDeadEnd
    ) {
        let assetsDirectory = Bundle.module.resourceURL!.fileURL!
            .appendingPath("Assets/Static", isDirectory: true)

        let formatSniffer = DefaultFormatSniffer()
        let server = WebViewServer(scheme: "readium", formatSniffer: formatSniffer)

        // Serve static assets directory.
        let assetsBaseURL = server.serve(directory: assetsDirectory, at: "assets")

        self.init(
            publication: publication,
            readingOrder: readingOrder,
            config: config,
            server: server,
            assetsBaseURL: assetsBaseURL,
            formatSniffer: formatSniffer,
            networkDeadEnd: networkDeadEnd,
            websiteDataStore: publication.baseURL == nil ? Self.storeWithNoRoute(to: networkDeadEnd) : .default()
        )

        if let url = publication.baseURL {
            // The publication already has an HTTP base URL (e.g. served
            // remotely). Use it directly; the server only needs to serve
            // assets.
            publicationBaseURL = url
        } else {
            // Serve publication resources.
            publicationStylesheetSources = EPUBPublicationContentSecurityPolicy.stylesheetSources(scheme: server.scheme)
            publicationBaseURL = server.serve(
                at: UUID().uuidString,
                contentSecurityPolicy: EPUBPublicationContentSecurityPolicy.headerValue(scheme: server.scheme)
            ) { [weak self] in
                await self?.serve(href: $0)
            }
        }
    }

    private init(
        publication: Publication,
        readingOrder: ReadingOrder,
        config: EPUBNavigatorViewController.Configuration,
        server: WebViewServer,
        assetsBaseURL: any AbsoluteURL,
        formatSniffer: FormatSniffer,
        networkDeadEnd: EPUBNetworkDeadEnd,
        websiteDataStore: WKWebsiteDataStore
    ) {
        var config = config

        if let fontsDir = Bundle.module.resourceURL?.fileURL?.appendingPath("Assets/Static/fonts", isDirectory: true) {
            config.fontFamilyDeclarations.append(
                CSSFontFamilyDeclaration(
                    fontFamily: .openDyslexic,
                    fontFaces: [
                        CSSFontFace(
                            file: fontsDir.appendingPath("OpenDyslexic-Regular.otf", isDirectory: false),
                            style: .normal, weight: .standard(.normal)
                        ),
                        CSSFontFace(
                            file: fontsDir.appendingPath("OpenDyslexic-Italic.otf", isDirectory: false),
                            style: .italic, weight: .standard(.normal)
                        ),
                        CSSFontFace(
                            file: fontsDir.appendingPath("OpenDyslexic-Bold.otf", isDirectory: false),
                            style: .normal, weight: .standard(.bold)
                        ),
                        CSSFontFace(
                            file: fontsDir.appendingPath("OpenDyslexic-BoldItalic.otf", isDirectory: false),
                            style: .italic, weight: .standard(.bold)
                        ),
                    ]
                ).eraseToAnyHTMLFontFamilyDeclaration()
            )
        }

        self.publication = publication
        self.readingOrder = readingOrder
        self.config = config
        editingActions = EditingActionsController(
            actions: config.editingActions,
            publication: publication,
            copySelection: config.copySelection
        )
        self.server = server
        self.assetsBaseURL = assetsBaseURL
        self.formatSniffer = formatSniffer
        self.networkDeadEnd = networkDeadEnd
        self.websiteDataStore = websiteDataStore

        preferences = config.preferences
        settings = EPUBSettings(publication: publication, config: config)

        css = ReadiumCSS(
            layout: CSSLayout(),
            rsProperties: config.readiumCSSRSProperties,
            baseURL: assetsBaseURL.appendingPath("readium-css", isDirectory: true),
            fontFamilyDeclarations: config.fontFamilyDeclarations
        )

        css.update(with: settings)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(voiceOverStatusDidChange),
            name: UIAccessibility.voiceOverStatusDidChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// A store of its own that keeps nothing, whose only proxy is `deadEnd`, with no failover to
    /// a direct connection.
    private static func storeWithNoRoute(to deadEnd: EPUBNetworkDeadEnd) -> WKWebsiteDataStore {
        let store = WKWebsiteDataStore.nonPersistent()
        var proxy = ProxyConfiguration(httpCONNECTProxy: deadEnd.endpoint)
        proxy.allowFailover = false
        store.proxyConfigurations = [proxy]
        return store
    }

    func url(to link: Link) -> AnyURL {
        link.url(relativeTo: publicationBaseURL)
    }

    private var needsInvalidatePagination = false
    private func setNeedsInvalidatePagination() {
        guard !needsInvalidatePagination else {
            return
        }
        needsInvalidatePagination = true
        DispatchQueue.main.async { [self] in
            needsInvalidatePagination = false
            delegate?.epubNavigatorViewModelInvalidatePaginationView(self)
        }
    }

    // MARK: - Web View Server

    func serve(href: RelativeURL) async -> (Resource, MediaType)? {
        guard var resource = publication.get(href) else {
            return nil
        }
        let resolution = await EPUBServedResourcePolicy.resolve(
            manifestMediaType: publication.linkWithHREF(href)?.mediaType,
            resource: resource,
            at: href.anyURL,
            formatSniffer: formatSniffer
        )
        // ADR-0145 (host fork): repair malformed XHTML well-formedness BEFORE CSS
        // injection. The policy's closed document kind requires repair for XHTML
        // and HTML, and forbids it for binary resources. Data-level so non-UTF-8
        // resources pass through unchanged. This closure and the rewrite's are
        // `@Sendable`, so they run where the resource is read: one formed here
        // would otherwise take this type's main-actor isolation.
        if resolution.documentKind.requiresCanonicalRepair,
           let repair = config.xhtmlRepairTransform
        {
            resource = TransformingResource(resource) { @Sendable result in
                await result.asyncMap { data in await repair(href, data) }
            }
        }
        // After repair and before Readium CSS, so the navigator's own links are never judged.
        // Every media type WebKit renders as a document is judged, though most are binary to the
        // repair.
        if let syntax = EPUBServedDocumentRewrite.Syntax(mediaType: resolution.mediaType), let publicationBaseURL {
            let rewrite = EPUBServedDocumentRewrite(publicationBaseURL: publicationBaseURL, syntax: syntax)
            resource = TransformingResource(resource) { @Sendable in $0.map(rewrite.callAsFunction) }
        }
        resource = injectReadiumCSS(in: resource, at: href)
        return (resource, resolution.mediaType)
    }

    // MARK: - User preferences

    /// Currently applied settings.
    private(set) var settings: EPUBSettings

    /// Last submitted preferences.
    private var preferences: EPUBPreferences

    func submitPreferences(_ preferences: EPUBPreferences) {
        self.preferences = preferences
        applyPreferences()
    }

    private func applyPreferences() {
        let oldSettings = settings
        let newSettings = EPUBSettings(
            preferences: preferences,
            publication: publication,
            config: config
        )

        settings = newSettings
        updateSpread()

        let needsInvalidation: Bool =
            oldSettings.readingProgression != newSettings.readingProgression
                || oldSettings.language != newSettings.language
                || oldSettings.verticalText != newSettings.verticalText
                || oldSettings.scroll != newSettings.scroll
                || oldSettings.spread != newSettings.spread
                || oldSettings.fit != newSettings.fit
                || oldSettings.offsetFirstPage != newSettings.offsetFirstPage

        // We don't commit the CSS changes if we invalidate the pagination, as
        // the resources will be reloaded anyway.
        updateCSS(with: settings, commitNow: !needsInvalidation)

        if needsInvalidation {
            setNeedsInvalidatePagination()
        }
    }

    func editor(of preferences: EPUBPreferences) -> EPUBPreferencesEditor {
        EPUBPreferencesEditor(
            initialPreferences: preferences,
            metadata: publication.metadata,
            defaults: config.defaults
        )
    }

    var readingProgression: ReadingProgression {
        settings.readingProgression
    }

    var theme: Theme {
        settings.theme
    }

    var scroll: Bool {
        settings.scroll
    }

    var verticalText: Bool {
        settings.verticalText
    }

    var spread: Spread {
        settings.spread
    }

    var offsetFirstPage: Bool? {
        settings.offsetFirstPage
    }

    // MARK: Spread

    private(set) var spreadEnabled: Bool = false
    private var viewSize: CGSize?

    func viewSizeWillChange(_ newSize: CGSize) {
        guard viewSize != newSize else {
            return
        }
        viewSize = newSize
        updateSpread()
    }

    private func updateSpread() {
        let size = viewSize ?? .zero
        let isLandscape = size.width > size.height
        let oldEnabled = spreadEnabled

        switch spread {
        case .never:
            spreadEnabled = false
        case .always:
            spreadEnabled = true
        case .auto:
            spreadEnabled = isLandscape
        }

        if oldEnabled != spreadEnabled {
            setNeedsInvalidatePagination()
        }
    }

    // MARK: - Readium CSS

    private var css: ReadiumCSS
    private var servedFonts: [FileURL: AbsoluteURL] = [:]

    func injectReadiumCSS<HREF: URLConvertible>(in resource: Resource, at href: HREF) -> Resource {
        guard
            let link = publication.linkWithHREF(href),
            link.mediaType?.isHTML == true,
            publication.metadata.epubLayout == .reflowable
        else {
            return resource
        }

        return resource.mapAsString { [weak self] content in
            guard let self = self else {
                return content
            }

            do {
                var content = try css.inject(in: content)
                for ff in config.fontFamilyDeclarations {
                    content = try ff.inject(
                        in: content,
                        servingFile: { [server] file in
                            if let url = self.servedFonts[file] {
                                return url
                            }
                            let name = file.lastPathSegment ?? UUID().uuidString
                            let url = server.serve(file: file, at: "assets/fonts/\(name)")
                            self.servedFonts[file] = url
                            return url
                        }
                    )
                }
                return content
            } catch {
                EPUBPageWorldLog.report(.publicationCSSLoadFailed, withholding: error)
                return content
            }
        }
    }

    private func updateCSS(with settings: EPUBSettings, commitNow: Bool) {
        let previous = css
        css.update(with: settings)

        // HTML resources in the cache have the CSS already injected at the time
        // they were first served. Evict them so that any future resource load
        // (e.g. after a screen rotation) reflects the updated CSS instead of
        // the stale cached version. Non-HTML resources (images, audio, etc.)
        // are not affected by CSS changes and can remain cached.
        server.clearResourceCache { _, mediaType in mediaType.isHTML }

        if commitNow {
            commitCSSChange(from: previous, to: css)
        }
    }

    private func commitCSSChange(from previous: ReadiumCSS, to new: ReadiumCSS) {
        let rsProperties = new.rsProperties.cssProperties()
        let userProperties = new.userProperties.cssProperties()
        let changed = previous.rsProperties.cssProperties() != rsProperties
            || previous.userProperties.cssProperties() != userProperties
        guard changed else {
            return
        }

        // Send the FULL current property set, not just the changed bucket. The
        // spread applies this as a newest-wins coalesced mutation: a later
        // settings change that supersedes an in-flight one must carry every
        // property, or the earlier change's properties would be dropped from the
        // live DOM (they were only ever queued, never written). An absolute
        // snapshot makes the coalescing sound.
        var properties: [String: String?] = [:]
        for (key, value) in rsProperties {
            properties[key] = value
        }
        for (key, value) in userProperties {
            properties[key] = value
        }

        guard
            let data = try? JSONSerialization.data(withJSONObject: properties),
            let json = String(data: data, encoding: .utf8)
        else {
            log(.error, "Failed to serialize CSS properties to JSON")
            return
        }

        delegate?.epubNavigatorViewModel(
            self,
            applyCSSSettings: "readium.setCSSProperties(\(json));"
        )
    }

    // MARK: - Accessibility

    private var isVoiceOverRunning = UIAccessibility.isVoiceOverRunning

    @objc private func voiceOverStatusDidChange() {
        // Avoids excessive settings refresh when the status didn't change.
        guard isVoiceOverRunning != UIAccessibility.isVoiceOverRunning else {
            return
        }
        isVoiceOverRunning = UIAccessibility.isVoiceOverRunning

        // Re-apply preferences to force the scroll mode if needed.
        applyPreferences()
    }
}

private extension EPUBSettings {
    init(
        preferences: EPUBPreferences? = nil,
        publication: Publication,
        config: EPUBNavigatorViewController.Configuration
    ) {
        self.init(
            preferences: preferences ?? config.preferences,
            defaults: config.defaults,
            metadata: publication.metadata
        )

        // Force-enables scroll when VoiceOver is running, because pagination
        // breaks the screen reader.
        if UIAccessibility.isVoiceOverRunning {
            scroll = true
        }
    }
}

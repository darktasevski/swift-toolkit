# Fork extensions (`fork-extensions` branch)

This document inventories the fork-only changes carried on the `fork-extensions` branch atop upstream Readium swift-toolkit. Maintainers doing upstream rebase work should preserve these across merges; the goal is for the fork to be a thin sidecar that can become a one-line bridge if upstream adopts an equivalent API.

For the design rationale + downstream consumer (Reader app), see [ADR-0106 in the host repository](../../docs/ADR/0106-readium-visible-anchor-tracking.md). The host repo's path is the canonical source for the design — this file is the rebase manifest.

## Visible-anchor tracking (ADR-0106)

Adds an IntersectionObserver-driven "topmost visible anchor" reporter so omnibus EPUBs (one spine resource carrying multiple NCX-anchored chapters) can resolve the chapter heading to display in the reader UI without relying on the lossy progression-derived heuristic the host app previously used.

### New files

| Path | Purpose | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/Viewport/VisibleAnchorObservingNavigator.swift` | Sibling protocol mirroring upstream's `ViewportObservingNavigator` shape. Exposes `VisibleAnchorObservingNavigator` (marker, no requirements) + `@MainActor VisibleAnchorObservingNavigatorDelegate` (`navigator(_:didChangeVisibleAnchor:)` with empty default impl) + `VisibleAnchor { href, fragmentId }` payload struct. | Yes (matches upstream pattern). |
| `Sources/Navigator/EPUB/AnchorTrackingLimits.swift` | Defence-in-depth caps (`maxAnchorIdsPerResource = 256`, `maxAnchorIdByteLength = 4_096`) hoisted to a single chokepoint so the four call sites stay in lockstep. | Yes. |
| `Sources/Navigator/EPUB/Scripts/src/anchor-tracking.js` | JS module: `window.readium.initAnchorTracking(anchorIds, stylesheetSources)` installs an IntersectionObserver with `rootMargin: "0px"` (full viewport) tracking every visible anchor, scrollend-debounced, pagehide-cleaned, charset-filtered. The IO callback selects the LARGEST document-order anchor in the visible set — i.e. the most recently-passed heading — so iPad two-column spreads land on the right-column chapter (the one the user has progressed into) rather than the left-column predecessor. `emitInitialAnchorIfApplicable` reverse-iterates `trackedAnchorIds` to pick the largest-order anchor whose rect overlaps the viewport. Direction-neutral: document order encodes reading order regardless of writing mode. Imported from `index-reflowable.js`. | Yes. |

### Modified upstream files

| Path | Change | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/EPUB/EPUBNavigatorViewController.swift` | (1) `EPUBNavigatorDelegate` inheritance list adds `VisibleAnchorObservingNavigatorDelegate`. (2) Public class declaration adds `VisibleAnchorObservingNavigator` conformance. (3) New `visibleAnchorTargets:` init parameter (defaulted, source-compatible). (4) New `public func updateVisibleAnchorTargets(_:) async` orchestrator with `withTaskGroup` fan-out + `private func reinjectAnchorTracking(into:)` helper. (5) `EPUBSpreadViewDelegate.spreadView(_:visibleAnchorDidChange:)` impl bubbles to the navigator delegate. | Yes. |
| `Sources/Navigator/EPUB/EPUBNavigatorViewModel.swift` | New `private var visibleAnchorTargets: [String: [String]]` cache + `func anchorIds(forResourceAt:)` accessor + `func updateVisibleAnchorTargets(_:)` mutator with cap enforcement. Both accessor and mutator route keys through `@_spi(Testing) public nonisolated static func pathOnlyKey(from:)` — strips `scheme://authority/` so the conformer can populate the cache using manifest-relative hrefs (the form `Chapter.startCfi`-equivalent state carries) while the fork's spread-load lookup uses `link.url(relativeTo: viewModel.publicationBaseURL)` (absolute `readium://…` URLs). Without symmetric stripping the lookup misses, `initAnchorTracking` is called with an empty list, and the IntersectionObserver never installs. Mirrors the host's `ReaderFeature.State.normalizedBaseKey(_:)`; the two implementations MUST stay byte-for-byte compatible. | Yes. |
| `Sources/Navigator/EPUB/EPUBSpreadView.swift` | New `EPUBSpreadViewDelegate.spreadView(_:visibleAnchorDidChange:)` requirement + default no-op extension. | Yes. |
| `Sources/Navigator/EPUB/EPUBReflowableSpreadView.swift` | (1) `registerJSMessages()` registers `visibleAnchorChanged`. (2) `private func visibleAnchorDidChange(_:Any)` decodes payload (delegating to `@_spi(Testing) public static decodeVisibleAnchorBody`). (3) `spreadDidLoad()` issues `readium.initAnchorTracking(anchorIds, stylesheetSources)` through `initAnchorTracking(in:anchorIds:stylesheetSources:)` after pagination-settle delay; three `Task.isCancelled` checkpoints between sleep / go / sleep phases. | Yes. |
| `Sources/Navigator/EPUB/Scripts/src/index-reflowable.js` | `import "./anchor-tracking";`, plus the `isStylesheetSettled` import and its export as `window.readium.isStylesheetSettled` (see § A publication contacts no outside host on its own). | Yes. |
| `Sources/Navigator/EPUB/Assets/Static/scripts/readium-{reflowable,fixed,fixed-wrapper-one,fixed-wrapper-two}.js` | Webpack-regenerated bundles. `readium-fixed.js` regenerates even though it imports neither anchor-tracking nor stylesheet-settlement — webpack's module-id counter is global; the two fixed-wrapper bundles carry `isStylesheetSettled`. (See `docs/solutions/patterns/webpack-chunk-id-shift-sibling-bundles-20260508.md` in the host repo.) | Yes (build artifacts). |

### Tests

| Path | Coverage |
| --- | --- |
| `Tests/NavigatorTests/EPUB/EPUBReflowableSpreadViewVisibleAnchorTests.swift` | 9 tests covering `decodeVisibleAnchorBody`: valid, empty, oversized (4097 bytes), at-cap (4096), non-string, missing key, non-dictionary, multi-byte UTF-8 under-cap and over-cap. |
| `Tests/NavigatorTests/EPUB/EPUBNavigatorViewModelPathOnlyKeyTests.swift` | 7 tests pinning `EPUBNavigatorViewModel.pathOnlyKey(from:)`: relative input returned unchanged, absolute `readium://` and `https://` URLs strip scheme+authority, percent-encoding preserved (string-slicing, not `AnyURL.path` decode), relative/absolute idempotent collapse to the same key, malformed inputs (empty path after authority, no path separator) return `""` without crashing. |

### Pre-existing-bug fix carried alongside

| Commit | Path | Fix |
| --- | --- | --- |
| `3f3dd8bc` | `Tests/SharedTests/Publication/LocatorTests.swift` | `try Locator.Locations(json:)` returns optional; the test was subscripting the optional directly without unwrapping. Switched to `try XCTUnwrap`. Pre-existed before this fork branch; surfaced when D5's new tests forced a full test-target build. Worth submitting upstream as a one-line PR. |

## PDF content normalization

Carried since the v3.9.0 sync. Upstream #792 added the official `PDFResourceContentIterator` (one `TextContentElement` per page) and `ContentSearchService`. The fork uses upstream's page iterator and adds column-break rejoining and de-hyphenation through a content-iterator decorator shared by TTS and PDF search.

### New files

| Path | Purpose | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Streamer/Parser/PDF/PDFTextNormalizer.swift` | `public enum` pure-function normalizer: rejoins lines broken at PDF column width, preserves paragraph breaks, de-hyphenates words split at a line ending. `public` so the host app's own PDFKit-based search-indexing path can reuse the exact rules. | Yes — would complement the upstream Content API; worth pitching upstream (their 3.9.0 note flags sentence segmentation as still-unrefined). |
| `Sources/Streamer/Parser/PDF/NormalizingPDFContentIterator.swift` | `ContentIterator` decorator (+ nested `Factory: ResourceContentIteratorFactory`) wrapping `PDFResourceContentIterator`; rewrites each `TextContentElement`'s segment text + highlight through `PDFTextNormalizer`, preserving locator positions/fragments/progressions. | Yes (matches upstream decorator/factory shape). |

### Modified upstream files

| Path | Change | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Streamer/Parser/PDF/PDFParser.swift` | Wraps the content-iterator factory: `NormalizingPDFContentIterator.Factory(wrapping: PDFResourceContentIterator.Factory())`. The sibling `search: ContentSearchService.makeFactory()` and `content:`/`positions:` wiring are upstream #792's. | Decorator wiring is fork-only; the rest is upstream. |

### Tests

| Path | Coverage |
| --- | --- |
| `Tests/StreamerTests/Parser/PDF/PDFTextNormalizerTests.swift` | 6 tests: within-paragraph join, paragraph-break preservation, hyphenation, multiple blank lines, empty, single-line. |
| `Tests/StreamerTests/Parser/PDF/NormalizingPDFContentIteratorTests.swift` | 6 tests: segment+highlight rejoin, hyphenation, locator preservation, end-of-iteration nil, non-text pass-through, `previous()` normalization. |

## Read Aloud resumes at the saved sentence

Upstream starts the first forward read at the first sentence of the content element the iterator returns for the start locator: a whole PDF page, an EPUB element. The fork starts at the utterance whose `href` and `Locator.Text` (the sentence plus the tokenizer's before/after context) equal the locator's, and at the element's start when none does.

### New files

| Path | Purpose | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/TTS/PublicationSpeechSynthesizer+Restart.swift` | `resumeIndex(from:in:)`: the index of the utterance matching the start locator, else 0. | Yes: any Readium app that saves an utterance locator restarts at its element's first sentence. |

### Modified upstream files

| Path | Change | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/TTS/PublicationSpeechSynthesizer.swift` | `start(from:)` keeps its locator in `startLocator` until the first `loadNextUtterances(_:)` has loaded utterances; that load's forward start index calls `resumeIndex(from:in:)`. Later loads find no locator. | With the new file. |

### Tests

| Path | Coverage |
| --- | --- |
| `Tests/NavigatorTests/TTS/PublicationSpeechSynthesizerRestartTests.swift` | Restarts at the serialized locator of a PDF page's second sentence (stopping and restarting the same synthesizer) and of an EPUB paragraph's (a new synthesizer); a locator whose text no longer matches starts at the page. |

## EPUB image and link menus

EPUB spreads disable WebKit previews at web-view construction. The gesture bridge
requests a native menu for an external link. Its Open Link action
takes the tap path (`spreadView(_:didTapOnExternalURL:)`). A link takes precedence over
an image inside it. Internal links have no long-press action.
[Outbound-link design](../../docs/ADR/0186-converted-container-link-disposition.md)

For a packaged bitmap, `EPUBPublicationMenu` offers Save Image and Share.
Long-press the image on iOS or right-click it on Catalyst. Both reflowable and fixed-layout spreads use the same menu (#3660).
Copy is available when the host supplies `Configuration.copyImage`. The host receives PNG
data only after the user selects Copy. A publication with a content-protection service gets
no image menu: Readium defines rights for text only, and the selection menu already drops
Share for such a publication. `EPUBMenuImage` limits input bytes and pixel dimensions before
decoding, and admits only the EPUB core raster types (JPEG, PNG, GIF, WebP) judged by the
bytes, since manifests often mislabel images. Save Image opens the Files export sheet
(`EPUBImageExport`: a save panel on Mac Catalyst, the Files browser on iOS) for a temporary
copy named after the resource, removed when the sheet finishes, so it needs no Photos access.
The bridge accepts resource addresses for menu presentation and has no operation that writes a clipboard.

The host chooses how to present the destination after Open Link. The action sheet omits
WebKit's Copy Link and Share actions. The navigator's WKUIDelegate configuration remains
available to WebKit for link requests it delivers through that delegate.

### New files

| Path | Purpose | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/EPUB/EPUBSpreadView+LinkContextMenu.swift` | `EPUBSpreadView` answers `WKUIDelegate`'s `webView(_:contextMenuConfigurationForElement:completionHandler:)` through `linkContextMenuConfiguration(forLinkURL:)`. A link the publication base (`relativize`) does not hold, and that is not `javascript:`, gets the menu; its item calls `openOutboundLink(_:)`. The title is `ReadiumNavigator.LinkContextMenu.openLink`, which a host overrides from its main bundle. | Yes — upstream has the same bypass. |

### Modified upstream files

| Path | Change | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/Resources/en.lproj/Localizable.strings` | Adds `ReadiumNavigator.LinkContextMenu.openLink` = "Open Link…". | Yes. |

### Tests

| Path | Coverage |
| --- | --- |
| `Tests/NavigatorTests/EPUB/EPUBSpreadViewLinkContextMenuTests.swift` | 12 tests: internal, outbound, `mailto:`, `javascript:` and no-link classification; the one-item menu, its default title, and its item taking the tap path; the spread view answering WebKit's selector; and the hook's configuration for an outbound, an internal and no link. That the menu replaces WebKit's on a device, with no preview request, is measured in the host app. |

## Outbound link clicks open no connection

A click on a link in a reflowable EPUB started a main-frame navigation, and WebKit connected to the target's host while it handled the click, before `webView(_:decidePolicyFor:decisionHandler:)` could cancel the navigation: the reader reached the host before a host app that confirms outbound links (Reader app #3016) had asked. Measured with a loopback listener: an accept at the tap, no bytes, the real request only on Open. A fixed-layout EPUB (its page is an iframe) and the PDF navigator did not connect.

`external-link-activation.js` now cancels the click of a link whose scheme or host differs from the document's, after posting its URL. It runs in its own content world, so a publication script can neither redefine what it calls nor post its message, and its listeners go on the window in the capture phase as it runs at document start, before any publication script. No publication script runs in a document served under the publication policy (its Content-Security-Policy allows no script to load or start), so the world and the capture phase matter for a publication served from its own base URL, the one kind whose scripts run. There two consequences follow, accepted: a publication script that handles an outbound link itself (cancels the click and shows something) now also raises the host's confirmation, and its handlers find the click already cancelled, so one that ignores cancelled clicks never runs for an outbound link. If the message cannot be posted the click is left to WebKit, so the navigation policy still asks. The policy also stays the path for what the script cannot see — a link shown through an SVG `<use>`, and before iOS 27 a link inside a closed shadow root — and for scripted navigation. In a frame sandboxed without `allow-scripts` the script runs but no listener does, and WebKit connects for a `target="_blank"` link in any frame, so the script finds its own listener dead and empties that document. `inert` would keep it visible, but an access key still activates an inert link. Links can be nested, and WebKit passes over one that is not live, so the click is cancelled when any link around it leaves the publication, not only the innermost. WebKit has an off-by-default setting, `MathMLDisableHrefOnNonAnchorElement`, after which a MathML `href` is no link; the outward search already covers that. From iOS 27 the script's world is allowed into closed shadow roots (`WKContentWorld.Configuration.allowAccessingClosedShadowRoots`). Before that, WebKit connects while it handles a click on an HTML link in one, whatever the web view's content rules say (`HTMLAnchorElement::handleClick`; measured on macOS 26.7.3). Under the publication policy that connection goes to the dead-end proxy for a public host, and to the host for a private address. A publication served from its own base URL connects before the policy asks. The Swift side has the last word on "internal": a posted URL the publication base holds opens inside the book. Design record: [ADR-0186 in the host repository](../../docs/ADR/0186-converted-container-link-disposition.md).

### New files

| Path | Purpose | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/EPUB/Scripts/src/external-link-activation.js` | Built into its own bundle, `readium-external-link-activation.js`. Cancels a click or `auxclick` — any button but the right one, as WebKit activates links with — on a link leaving the publication, after posting `externalLinkActivated` with its URL. A link is what WebKit treats as one: an HTML `a`/`area` with an `href`, an SVG `a` with `href` or `xlink:href`, a MathML element with `href`; an `a` of another namespace is not one. The search walks `composedPath()` outward to the first link that leaves, so a link in an open shadow root counts. Empties a document whose listeners do not run. Leaves alone a `javascript:` link and one on the document's own scheme and host; "own" is the document's `location`, never a `<base href>`, and for an `about:srcdoc` or `about:blank` frame its embedder's. | Yes. |
| `Sources/Navigator/EPUB/EPUBExternalLinkActivationBridge.swift` | Installs the bundle as a document-start user script in the `ReadiumExternalLinkActivation` content world and registers `externalLinkActivated` in that world only. From iOS 27 that world sees into closed shadow roots. | Yes. |
| `Sources/Navigator/EPUB/EPUBSpreadView+ExternalLinkActivation.swift` | Handles the message: a URL the publication base holds goes to `spreadView(_:didTapOnInternalLink:clickEvent:)`, any other to `spreadView(_:didTapOnExternalURL:)`; a body without a usable `href` is reported as `malformedLinkActivationBody` to `EPUBPageWorldLog`. | No — it reports to the fork-only `EPUBPageWorldLog`; upstream would need its own logging in its place. |

### Modified upstream files

| Path | Change | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/EPUB/EPUBSpreadView.swift` | Holds the bridge and installs it with the configuration; wires its activations to `didActivateExternalLink(_:)`; enables and disables its handler beside the locator bridge's. | Yes. |
| `Sources/Navigator/EPUB/Scripts/webpack.config.js` | One entry, `external-link-activation`. `index.js`, `gestures.js` and the reflowable and fixed bundles are unchanged. | Yes. |

### Modified fork files

| Path | Change |
| --- | --- |
| `Sources/Navigator/EPUB/EPUBPageWorldLog.swift` | Adds the `malformedLinkActivationBody` reason, at `.warning`. The file is fork-only (absent from `3.11.0`). |

### Tests

| Path | Coverage |
| --- | --- |
| `Tests/NavigatorTests/EPUB/EPUBSpreadViewExternalLinkClickTests.swift` | 4 hosted tests in a loaded web view. Reflowable and fixed layout's iframe: which clicks are already cancelled when they reach the link and are handed over exactly once (`https`, an element inside a link, an `a` without `href` inside an outbound link, `mailto:`, SVG `href` and `xlink:href`, MathML `href`, an image-map `area`, an open shadow root, a `srcdoc` frame, middle- and fourth-button `auxclick`s, a link the publication's own capture listener stops, an outbound link around another namespace's `a` and around an editable link into the book, a `<base href>` on the link's host, a page that replaced `URL` and `composedPath`), and which are left to WebKit and opened inside the book by its policy (another resource, a fragment, a MathML `href` in the book, another resource from a `srcdoc` frame) or do nothing (`javascript:`, no `href`, an HTML `a` with only `xlink:href`, a right-button `auxclick`). A page-world script cannot see the handler; a click the script cannot post is left to the policy. That no connection opens on a device is measured in the host app. |
| `Tests/NavigatorTests/EPUB/EPUBSpreadViewExternalLinkActivationTests.swift` | 7 tests: a body's `href` becomes the URL, including a `|` the web parser leaves unescaped and punycode and IPv6 hosts; a body without a usable `href` yields none; an activation reaches the delegate, one inside the publication opens inside it; a malformed one is reported and hands over nothing. |
| `Tests/NavigatorTests/EPUB/EPUBSpreadViewHosting.swift` | Test support: builds (with a frame), hosts and waits for real spread views. The load waits and their #1693 earned-skip rule moved here from `EPUBSpreadViewCommandOutcomeTests`, which now calls them; `waitUntil` reports at its caller. |
| `Tests/NavigatorTests/EPUB/CapturingLogger.swift` | Test support: the capturing logger, moved out of `EPUBPageWorldLogTests.swift`. |
| `Tests/NavigatorTests/EPUB/EPUBPageWorldLogTests.swift` | The new reason joins the level table and the warning-floor count. The log-interpolation scan covers every `*SpreadView*.swift` source, listed from the directory, so both `EPUBSpreadView+*.swift` extensions are in it. |
| `Tests/NavigatorTests/EPUB/EPUBSpreadViewCommandOutcomeTests.swift` | Calls the shared helpers instead of its private copies. |

## Locator command bridge and render readiness (ADR-0168, ADR-0152)

The host app lands citations, search results and stored locators precisely, and indexes EPUB text against the rendered DOM. Both need two things upstream does not have: one readiness authority per spread, whose per-document frame capability (not a render generation) says whether a step still acts on the same document, and a locator command surface that runs in an isolated content world, so a publication script can neither call it nor forge its answers. Upstream lands a locator by page-world `evaluateJavaScript` and reports no outcome. Here a navigation spends one absolute deadline across every rung, answers a typed outcome (`.landed` only when visibly landed, `.cancelled` when superseded), and binds a receipt to the world it landed in. Design records: [ADR-0168](../../docs/ADR/0168-render-faithful-epub-index-locator.md) and [ADR-0152](../../docs/ADR/0152-typed-citation-location.md) in the host repository; the operational laws are its [`docs/architecture/epub-render-readiness.md`](../../docs/architecture/epub-render-readiness.md) §§ 1–7.

This is the part of the fork that cannot become additive: readiness is stored state on upstream's spread views and `PaginationView`. Treat it as permanently divergent.

### New files

| Path | Purpose | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/EPUB/EPUBSpreadReadiness.swift` | `EPUBSpreadReadiness`, the one readiness authority per spread (initializing, ready, failed; position and decoration writers; command readiness), and `EPUBSpreadFrameCapability`, the opaque per-document token. | No — it is the readiness model. |
| `Sources/Navigator/EPUB/EPUBInitializationStabilityBudget.swift`, `EPUBInitializationStabilityInheritance.swift` | One stabilization budget per spread, and the active locator operation a cross-resource hop publishes so the target spread spends what is left of it instead of a fresh allowance. | No. |
| `Sources/Navigator/EPUB/EPUBLocatorCommandBridge.swift` | The isolated-world bridge: the content world, the capability hand-off, the frame registry that selects which frame a command or read runs in, and the commands themselves (locator navigation, progression jump, text uniqueness, decoration items). | No. |
| `Sources/Navigator/EPUB/EPUBLocatorCommandDecoder.swift` | Typed, fail-closed decoding of every command answer. | No. |
| `Sources/Navigator/EPUB/EPUBLocatorCommandReceipt.swift` | `EPUBLocatorCommandReceipt` (public) and `EPUBLocatorNavigationResult`: the world a landing bound, which later steps revalidate. | No. |
| `Sources/Navigator/EPUB/EPUBLocatorCommandWatchdog.swift`, `EPUBLocatorOperationDeadline.swift`, `EPUBMonotonicClock.swift` | The single absolute deadline per navigation, the monotonic clock it is read on, and the watchdog that bounds a `callAsyncJavaScript` WebKit may never resume. The navigator's `locatorClock` is a variable so that a test holding work itself can run on a clock its budgets never reach; set it before the view loads. | No. |
| `Sources/Navigator/EPUB/EPUBLocatorNavigationTaskQueue.swift` | Latest-request-wins locator navigation without overlapping the navigator's state machine. | No. |
| `Sources/Navigator/EPUB/EPUBNavigatorViewController+LocatorCommands.swift` | The navigator's additive command surface: bridge navigation, receipts, readiness waits, and the visible-text reads (`extractVisibleText(maximumLength:)`, `extractVisibleExcerpt(maximumLength:)`). Its `EPUBLocatorCommandState.afterHopForTesting` and the await on it are compiled only under `RENDER_FAITHFUL_NAV_TESTING`. | No. |
| `Sources/Navigator/EPUB/EPUBDecorationWriteGate.swift`, `DiffableDecoration+CommandItems.swift`, `Sources/Navigator/Decorator/DecorationApplyTaskQueue.swift` | Decorations go to the isolated world as typed command items, keyed on the frame capability, one apply at a time. | No — the host app bans the page-world path upstream uses. |
| `Sources/Navigator/EPUB/Scripts/src/reader-locator-commands.js` | Built into `readium-reader-locator-commands.js`. The frozen `readerLocatorCommands` object: capability acceptance (`acceptFrameCapability`, called natively) and a `pagehide` revocation that counts only a browser-dispatched event, locator and progression navigation, the progression read, frame waits that answer `cancelled` when superseded. Native registration, which accepts only the current capability, is what keeps a page script's forged capability out. | No. |
| `Sources/Navigator/EPUB/Assets/Static/scripts/readium-reader-locator-commands.js`, `readium-reader-locator-commands.js.map` | The committed command bundle and its source map, re-emitted by `pnpm run bundle`; the parent's bridge gate reads the map to prove the bundle carries no `utils.js`. | No (build artifacts). |
| `Sources/Navigator/EPUB/Scripts/src/native-log.js` | The native `log` without `utils.js`, so the isolated bundle installs none of `utils.js`'s page-world listeners. | Yes. |

### Modified upstream files

| Path | Change | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/EPUB/EPUBSpreadView.swift` | Stored readiness, capability and command bridge; installs and enables the bridge with the configuration. | No. |
| `Sources/Navigator/EPUB/EPUBReflowableSpreadView.swift`, `EPUBFixedSpreadView.swift` | Readiness phases around load, stylesheet and font settle, position commands as writers, and the hand-off to the bridge. The reflowable file also holds `EPUBScrollAnimationCoordinator`, whose `fallbackDelay` is a variable for tests only. | No. |
| `Sources/Navigator/EPUB/EPUBNavigatorViewController.swift` | Stored locator command state and the navigation queue; `go(to:options:)` answers through the typed `goToLocator(_:options:)`. The rest is in `+LocatorCommands.swift`, at the cost of some members widened from `private`. `spreadStabilityBudget`, passed to every spread it builds, is a variable for tests only, and so is its `turnSettleCap`. | No. |
| `Sources/Navigator/Toolkit/PaginationView.swift` | Load generations and page-command continuation registries; `PageCommandOutcome`. | No. |
| `Sources/Navigator/Decorator/DiffableDecoration.swift` | `DecorationApplyTransaction`. `DiffableDecoration+HTML.swift` is deleted. | No. |
| `Sources/Navigator/EPUB/Scripts/src/rect.js` | Takes `log` from `native-log.js`. | Yes. |
| `Sources/Navigator/EPUB/Scripts/webpack.config.js` | One entry, `reader-locator-commands`. | No. |

### Tests

| Path | Coverage |
| --- | --- |
| `Tests/NavigatorTests/EPUB/EPUBSpreadReadinessTests.swift` | Readiness transitions, writers, generation non-regression, capability identity. |
| `Tests/NavigatorTests/EPUB/EPUBLocatorFrameRegistryTests.swift` | Registration binds to the capability: an old document, a same-URL reload or a nested frame cannot register. |
| `Tests/NavigatorTests/EPUB/EPUBLocatorCommandDecoderTests.swift`, `EPUBLocatorCommandReceiptTests.swift`, `EPUBLocatorCommandWatchdogTests.swift`, `EPUBLocatorOperationDeadlineTests.swift`, `EPUBLocatorNavigationTaskQueueTests.swift` | Decoding, receipt currency, the watchdog bound, the one-deadline arithmetic, latest-request-wins. |
| `Tests/NavigatorTests/EPUB/EPUBInitializationStabilityBudgetTests.swift`, `EPUBInitializationStabilityInheritanceTests.swift` | One budget per spread; a hop's target spends the operation's remainder. |
| `Tests/NavigatorTests/EPUB/EPUBSpreadViewCommandOutcomeTests.swift`, `EPUBNavigatorPageCommandOutcomeTests.swift`, `EPUBNavigatorLocatorStateOwnershipTests.swift` | Typed outcomes from real spread views and the navigator; who owns the locator state. |
| `Tests/NavigatorTests/EPUB/EPUBDecorationWriteGateTests.swift`, `Tests/NavigatorTests/Decorator/DecorationApplyTransactionTests.swift` | Decoration writes resolve one document per spread and apply as one transaction. |
| `Tests/NavigatorTests/EPUB/EPUBLocatorDecorationActivationTests.swift` | A decoration activation message is accepted only with a matching identity, an id in the activated set, the expected keys and finite, in-range geometry. |
| `Tests/NavigatorTests/Toolkit/PaginationViewCurrentPageTests.swift` | Page-command continuations across load generations. |

## Settled location reporting (#3226)

Upstream's reflowable spread caches the first and last numbers the page world posts in `progressionChanged` and reports them through `navigator(_:locationDidChange:)`. A message dropped while the spread is busy loses the measurement, any publication script can post the same message, and the navigator assigns its location after suspending for table-of-contents metadata without checking what it computed is still showing. The fork reports a progression measured where the spread settled: the page-world message only asks for a read, the read runs in the isolated command world under the frame capability, one physical WebKit call per web view carries it, and the location commits at the spread's accepted observation and again at the navigator's current calculation. Design record: [ADR-0195](../../docs/ADR/0195-settled-epub-location-is-a-capability-bound-measurement-committed-twice.md) in the host repository; the operational laws are its [`docs/architecture/epub-render-readiness.md`](../../docs/architecture/epub-render-readiness.md) § 8.

### New files

| Path | Purpose | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/EPUB/EPUBLocationObservation.swift` | The spread's observation scheduler: hints that only ask, one read at a time, a retained obligation, one bounded retry (also for an incomplete passage capture), explicit unavailable states and the recovery grants (`EPUBObservationGrant`). `pendingWork` and `onPendingWorkChange` tell the navigator's commit wait what the spread still owes. | No — it rests on the readiness model. |
| `Sources/Navigator/EPUB/EPUBLocationTransport.swift` | The single outstanding location call per web view, a read or a capability injection; only WebKit's completion frees it. | No. |
| `Sources/Navigator/EPUB/EPUBPositionQuote.swift` | `positionQuote(at:)` returns the bounded passage for the published location. A change to the passage alone reaches `EPUBPositionQuoteObserver` without a second location report. | No. |
| `Sources/Navigator/EPUB/Scripts/src/position-quote.js` | `capturePassage` reads up to 128 UTF-16 units at the first visible caret. It finds the page by bisecting each level of the DOM for the content whose boxes all end a viewport or more before it, then walks node by node from there, so the text before the page costs a few measurements, not one per node. That rests on in-flow text running along the progression axis in document order; the one-viewport margin covers text drawn slightly out of order, such as an overflowing word or a float. A capture that runs out of its budget answers `false`, which no later read reuses; the observation reads it once more, then publishes the location without a passage. A receipt lets repeated measurements reuse a complete passage. For `PageLocation.savedPosition`, `nearestPassage` ranks exact matches by layout distance to the scroll target the saved progression lands on. The search runs in 8 ms slices and hands the page back between them; a layout change during a pause abandons it, and a cancellation there answers `cancelled`. A tie, a miss, an incomplete search or an unverifiable landing preserves the progression fallback. | No. |
| `Sources/Navigator/EPUB/EPUBLocationPublication.swift` | The navigator's commit: one calculation at a time, `EPUBPublicationKey` currency, `hold()`/`release()` for a resource hop, and `rebuildLocation()`, where a spread rebuild starts. `awaitPendingCommit()` waits, within `calculationBudget`, until no commit is still to come. | No. |
| `Sources/Navigator/EPUB/EPUBNavigatorViewController+PendingLocationCommit.swift` | `awaitPendingLocationCommit()` (public) and `EPUBPendingLocationCommit`: a host saving the position on dismiss waits for a location still being calculated, so it saves the place on screen (#3080); its `deadlinePassed` says whether the wait ended on a deadline, its own or an expired calculation's budget, with the move uncommitted. `EPUBSpreadLocationWork`, what the current spread still owes. | No — it rests on the publication and the observation. |
| `Sources/Navigator/EPUB/EPUBReflowableSpreadView+LocationObservation.swift` | When a read may start (`observationEligibility`) and the scroll and scene signals that ask for one. | No. |
| `Sources/Navigator/EPUB/EPUBSpreadView+ScrollSettlement.swift` | The scroll view's settlement callbacks a reflowable spread overrides. | No. |
| `Sources/Navigator/EPUB/EPUBSpreadView+MeasuredPosition.swift` | `measuredPosition()` and `measuredProgression(of:)`, the spread's measurement for a rebuild and a selection. | No. |
| `Sources/Navigator/EPUB/EPUBUserNavigationInput.swift` | `navigatorWillBeginUserNavigation(_:)` (public delegate, empty default), forwarded from a native drag and a VoiceOver scroll, so a host can tell user input from a report. Holds only the empty defaults; the requirements and forwards are in the upstream files below. | Yes, together with those requirements and forwards. |
| `Sources/Navigator/EPUB/EPUBNavigatorViewController+Selection.swift` | `selectionLocation(of:in:)`: a selection's locator for the resource the showing spread reported. | No. |
| `Sources/Navigator/EPUB/EPUBViewportAndLocationCalculator+Resource.swift` | `locator(ofResourceAt:progression:readingOrder:positionsByReadingOrder:title:)`, a synchronous locator for one resource. | No — only the fork's `selectionLocation(of:in:)` calls it. |
| `Sources/Navigator/EPUB/EPUBVisibleTextExcerpt.swift` | `EPUBVisibleTextExcerpt` (public): visible text and the resource it was read from. | No — only the fork's `extractVisibleExcerpt(maximumLength:)` produces it. |
| `Sources/Navigator/EPUB/Scripts/src/progression.js` | Pure `measureProgression()` and `progressionScrollTarget(progression)`, imported by the page-world hint and the isolated read alike. | No — the scripts are permanently divergent (the host's `docs/architecture/swift-toolkit-fork.md`). |

### Modified upstream files

| Path | Change | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/EPUB/EPUBReflowableSpreadView.swift` | Stored observation; `progressionDidChange` only hints; the `progression(in:)` override and its cached range are deleted, so a page-world number has nowhere to go; `publicationInput()` answers the accepted observation; the progression jump is the isolated command; the anchor landing of a pending location waits out late frames, because its miss falls back to the locator's progression, and spends the deadline of the command or initialization placing it. | No. |
| `Sources/Navigator/EPUB/EPUBSpreadView.swift` | The base `progression(in:)` is folded into `publicationInput()`, answered only for a ready fixed spread. `EPUBSpreadViewDelegate.spreadView(_:selectionDidChange:in:frame:domRange:)` carries the selection's reading-order index. `EPUBSpreadViewDelegate` gains the `spreadViewWillBeginUserNavigation(_:)` requirement, called first in `scrollViewWillBeginDragging`. | No. |
| `Sources/Navigator/EPUB/EPUBFixedSpreadView.swift` | Tells its delegate its pages changed when it becomes ready. | No. |
| `Sources/Navigator/EPUB/EPUBNavigatorViewController.swift` | Stored `EPUBLocationPublication`, built with `initialLocation:` and `position:`; `capturePublication` and `commitPublication(_:)` replace `computeCurrentLocationAndViewport` and `notifyCurrentLocation`; `_reloadSpreads()` rebuilds at `locationPublication.rebuildLocation()` where upstream reads `currentLocation`; `positionsByReadingOrder` widened to `private(set)`; stored `loadedTableOfContentsTitleByHref`, written by `tableOfContentsTitleByHrefTask`, whose capture list is `[publication, weak self]`. `EPUBNavigatorDelegate` gains the public `navigatorWillBeginUserNavigation(_:)` requirement, called from the spread's forward and from `accessibilityScroll`. | The capture list is (it fixes a reader kept alive by an unanswered table of contents); the rest is not. |
| `Sources/Navigator/Toolkit/PaginationView.swift` | `paginationViewWillBeginUserNavigation(_:)` delegate requirement (default in `EPUBUserNavigationInput.swift`). | Yes. |
| `Sources/Navigator/EPUB/Scripts/src/utils.js` | The hint measures through `progression.js` and posts nothing for unmeasurable geometry. | No — it rests on the fork's `progression.js`. |
| `Sources/Navigator/EPUB/Assets/Static/scripts/readium-reflowable.js`, `readium-fixed.js` | Re-emitted bundles. | No (build artifacts). |

### Modified fork files

| Path | Change |
| --- | --- |
| `Sources/Navigator/EPUB/EPUBLocatorCommandBridge.swift` | `readProgression(targetHREF:deadline:completion:)` and `progressionReadOutcome`; `navigate(toProgression:targetHREF:animated:deadline:)`, which runs in the main frame before the document's frame registers; capability injection goes through the transport; `navigate(locatorJSON:…)` takes `toleratesLateFrames`; a navigation command whose caller is cancelled is invalidated in the page, because WebKit does not cancel the script. |
| `Sources/Navigator/EPUB/Scripts/src/reader-locator-commands.js` | `readProgression(expectedCapability)` and `navigateProgression`; a reflowable hand-off forwards the capability to no child frame; `navigateLocator` requires `toleratesLateFrames`, which counts a late frame as a frame in the frame before its scroll, its viewport wait and its settle. |
| `Sources/Navigator/EPUB/EPUBSpreadReadiness.swift` | `onStateChange`, called on every state change, which the observation listens to; the stability budget is `nonisolated`. |
| `Sources/Navigator/EPUB/EPUBNavigatorViewController+LocatorCommands.swift` | A resource hop holds publication until its landing ends; `extractVisibleExcerpt(maximumLength:)`, which `extractVisibleText(maximumLength:)` wraps. |

### Tests

| Path | Coverage |
| --- | --- |
| `Tests/NavigatorTests/EPUB/EPUBSettledLocationReportingTests.swift` | Real navigators and web views against a DOM oracle: page turns (LTR, RTL, animated), native scroll in paged, scroll and vertical-writing layouts, progression and element jumps, an element jump whose every command-world frame comes late and one the user interrupts, a locator navigation tolerating late frames through each of its waits and one that does not ending at its first, a jump into another resource, a jump or a page turn back into a chapter still being placed as a neighbor and a jump its host cancels, poisoned hints, reloads before a publication, during a hold and on a fixed layout, the visible excerpt and selection locator on the showing spread, and `awaitPendingLocationCommit()`: at once when idle, the turned-to place after a turn into another resource, at once for a blocked spread, a spread that blocks mid-wait, and the callback it installs. The animated turn runs in a host that never animates, and no test drives a real touch. |
| `Tests/NavigatorTests/EPUB/EPUBSpreadViewCommandOutcomeTests.swift` (also listed above) | Spread-level reporting: both registration orders, a command or native scroll revoking the accepted sample, the scroll-end callbacks, `publicationInput()` for reflowable and fixed spreads, a selection before any measurement, native input forwarded before reports, and a page turn settling on the scroll-quiet signal. |
| `Tests/NavigatorTests/EPUB/EPUBLocatorFrameRegistryTests.swift`, `EPUBSpreadReadinessTests.swift`, `Tests/NavigatorTests/Toolkit/PaginationViewCurrentPageTests.swift` (also listed above) | A reflowable main frame's re-registration replaces its handle; every readiness change is reported in order; a native drag is admitted before the page changes. |
| `Tests/NavigatorTests/EPUB/EPUBLocationObservationTests.swift` | The scheduler's state contract: one read at a time, retained obligation, the fixed hint window, one bounded retry, unavailable states, grants; `pendingWork` and an `onPendingWorkChange` report for each of its inputs. |
| `Tests/NavigatorTests/EPUB/EPUBLocationTransportTests.swift` | One physical call per web view; a deadline that frees no slot; completions that cannot keep their owner alive. |
| `Tests/NavigatorTests/EPUB/EPUBLocationPublicationTests.swift` | Idle gating, one calculation at a time, key currency, expiry and late exit, holds, the rebuild location; the pending-commit wait: its at-once returns, the deadline from the wait's start, an expired calculation's budget ending it (before the wait, mid-wait, and beside a blocked spread), deferred re-evaluation, the navigation and hold terms, each spread term, and the waiter's lifecycle; a released publication's calculation commits nothing once its task ends. |
| `Tests/NavigatorTests/EPUB/EPUBScrollAnimationCoordinatorTests.swift` | The animation coordinator resumes only the matching request on cancellation, a stale request or waiter cannot clear a newer one, and a superseded wait's fallback leaves the newer wait to its own timer. |
| `Tests/NavigatorTests/EPUB/EPUBViewportAndLocationCalculatorTests.swift` (upstream file) | Adds the single-resource locator. |

## A closed EPUB navigator can release while positions are loading

`EPUBNavigatorViewController.viewDidLoad()` holds the positions loader across the
await and captures the navigator weakly. `CompletionList` keeps pending CSS
updates, decoration applies, and decoration interaction replays with the
navigator until initialization completes. Applies then enter the existing
per-group queue. Interaction replays keep their asynchronous handoff, which
lets a newer apply supersede an older one on the same main-actor turn.

`EPUBNavigatorInitializationLifetimeTests` holds the positions service and
checks deallocation after closing with each kind of pending work. A kept-open
navigator renders queued decorations and preserves supersession across observer
registration.
Upstream #958 already applies CSS updates from a weak `whenInitialized`
callback. The positions fix can be ported upstream independently of the fork's
decoration queue.

## Speech synthesizer isolation (backport of upstream #808 and #832)

`PublicationSpeechSynthesizer` wrote `state` from the host's thread (`pause()`, `stop()`, called on
the main actor) and from the cooperative pool (`play()`, inside `currentTask`), and its `didSet`
notified the delegate from a new task that read `state` again when it ran. A read racing a write
could tear the enum's `Locator` payload; the host app's read-aloud view model crashed with
`SIGSEGV` in `URL.absoluteString`, reached from `Locator.jsonString()`, during a full Catalyst test
run. Upstream gave the type one owner, the main actor, in two steps: #808 (`250cbadbb`) isolated the
synthesizer, and #832 (`566f3a617`, "Migrate `ReadiumNavigator` to Swift 6") isolated `TTSEngine`
and `AVTTSEngine`. Both are in 4.0.0-alpha.1. This branch carries the TTS slice of both, plus
fixes upstream does not have.

### Modified upstream files

| Path | Change | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/TTS/PublicationSpeechSynthesizer.swift` | From #808: `@MainActor` on the class, the delegate called synchronously from `state`'s `didSet` and the engine-failure path, `defaultTokenizerFactory` `nonisolated` (#808's own state; #832 later drops it under Swift 6). Fork adaptation: `EngineFactory` is `@MainActor () -> TTSEngine`, because a Swift 5.10 default argument cannot call the main-actor `AVTTSEngine()` initializer; upstream keeps `() -> TTSEngine` and relies on Swift 6's isolated default arguments. Fork fixes: a playback task that a later command superseded never writes `state` and never reaches the engine; each new task waits for the one it replaces before it touches the content iterator, so one task at a time uses it; `next()`/`previous()` move the cursor at once when no move is pending and the utterance is loaded, and report that utterance at once, so a pause while the replaced task still returns keeps it; a start, any other skip, and the automatic advance are pending moves (`pendingMoves`) until `finishMovesAndPlay()` makes them in order, so a pause or a skip that supersedes one loses no move (a start or a stop drops them), `resume()` finishes the moves a pause interrupted, and a move off either end of the publication leaves the ones after it to be made; a skip that overtakes the automatic advance counts from the utterance that ended, which `state` still names: `next()` replaces the advance, and `previous()` takes it back first; a superseded load still stores its utterances, unless a start or a stop replaced the iterator, so the iterator and `utterances` stay on the same element and no text is lost or repeated; a move that finds nothing after elements without text, such as a cover image, records which side of the loaded element the iterator is on (`iteratorOverrun`), and the next load the other way passes over that element instead of speaking it again; `resume()` with nothing paused interrupts nothing; a word-range report refines only the utterance being played, so one reported after a pause cannot bring `.playing` back; `start(from:)` no longer starts the audio session itself, but owes a start (`owesSessionStart`) that `report(_:)` makes before the first utterance reaches the engine, whether the start or a skip that replaced it found that utterance, so a start with nothing to speak interrupts no other app's audio; `voiceWithIdentifier(_:)` is `async`, and `play(_:)` awaits the voice and checks again that nothing superseded it before it reaches the engine. The `isolated deinit` ends the audio session before the synthesizer is freed (§ Audio playback starts meet a gate). | Isolation: upstream already. Fixes: yes. |
| `Sources/Shared/Publication/Services/Content/Iterators/PublicationContentIterator.swift` | Entering a resource backward returns its last element: an iterator opened at progression 1.0 stands before that element, so the first call is `next()`, and the iterator becomes the current one only after it, so a retry of an interrupted load opens the resource at its end again. `previous()` alone passed over the last paragraph or page of the previous resource. A resource entered in either direction becomes the current one only once it has returned an element, so running off the publication past a resource without elements, or a read that throws, leaves the iterator on the element it was on. When a resource entered backward has nothing ahead, such as a PDF whose last page is blank, `previous()` finds its last element. | Yes. |
| `Sources/Navigator/Toolkit/CursorList.swift` | `isEmpty`, which the synthesizer reads to tell whether an element is loaded before it records `iteratorOverrun`. | Yes. |
| `Sources/Navigator/TTS/TTSEngine.swift` | From #832: `@MainActor` on the protocol. Fork fix: `voiceWithIdentifier(_:)` and its default are `async`, because finding a voice can wait on another process. | Isolation: upstream already (#832). Fix: yes, a source break for callers; an engine with a synchronous method still conforms. |
| `Sources/Navigator/TTS/AVTTSEngine+VoiceLookup.swift` | New file: `VoiceRequest`, `VoiceLookup`, `findVoice(_:)` and the serial queue every engine's lookups share. | Yes. |
| `Sources/Navigator/TTS/AVTTSEngine.swift` | From #832: `@MainActor` on the class, the cancellation handler hops to the main actor before it touches the state machine, and the `AVSpeechSynthesizerDelegate` conformance is `@preconcurrency`, in an extension. The nested `Task` class (#832's `@MainActor SpeechTask`) is not renamed or isolated, so the hop is spelled `_Concurrency.Task`. Fork fixes: `speak` called from an already-cancelled task returns without reaching AVFoundation, and every task the state machine drops is finished, so no `speak` call is left waiting forever. A cancellation on the main thread stops speech that has started before it returns, instead of from a posted task: a pause or a stop reports not playing right after it, and in the background that report deactivates the audio session, which `AVAudioSession` requires to happen after the audio stops. An utterance cancelled before its `didStart` still stops only at `didStart`, after that report, since the state machine sends the synthesizer nothing while it starts. The synthesizer and the voice lookup are injectable through an internal initializer, for tests. `speechRange(_:in:)` converts AVFoundation's UTF-16 offsets directly, so a valid range in text with combining marks reaches the caller. The voice for each utterance, and `voiceWithIdentifier(_:)`, are looked up off the main thread before the state machine sees the utterance (`AVTTSEngine+VoiceLookup.swift`): `AVSpeechSynthesisVoice(identifier:)` and `(language:)` wait on the speech daemon and held the main thread for over 100 s on a simulator. `admitsSpeech`, an initializer closure that answers `true` by default, is asked after that lookup and before the utterance is handed over, so a host that refuses speech during the wait is not overtaken by it. | Isolation: upstream already. Fixes: yes; `TTSEngine.voiceWithIdentifier(_:)` and the synthesizer's become `async`, a source break for their callers. |
| `TestApp/Sources/Reader/Common/TTS/TTSViewModel.swift` | From #808: `@MainActor` on the class and on `Settings`' initializer, which reads the synthesizer, so the TestApp CI build still compiles. Fork: `voiceWithIdentifier(_:)`, which a view reads synchronously, searches `availableVoices`, because the synthesizer's lookup is `async`. | Isolation: upstream already (#808). The lookup goes with the `async` change. |

Not carried: #808's audio-session half, a token-returning `start` and `end(with:)` that replace
`AudioSessionManaging`'s methods. The fork takes a narrower step (§ Audio playback starts meet a
gate): `start(with:isPlaying:)`, `end(for:)` and `user(_:didChangePlaying:)` are main-actor and
synchronous, and the navigator and the synthesizer end their sessions from an `isolated deinit`.

### Tests

| Path | Coverage |
| --- | --- |
| `Tests/NavigatorTests/TTS/PublicationSpeechSynthesizerStateTests.swift` | The delegate has heard `.playing` then `.paused` when `pause()` returns; a word range reported after a pause leaves it paused; two skips in a row move two utterances on and the superseded one never reaches the engine, also across a paragraph end; a new utterance starts only once the engine has returned the one it interrupts; a pause while a skip or the automatic advance waits for its utterance resumes with that utterance; a skip while the automatic advance loads counts from the utterance reported last; a skip taken back during a load returns to the utterance it left, and nothing is lost or repeated after it; a skip while a start loads counts from its locator; a skip back after the end speaks the previous utterance, and a skip off either end does not drop the one after it; a skip off either end, or an automatic advance off the end, over an image, an image-only page or an empty resource changes nothing that is spoken after it, also when a pause interrupts it or a second skip interrupts the return; a skip back after a start that found nothing speaks the last paragraph, and a restart after a skip that found nothing speaks the first; a restart during a load starts over; a start locator applies to the first load only. |
| `Tests/SharedTests/Publication/Services/Content/Iterators/PublicationContentIteratorTests.swift` | Iterating backward across resources returns every element, turning back at a boundary returns the adjacent one, an empty resource is passed over, and retrying an interrupted entry returns the last element. Running off either end past empty resources, or a read of the next resource that throws, keeps the position, and a resource that ends with a blank page is entered at its last element. |
| `Tests/NavigatorTests/TTS/AVTTSEngineSpeechRangeTests.swift` | The range converter selects a whole word with combining marks from its UTF-16 offsets. |
| `Tests/NavigatorTests/TTS/AVTTSEngineCancellationTests.swift` | A pause and a stop stop speech that has started before the audio session hears that the synthesizer no longer plays. |
| `Tests/NavigatorTests/TTS/AVTTSEngineVoiceLookupTests.swift` | The voice for an utterance and a saved voice are looked up off the main thread, and the utterance speaks with the voice found; an utterance cancelled, or refused by `admitsSpeech`, during its lookup never reaches AVFoundation. `PublicationSpeechSynthesizerStateTests` covers the same stop one level up, and that a saved voice speaks once its lookup answers. |

## Audio playback starts meet a gate, and a pause wins over a pending start

`AudioNavigator.play()` starts the engine in a task, and `pause()` did not cancel it. Three starts
come from the navigator itself and pass through no host control: the restart after a seek or a
jump made while playing, and the advance to the next resource. A host that silenced the engine
was undone by a start already issued, which ran on the next main-actor turn. A pause tapped while
a first play was still loading was lost the same way.

### Modified upstream files

| Path | Change | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/Audiobook/AudioNavigator.swift` | `AudioNavigatorDelegate.navigatorShouldStartPlayback(_:)` (default `true`), asked when the start task begins and again once the first resource has loaded. `pause()` cancels the pending start task; `playPause()` counts a pending start as playing. The advance to the next resource is kept as that task. `seek(to:)` and `go(to:)` pause the engine directly, so a seek keeps a pending play and `play()`'s own opening jump does not cancel it. A start task clears itself once it ends uncancelled. A seek or a jump made while the engine plays or buffers (`.loading`) owes a restart. Seeks and jumps in flight together owe one, played once the last settles, and a `play()` asked meanwhile joins it rather than starting the engine mid-seek. `pause()`, `close()` and the toggle cancel that restart even while a seek or jump is in flight. A jump that fails cancels it, unless a joined `play()` asked for it. A jump to an href outside the reading order is refused before the engine is paused, so it leaves playback alone. The audio session starts only after the last gate check admits the start, and before the engine plays, so a refused start interrupts no other app's audio. A play after a load that threw leaves the session off too, unless loading again succeeds: `hasLoadedAsset` is cleared before each load, since `EnhancedAudioEngine` drops its file before a load that throws and then ignores a play without a report. `AVPlayerEngine`'s load never throws, so with it a play of an unreadable resource still turns the session on. A play with nothing left to play leaves the session as it is: `play()` starts it only when the engine does not answer `isAtEnd`, then plays the engine either way, so a play at the end of an earlier resource still advances when `navigator(_:shouldPlayNextResource:)` allows it, and the next resource's own start turns the session on. `AVPlayerEngine` keeps the default answer, `false`: at the end it reports playing for a moment before it pauses, so with it a play at the end of the last resource still turns the session on. A `play()` or `preload()` after a failed load loads that resource again (`loadCurrentLocation()`), and a jump back to the previous resource loads it again. The `deinit` is `isolated`, and stops the engine synchronously instead of posting the stop to the main queue. | Yes |
| `Sources/Shared/Toolkit/Media/AudioSession.swift` | `AudioSessionManaging.start(with:isPlaying:)` is `@MainActor`, and `AudioSession` activates the session before it returns instead of posting a task, so an engine started next plays in an active session. A start for the current user activates a session that ended under it, as on going to the background while paused. `init()`, `appDidEnterBackground()` and the `isSessionStarted` getter are internal, for tests. This is a narrower step than #808's audio-session half (below). `end(for:)` is `@MainActor` too and ends the session before it returns, so a start that follows for the same user is never taken back by a late end; upstream posted it. `AudioNavigator` and `PublicationSpeechSynthesizer` end theirs from an `isolated deinit`, which also keeps an end from reaching a later user allocated at a freed user's address. `user(_:didChangePlaying:)` is `@MainActor` and synchronous as well, as in #808: posted as a task, a pause's or a failed start's report could end the session a later start had turned on, or end it while the engine played, as after a seek in the background. A report of not playing in the background ends the session even when the session never heard its user play, so a failed start reported there does not keep other apps' audio interrupted; upstream ignores that report as unchanged. `isApplicationActive` is internal, for tests. The session registers one interruption observer, at its first start, and never removes it, since the handler acts only for a current user: upstream registered one at every activation and dropped the token without removing it, so each activation after a background end added a handler. A session ended in the background, after the engine paused for a call, still hears the call end. `isSessionStarted` is set only by an activation that succeeded, so a failed one is tried again at the next start, and it is cleared when an interruption begins, since the system has deactivated the session. An interruption ending only calls the user's `play()`: the session turns on again through the user's own start, once it admits the resume, so a refused resume interrupts no other app's audio. Upstream called `setActive(true)` first. An `activations` count is internal, for tests. | No: #808 replaces the protocol |

### Modified fork files

| Path | Change |
| --- | --- |
| `Sources/Navigator/Audiobook/AudioEngine/AudioPlaybackEngine.swift`, `Sources/Navigator/Audiobook/AudioEngine/EnhancedAudioEngine.swift` | `AudioPlaybackEngine.isAtEnd` (default `false`): nothing is left to play, so `play()` only reports the item finished. An engine that answers `true` must report that without starting any audio. `EnhancedAudioEngine` answers from the frame a play would start at, and its `play()` finishes there before it connects its nodes or starts its `AVAudioEngine`, since either can activate the audio session by itself. An engine's `load` must not start any audio or activate the session. It connects its nodes at a file's first play, not at its load: the first read of `AVAudioEngine.mainMixerNode` opens the output and activates the audio session, so `AudioNavigator.preload()` stopped other apps' audio, in a session that `AudioSession` did not know of and never ended (measured on an iPad with iOS 27.2.1, where `prepare()` was not the trigger). A first play over another app's audio now takes the 0.8 seconds the system needs to stop that audio, which the load took before. |
| `Sources/Navigator/Audiobook/AudioEngine/EnhancedAudioEngine.swift` | `scheduleFile(_:from:)` schedules what is left of the file as back-to-back segments of at most `segmentFrameLimit` frames, because `AVAudioPlayerNode` counts a segment's frames in 32 bits: 27 hours at 44.1 kHz. Only the last segment reports its end, so the finish is still reported once, after the last sound is heard. A load refuses a file whose header claims more than 2^42 frames, 3 years at 44.1 kHz, which bounds how many segments a play queues. It also refuses a file whose header gives a sample rate of 0 or NaN, which the nodes cannot be connected at. |
| `Sources/Navigator/Audiobook/AudioEngine/EnhancedAudioEngine.swift` | An output that is lost ends playback paused, in place, where AVFAudio raises Objective-C exceptions that Swift cannot catch. A start waits, on the main actor and for at most `outputWait` (5 seconds), until the output has rendered a cycle, and starts the node with `play(at:)`, which does not wait: `AVAudioPlayerNode.play()` raises when no cycle comes. iOS 27's throwing `playAudio()` can replace the wait once iOS 27 is the oldest supported version. `pause()`, the end of a file and a lost output stop the `AVAudioEngine`, so the next start opens the current route; a skip therefore restarts the hardware. The time update, which also runs during a scroll or a drag, keeps the time played, and ends paused once the audio engine has stopped or has rendered nothing for `outputWait`. A file finishes when its last sound was played back (`.dataPlayedBack`), and reports paused before it reports the finish. A player that was only stopped reports its segment as done too, so the finish asks whether the player still plays, not how near the end it is: a file cut short finishes where its audio ends. `seek(to:)` stays between the start and the end of the file. A silence is not timed across a pause. |

### Tests

| Path | Coverage |
| --- | --- |
| `Tests/SharedTests/Toolkit/Media/AudioSessionTests.swift` | `start(with:isPlaying:)` has activated the session when it returns, activates it once across repeat starts, and activates it again for a user whose session ended on going to the background or whose interruption began. A failed activation (long-form audio that mixes with others) leaves the session inactive and is tried again. An interruption ending resumes the user once after three starts, once after a session activated again, and once after its session ended in the background, and activates nothing by itself. A start that fails in the background has ended the session when its report returns, one that fails while the app is active keeps it, and a start right after a failed one stays active. A playing report activates a session ended in the background, a session whose user reported playing outlives going to the background, and a report from an earlier user leaves the current user's session on. A start for another user ends the first user's session, applies the new user's configuration and resumes only the new user. The test cannot see a direct `AVAudioSession.setActive(true)` that bypasses `startSession`: the simulator exposes no activation state. |
| `Tests/NavigatorTests/Audio/AudioNavigatorStartTests.swift` | Each test is bounded to a minute, so a held load or seek never released fails rather than hangs: the fake engine's holds end when the waiting task is cancelled, a seek or jump the test awaits runs as an `async let` child that the limit cancels, and a release made before the call arrives is kept for it. A pause, the toggle and `close()` cancel the restart that a seek or jump in flight owes, and a toggle after a failed jump starts again, at the resource that jump was for; a jump back after a failed load loads the previous resource again; a preload after a failed load loads the resource the navigator opens at; the same held seek and jump, released unpaused, play again as the positive controls. A start refused after the first load leaves the audio session off; the session starts after the load and before the engine plays. A pause cancels a pending play, a seek's restart and a pending advance; a refused start leaves the engine and the audio session idle; the gate is asked again after the first load and refuses a seek's restart; the gate refuses an advance; a toggle pauses a pending start, leaving the audio session unstarted, and starts again after a start ran to its end, after the last resource ends, and after the next resource fails to load; a first play survives its own opening jump and a seek. The restart and the advance playing unheld are the positive controls. A jump to an href outside the reading order leaves the engine playing, and the seek after it still restarts. A seek or jump made while the engine buffers owes a restart, and the toggle pauses a buffering engine. Seeks and jumps in flight together restart once, after the last lands; a `play()` made meanwhile joins that restart and, if a jump fails to load, loads that resource again and plays it, a jump that fails cancels a restart nobody joined, and `pause()` and `close()` cancel a joined play as well. |
| `Tests/NavigatorTests/Audio/AudioNavigatorAudioSessionTests.swift` | The injected session starts on play, and stays off, with the real `EnhancedAudioEngine`, for a play whose first load fails and for one made after a later load failed, until the resource can be read again. With the same engine it stays off for a play, and for a toggle, at the end of the last resource, where the play opens no output either, and a play after that resource was heard to its end neither starts it again nor ends it. A play at the end of an earlier resource plays the next one with the session started once, and one just before the end plays with it started. It follows the engine's playing changes, and ends on `close()`, which stops the engine at once and leaves the navigator free to be released. A navigator released without `close()` ends its session and stops its engine from its `isolated deinit`, once each, before the release returns. |
| `Tests/NavigatorTests/Audio/EnhancedAudioEngineTests.swift` | `testAPlayAtTheEndFinishesWithoutStartingTheAudioEngine`: a play at the end of the file reports it finished on an `AVAudioEngine` that cannot start. `testALoadLeavesTheOutputToThePlay`: a loaded file leaves the `AVAudioEngine` without an output node, and its play adds one. The simulator exposes no activation state, so the test watches the node that activates the session on a device. `testALaterFilePlaysInItsOwnFormat`: the nodes are connected again for a file in another format than the one before it, whose first play starts at the time sought before it. A file of more frames than one segment can hold plays, from a sparse fixture that takes almost no disk space. With a shortened segment, every step of a file is heard in order with no gap from a seeked start to the end, which is reported once, and a player stopped before the last segment ends paused. With segments still queued, a seek plays only from the new time and a resume plays the rest once. A file that claims an implausible length, or a sample rate of 0 or NaN, does not load. A start, a skip and a seek on an output that renders nothing, held by a blocked render callback, end paused at their time, and the next play starts. Playback whose audio engine is stopped, or whose output stops rendering, ends paused at the time it reached and does not finish. A player stopped anywhere in a file, also just before its end, ends paused, while a file that holds less than its header claims finishes where its audio ends. A skip past either end lands on it. The time is reported while playing, also while the main run loop tracks a drag. A pause early in a silence is not skipped. |
| `Tests/NavigatorTests/TTS/PublicationSpeechSynthesizerAudioSessionTests.swift` | Each `start(from:)` starts the audio session once, before the synthesizer reports playing and before its first utterance reaches the engine, also when a skip replaces the pending start; a start that finds nothing to speak starts none. The synthesizer ends its session from its `isolated deinit` before the release returns. |

## Page snapping measures the scrollport (Reader app #1677)

`utils.js` cached the page width from `window.innerWidth` on each body resize, starting at `0`. The visual viewport reads `0` for a moment after a resource transition while the layout is already sized (measured with live instrumentation, Reader app plan `2026-07-20-render-faithful-epub-index-locator-v7-refactor.md`, checkpoint 2026-07-24 09:01), and a snap to a width of `0` is `NaN`, which WebKit writes to `scrollLeft` as `0`: a resize in that window, or a snap before the first one, sent a paginated resource back to its first page. `pageWidth()` now measures `document.scrollingElement.clientWidth` when it is called, as `progressionScrollTarget` does, and answers `null` when the scrollport has no width. The snap and the two-column virtual-column check, the two width reads of the resize handler, both use it and leave the page alone on `null`.

The hunk stands alone: it touches neither the fork's `progression.js` import nor its hint, so it can be offered upstream although the file as a whole stays divergent (see *Settled location reporting*). It deliberately does not share `progressionScrollTarget`'s snap or the isolated `reader-locator-commands.js` `snapOffset`, which would tie it to fork-only files. `scrollLeft`, `scrollRight` and `scrollToOffset` still take `window.innerWidth` as the page: no Swift code calls them, so they are left as upstream wrote them.

### Modified upstream files

| Path | Change | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/EPUB/Scripts/src/utils.js` | The `viewportWidth` cache is gone. `pageWidth()` reads the scrollport's width, `null` for none. On `null`, `snapCurrentPosition`, `scrollToPosition` and `appendVirtualColumnIfNeeded` change nothing, and `scrollToRect`, with `scrollToId` and `scrollToLocator` through it, returns `false`. | Yes, this hunk on its own — the bug is upstream's (2021 and 2025-05-15 lines). |
| `Sources/Navigator/EPUB/Assets/Static/scripts/readium-reflowable.js`, `readium-fixed.js` | Re-emitted by `pnpm run bundle`. | No (build artifacts). |

### Tests

| Path | Coverage |
| --- | --- |
| `Tests/NavigatorTests/EPUB/EPUBSpreadViewPageSnapTests.swift` | 4 tests on a hosted, paginated spread. While the visual viewport reads `0`, a body resize snaps an off-boundary offset to its page start, and in two columns per screen evens out an odd column count. With no measurable scrollport, a resize and a jump (`scrollToPosition`, `scrollToId`) leave the offset alone, each shown to have measured the page in the same run, and `scrollToId` returns `false`. Each checks first that its setup held, since a spread that turns ready goes to its opening location. |
| `Tests/NavigatorTests/EPUB/EPUBSpreadViewHosting.swift` | `waitForReady(in:)`, the third earned-skip site beside `waitForDocumentLoad` and `waitForFixedResourceLoad`. |

## A disclosure's summary is the tap target, and navigation opens a disclosure (Reader app #3803)

`findNearestInteractiveElement` counted a `<details>` and everything in it as a control, so a tap anywhere inside an open disclosure was dropped as a tap on a control: on every page of a long one, an edge tap turned no page and a centre tap showed no controls. Only a disclosure's `<summary>` opens and closes it, so the summary is the control now, and a tap in the content turns the page as anywhere else. A fragment, a locator or a search result inside a closed `<details>` scrolled to an element that is not rendered, which has no position: navigation now opens every closed disclosure whose content holds the target before it measures the target, as a browser does before it scrolls to a fragment. A target in a disclosure's summary leaves the disclosure as it was.

### New files

| Path | Purpose | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/EPUB/Scripts/src/details-reveal.js` | `revealDetailsAround(node, offset)` opens each closed `<details>` whose first `<summary>` does not hold the target: `node` itself, or, given `offset`, the boundary point a range starts at, which for a range around an element (`selectNode`, as a table-of-contents entry's locator builds) is that element's parent, so the walk starts from the child at `offset`. | Yes. |
| `Sources/Navigator/EPUB/Scripts/test/details.test.cjs` | 5 tests: a target in a closed disclosure's content opens it and the closed one around it; one in its summary leaves it closed; only the first `<summary>` is the summary; a range starting between a closed disclosure's own children opens it, unless before its summary; a tap in a disclosure's content is no control, one in its summary is (loading `dom.js` with its two imports stubbed). | Yes. |
| `Tests/NavigatorTests/EPUB/EPUBDetailsRevealTests.swift` | 3 tests on a hosted, paginated spread whose target sits pages into a closed disclosure, one per call: `readium.scrollToId`, `readium.scrollToLocator` with a fragment, and the spread's own navigation to a fragment locator, which reaches `reader-locator-commands.js`. Each sees the disclosure open and the target start on the showing page. A closed disclosure's content is not laid out across pages: measured closed, the target overflows the foot of one page, and a page-world call that measures before it opens lands there, two pages short of the target in this fixture. The locator command checks its landing and scrolls again, which still lands a measure taken before the reveal but spends one of its two corrections, and a correction never animates; so that test records the disclosure's state at each of the command's range measures, and requires it open at every one. Each test checks first that the spread opened at its start, paginated, with the disclosure closed. | Yes. |

### Modified upstream files

| Path | Change | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/EPUB/Scripts/src/dom.js` | `summary` replaces `details` in `findNearestInteractiveElement`'s tag list. | Yes. |
| `Sources/Navigator/EPUB/Scripts/src/utils.js` | `scrollToId` and `scrollToRange` call `revealDetailsAround` before they measure, a range with its start offset. | Yes. |
| `Sources/Navigator/EPUB/Scripts/src/reader-locator-commands.js` | `scrollToRange` calls `revealDetailsAround` with the range's start before it measures. | No (fork file). |
| `Sources/Navigator/EPUB/Assets/Static/scripts/readium-reflowable.js`, `readium-fixed.js`, `readium-reader-locator-commands.js` (+ map) | Re-emitted by `pnpm run bundle`. | No (build artifacts). |

The script tests have no layout, so the three calls are tested in a hosted web view instead (`EPUBDetailsRevealTests`).

## Pagination attempts settle independently (Reader app #1696)

`PaginationView` drained its preload queue recursively and told its delegate only once every neighbour had loaded. A page factory returning `nil` failed that page and stopped the drain, stranding the requests behind it. A slow neighbour delayed the current page's `paginationViewDidUpdateViews(_:)`, and so the navigator's location. A reload made while scheduling, such as from the synchronous position-count callback, could install a second loader beside the first. Here one load generation owns scheduling, eviction and the serial drain. Each page attempt creates, installs and positions only its own page, and a missing page fails only itself. The primary attempt's end (success, failure or cancellation) notifies the delegate once, before any neighbour. A primary cancelled while still queued makes no attempt and sends no notification: the viewport stays at the source, so there is nothing new to report. A replacement awaits its cancelled predecessor, including across detach. A superseded setup or drain installs nothing and sends no late callback. A move keeps the displayed spread and its preloads until its offset commits, and a move that fails or is cancelled first settles the viewport at its source before the navigator idles. Once a move commits, its former source is preloaded again at the entry edge. Design record: [the pagination queue plan in the host repository](../../docs/superpowers/plans/2026-11-24-pagination-preload-queue-and-current-page-notifications.md).

### Modified upstream files

| Path | Change | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/Toolkit/PaginationView.swift` | The generation-owned loader and serial drain, per-page attempts (`PageLoadRequest`, `PageLoadKey`), the staged move (`PageMove`, `viewportTransition`) that keeps the source and its preloads until the offset commits, and `paginationViewDidUpdateViews(_:)` sent when the primary attempt ends, before neighbour preloading. `loadPagesTaskForTesting`, compiled only under `RENDER_FAITHFUL_NAV_TESTING`, lets the tests join the loader. | No — it builds on the load generations and page-command registries above. |
| `Sources/Navigator/EPUB/EPUBNavigatorViewController.swift`, `EPUBNavigatorViewController+LocatorCommands.swift` | `canNavigateToReadyLocator` (`state == .idle`): a typed locator command that finds its spread loaded and command-ready answers `.miss` unless the navigator is idle (loading, jumping or moving), the answer the resource hop gives in those states, so it cannot write to the source spread while a staged move keeps `currentIndex` there. | No. |

### Tests

| Path | Coverage |
| --- | --- |
| `Tests/NavigatorTests/Toolkit/PaginationViewCurrentPageTests.swift` (also listed above) | A missing current or middle page keeps the rest of the queue in priority order. The primary attempt notifies before neighbours for every outcome, and a superseded one never does. Scheduling reentry starts no second loader and awaits its cancelled predecessor, as does a reload after detach. A failed, cancelled or superseded move keeps its source's position, viewport and neighbours. A committed move keeps its target across cancellation and resize and preloads its former source at the entry edge. |
| `Tests/NavigatorTests/EPUB/EPUBSettledLocationReportingTests.swift` (also listed above) | A typed locator cannot write to the source during an ordinary jump. A cancelled queued or started fixed-layout move keeps, or settles, the visible source and the location it reports. |

## A spine item keeps its place when an earlier item names it as its fallback (Reader app #4395)

`OPFParser.splitResourcesAndReadingOrderLinks` walks the spine over a working copy of the manifest and removes each placed item and its `fallback` item. When an item was an earlier spine item's fallback and also its own linear `itemref`, that itemref no longer found it and was skipped: the chapter left the reading order with no trace, and for an HTML item with a bitmap fallback the bitmap took the HTML item's place, so the book could be inferred as Divina. Whether it happened depended on spine order. Fallback use is now decided from the ids the spine puts in the reading order, not from what the walk has consumed: such an item is never consumed as a fallback, so it keeps its own position and the earlier item gets no swap and no alternate. Fallbacks the spine does not reference keep upstream's handling. Upstream `develop` (4.0) no longer swaps but still consumes the fallback the same way.

### New files

| Path | Purpose | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Streamer/Parser/EPUB/OPFParser+SpineFallback.swift` | `isInReadingOrder(_:)`, the linear-itemref predicate, and `readingOrderIds(in:)`, the idrefs of the linear itemrefs, which name the items the spine puts in the reading order. | Yes — the drop is upstream's, from the fallback handling readium/swift-toolkit#695 added. |

### Modified upstream files

| Path | Change | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Streamer/Parser/EPUB/OPFParser.swift` | `splitResourcesAndReadingOrderLinks` computes `readingOrderIds` before the walk, its guard calls `isInReadingOrder(_:)` instead of comparing `linear` inline, and the fallback lookup skips an id in `readingOrderIds`, with a one-line comment saying so beside the condition. The condition has to sit inside the private walk, so it has no additive form. | Yes. |

### Tests

| Path | Coverage |
| --- | --- |
| `Tests/StreamerTests/Parser/EPUB/OPFParserSpineFallbackTests.swift`, `Fixtures/OPF/fallback-also-in-spine.opf`, `Fixtures/OPF/fallback-bitmap-also-in-spine.opf`, `Fixtures/OPF/fallback-non-linear-in-spine.opf` | 3 tests, in their own fork file so that a merge of upstream's `OPFParserTests.swift`, which 4.0 rewrites as Swift Testing, cannot drop them. An item that is an earlier item's fallback keeps its own spine position, and the earlier item gets no alternate. An HTML item whose bitmap fallback is its own spine item is not swapped, and the book is not inferred as Divina. A fallback whose only itemref is non-linear is still the earlier item's alternate. |

## A damaged ZIP entry ends as a read error

`unzReadCurrentFile` answers a negative code for damaged deflate data. `MinizipFile` converted it to
`UInt64` before testing its sign, which traps, so reading a damaged entry crashed the app and the
`readFailed` branch could not run.

| Path | Change | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Shared/Toolkit/ZIP/Minizip/MinizipContainer.swift` | `readFromCurrentOffset(length:consumer:)` tests the code's sign before converting it. On a failure it closes the entry, so the next read opens it again: Minizip's position in it is unknown by then. | No need: this is the failure branch of upstream's #922, in 4.0.0-alpha.3. A 4.0 merge takes upstream's file. |
| `Tests/SharedTests/Toolkit/ZIP/MinizipContainerTests.swift`, `Fixtures/Archive/damaged-deflate.zip` | 2 tests. An entry damaged at its first byte, and one damaged after more than one read's worth of good data, each fail with a decoding error; a healthy entry of the same archive still reads. After a failed read, the good bytes further on in the entry still read from the same resource, which upstream does not test. | Only the second. |

## Limits when reading an EPUB

| Path | Change | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Shared/Toolkit/ZIP/Minizip/MinizipContainer.swift` | `MinizipEntryMetadata` checks both sizes an entry declares when the archive is opened: the compressed size against the archive's length, and the length against deflate's 1032:1 limit. When they are impossible, `estimatedLength()`, `properties()` and `stream(range:consume:)` all answer a decoding error. `stream(range:consume:)` hands on each 32 KB chunk as it is read, and clamps a range to the entry, as `ZIPFoundationContainer` does. The buffer for an entry's name holds the longest name the format allows. | Yes. |
| `Sources/Shared/Toolkit/ZIP/ZIPArchiveOpener.swift` | Minizip alone reads a local file, and ZIPFoundation opens every other resource. The cost: Minizip takes a directory of exactly 65,535 bytes or entries for a ZIP64 one and refuses the file. | Yes. |
| `Sources/Shared/Toolkit/Data/Streamable.swift` | `read(range:)`, which collects a resource into one `Data`, answers `outOfMemory` past 1 GiB, or sooner when the bytes do not fit in the available memory. | Yes. |
| `Sources/Streamer/Parser/EPUB/Resource Transformers/EPUBDeobfuscator.swift` | A resource is served as it is when the publication's identifier makes no key. | Yes. |
| `Tests/SharedTests/Toolkit/ZIP/MinizipContainerTests.swift` | 6 tests, 5 of them over archives built in the test: impossible lengths, an impossible compressed size and an impossible stored size each fail; an entry close to the deflate limit reads whole, in chunks; a range past the end stops at the end; an entry with a name of 1,504 bytes is listed. | Yes. |
| `Tests/SharedTests/Toolkit/ZIP/ZIPArchiveOpenerTests.swift` | 3 tests: a local file and a resource without a file URL both open, and a file whose two entry counts disagree fails with a decoding error. | Yes. |
| `Tests/SharedTests/Toolkit/Data/StreamableTests.swift` | 3 tests: bytes past the limit fail, bytes that fill it are returned, and the limit is the available memory up to 1 GiB. | Yes. |
| `Tests/StreamerTests/Parser/EPUB/Resource Transformers/EPUBDeobfuscatorTests.swift` | 1 test: an identifier that makes no Adobe key leaves the resource as it is. | Yes. |

## Fixed pages sit inside unequal safe area insets

`FixedPage.layoutPage()` placed a page with CSS px offsets in a wrapper document zoomed by `initial-scale`, so each offset moved the page by the offset times the zoom. A fitting page was centred at `calc(50% + (top - bottom)px)`, which is the safe-area midpoint only at a zoom of 0.5: with a notch and a home indicator, a portrait page lost its bottom edge and a landscape page its top edge. A page overflowing a width fit started `insets.top` CSS px down, `insets.top × zoom` points, under the status bar or notch when the zoom is below 1. A fitting page's `top` is now the safe-area midpoint as a percentage of the full height, which no zoom changes, and an overflowing page starts `insets.top / zoom` CSS px down. Both are formulas inside the private layout function, so neither has an additive form.

### Modified upstream files

| Path | Change | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Navigator/EPUB/Scripts/src/fixed-page.js` | `layoutPage()`: a fitting page's `top` is `100 × (insets.top + height / 2) / (insets.top + height + insets.bottom)` percent; an overflowing width-fit page's `top` is `insets.top / scale` px. | Yes — both offsets are upstream's (3.11.1). |
| `Sources/Navigator/EPUB/Assets/Static/scripts/readium-fixed-wrapper-one.js`, `readium-fixed-wrapper-two.js` | Re-emitted by `pnpm run bundle`. | No (build artifacts). |

### Tests

| Path | Coverage |
| --- | --- |
| `Tests/NavigatorTests/EPUB/EPUBFixedPageAlignmentTests.swift` | 4 tests on a hosted fixed spread with unequal insets, measuring the page iframe in navigator space: an enlarged page in portrait and a reduced page in landscape centre on the safe-area midpoint, as do two facing pages of different sizes, and a width-fit page taller than the viewport starts at the top inset. |
| `Tests/NavigatorTests/EPUB/EPUBSpreadViewHosting.swift` | `RecordingSpreadDelegate.contentInset`, the insets a hosted spread is given. |

## A navigator on screen can stop reading its publication (Reader app #3972)

`Publication.close()` closes the container, not what a navigator already holds. A ZIP container
hands out a new resource per request, each with its own handle on the archive, and goes on doing so
after it is closed. The EPUB `WebViewServer` caches the resources it served; the note popup and the
image menu read through `publication.get` directly; PDFKit opens the file itself and the document
on screen can read it again; an audiobook jump suspended in `publication.locate` loads its file
when it resumes. All of that lasted until the navigator was deallocated, so a host that closes the
publication while the view is still on screen could not know the file was no longer in use.

`EPUBNavigatorViewController.close()`, `PDFNavigatorViewController.close()` and
`AudioNavigator.close()` are that guarantee. The EPUB close refuses later scheme tasks, waits for
the ones being served (including one the web view stopped, whose read is still running) and for a
read made through `WebViewServer.whileOpen(_:)`, then drops the resource cache. The PDF close
waits for a document being opened, drops the one on screen and the cached one, and loads none
afterwards. The audio close refuses a jump that arrives after it.

| File | Change |
| --- | --- |
| `Sources/Navigator/EPUB/EPUBNavigatorViewController+Close.swift` (new) | The public `close()`. |
| `Sources/Navigator/EPUB/WebViewServer.swift` (upstream file) | `isClosed`, `servingTasks`, `close()`, `whileOpen(_:)`; `webView(_:start:)` refuses when closed and tracks the serving task. |
| `Sources/Navigator/EPUB/EPUBNavigatorViewController.swift` (upstream file) | `viewModel` is no longer `private`; `getNoteData` reads inside `whileOpen`. |
| `Sources/Navigator/EPUB/EPUBMenuImage.swift`, `EPUBPublicationMenu.swift` | The image is resolved again at each read, inside `whileOpen`, so no handle outlives the read. |
| `Sources/Navigator/PDF/PDFNavigatorViewController.swift` (upstream file) | `isClosed`, `documentOpensInFlight`, `closeWaiters`, `close()`; `openDocument(at:)` refuses when closed. `close()` stays in the class body: an extension would need five private members widened. |
| `Sources/Navigator/Audiobook/AudioNavigator.swift` (upstream file) | `isClosed`, set by `close()` and checked by `go(to:options:)`. |
| `Tests/NavigatorTests/EPUB/WebViewServerCloseTests.swift`, `Tests/NavigatorTests/PDF/PDFNavigatorCloseTests.swift` (new), `Tests/NavigatorTests/Audio/AudioNavigatorStartTests.swift` | The refusals and the waits. |

Upstreamable: yes, none of it depends on the host app. On a merge, keep the `isClosed` guard and
the `servingTasks` bookkeeping in `WebViewServer.webView(_:start:)`, and both `isClosed` guards in
`PDFNavigatorViewController.openDocument(at:)`.

## A publication contacts no outside host on its own (Reader app #3018)

A publication's pages could reach the network before the reader chose to open anything: a script,
a remote stylesheet or image, a resource hint, a frame or form navigation, and the lookup WebKit
makes for a link's host when the link is touched, which happens before the click that
`external-link-activation.js` cancels. These stop that.

- **WebKit refuses a page's loads from outside the publication.** Every spread's web view carries one
  `WKContentRuleList`, `EPUBOutsideLoadBlock`, that blocks every URL but those on `readium:`, `data:`,
  `blob:` and `about:`. WebKit checks it before a load connects, so nothing reads or edits the book: a
  hint, a page an XSL transform builds, a document the manifest mislabels and markup nobody foresaw
  are refused alike, on a private address as on a public one. From WebKit 7621.2.4 (iOS 18.5, macOS
  15.5; WebKit bug 289572) the list also covers `<link rel="preconnect">` and the lookup of a link's
  host when the link is touched, which is why the package requires iOS 18.5. WebKit compiles the list
  asynchronously and stores it, so the navigator loads the
  stored list, or compiles it the first time, before it builds its first spread, and a spread built
  without it loads nothing. A long press looks up nothing only while the web view's
  `allowsLinkPreview` is false: the system's preview loads the link itself. The list does not cover
  the connection a link's own click makes; cancelling the click does (see the click section above).
- **The web views have no route to a public host.** Beneath the block, every spread's web view uses
  the navigator's own data store, which keeps nothing and whose only proxy is an address no TCP
  connection can be made to, `EPUBNetworkDeadEnd.unreachable`, with no failover to a direct
  connection. A load to a public host that WebKit let through fails at once, and no process can
  listen at the address to read the host names the proxy would be asked for. A private address is
  contacted directly, whatever the proxy, and WebRTC opens its own connections (read in WebKit's
  source, not measured), though only a script can start one. A publication served from its own base
  URL keeps the default store and is not blocked.
- **A `Content-Security-Policy` on every publication response.** No script in the book starts, and
  every load is limited to the publication's own scheme and `data:`. Asset responses carry none.
  `'unsafe-eval'` stays for the fixed-layout wrapper, which evaluates into its iframe's page.
- **The navigation policy is an allowlist.** In the main frame, only the load the spread issued
  itself loads, until its navigation starts: a refresh or reload by the book would change the
  reader's place behind the navigator's back. In a child frame, a publication URL, `about:blank`, `about:srcdoc` and `blob:`
  load: the fixed-layout wrapper uses the first, second and fourth, and a book's `<iframe srcdoc>`
  the third. A link activation is handed to the delegate. Anything else is cancelled and nobody is
  told.
- **An image tap hands over only the book's images.** A refused image keeps its box, which can
  still be tapped, and the host app reads the URL it is handed.
- **A refused stylesheet settles readiness.** A `<link>` the policy refuses never gets a `sheet`, so
  the waits that poll for one treat a stylesheet from outside the policy's stylesheet sources as
  settled. One function, `isStylesheetSettled`, decides it for every wait. Each wait is handed those
  sources from Swift, the list the header's `style-src` is built from, so the two cannot disagree; a
  publication served from its own base URL carries no policy, and its waits are handed `null`, which
  refuses nothing.

| File | Change |
| --- | --- |
| `Sources/Navigator/EPUB/EPUBPublicationContentSecurityPolicy.swift` (new) | The header's value, from the scheme publication resources are served on, and `stylesheetSources(scheme:)`, the stylesheet sources its `style-src` names. |
| `Sources/Navigator/EPUB/EPUBSpreadView+StylesheetSources.swift` (new) | `publicationStylesheetSources`; `stylesheetSourcesArgument(_:)`, which passes `null` where no policy applies; and `initAnchorTracking(in:anchorIds:stylesheetSources:)`, the one Swift call of `readium.initAnchorTracking`, whose sources parameter has no default. |
| `Sources/Navigator/EPUB/Scripts/src/stylesheet-settlement.js` (new) | `isStylesheetSettled(link, stylesheetSources)`: the link has a sheet, or its URL's protocol is outside the sources. Imported by `anchor-tracking.js`, exposed as `readium.isStylesheetSettled` by `index-reflowable.js` and as `spread.isStylesheetSettled` by both `index-fixed-wrapper-*.js`. |
| `Sources/Navigator/EPUB/EPUBSpreadView+NavigationAdmission.swift` (new) | `navigationAdmission(for:navigationType:isMainFrame:issuedMainFrameLoad:publicationBaseURL:)`, a pure function, and `navigationPolicy(for:)`, which makes the delegate calls. |
| `Sources/Navigator/EPUB/EPUBOutsideLoadBlock.swift` (new) | The rules; `prepare()`, which loads the stored list or compiles it, once a process and shared by its callers; and the public `EPUBNavigatorViewController.prepareOutsideLoadBlock()`, for a host that wants a failure before it presents a book. |
| `Sources/Navigator/EPUB/EPUBChapterEncoding.swift` (new) | Keeps a chapter readable in any encoding. Upstream's Readium CSS step reads a chapter as UTF-8 only and serves an empty page for any other. `prepared` runs before the host's repair: it turns UTF-16 into UTF-8 and puts a byte order mark on it and on UTF-8 that declares nothing. An unpaired surrogate in UTF-16 becomes U+FFFD, as in WebKit. `editing` lets the CSS step insert its ASCII and leaves every other byte of a legacy chapter alone, so WebKit decodes it by its own declaration. The host's repair reads UTF-8, so a malformed chapter in another encoding is not repaired: one whose bytes are not UTF-8, or one WebKit reads as ISO-2022-JP, whose bytes are UTF-8 as well. |
| `Sources/Navigator/EPUB/EPUBChapterEncoding+Declaration.swift` (new) | `declaredEncoding(in:servedAs:)`: the encoding WebKit finds named in a chapter: in an XML declaration, or, for HTML, in a `<meta>` by the rules of its `HTMLMetaCharsetParser`. A `<meta>` counts until the head ends, and in the first 1,024 bytes, and not in a comment or in the text of a script, a style or a title; it has to name an encoding the system knows. `isISO2022JP(_:servedAs:)`, which `EPUBNavigatorViewModel.serve(href:)` asks before the host's repair. |
| `Sources/Navigator/EPUB/EPUBNetworkDeadEnd.swift` (new) | `unreachable`, an IPv4 multicast address, which TCP cannot connect to and nothing can listen on; `dataStore()`, the non-persistent store whose only proxy is the dead end; `init(endpoint:)`, for a test that listens where it points. |
| `Sources/Navigator/EPUB/WebViewServer.swift` (upstream file) | `serve(at:contentSecurityPolicy:handler:)`; the value rides on the `.resources` route and is set as a header in `respond`. |
| `Sources/Navigator/EPUB/EPUBNavigatorViewModel.swift` (upstream file) | Passes the policy when it registers the publication route, and keeps its stylesheet sources in `publicationStylesheetSources` (nil for a publication with its own base URL); `blocksOutsideLoads` is true for a publication on that route. The repair closure is `@Sendable`, so it runs where the resource is read and not on the main actor. Its publication initializer takes an `EPUBNetworkDeadEnd`, `.unreachable` unless a test passes its own, and sets `websiteDataStore`: the dead end's `dataStore()` for the publication route, `.default()` for a publication with its own base URL. |
| `Sources/Navigator/EPUB/EPUBSpreadView.swift` (upstream file) | Its configuration takes the view model's `websiteDataStore` and `EPUBOutsideLoadBlock`'s rules, and `mayLoadPages` makes `issueMainFrameLoad` fail when it should have the rules and has none; `issueMainFrameLoad(of:_:)` records the URL of the load the spread issues; `webView(_:decidePolicyFor:decisionHandler:)` answers with `navigationPolicy(for:navigationType:isMainFrame:)`, which calls the admission function with it; a navigation with no target frame is judged as the main frame is. The URL is forgotten when `webView(_:didStartProvisionalNavigation:)` reports the current generation's own navigation, which `issueMainFrameLoad` records, or when no load is issued: a fixed-layout spread issues every wrapper load with one URL, and a superseded load WebKit asks about late must not use up the current one's admission. `lastClick` is `private(set)`. `didActivateImage(_:)` drops an image the publication base does not hold. |
| `Sources/Navigator/EPUB/EPUBNavigatorViewController.swift` (upstream file) | `viewDidLoad` prepares the block after the positions and before the first spread. |
| `Sources/Navigator/EPUB/EPUBReflowableSpreadView.swift`, `EPUBFixedSpreadView.swift`, `EPUBNavigatorViewController.swift` (upstream files), `Scripts/src/anchor-tracking.js` | Each wait that polls `link.sheet` asks `isStylesheetSettled`, passing the policy's stylesheet sources: the reflowable wait through `readium.`, the fixed wait through `spread.`, and `anchor-tracking.js` by import, so `readium.initAnchorTracking` takes the sources as its second argument. Both anchor-tracking starts, at spread load and at reinjection, go through `initAnchorTracking(in:anchorIds:stylesheetSources:)`. |
| `Sources/Navigator/EPUB/Scripts/src/index-reflowable.js`, `index-fixed-wrapper-one.js`, `index-fixed-wrapper-two.js` (upstream files) and their bundles `readium-reflowable.js`, `readium-fixed-wrapper-one.js`, `readium-fixed-wrapper-two.js` | Expose `isStylesheetSettled` to the native waits; the bundles are re-emitted by `pnpm run bundle`. |
| `Tests/NavigatorTests/EPUB/EPUBSpreadViewNetworkDeadEndTests.swift` (new) | 5 tests: a navigator over a packaged publication, built as an app builds it, has `unreachable` as its only proxy and blocks outside loads; a spread of either layout uses the view model's store, non-persistent, with one proxy and no failover; a publication with its own base URL keeps the default store; with the outside-load block left out, a resource hint added after load reaches a dead end the test listens on; nothing can listen at `unreachable`, and a connection to it fails. |
| `Tests/NavigatorTests/EPUB/EPUBSpreadViewNavigationAdmissionTests.swift` (new) | 14 tests: the admission table; a load issued before WebKit asked about the last, admitted until its own navigation starts; and a load that starts no navigation, which leaves nothing admitted. |
| `Tests/NavigatorTests/EPUB/EPUBSpreadViewOutsideLoadBlockTests.swift` (new), `ConnectionCounter.swift` (new) | 13 tests: five chapters, a test each, that connect to a listener without the block (a hint, one an XSL transform builds, one Readium CSS uncovers in a comment, one in a `srcdoc` frame, one in a mislabelled frame) connect to nothing with it; a click on a link in a closed shadow root connects when WebKit handles it and not when the script does (iOS 27 on); a frame that runs no listener shows nothing; a list an earlier launch stored is used from a store that cannot be written; a preparation that failed is tried again, and callers share one under way; the publication's own stylesheet, image and frame load; a spread built before the block is ready loads nothing; a publication with its own base URL is not blocked. |
| `Tests/NavigatorTests/EPUB/EPUBSpreadViewTestCase.swift` (new) | The base of the suites that load a spread: it prepares the block. |
| `Tests/NavigatorTests/EPUB/EPUBSpreadViewImageActivationTests.swift` (new) | 1 test: of four tapped images only the packaged one reaches the delegate. |
| `Tests/NavigatorTests/EPUB/EPUBSpreadViewContentPolicyTests.swift` (new) | 5 hosted tests: no book script runs on a current, preloaded or rebuilt spread; a `srcdoc` frame loads under the policy as the book wrote it; a refresh in the main frame leaves the spread on its document; one-page and two-page fixed spreads still run the wrapper's script. |
| `Tests/NavigatorTests/EPUB/EPUBNavigatorViewModelServedResourceTests.swift`, `EPUBSpreadViewCommandOutcomeTests.swift` | The header on full and partial responses, the text WebKit reads from a chapter in each of 19 encodings and declarations in both layouts, which declaration counts after a long style, the time to find one, a UTF-16 chapter with an unpaired surrogate, a legacy chapter whose tags never close, a UTF-16 chapter handed to the repair as UTF-8, which chapters WebKit reads as ISO-2022-JP and so are not handed to it, the repair off the main actor, and a refused stylesheet reaching readiness and not delaying anchor tracking. |
| `Tests/NavigatorTests/EPUB/EPUBSpreadViewExternalLinkClickTests.swift` | Its fixture builds from the test's own page world what a book script used to build, since the policy stops a script in the chapter. The listener that stops the click on `#blocked` registers once the chapter is parsed, before WebKit injects document-end scripts, so the row fails if the navigator's script is injected at document end. |

Upstreamable: not as it stands. Upstream runs publication scripts and lets a publication load from
outside. On a merge, keep the `contentSecurityPolicy` argument through `WebViewServer`'s `serve`,
`.resources` and `respond`, the `websiteDataStore` argument in `EPUBNavigatorViewModel`'s publication
initializer, the rules and the `websiteDataStore` line in `EPUBSpreadView`'s configuration, the
`mayLoadPages` guard in `issueMainFrameLoad`, the publication-base guard in `didActivateImage(_:)`, the two
`EPUBChapterEncoding` calls in `EPUBNavigatorViewModel`,
the `allowsLinkPreview` override in `Toolkit/WebView.swift`, `Package.swift`'s iOS 18.5 (upstream's
lower floor would let a hint and a touch reach a host on the systems below it), the `prepare()` call before the
navigator's first spread, the URL every `issueMainFrameLoad` call passes, the single
`navigationAdmission` call in the navigation policy, the `isStylesheetSettled` call in both spread
views' stylesheet waits and in `anchor-tracking.js`, its export from the reflowable and both
fixed-wrapper entries, and the `stylesheetSources` argument each wait and
`initAnchorTracking(in:anchorIds:stylesheetSources:)` receive.

## Finding a chapter's root tags takes one pass

The Readium CSS step found the `html`, `head` and `body` tags, and the `dir` attributes of `html` and
`body`, with patterns that could take time proportional to the square of the page size, on the main
actor.

### Modified upstream files

| File | Change |
| --- | --- |
| `Sources/Navigator/Toolkit/HTMLInjection.swift` | The start tag's pattern matches an unclosed tag as well, which ends the search, and `startTagRange(in:)` refuses it. `locate(_:in:)` goes through `startTagRange(in:)`. |
| `Sources/Navigator/EPUB/CSS/ReadiumCSS.swift` | `dirRegex` takes the `dir` attribute as optional, so that a tag without one is passed over. The result is the same. |

### Tests

`Tests/NavigatorTests/EPUB/CSS/ReadiumCSSSearchTests.swift` (new), 5 tests: the search time, an
unclosed tag, a tag with a `<` in an attribute, a tag whose end joins the character before it, and the
`dir` attributes removed. `EPUBNavigatorViewModelServedResourceTests.swift` holds the time of a legacy
chapter served to the page.

Upstreamable: yes, both edits stand alone.

## Reading a whole publication passes over what cannot be read

`ContentSequence.Iterator.next()` and `ContentSearchService`'s `rawNextElement()` read again after any
error. `PublicationContentIterator` keeps its position when a read throws, so with a resource that can
never be read, `Content.elements()`, `Content.text()` and a search did not end. Both now try such a
resource once, log the error and go on with the next one. Read Aloud does not pass over a resource: it
calls the iterator itself, which still throws at each attempt.

### Modified upstream files

| Path | Change | Upstream-PR-ready? |
| --- | --- | --- |
| `Sources/Shared/Publication/Services/Content/Iterators/PublicationContentIterator.swift` | The iterator notes the resource a read threw in (`failedIndex`), and `passOverFailedResource()` moves onto that resource as if it were empty. `ContentIterator.nextReadable(onError:)` calls it after each error. It ends at the first error of an iterator of any other type, which may throw the same one forever, and at an error in a cancelled task. | Yes. |
| `Sources/Shared/Publication/Services/Content/Content.swift`, `Sources/Shared/Publication/Services/Search/ContentSearchService.swift` | `ContentSequence.Iterator.next()` and `rawNextElement()` call `nextReadable(onError:)`. | Yes: upstream's `develop` has both loops. |

### Tests

| Path | Coverage |
| --- | --- |
| `Tests/SharedTests/Publication/Services/Content/UnreadableResourceTests.swift` (new) | With an unreadable resource first, in the middle, twice in a row or last, `elements()` and a search return everything in the others; a publication with nothing readable has no text; an iterator of another type ends at its error, and so does a cancelled task. A limit on failed reads keeps a regression from hanging the run. |
| `Tests/SharedTests/Publication/Services/Content/Iterators/PublicationContentIteratorTests.swift` | A caller that reads again gets the error again. |

## Upstream-rebase guidance

The fork follows upstream release tags, not `develop` (owner, 2026-10-18): it takes 3.x releases and hotfixes as they ship, and adopting Readium 4.0 is its own piece of work at 4.0.0. When merging an upstream release tag into `fork-extensions`:

1. Conflicts in `EPUBNavigatorViewController.swift` are most likely — the file has multiple modification points. Resolve by preserving the `VisibleAnchorObservingNavigator` conformance and the new orchestrator method.
2. Conflicts in `EPUBReflowableSpreadView.swift` — preserve the `registerJSMessages` second registration and the `spreadDidLoad` cancellation checkpoints + anchor-tracking init block. Upstream may rework `spreadDidLoad` independently; the cancellation checkpoints are themselves a defensive improvement worth keeping even if the rest of the body changes.
3. Conflicts in `EPUBSpreadView.swift` — preserve the new protocol method + default-impl extension.
4. After merge, regenerate the JS bundle (`pnpm run bundle` from `Sources/Navigator/EPUB/Scripts/`) — every committed file under `Assets/Static/scripts/`, `.js.map` included, needs re-staging due to the chunk-id shift.
5. Run the fork-side test suite: `xcodebuild test -scheme Readium-Package -destination 'platform=iOS Simulator,name=iPhone 17' -only-testing:ReadiumNavigatorTests/EPUBReflowableSpreadViewVisibleAnchorTests` should pass 9/9.
6. In `PDFParser.swift`, preserve the `NormalizingPDFContentIterator.Factory(wrapping:)` wrapper around the content-iterator factory; the two `Sources/Streamer/Parser/PDF/` files (`PDFTextNormalizer.swift`, `NormalizingPDFContentIterator.swift`) are fork-only — keep both. If upstream adopts a normalizing pass on `PDFResourceContentIterator` directly, the decorator + `PDFTextNormalizer` can be deleted and the host app's `DatabaseRebuilder+PDF` reuse re-pointed at upstream's symbol.

7. `EPUBSpreadView.swift` keeps its empty `extension EPUBSpreadView: WKUIDelegate {}` and `webView.uiDelegate = self`; `EPUBSpreadView+LinkContextMenu.swift` relies on both. If upstream implements the context-menu delegate method itself, delete the fork's file rather than merging two implementations.
8. Keep the bridge wiring in `EPUBSpreadView.swift` (the stored bridge, its install, and its enable and disable beside the locator bridge's) and the `external-link-activation` webpack entry, then rebuild the bundles. If upstream starts cancelling outbound clicks itself, keep one path: two would report the link twice.
9. Readiness conflicts in the spread views, `PaginationView.swift` and `EPUBNavigatorViewController.swift` are resolved by keeping the fork's stored state and re-applying upstream's change around it, never by taking upstream's body: the readiness model is stored state on those types and has no additive form. `PaginationView`'s loader, drain and staged move (§ Pagination attempts settle independently) are not re-applied around: keep them whole, since upstream's recursive drain and slide/fade bodies bring back the stranded queue and the late callback. `PaginationViewCurrentPageTests` and `EPUBSettledLocationReportingTests` fail when they are lost. Then rebuild the bundles; `reader-locator-commands` is its own entry.
10. In `EPUBNavigatorViewController._reloadSpreads()`, keep `let locator = locationPublication.rebuildLocation()`. Upstream reads `currentLocation`, which lags the measurement by a calculation; taking upstream's line silently restores a rebuild at the stale location, and only `test_aReloadBeforeAMoveIsPublishedRebuildsAtTheMovedToPage`, `test_aSecondReloadBeforeTheRebuiltSpreadMeasuresRebuildsWhereTheFirstDid` and `test_aFixedLayoutReloadBeforeATurnIsPublishedRebuildsAtTheTurnedToPage` in `EPUBSettledLocationReportingTests` would catch it. They skip when the web content process does not answer, and a run with some skips still reads green, so see all three pass. Likewise keep `progressionDidChange` as a hint that reads no numbers, `utils.js` measuring through `progression.js`, and both `progression(in:)` methods deleted: the reflowable override and the base one folded into `publicationInput()`, whose `0 ... 1` a reflowable caller would read as a position.
11. Keep the `navigatorWillBeginUserNavigation(_:)` and `spreadViewWillBeginUserNavigation(_:)` requirements on `EPUBNavigatorDelegate` and `EPUBSpreadViewDelegate`, not only their defaults in `EPUBUserNavigationInput.swift`. Without the requirement the build still compiles, the calls dispatch statically to the empty default, and a host stops hearing native and VoiceOver input.

12. A 4.0 merge takes upstream's isolation in `PublicationSpeechSynthesizer.swift`, `TTSEngine.swift` and `AVTTSEngine.swift`, and keeps the fork's superseded-task guards and `replaceTask(_:)`, the synchronous cursor move and report in `skip(_:)`, `pendingMoves` and the superseded load that still stores its utterances, `iteratorOverrun`, `resume()` leaving a playing task alone, the word-range guard in `play(_:)`, and `AVTTSEngine`'s early return and `finish()` calls. `PublicationSpeechSynthesizerStateTests` fails when one of those synthesizer fixes is lost. Keep `voiceWithIdentifier(_:)` `async` in `TTSEngine.swift`: against a synchronous requirement, `AVTTSEngine`'s `async` method is no longer the witness, and the default would list every voice on the main actor. Keep `AVTTSEngine.speechRange(_:in:)`'s direct UTF-16 range conversion, covered by `AVTTSEngineSpeechRangeTests`, its voice lookup off the main thread with `admitsSpeech` asked after it, covered by `AVTTSEngineVoiceLookupTests`, and its synchronous stop on a main-thread cancellation, covered by `AVTTSEngineCancellationTests`: upstream posts the stop, while its session report is synchronous too. Also keep `startLocator`, from `start(from:)` to the initial forward `loadNextUtterances`, and its text-matched start index, covered by `PublicationSpeechSynthesizerRestartTests`. The main-actor synthesizer relies on content iterator `next()` running off the main actor, which Swift 5 rules give the fork's class iterators and upstream's `actor` iterators give 4.0. Adopting `NonisolatedNonsendingByDefault` with class iterators would move PDF text extraction onto the main actor. Keep the synthesizer's `isolated deinit`, covered by `PublicationSpeechSynthesizerAudioSessionTests`. In `PublicationContentIterator.swift`, keep a resource becoming the current one only once it has returned an element, and the `next()` then `previous()` of a backward entry: `PublicationContentIteratorTests` fails when either is lost.
13. A merge that brings #808's audio-session half keeps what § Audio playback starts meet a gate needs from `AudioSession.swift`, `AudioNavigator.swift` and `PublicationSpeechSynthesizer.swift`: the session activates only from a start the gate admitted and before the engine plays, a play after a load that threw leaves it off, so does a play at the end of the last resource with an engine that answers `isAtEnd`, and so does a speech start with nothing to speak (`owesSessionStart`), an interruption ending only calls the user's `play()`, one interruption observer, an end that completes before it returns, and an unchanged not-playing report in the background that still ends the session, which upstream's `isPlaying` comparison drops. Upstream's `setActive(true)` at an interruption's end resumes audio the host has refused. `AudioSessionTests`, `AudioNavigatorStartTests`, `AudioNavigatorAudioSessionTests` and `PublicationSpeechSynthesizerAudioSessionTests` fail when one is lost, except a direct `setActive(true)` at an interruption's end, which no test sees.
14. A 4.0 merge rewrites `OPFParser.splitResourcesAndReadingOrderLinks`' fallback block (no bitmap swap). Keep the `!readingOrderIds.contains(fallbackId)` condition on its fallback lookup and the `readingOrderIds` computed before the walk: upstream still consumes a fallback that is also a spine item. `OPFParserSpineFallbackTests.aFallbackTheSpineAlsoPlacesKeepsItsOwnPosition()` and `aBitmapFallbackTheSpineAlsoPlacesIsNotSwappedIn()` fail when it is lost.
15. Keep the optional `>` in `HTMLElement`'s start pattern together with the check in `startTagRange(in:)`, which refuses an unclosed tag, and the optional attribute in `ReadiumCSS`'s `dirRegex`. `ReadiumCSSSearchTests` fails when one is lost.
16. Keep `nextReadable(onError:)` in `ContentSequence.Iterator.next()` and `rawNextElement()`: upstream's loops read again after any error. `UnreadableResourceTests` fails when either comes back.

If upstream introduces a `VisibleAnchorObservingNavigator`-equivalent API, this fork's protocol can be deleted and the class conformance can switch to upstream's. The host app's `Coordinator` already speaks via `(@MainActor @Sendable (String, String) -> Void)?` closures so the wire shape is upstream-agnostic.

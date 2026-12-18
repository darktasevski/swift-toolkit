//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import CoreFoundation
import Foundation

/// A scroll offset in points: the page's own `scrollX` and `scrollY`, or the
/// native scroll view's content offset.
struct EPUBScrollOffset: Equatable, Sendable {
    let x: Double
    let y: Double
}

/// A measured viewport range of one reflowable document, tagged with the frame
/// capability that document held when it answered.
struct EPUBProgressionSample: Equatable, Sendable {
    let capability: EPUBSpreadFrameCapability
    let range: ClosedRange<Double>
    /// Where the page was scrolled when it measured, which lets the answer be
    /// checked against the native scroll view. Not part of the sample's
    /// identity: one range of one document is one sample.
    var pageOffset: EPUBScrollOffset?
    var quote: EPUBPositionQuote?
    /// The page ran out of its capture budget, so `quote` is unknown rather
    /// than absent.
    var isPassageIncomplete = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.capability == rhs.capability && lhs.range == rhs.range && lhs.quote == rhs.quote
    }
}

/// The closed result of one progression read. These are observation results,
/// not navigation outcomes: none of them is a `PageTurnOutcome`.
enum EPUBProgressionReadOutcome: Equatable, Sendable {
    /// The selected frame measured its viewport under the current capability.
    case sample(EPUBProgressionSample)
    /// The document answered without a measurement: its geometry could not be
    /// measured, or it no longer held the capability. Transient.
    case unavailable
    /// The answer was malformed or named another capability. Fails closed.
    case invalid
    /// The logical deadline passed before WebKit answered. The call still
    /// occupies the transport until it actually completes.
    case expired
    /// The document, its capability or the selected frame changed before the
    /// answer arrived.
    case cancelled
    /// WebKit returned an error.
    case failed

    /// Decodes a `readProgression` answer for the document issued `capability`.
    /// A geometry sample has `capability`, `first`, `last`, `scrollX` and
    /// `scrollY`; the capability must be the expected one, both ends ordered,
    /// finite, non-Boolean numbers in 0...1, and the offset finite,
    /// non-Boolean numbers. An empty passage means no text, `false` an
    /// incomplete capture, and null acknowledges reuse.
    static func decoding(
        _ value: Any,
        expecting capability: EPUBSpreadFrameCapability,
        reusing receipt: EPUBQuoteReceipt? = nil
    ) -> EPUBProgressionReadOutcome {
        // The script answers `null` when it cannot measure or no longer holds
        // the capability; WebKit delivers that as `NSNull`.
        if value is NSNull {
            return .unavailable
        }
        guard
            let payload = value as? [String: Any],
            Set(payload.keys).subtracting(["passage"]) == ["capability", "first", "last", "scrollX", "scrollY"],
            payload["capability"] as? String == capability.id.uuidString,
            let first = unitInterval(payload["first"]),
            let last = unitInterval(payload["last"]),
            first <= last,
            let scrollX = finiteNumber(payload["scrollX"]),
            let scrollY = finiteNumber(payload["scrollY"])
        else {
            return .invalid
        }
        let quote: EPUBPositionQuote?
        var isPassageIncomplete = false
        switch payload["passage"] {
        case let text as String:
            guard text.utf16.count <= 128 else { return .invalid }
            quote = EPUBPositionQuote(text)
        case let flag as NSNumber where CFGetTypeID(flag) == CFBooleanGetTypeID() && !flag.boolValue:
            quote = nil
            isPassageIncomplete = true
        case is NSNull:
            guard let receipt, receipt.capability == capability else { return .invalid }
            quote = receipt.quote
        case nil:
            quote = nil
        default:
            return .invalid
        }
        return .sample(EPUBProgressionSample(
            capability: capability,
            range: first ... last,
            pageOffset: EPUBScrollOffset(x: scrollX, y: scrollY),
            quote: quote,
            isPassageIncomplete: isPassageIncomplete
        ))
    }

    private static func unitInterval(_ value: Any?) -> Double? {
        guard let double = finiteNumber(value), (0 ... 1).contains(double) else {
            return nil
        }
        return double
    }

    private static func finiteNumber(_ value: Any?) -> Double? {
        guard
            let number = value as? NSNumber,
            CFGetTypeID(number) != CFBooleanGetTypeID(),
            number.doubleValue.isFinite
        else {
            return nil
        }
        return number.doubleValue
    }
}

/// Why reads wait for a recovery grant. A missing hand-off is a separate fact
/// (`EPUBLocationObservation.isRegistrationMissing`), so neither erases the
/// other.
enum EPUBObservationUnavailability: Equatable, Sendable {
    /// A read outlived its deadline and still holds the transport.
    case operationPending
    /// A read failed and so did its one retry, or the recovery cycle's
    /// ceiling passed before an attempt could start.
    case readFailed
    /// A read answered malformed or for a capability it was not dispatched
    /// under.
    case invalidProvenance
}

/// What the spread's live state allows observation to do right now.
enum EPUBObservationEligibility: Equatable, Sendable {
    /// Ready, at rest and commanded by nothing: a read of `capability` may start.
    case eligible(EPUBSpreadFrameCapability)
    /// The user is dragging or the content is decelerating.
    case nativeMotion
    /// The spread has no ready document, or a position command is in flight.
    case unsettled
    /// The spread's document failed or was invalidated. Only a new load
    /// brings back one to read.
    case needsLoad
}

/// What grants one recovery cycle, and so ends an unavailability or a
/// missing hand-off.
enum EPUBObservationGrant: Equatable, Sendable {
    /// The owning scene became active again.
    case visibility
    /// The latest position command settled.
    case commandSettlement
    /// A frame registered under the current capability and became the
    /// selected one.
    case registration
    /// A transport call that outlived its deadline, a read or a hand-off
    /// injection, finally completed.
    case lateCompletion

    /// Only the late completion frees a hung call's slot, and only renewed
    /// authority clears a provenance failure.
    fileprivate func ends(_ unavailability: EPUBObservationUnavailability) -> Bool {
        switch unavailability {
        case .operationPending:
            self == .lateCompletion
        case .invalidProvenance:
            self == .registration
        case .readFailed:
            true
        }
    }
}

/// An accepted sample and its stamp. The stamp identifies the range,
/// passage and capability: an equal sample keeps it across any invalidation. It
/// is identity, not currency.
struct EPUBAcceptedObservation: Equatable, Sendable {
    let sample: EPUBProgressionSample
    let stamp: UInt64
}

/// Schedules the reflowable progression reads that report a settled location.
///
/// One read is outstanding at a time and one measurement obligation is
/// retained until a current sample discharges it. Authoritative invalidations
/// (readiness, native motion, command admission) revoke the accepted sample;
/// page hints only ask for a measurement, coalesced into one fixed 300 ms
/// window. A returned transient failure, or a sample whose passage capture was
/// incomplete, gets one retry after 300 ms, within
/// 10,300 ms of the first attempt; after that, or after a read outlives its
/// deadline or answers with invalid provenance, observation waits unavailable,
/// with no read timer and ignoring hints: a failed read for any grant, an
/// expired one for its late completion, invalid provenance for a registration. A hand-off that fails
/// twice waits the same way, apart from any read's reason. Physical occupancy
/// stays the transport's: a refused start keeps the obligation until the slot
/// frees or a frame registers.
@MainActor
final class EPUBLocationObservation {
    typealias Read = @MainActor (
        _ deadline: EPUBLocatorOperationDeadline,
        _ completion: @escaping @MainActor (EPUBProgressionReadOutcome) -> Void
    ) -> EPUBLocatorCommandBridge.ProgressionReadStart

    /// How long one read may take: the bridge's operation ceiling.
    static let readBudget: Duration = .milliseconds(EPUBLocatorCommandBridge.totalCommandDeadlineMilliseconds)
    /// The wait between a returned transient failure and its retry, and
    /// between a failed hand-off and its re-issue.
    static let retryGap: Duration = .milliseconds(300)
    /// The fixed window that coalesces hints, and that a settlement still
    /// reporting native motion waits out.
    static let hintWindow: Duration = .milliseconds(300)
    /// A recovery cycle's bound from its first dispatch: two full reads and
    /// the gap between them.
    static let recoveryCeiling: Duration = readBudget * 2 + retryGap

    private struct ActiveRead {
        let id: Int
        let authorityRevision: UInt64
        let capability: EPUBSpreadFrameCapability
    }

    /// Consecutive transient failures of one obligation: the first attempt and
    /// at most one retry, both bounded by the ceiling from the first dispatch.
    private struct RecoveryCycle {
        var firstDispatch: ContinuousClock.Instant?
        var retryUsed = false
    }

    private let scheduler: EPUBDeadlineScheduler
    private let eligibility: @MainActor () -> EPUBObservationEligibility
    private let documentCapability: @MainActor () -> EPUBSpreadFrameCapability?
    private let nativeScrollOffset: @MainActor () -> EPUBScrollOffset?
    private let read: Read
    private let reissueHandshake: @MainActor (EPUBSpreadFrameCapability) -> Void
    private let onAccepted: @MainActor (EPUBAcceptedObservation) -> Void

    private var authorityRevision: UInt64 = 0
    private(set) var hasObligation = false {
        didSet { onPendingWorkChange?() }
    }

    private var active: ActiveRead? {
        didSet { onPendingWorkChange?() }
    }

    private var lastReadID = 0
    private var hintWindowDeadline: EPUBScheduledDeadline? {
        didSet { onPendingWorkChange?() }
    }

    private var retryDeadline: EPUBScheduledDeadline?
    private var cycle = RecoveryCycle()
    private var handshakeRetryUsed = false
    private var handshakeRetryDeadline: EPUBScheduledDeadline?
    private var lastStamp: UInt64 = 0
    private var latestAccepted: EPUBAcceptedObservation?
    /// The page's and the native scroll view's offsets when the last sample
    /// was accepted: a later answer has moved with the scroll view since.
    private var calibration: (page: EPUBScrollOffset, native: EPUBScrollOffset)?
    /// An answer behind the scroll view was read again. A second one is
    /// accepted and calibrates anew, so a layout the calibration no longer
    /// describes cannot keep every answer out.
    private var answeredBehindTheScrollView = false
    /// Stale answers since the last accepted sample or hint window. Motion the
    /// spread cannot see, such as a page script's own scrolling, makes every
    /// answer stale: only the first is read again at once.
    private var consecutiveStaleAnswers = 0

    /// Whether a read this observation started is still awaiting its answer.
    var isReading: Bool {
        active != nil
    }

    private(set) var unavailability: EPUBObservationUnavailability? {
        didSet { onPendingWorkChange?() }
    }

    /// The capability hand-off failed, and so did its one re-issue. Reads wait
    /// until a grant re-issues it or a frame registers.
    private(set) var isRegistrationMissing = false {
        didSet { onPendingWorkChange?() }
    }

    /// Told of every change that can move `pendingWork`, including those
    /// that reach the navigator by no other route, such as a read failing
    /// into unavailability. The navigator's commit wait sets it.
    var onPendingWorkChange: (@MainActor () -> Void)?

    /// What this spread still owes the navigator's publication.
    var pendingWork: EPUBSpreadLocationWork {
        if unavailability != nil || isRegistrationMissing {
            return .blocked
        }
        if eligibility() == .needsLoad {
            return .needsLoad
        }
        if hasObligation || active != nil || hintWindowDeadline != nil {
            return .working
        }
        return .idle
    }

    /// The accepted sample, until an authoritative invalidation revokes it.
    private(set) var currentObservation: EPUBAcceptedObservation?

    /// - Parameters:
    ///   - eligibility: read from the live spread at every decision; never cached.
    ///   - documentCapability: the capability of the current document, ready or not.
    ///   - nativeScrollOffset: the scroll view's content offset now, or `nil`
    ///     when there is none to check an answer against.
    ///   - read: starts one bridge read, calling `completion` at most once.
    ///   - reissueHandshake: hands `capability` to the document again.
    ///   - onAccepted: told of each accepted sample, equal ones included.
    init(
        scheduler: EPUBDeadlineScheduler,
        eligibility: @escaping @MainActor () -> EPUBObservationEligibility,
        documentCapability: @escaping @MainActor () -> EPUBSpreadFrameCapability?,
        nativeScrollOffset: @escaping @MainActor () -> EPUBScrollOffset?,
        read: @escaping Read,
        reissueHandshake: @escaping @MainActor (EPUBSpreadFrameCapability) -> Void,
        onAccepted: @escaping @MainActor (EPUBAcceptedObservation) -> Void
    ) {
        self.scheduler = scheduler
        self.eligibility = eligibility
        self.documentCapability = documentCapability
        self.nativeScrollOffset = nativeScrollOffset
        self.read = read
        self.reissueHandshake = reissueHandshake
        self.onAccepted = onAccepted
    }

    // MARK: - Spread events

    /// The spread's readiness became `state`: a new load starts over, ready
    /// asks for a measurement, and anything else revokes the accepted sample.
    func readinessDidChange(to state: EPUBSpreadReadiness.State) {
        switch state {
        case .loading:
            reset()
        case .ready:
            invalidate()
            request()
        case .unavailable, .initializing, .failed:
            // A writer can lay the document out anew.
            calibration = nil
            invalidate()
        }
        // Readiness can fail or be invalidated while the observation still owes the same read.
        onPendingWorkChange?()
    }

    /// The bridge's location transport reported `event`.
    func transportDidReport(_ event: EPUBLocationTransportEvent) {
        switch event {
        case let .handshakeFailed(capability):
            handshakeDidFail(for: capability)
        case .lateCompletion:
            grant(.lateCompletion)
        case .slotAvailable:
            slotAvailable()
        }
    }

    // MARK: - Signals

    /// An authoritative change of what the document shows. Keeps the
    /// obligation; a read already outstanding can no longer be accepted.
    func invalidate() {
        authorityRevision &+= 1
        answeredBehindTheScrollView = false
        currentObservation = nil
    }

    /// An authoritative settlement asks for a measurement. It bypasses the hint
    /// window unless native motion is still reported, when it waits one window.
    func request() {
        hasObligation = true
        attemptDispatch(waitingOutNativeMotion: true)
    }

    /// A page hint asks for one measurement at the end of a fixed window that
    /// later hints neither extend nor restart. Ignored while unavailable or
    /// while the hand-off is missing.
    func hint() {
        guard hintWindowDeadline == nil, unavailability == nil, !isRegistrationMissing else {
            return
        }
        armHintWindow()
    }

    /// The transport is free: retained work may take it.
    func slotAvailable() {
        attemptDispatch(waitingOutNativeMotion: false)
    }

    /// Grants one recovery cycle and asks for a measurement. It never bypasses
    /// an occupied transport, and ends only an unavailability it can resolve.
    /// A read already outstanding becomes the granted cycle's first attempt,
    /// so that cycle starts now. A missing hand-off ends with any grant: the
    /// registration completes it, and every other grant re-issues it.
    func grant(_ grant: EPUBObservationGrant) {
        if grant == .registration {
            endHandshakeRecovery()
        } else if isRegistrationMissing {
            endHandshakeRecovery()
            if let capability = documentCapability() {
                reissueHandshake(capability)
            }
        }
        if unavailability.map({ grant.ends($0) }) ?? true {
            unavailability = nil
            cycle = RecoveryCycle(firstDispatch: active == nil ? nil : scheduler.now())
        }
        request()
    }

    /// The hand-off of `capability` ended without a registration. The current
    /// document's gets one re-issue after the retry gap; a second failure stops
    /// reads until a grant, keeping any read's own reason.
    func handshakeDidFail(for capability: EPUBSpreadFrameCapability) {
        guard capability == documentCapability() else {
            return
        }
        guard !handshakeRetryUsed else {
            isRegistrationMissing = true
            cancelReadTimers()
            return
        }
        handshakeRetryUsed = true
        handshakeRetryDeadline = scheduler.schedule(scheduler.now() + Self.retryGap) { [weak self] in
            guard let self else { return }
            handshakeRetryDeadline = nil
            guard documentCapability() == capability else { return }
            reissueHandshake(capability)
        }
    }

    /// A new document, or teardown: drops the obligation, the accepted sample
    /// and every timer. An outstanding read still occupies the transport until
    /// it actually completes; its answer is ignored.
    func reset() {
        authorityRevision &+= 1
        hasObligation = false
        active = nil
        cancelReadTimers()
        endHandshakeRecovery()
        cycle = RecoveryCycle()
        consecutiveStaleAnswers = 0
        calibration = nil
        answeredBehindTheScrollView = false
        unavailability = nil
        currentObservation = nil
        latestAccepted = nil
    }

    /// No re-issue pending and the re-issue allowance restored.
    private func endHandshakeRecovery() {
        handshakeRetryDeadline?.cancel()
        handshakeRetryDeadline = nil
        handshakeRetryUsed = false
        isRegistrationMissing = false
    }

    // MARK: - Dispatch

    private func armHintWindow() {
        hintWindowDeadline = scheduler.schedule(scheduler.now() + Self.hintWindow) { [weak self] in
            guard let self else { return }
            hintWindowDeadline = nil
            consecutiveStaleAnswers = 0
            hasObligation = true
            attemptDispatch(waitingOutNativeMotion: false)
        }
    }

    private func attemptDispatch(waitingOutNativeMotion: Bool) {
        guard
            hasObligation,
            active == nil,
            unavailability == nil,
            !isRegistrationMissing,
            retryDeadline == nil
        else {
            return
        }
        switch eligibility() {
        case let .eligible(capability):
            dispatch(capability)
        case .nativeMotion:
            if waitingOutNativeMotion, hintWindowDeadline == nil {
                armHintWindow()
            }
        case .unsettled, .needsLoad:
            break
        }
    }

    private func dispatch(_ capability: EPUBSpreadFrameCapability) {
        let now = scheduler.now()
        let previousCycle = cycle
        let firstDispatch = cycle.firstDispatch ?? now
        let deadline = EPUBLocatorOperationDeadline(expiringAt: min(
            now + Self.readBudget,
            firstDispatch + Self.recoveryCeiling
        ))
        // A retry the spread could only start after the cycle's ceiling.
        guard !deadline.hasExpired(at: now) else {
            becomeUnavailable(.readFailed)
            return
        }
        cycle.firstDispatch = firstDispatch
        lastReadID += 1
        let id = lastReadID
        active = ActiveRead(id: id, authorityRevision: authorityRevision, capability: capability)
        // The read carries the obligation; a request while it runs retains a
        // follow-up.
        hasObligation = false
        let start = read(deadline) { [weak self] outcome in
            self?.readDidFinish(id, with: outcome)
        }
        guard start != .started else {
            return
        }
        active = nil
        hasObligation = true
        cycle = previousCycle
        if start == .deadlinePassed {
            becomeUnavailable(.readFailed)
        }
    }

    private func readDidFinish(_ id: Int, with outcome: EPUBProgressionReadOutcome) {
        guard let read = active, read.id == id else {
            return
        }
        active = nil
        switch outcome {
        case let .sample(sample):
            // The bridge measured under another capability than the spread
            // was ready with: the two disagree, which a retry cannot fix.
            guard sample.capability == read.capability else {
                hasObligation = true
                becomeUnavailable(.invalidProvenance)
                return
            }
            guard
                read.authorityRevision == authorityRevision,
                eligibility() == .eligible(read.capability)
            else {
                restartAfterStaleRead()
                return
            }
            guard !trailsTheScrollView(sample) else {
                answeredBehindTheScrollView = true
                restartAfterStaleRead()
                return
            }
            // A capture that missed its budget may fit a second time; a
            // retried sample is accepted without its passage.
            guard !sample.isPassageIncomplete || cycle.retryUsed else {
                hasObligation = true
                retryOrGiveUp()
                return
            }
            accept(sample)
        case .cancelled:
            restartAfterStaleRead()
        case .unavailable, .failed:
            guard read.authorityRevision == authorityRevision else {
                restartAfterStaleRead()
                return
            }
            hasObligation = true
            retryOrGiveUp()
        case .invalid:
            hasObligation = true
            becomeUnavailable(.invalidProvenance)
        case .expired:
            hasObligation = true
            becomeUnavailable(.operationPending)
        }
    }

    /// Authority changed under the read, the bridge cancelled it, or the spread
    /// stopped being eligible: its answer says nothing about what is shown now.
    /// That is not a failure: the cycle restarts and the obligation is tried
    /// again when eligible, at once for the first stale answer and at the end
    /// of a hint window for each one after it, so motion that keeps every
    /// answer stale reads at most twice per window.
    private func restartAfterStaleRead() {
        hasObligation = true
        cycle = RecoveryCycle()
        consecutiveStaleAnswers += 1
        guard consecutiveStaleAnswers == 1 else {
            if hintWindowDeadline == nil {
                armHintWindow()
            }
            return
        }
        attemptDispatch(waitingOutNativeMotion: false)
    }

    /// UIKit moves the scroll view and calls its delegate before WebKit tells
    /// the page the new offset, so a read the delegate starts can measure the
    /// offset the page is leaving. Such an answer has not moved as far as the
    /// scroll view since the last accepted sample.
    private func trailsTheScrollView(_ sample: EPUBProgressionSample) -> Bool {
        guard
            !answeredBehindTheScrollView,
            let calibration,
            let page = sample.pageOffset,
            let native = nativeScrollOffset()
        else {
            return false
        }
        let tolerance = 1.0
        return abs((page.x - calibration.page.x) - (native.x - calibration.native.x)) > tolerance
            || abs((page.y - calibration.page.y) - (native.y - calibration.native.y)) > tolerance
    }

    /// The retry's own dispatch applies the cycle's ceiling.
    private func retryOrGiveUp() {
        guard !cycle.retryUsed else {
            becomeUnavailable(.readFailed)
            return
        }
        cycle.retryUsed = true
        retryDeadline = scheduler.schedule(scheduler.now() + Self.retryGap) { [weak self] in
            guard let self else { return }
            retryDeadline = nil
            attemptDispatch(waitingOutNativeMotion: false)
        }
    }

    private func accept(_ sample: EPUBProgressionSample) {
        let stamp: UInt64
        if let latestAccepted, latestAccepted.sample == sample {
            stamp = latestAccepted.stamp
        } else {
            lastStamp &+= 1
            stamp = lastStamp
        }
        let accepted = EPUBAcceptedObservation(sample: sample, stamp: stamp)
        latestAccepted = accepted
        currentObservation = accepted
        cycle = RecoveryCycle()
        consecutiveStaleAnswers = 0
        answeredBehindTheScrollView = false
        if let page = sample.pageOffset, let native = nativeScrollOffset() {
            calibration = (page, native)
        } else {
            calibration = nil
        }
        onAccepted(accepted)
        attemptDispatch(waitingOutNativeMotion: false)
    }

    /// Stops the read timers; a pending hand-off re-issue is not a read and
    /// still runs.
    private func becomeUnavailable(_ reason: EPUBObservationUnavailability) {
        unavailability = reason
        cancelReadTimers()
    }

    private func cancelReadTimers() {
        hintWindowDeadline?.cancel()
        hintWindowDeadline = nil
        retryDeadline?.cancel()
        retryDeadline = nil
    }
}

//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import UIKit

extension EPUBSpreadView {
    /// Applies a runtime CSS settings change (font family, theme, font size,
    /// publisher styles) as a generation-bound, latest-wins same-document
    /// mutation. Acquiring a position writer transitions the spread
    /// ready → initializing → ready in a new generation, so an in-flight precise
    /// landing is superseded rather than racing the reflow, and any later
    /// command awaits the settle through command readiness. Rapid changes
    /// coalesce newest-wins — the view model sends the FULL property snapshot,
    /// so coalescing never drops an earlier change's properties.
    ///
    /// A spread that is still loading applies the change once it publishes
    /// command readiness (its load generation resolves to `.ready` unchanged),
    /// so an offscreen neighbor mid-load is not left on stale CSS. A terminal or
    /// replaced document (a reload, invalidation, or failure supersedes it)
    /// drops out.
    ///
    /// While the spread's scene is in the background, where WebKit stops
    /// rendering and a write could only wait out its deadline and fail
    /// readiness, the newest snapshot waits for the scene to return. A write
    /// already running when the scene leaves keeps its writer lease until the
    /// newest snapshot settles in the foreground, so nothing measures the
    /// reflow it may have started.
    func applyCSSSettings(_ script: String) {
        pendingCSSSettings = script
        scheduleCSSMutation()
    }

    @objc func sceneDidEnterBackground(_ notification: Notification) {
        guard
            let scene = window?.windowScene,
            notification.object as AnyObject? === scene
        else {
            return
        }
        cssBackgroundScene = scene
        cssMutationTask?.cancel()
    }

    @objc func sceneWillEnterForeground(_ notification: Notification) {
        guard
            let scene = cssBackgroundScene,
            notification.object as AnyObject? === scene
        else {
            return
        }
        cssBackgroundScene = nil
        scheduleCSSMutation()
    }

    private func scheduleCSSMutation() {
        guard cssBackgroundScene == nil, pendingCSSSettings != nil else { return }
        let predecessor = cssMutationTask
        predecessor?.cancel()
        cssMutationTask = Task { @MainActor [weak self] in
            await predecessor?.value
            guard !Task.isCancelled else { return }
            await self?.applyPendingCSSSettings()
        }
    }

    private func applyPendingCSSSettings() async {
        if cssWriterLease == nil {
            guard
                case .ready = await readiness.waitForCommandReadiness(for: readiness.generation),
                !Task.isCancelled
            else {
                return
            }
            cssWriterLease = readiness.acquirePositionWriter()
        }
        guard
            let lease = cssWriterLease,
            case .initializing(lease.generation, _) = readiness.state,
            let script = pendingCSSSettings
        else {
            return
        }

        let deadline = resolveInitializationStabilityDeadline(for: .ownCap)
        let succeeded = await applyCSSScript(script, until: deadline)
        // A newer snapshot or the scene leaving cancelled this write after it may
        // have changed the DOM; the lease is kept for the write that replaces it.
        guard !Task.isCancelled else { return }
        pendingCSSSettings = nil
        cssWriterLease = nil
        readiness.finishMutation(lease, outcome: succeeded ? .succeeded : .failed)
    }

    func discardCSSMutation() {
        cssMutationTask?.cancel()
        pendingCSSSettings = nil
        cssWriterLease = nil
    }
}

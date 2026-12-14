//
//  ListView+RowAnimator.swift
//  ListViewKit
//

import DisplayLink
import Foundation

#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

@MainActor final class RowAnimatorDisplayLink: DisplayLinkDelegate {
    private let link: DisplayLink
    private var clock = DisplayLinkClock()
    private let onTick: (TimeInterval) -> Void

    init(context: DisplayLinkContext, onTick: @escaping (TimeInterval) -> Void) {
        link = DisplayLink(context: context, preferredFrameRateRange: .list)
        self.onTick = onTick
        link.delegate = self
    }

    var preferredFrameRateRange: DisplayLinkFrameRateRange { link.preferredFrameRateRange }
    func deliver(_ frame: DisplayLinkFrame) { displayLink(link, didUpdate: frame) }
    func displayLink(_: DisplayLink, didUpdate frame: DisplayLinkFrame) { onTick(clock.elapsed(at: frame)) }
}

extension ListView {
    private func drivingRowAnimator(_ body: () -> Void) {
        let wasRunning = isDrivingRowAnimator
        isDrivingRowAnimator = true
        defer { isDrivingRowAnimator = wasRunning }
        body()
    }

    private func clearRowAnimatorState() {
        rowAnimatorLink = nil
        scrollLedger.reset(offsetY: contentOffset.y)
        for entry in visibleRows.values { clearRowDisplacement(on: entry.view) }
    }

    func applyRowAnimator() {
        guard rowAnimator != nil, !isDrivingRowAnimator else { return }
        guard !prefersReducedMotion else {
            // Drain ledger so travel banked under reduced motion isn't spent in one frame later.
            scrollLedger.reset(offsetY: contentOffset.y)
            return
        }
        if scrollLedger.pending != 0 {
            advanceRowAnimator(duration: rowAnimatorLink == nil ? 1.0 / 120.0 : 0)
        }
        applyRowDisplacements()
        updateRowAnimatorLink()
    }

    func refreshMountOverscan() {
        guard let animator = rowAnimator, !prefersReducedMotion else {
            mountOverscan = 0
            return
        }
        let requested = animator.maximumDisplacement
        mountOverscan = requested.isFinite ? min(max(0, requested), 1000) : 0
    }

    var prefersReducedMotion: Bool {
        if let reducedMotionOverride { return reducedMotionOverride }
        #if canImport(UIKit)
            return UIAccessibility.isReduceMotionEnabled
        #elseif canImport(AppKit)
            return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #endif
    }

    func rowAnimatorDidChange(from previous: (any ListRowAnimator)?) {
        // Reset the old animator before clearing rows so it cannot leave displacements behind.
        if var previous { previous.reset() }
        if var installed = rowAnimator as? any ListRowAnimator & ListRowAnimatorOwnedState {
            installed.takeOwnedState()
            // Guard reentrancy so writing back owned state does not re-trigger `didSet`.
            drivingRowAnimator { rowAnimator = installed }
        }
        clearRowAnimatorState()
        refreshMountOverscan()
        requestLayout()
    }

    private func animatorContext(scrollDelta: CGFloat, deltaTime: TimeInterval) -> ListAnimatorContext {
        if let live = interactionLocationInViewportY, bounds.height > 0 {
            rowAnimatorGripViewportY = min(max(0, live), bounds.height)
        }
        let viewport = viewportRect.offsetBy(dx: 0, dy: topInset)
        return .init(
            viewportRect: viewport,
            contentRect: contentRect.offsetBy(dx: 0, dy: topInset),
            interactionAnchorY: viewport.minY + (rowAnimatorGripViewportY ?? bounds.height),
            scrollDelta: scrollDelta,
            deltaTime: deltaTime,
            isUserInteracting: isReaderHoldingScroll
        )
    }

    private func applyRowDisplacements() {
        guard let animator = rowAnimator, !visibleRows.isEmpty else { return }
        let context = animatorContext(scrollDelta: 0, deltaTime: 0)
        drivingRowAnimator {
            let keepsRowsReady = isPreparing
            let mounted = keepsRowsReady ? mountRect : .zero
            withoutImplicitAnimation {
                for (identifier, entry) in visibleRows {
                    guard let index = indexByID[identifier] else { continue }
                    if keepsRowsReady, isKeptOnlyForPreparation(entry.view, at: index, identifier: identifier, mounted: mounted) {
                        leaveRowToItsPlacement(entry.view)
                        continue
                    }
                    entry.view.isOfferedToRowAnimator = true
                    animator.update(row: entry.view, at: index, frame: entry.view.placedFrame, in: context)
                }
            }
        }
    }

    private func leaveRowToItsPlacement(_ row: ListRowView) {
        guard row.presentationOffset != 0 || row.isOfferedToRowAnimator else { return }
        if row.presentationOffset != 0 { setRowPresentationOffset(0, on: row) }
        row.isOfferedToRowAnimator = false
        forgetRowAnimation(of: row)
    }

    func clearRowDisplacement(on row: ListRowView) {
        // Fast-path before `withoutImplicitAnimation` to avoid per-recycled-row AppKit context overhead.
        guard row.presentationOffset != 0 else { return }
        withoutImplicitAnimation { setRowPresentationOffset(0, on: row) }
    }

    func forgetRowAnimation(of row: ListRowView) {
        guard let animator = rowAnimator as? ListRowAnimatorOwnedState else { return }
        animator.forgetRow(mountID: row.mountID)
    }

    func tickRowAnimator(duration: TimeInterval) {
        guard rowAnimator != nil, !isDrivingRowAnimator else { return }
        guard !prefersReducedMotion else {
            resetRowAnimator()
            return
        }
        advanceRowAnimator(duration: duration)
        applyRowDisplacements()
        updateRowAnimatorLink()
    }

    private func advanceRowAnimator(duration: TimeInterval) {
        animatorTickCount &+= 1
        scrollLedger.accrue(offsetY: contentOffset.y)
        let context = animatorContext(scrollDelta: scrollLedger.consume(), deltaTime: min(duration, 1.0 / 30.0))
        drivingRowAnimator { rowAnimator?.willUpdate(context) }
    }

    private func updateRowAnimatorLink() {
        guard let animator = rowAnimator, window != nil, !prefersReducedMotion,
              animator.wantsNextFrame || scrollLedger.pending != 0 else {
            rowAnimatorLink = nil
            return
        }
        guard rowAnimatorLink == nil else { return }
        rowAnimatorLink = RowAnimatorDisplayLink(context: .view(self)) { [weak self] elapsed in
            self?.tickRowAnimator(duration: elapsed)
        }
    }

    func resetRowAnimator() {
        rowAnimatorLink = nil
        // Reset the animator before clearing rows so it cannot leave displacements behind.
        drivingRowAnimator { rowAnimator?.reset() }
        clearRowAnimatorState()
    }
}

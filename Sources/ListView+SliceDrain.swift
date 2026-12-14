import QuartzCore

#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

extension ListView {
    static var sliceBudget: CFTimeInterval { 0.002 }
    private static var widthChurnHoldOff: CFTimeInterval { 0.15 }
    // Poll at ~60Hz while held off by interaction instead of spinning the run loop.
    private static var interactionPollInterval: CFTimeInterval { 1.0 / 60.0 }

    func scheduleSliceDrain() {
        guard rowLayout.hasPendingRows, !isSliceDrainScheduled else { return }
        isSliceDrainScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated { self?.drainSlice() }
        }
    }

    private func scheduleSliceDrain(after delay: CFTimeInterval) {
        guard !isSliceDrainScheduled else { return }
        isSliceDrainScheduled = true
        let timer = Timer(timeInterval: max(delay, 0.01), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.drainSlice() }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func drainSlice() {
        isSliceDrainScheduled = false
        sliceDrainPassCount &+= 1
        guard rowLayout.hasPendingRows else { return }
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
            let isBlocked = inLiveResize || isScrollOffsetOwnedByUser
        #else
            let isBlocked = isScrollOffsetOwnedByUser
        #endif
        let holdOff = isBlocked ? Self.interactionPollInterval : Self.widthChurnHoldOff - (CACurrentMediaTime() - lastWidthChangeAt)
        if holdOff > 0 {
            scheduleSliceDrain(after: holdOff)
            return
        }
        let (offsetDelta, heightChanged) = rowLayout.drainPendingRows(
            intersecting: preparationRect, anchoredAt: viewportRect,
            deadline: CACurrentMediaTime() + Self.sliceBudget
        )
        if offsetDelta != 0 { compensateScrollOffset(by: offsetDelta) }
        if heightChanged || offsetDelta != 0 {
            contentSize = supposedContentSize
            requestLayout()
        }
        scheduleSliceDrain()
    }
}

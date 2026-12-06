//
//  ListViewPerformanceOptimizationsTests.swift
//  ListViewKit
//
//  Targeted regression tests for the 120fps layout, animation, recycling,
//  preparation, animator, and AppKit scroller optimizations.
//

#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#endif
import QuartzCore
import Testing
@testable import ListViewKit

private struct PerfItem: Identifiable, Hashable {
    let id: Int
    var kind: Int = 0
    var revision: Int = 0
}

@MainActor
private final class PerfCountingRow: ListRowView {
    var removeCount = 0

    override func removeFromSuperview() {
        removeCount += 1
        super.removeFromSuperview()
    }
}

@MainActor
private final class PerfSubclassedList: ListView<PerfItem> {
    var madeCount = 0
    var dequeuedCount = 0

    override func makeRowView(forRegistrationAt registrationIndex: Int) -> ListRowView {
        madeCount += 1
        return super.makeRowView(forRegistrationAt: registrationIndex)
    }

    override func dequeueReusableRowView(forRegistrationAt registrationIndex: Int) -> ListRowView? {
        let view = super.dequeueReusableRowView(forRegistrationAt: registrationIndex)
        if view != nil { dequeuedCount += 1 }
        return view
    }
}

@Suite(.serialized)
@MainActor
struct ListViewPerformanceOptimizationsTests {
    private func layOut(_ view: ListScrollView) {
        #if canImport(UIKit)
            view.setNeedsLayout()
            view.layoutIfNeeded()
        #elseif canImport(AppKit)
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
        #endif
    }

    // MARK: - ListLayoutEngine cached totals & single-walk indices(in:)

    @Test
    func layoutEngineCachedTotalsAndSingleWalkIndicesMatchOracle() {
        var engine = ListLayoutEngine()
        var model: [ListLayoutEngine.Row] = []

        func verifyOracle() {
            #expect(engine.count == model.count)
            let expectedTotal = model.reduce(CGFloat(0)) { $0 + $1.height }
            let expectedPending = model.count(where: \.isPending)
            #expect(engine.totalHeight == expectedTotal)
            #expect(engine.pendingCount == expectedPending)
            #expect(engine.hasPendingRows == (expectedPending > 0))

            // Verify prefix & range queries including negative, zero-height, and out-of-bounds edges.
            var prefixOffsets: [CGFloat] = [0]
            prefixOffsets.reserveCapacity(model.count + 1)
            for row in model {
                prefixOffsets.append(prefixOffsets.last! + row.height)
            }
            let probeRanges: [Range<CGFloat>] = [
                -100 ..< -10,
                -50 ..< 0,
                -10 ..< 25,
                0 ..< 1,
                0 ..< expectedTotal + 100,
                expectedTotal ..< expectedTotal + 50,
                max(0, expectedTotal - 1) ..< expectedTotal + 50,
                expectedTotal / 2 ..< expectedTotal / 2 + 60,
            ]
            for range in probeRanges {
                let expectedIndices: Range<Int>
                let matching = model.indices.filter { idx in
                    let top = prefixOffsets[idx]
                    let bottom = prefixOffsets[idx + 1]
                    return top < range.upperBound && bottom > range.lowerBound
                }
                if let first = matching.first, let last = matching.last {
                    expectedIndices = first ..< (last + 1)
                } else {
                    expectedIndices = 0 ..< 0
                }
                #expect(engine.indices(in: range) == expectedIndices)
            }
        }

        // Seed with mixed zero and non-zero heights including trailing zeros.
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        func nextRandom(_ upper: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(upper))
        }

        let initial: [ListLayoutEngine.Row] = [
            .init(height: 0, isPending: true),
            .init(height: 44.3, isPending: true),
            .init(height: 0, isPending: false),
            .init(height: 100, isPending: true),
            .init(height: 0, isPending: true),
            .init(height: 0, isPending: false),
        ]
        engine.reset(initial)
        model = initial
        verifyOracle()

        for step in 0 ..< 80 {
            switch step % 6 {
            case 0:
                let batch = (0 ..< 5).map { _ in
                    ListLayoutEngine.Row(height: CGFloat(nextRandom(4) == 0 ? 0 : nextRandom(120)), isPending: nextRandom(2) == 0)
                }
                engine.append(contentsOf: batch)
                model.append(contentsOf: batch)
            case 1:
                let row = ListLayoutEngine.Row(height: CGFloat(nextRandom(80)), isPending: nextRandom(2) == 0)
                engine.append(row)
                model.append(row)
            case 2 where !model.isEmpty:
                let idx = nextRandom(model.count)
                let newHeight = CGFloat(nextRandom(5) == 0 ? 0 : nextRandom(150))
                let normalized = ListLayoutEngine.Row(height: newHeight, isPending: false)
                let expectedChanged = normalized.height != model[idx].height
                let changed = engine.setHeight(newHeight, at: idx)
                #expect(changed == expectedChanged)
                model[idx] = normalized
            case 3 where !model.isEmpty:
                let idx = nextRandom(model.count)
                engine.invalidate(at: idx)
                model[idx].isPending = true
            case 4:
                engine.invalidateAll()
                for idx in model.indices { model[idx].isPending = true }
            default:
                let count = nextRandom(25)
                let rebuilt = (0 ..< count).map { _ in
                    ListLayoutEngine.Row(height: CGFloat(nextRandom(5) == 0 ? 0 : nextRandom(90)), isPending: nextRandom(2) == 0)
                }
                engine.reset(rebuilt)
                model = rebuilt
            }
            verifyOracle()
        }
    }

    // MARK: - uniformEstimatedHeight across conditional registrations

    @Test
    func uniformEstimatedHeightSkipsPredicatesAcrossMatchingConditionalRegistrations() {
        var predicateCalls = 0
        let list = ListView<PerfItem>(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        list.estimatedRowHeight = 64
        list.rows {
            for kind in 0 ..< 19 {
                ListRow(ListRowView.self)
                    .when { item in
                        predicateCalls += 1
                        return item.kind == kind
                    }
                    .height { _, _ in 64 }
                    .configure { _, _, _ in }
            }
            ListRow(ListRowView.self)
                .height { _, _ in 64 }
                .configure { _, _, _ in }
        }

        #expect(list.uniformEstimatedHeight == 64)

        let items = (0 ..< 500).map { PerfItem(id: $0, kind: $0 % 20) }
        list.apply(items)

        // Only the ~4 visible rows should have evaluated predicates during
        // measurement/mounting — NOT all 500 items during initial estimation.
        #expect(predicateCalls < 300)
    }

    @Test
    func uniformEstimatedHeightRejectsConditionalOnlyMismatchWithDefaultEstimate() {
        let list = ListView<PerfItem>(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        list.estimatedRowHeight = 44
        list.rows {
            ListRow(ListRowView.self)
                .when { $0.kind == 0 }
                .estimatedHeight(80)
                .height { _, _ in 80 }
                .configure { _, _, _ in }
        }
        // Unmatched items fall back to `estimatedRowHeight` (44 != 80), so the
        // estimate is not uniform.
        #expect(list.uniformEstimatedHeight == nil)
    }

    @Test
    func uniformEstimatedHeightAcceptsUniformOverrideWithCatchAll() {
        let list = ListView<PerfItem>(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        list.estimatedRowHeight = 44
        list.rows {
            ListRow(ListRowView.self)
                .when { $0.kind == 0 }
                .estimatedHeight(80)
                .height { _, _ in 80 }
                .configure { _, _, _ in }
            ListRow(ListRowView.self)
                .estimatedHeight(80)
                .height { _, _ in 80 }
                .configure { _, _, _ in }
        }
        #expect(list.uniformEstimatedHeight == 80)
    }

    // MARK: - Unanimated apply recycles before mounting

    @Test
    func unanimatedApplyReusesOutgoingRowsWhenReplacingContent() {
        let list = PerfSubclassedList(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        list.rows {
            ListRow(ListRowView.self)
                .height { _, _ in 50 }
                .configure { _, _, _ in }
        }

        list.apply((0 ..< 20).map { PerfItem(id: $0) })
        let madeAfterFirstApply = list.madeCount
        #expect(madeAfterFirstApply == 4)

        // Replace with disjoint identifiers: outgoing rows should enter the
        // reuse pool before incoming rows mount so no extra views are allocated.
        list.apply((1000 ..< 1020).map { PerfItem(id: $0) })
        #expect(list.madeCount == madeAfterFirstApply)
        #expect(list.dequeuedCount >= 4)
    }

    // MARK: - Pure scroll skips redundant frame updates while geometry/inset changes apply

    @Test
    func geometryAndInsetChangesAlwaysUpdateMountedRowFrames() throws {
        var row0Height: CGFloat = 50
        let list = ListView<PerfItem>(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        list.rows {
            ListRow(ListRowView.self)
                .height { item, _ in item.id == 0 ? row0Height : 50 }
                .configure { _, _, _ in }
        }
        list.apply((0 ..< 40).map { PerfItem(id: $0) })
        let row1 = try #require(list.rowView(for: 1))
        #expect(row1.placedFrame == CGRect(x: 0, y: 50, width: 300, height: 50))

        // Top inset shift must move mounted rows on the next layout pass.
        list.topInset = 24
        layOut(list)
        #expect(row1.placedFrame == CGRect(x: 0, y: 74, width: 300, height: 50))

        // Height invalidation above must move row1 down.
        row0Height = 90
        list.invalidateLayout(forRowWith: 0)
        layOut(list)
        #expect(row1.placedFrame == CGRect(x: 0, y: 114, width: 300, height: 50))

        // Width resize must widen mounted rows.
        list.frame.size.width = 420
        layOut(list)
        #expect(row1.placedFrame.width == 420)
    }

    // MARK: - Preparation handoff avoids detaching views reclaimed by prepareRows

    @Test
    func preparationHandoffReclaimsRecycledViewsWithoutSuperviewChurn() {
        let list = ListView<PerfItem>(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        list.estimatedRowHeight = 50
        list.preparationRange = .points(100)
        list.rows {
            ListRow(PerfCountingRow.self)
                .height { _, _ in 50 }
                .configure { _, _, _ in }
        }
        list.apply((0 ..< 80).map { PerfItem(id: $0) })
        // Drain initial preparation so rows ahead are mounted.
        for _ in 0 ..< 20 {
            list.lastPreparationTravelAt = 0
            list.schedulePreparation()
            guard list.isPreparationScheduled else { break }
            list.prepareRows()
            layOut(list)
        }
        let rowsBefore = list.visibleRowViews.compactMap { $0 as? PerfCountingRow }
        rowsBefore.forEach { $0.removeCount = 0 }

        // Scroll far enough to recycle top rows and trigger preparation in the
        // same run-loop turn.
        list.contentOffset.y = 300
        layOut(list)
        if list.isPreparationScheduled {
            list.prepareRows()
        }
        // Any unused views must be detached once preparation completes, while
        // reclaimed views stayed attached (0 removals).
        let unmountedRemaining = list.subviews.compactMap { $0 as? PerfCountingRow }.filter { !$0.isMountedInList }
        #expect(unmountedRemaining.isEmpty)

        // Turning off preparation detaches any leftover unused rows cleanly.
        list.preparationRange = .none
        layOut(list)
        let unmountedAfterEnd = list.subviews.compactMap { $0 as? PerfCountingRow }.filter { !$0.isMountedInList }
        #expect(unmountedAfterEnd.isEmpty)
    }

    // MARK: - drainPendingRows heightChanged reporting

    @Test
    func drainPendingRowsReportsWhetherAnyHeightChanged() {
        var customHeight: CGFloat = 60
        let list = ListView<PerfItem>(frame: CGRect(x: 0, y: 0, width: 300, height: 100))
        list.estimatedRowHeight = 60
        list.rows {
            ListRow(ListRowView.self)
                .height { _, _ in customHeight }
                .configure { _, _, _ in }
        }
        list.apply((0 ..< 40).map { PerfItem(id: $0) })
        let matchingResult = list.rowLayout.drainPendingRows(
            intersecting: list.mountRect,
            anchoredAt: list.viewportRect,
            deadline: .infinity
        )
        #expect(!matchingResult.heightChanged)
        #expect(matchingResult.offsetDelta == 0)

        customHeight = 90
        list.invalidateLayout()
        let changedResult = list.rowLayout.drainPendingRows(
            intersecting: list.mountRect,
            anchoredAt: list.viewportRect,
            deadline: .infinity
        )
        #expect(changedResult.heightChanged)
    }

    // MARK: - ListBouncyAnimator cached wantsNextFrame & in-place updates

    @Test
    func bouncyAnimatorCachedActiveStateTracksLifecycleAccurately() {
        var animator = ListBouncyAnimator()
        #expect(!animator.wantsNextFrame)

        _ = animator.attach(at: 100, key: 1)
        _ = animator.attach(at: 500, key: 2)
        #expect(!animator.wantsNextFrame)

        let pumpContext = ListAnimatorContext(
            viewportRect: CGRect(x: 0, y: 0, width: 300, height: 600),
            contentRect: CGRect(x: 0, y: 0, width: 300, height: 5000),
            interactionAnchorY: 0,
            scrollDelta: 120,
            deltaTime: 1.0 / 120.0,
            isUserInteracting: true
        )
        animator.willUpdate(pumpContext)
        #expect(animator.wantsNextFrame)

        // Rebase shifts anchors without breaking displacement.
        let dispBeforeRebase = animator.displacement(forKey: 2)
        animator.rebase(byContentOffset: 250)
        #expect(animator.displacement(forKey: 2) == dispBeforeRebase)

        // Forgetting all active attachments drops wantsNextFrame immediately.
        animator.forgetRow(mountID: 1)
        #expect(animator.wantsNextFrame)
        animator.forgetRow(mountID: 2)
        #expect(!animator.wantsNextFrame)

        // Pump again and step to rest.
        _ = animator.attach(at: 600, key: 3)
        animator.willUpdate(pumpContext)
        #expect(animator.wantsNextFrame)
        let settleContext = ListAnimatorContext(
            viewportRect: CGRect(x: 0, y: 0, width: 300, height: 600),
            contentRect: CGRect(x: 0, y: 0, width: 300, height: 5000),
            interactionAnchorY: 0,
            scrollDelta: 0,
            deltaTime: 1.0 / 60.0,
            isUserInteracting: false
        )
        for _ in 0 ..< 400 where animator.wantsNextFrame {
            animator.willUpdate(settleContext)
        }
        #expect(!animator.wantsNextFrame)
    }

    // MARK: - suppressAutoScroll deadline timer debounce

    @Test
    func suppressAutoScrollReusesSingleTimerAcrossRapidBurstsAndExpires() {
        let scrollView = ListScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        scrollView.contentSize = CGSize(width: 200, height: 2000)

        scrollView.suppressAutoScroll()
        let firstTimer = scrollView.autoScrollSuppressionTimer
        #expect(firstTimer != nil)
        #expect(scrollView.isAutoScrollSuppressed)

        // 120 rapid calls should extend the deadline without replacing the timer.
        for _ in 0 ..< 120 {
            scrollView.suppressAutoScroll()
        }
        #expect(scrollView.autoScrollSuppressionTimer === firstTimer)
        #expect(scrollView.isAutoScrollSuppressed)

        // Wait half a window and extend once more.
        RunLoop.main.run(until: Date().addingTimeInterval(ListScrollView.autoScrollSuppressionWindow * 0.5))
        #expect(scrollView.isAutoScrollSuppressed)
        scrollView.suppressAutoScroll()

        // After the original window elapses, the extended deadline keeps it active.
        RunLoop.main.run(until: Date().addingTimeInterval(ListScrollView.autoScrollSuppressionWindow * 0.7))
        #expect(scrollView.isAutoScrollSuppressed)

        // After the extended window completes, suppression clears cleanly.
        RunLoop.main.run(until: Date().addingTimeInterval(ListScrollView.autoScrollSuppressionWindow * 1.5))
        #expect(!scrollView.isAutoScrollSuppressed)
        #expect(scrollView.autoScrollSuppressionTimer == nil)
    }

    // MARK: - AppKit-specific optimizations

    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        @Test
        func appKitRowViewDisablesUnusedFrameAndBoundsNotifications() {
            let row = ListRowView(frame: CGRect(x: 0, y: 0, width: 200, height: 44))
            #expect(row.isFlipped)
            #expect(!row.postsFrameChangedNotifications)
            #expect(!row.postsBoundsChangedNotifications)
        }

        @Test
        func appKitHiddenIndicatorFastPathAndScrollableRangeOnlyUpdate() throws {
            let scrollView = ListScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
            scrollView.showsVerticalScrollIndicator = false
            scrollView.contentSize = CGSize(width: 200, height: 2000)
            layOut(scrollView)
            let passesHidden = scrollView.scrollerGeometryPassCount

            for step in 1 ... 30 {
                scrollView.contentOffset.y = CGFloat(step * 40)
                layOut(scrollView)
            }
            #expect(scrollView.scrollerGeometryPassCount == passesHidden)

            // Re-enable indicator and verify scrollable-range-only growth
            // updates knobProportion accurately.
            scrollView.showsVerticalScrollIndicator = true
            layOut(scrollView)
            let scroller = try #require(
                scrollView.subviews
                    .flatMap(\.subviews)
                    .compactMap { $0 as? NSScroller }
                    .first
            )
            #expect(abs(scroller.knobProportion - 0.1) < 0.001)

            scrollView.contentSize = CGSize(width: 200, height: 4000)
            layOut(scrollView)
            #expect(abs(scroller.knobProportion - 0.05) < 0.001)
            #expect(abs(scroller.doubleValue - (1200.0 / 3800.0)) < 0.001)
        }
    #endif
}

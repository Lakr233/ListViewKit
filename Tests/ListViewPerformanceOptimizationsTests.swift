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
    var configuredIndex = -1

    override func removeFromSuperview() {
        removeCount += 1
        super.removeFromSuperview()
    }
}

@MainActor
private final class PerfAlternateRow: ListRowView {}

#if canImport(UIKit)
    private typealias PerfPlatformView = UIView
#elseif canImport(AppKit)
    private typealias PerfPlatformView = NSView
#endif

@MainActor
private final class PerfChildLayoutRow: ListRowView {
    let fill = PerfPlatformView(frame: .zero)
    var layoutCount = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
            fill.wantsLayer = true
        #endif
        addSubview(fill)
    }

    #if canImport(UIKit)
        override func layoutSubviews() {
            super.layoutSubviews()
            layoutCount += 1
            fill.frame = bounds
        }
    #elseif canImport(AppKit)
        override func layout() {
            super.layout()
            layoutCount += 1
            fill.frame = bounds
        }
    #endif
}

@MainActor
private func perfAnimationKeys(of view: PerfPlatformView) -> [String] {
    #if canImport(UIKit)
        view.layer.animationKeys() ?? []
    #elseif canImport(AppKit)
        view.layer?.animationKeys() ?? []
    #endif
}

#if canImport(AppKit) && !targetEnvironment(macCatalyst)
    private nonisolated func readRowIsFlippedNonisolated(_ row: ListRowView) -> Bool {
        row.isFlipped
    }

    private nonisolated func readScrollViewIsFlippedNonisolated(_ scrollView: ListScrollView) -> Bool {
        scrollView.isFlipped
    }
#endif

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
        let reclaimedWithoutDetach = rowsBefore.filter { $0.isMountedInList && $0.removeCount == 0 }
        #expect(!reclaimedWithoutDetach.isEmpty)

        // Turning off preparation detaches any leftover unused rows cleanly.
        list.preparationRange = .none
        layOut(list)
        let unmountedAfterEnd = list.subviews.compactMap { $0 as? PerfCountingRow }.filter { !$0.isMountedInList }
        #expect(unmountedAfterEnd.isEmpty)
    }

    @Test
    func preparationHandoffNeverLeavesVisibleGhostViewsOnRegistrationChangeOrZeroHeight() {
        var zeroedRowID: Int?
        var row1ConfigureCount = 0
        let list = ListView<PerfItem>(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        list.estimatedRowHeight = 50
        list.preparationRange = .points(200)
        list.rows {
            ListRow(PerfCountingRow.self)
                .when { $0.kind == 0 }
                .height { item, _ in item.id == zeroedRowID ? 0 : 50 }
                .configure { _, item, _ in
                    if item.id == 1 { row1ConfigureCount += 1 }
                }
            ListRow(PerfAlternateRow.self)
                .height { item, _ in item.id == zeroedRowID ? 0 : 50 }
                .configure { _, item, _ in
                    if item.id == 1 { row1ConfigureCount += 1 }
                }
        }
        list.apply((0 ..< 40).map { PerfItem(id: $0, kind: 0) })
        #expect(list.isPreparationScheduled)

        // Case 1: Switching a visible row to another registration while
        // preparation is queued must immediately detach the old view so it
        // cannot overlap the replacement row for a frame.
        list.update(PerfItem(id: 0, kind: 1, revision: 1))
        #expect(list.rowView(for: 0) is PerfAlternateRow)
        let visibleGhostsAfterSwap = list.subviews
            .compactMap { $0 as? ListRowView }
            .filter { !$0.isMountedInList && $0.placedFrame.offsetBy(dx: 0, dy: -list.topInset).intersects(list.mountRect) }
        #expect(visibleGhostsAfterSwap.isEmpty)

        // Case 2: Shrinking a visible row to zero height while preparation is
        // queued must detach its view immediately instead of leaving it at its
        // stale placedFrame inside the viewport until `prepareRows()`, and
        // subsequent layout passes must not thrash by remounting/recycling it.
        zeroedRowID = 1
        list.invalidateLayout(forRowWith: 1)
        layOut(list)
        #expect(list.rowView(for: 1) == nil)
        let visibleGhostsAfterZeroHeight = list.subviews
            .compactMap { $0 as? ListRowView }
            .filter { !$0.isMountedInList && $0.placedFrame.offsetBy(dx: 0, dy: -list.topInset).intersects(list.mountRect) }
        #expect(visibleGhostsAfterZeroHeight.isEmpty)

        let configuresBeforeRepeatLayout = row1ConfigureCount
        for step in 1 ... 5 {
            list.contentOffset.y = CGFloat(step)
            layOut(list)
        }
        #expect(list.rowView(for: 1) == nil)
        #expect(row1ConfigureCount == configuresBeforeRepeatLayout)

        // Draining preparation detaches any remaining off-screen candidates.
        if list.isPreparationScheduled {
            list.prepareRows()
        }
        let allUnmounted = list.subviews.compactMap { $0 as? ListRowView }.filter { !$0.isMountedInList }
        #expect(allUnmounted.isEmpty)
    }

    @Test
    func uniformEstimatedHeightHandlesMixedEstimatesDynamicUpdatesAndMeasuredRebuild() {
        var predicateCalls = 0
        let list = ListView<PerfItem>(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        list.estimatedRowHeight = 44
        list.rows {
            ListRow(PerfCountingRow.self)
                .when { item in
                    predicateCalls += 1
                    return item.kind == 0
                }
                .estimatedHeight(60)
                .height { _, _ in 60 }
                .configure { _, _, _ in }
            ListRow(PerfAlternateRow.self)
                .when { item in
                    predicateCalls += 1
                    return item.kind == 1
                }
                .estimatedHeight(90)
                .height { _, _ in 90 }
                .configure { _, _, _ in }
        }
        #expect(list.uniformEstimatedHeight == nil)
        #expect(!list.hasUnconditionalRegistration)
        #expect(!list.hasAnyPrepareHandler)

        let items = (0 ..< 10).map { PerfItem(id: $0, kind: $0 % 2) }
        list.apply(items)
        // Drain all measurements so `measured.count >= items.count`.
        _ = list.rowLayout.drainPendingRows(
            intersecting: list.mountRect,
            anchoredAt: list.viewportRect,
            deadline: .infinity
        )
        #expect(!list.rowLayout.hasPendingRows)

        // Reordering already-measured rows must skip conditional predicates
        // during rebuild (`rows(for:)` checks `measured[item.id]` first).
        predicateCalls = 0
        list.apply(items.reversed())
        // Only mounted rows that get reconfigured/rechecked may touch predicates,
        // never a full re-estimation pass of all items.
        #expect(predicateCalls < items.count * 2)

        // Dynamic `estimatedRowHeight` change updates `uniformEstimatedHeight`
        // immediately without re-registering rows.
        list.rows {
            ListRow(PerfCountingRow.self)
                .when { $0.kind == 0 }
                .estimatedHeight(80)
                .prepare { _, _ in false }
                .height { _, _ in 80 }
                .configure { _, _, _ in }
        }
        #expect(list.hasAnyPrepareHandler)
        #expect(!list.hasUnconditionalRegistration)
        #expect(list.uniformEstimatedHeight == nil)
        list.estimatedRowHeight = 80
        #expect(list.uniformEstimatedHeight == 80)
    }

    @Test
    func sliceBudgetMatches120HzHeadroomAndSliceDrainHandlesMatchingAndChangedHeights() {
        #expect(ListView<PerfItem>.sliceBudget == 0.002)

        var rowHeight: CGFloat = 60
        let list = ListView<PerfItem>(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        list.estimatedRowHeight = 60
        list.rows {
            ListRow(ListRowView.self)
                .height { _, _ in rowHeight }
                .configure { _, _, _ in }
        }
        list.apply((0 ..< 120).map { PerfItem(id: $0) })

        for _ in 0 ..< 200 where list.rowLayout.hasPendingRows {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        #expect(!list.rowLayout.hasPendingRows)
        #expect(list.contentSize.height == CGFloat(120 * 60))

        // Scroll mid-list, change height, invalidate, and let slice drain
        // update contentSize while keeping the anchored row visually stable.
        list.contentOffset.y = 3000
        layOut(list)
        let anchorID = list.indicesForVisibleRows.first.map { list.content[$0].id }
        rowHeight = 80
        list.invalidateLayout()
        layOut(list)
        for _ in 0 ..< 300 where list.rowLayout.hasPendingRows {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        layOut(list)
        #expect(!list.rowLayout.hasPendingRows)
        #expect(list.contentSize.height == CGFloat(120 * 80))
        if let anchorID, let anchorRow = list.rowView(for: anchorID) {
            #expect(anchorRow.placedFrame.height == 80)
        }
    }

    // MARK: - settleNewlyPlacedRows animated & unanimated behavior

    @Test
    func settleNewlyPlacedRowsWorksWithoutAndWithAmbientAnimation() throws {
        var row0Height: CGFloat = 60
        let list = ListView<PerfItem>(frame: CGRect(x: 0, y: 0, width: 300, height: 180))
        list.estimatedRowHeight = 60
        list.rows {
            ListRow(PerfChildLayoutRow.self)
                .height { item, _ in item.id == 0 ? row0Height : 60 }
                .configure { _, _, _ in }
        }

        // Unanimated cold load must lay out mounted row children cleanly.
        list.apply((0 ..< 40).map { PerfItem(id: $0) })
        let row0 = try #require(list.rowView(for: 0) as? PerfChildLayoutRow)
        #expect(row0.layoutCount >= 1)
        #expect(row0.fill.frame == row0.bounds)

        // Unanimated resize must also settle child frames after layout.
        row0Height = 100
        list.invalidateLayout(forRowWith: 0)
        layOut(list)
        #expect(row0.placedFrame.height == 100)
        #expect(row0.fill.frame == row0.bounds)

        // Inside an ambient animation, newly entering rows settle immediately
        // inside `layoutContent()` with zero animation keys on row and child.
        list.contentOffset.y = 1200
        #if canImport(UIKit)
            UIView.animate(withDuration: 0.35) {
                self.layOut(list)
            }
        #elseif canImport(AppKit)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.35
                context.allowsImplicitAnimation = true
                layOut(list)
            }
        #endif
        let entering = try #require(list.rowView(for: 20) as? PerfChildLayoutRow)
        #expect(entering.layoutCount >= 1)
        #expect(entering.fill.frame == entering.bounds)
        #expect(perfAnimationKeys(of: entering).isEmpty)
        #expect(perfAnimationKeys(of: entering.fill).isEmpty)

        // Prepared rows mounted off-screen also settle inside `prepareRows()`.
        let prepList = ListView<PerfItem>(frame: CGRect(x: 0, y: 0, width: 300, height: 180))
        prepList.estimatedRowHeight = 60
        prepList.preparationRange = .points(120)
        prepList.rows {
            ListRow(PerfChildLayoutRow.self)
                .height { _, _ in 60 }
                .configure { _, _, _ in }
        }
        prepList.apply((0 ..< 40).map { PerfItem(id: $0) })
        for _ in 0 ..< 20 {
            prepList.lastPreparationTravelAt = 0
            prepList.schedulePreparation()
            guard prepList.isPreparationScheduled else { break }
            prepList.prepareRows()
        }
        let prepared = try #require(prepList.rowView(for: 3) as? PerfChildLayoutRow)
        #expect(prepared.layoutCount >= 1)
        #expect(prepared.fill.frame == prepared.bounds)
    }

    // MARK: - Backfill, move, and delete (unanimated & animated)

    @Test
    func backfillMoveAndDeleteUnanimatedKeepFramesAndReuseConsistent() throws {
        var measuredIDs: [Int] = []
        let list = ListView<PerfItem>(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        list.estimatedRowHeight = 50
        list.rows {
            ListRow(PerfCountingRow.self)
                .height { item, _ in
                    measuredIDs.append(item.id)
                    return CGFloat(50 + (item.id % 3) * 10)
                }
                .configure { row, _, context in
                    row.configuredIndex = context.index
                }
        }

        let initial = (100 ..< 120).map { PerfItem(id: $0) }
        list.apply(initial, animated: false)
        _ = list.rowLayout.drainPendingRows(
            intersecting: list.mountRect,
            anchoredAt: list.viewportRect,
            deadline: .infinity
        )
        measuredIDs.removeAll()

        // 1. Backfill (prepend 30 items at top) without animation.
        let backfilled = (70 ..< 100).map { PerfItem(id: $0) } + initial
        list.apply(backfilled, animated: false)
        #expect(list.content.count == 50)
        // None of the previously measured items should be re-measured.
        #expect(measuredIDs.allSatisfy { $0 < 100 })
        for index in list.indicesForVisibleRows {
            let item = list.content[index]
            let row = try #require(list.rowView(for: item.id) as? PerfCountingRow)
            #expect(row.placedFrame == list.rectForRow(at: index))
            #expect(row.configuredIndex == index)
        }

        // 2. Move (swap top visible items) without animation.
        var reordered = backfilled
        reordered.swapAt(0, 2)
        reordered.swapAt(1, 3)
        list.apply(reordered, animated: false)
        for index in list.indicesForVisibleRows {
            let item = list.content[index]
            let row = try #require(list.rowView(for: item.id) as? PerfCountingRow)
            #expect(row.placedFrame == list.rectForRow(at: index))
            #expect(row.configuredIndex == index)
        }

        // 3. Delete (head, middle, tail) without animation.
        var trimmed = reordered
        trimmed.removeLast()
        trimmed.remove(at: 1)
        trimmed.removeFirst()
        list.apply(trimmed, animated: false)
        #expect(list.content.count == 47)
        for index in list.indicesForVisibleRows {
            let item = list.content[index]
            let row = try #require(list.rowView(for: item.id) as? PerfCountingRow)
            #expect(row.placedFrame == list.rectForRow(at: index))
            #expect(row.configuredIndex == index)
        }
        let unmountedAfterTrim = list.subviews.compactMap { $0 as? PerfCountingRow }.filter { !$0.isMountedInList }
        #expect(unmountedAfterTrim.isEmpty)

        // 4. Full clear removes all row views cleanly.
        list.apply([], animated: false)
        #expect(list.visibleRowViews.isEmpty)
        #expect(list.subviews.compactMap { $0 as? ListRowView }.isEmpty)
    }

    @Test
    func backfillMoveAndDeleteAnimatedMaintainConsistentFinalState() throws {
        let list = ListView<PerfItem>(frame: CGRect(x: 0, y: 0, width: 320, height: 250))
        list.estimatedRowHeight = 50
        list.rows {
            ListRow(PerfCountingRow.self)
                .height { _, _ in 50 }
                .configure { row, _, context in
                    row.configuredIndex = context.index
                }
        }

        let initial = (10 ..< 20).map { PerfItem(id: $0) }
        list.apply(initial, animated: false)

        // 1. Animated backfill (prepend 2 rows).
        let backfilled = [PerfItem(id: 8), PerfItem(id: 9)] + initial
        list.apply(backfilled, animated: true)
        let prepended = try #require(list.rowView(for: 8) as? PerfCountingRow)
        let shifted = try #require(list.rowView(for: 10) as? PerfCountingRow)
        #expect(prepended.placedFrame == list.rectForRow(at: 0))
        #expect(shifted.placedFrame == list.rectForRow(at: 2))
        #expect(shifted.configuredIndex == 2)
        #expect(!perfAnimationKeys(of: shifted).isEmpty)

        // 2. Animated move (swap visible rows 0 and 2).
        var moved = backfilled
        moved.swapAt(0, 2)
        list.apply(moved, animated: true)
        let movedRow0 = try #require(list.rowView(for: 10) as? PerfCountingRow)
        let movedRow2 = try #require(list.rowView(for: 8) as? PerfCountingRow)
        #expect(movedRow0.placedFrame == list.rectForRow(at: 0))
        #expect(movedRow2.placedFrame == list.rectForRow(at: 2))
        #expect(movedRow0.configuredIndex == 0)
        #expect(movedRow2.configuredIndex == 2)

        // 3. Animated delete (remove middle visible row).
        let deletedID = moved[1].id
        let afterDelete = moved.filter { $0.id != deletedID }
        list.apply(afterDelete, animated: true)
        #expect(list.rowView(for: deletedID) == nil)
        for index in list.indicesForVisibleRows {
            let item = list.content[index]
            let row = try #require(list.rowView(for: item.id))
            #expect(row.placedFrame == list.rectForRow(at: index))
        }

        // 4. Subsequent layout pass keeps placements valid without overlap.
        layOut(list)
        for index in list.indicesForVisibleRows {
            let item = list.content[index]
            let row = try #require(list.rowView(for: item.id))
            #expect(row.placedFrame == list.rectForRow(at: index))
        }
    }

    // MARK: - Memory release (no retain cycles across timers, preparation, animator)

    @Test
    func scrollViewAndListViewDeallocateCleanlyWithActiveTimersPreparationAndAnimator() {
        weak var weakScrollView: ListScrollView?
        autoreleasepool {
            let scrollView = ListScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
            weakScrollView = scrollView
            scrollView.showsVerticalScrollIndicator = false
            scrollView.contentSize = CGSize(width: 200, height: 2000)
            scrollView.suppressAutoScroll()
            scrollView.scroll(to: CGPoint(x: 0, y: 600), preserveVelocity: false)
            scrollView.cancelCurrentScrolling()
            layOut(scrollView)
        }
        #expect(weakScrollView == nil)

        weak var weakList: ListView<PerfItem>?
        weak var weakRow: PerfCountingRow?
        autoreleasepool {
            let list = ListView<PerfItem>(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
            weakList = list
            list.showsVerticalScrollIndicator = false
            list.estimatedRowHeight = 50
            list.preparationRange = .points(150)
            list.rowAnimator = ListBouncyAnimator()
            list.rows {
                ListRow(PerfCountingRow.self)
                    .height { _, _ in 50 }
                    .configure { _, _, _ in }
            }
            list.apply((0 ..< 40).map { PerfItem(id: $0) })
            weakRow = list.rowView(for: 0) as? PerfCountingRow
            #expect(weakRow != nil)
            list.contentOffset.y = 300
            layOut(list)
            list.holdMountedRows(for: 0.3)
            if list.isPreparationScheduled {
                list.prepareRows()
            }
            list.suppressAutoScroll()
        }
        #expect(weakList == nil)
        #expect(weakRow == nil)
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
    func suppressAutoScrollReusesSingleTimerAcrossRapidBurstsAndExpires() throws {
        let scrollView = ListScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        scrollView.contentSize = CGSize(width: 200, height: 2000)

        scrollView.suppressAutoScroll()
        let firstTimer = try #require(scrollView.autoScrollSuppressionTimer)
        let initialDeadline = scrollView.autoScrollSuppressionDeadline
        #expect(scrollView.isAutoScrollSuppressed)

        // 120 rapid calls should extend the deadline without replacing the timer.
        for _ in 0 ..< 120 {
            scrollView.suppressAutoScroll()
        }
        #expect(scrollView.autoScrollSuppressionTimer === firstTimer)
        #expect(scrollView.autoScrollSuppressionDeadline >= initialDeadline)
        #expect(scrollView.isAutoScrollSuppressed)

        // Deterministically simulate the original timer firing while the
        // extended deadline is still in the future: suppression must stay on
        // and reschedule a follow-up timer for the remaining window instead of
        // clearing early.
        scrollView.suppressAutoScroll()
        firstTimer.fire()
        #expect(scrollView.isAutoScrollSuppressed)
        let rescheduledTimer = try #require(scrollView.autoScrollSuppressionTimer)
        #expect(rescheduledTimer !== firstTimer)

        // Wait for the rescheduled window to expire naturally on the run loop.
        let waitDeadline = CACurrentMediaTime() + max(2.0, ListScrollView.autoScrollSuppressionWindow * 8)
        while scrollView.isAutoScrollSuppressed, CACurrentMediaTime() < waitDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        #expect(!scrollView.isAutoScrollSuppressed)
        #expect(scrollView.autoScrollSuppressionTimer == nil)
    }

    // MARK: - Platform animation suppression & AppKit-specific optimizations

    #if canImport(UIKit)
        @Test
        func uikitWithoutListAnimationNestingAndReenableGuard() {
            #expect(UIView.areAnimationsEnabled)
            var innerSuppressed = false
            var nestedReSuppressed = false
            var implicitSuppressed = false

            withoutListAnimation {
                innerSuppressed = !UIView.areAnimationsEnabled
                withoutListAnimation {
                    #expect(!UIView.areAnimationsEnabled)
                }
                // Even if caller code re-enables animations inside an outer
                // suppression scope, a nested suppression must still disable them.
                UIView.setAnimationsEnabled(true)
                withoutListAnimation {
                    nestedReSuppressed = !UIView.areAnimationsEnabled
                }
                UIView.setAnimationsEnabled(false)
            }
            UIView.animate(withDuration: 0.35) {
                withoutImplicitAnimation {
                    implicitSuppressed = !UIView.areAnimationsEnabled
                }
            }

            #expect(innerSuppressed)
            #expect(nestedReSuppressed)
            #expect(implicitSuppressed)
            #expect(UIView.areAnimationsEnabled)
        }
    #endif

    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        @Test
        func appKitRowViewAndScrollViewFlippedAndNotificationFlags() throws {
            let row = ListRowView(frame: CGRect(x: 0, y: 0, width: 200, height: 44))
            #expect(row.isFlipped)
            #expect(readRowIsFlippedNonisolated(row))
            #expect(!row.postsFrameChangedNotifications)
            #expect(!row.postsBoundsChangedNotifications)

            let scrollView = ListScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
            #expect(scrollView.isFlipped)
            #expect(readScrollViewIsFlippedNonisolated(scrollView))

            let overlay = try #require(scrollView.subviews.first { $0 is NSScrollView } as? NSScrollView)
            #expect(!overlay.automaticallyAdjustsContentInsets)
            #expect(!overlay.contentView.automaticallyAdjustsContentInsets)
            #expect(!overlay.postsFrameChangedNotifications)
            #expect(!overlay.postsBoundsChangedNotifications)
            if let documentView = overlay.documentView {
                #expect(documentView.isFlipped)
            }
        }

        @Test
        func appKitWithoutImplicitAnimationSuppressesTransactionsAndFallsBackInAmbientContext() {
            let disableActionsBefore = CATransaction.disableActions()
            var disabledInLightweight = false
            var disabledInNestedLightweight = false

            withoutImplicitAnimation {
                disabledInLightweight = CATransaction.disableActions()
                withoutImplicitAnimation {
                    disabledInNestedLightweight = CATransaction.disableActions()
                }
            }
            #expect(disabledInLightweight)
            #expect(disabledInNestedLightweight)
            #expect(CATransaction.disableActions() == disableActionsBefore)

            var ambientSuppressedImplicit = false
            var ambientSuppressedDuration = false
            var ambientDisabledActions = false
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.35
                context.allowsImplicitAnimation = true
                withoutImplicitAnimation {
                    ambientSuppressedImplicit = !NSAnimationContext.current.allowsImplicitAnimation
                    ambientSuppressedDuration = NSAnimationContext.current.duration == 0
                    ambientDisabledActions = CATransaction.disableActions()
                    // Nested `withoutListAnimation` hits the fast-path guard cleanly.
                    withoutListAnimation {
                        #expect(!NSAnimationContext.current.allowsImplicitAnimation)
                        #expect(NSAnimationContext.current.duration == 0)
                        #expect(CATransaction.disableActions())
                    }
                }
                #expect(context.allowsImplicitAnimation)
                #expect(context.duration == 0.35)
            }
            #expect(ambientSuppressedImplicit)
            #expect(ambientSuppressedDuration)
            #expect(ambientDisabledActions)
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
            let overlay = try #require(scrollView.subviews.first { $0 is NSScrollView } as? NSScrollView)
            #expect(!overlay.isHidden)
            #expect(overlay.frame == scrollView.bounds)
            #expect(abs(scroller.knobProportion - 0.1) < 0.001)
            #expect(abs(scroller.doubleValue - (1200.0 / 1800.0)) < 0.001)

            scrollView.contentSize = CGSize(width: 200, height: 4000)
            layOut(scrollView)
            #expect(abs(scroller.knobProportion - 0.05) < 0.001)
            #expect(abs(scroller.doubleValue - (1200.0 / 3800.0)) < 0.001)

            // Hide again, resize while hidden, scroll, then reveal: overlay
            // must reflect both the new size and scrolled offset immediately.
            scrollView.showsVerticalScrollIndicator = false
            layOut(scrollView)
            #expect(overlay.isHidden)
            scrollView.frame.size.height = 250
            scrollView.contentOffset.y = 750
            layOut(scrollView)
            #expect(overlay.isHidden)

            scrollView.showsVerticalScrollIndicator = true
            layOut(scrollView)
            #expect(!overlay.isHidden)
            #expect(overlay.frame == scrollView.bounds)
            #expect(abs(scroller.knobProportion - (250.0 / 4000.0)) < 0.001)
            #expect(abs(scroller.doubleValue - (750.0 / 3750.0)) < 0.001)
        }

        @Test
        func appKitAddRowSubviewKeepsScrollerOverlayTopmostAcrossMounts() throws {
            let list = ListView<PerfItem>(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
            list.rows {
                ListRow(PerfCountingRow.self)
                    .height { _, _ in 50 }
                    .configure { _, _, _ in }
            }
            let overlay = try #require(list.subviews.first { $0 is NSScrollView })

            list.apply((0 ..< 40).map { PerfItem(id: $0) })
            #expect(list.subviews.last === overlay)

            for offset in stride(from: CGFloat(100), through: 1200, by: 200) {
                list.contentOffset.y = offset
                layOut(list)
                #expect(list.subviews.last === overlay)
            }
        }
    #endif
}

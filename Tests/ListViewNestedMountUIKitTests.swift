//
//  ListViewNestedMountUIKitTests.swift
//  ListViewKit
//
//  A row's `configure` runs in the middle of mounting it: its frame is set,
//  but the list does not count it as mounted yet. On UIKit a
//  `layoutIfNeeded()` on the list, or on a view containing it, from there runs
//  a whole layout pass inside the mount, even when the mount is itself inside
//  a pass. That pass can move every row and can mount the same row a second
//  time. Found in FlowDown: switching a reply's version at the end of a
//  conversation tripped the "mounted rows do not overlap" assertion at the end
//  of `layoutContent`.
//
//  Needs `xcodebuild test -scheme ListViewKit-Package -destination 'platform=iOS Simulator,…'`.
//

#if canImport(UIKit)
import Testing
import UIKit
@testable import ListViewKit

private struct NestedItem: Identifiable, Hashable {
    let id: Int
}

/// Row heights the test changes under the list, and one action to run from
/// inside a row's `configure`, the way a row that lays itself out there does.
@MainActor
private final class NestedProbe {
    typealias Action = (ListView<NestedItem>, ListRowView) -> Void

    var heights: [Int: CGFloat] = [:]
    weak var listView: ListView<NestedItem>?
    private var armed: (id: Int, action: Action)?
    private(set) var fired = false
    /// Whether a layout pass of the list ran inside the action.
    private(set) var laidOutInside = false

    func height(of id: Int) -> CGFloat {
        heights[id] ?? 100
    }

    /// Runs `action` once, from inside the next `configure` of the row for `id`.
    func whenConfiguring(_ id: Int, _ action: @escaping Action) {
        armed = (id, action)
    }

    func configure(_ row: ListRowView, with item: NestedItem) {
        guard let armed, armed.id == item.id, let listView else { return }
        self.armed = nil
        let depth = listView.layoutContentDepth
        listView.deepestLayoutContentDepth = depth
        armed.action(listView, row)
        fired = true
        laidOutInside = listView.deepestLayoutContentDepth > depth
    }
}

@Suite(.serialized)
@MainActor
struct ListViewNestedMountUIKitTests {
    private static let size = CGSize(width: 200, height: 400)

    /// The list inside a plain container, as a screen's view holds it, in a
    /// real window where there can be one.
    private struct Host {
        let container: UIView
        let window: UIWindow?
    }

    private func makeListView(
        probe: NestedProbe,
        ids: [Int] = Array(0 ..< 10)
    ) -> (ListView<NestedItem>, Host) {
        let frame = CGRect(origin: .zero, size: Self.size)
        let listView = ListView<NestedItem>(frame: frame)
        listView.contentInsetAdjustmentBehavior = .never
        listView.estimatedRowHeight = 44
        listView.preparationRange = .none
        let container = UIView(frame: frame)
        container.addSubview(listView)
        let host = Host(container: container, window: attachToWindow(container))
        probe.listView = listView
        listView.rows {
            ListRow(ListRowView.self)
                .height { item, _ in probe.height(of: item.id) }
                .configure { row, item, _ in probe.configure(row, with: item) }
        }
        listView.apply(ids.map { NestedItem(id: $0) })
        settle(listView)
        return (listView, host)
    }

    private func attachToWindow(_ container: UIView) -> UIWindow? {
        #if targetEnvironment(macCatalyst)
            // A hostless Mac Catalyst test bundle has no NSApplication, so it
            // cannot create a UIWindow. The layout under test does not need one.
            return nil
        #else
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: container.frame)
            window.frame = container.frame
            window.addSubview(container)
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            return window
        #endif
    }

    private func tearDown(_ listView: ListView<NestedItem>, _ host: Host) {
        listView.cancelCurrentScrolling()
        host.container.removeFromSuperview()
        host.window?.isHidden = true
    }

    private func settle(_ listView: ListView<NestedItem>) {
        listView.setNeedsLayout()
        listView.layoutIfNeeded()
        for _ in 0 ..< 200 where listView.rowLayout.hasPendingRows {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        listView.setNeedsLayout()
        listView.layoutIfNeeded()
    }

    /// Moves the viewport and lays out, as one frame of a scroll does.
    private func scroll(_ listView: ListView<NestedItem>, to offsetY: CGFloat) {
        listView.contentOffset.y = offsetY
        listView.layoutIfNeeded()
    }

    private func tick(_ listView: ListView<NestedItem>, at time: TimeInterval) {
        listView.handleScrollingAnimation(.init(timestamp: time, targetTimestamp: time + 1.0 / 120.0))
        listView.layoutIfNeeded()
    }

    /// What has to hold after every layout pass, nested or not: each mounted
    /// row sits where the layout says, no two overlap, and every row view the
    /// list still marks as mounted is one it counts.
    private func violations(in listView: ListView<NestedItem>) -> [String] {
        var found: [String] = []
        var placed: [(id: Int, frame: CGRect)] = []
        for (id, entry) in listView.visibleRows {
            let expected = listView.rectForRow(with: id)
            if entry.view.placedFrame != expected {
                found.append("row \(id) is placed at \(entry.view.placedFrame), the layout says \(expected)")
            }
            if entry.view.superview !== listView { found.append("row \(id) is mounted but not in the list") }
            placed.append((id, entry.view.placedFrame))
        }
        placed.sort { $0.frame.minY < $1.frame.minY }
        for (above, below) in zip(placed, placed.dropFirst()) where below.frame.minY < above.frame.maxY {
            found.append("row \(below.id) at \(below.frame) overlaps row \(above.id) at \(above.frame)")
        }
        let marked = listView.subviews.compactMap { $0 as? ListRowView }.filter(\.isMountedInList)
        if marked.count != listView.visibleRows.count {
            found.append("\(marked.count) row views in the list are marked mounted, \(listView.visibleRows.count) rows are")
        }
        return found
    }

    private func expectConsistent(
        _ listView: ListView<NestedItem>,
        _ moment: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let found = violations(in: listView)
        #expect(found.isEmpty, "\(moment): \(found.joined(separator: "; "))", sourceLocation: sourceLocation)
    }

    /// Lays out frame by frame until the scroll in flight lands, checking
    /// after each; stops at the first frame that breaks.
    private func runScroll(_ listView: ListView<NestedItem>, sourceLocation: SourceLocation = #_sourceLocation) {
        for frame in 0 ..< 240 {
            tick(listView, at: 1_000 + Double(frame) / 120)
            let found = violations(in: listView)
            guard found.isEmpty else {
                Issue.record("frame \(frame): \(found.joined(separator: "; "))", sourceLocation: sourceLocation)
                return
            }
        }
    }

    // MARK: - A pass nested in a mount by scrolling

    /// The recipe: at the end of the list, a row entering the viewport lays
    /// the list out from its `configure` after a row above it grew. The pass
    /// inside moves every mounted row but the one being mounted; the pass
    /// outside had already decided its rows needed no re-placing.
    @Test
    func aRowAboveGrowingWhileARowMountsLeavesNoStaleFrame() {
        let probe = NestedProbe()
        let (listView, host) = makeListView(probe: probe)
        defer { tearDown(listView, host) }
        scroll(listView, to: 500)
        #expect(listView.rowView(for: 9) == nil)
        expectConsistent(listView, "one row short of the end")

        probe.whenConfiguring(9) { listView, _ in
            probe.heights[7] = 400
            listView.invalidateLayout(forRowWith: 7)
            listView.layoutIfNeeded()
        }
        scroll(listView, to: 600)

        #expect(probe.fired)
        #expect(probe.laidOutInside, "the premise: UIKit lays the list out again from inside its own pass")
        expectConsistent(listView, "after the row mounted")
        settle(listView)
        expectConsistent(listView, "after another pass")
    }

    /// The same, with the row above shrinking: nothing overlaps, so the
    /// assertion stays quiet, but the pass inside mounts the row as well and
    /// the outer mount then takes its place — leaving the inner row's view in
    /// the list, marked mounted, with nothing to ever recycle it.
    @Test
    func aRowAboveShrinkingWhileARowMountsLeavesNoOrphanedView() {
        let probe = NestedProbe()
        let (listView, host) = makeListView(probe: probe)
        defer { tearDown(listView, host) }
        scroll(listView, to: 500)

        probe.whenConfiguring(9) { listView, _ in
            probe.heights[7] = 50
            listView.invalidateLayout(forRowWith: 7)
            listView.layoutIfNeeded()
        }
        scroll(listView, to: 600)

        #expect(probe.fired)
        #expect(probe.laidOutInside)
        expectConsistent(listView, "after the row mounted")
        settle(listView)
        expectConsistent(listView, "after another pass")
    }

    /// The call does not have to be on the list: `layoutIfNeeded()` on a view
    /// that contains it, as a host laying itself out does, lays it out too.
    @Test
    func aContainerLaidOutWhileARowMountsLeavesNoOrphanedView() {
        let probe = NestedProbe()
        let (listView, host) = makeListView(probe: probe)
        defer { tearDown(listView, host) }
        scroll(listView, to: 500)

        probe.whenConfiguring(9) { listView, _ in
            probe.heights[7] = 50
            listView.invalidateLayout(forRowWith: 7)
            listView.superview?.layoutIfNeeded()
        }
        scroll(listView, to: 600)

        #expect(probe.fired)
        #expect(probe.laidOutInside, "the premise: laying out the container lays out the list in it")
        expectConsistent(listView, "after the row mounted")
        settle(listView)
        expectConsistent(listView, "after another pass")
    }

    /// `configure` can move the geometry without laying the list out, too:
    /// `scrollToBottom(animated: false)` measures the rows it lands on. The
    /// rows mounted before it in the same pass are then all off by the same
    /// amount, so they have to be placed again with the one being mounted.
    @Test
    func measuringFromConfigureWithoutALayoutPassLeavesNoStaleFrame() {
        let probe = NestedProbe()
        let (listView, host) = makeListView(probe: probe)
        defer { tearDown(listView, host) }
        scroll(listView, to: 500)

        probe.whenConfiguring(9) { listView, _ in
            probe.heights[7] = 50
            listView.invalidateLayout(forRowWith: 7)
            listView.scrollToBottom(animated: false)
        }
        scroll(listView, to: 600)

        #expect(probe.fired)
        #expect(!probe.laidOutInside)
        listView.layoutIfNeeded()
        expectConsistent(listView, "after the row mounted")
        settle(listView)
        expectConsistent(listView, "after another pass")
    }

    // MARK: - A pass nested in a mount by an update

    /// The last row taken out and put back, both animated, at the end of the
    /// list: putting it back mounts it from inside `apply`, and its
    /// `configure` lays the list out after a row above it changed height.
    @Test
    func aRowPutBackAtTheEndWhileTheListLaysOutLeavesNoOrphanedView() {
        let probe = NestedProbe()
        let (listView, host) = makeListView(probe: probe)
        defer { tearDown(listView, host) }
        scroll(listView, to: 600)

        listView.apply((0 ..< 9).map { NestedItem(id: $0) }, animated: true)
        listView.layoutIfNeeded()
        expectConsistent(listView, "after the last row left")

        probe.whenConfiguring(9) { listView, _ in
            probe.heights[7] = 50
            listView.invalidateLayout(forRowWith: 7)
            listView.layoutIfNeeded()
        }
        listView.apply((0 ..< 10).map { NestedItem(id: $0) }, animated: true)

        #expect(probe.fired)
        #expect(probe.laidOutInside)
        listView.layoutIfNeeded()
        expectConsistent(listView, "after the last row came back")
        runScroll(listView)
        settle(listView)
        expectConsistent(listView, "once settled")
    }

    /// FlowDown's "Use This Version", A to B: the tall reply A at the end of
    /// the list is replaced by reply B and the rows after it, whose measured
    /// heights were dropped when they were last removed. The list is at the
    /// end, the apply is animated, the host scrolls to the end again and lays
    /// out inside its own animation as a sheet goes away. B learns its real
    /// height while it is configured and lays the list out.
    @Test
    func switchingTheLastReplyAtTheEndWhileTheNewReplyLaysOutLeavesNoOrphanedView() {
        let probe = NestedProbe()
        switchTheLastReplyAtTheEnd(probe: probe) {
            probe.whenConfiguring(20) { listView, _ in
                probe.heights[20] = 900
                listView.invalidateLayout(forRowWith: 20)
                listView.layoutIfNeeded()
            }
        }
        #expect(probe.fired)
        #expect(probe.laidOutInside)
    }

    /// The same switch with nothing laying the list out from `configure`.
    @Test
    func switchingTheLastReplyAtTheEndKeepsTheRowsConsistent() {
        switchTheLastReplyAtTheEnd(probe: NestedProbe()) {}
    }

    private func switchTheLastReplyAtTheEnd(
        probe: NestedProbe,
        sourceLocation: SourceLocation = #_sourceLocation,
        beforeSwitching arm: () -> Void
    ) {
        let history = Array(0 ..< 9), replyA = 9, versionB = [20, 21, 22]
        probe.heights = [replyA: 600, 20: 500, 21: 100, 22: 300]
        let (listView, host) = makeListView(probe: probe, ids: history + versionB)
        defer { tearDown(listView, host) }
        // On A, which drops the heights measured for B's rows.
        listView.apply((history + [replyA]).map { NestedItem(id: $0) })
        settle(listView)
        listView.setContentOffset(listView.maximumContentOffset, animated: false)
        listView.layoutIfNeeded()
        expectConsistent(listView, "at the end of A", sourceLocation: sourceLocation)

        arm()
        listView.apply((history + versionB).map { NestedItem(id: $0) }, animated: true)
        listView.scroll(to: listView.maximumContentOffset)
        UIView.animate(withDuration: 0.35) { listView.layoutIfNeeded() }
        expectConsistent(listView, "right after the switch", sourceLocation: sourceLocation)

        runScroll(listView, sourceLocation: sourceLocation)
        settle(listView)
        expectConsistent(listView, "once settled", sourceLocation: sourceLocation)
    }

    // MARK: - A pass nested in a mount by preparation

    /// A row made ready below the viewport lays the list out from its
    /// `configure` after a visible row above it shrank. The pass inside does
    /// not mount it — it is outside the viewport — and moves every row but
    /// it, and nothing re-places a row the list believes is up to date.
    @Test
    func aPreparedRowMountedAcrossALayoutPassLeavesNoStaleFrame() {
        let probe = NestedProbe()
        let (listView, host) = makeListView(probe: probe, ids: Array(0 ..< 20))
        defer { tearDown(listView, host) }

        probe.whenConfiguring(5) { listView, _ in
            probe.heights[1] = 50
            listView.invalidateLayout(forRowWith: 1)
            listView.layoutIfNeeded()
        }
        listView.preparationBudget.travelling = 0
        listView.preparationRange = .points(200)
        listView.layoutIfNeeded()
        for _ in 0 ..< 100 {
            // Standing still, so each pass may do as much as it has time for.
            listView.lastPreparationTravelAt = 0
            listView.schedulePreparation()
            guard listView.isPreparationScheduled else { break }
            listView.prepareRows()
            listView.layoutIfNeeded()
        }

        #expect(probe.fired)
        #expect(probe.laidOutInside)
        #expect(listView.rowView(for: 5) != nil, "the premise: row 5 was mounted by preparation")
        expectConsistent(listView, "after preparation")
        scroll(listView, to: 200)
        expectConsistent(listView, "with the prepared row on screen")
    }
}
#endif

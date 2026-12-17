//
//  ListViewRemovalReentryUIKitTests.swift
//  ListViewKit
//
//  Taking a recycled row view out of the list can lay the list out before
//  `removeFromSuperview()` returns: in FlowDown, removing the reply that a
//  version switch replaced hid the keyboard, and a sheet on its way out laid
//  itself out, and the list with it, from the "keyboard will hide"
//  notification. `apply` takes its removed rows out before it replaces
//  `items`, so that pass still found the removed row in the content and
//  mounted it again on the very view being taken out (the pool, or a subclass
//  that keeps one view per item, hands it straight back). Once the removal
//  finished, the list counted a row whose item was gone and whose view was no
//  longer in it. With the content shrunk and the offset past the new end,
//  nothing dropped it, and the next pass tripped the overlap assertion in
//  `layoutContent`.
//
//  A row view here stands in for UIKit: when armed, it lays the list out from
//  `willMove(toSuperview: nil)`, while it is still a subview of the list.
//
//  Needs `xcodebuild test -scheme ListViewKit-Package -destination 'platform=iOS Simulator,…'`.
//

#if canImport(UIKit)
import Testing
import UIKit
@testable import ListViewKit

private struct LeavingItem: Identifiable, Hashable {
    let id: Int
    var kind = 0
}

/// Row heights the test sets, and one action to run from inside a row view's
/// removal from the list.
@MainActor
private final class LeavingProbe {
    typealias Action = (ListView<LeavingItem>) -> Void

    var heights: [Int: CGFloat] = [:]
    weak var listView: ListView<LeavingItem>?
    private var armed: (id: Int?, action: Action)?
    private(set) var fired = false
    /// Whether a layout pass of the list ran inside the action.
    private(set) var laidOutInside = false

    func height(of id: Int) -> CGFloat {
        heights[id] ?? 100
    }

    /// Runs `action` once, as the row view last configured for `id` (any row
    /// view when `id` is nil) starts leaving the list.
    func whenLeaving(_ id: Int?, _ action: @escaping Action) {
        armed = (id, action)
    }

    func rowWillLeave(_ row: LeavingRowView) {
        guard let armed, armed.id == nil || armed.id == row.itemID,
              let listView, row.superview === listView
        else { return }
        self.armed = nil
        let depth = listView.layoutContentDepth
        listView.deepestLayoutContentDepth = depth
        armed.action(listView)
        fired = true
        laidOutInside = listView.deepestLayoutContentDepth > depth
    }
}

private final class LeavingRowView: ListRowView {
    weak var probe: LeavingProbe?
    var itemID: Int?

    override func willMove(toSuperview newSuperview: UIView?) {
        super.willMove(toSuperview: newSuperview)
        if newSuperview == nil { probe?.rowWillLeave(self) }
    }
}

/// Keeps each item's row view when it is recycled and hands that same view
/// back when the item is mounted again, as FlowDown's message list does.
private final class RetainingListView: ListView<LeavingItem> {
    private var retained: [Int: (view: ListRowView, registration: Int)] = [:]
    private var recycling: Int?
    private var mounting: Int?

    override func recycleRow(with identifier: Int) -> ListRowView? {
        recycling = identifier
        defer { recycling = nil }
        return super.recycleRow(with: identifier)
    }

    override func enqueueReusableRowView(_ view: ListRowView, forRegistrationAt registrationIndex: Int) {
        guard let recycling else {
            super.enqueueReusableRowView(view, forRegistrationAt: registrationIndex)
            return
        }
        retained[recycling] = (view, registrationIndex)
    }

    override func mountRowView(at index: Int) {
        mounting = content[index].id
        defer { mounting = nil }
        super.mountRowView(at: index)
    }

    override func dequeueReusableRowView(forRegistrationAt registrationIndex: Int) -> ListRowView? {
        guard let mounting, let row = retained.removeValue(forKey: mounting),
              row.registration == registrationIndex
        else { return nil }
        return row.view
    }

    override func apply(_ newItems: [LeavingItem], animated: Bool = false) {
        super.apply(newItems, animated: animated)
        let ids = Set(newItems.map(\.id))
        retained = retained.filter { ids.contains($0.key) }
    }
}

@Suite(.serialized)
@MainActor
struct ListViewRemovalReentryUIKitTests {
    private static let size = CGSize(width: 200, height: 400)

    private enum Pool {
        /// The library's own reuse pool.
        case pooled
        /// One view kept per item (`RetainingListView`).
        case retained
    }

    /// The list inside a plain container, as a screen's view holds it, in a
    /// real window where there can be one.
    private struct Host {
        let container: UIView
        let window: UIWindow?
    }

    private func makeList(_ pool: Pool, frame: CGRect) -> ListView<LeavingItem> {
        switch pool {
        case .pooled: return ListView<LeavingItem>(frame: frame)
        case .retained: return RetainingListView(frame: frame)
        }
    }

    private func makeListView(
        pool: Pool,
        probe: LeavingProbe,
        ids: [Int],
        estimatedRowHeight: CGFloat = 44
    ) -> (ListView<LeavingItem>, Host) {
        let frame = CGRect(origin: .zero, size: Self.size)
        let listView = makeList(pool, frame: frame)
        listView.contentInsetAdjustmentBehavior = .never
        listView.estimatedRowHeight = estimatedRowHeight
        listView.preparationRange = .none
        let container = UIView(frame: frame)
        container.addSubview(listView)
        let host = Host(container: container, window: attachToWindow(container))
        probe.listView = listView
        listView.rows {
            ListRow(LeavingRowView.self)
                .when { $0.kind == 0 }
                .height { item, _ in probe.height(of: item.id) }
                .configure { row, item, _ in
                    row.probe = probe
                    row.itemID = item.id
                }
            ListRow(LeavingRowView.self)
                .height { item, _ in probe.height(of: item.id) }
                .configure { row, item, _ in
                    row.probe = probe
                    row.itemID = item.id
                }
        }
        listView.apply(ids.map { LeavingItem(id: $0) })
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

    private func tearDown(_ listView: ListView<LeavingItem>, _ host: Host) {
        listView.cancelCurrentScrolling()
        host.container.removeFromSuperview()
        host.window?.isHidden = true
    }

    private func settle(_ listView: ListView<LeavingItem>) {
        listView.setNeedsLayout()
        listView.layoutIfNeeded()
        for _ in 0 ..< 200 where listView.rowLayout.hasPendingRows {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        listView.setNeedsLayout()
        listView.layoutIfNeeded()
    }

    /// Moves the viewport and lays out, as one frame of a scroll does.
    private func scroll(_ listView: ListView<LeavingItem>, to offsetY: CGFloat) {
        listView.contentOffset.y = offsetY
        listView.layoutIfNeeded()
    }

    private func tick(_ listView: ListView<LeavingItem>, at time: TimeInterval) {
        listView.handleScrollingAnimation(.init(timestamp: time, targetTimestamp: time + 1.0 / 120.0))
        listView.layoutIfNeeded()
    }

    /// What has to hold after every layout pass: every row the list counts as
    /// mounted is still in the content, sits where the layout says and is a
    /// subview of the list; no two overlap; and every row view in the list
    /// marked mounted is one the list counts.
    private func violations(in listView: ListView<LeavingItem>) -> [String] {
        var found: [String] = []
        var placed: [(id: Int, frame: CGRect)] = []
        for (id, entry) in listView.visibleRows {
            if listView.index(of: id) == nil {
                found.append("row \(id) is mounted at \(entry.view.placedFrame) but is no longer in the content")
            } else if entry.view.placedFrame != listView.rectForRow(with: id) {
                found.append("row \(id) is placed at \(entry.view.placedFrame), the layout says \(listView.rectForRow(with: id))")
            }
            if entry.view.superview !== listView {
                found.append("row \(id) is mounted but its view is not in the list")
            }
            placed.append((id, entry.view.placedFrame))
        }
        placed.sort { $0.frame.minY < $1.frame.minY }
        for (above, below) in zip(placed, placed.dropFirst()) where below.frame.minY < above.frame.maxY {
            found.append("row \(below.id) at \(below.frame) overlaps row \(above.id) at \(above.frame)")
        }
        let marked = listView.subviews.compactMap { $0 as? ListRowView }.filter(\.isMountedInList)
        if marked.count != listView.visibleRowViews.count {
            found.append("\(marked.count) row views in the list are marked mounted, \(listView.visibleRowViews.count) rows are")
        }
        return found
    }

    private func expectConsistent(
        _ listView: ListView<LeavingItem>,
        _ moment: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let found = violations(in: listView)
        #expect(found.isEmpty, "\(moment): \(found.joined(separator: "; "))", sourceLocation: sourceLocation)
    }

    /// Every row in the viewport is mounted.
    private func expectCovered(
        _ listView: ListView<LeavingItem>,
        _ moment: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let missing = listView.indicesForVisibleRows.filter { index in
            listView.rowView(for: listView.content[index].id) == nil && listView.rectForRow(at: index).height > 0
        }
        #expect(missing.isEmpty, "\(moment): rows at \(missing) are in the viewport but not mounted", sourceLocation: sourceLocation)
    }

    /// Lays out frame by frame until the scroll in flight lands, checking
    /// after each. Records the first frame that breaks and keeps going, as the
    /// app would.
    private func runScroll(_ listView: ListView<LeavingItem>, sourceLocation: SourceLocation = #_sourceLocation) {
        var recorded = false
        for frame in 0 ..< 240 {
            tick(listView, at: 1_000 + Double(frame) / 120)
            let found = violations(in: listView)
            guard !recorded, !found.isEmpty else { continue }
            recorded = true
            Issue.record("frame \(frame), offset \(listView.contentOffset.y): \(found.joined(separator: "; "))", sourceLocation: sourceLocation)
        }
    }

    /// Lets the run loop go on until the rows held for the slide are released,
    /// checking after each slice. Records the first slice that breaks.
    private func waitOutTheSlide(_ listView: ListView<LeavingItem>, sourceLocation: SourceLocation = #_sourceLocation) {
        let end = Date().addingTimeInterval(listRowSlideDuration + 0.2)
        var recorded = false
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            listView.layoutIfNeeded()
            let found = violations(in: listView)
            guard !recorded, !found.isEmpty else { continue }
            recorded = true
            Issue.record("during the slide: \(found.joined(separator: "; "))", sourceLocation: sourceLocation)
        }
    }

    // MARK: - A removed row's view laying the list out as `apply` takes it out

    private static let date = 0, question = 1, replyA = 2, replyB = 3, hint = 4, followUp = 5, followUpReply = 6

    /// FlowDown's "Use This Version", A to B, at the end of a conversation:
    /// reply A is replaced, animated, by reply B and the rows after it. A's
    /// view lays the list out as it leaves.
    private func switchTheReply(
        pool: Pool,
        heightOfA: CGFloat,
        heightOfB: CGFloat,
        estimatedRowHeight: CGFloat = 44,
        offsetEndsPastTheEnd: Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let probe = LeavingProbe()
        probe.heights = [
            Self.date: 40, Self.question: 60, Self.replyA: heightOfA,
            Self.replyB: heightOfB, Self.hint: 40, Self.followUp: 60, Self.followUpReply: 100,
        ]
        let (listView, host) = makeListView(
            pool: pool, probe: probe, ids: [Self.date, Self.question, Self.replyA], estimatedRowHeight: estimatedRowHeight
        )
        defer { tearDown(listView, host) }
        listView.setContentOffset(listView.maximumContentOffset, animated: false)
        listView.layoutIfNeeded()
        #expect(listView.rowView(for: Self.replyA) != nil, sourceLocation: sourceLocation)
        expectConsistent(listView, "at the end of A", sourceLocation: sourceLocation)

        probe.whenLeaving(Self.replyA) { listView in
            listView.setNeedsLayout()
            listView.layoutIfNeeded()
        }
        let versionB = [Self.date, Self.question, Self.replyB, Self.hint, Self.followUp, Self.followUpReply]
        listView.apply(versionB.map { LeavingItem(id: $0) }, animated: true)

        #expect(probe.fired, "the premise: A's view left the list", sourceLocation: sourceLocation)
        #expect(probe.laidOutInside, "the premise: the list was laid out from inside A's removal", sourceLocation: sourceLocation)
        let offset = listView.contentOffset.y, end = listView.maximumContentOffset.y
        #expect(
            (offset > end) == offsetEndsPastTheEnd,
            "the premise: the offset \(offset) against the new end \(end)",
            sourceLocation: sourceLocation
        )
        expectConsistent(listView, "right after the switch", sourceLocation: sourceLocation)

        // The host brings B's top into view, as FlowDown does after a switch.
        listView.scrollToRow(with: Self.replyB, at: .top, animated: true)
        runScroll(listView, sourceLocation: sourceLocation)
        waitOutTheSlide(listView, sourceLocation: sourceLocation)
        settle(listView)
        expectConsistent(listView, "once settled", sourceLocation: sourceLocation)
        expectCovered(listView, "once settled", sourceLocation: sourceLocation)
    }

    /// B is shorter than A: the content shrinks under the offset, which stays
    /// past the new end until the scroll brings it back.
    @Test
    func switchingToAShorterReplyWithRetainedViewsLeavesNoStaleRow() {
        switchTheReply(pool: .retained, heightOfA: 1600, heightOfB: 300, offsetEndsPastTheEnd: true)
    }

    @Test
    func switchingToAShorterReplyWithPooledViewsLeavesNoStaleRow() {
        switchTheReply(pool: .pooled, heightOfA: 1600, heightOfB: 300, offsetEndsPastTheEnd: true)
    }

    /// B is taller than A: the offset stays in range (the rows coming in are
    /// estimated tall enough to keep the content under it), so the next pass
    /// drops a stale row before anything can see it overlap. The apply itself
    /// must not leave one either.
    @Test
    func switchingToATallerReplyWithRetainedViewsLeavesNoStaleRow() {
        switchTheReply(pool: .retained, heightOfA: 600, heightOfB: 1600, estimatedRowHeight: 400, offsetEndsPastTheEnd: false)
    }

    @Test
    func switchingToATallerReplyWithPooledViewsLeavesNoStaleRow() {
        switchTheReply(pool: .pooled, heightOfA: 600, heightOfB: 1600, estimatedRowHeight: 400, offsetEndsPastTheEnd: false)
    }

    // MARK: - A recycled row's view laying the list out as it is taken out elsewhere

    /// A jump to the end recycles the rows at the top, and the pass takes
    /// their views out when it is done. The first one lays the list out as it
    /// leaves, after the viewport went back to the top: the pass inside mounts
    /// the rows there from the pool, the leaving view among them.
    @Test
    func aRowViewLeavingAfterAJumpLeavesNoDetachedRow() {
        let probe = LeavingProbe()
        probe.heights = [10: 1000]
        let (listView, host) = makeListView(pool: .pooled, probe: probe, ids: Array(0 ... 10))
        defer { tearDown(listView, host) }
        expectConsistent(listView, "at the top")

        probe.whenLeaving(nil) { listView in
            listView.contentOffset.y = 0
            listView.setNeedsLayout()
            listView.layoutIfNeeded()
        }
        scroll(listView, to: 1600)

        #expect(probe.fired, "the premise: a recycled row view left the list")
        #expect(probe.laidOutInside, "the premise: the list was laid out from inside its removal")
        expectConsistent(listView, "after the jump")
        listView.layoutIfNeeded()
        expectConsistent(listView, "after the next pass")
        expectCovered(listView, "after the next pass")
        settle(listView)
        expectConsistent(listView, "once settled")
    }

    /// A row whose item changes to another row type is recycled and taken
    /// out at once. When the list grows as it leaves, as it does when a
    /// keyboard goes away, the pass inside mounts the rows coming into view
    /// from the pool, and the first of them gets the leaving view.
    @Test
    func aRowChangingTypeAsTheListGrowsLeavesNoDetachedRow() {
        let probe = LeavingProbe()
        let ids = Array(0 ..< 20)
        let (listView, host) = makeListView(pool: .pooled, probe: probe, ids: ids)
        defer { tearDown(listView, host) }
        #expect(listView.rowView(for: 2) != nil)

        probe.whenLeaving(2) { listView in
            listView.frame.size.height = 800
            listView.layoutIfNeeded()
        }
        listView.apply(ids.map { LeavingItem(id: $0, kind: $0 == 2 ? 1 : 0) })

        #expect(probe.fired, "the premise: row 2's view left the list")
        #expect(probe.laidOutInside, "the premise: the list was laid out from inside its removal")
        expectConsistent(listView, "right after the change")
        expectCovered(listView, "right after the change")
        settle(listView)
        expectConsistent(listView, "once settled")
    }
}
#endif

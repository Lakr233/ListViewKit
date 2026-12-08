//
//  ListViewVisibleContentPositionTests.swift
//  ListViewKit
//

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
import Testing
@testable import ListViewKit

private struct PositionItem: Identifiable, Hashable {
    let id: Int
    var revision: Int = 0
}

/// What the reader sees across an apply that inserts or removes rows above
/// them, with ``ListView/maintainsVisibleContentPosition`` on.
@Suite(.serialized)
@MainActor
struct ListViewVisibleContentPositionTests {
    /// Never the list's estimate, so a row still at its estimate stands at
    /// another height than it will once measured.
    private static func height(of item: PositionItem) -> CGFloat {
        60 + CGFloat(item.id % 3) * 20
    }

    private func makeListView(
        count: Int = 60,
        viewportHeight: CGFloat = 300,
        maintainsPosition: Bool = true,
        heightProvider: (@MainActor (PositionItem, ListRowContext) -> CGFloat)? = nil
    ) -> ListView<PositionItem> {
        let listView = ListView<PositionItem>(frame: CGRect(x: 0, y: 0, width: 200, height: viewportHeight))
        #if canImport(UIKit)
            listView.contentInsetAdjustmentBehavior = .never
        #endif
        // Pinned so a host with Reduce Motion on, as CI runners are, still animates.
        listView.reducedMotionOverride = false
        listView.estimatedRowHeight = 44
        listView.maintainsVisibleContentPosition = maintainsPosition
        let measure = heightProvider ?? { item, _ in Self.height(of: item) }
        listView.rows {
            ListRow(ListRowView.self)
                .height(measure)
                .configure { _, _, _ in }
        }
        listView.apply((0 ..< count).map { PositionItem(id: $0) })
        drain(listView)
        return listView
    }

    private func layout(_ listView: ListView<PositionItem>) {
        #if canImport(UIKit)
            listView.setNeedsLayout()
            listView.layoutIfNeeded()
        #elseif canImport(AppKit)
            listView.needsLayout = true
            listView.layoutSubtreeIfNeeded()
        #endif
    }

    private func drain(_ listView: ListView<PositionItem>) {
        layout(listView)
        for _ in 0 ..< 200 where listView.rowLayout.hasPendingRows {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        layout(listView)
    }

    private func scroll(_ listView: ListView<PositionItem>, to offsetY: CGFloat) {
        listView.contentOffset.y = offsetY
        layout(listView)
    }

    /// Where each row on screen stands, measured from the viewport's top, by
    /// the layout and by the row view placed for it.
    private func screenPositions(_ listView: ListView<PositionItem>) -> [Int: (layout: CGFloat, placed: CGFloat?)] {
        var positions: [Int: (layout: CGFloat, placed: CGFloat?)] = [:]
        for index in listView.indicesForVisibleRows {
            let identifier = listView.content[index].id
            positions[identifier] = (
                listView.rectForRow(at: index).minY - listView.contentOffset.y,
                listView.rowView(for: identifier).map { $0.placedFrame.minY - listView.contentOffset.y }
            )
        }
        return positions
    }

    private func expectUnmoved(
        _ before: [Int: (layout: CGFloat, placed: CGFloat?)],
        in listView: ListView<PositionItem>,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        for (identifier, position) in before {
            guard let index = listView.index(of: identifier) else { continue }
            let layoutY = listView.rectForRow(at: index).minY - listView.contentOffset.y
            #expect(abs(layoutY - position.layout) < 0.001, sourceLocation: sourceLocation)
            guard let placedBefore = position.placed,
                  let view = listView.rowView(for: identifier)
            else { continue }
            let placedY = view.placedFrame.minY - listView.contentOffset.y
            #expect(abs(placedY - placedBefore) < 0.001, sourceLocation: sourceLocation)
        }
    }

    private func slideAnimationKeys(of view: ListRowView) -> [String] {
        #if canImport(UIKit)
            let keys = view.layer.animationKeys() ?? []
        #else
            let keys = view.layer?.animationKeys() ?? []
        #endif
        return keys.filter { $0.hasPrefix("position") || $0.hasPrefix("bounds") || $0.hasPrefix("listRowSlide") }
    }

    @Test
    func aPrependPushesTheRowsOnScreenDownByDefault() {
        let listView = makeListView(maintainsPosition: false)
        scroll(listView, to: 1000)
        let first = listView.content[listView.indicesForVisibleRows[0]].id
        let screenY = listView.rectForRow(with: first).minY - listView.contentOffset.y

        listView.apply((1000 ..< 1005).map { PositionItem(id: $0) } + listView.content)

        #expect(listView.rectForRow(with: first).minY - listView.contentOffset.y > screenY)
    }

    /// The page goes in at its estimate and is measured as it is needed.
    /// Neither step moves anything the reader sees.
    @Test
    func anUnanimatedPrependLeavesTheRowsOnScreenWhereTheyWere() {
        let listView = makeListView()
        scroll(listView, to: 1000)
        let before = screenPositions(listView)
        let offsetBefore = listView.contentOffset.y

        let page = (1000 ..< 1020).map { PositionItem(id: $0) }
        listView.apply(page + listView.content)

        #expect(listView.rowLayout.pendingRowCount > 0)
        #expect(listView.contentOffset.y > offsetBefore)
        expectUnmoved(before, in: listView)

        drain(listView)
        #expect(!listView.rowLayout.hasPendingRows)
        let expectedHeight = listView.content.reduce(0) { $0 + Self.height(of: $1) }
        #expect(listView.contentSize.height == expectedHeight)
        expectUnmoved(before, in: listView)
    }

    /// Nothing on screen slides, and the offset is not scrolled there.
    @Test
    func anAnimatedPrependMovesNothingOnScreen() {
        let listView = makeListView()
        scroll(listView, to: 1000)
        let before = screenPositions(listView)

        listView.apply((1000 ..< 1020).map { PositionItem(id: $0) } + listView.content, animated: true)

        expectUnmoved(before, in: listView)
        #expect(listView.scrollingDisplayLink == nil)
        #expect(listView.heldRows.isEmpty)
        drain(listView)
        expectUnmoved(before, in: listView)
    }

    /// At the very top too: the new rows go above the edge rather than push
    /// the first rows down.
    @Test
    func aPrependAtTheTopKeepsTheTopRowsInPlace() {
        let listView = makeListView()
        #expect(listView.contentOffset.y == listView.minimumContentOffset.y)
        let before = screenPositions(listView)

        listView.apply((1000 ..< 1010).map { PositionItem(id: $0) } + listView.content)
        drain(listView)

        #expect(listView.contentOffset.y > listView.minimumContentOffset.y)
        expectUnmoved(before, in: listView)
    }

    /// The viewport starts above the first row — an inset at the top, as a
    /// navigation bar or a refresh control leaves on UIKit. The new rows land
    /// in that space, in the viewport above the held rows, and are measured
    /// there taller than their estimates. That growth goes above the held
    /// rows: taken for growth on screen, it pushed them down until the new
    /// rows filled the screen.
    @Test
    func aPrependIntoTheSpaceAboveTheFirstRowKeepsTheRowsOnScreen() {
        let listView = makeListView()
        listView.topInset = 100
        layout(listView)
        #expect(listView.contentOffset.y == listView.minimumContentOffset.y)
        #expect(listView.viewportRect.minY < 0)
        let before = screenPositions(listView)

        listView.apply((1000 ..< 1020).map { PositionItem(id: $0) } + listView.content)

        expectUnmoved(before, in: listView)
        drain(listView)
        expectUnmoved(before, in: listView)
    }

    /// The same space left by scroll-view content insets (navigation bar or
    /// refresh control) keeps the rows on screen stationary as well.
    @Test
    func aPrependWithScrollViewTopContentInsetKeepsTheRowsOnScreen() {
        let listView = makeListView()
        #if canImport(UIKit)
            listView.contentInset = UIEdgeInsets(top: 100, left: 0, bottom: 0, right: 0)
            listView.contentOffset.y = listView.minimumContentOffset.y
        #elseif canImport(AppKit)
            listView.contentInsets = NSEdgeInsets(top: 100, left: 0, bottom: 0, right: 0)
            listView.contentOffset.y = listView.minimumContentOffset.y
        #endif
        layout(listView)
        #expect(listView.viewportRect.minY == -100)
        let before = screenPositions(listView)

        listView.apply((1000 ..< 1020).map { PositionItem(id: $0) } + listView.content, animated: true)

        expectUnmoved(before, in: listView)
        drain(listView)
        expectUnmoved(before, in: listView)
    }

    /// Measuring upwards from the held row stops as soon as the gap above it
    /// is covered: a tall neighbour pushes the rows above it out of the
    /// mounted area, so they stay unmeasured instead of paying for a
    /// `willMount` measurement they will not use.
    @Test
    func aPrependIntoTopInsetMeasuresOnlyRowsNeededToCoverTheGap() {
        var measuredNewIDs: [Int] = []
        let listView = makeListView(count: 20) { item, _ in
            if item.id >= 1000 {
                measuredNewIDs.append(item.id)
                return 200
            }
            return 60
        }
        listView.estimatedRowHeight = 10
        listView.topInset = 100
        layout(listView)
        let before = screenPositions(listView)

        listView.apply((1000 ..< 1020).map { PositionItem(id: $0) } + listView.content)

        // Row 1019 (200pt) alone covers the 100pt topInset gap above row 0.
        #expect(measuredNewIDs == [1019])
        expectUnmoved(before, in: listView)
        drain(listView)
        expectUnmoved(before, in: listView)
    }

    @Test
    func aRemovalAboveTheViewportLeavesTheRowsOnScreenWhereTheyWere() {
        let listView = makeListView()
        scroll(listView, to: 1000)
        let before = screenPositions(listView)

        listView.apply(Array(listView.content.dropFirst(5)), animated: true)

        expectUnmoved(before, in: listView)
        drain(listView)
        expectUnmoved(before, in: listView)
    }

    /// Inserting rows below the first visible row — expanding a fold or tool
    /// group on screen — must hold the top visible row in place rather than
    /// letting the shifted majority below it scroll it off the top.
    @Test
    func insertingRowsInsideTheViewportKeepsTheTopVisibleRowInPlace() {
        let listView = makeListView()
        scroll(listView, to: 960)
        let firstIndex = listView.indicesForVisibleRows[0]
        let firstID = listView.content[firstIndex].id
        let firstBefore = screenPositions(listView)[firstID]!
        let offsetBefore = listView.contentOffset.y

        var expanded = listView.content
        expanded.insert(contentsOf: (2000 ..< 2004).map { PositionItem(id: $0) }, at: firstIndex + 1)
        listView.apply(expanded, animated: true)

        #expect(listView.contentOffset.y == offsetBefore)
        expectUnmoved([firstID: firstBefore], in: listView)
        drain(listView)
        expectUnmoved([firstID: firstBefore], in: listView)
    }

    /// Same at the very top of the list: expanding the first row keeps it at
    /// the top instead of scrolling it off screen.
    @Test
    func insertingRowsBelowTheFirstRowAtTheTopDoesNotScrollItOffScreen() {
        let listView = makeListView()
        #expect(listView.contentOffset.y == listView.minimumContentOffset.y)
        let firstBefore = screenPositions(listView)[0]!

        var expanded = listView.content
        expanded.insert(contentsOf: (2000 ..< 2004).map { PositionItem(id: $0) }, at: 1)
        listView.apply(expanded, animated: true)

        #expect(listView.contentOffset.y == listView.minimumContentOffset.y)
        expectUnmoved([0: firstBefore], in: listView)
    }

    /// Collapsing rows below the first visible row pulls the rows below up
    /// under it instead of shifting the offset up and dropping off-screen rows
    /// down into view.
    @Test
    func removingRowsBelowTheTopVisibleRowKeepsItInPlace() {
        let listView = makeListView()
        scroll(listView, to: 960)
        let firstIndex = listView.indicesForVisibleRows[0]
        let firstID = listView.content[firstIndex].id
        let firstBefore = screenPositions(listView)[firstID]!
        let offsetBefore = listView.contentOffset.y

        var collapsed = listView.content
        collapsed.removeSubrange((firstIndex + 1) ..< (firstIndex + 3))
        listView.apply(collapsed, animated: true)

        #expect(listView.contentOffset.y == offsetBefore)
        expectUnmoved([firstID: firstBefore], in: listView)
    }

    /// Prepending above the viewport and expanding the top visible row in the
    /// same apply absorbs the prepend while unfolding below the top row.
    @Test
    func prependingAboveAndExpandingBelowHoldsTheTopVisibleRow() {
        let listView = makeListView()
        scroll(listView, to: 960)
        let firstIndex = listView.indicesForVisibleRows[0]
        let firstID = listView.content[firstIndex].id
        let firstBefore = screenPositions(listView)[firstID]!

        var next = listView.content
        next.insert(contentsOf: (2000 ..< 2003).map { PositionItem(id: $0) }, at: firstIndex + 1)
        next.insert(contentsOf: (1000 ..< 1015).map { PositionItem(id: $0) }, at: 0)
        listView.apply(next, animated: true)

        expectUnmoved([firstID: firstBefore], in: listView)
        drain(listView)
        expectUnmoved([firstID: firstBefore], in: listView)
    }

    /// The first row on screen moving to the end must not take the viewport
    /// with it: the rest of the rows on screen agree on where they went.
    @Test
    func aRowMovedAwayDoesNotDragTheViewportAfterIt() {
        let listView = makeListView()
        scroll(listView, to: 1000)
        let first = listView.content[listView.indicesForVisibleRows[0]]
        var before = screenPositions(listView)
        before[first.id] = nil

        var reordered = listView.content
        reordered.removeAll { $0.id == first.id }
        reordered.append(first)
        listView.apply(reordered)
        drain(listView)

        expectUnmoved(before, in: listView)
    }

    /// Moving the first visible row to the top of the list must not drag the
    /// viewport back to the top either.
    @Test
    func aRowMovedToTheTopDoesNotDragTheViewportAfterIt() {
        let listView = makeListView()
        scroll(listView, to: 1000)
        let first = listView.content[listView.indicesForVisibleRows[0]]
        var before = screenPositions(listView)
        before[first.id] = nil

        var reordered = listView.content
        reordered.removeAll { $0.id == first.id }
        reordered.insert(first, at: 0)
        listView.apply(reordered)
        drain(listView)

        expectUnmoved(before, in: listView)
    }

    /// Even when only two rows fit on screen (a majority tie) or a single tall
    /// row fills the viewport, moving the first row away does not follow it.
    @Test
    func aRowMovedAwayWithOneOrTwoVisibleRowsDoesNotDragTheViewport() {
        // Two visible rows (60 + 80 = 140pt in a 120pt viewport).
        let twoRowList = makeListView(count: 30, viewportHeight: 120)
        scroll(twoRowList, to: 960)
        #expect(twoRowList.indicesForVisibleRows.count == 2)
        let firstTwo = twoRowList.content[twoRowList.indicesForVisibleRows[0]]
        let secondTwo = twoRowList.content[twoRowList.indicesForVisibleRows[1]]
        let secondBefore = screenPositions(twoRowList)[secondTwo.id]!

        var reorderedTwo = twoRowList.content
        reorderedTwo.removeAll { $0.id == firstTwo.id }
        reorderedTwo.append(firstTwo)
        twoRowList.apply(reorderedTwo)
        drain(twoRowList)

        expectUnmoved([secondTwo.id: secondBefore], in: twoRowList)

        // One tall row filling the entire 300pt viewport.
        let oneRowList = makeListView(count: 20, viewportHeight: 300) { _, _ in 400 }
        scroll(oneRowList, to: 2000)
        #expect(oneRowList.indicesForVisibleRows.count == 1)
        let sole = oneRowList.content[oneRowList.indicesForVisibleRows[0]]
        let offsetBefore = oneRowList.contentOffset.y

        var reorderedOne = oneRowList.content
        reorderedOne.removeAll { $0.id == sole.id }
        reorderedOne.append(sole)
        oneRowList.apply(reorderedOne)
        drain(oneRowList)

        #expect(oneRowList.contentOffset.y == offsetBefore)
    }

    /// Moving a contiguous block at the top of the viewport to the end leaves
    /// the remaining visible rows stationary.
    @Test
    func aBlockMovedToTheEndDoesNotDragTheViewport() {
        let listView = makeListView()
        scroll(listView, to: 960)
        let visible = listView.indicesForVisibleRows
        let movedBlock = [listView.content[visible[0]], listView.content[visible[1]]]
        let movedIDs = Set(movedBlock.map(\.id))
        var before = screenPositions(listView)
        for id in movedIDs { before[id] = nil }

        var reordered = listView.content.filter { !movedIDs.contains($0.id) }
        reordered.append(contentsOf: movedBlock)
        listView.apply(reordered)
        drain(listView)

        expectUnmoved(before, in: listView)
    }

    /// A short list has no scrollable room past `maximumContentOffset`: an
    /// animated prepend must not overshoot past the end, leave the new rows
    /// unmounted, or launch a spring scroll back to zero.
    @Test
    func anAnimatedPrependOnAShortListDoesNotOvershootOrLaunchAScroll() {
        let listView = makeListView(count: 2, viewportHeight: 400)
        #expect(listView.contentSize.height == 140)
        #expect(listView.maximumContentOffset.y == 0)

        listView.apply((1000 ..< 1002).map { PositionItem(id: $0) } + listView.content, animated: true)

        #expect(listView.contentOffset.y == 0)
        #expect(listView.scrollingDisplayLink == nil)
        #expect(listView.rowView(for: 1000) != nil)
        #expect(listView.rowView(for: 1001) != nil)
        drain(listView)
        #expect(listView.contentOffset.y == 0)
        #expect(listView.contentSize.height == 320)
    }

    /// Prepending enough rows onto a short list to exceed the viewport pins
    /// the offset to the new end cleanly, with every visible row measured and
    /// no overshoot scroll.
    @Test
    func aLargePrependOnAShortListPinsToTheEndWithoutOvershoot() {
        let listView = makeListView(count: 2, viewportHeight: 300)
        #expect(listView.contentSize.height == 140)

        listView.apply((1000 ..< 1010).map { PositionItem(id: $0) } + listView.content, animated: true)

        #expect(listView.contentOffset.y <= listView.maximumContentOffset.y)
        #expect(listView.contentOffset.y == listView.maximumContentOffset.y)
        #expect(listView.scrollingDisplayLink == nil)
        #expect(!listView.rowLayout.hasPendingRows(intersecting: listView.mountRect))
        let beforeDrain = screenPositions(listView)
        drain(listView)
        expectUnmoved(beforeDrain, in: listView)
    }

    /// Removing more height above the viewport than the current offset has
    /// clamps cleanly to `minimumContentOffset` without overshooting negative
    /// or launching a scroll correction.
    @Test
    func aLargeRemovalNearTheTopClampsToTheTopWithoutLaunchingAScroll() {
        let listView = makeListView()
        scroll(listView, to: 100)

        listView.apply(Array(listView.content.dropFirst(4)), animated: true)

        #expect(listView.contentOffset.y == listView.minimumContentOffset.y)
        #expect(listView.scrollingDisplayLink == nil)
        drain(listView)
        #expect(listView.contentOffset.y == listView.minimumContentOffset.y)
    }

    /// Prepending with `preparationRange` enabled does not count as scroll
    /// travel and does not freeze preparation with `heldRows` on a pure
    /// animated prepend.
    @Test
    func anAnimatedPrependWithPreparationRangeDoesNotStallPreparation() {
        let listView = makeListView()
        listView.preparationRange = .viewports(ahead: 1, behind: 1)
        scroll(listView, to: 1000)
        let before = screenPositions(listView)
        let travelAtBefore = listView.lastPreparationTravelAt

        listView.apply((1000 ..< 1020).map { PositionItem(id: $0) } + listView.content, animated: true)

        expectUnmoved(before, in: listView)
        #expect(listView.heldRows.isEmpty)
        #expect(listView.lastPreparationTravelAt == travelAtBefore)
        drain(listView)
        expectUnmoved(before, in: listView)
    }

    /// Prepending with a `rowAnimator` installed does not record scroll travel
    /// or displace the stationary rows on screen.
    @Test
    func aPrependWithARowAnimatorRecordsNoScrollTravel() {
        let listView = makeListView()
        listView.rowAnimator = ListBouncyAnimator()
        scroll(listView, to: 1000)
        _ = listView.scrollLedger.consume()
        let before = screenPositions(listView)

        listView.apply((1000 ..< 1020).map { PositionItem(id: $0) } + listView.content, animated: true)

        #expect(listView.scrollLedger.pending == 0)
        expectUnmoved(before, in: listView)
        drain(listView)
        expectUnmoved(before, in: listView)
    }

    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        /// Pulling past the top edge on AppKit compresses `_trackingRawOffsetY`
        /// through the rubber band. When older history prepends while the
        /// gesture is still active, the next scroll delta must continue
        /// smoothly from the compensated offset instead of snapping back by
        /// the old rubber-band slack.
        @Test
        func aPrependDuringTopOverscrollTrackingDoesNotSnapOnNextMove() {
            let listView = makeListView()
            #expect(listView.contentOffset.y == 0)
            let t0: TimeInterval = 100
            listView.touchScrollBegan(atViewportY: 100, timestamp: t0)
            // Drag down 250pt past the top edge into rubber-banded overscroll.
            listView.touchScrollMoved(toViewportY: 350, timestamp: t0 + 0.016)
            #expect(listView.contentOffset.y < 0)
            let before = screenPositions(listView)

            listView.apply((1000 ..< 1020).map { PositionItem(id: $0) } + listView.content)
            #expect(listView.contentOffset.y > 0)
            expectUnmoved(before, in: listView)
            let offsetAfterPrepend = listView.contentOffset.y

            // A 5pt downward drag moves the offset up by 5pt, not by hundreds.
            listView.touchScrollMoved(toViewportY: 355, timestamp: t0 + 0.032)
            #expect(abs(listView.contentOffset.y - (offsetAfterPrepend - 5)) < 1)
            listView.touchScrollEnded(cancelled: true, timestamp: t0 + 0.048)
        }
    #endif

    /// In a real window, neither an animated prepend (flag on) nor an animated
    /// apply whose measurement above the anchor compensates the offset (flag
    /// off) attaches slide animations to the stationary rows on screen.
    @Test(
        .disabled(
            if: ProcessInfo.processInfo.isMacCatalystApp,
            "A hostless Mac Catalyst test bundle has no NSApplication, so it cannot create a UIWindow"
        )
    )
    func animatedCompensationAttachesNoSlideAnimationsToStationaryRows() throws {
        func attachToWindow(_ listView: ListView<PositionItem>) -> AnyObject {
            let frame = listView.frame
            #if canImport(UIKit)
                let window = UIWindow(frame: frame)
                window.addSubview(listView)
                window.makeKeyAndVisible()
                window.layoutIfNeeded()
                CATransaction.flush()
                return window
            #else
                let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.contentView?.addSubview(listView)
                return window
            #endif
        }

        // Flag on: animated prepend attaches zero slide animations to visible rows.
        let listA = makeListView(maintainsPosition: true)
        let windowA = attachToWindow(listA)
        defer { withExtendedLifetime(windowA) {} }
        scroll(listA, to: 1000)
        let visibleIDsA = listA.indicesForVisibleRows.map { listA.content[$0].id }

        listA.apply((1000 ..< 1020).map { PositionItem(id: $0) } + listA.content, animated: true)

        for id in visibleIDsA {
            let view = try #require(listA.rowView(for: id))
            #expect(slideAnimationKeys(of: view).isEmpty)
        }

        // Flag off: a straddling row above the anchor growing during an animated
        // apply compensates the offset and does not slide the rows below it.
        var straddlerHeight: CGFloat = 60
        let listB = makeListView(maintainsPosition: false) { item, _ in
            item.id == 12 ? straddlerHeight : Self.height(of: item)
        }
        let windowB = attachToWindow(listB)
        defer { withExtendedLifetime(windowB) {} }
        scroll(listB, to: 1000)
        // Row 12 spans 960..<1020, straddling viewport minY = 1000; rows 13+ are anchored.
        let anchoredIDs = listB.indicesForVisibleRows.dropFirst().map { listB.content[$0].id }
        let beforeB = screenPositions(listB).filter { anchoredIDs.contains($0.key) }

        straddlerHeight = 160
        var updated = listB.content
        updated[12].revision = 1
        listB.apply(updated, animated: true)

        expectUnmoved(beforeB, in: listB)
        for id in anchoredIDs {
            let view = try #require(listB.rowView(for: id))
            #expect(slideAnimationKeys(of: view).isEmpty)
        }
    }
}

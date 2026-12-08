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

    private func makeListView(count: Int = 60, maintainsPosition: Bool = true) -> ListView<PositionItem> {
        let listView = ListView<PositionItem>(frame: CGRect(x: 0, y: 0, width: 200, height: 300))
        // Pinned so a host with Reduce Motion on, as CI runners are, still animates.
        listView.reducedMotionOverride = false
        listView.estimatedRowHeight = 44
        listView.maintainsVisibleContentPosition = maintainsPosition
        listView.rows {
            ListRow(ListRowView.self)
                .height { item, _ in Self.height(of: item) }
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
}

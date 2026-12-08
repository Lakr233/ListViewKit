//
//  ListView+VisibleContentPosition.swift
//  ListViewKit
//
//  An apply that inserts or removes rows above the viewport moves every row
//  below them in the content space. With
//  ``ListView/maintainsVisibleContentPosition`` on, the offset moves with
//  them, so what the reader sees stands still and only the scroller tells.
//
//  What the offset follows is the topmost surviving row on screen that was
//  not itself reordered away from its neighbours. A row that stayed in place
//  keeps the viewport anchored even when rows are inserted or removed below
//  it inside the viewport, while a row moved elsewhere never drags the
//  viewport after it.
//

#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

extension ListView {
    /// Where a visible row stood before an apply rearranged the list.
    struct VisibleRowPosition {
        let identifier: Item.ID
        let oldIndex: Int
        let minY: CGFloat
    }

    /// Where each row the reader can see stands, in the space row frames
    /// are stated in. Taken before an apply rearranges them.
    final func visibleRowPositions() -> [VisibleRowPosition] {
        rowLayout.indices(intersecting: viewportRect).compactMap { index in
            rowLayout.frame(for: index).map {
                VisibleRowPosition(identifier: items[index].id, oldIndex: index, minY: $0.minY)
            }
        }
    }

    /// Puts the rows at `positions` back where they stood, now that the
    /// layout they were taken from has been replaced.
    ///
    /// The new rows above them are left at their estimates, except those
    /// reaching into the mounted area: measured as they are mounted, they
    /// would be measured against the first row whose top is on screen, and
    /// when the viewport starts above the held rows that is one of them.
    final func holdVisibleContent(
        at positions: [VisibleRowPosition],
        previousItems: [Item],
        previousIndexByID: [Item.ID: Int]
    ) {
        guard let held = heldVisibleRow(
            from: positions,
            previousItems: previousItems,
            previousIndexByID: previousIndexByID
        ) else { return }

        // Adopt any pending width change before measuring rows above the held
        // row so `measureViewport()` immediately after does not discard them.
        rowLayout.prepareForLayout()

        let currentOffsetY = contentOffset.y
        var desiredOffsetY = currentOffsetY + held.displacement

        let targetOffsetY = clampedCompensationOffsetY(from: currentOffsetY, desired: desiredOffsetY)
        let measuredFromOffsetY = min(desiredOffsetY, targetOffsetY)
        let gapAboveHeld = rowLayout.frame(for: held.index).map {
            $0.minY - (measuredFromOffsetY - topInset - mountOverscan)
        } ?? 0
        if gapAboveHeld > 0 {
            desiredOffsetY += rowLayout.measureRows(filling: gapAboveHeld, before: held.index)
        }

        let finalOffsetY = clampedCompensationOffsetY(from: currentOffsetY, desired: desiredOffsetY)
        let totalDelta = finalOffsetY - currentOffsetY
        if totalDelta != 0 {
            compensateScrollOffset(by: totalDelta)
        }
    }

    /// Keeps compensation from pushing an idle list past an edge that the new
    /// content cannot honour: a short list has no scrollable room below the
    /// held rows, and a large removal near the top has none above them. Active
    /// user overscroll and bottom removals whose held row did not move are
    /// left alone so gestures and animated bottom corrections behave as before.
    private final func clampedCompensationOffsetY(from currentOffsetY: CGFloat, desired: CGFloat) -> CGFloat {
        guard !isScrollOffsetOwnedByUser else { return desired }
        if desired > currentOffsetY {
            let maxBound = max(supposedMaximumContentOffsetY, currentOffsetY)
            return min(desired, maxBound)
        }
        if desired < currentOffsetY {
            let minBound = min(minimumContentOffset.y, currentOffsetY)
            return max(desired, minBound)
        }
        return desired
    }

    private final var supposedMaximumContentOffsetY: CGFloat {
        let minY = minimumContentOffset.y
        return ceil(max(minY, supposedContentSize.height - bounds.height + adjustedContentInset.bottom))
    }

    /// The row the offset follows, and how far it moved: the topmost surviving
    /// row at `positions` that was not itself reordered away from its
    /// neighbours. Nil when none qualifies.
    private func heldVisibleRow(
        from positions: [VisibleRowPosition],
        previousItems: [Item],
        previousIndexByID: [Item.ID: Int]
    ) -> (index: Int, displacement: CGFloat)? {
        struct SurvivingRow {
            let oldIndex: Int
            let newIndex: Int
            let displacement: CGFloat
        }

        var surviving: [SurvivingRow] = []
        surviving.reserveCapacity(positions.count)
        for position in positions {
            guard let newIndex = indexByID[position.identifier],
                  let frame = rowLayout.frame(for: newIndex)
            else { continue }
            surviving.append(SurvivingRow(
                oldIndex: position.oldIndex,
                newIndex: newIndex,
                displacement: frame.minY - position.minY
            ))
        }
        guard !surviving.isEmpty else { return nil }

        func previousSurviving(before oldIndex: Int) -> (old: Int, new: Int)? {
            var index = oldIndex - 1
            while index >= 0 {
                if let newIndex = indexByID[previousItems[index].id] {
                    return (index, newIndex)
                }
                index -= 1
            }
            return nil
        }

        func nextSurviving(after oldIndex: Int) -> (old: Int, new: Int)? {
            var index = oldIndex + 1
            while index < previousItems.count {
                if let newIndex = indexByID[previousItems[index].id] {
                    return (index, newIndex)
                }
                index += 1
            }
            return nil
        }

        func previousOld(before newIndex: Int) -> (old: Int, new: Int)? {
            var index = newIndex - 1
            while index >= 0 {
                if let oldIndex = previousIndexByID[items[index].id] {
                    return (oldIndex, index)
                }
                index -= 1
            }
            return nil
        }

        func nextOld(after newIndex: Int) -> (old: Int, new: Int)? {
            var index = newIndex + 1
            while index < items.count {
                if let oldIndex = previousIndexByID[items[index].id] {
                    return (oldIndex, index)
                }
                index += 1
            }
            return nil
        }

        func isDirectlyMovedUp(old: Int, new: Int) -> Bool {
            guard let oldPrev = previousSurviving(before: old), oldPrev.new > new,
                  let newNext = nextOld(after: new), newNext.old < old
            else { return false }
            return true
        }

        func isDirectlyMovedDown(old: Int, new: Int) -> Bool {
            guard let oldNext = nextSurviving(after: old), oldNext.new < new,
                  let newPrev = previousOld(before: new), newPrev.old > old
            else { return false }
            return true
        }

        func isReordered(_ row: SurvivingRow) -> Bool {
            let old = row.oldIndex
            let new = row.newIndex
            if isDirectlyMovedUp(old: old, new: new) || isDirectlyMovedDown(old: old, new: new) {
                return true
            }
            // Moved up as part of a block ahead of an item that preceded it
            // and did not itself move down past it.
            if let newNext = nextOld(after: new), newNext.old < old,
               !isDirectlyMovedDown(old: newNext.old, new: newNext.new)
            {
                return true
            }
            // Moved down as part of a block behind an item that followed it
            // and did not itself move up past it.
            if let newPrev = previousOld(before: new), newPrev.old > old,
               !isDirectlyMovedUp(old: newPrev.old, new: newPrev.new)
            {
                return true
            }
            return false
        }

        let candidates = surviving.filter { !isReordered($0) }
        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 {
            return (candidates[0].newIndex, candidates[0].displacement)
        }

        // Longest increasing subsequence of `newIndex` among the surviving
        // candidates (whose `oldIndex` is already strictly increasing), so any
        // tail of a moved block that survived the neighbour check still yields
        // to the stationary rows on screen.
        let count = candidates.count
        var length = Array(repeating: 1, count: count)
        for i in stride(from: count - 1, through: 0, by: -1) {
            var bestNext = 0
            for j in (i + 1) ..< count where candidates[j].newIndex > candidates[i].newIndex {
                bestNext = max(bestNext, length[j])
            }
            length[i] = 1 + bestNext
        }

        var bestIndex = 0
        for i in 1 ..< count {
            if length[i] > length[bestIndex] {
                bestIndex = i
            } else if length[i] == length[bestIndex],
                      abs(candidates[i].displacement) < abs(candidates[bestIndex].displacement)
            {
                bestIndex = i
            }
        }
        let chosen = candidates[bestIndex]
        return (chosen.newIndex, chosen.displacement)
    }
}

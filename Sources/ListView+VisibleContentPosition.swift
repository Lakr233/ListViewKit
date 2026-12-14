#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

extension ListView {
    struct VisibleRowPosition {
        let identifier: Item.ID
        let oldIndex: Int
        let minY: CGFloat
    }

    final func visibleRowPositions() -> [VisibleRowPosition] {
        rowLayout.indices(intersecting: viewportRect).compactMap { index in
            rowLayout.frame(for: index).map { VisibleRowPosition(identifier: items[index].id, oldIndex: index, minY: $0.minY) }
        }
    }

    final func holdVisibleContent(
        at positions: [VisibleRowPosition], previousItems: [Item], previousIndexByID: [Item.ID: Int]
    ) {
        guard let held = heldVisibleRow(from: positions, previousItems: previousItems, previousIndexByID: previousIndexByID) else { return }
        rowLayout.prepareForLayout() // Adopt pending width change before measuring rows above held row.
        let currentOffsetY = contentOffset.y
        var desiredOffsetY = currentOffsetY + held.displacement
        let targetOffsetY = clampedCompensationOffsetY(from: currentOffsetY, desired: desiredOffsetY)
        let gapAboveHeld = rowLayout.frame(for: held.index).map { $0.minY - (min(desiredOffsetY, targetOffsetY) - topInset - mountOverscan) } ?? 0
        if gapAboveHeld > 0 { desiredOffsetY += rowLayout.measureRows(filling: gapAboveHeld, before: held.index) }
        let totalDelta = clampedCompensationOffsetY(from: currentOffsetY, desired: desiredOffsetY) - currentOffsetY
        if totalDelta != 0 { compensateScrollOffset(by: totalDelta) }
    }

    private final func clampedCompensationOffsetY(from currentOffsetY: CGFloat, desired: CGFloat) -> CGFloat {
        guard !isScrollOffsetOwnedByUser, desired != currentOffsetY else { return desired }
        if desired > currentOffsetY {
            let maxOffsetY = ceil(max(minimumContentOffset.y, supposedContentSize.height - bounds.height + adjustedContentInset.bottom))
            return min(desired, max(maxOffsetY, currentOffsetY))
        }
        return max(desired, min(minimumContentOffset.y, currentOffsetY))
    }

    private func heldVisibleRow(
        from positions: [VisibleRowPosition], previousItems: [Item], previousIndexByID: [Item.ID: Int]
    ) -> (index: Int, displacement: CGFloat)? {
        let surviving: [(oldIndex: Int, newIndex: Int, displacement: CGFloat)] = positions.compactMap { position in
            guard let newIndex = indexByID[position.identifier], let frame = rowLayout.frame(for: newIndex) else { return nil }
            return (position.oldIndex, newIndex, frame.minY - position.minY)
        }
        guard !surviving.isEmpty else { return nil }

        func scan(_ list: [Item], _ lookup: [Item.ID: Int], from start: Int, step: Int) -> (Int, Int)? {
            var i = start + step
            while list.indices.contains(i) {
                if let j = lookup[list[i].id] { return (i, j) }
                i += step
            }
            return nil
        }
        func survivingNeighbor(from old: Int, step: Int) -> (old: Int, new: Int)? { scan(previousItems, indexByID, from: old, step: step) }
        func oldNeighbor(from new: Int, step: Int) -> (old: Int, new: Int)? { scan(items, previousIndexByID, from: new, step: step).map { ($0.1, $0.0) } }

        func isDirectlyMovedUp(old: Int, new: Int) -> Bool {
            survivingNeighbor(from: old, step: -1).map { $0.new > new } == true
                && oldNeighbor(from: new, step: 1).map { $0.old < old } == true
        }
        func isDirectlyMovedDown(old: Int, new: Int) -> Bool {
            survivingNeighbor(from: old, step: 1).map { $0.new < new } == true
                && oldNeighbor(from: new, step: -1).map { $0.old > old } == true
        }
        func isReordered(old: Int, new: Int) -> Bool {
            if isDirectlyMovedUp(old: old, new: new) || isDirectlyMovedDown(old: old, new: new) { return true }
            if let newNext = oldNeighbor(from: new, step: 1), newNext.old < old,
               !isDirectlyMovedDown(old: newNext.old, new: newNext.new) { return true }
            if let newPrev = oldNeighbor(from: new, step: -1), newPrev.old > old,
               !isDirectlyMovedUp(old: newPrev.old, new: newPrev.new) { return true }
            return false
        }

        let candidates = surviving.filter { !isReordered(old: $0.oldIndex, new: $0.newIndex) }
        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 { return (candidates[0].newIndex, candidates[0].displacement) }

        // LIS of `newIndex` (with `oldIndex` strictly increasing) so tails of moved blocks yield to stationary rows.
        let count = candidates.count
        var length = Array(repeating: 1, count: count)
        for i in stride(from: count - 1, through: 0, by: -1) {
            for j in (i + 1) ..< count where candidates[j].newIndex > candidates[i].newIndex {
                length[i] = max(length[i], 1 + length[j])
            }
        }

        var best = 0
        for i in 1 ..< count where length[i] > length[best]
            || (length[i] == length[best] && abs(candidates[i].displacement) < abs(candidates[best].displacement))
        {
            best = i
        }
        return (candidates[best].newIndex, candidates[best].displacement)
    }
}

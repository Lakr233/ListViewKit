#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

extension ListView {
    private static var seamSlack: CGFloat { 0.5 }

    final func openingSeams(
        added: [Item.ID], previousItems: [Item], previousIndexByID: [Item.ID: Int], previousGeometry: ListRowLayout<Item>.Geometry
    ) -> [Item.ID: CGFloat] {
        seams(
            ids: added, runItems: items, runIndexByID: indexByID,
            otherItems: previousItems, otherIndexByID: previousIndexByID, otherYOffset: topInset,
            runFrame: { rectForRow(at: $0) }, otherFrame: { previousGeometry.frame(for: $0) },
            include: { visibleRows[$0] != nil }
        )
    }

    final func closingSeams(
        removed: [Item.ID], previousItems: [Item], previousIndexByID: [Item.ID: Int], previousGeometry: ListRowLayout<Item>.Geometry
    ) -> [Item.ID: CGFloat] {
        seams(
            ids: removed, runItems: previousItems, runIndexByID: previousIndexByID,
            otherItems: items, otherIndexByID: indexByID, otherYOffset: 0,
            runFrame: { previousGeometry.frame(for: $0) }, otherFrame: { rectForRow(at: $0) },
            include: { _ in true }
        )
    }

    private final func seams(
        ids: [Item.ID], runItems: [Item], runIndexByID: [Item.ID: Int],
        otherItems: [Item], otherIndexByID: [Item.ID: Int], otherYOffset: CGFloat,
        runFrame: (Int) -> CGRect?, otherFrame: (Int) -> CGRect?, include: (Item.ID) -> Bool
    ) -> [Item.ID: CGFloat] {
        var result: [Item.ID: CGFloat] = [:]
        var position = 0
        while position < ids.count {
            guard let first = runIndexByID[ids[position]] else {
                position += 1
                continue
            }
            var next = position + 1
            while next < ids.count, runIndexByID[ids[next]] == first + next - position { next += 1 }
            let last = first + next - position - 1
            defer { position = next }
            guard first > 0, last + 1 < runItems.count,
                  let above = otherIndexByID[runItems[first - 1].id],
                  let below = otherIndexByID[runItems[last + 1].id],
                  above < below,
                  !(above + 1 ..< below).contains(where: { runIndexByID[otherItems[$0].id] != nil }),
                  let aboveFrame = otherFrame(above), let belowFrame = otherFrame(below),
                  let top = runFrame(first)?.minY
            else { continue }
            // Measure occupied gap in the other layout's space before adding `otherYOffset`.
            let occupied = belowFrame.minY - aboveFrame.maxY
            for index in position ..< next where include(ids[index]) {
                if let frame = runFrame(first + index - position), frame.minY - top >= occupied - Self.seamSlack {
                    result[ids[index]] = belowFrame.minY + otherYOffset
                }
            }
        }
        return result
    }

    final func beginUnfolding(_ view: ListRowView) {
        let existing = unfoldingRows[view.mountID]
        unfoldingRows[view.mountID] = (existing?.clipped ?? rowClipsToBounds(view), (existing?.count ?? 0) + 1)
        if existing == nil { setRowClipsToBounds(true, on: view) }
    }

    final func endUnfolding(_ view: ListRowView, mountID: Int) {
        guard view.mountID == mountID, let unfolding = unfoldingRows[mountID] else { return }
        if unfolding.count > 1 {
            unfoldingRows[mountID] = (unfolding.clipped, unfolding.count - 1)
        } else {
            unfoldingRows[mountID] = nil
            setRowClipsToBounds(unfolding.clipped, on: view)
        }
    }

    // Timer instead of CAAnimation completion so off-screen windows still restore clipping and remove snapshots.
    final func afterRowSlide(_ body: @escaping @MainActor () -> Void) {
        let timer = Timer(timeInterval: listRowSlideDuration, repeats: false) { _ in MainActor.assumeIsolated(body) }
        RunLoop.main.add(timer, forMode: .common)
    }

    final func stopUnfolding(_ view: ListRowView) {
        guard !unfoldingRows.isEmpty, let unfolding = unfoldingRows.removeValue(forKey: view.mountID) else { return }
        setRowClipsToBounds(unfolding.clipped, on: view)
    }
}

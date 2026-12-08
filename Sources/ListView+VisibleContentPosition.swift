//
//  ListView+VisibleContentPosition.swift
//  ListViewKit
//
//  An apply that inserts or removes rows above the viewport moves every row
//  below them in the content space. With
//  ``ListView/maintainsVisibleContentPosition`` on, the offset moves with
//  them, so what the reader sees stands still and only the scroller tells.
//
//  What the offset follows is the displacement most of the rows on screen
//  share. Any one row would do for a page of history loaded above, where
//  they all move together, but a row an apply moves somewhere else entirely
//  would drag the viewport after it.
//

#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

extension ListView {
    /// Two displacements this close are the same one: frames are sums of
    /// heights, and two that should agree can miss by a rounding.
    private static var displacementSlack: CGFloat { 0.5 }

    /// Where each row the reader can see stands, in the space row frames
    /// are stated in. Taken before an apply rearranges them.
    final func visibleRowPositions() -> [(identifier: Item.ID, minY: CGFloat)] {
        rowLayout.indices(intersecting: viewportRect).compactMap { index in
            rowLayout.frame(for: index).map { (identifier: items[index].id, minY: $0.minY) }
        }
    }

    /// Puts the rows at `positions` back where they stood, now that the
    /// layout they were taken from has been replaced.
    ///
    /// The new rows above them are left at their estimates, except those
    /// reaching into the mounted area: measured as they are mounted, they
    /// would be measured against the first row whose top is on screen, and
    /// when the viewport starts above the held rows that is one of them.
    final func holdVisibleContent(at positions: [(identifier: Item.ID, minY: CGFloat)]) {
        guard let held = heldVisibleRow(from: positions) else { return }
        compensateScrollOffset(by: held.displacement)
        // Each pass measures the pending rows it sees, so this ends.
        while true {
            let dy = rowLayout.measureRows(intersecting: mountRect, before: held.index)
            guard dy != 0 else { return }
            compensateScrollOffset(by: dy)
        }
    }

    /// The row the offset follows, and how far it moved: the displacement
    /// most of the rows at `positions` still in the list agree on, and the
    /// topmost of those rows. Nil when none is left.
    private func heldVisibleRow(
        from positions: [(identifier: Item.ID, minY: CGFloat)]
    ) -> (index: Int, displacement: CGFloat)? {
        var moves: [(index: Int, displacement: CGFloat)] = []
        moves.reserveCapacity(positions.count)
        for position in positions {
            guard let index = indexByID[position.identifier],
                  let frame = rowLayout.frame(for: index)
            else { continue }
            moves.append((index, frame.minY - position.minY))
        }
        var held: (index: Int, displacement: CGFloat, votes: Int)?
        for candidate in moves {
            let votes = moves.reduce(0) { votes, move in
                abs(move.displacement - candidate.displacement) <= Self.displacementSlack ? votes + 1 : votes
            }
            if votes > held?.votes ?? 0 {
                held = (candidate.index, candidate.displacement, votes)
            }
        }
        return held.map { ($0.index, $0.displacement) }
    }
}

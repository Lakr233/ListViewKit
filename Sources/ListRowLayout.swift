//
//  ListRowLayout.swift
//  ListViewKit
//

import Foundation
import os
import QuartzCore

#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

/// Bridges the positional ``ListLayoutEngine`` to the list's items and row
/// registrations.
///
/// Rows enter the layout as estimates. Whatever the viewport needs is measured
/// on the spot; everything else is corrected in slices. Measured heights are
/// kept by item identity so they survive insertion and reordering, and all of
/// them are discarded when the content width changes, because a row height
/// only means anything at the width it was measured at.
@MainActor
final class ListRowLayout<Item: Identifiable & Hashable & SendableMetatype> {
    /// A single row that takes longer than a whole frame to measure cannot be
    /// sliced around; the list will drop frames until it is done.
    private static var slowRowThreshold: CFTimeInterval { 0.005 }

    private static var log: Logger { Logger(subsystem: "ListViewKit", category: "layout") }

    private unowned let listView: ListView<Item>
    private var engine = ListLayoutEngine()
    /// Heights already measured at ``contentWidth``, by item identity.
    private var measured: [Item.ID: CGFloat] = [:]
    private var contentWidth: CGFloat = 0
    /// How many rows have been measured, so the list can tell whether a
    /// layout pass measured any.
    private(set) var measurementCount = 0
    /// Monotonic counter bumped whenever any existing row's frame (`origin.y`,
    /// `width`, or `height`) may have changed. Pure scroll passes leave it
    /// untouched, letting the list skip scanning mounted rows' frames.
    private(set) var geometryGeneration: UInt64 = 0

    init(_ listView: ListView<Item>) {
        self.listView = listView
    }

    // MARK: - Geometry

    var contentHeight: CGFloat { engine.totalHeight }
    var width: CGFloat { contentWidth }
    var rowCount: Int { engine.count }
    var hasPendingRows: Bool { engine.hasPendingRows }
    var pendingRowCount: Int { engine.pendingCount }

    func height(at index: Int) -> CGFloat {
        engine.height(at: index)
    }

    func frame(for index: Int) -> CGRect? {
        guard index >= 0, index < engine.count else { return nil }
        return CGRect(
            x: 0,
            y: engine.offset(at: index),
            width: contentWidth,
            height: engine.height(at: index)
        )
    }

    /// The row frames as they stand now, kept readable after the layout
    /// changes. Free to take: the engine is a value, and the next structural
    /// change replaces its storage rather than editing it.
    var geometry: Geometry {
        Geometry(engine: engine, width: contentWidth)
    }

    struct Geometry {
        fileprivate let engine: ListLayoutEngine
        fileprivate let width: CGFloat
        fileprivate var shift: CGFloat = 0

        func frame(for index: Int) -> CGRect? {
            guard index >= 0, index < engine.count else { return nil }
            return CGRect(
                x: 0,
                y: engine.offset(at: index) + shift,
                width: width,
                height: engine.height(at: index)
            )
        }

        /// The same frames, `dy` further down: where they stand once the
        /// offset has moved by `dy` without the reader seeing anything move.
        func shifted(by dy: CGFloat) -> Geometry {
            var geometry = self
            geometry.shift += dy
            return geometry
        }
    }

    func hasPendingRows(intersecting rect: CGRect) -> Bool {
        guard engine.hasPendingRows else { return false }
        return engine.pendingCount(in: indices(intersecting: rect)) > 0
    }

    func indices(intersecting rect: CGRect) -> Range<Int> {
        guard !rect.isEmpty else { return 0 ..< 0 }
        return engine.indices(in: rect.minY ..< rect.maxY)
    }

    // MARK: - Structure

    /// Rebuilds row order from the list's items, carrying measured heights
    /// across by identity. Unknown rows enter as pending estimates.
    ///
    /// `stale` names the rows whose measurement no longer holds, as
    /// ``invalidateHeights(for:)`` would after the rebuild: each comes back
    /// pending at the height it had, so content does not jump before the new
    /// one arrives. Settling them here instead of afterwards drops their
    /// measurements before the rest are looked up, which after a shift that
    /// moved every row of a registration measured by its index is nearly all
    /// of them.
    ///
    /// The lists come in as arrays rather than one joined sequence, and the
    /// loop works on local copies of the two dictionaries: it runs
    /// unspecialized, and a joined iterator or an exclusivity check on every
    /// property access costs about as much as the lookup itself.
    func reload(invalidating stale: [Item.ID]...) {
        var invalidated: [(index: Int, height: CGFloat)] = []
        if !measured.isEmpty {
            let indexByID = listView.indexByID
            var measured: [Item.ID: CGFloat] = [:]
            swap(&measured, &self.measured)
            for identifiers in stale {
                for position in identifiers.indices {
                    let identifier = identifiers[position]
                    guard let height = measured.removeValue(forKey: identifier),
                          let index = indexByID[identifier]
                    else { continue }
                    invalidated.append((index, height))
                }
            }
            self.measured = measured
        }
        var rows = rows(for: listView.items[...])
        for row in invalidated {
            rows[row.index] = .init(height: row.height, isPending: true)
        }
        engine.reset(rows)
        geometryGeneration &+= 1
    }

    /// Adds `count` rows at the end without touching the existing ones. This
    /// is the path a chat client takes for every new message, and the one a
    /// first load takes, so the engine takes them in one linear pass.
    func appendRows(count: Int) {
        let items = listView.items
        engine.append(contentsOf: rows(for: items[(items.count - count)...]))
    }

    /// Every item as an estimate, then the measured ones settled on top.
    ///
    /// Both halves avoid a per-item cost where they can. When the estimate
    /// does not depend on the item, which is the usual list of one row type,
    /// every row is the same value. And the measurements are found from
    /// whichever side is smaller: a first load has none, and a long list
    /// typically has only the stretch near the viewport measured, so looking
    /// those up beats hashing every identifier in the list.
    private func rows(for items: ArraySlice<Item>) -> [ListLayoutEngine.Row] {
        let start = items.startIndex
        let measured = measured
        if let estimate = listView.uniformEstimatedHeight {
            var rows = Array(repeating: ListLayoutEngine.Row(height: estimate, isPending: true), count: items.count)
            if !measured.isEmpty {
                if measured.count < items.count {
                    let indexByID = listView.indexByID
                    for (identifier, height) in measured {
                        // Measurements outlive their rows until an apply drops them,
                        // and an append only covers the rows past the old end.
                        guard let index = indexByID[identifier], items.indices.contains(index) else { continue }
                        rows[index - start] = .init(height: height, isPending: false)
                    }
                } else {
                    for index in items.indices {
                        guard let height = measured[items[index].id] else { continue }
                        rows[index - start] = .init(height: height, isPending: false)
                    }
                }
            }
            return rows
        }

        var rows: [ListLayoutEngine.Row] = []
        rows.reserveCapacity(items.count)
        if measured.isEmpty {
            for index in items.indices {
                rows.append(.init(height: listView.estimatedHeight(for: items[index]), isPending: true))
            }
        } else if measured.count < items.count {
            for index in items.indices {
                rows.append(.init(height: listView.estimatedHeight(for: items[index]), isPending: true))
            }
            let indexByID = listView.indexByID
            for (identifier, height) in measured {
                guard let index = indexByID[identifier], items.indices.contains(index) else { continue }
                rows[index - start] = .init(height: height, isPending: false)
            }
        } else {
            // Check measured heights first so already-measured items skip
            // running conditional registration predicates.
            for index in items.indices {
                let item = items[index]
                if let height = measured[item.id] {
                    rows.append(.init(height: height, isPending: false))
                } else {
                    rows.append(.init(height: listView.estimatedHeight(for: item), isPending: true))
                }
            }
        }
        return rows
    }

    /// Marks rows as needing measurement again, keeping the current height as
    /// the estimate so content does not jump before the new one arrives.
    /// Identifiers no longer in the list simply have their height forgotten.
    func invalidateHeights(for identifiers: some Sequence<Item.ID>) {
        for identifier in identifiers {
            measured.removeValue(forKey: identifier)
            guard let index = listView.index(of: identifier) else { continue }
            engine.invalidate(at: index)
        }
    }

    /// Drops every measurement, including for rows no longer in the list.
    func invalidateAll() {
        measured.removeAll()
        reestimateRows()
    }

    /// Re-estimates everything when the width changes: a height measured at
    /// another width is not a measurement any more, only a starting guess.
    func prepareForLayout() {
        let width = listView.bounds.width
        guard width != contentWidth else { return }
        contentWidth = width
        geometryGeneration &+= 1
        guard engine.count > 0, !measured.isEmpty else { return }
        measured.removeAll(keepingCapacity: true)
        reestimateRows()
        listView.lastWidthChangeAt = CACurrentMediaTime()
    }

    /// Turns every row back into a pending estimate at the height it already
    /// has. Falling back to the default estimate instead would collapse the
    /// content the moment anything is invalidated, throwing away the reader's
    /// place before a single new height has been measured.
    private func reestimateRows() {
        engine.invalidateAll()
    }

    // MARK: - Measurement

    /// The first row layout holds visually still while heights change. Rows
    /// before it are entirely above the fold, so their height changes are
    /// invisible and belong in the scroll offset instead.
    ///
    /// The viewport's own top edge is the wrong boundary. It normally falls
    /// somewhere inside a row, and leaving that row uncompensated slides
    /// everything below it under the reader — the row reflows upwards off the
    /// screen, which is exactly what the offset should absorb.
    private struct Anchor {
        /// Height changes in rows before this index go into the offset.
        var index: Int
        /// The row the anchor stepped over when nothing else intersects the
        /// rect below it: a row straddling the viewport top with only empty
        /// space under its end. Its shrink is absorbed like anything above
        /// the anchor, holding the tail the reader is on in place — but its
        /// growth happens below the fold, on screen, and is handled apart.
        var bottomStraddler: Int?
    }

    private func anchor(in rect: CGRect) -> Anchor {
        let indices = indices(intersecting: rect)
        guard let first = indices.first else { return .init(index: indices.lowerBound) }
        let top = engine.offset(at: first)
        guard top < rect.minY else { return .init(index: first) }
        // A row that also runs past the bottom edge is the entire viewport:
        // nothing else is on screen to hold still, so its own top is the
        // anchor and its reflow shows below the fold.
        guard top + engine.height(at: first) < rect.maxY else { return .init(index: first) }
        let next = first + 1
        return .init(index: next, bottomStraddler: next < indices.upperBound ? nil : first)
    }

    /// Measures every pending row in the rect, repeating while the resulting
    /// height changes bring new pending rows into view.
    ///
    /// Returns the total height change above the anchor, which is what the
    /// content offset must move by to keep the anchor visually stationary.
    func measureRows(intersecting rect: CGRect, anchoredAt viewport: CGRect) -> CGFloat {
        guard engine.hasPendingRows else { return 0 }
        var offsetDelta: CGFloat = 0
        // Taken once: the offset only takes up the delta after this returns,
        // so `viewport` goes stale with the first row measured above the
        // anchor, and an anchor taken from it again lands on rows above the
        // one the reader is holding.
        let anchor = anchor(in: viewport)
        // A measured row resizes the viewport's contents, so the visible span
        // has to be re-derived. Rows shorter than their estimate pull more of
        // them into view, and every one of those has to be measured too or the
        // drain would visibly reshuffle the viewport a moment later. Each pass
        // clears every pending row it sees, so this ends.
        while true {
            let shiftedRect = rect.offsetBy(dx: 0, dy: offsetDelta)
            let indices = indices(intersecting: shiftedRect)
            guard engine.pendingCount(in: indices) > 0 else { return offsetDelta }
            for index in indices where engine.isPending(at: index) {
                // A row measured taller than its estimate pushes the rows
                // after it down, and with estimates far below the truth
                // most of the span leaves the rect that way: one viewport
                // of estimates is many viewports of rows. Those are not
                // needed here any more, and measuring one may cost as much
                // as building it.
                guard engine.offset(at: index) < rect.maxY + offsetDelta else { break }
                offsetDelta += measure(at: index, anchor: anchor, willMount: true).offsetDelta
            }
        }
    }

    /// Measures the pending rows immediately before `anchorIndex` needed to
    /// cover `height` points above it, holding the row at `anchorIndex` still:
    /// every height change among them is returned as offset delta, however
    /// much of them is on screen.
    ///
    /// For rows that went in above the rows the reader was looking at. Walking
    /// upwards from `anchorIndex - 1` keeps the distance from the top of the
    /// mounted area to `anchorIndex` invariant as each row's delta goes into
    /// the offset, so rows pushed above the mounted area by a taller neighbour
    /// are never measured ahead of time.
    func measureRows(filling height: CGFloat, before anchorIndex: Int) -> CGFloat {
        guard height > 0, anchorIndex > 0, engine.hasPendingRows else { return 0 }
        let limit = min(anchorIndex, engine.count)
        guard engine.pendingCount(in: 0 ..< limit) > 0 else { return 0 }
        let anchor = Anchor(index: anchorIndex)
        var offsetDelta: CGFloat = 0
        var covered: CGFloat = 0
        var index = limit - 1
        while index >= 0, covered < height {
            if engine.isPending(at: index) {
                offsetDelta += measure(at: index, anchor: anchor, willMount: true).offsetDelta
            }
            covered += engine.height(at: index)
            index -= 1
        }
        return offsetDelta
    }

    /// Measures what a viewport of `height` will show once the row at
    /// `index` stands at `position` in it: that row, then its neighbours
    /// outwards from it until the measured ones fill the viewport. Returns
    /// the same offset delta as ``measureRows``.
    ///
    /// Outwards from the row, because that is the order in which a height
    /// that turns out different pushes the others out of the picture. From
    /// the top of where the estimates put the viewport, one row measured
    /// taller than its estimate moves the destination itself.
    func measureRows(
        around index: Int,
        at position: ListRowPosition,
        filling height: CGFloat,
        anchoredAt viewport: CGRect
    ) -> CGFloat {
        guard index >= 0, index < engine.count else { return 0 }
        let anchor = anchor(in: viewport)
        var offsetDelta: CGFloat = 0
        func settle(_ index: Int) -> CGFloat {
            if engine.isPending(at: index) {
                offsetDelta += measure(at: index, anchor: anchor, willMount: true).offsetDelta
            }
            return engine.height(at: index)
        }
        let room = height - settle(index)
        var above: CGFloat = 0
        var below: CGFloat = 0
        switch position {
        case .bottom: above = room
        case .top, .nearest: below = room
        case .middle:
            above = room / 2
            below = room / 2
        }
        var neighbour = index - 1
        while neighbour >= 0, above > 0 {
            above -= settle(neighbour)
            neighbour -= 1
        }
        neighbour = index + 1
        while neighbour < engine.count, below > 0 {
            below -= settle(neighbour)
            neighbour += 1
        }
        return offsetDelta
    }

    /// Whether the row at `index` is still at its estimate.
    func isPending(at index: Int) -> Bool {
        engine.isPending(at: index)
    }

    /// Measures the row at `index` if it is still at its estimate, and
    /// returns the offset delta above the anchor along with whether its height
    /// changed.
    func measureRow(at index: Int, anchoredAt viewport: CGRect) -> (offsetDelta: CGFloat, heightChanged: Bool) {
        guard index >= 0, index < engine.count, engine.isPending(at: index) else { return (0, false) }
        return measure(at: index, anchor: anchor(in: viewport), willMount: true)
    }

    /// Measures pending rows nearest the anchor, closest first, until
    /// `deadline`. Returns the offset delta above the anchor along with whether
    /// any row's height changed.
    ///
    /// `rect` is where rows are mounted or about to be: a row measured
    /// inside it is told so, see ``ListRowContext/willMount``. Nearest first
    /// means those are the rows this reaches first, and a height that
    /// builds the row's view to answer builds the one the mount will use.
    @discardableResult
    func drainPendingRows(
        intersecting rect: CGRect,
        anchoredAt viewport: CGRect,
        deadline: CFTimeInterval
    ) -> (offsetDelta: CGFloat, heightChanged: Bool) {
        guard engine.hasPendingRows else { return (0, false) }
        let anchor = anchor(in: viewport)
        var offsetDelta: CGFloat = 0
        var heightChanged = false
        var now = CACurrentMediaTime()
        while now < deadline, let next = engine.nextPending(near: anchor.index) {
            let top = engine.offset(at: next)
            let willMount = top < rect.maxY && top + engine.height(at: next) > rect.minY
            let result = measure(at: next, anchor: anchor, willMount: willMount)
            offsetDelta += result.offsetDelta
            if result.heightChanged {
                heightChanged = true
            }
            let finished = CACurrentMediaTime()
            if finished - now > Self.slowRowThreshold {
                Self.log.warning(
                    """
                    Row \(next) took \((finished - now) * 1000, format: .fixed(precision: 1))ms \
                    to measure, over the \(Self.slowRowThreshold * 1000, format: .fixed(precision: 0))ms \
                    frame budget. Cache the expensive part of the height calculation.
                    """
                )
            }
            now = finished
        }
        return (offsetDelta, heightChanged)
    }

    /// Measures one row and reports how much of its height change happened
    /// above the anchor, along with whether the normalized height changed.
    private func measure(
        at index: Int,
        anchor: Anchor,
        willMount: Bool
    ) -> (offsetDelta: CGFloat, heightChanged: Bool) {
        let previousHeight = engine.height(at: index)
        measurementCount &+= 1

        guard index < listView.items.count,
              let height = listView.measuredHeight(at: index, willMount: willMount)
        else {
            // Nobody can answer for this row. Settle for the estimate rather
            // than leaving it pending, which would spin every caller that
            // loops until nothing is pending.
            engine.setHeight(previousHeight, at: index)
            return (0, false)
        }

        let changed = engine.setHeight(height, at: index)
        let normalizedHeight = engine.height(at: index)
        measured[listView.items[index].id] = normalizedHeight
        if changed {
            geometryGeneration &+= 1
        }
        // A row at or below the anchor is on screen, so its growth is
        // something the reader should see rather than something to cancel out.
        guard changed, index < anchor.index else { return (0, changed) }
        let delta = normalizedHeight - previousHeight
        // The bottom straddler's growth is on screen too: it extends below
        // the fold into the empty space after it. Cancelling it out would
        // pin the list to its own end, swallowing the travel a reader
        // following a streaming row is meant to watch. Only its shrink is
        // absorbed, holding the tail where the reader left it.
        if index == anchor.bottomStraddler, delta > 0 { return (0, changed) }
        return (delta, changed)
    }
}

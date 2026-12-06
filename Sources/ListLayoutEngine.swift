//
//  ListLayoutEngine.swift
//  ListViewKit
//

import CoreGraphics

/// Vertical row geometry addressed by position.
///
/// Every row carries a height that is either measured or an estimate still
/// awaiting measurement. Prefix sums, hit testing and the "which row still
/// needs measuring" search all run over a single Fenwick tree, so appending a
/// row, measuring a row and locating an offset are each O(log n). Nothing on
/// this path hashes, boxes, or resolves an identifier.
///
/// The engine holds no identity. Carrying a measured height across an
/// insertion or a move belongs to whoever owns the item order; the engine only
/// ever sees positions.
struct ListLayoutEngine {
    /// One row's contribution to the layout.
    ///
    /// Heights are normalized to whole nonnegative points on the way in. A
    /// Fenwick descent adds node sums in a different order than a prefix walk,
    /// so fractional heights let `index(atOffset: offset(at: k))` round to the
    /// wrong row; whole numbers stay exact in a `CGFloat` far past any
    /// reachable list length. Rows are pixel geometry, so this costs nothing.
    struct Row: Equatable {
        let height: CGFloat
        /// True while `height` is an estimate awaiting measurement.
        var isPending: Bool

        init(height: CGFloat, isPending: Bool) {
            self.height = height.isFinite ? ceil(max(0, height)) : 0
            self.isPending = isPending
        }
    }

    /// What a Fenwick node accumulates. Heights answer geometry queries and
    /// pending counts answer scheduling queries, so both ride one traversal.
    private struct Sums {
        var height: CGFloat = 0
        var pending: Int = 0
    }

    private var rows: [Row] = []
    /// Fenwick tree over `rows`, one-based. `tree[i]` sums the rows in
    /// `(i - lowbit(i), i]`, and `tree[0]` is unused padding.
    private var tree: [Sums] = [Sums()]
    /// Cached sum across every row, kept in sync by every write so layout
    /// passes read `totalHeight` and `hasPendingRows` in O(1) without walking
    /// the tree. Every row height is an exact integer point value, so addition
    /// and subtraction stay bit-identical to a Fenwick prefix sum.
    private(set) var totalHeight: CGFloat = 0
    private(set) var pendingCount: Int = 0

    init() {}

    // MARK: - Reading

    var count: Int { rows.count }
    var hasPendingRows: Bool { pendingCount > 0 }

    func height(at index: Int) -> CGFloat { rows[index].height }
    func isPending(at index: Int) -> Bool { rows[index].isPending }

    func pendingCount(in range: Range<Int>) -> Int {
        guard pendingCount > 0, !range.isEmpty else { return 0 }
        return prefix(range.upperBound).pending - prefix(range.lowerBound).pending
    }

    /// Distance from the top of the list to the top of `index`.
    func offset(at index: Int) -> CGFloat { prefix(index).height }

    /// The row containing `y`, clamped into range. An empty list returns nil.
    func index(atOffset y: CGFloat) -> Int? {
        guard !rows.isEmpty else { return nil }
        var position = 0
        var remaining = y
        var step = highestStep
        while step > 0 {
            let probe = position + step
            if probe < tree.count, tree[probe].height <= remaining {
                remaining -= tree[probe].height
                position = probe
            }
            step >>= 1
        }
        return min(position, rows.count - 1)
    }

    /// The contiguous span of rows overlapping
    /// `[yRange.lowerBound, yRange.upperBound)`.
    ///
    /// Finds the starting row and its top edge in a single Fenwick descent,
    /// avoiding a second prefix walk for `offset(at: start)`.
    func indices(in yRange: Range<CGFloat>) -> Range<Int> {
        guard !rows.isEmpty else { return 0 ..< 0 }
        var position = 0
        var remaining = yRange.lowerBound
        var edge: CGFloat = 0
        var step = highestStep
        while step > 0 {
            let probe = position + step
            if probe < tree.count, tree[probe].height <= remaining {
                let block = tree[probe].height
                remaining -= block
                edge += block
                position = probe
            }
            step >>= 1
        }
        let start: Int
        if position >= rows.count {
            start = rows.count - 1
            edge -= rows[start].height
        } else {
            start = position
        }
        // The descent clamps past the content onto the last row; confirm it
        // actually overlaps the requested range.
        guard edge < yRange.upperBound, edge + rows[start].height > yRange.lowerBound else {
            return 0 ..< 0
        }
        var end = start
        repeat {
            edge += rows[end].height
            end += 1
        } while end < rows.count && edge < yRange.upperBound
        return start ..< end
    }

    /// The pending row nearest `index`, preferring the one above on a tie.
    /// Nil when every row has been measured.
    func nextPending(near index: Int) -> Int? {
        let total = pendingCount
        guard total > 0 else { return nil }
        let pivot = min(max(index, 0), rows.count)
        let ranksAbove = prefix(pivot).pending
        let above = ranksAbove > 0 ? indexOfPending(rank: ranksAbove) : nil
        let below = ranksAbove < total ? indexOfPending(rank: ranksAbove + 1) : nil
        switch (above, below) {
        case let (above?, below?):
            return index - above <= below - index ? above : below
        case let (above?, nil):
            return above
        case let (nil, below?):
            return below
        case (nil, nil):
            return nil
        }
    }

    // MARK: - Writing

    /// Replaces the whole layout. O(n), and the path every structural change
    /// other than a plain append takes: the caller is already walking the new
    /// item order to carry measured heights across.
    mutating func reset(_ newRows: [Row]) {
        rows = newRows
        tree = Array(repeating: Sums(), count: rows.count + 1)
        totalHeight = 0
        pendingCount = 0
        buildNodes(after: 0)
    }

    /// Adds rows at the end in O(k + log n) for k rows, rather than the
    /// O(k log n) of appending them one at a time — the path a first load
    /// and a page of new messages take.
    mutating func append(contentsOf newRows: [Row]) {
        guard !newRows.isEmpty else { return }
        let previousCount = rows.count
        rows.append(contentsOf: newRows)
        tree.append(contentsOf: repeatElement(Sums(), count: newRows.count))
        buildNodes(after: previousCount)
    }

    /// Adds a row at the end in O(log n) — the path a chat client takes for
    /// every new message.
    mutating func append(_ row: Row) {
        let index = rows.count
        let node = index + 1
        // The new node spans `(node - lowbit(node), node]`. Seed it with the
        // rows already in that span, then fold in the new row itself.
        let spanStart = node - lowbit(node)
        let existing = prefix(node - 1)
        let seeded = prefix(spanStart)
        rows.append(row)
        tree.append(Sums(
            height: existing.height - seeded.height,
            pending: existing.pending - seeded.pending
        ))
        add(height: row.height, pending: row.isPending ? 1 : 0, at: index)
    }

    /// Records a measurement, clearing the row's pending flag. Returns whether
    /// the normalized height actually changed.
    @discardableResult
    mutating func setHeight(_ height: CGFloat, at index: Int) -> Bool {
        let previous = rows[index]
        let measured = Row(height: height, isPending: false)
        rows[index] = measured
        let heightDelta = measured.height - previous.height
        add(
            height: heightDelta,
            pending: previous.isPending ? -1 : 0,
            at: index
        )
        return heightDelta != 0
    }

    /// Marks a measured row as needing measurement again, keeping its current
    /// height as the estimate until the new one arrives.
    mutating func invalidate(at index: Int) {
        guard !rows[index].isPending else { return }
        rows[index].isPending = true
        add(height: 0, pending: 1, at: index)
    }

    /// Marks every row as needing measurement again, each keeping its
    /// current height as the estimate.
    ///
    /// What a new content width does, on every step of a resize. Heights do
    /// not move, so the height sums stand, and with every row pending a
    /// node's count is the length of its span: nothing is allocated and
    /// nothing is summed.
    mutating func invalidateAll() {
        for index in rows.indices {
            rows[index].isPending = true
        }
        for node in tree.indices.dropFirst() {
            tree[node].pending = lowbit(node)
        }
        pendingCount = rows.count
    }

    // MARK: - Fenwick

    private func lowbit(_ value: Int) -> Int { value & -value }

    /// Largest power of two that can start a descent over `rows`.
    private var highestStep: Int {
        guard !rows.isEmpty else { return 0 }
        return 1 << (Int.bitWidth - 1 - rows.count.leadingZeroBitCount)
    }

    /// Sums the first `endIndex` rows.
    private func prefix(_ endIndex: Int) -> Sums {
        var sums = Sums()
        var node = endIndex
        while node > 0 {
            sums.height += tree[node].height
            sums.pending += tree[node].pending
            node -= lowbit(node)
        }
        return sums
    }

    /// Fills in the zeroed nodes past `previousCount` from `rows`, in one
    /// linear pass.
    ///
    /// Each node is folded into its parent once it is complete, the usual
    /// linear construction. The nodes up to `previousCount` are complete
    /// already, and the only ones among them with a parent past it are those
    /// whose span reaches its end — exactly the nodes a prefix walk of
    /// `previousCount` visits.
    private mutating func buildNodes(after previousCount: Int) {
        var node = previousCount
        while node > 0 {
            fold(node)
            node -= lowbit(node)
        }
        var addedHeight: CGFloat = 0
        var addedPending = 0
        for index in previousCount ..< rows.count {
            let row = rows[index]
            let pending = row.isPending ? 1 : 0
            addedHeight += row.height
            addedPending += pending
            let node = index + 1
            tree[node].height += row.height
            tree[node].pending += pending
            fold(node)
        }
        totalHeight += addedHeight
        pendingCount += addedPending
    }

    /// Adds a complete node into its parent, if the parent exists yet.
    private mutating func fold(_ node: Int) {
        let parent = node + lowbit(node)
        guard parent < tree.count else { return }
        tree[parent].height += tree[node].height
        tree[parent].pending += tree[node].pending
    }

    private mutating func add(height: CGFloat, pending: Int, at index: Int) {
        guard height != 0 || pending != 0 else { return }
        totalHeight += height
        pendingCount += pending
        var node = index + 1
        while node < tree.count {
            tree[node].height += height
            tree[node].pending += pending
            node += lowbit(node)
        }
    }

    /// Position of the `rank`-th pending row, counting from one.
    private func indexOfPending(rank: Int) -> Int {
        var position = 0
        var remaining = rank
        var step = highestStep
        while step > 0 {
            let probe = position + step
            if probe < tree.count, tree[probe].pending < remaining {
                remaining -= tree[probe].pending
                position = probe
            }
            step >>= 1
        }
        return position
    }
}

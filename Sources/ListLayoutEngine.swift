import CoreGraphics

/// Fenwick-backed positional row geometry and pending-measurement index.
struct ListLayoutEngine {
    struct Row: Equatable {
        let height: CGFloat
        var isPending: Bool

        // Whole nonnegative points keep Fenwick descent exact vs. prefix sums.
        init(height: CGFloat, isPending: Bool) {
            self.height = height.isFinite ? ceil(max(0, height)) : 0
            self.isPending = isPending
        }
    }

    private struct Sums {
        var height: CGFloat = 0
        var pending = 0
        static func += (lhs: inout Self, rhs: Self) { lhs = .init(height: lhs.height + rhs.height, pending: lhs.pending + rhs.pending) }
    }

    private var rows: [Row] = []
    private var tree: [Sums] = [Sums()] // 1-based Fenwick tree; tree[0] is padding.
    // Cached O(1) totals, exact because every height is an integer point value.
    private(set) var totalHeight: CGFloat = 0
    private(set) var pendingCount = 0

    var count: Int { rows.count }
    var hasPendingRows: Bool { pendingCount > 0 }
    func height(at index: Int) -> CGFloat { rows[index].height }
    func isPending(at index: Int) -> Bool { rows[index].isPending }
    func offset(at index: Int) -> CGFloat { prefix(index).height }
    func index(atOffset y: CGFloat) -> Int? { rows.isEmpty ? nil : min(lowerBound(offset: y).index, rows.count - 1) }

    func pendingCount(in range: Range<Int>) -> Int {
        guard pendingCount > 0, !range.isEmpty else { return 0 }
        return prefix(range.upperBound).pending - prefix(range.lowerBound).pending
    }

    func indices(in yRange: Range<CGFloat>) -> Range<Int> {
        guard !rows.isEmpty else { return 0 ..< 0 }
        var (start, edge) = lowerBound(offset: yRange.lowerBound)
        if start >= rows.count {
            start = rows.count - 1
            edge -= rows[start].height
        }
        guard edge < yRange.upperBound, edge + rows[start].height > yRange.lowerBound else { return 0 ..< 0 }
        var end = start
        repeat {
            edge += rows[end].height
            end += 1
        } while end < rows.count && edge < yRange.upperBound
        return start ..< end
    }

    /// Pending row nearest `index`, preferring above on a tie.
    func nextPending(near index: Int) -> Int? {
        guard pendingCount > 0 else { return nil }
        let ranksAbove = prefix(min(max(index, 0), rows.count)).pending
        let above = ranksAbove > 0 ? indexOfPending(rank: ranksAbove) : nil
        let below = ranksAbove < pendingCount ? indexOfPending(rank: ranksAbove + 1) : nil
        if let a = above, let b = below { return index - a <= b - index ? a : b }
        return above ?? below
    }

    mutating func reset(_ newRows: [Row]) {
        rows = newRows
        tree = Array(repeating: Sums(), count: rows.count + 1)
        (totalHeight, pendingCount) = (0, 0)
        buildNodes(after: 0)
    }

    mutating func append(contentsOf newRows: [Row]) {
        guard !newRows.isEmpty else { return }
        let previousCount = rows.count
        rows.append(contentsOf: newRows)
        tree.append(contentsOf: repeatElement(Sums(), count: newRows.count))
        buildNodes(after: previousCount)
    }

    mutating func append(_ row: Row) {
        let index = rows.count, node = index + 1
        let existing = prefix(node - 1), seeded = prefix(node - lowbit(node))
        rows.append(row)
        tree.append(Sums(height: existing.height - seeded.height, pending: existing.pending - seeded.pending))
        add(height: row.height, pending: row.isPending ? 1 : 0, at: index)
    }

    @discardableResult
    mutating func setHeight(_ height: CGFloat, at index: Int) -> Bool {
        let previous = rows[index], measured = Row(height: height, isPending: false)
        rows[index] = measured
        let delta = measured.height - previous.height
        add(height: delta, pending: previous.isPending ? -1 : 0, at: index)
        return delta != 0
    }

    mutating func invalidate(at index: Int) {
        guard !rows[index].isPending else { return }
        rows[index].isPending = true
        add(height: 0, pending: 1, at: index)
    }

    mutating func invalidateAll() {
        for index in rows.indices { rows[index].isPending = true }
        for node in tree.indices.dropFirst() { tree[node].pending = lowbit(node) }
        pendingCount = rows.count
    }

    private func lowbit(_ value: Int) -> Int { value & -value }
    private var highestStep: Int { rows.isEmpty ? 0 : 1 << (Int.bitWidth - 1 - rows.count.leadingZeroBitCount) }

    private func lowerBound(offset y: CGFloat) -> (index: Int, edge: CGFloat) {
        var position = 0, edge: CGFloat = 0, step = highestStep
        while step > 0 {
            let probe = position + step
            if probe < tree.count, edge + tree[probe].height <= y {
                edge += tree[probe].height
                position = probe
            }
            step >>= 1
        }
        return (position, edge)
    }

    private func prefix(_ endIndex: Int) -> Sums {
        var sums = Sums(), node = endIndex
        while node > 0 {
            sums += tree[node]
            node -= lowbit(node)
        }
        return sums
    }

    private mutating func buildNodes(after previousCount: Int) {
        var node = previousCount
        while node > 0 {
            fold(node)
            node -= lowbit(node)
        }
        for index in previousCount ..< rows.count {
            let delta = Sums(height: rows[index].height, pending: rows[index].isPending ? 1 : 0)
            totalHeight += delta.height
            pendingCount += delta.pending
            tree[index + 1] += delta
            fold(index + 1)
        }
    }

    private mutating func fold(_ node: Int) {
        let parent = node + lowbit(node)
        if parent < tree.count { tree[parent] += tree[node] }
    }

    private mutating func add(height: CGFloat, pending: Int, at index: Int) {
        guard height != 0 || pending != 0 else { return }
        let delta = Sums(height: height, pending: pending)
        totalHeight += height
        pendingCount += pending
        var node = index + 1
        while node < tree.count {
            tree[node] += delta
            node += lowbit(node)
        }
    }

    private func indexOfPending(rank: Int) -> Int {
        var position = 0, seen = 0, step = highestStep
        while step > 0 {
            let probe = position + step
            if probe < tree.count, seen + tree[probe].pending < rank {
                seen += tree[probe].pending
                position = probe
            }
            step >>= 1
        }
        return position
    }
}

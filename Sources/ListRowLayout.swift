import os
import QuartzCore

#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

/// Bridges positional `ListLayoutEngine` to item identity and row registrations.
@MainActor
final class ListRowLayout<Item: Identifiable & Hashable & SendableMetatype> {
    private static var slowRowThreshold: CFTimeInterval { 0.005 }
    private static var log: Logger { Logger(subsystem: "ListViewKit", category: "layout") }

    private unowned let listView: ListView<Item>
    private var engine = ListLayoutEngine()
    private var measured: [Item.ID: CGFloat] = [:]
    private var contentWidth: CGFloat = 0
    private(set) var measurementCount = 0
    private(set) var geometryGeneration: UInt64 = 0

    init(_ listView: ListView<Item>) { self.listView = listView }

    var contentHeight: CGFloat { engine.totalHeight }
    var width: CGFloat { contentWidth }
    var rowCount: Int { engine.count }
    var hasPendingRows: Bool { engine.hasPendingRows }
    var pendingRowCount: Int { engine.pendingCount }
    var geometry: Geometry { Geometry(engine: engine, width: contentWidth) }

    func height(at index: Int) -> CGFloat { engine.height(at: index) }
    func isPending(at index: Int) -> Bool { engine.isPending(at: index) }
    func hasPendingRows(intersecting rect: CGRect) -> Bool {
        engine.hasPendingRows && engine.pendingCount(in: indices(intersecting: rect)) > 0
    }
    func indices(intersecting rect: CGRect) -> Range<Int> {
        rect.isEmpty ? 0 ..< 0 : engine.indices(in: rect.minY ..< rect.maxY)
    }

    func frame(for index: Int) -> CGRect? {
        guard index >= 0, index < engine.count else { return nil }
        return CGRect(x: 0, y: engine.offset(at: index), width: contentWidth, height: engine.height(at: index))
    }

    struct Geometry {
        fileprivate let engine: ListLayoutEngine
        fileprivate let width: CGFloat
        fileprivate var shift: CGFloat = 0

        func frame(for index: Int) -> CGRect? {
            guard index >= 0, index < engine.count else { return nil }
            return CGRect(x: 0, y: engine.offset(at: index) + shift, width: width, height: engine.height(at: index))
        }

        func shifted(by dy: CGFloat) -> Geometry { Geometry(engine: engine, width: width, shift: shift + dy) }
    }

    func reload(invalidating stale: [Item.ID]...) {
        var invalidated: [(index: Int, height: CGFloat)] = []
        if !measured.isEmpty {
            // Local copies avoid Swift exclusivity checks in unspecialized generic loops.
            let indexByID = listView.indexByID
            var localMeasured: [Item.ID: CGFloat] = [:]
            swap(&localMeasured, &measured)
            for identifiers in stale {
                for id in identifiers {
                    if let h = localMeasured.removeValue(forKey: id), let index = indexByID[id] {
                        invalidated.append((index, h))
                    }
                }
            }
            measured = localMeasured
        }
        var rows = rows(for: listView.items[...])
        // Keep invalidated rows pending at their previous height so content doesn't jump.
        for row in invalidated { rows[row.index] = .init(height: row.height, isPending: true) }
        engine.reset(rows)
        geometryGeneration &+= 1
    }

    func appendRows(count: Int) {
        engine.append(contentsOf: rows(for: listView.items[(listView.items.count - count)...]))
    }

    private func rows(for items: ArraySlice<Item>) -> [ListLayoutEngine.Row] {
        let start = items.startIndex, measured = measured
        var rows: [ListLayoutEngine.Row]
        if let estimate = listView.uniformEstimatedHeight {
            rows = Array(repeating: .init(height: estimate, isPending: true), count: items.count)
            if measured.count >= items.count {
                for index in items.indices {
                    if let h = measured[items[index].id] { rows[index - start] = .init(height: h, isPending: false) }
                }
                return rows
            }
        } else if !measured.isEmpty, measured.count >= items.count {
            // Check measured heights before estimatedHeight(for:) to skip conditional predicates.
            return items.map { item in
                measured[item.id].map { .init(height: $0, isPending: false) }
                    ?? .init(height: listView.estimatedHeight(for: item), isPending: true)
            }
        } else {
            rows = items.map { .init(height: listView.estimatedHeight(for: $0), isPending: true) }
        }
        guard !measured.isEmpty else { return rows }
        let indexByID = listView.indexByID
        for (id, height) in measured {
            if let index = indexByID[id], items.indices.contains(index) {
                rows[index - start] = .init(height: height, isPending: false)
            }
        }
        return rows
    }

    func invalidateHeights(for identifiers: some Sequence<Item.ID>) {
        for id in identifiers {
            measured.removeValue(forKey: id)
            if let index = listView.index(of: id) { engine.invalidate(at: index) }
        }
    }

    func invalidateAll() {
        measured.removeAll()
        engine.invalidateAll()
    }

    func prepareForLayout() {
        let width = listView.bounds.width
        guard width != contentWidth else { return }
        contentWidth = width
        geometryGeneration &+= 1
        guard engine.count > 0, !measured.isEmpty else { return }
        measured.removeAll(keepingCapacity: true)
        engine.invalidateAll()
        listView.lastWidthChangeAt = CACurrentMediaTime()
    }

    private struct Anchor {
        var index: Int
        /// Straddling top row with only empty space below: shrink is absorbed, growth stays visible.
        var bottomStraddler: Int?
    }

    private func anchor(in rect: CGRect) -> Anchor {
        let indices = indices(intersecting: rect)
        guard let first = indices.first else { return .init(index: indices.lowerBound) }
        let top = engine.offset(at: first)
        guard top < rect.minY, top + engine.height(at: first) < rect.maxY else { return .init(index: first) }
        let next = first + 1
        return .init(index: next, bottomStraddler: next < indices.upperBound ? nil : first)
    }

    func measureRows(intersecting rect: CGRect, anchoredAt viewport: CGRect) -> CGFloat {
        guard engine.hasPendingRows else { return 0 }
        var offsetDelta: CGFloat = 0
        // Captured once before mutations so viewport doesn't shift the anchor upward.
        let anchor = anchor(in: viewport)
        while true {
            let indices = indices(intersecting: rect.offsetBy(dx: 0, dy: offsetDelta))
            guard engine.pendingCount(in: indices) > 0 else { return offsetDelta }
            for index in indices where engine.isPending(at: index) {
                guard engine.offset(at: index) < rect.maxY + offsetDelta else { break }
                offsetDelta += measure(at: index, anchor: anchor, willMount: true).offsetDelta
            }
        }
    }

    func measureRows(filling height: CGFloat, before anchorIndex: Int) -> CGFloat {
        guard height > 0, anchorIndex > 0, engine.hasPendingRows else { return 0 }
        let limit = min(anchorIndex, engine.count)
        guard engine.pendingCount(in: 0 ..< limit) > 0 else { return 0 }
        var offsetDelta: CGFloat = 0
        settle(from: limit - 1, step: -1, budget: height, anchor: Anchor(index: anchorIndex), offsetDelta: &offsetDelta)
        return offsetDelta
    }

    func measureRows(around index: Int, at position: ListRowPosition, filling height: CGFloat, anchoredAt viewport: CGRect) -> CGFloat {
        guard index >= 0, index < engine.count else { return 0 }
        let anchor = anchor(in: viewport)
        var offsetDelta: CGFloat = 0
        let room = height - settle(index, anchor: anchor, offsetDelta: &offsetDelta)
        let (above, below): (CGFloat, CGFloat) = switch position {
        case .bottom: (room, 0)
        case .top, .nearest: (0, room)
        case .middle: (room / 2, room / 2)
        }
        settle(from: index - 1, step: -1, budget: above, anchor: anchor, offsetDelta: &offsetDelta)
        settle(from: index + 1, step: 1, budget: below, anchor: anchor, offsetDelta: &offsetDelta)
        return offsetDelta
    }

    func measureRow(at index: Int, anchoredAt viewport: CGRect) -> (offsetDelta: CGFloat, heightChanged: Bool) {
        guard index >= 0, index < engine.count, engine.isPending(at: index) else { return (0, false) }
        return measure(at: index, anchor: anchor(in: viewport), willMount: true)
    }

    @discardableResult
    func drainPendingRows(intersecting rect: CGRect, anchoredAt viewport: CGRect, deadline: CFTimeInterval) -> (offsetDelta: CGFloat, heightChanged: Bool) {
        guard engine.hasPendingRows else { return (0, false) }
        let anchor = anchor(in: viewport)
        var offsetDelta: CGFloat = 0, heightChanged = false, now = CACurrentMediaTime()
        while now < deadline, let next = engine.nextPending(near: anchor.index) {
            let top = engine.offset(at: next)
            let result = measure(at: next, anchor: anchor, willMount: top < rect.maxY && top + engine.height(at: next) > rect.minY)
            offsetDelta += result.offsetDelta
            heightChanged = heightChanged || result.heightChanged
            let finished = CACurrentMediaTime()
            if finished - now > Self.slowRowThreshold {
                Self.log.warning("Row \(next) took \((finished - now) * 1000, format: .fixed(precision: 1))ms to measure, over the \(Self.slowRowThreshold * 1000, format: .fixed(precision: 0))ms frame budget. Cache the expensive part of the height calculation.")
            }
            now = finished
        }
        return (offsetDelta, heightChanged)
    }

    private func settle(from start: Int, step: Int, budget: CGFloat, anchor: Anchor, offsetDelta: inout CGFloat) {
        var remaining = budget, index = start
        while index >= 0, index < engine.count, remaining > 0 {
            remaining -= settle(index, anchor: anchor, offsetDelta: &offsetDelta)
            index += step
        }
    }

    private func settle(_ index: Int, anchor: Anchor, offsetDelta: inout CGFloat) -> CGFloat {
        if engine.isPending(at: index) {
            offsetDelta += measure(at: index, anchor: anchor, willMount: true).offsetDelta
        }
        return engine.height(at: index)
    }

    private func measure(at index: Int, anchor: Anchor, willMount: Bool) -> (offsetDelta: CGFloat, heightChanged: Bool) {
        let previousHeight = engine.height(at: index)
        measurementCount &+= 1
        guard index < listView.items.count, let height = listView.measuredHeight(at: index, willMount: willMount) else {
            // Settle unanswerable rows at their estimate so callers don't spin forever.
            engine.setHeight(previousHeight, at: index)
            return (0, false)
        }
        let changed = engine.setHeight(height, at: index)
        let normalizedHeight = engine.height(at: index)
        measured[listView.items[index].id] = normalizedHeight
        if changed { geometryGeneration &+= 1 }
        guard changed, index < anchor.index else { return (0, changed) }
        let delta = normalizedHeight - previousHeight
        // Only absorb bottom-straddler shrink; its growth extends into visible empty space.
        return (index == anchor.bottomStraddler && delta > 0) ? (0, changed) : (delta, changed)
    }
}

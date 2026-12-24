//
//  ListViewDocumentedInvariantsTests.swift
//  ListViewKit
//
//  Executable tests for behavioral, API, default-value, physics, and lifecycle
//  invariants documented across README.md, DESIGN.md, and DESIGN-SCROLL-SPRING.md.
//

import CoreGraphics
import Foundation
import QuartzCore
import Testing
@testable import ListViewKit

#if canImport(UIKit)
    import UIKit
    private typealias PlatformView = UIView
#elseif canImport(AppKit)
    import AppKit
    private typealias PlatformView = NSView
#endif

// MARK: - Fixtures

private struct InvariantItem: Identifiable, Hashable {
    let id: Int
    var text: String = ""
    var tag: Int = 0
}

@MainActor
private final class LifecycleRow: ListRowView {
    var prepareForReuseCount = 0
    var configureCount = 0
    var prepareCountAtFirstConfigure: Int?
    var configuredText: String?
    var configuredIndices: [Int] = []

    override func prepareForReuse() {
        super.prepareForReuse()
        prepareForReuseCount += 1
        configuredText = nil
    }
}

@MainActor
private final class FirstMatchRow: ListRowView {
    var configuredID: Int?
}

@MainActor
private final class SecondMatchRow: ListRowView {
    var configuredID: Int?
}

@MainActor
private final class FallbackRow: ListRowView {
    var configuredID: Int?
}

/// Deterministic Auto Layout self-sizing row that works identically on UIKit and AppKit.
@MainActor
private final class SelfSizingInvariantRow: ListRowView {
    private var heightConstraint: NSLayoutConstraint?
    var prepareForReuseCount = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        let box = PlatformView(frame: .zero)
        box.translatesAutoresizingMaskIntoConstraints = false
        addSubview(box)
        let height = box.heightAnchor.constraint(equalToConstant: 44)
        heightConstraint = height
        NSLayoutConstraint.activate([
            box.topAnchor.constraint(equalTo: topAnchor),
            box.bottomAnchor.constraint(equalTo: bottomAnchor),
            box.leadingAnchor.constraint(equalTo: leadingAnchor),
            box.trailingAnchor.constraint(equalTo: trailingAnchor),
            height,
        ])
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        prepareForReuseCount += 1
    }

    func setDesiredHeight(_ value: CGFloat) {
        heightConstraint?.constant = value
    }
}

/// Minimal conforming animator verifying every protocol extension default.
private struct MinimalNoOpAnimator: ListRowAnimator {}

/// Spy animator capturing contexts and lifecycle callbacks.
private struct RecordingAnimator: ListRowAnimator {
    final class Log {
        var willUpdateContexts: [ListAnimatorContext] = []
        var updateCalls = 0
        var rebasedDeltas: [CGFloat] = []
        var resetCount = 0
    }

    let log = Log()
    var displacement: CGFloat = 0
    var claimedMaximum: CGFloat = 0
    var keepTicking = false

    var wantsNextFrame: Bool { keepTicking }
    var maximumDisplacement: CGFloat { claimedMaximum }

    mutating func willUpdate(_ context: ListAnimatorContext) {
        log.willUpdateContexts.append(context)
    }

    @MainActor
    func update(row: ListRowView, at _: Int, frame _: CGRect, in _: ListAnimatorContext) {
        log.updateCalls += 1
        row.setPresentationOffset(displacement)
    }

    mutating func rebase(byContentOffset delta: CGFloat) {
        log.rebasedDeltas.append(delta)
    }

    mutating func reset() {
        log.resetCount += 1
    }
}

private struct ReentrantApplyAnimator: ListRowAnimator {
    final class State {
        weak var listView: ListView<InvariantItem>?
        var didMutate = false
        var activeUpdateDepth = 0
        var deepestUpdateDepth = 0
    }

    let state = State()
    var maximumDisplacement: CGFloat { 12 }

    @MainActor
    func update(row: ListRowView, at _: Int, frame _: CGRect, in _: ListAnimatorContext) {
        state.activeUpdateDepth += 1
        state.deepestUpdateDepth = max(state.deepestUpdateDepth, state.activeUpdateDepth)
        defer { state.activeUpdateDepth -= 1 }
        row.setPresentationOffset(12)
        guard !state.didMutate, let listView = state.listView else { return }
        state.didMutate = true
        listView.apply(listView.content + [InvariantItem(id: 99_999)])
    }
}

#if canImport(AppKit) && !targetEnvironment(macCatalyst)
    private class GenericAppKitListSubclass<Element: Identifiable & Hashable & SendableMetatype>: ListView<Element> {
        var layoutContentCalls = 0
        var windowDidChangeCalls = 0
        var hitTestCalls = 0

        override func layoutContent() {
            layoutContentCalls += 1
            super.layoutContent()
        }

        override func windowDidChange() {
            windowDidChangeCalls += 1
            super.windowDidChange()
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            hitTestCalls += 1
            return super.hitTest(point)
        }
    }
#endif

// MARK: - Helpers

@MainActor
private func forceLayout<Item>(_ listView: ListView<Item>) {
    #if canImport(UIKit)
        listView.setNeedsLayout()
        listView.layoutIfNeeded()
    #elseif canImport(AppKit)
        listView.needsLayout = true
        listView.layoutSubtreeIfNeeded()
    #endif
}

@MainActor
private func drainPending<Item>(_ listView: ListView<Item>) {
    forceLayout(listView)
    for _ in 0 ..< 200 where listView.rowLayout.hasPendingRows {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    forceLayout(listView)
}

@MainActor
private func makeBaseListView(
    frame: CGRect = CGRect(x: 0, y: 0, width: 320, height: 240)
) -> ListView<InvariantItem> {
    let listView = ListView<InvariantItem>(frame: frame)
    #if canImport(UIKit)
        listView.contentInsetAdjustmentBehavior = .never
    #endif
    return listView
}

#if canImport(UIKit) && !targetEnvironment(macCatalyst)
    @MainActor
    private func hostInWindow<Item>(_ listView: ListView<Item>) -> UIWindow {
        let window = UIWindow(frame: listView.bounds)
        listView.contentInsetAdjustmentBehavior = .never
        window.addSubview(listView)
        return window
    }

    @MainActor
    private func removeFromWindow<Item>(_ listView: ListView<Item>, window _: UIWindow) {
        listView.removeFromSuperview()
    }
#elseif canImport(AppKit) && !targetEnvironment(macCatalyst)
    @MainActor
    private func hostInWindow<Item>(_ listView: ListView<Item>) -> NSWindow {
        let window = NSWindow(
            contentRect: listView.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = listView
        return window
    }

    @MainActor
    private func removeFromWindow<Item>(_: ListView<Item>, window: NSWindow) {
        window.contentView = nil
    }
#endif

// MARK: - Documented Invariants Suite

@Suite(.serialized)
@MainActor
struct ListViewDocumentedInvariantsTests {
    // MARK: - Default property values

    @Test("Documented default property values on ListView and ListBouncyAnimator")
    func documentedDefaults() {
        let listView = ListView<InvariantItem>()
        #expect(listView.estimatedRowHeight == 44)
        #expect(listView.maintainsVisibleContentPosition == false)
        #expect(listView.preparationRange == .none)
        #expect(listView.rowAnimator == nil)
        #if os(tvOS)
            // UIKit's own default, which the list leaves alone; on tvOS that is no indicator.
            #expect(listView.showsVerticalScrollIndicator == UIScrollView().showsVerticalScrollIndicator)
        #else
            #expect(listView.showsVerticalScrollIndicator == true)
        #endif
        #expect(listView.topInset == 0)
        #expect(listView.bottomInset == 0)
        #expect(ListView<InvariantItem>.sliceBudget == 0.002)

        let bouncy = ListBouncyAnimator()
        #expect(bouncy.damping == ListBouncyAnimator.BounceStyle.subtle.damping)
        #expect(bouncy.frequency == ListBouncyAnimator.BounceStyle.subtle.frequency)
        #expect(bouncy.damping == 0.8)
        #expect(bouncy.frequency == 2)
        #expect(bouncy.maximumDisplacement == 200)
        #expect(bouncy.wantsNextFrame == false)
    }

    // MARK: - prepareForReuse lifecycle

    @Test("prepareForReuse runs before first configure, skips in-place reconfigure, and runs on reuse")
    func prepareForReuseLifecycleContract() throws {
        let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        listView.rows {
            ListRow(LifecycleRow.self)
                .height { _, _ in 50 }
                .configure { row, item, context in
                    row.configureCount += 1
                    if row.prepareCountAtFirstConfigure == nil {
                        row.prepareCountAtFirstConfigure = row.prepareForReuseCount
                    }
                    row.configuredText = item.text
                    row.configuredIndices.append(context.index)
                }
        }

        listView.apply((0 ..< 40).map { InvariantItem(id: $0, text: "v0-\($0)") })
        forceLayout(listView)

        let row0 = try #require(listView.rowView(for: 0) as? LifecycleRow)
        #expect(row0.prepareCountAtFirstConfigure == 1)
        #expect(row0.prepareForReuseCount == 1)
        #expect(row0.configuredText == "v0-0")

        // In-place update skips prepareForReuse.
        let updated = listView.update(InvariantItem(id: 0, text: "v1-0"))
        #expect(updated)
        #expect(listView.rowView(for: 0) === row0)
        #expect(row0.prepareForReuseCount == 1)
        #expect(row0.configuredText == "v1-0")

        // In-place apply change skips prepareForReuse.
        var next = listView.content
        next[0] = InvariantItem(id: 0, text: "v2-0")
        listView.apply(next)
        #expect(listView.rowView(for: 0) === row0)
        #expect(row0.prepareForReuseCount == 1)
        #expect(row0.configuredText == "v2-0")

        // Recycling and remounting runs prepareForReuse again.
        listView.setContentOffset(CGPoint(x: 0, y: 1500), animated: false)
        forceLayout(listView)
        #expect(listView.rowView(for: 0) == nil)

        listView.setContentOffset(.zero, animated: false)
        forceLayout(listView)
        let remounted = try #require(listView.rowView(for: 0) as? LifecycleRow)
        #expect(remounted.prepareForReuseCount >= 2)
        #expect(remounted.configuredText == "v2-0")
    }

    // MARK: - Registration order (first-match wins)

    @Test("ListRow registrations evaluate in declaration order and first match wins")
    func firstMatchingRegistrationWins() throws {
        let listView = makeBaseListView()
        listView.rows {
            ListRow(FirstMatchRow.self)
                .when { $0.tag >= 1 }
                .height { _, _ in 70 }
                .configure { row, item, _ in row.configuredID = item.id }
            ListRow(SecondMatchRow.self)
                .when { $0.tag >= 0 }
                .height { _, _ in 50 }
                .configure { row, item, _ in row.configuredID = item.id }
            ListRow(FallbackRow.self)
                .height { _, _ in 30 }
                .configure { row, item, _ in row.configuredID = item.id }
        }

        listView.apply([
            InvariantItem(id: 0, tag: 2), // matches all three -> FirstMatchRow
            InvariantItem(id: 1, tag: 0), // matches second + fallback -> SecondMatchRow
            InvariantItem(id: 2, tag: -1), // matches fallback only -> FallbackRow
        ])
        forceLayout(listView)

        #expect(listView.rowView(for: 0) is FirstMatchRow)
        #expect(listView.rowView(for: 1) is SecondMatchRow)
        #expect(listView.rowView(for: 2) is FallbackRow)
        #expect(listView.rectForRow(at: 0).height == 70)
        #expect(listView.rectForRow(at: 1).height == 50)
        #expect(listView.rectForRow(at: 2).height == 30)

        // Changing tag switches registration and swaps the mounted view type.
        listView.apply([
            InvariantItem(id: 0, tag: -1),
            InvariantItem(id: 1, tag: 2),
            InvariantItem(id: 2, tag: 0),
        ])
        forceLayout(listView)

        #expect(listView.rowView(for: 0) is FallbackRow)
        #expect(listView.rowView(for: 1) is FirstMatchRow)
        #expect(listView.rowView(for: 2) is SecondMatchRow)
    }

    // MARK: - Self-sizing prototype pipeline & context.purpose

    @Test("Self-sizing uses one hidden prototype with .measurement purpose, displays with .display, and cleans up on rows{}")
    func selfSizingPrototypeAndContextPurpose() throws {
        let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        var measurementRows: [ObjectIdentifier] = []
        var displayPurposes: [Int: [ListRowPurpose]] = [:]
        var measurementPurposes: [Int: [ListRowPurpose]] = [:]

        listView.rows {
            ListRow(SelfSizingInvariantRow.self)
                .estimatedHeight(40)
                .configure { row, item, context in
                    row.setDesiredHeight(CGFloat(40 + item.id * 20))
                    switch context.purpose {
                    case .measurement:
                        measurementRows.append(ObjectIdentifier(row))
                        measurementPurposes[item.id, default: []].append(context.purpose)
                    case .display:
                        displayPurposes[item.id, default: []].append(context.purpose)
                    }
                }
        }

        listView.apply([
            InvariantItem(id: 0, text: "a"),
            InvariantItem(id: 1, text: "b"),
            InvariantItem(id: 2, text: "c"),
        ])
        forceLayout(listView)

        // Auto Layout measured distinct heights from the prototype.
        #expect(listView.rectForRow(at: 0).height == 40)
        #expect(listView.rectForRow(at: 1).height == 60)
        #expect(listView.rectForRow(at: 2).height == 80)

        // Exactly one hidden prototype instance was reused across all 3 measurements.
        #expect(Set(measurementRows).count == 1)
        #expect(measurementPurposes[0] == [.measurement])
        #expect(measurementPurposes[1] == [.measurement])
        #expect(measurementPurposes[2] == [.measurement])

        // Mounted rows were configured with .display.
        #expect(displayPurposes[0] == [.display])
        #expect(displayPurposes[1] == [.display])
        #expect(displayPurposes[2] == [.display])

        // Verify hidden prototype vs frame-driven displayed rows.
        let hiddenPrototypes = listView.subviews.compactMap { $0 as? SelfSizingInvariantRow }.filter(\.isHidden)
        #expect(hiddenPrototypes.count == 1)
        let prototype = try #require(hiddenPrototypes.first)
        #expect(prototype.translatesAutoresizingMaskIntoConstraints == false)
        #expect(prototype.prepareForReuseCount >= 3)

        let mounted = Set(listView.visibleRowViews.map(ObjectIdentifier.init))
        for row in listView.visibleRowViews {
            #expect(row.translatesAutoresizingMaskIntoConstraints == true)
            #expect(row.isHidden == false)
        }
        // ListView must never install explicit Auto Layout constraints referencing mounted displayed rows
        // (ignoring synthesized NSAutoresizingMaskLayoutConstraint generated by translatesAutoresizingMaskIntoConstraints).
        for constraint in listView.constraints where type(of: constraint) == NSLayoutConstraint.self {
            if let first = constraint.firstItem as? ListRowView {
                #expect(!mounted.contains(ObjectIdentifier(first)))
            }
            if let second = constraint.secondItem as? ListRowView {
                #expect(!mounted.contains(ObjectIdentifier(second)))
            }
        }

        // In-place update also delivers .display to mounted row.
        listView.update(InvariantItem(id: 1, text: "b-updated"))
        forceLayout(listView)
        #expect(displayPurposes[1]?.last == .display)
        #expect((displayPurposes[1]?.count ?? 0) >= 2)

        // Re-declaring rows {} removes the old prototype from superview.
        listView.rows {
            ListRow(ListRowView.self)
                .height { _, _ in 44 }
                .configure { _, _, _ in }
        }
        #expect(prototype.superview == nil)
        #expect(listView.subviews.contains(where: { $0 === prototype }) == false)
    }

    @Test("Explicit height closure receives context.purpose == .measurement and configure receives .display")
    func explicitHeightClosureContextPurpose() {
        let listView = makeBaseListView()
        var heightPurposes: [ListRowPurpose] = []
        var configurePurposes: [ListRowPurpose] = []

        listView.rows {
            ListRow(ListRowView.self)
                .height { _, context in
                    heightPurposes.append(context.purpose)
                    return 50
                }
                .configure { _, _, context in
                    configurePurposes.append(context.purpose)
                }
        }

        listView.apply([InvariantItem(id: 0), InvariantItem(id: 1)])
        forceLayout(listView)

        #expect(!heightPurposes.isEmpty)
        #expect(heightPurposes.allSatisfy { $0 == .measurement })
        #expect(!configurePurposes.isEmpty)
        #expect(configurePurposes.allSatisfy { $0 == .display })
    }

    // MARK: - heightDependsOnIndex on move (closure & self-sizing)

    @Test("Moved unchanged item caches height unless heightDependsOnIndex is declared (closure and self-sizing)")
    func heightDependsOnIndexMoveContract() {
        // 1. Closure sizing without heightDependsOnIndex -> cached height kept on move.
        let cachedList = makeBaseListView()
        var cachedMeasureCount = 0
        cachedList.rows {
            ListRow(LifecycleRow.self)
                .height { _, context in
                    cachedMeasureCount += 1
                    return context.index == 0 ? 100 : 40
                }
                .configure { row, _, context in
                    row.configuredIndices.append(context.index)
                }
        }
        let items = [InvariantItem(id: 10), InvariantItem(id: 20)]
        cachedList.apply(items)
        forceLayout(cachedList)
        #expect(cachedList.rectForRow(with: 10).height == 100)
        #expect(cachedList.rectForRow(with: 20).height == 40)
        let measuresBeforeMove = cachedMeasureCount

        cachedList.apply([items[1], items[0]])
        forceLayout(cachedList)
        #expect(cachedMeasureCount == measuresBeforeMove)
        #expect(cachedList.rectForRow(with: 10).height == 100)
        #expect(cachedList.rectForRow(with: 20).height == 40)
        // Mounted rows still reconfigured with their new index.
        #expect((cachedList.rowView(for: 10) as? LifecycleRow)?.configuredIndices.last == 1)
        #expect((cachedList.rowView(for: 20) as? LifecycleRow)?.configuredIndices.last == 0)

        // 2. Self-sizing WITH heightDependsOnIndex -> remeasured when moved.
        let selfSizingList = makeBaseListView()
        selfSizingList.rows {
            ListRow(SelfSizingInvariantRow.self)
                .heightDependsOnIndex()
                .configure { row, _, context in
                    row.setDesiredHeight(context.index == 0 ? 110 : 45)
                }
        }
        selfSizingList.apply(items)
        forceLayout(selfSizingList)
        #expect(selfSizingList.rectForRow(with: 10).height == 110)
        #expect(selfSizingList.rectForRow(with: 20).height == 45)

        selfSizingList.apply([items[1], items[0]])
        forceLayout(selfSizingList)
        #expect(selfSizingList.rectForRow(with: 20).height == 110)
        #expect(selfSizingList.rectForRow(with: 10).height == 45)
    }

    // MARK: - Pending estimate immutability, slice budget & drain convergence

    @Test("Already-seeded pending rows keep their estimate when other rows are measured or estimatedRowHeight changes")
    func pendingRowEstimateDoesNotDrift() {
        let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 100))
        listView.estimatedRowHeight = 44
        listView.rows {
            ListRow(ListRowView.self)
                .height { item, _ in item.id < 5 ? 120 : 80 }
                .configure { _, _, _ in }
        }
        listView.apply((0 ..< 50).map { InvariantItem(id: $0) })
        forceLayout(listView)

        // Row 40 is still pending at the original 44pt estimate even though row 0 measured at 120pt.
        #expect(listView.rowLayout.isPending(at: 40) == true)
        let heightBefore = listView.rectForRow(at: 40).height
        let originBefore = listView.rectForRow(at: 40).minY
        #expect(heightBefore == 44)

        // Mutating estimatedRowHeight must not retroactively rewrite already-seeded pending rows.
        listView.estimatedRowHeight = 99
        #expect(listView.rectForRow(at: 40).height == 44)
        #expect(listView.rectForRow(at: 40).minY == originBefore)
    }

    @Test("Slice drain respects the 2ms wall-clock budget and unschedules once pendingCount reaches zero")
    func sliceDrainBudgetAndConvergence() {
        let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 100))
        var stallOffscreen = true
        listView.rows {
            ListRow(ListRowView.self)
                .height { item, _ in
                    if stallOffscreen, item.id >= 5 {
                        let deadline = CACurrentMediaTime() + 0.003
                        while CACurrentMediaTime() < deadline {}
                    }
                    return 50
                }
                .configure { _, _, _ in }
        }
        listView.apply((0 ..< 40).map { InvariantItem(id: $0) })
        forceLayout(listView)
        #expect(listView.rowLayout.pendingRowCount > 30)

        // A single 2ms drain budget must stop early instead of measuring all remaining rows.
        let pendingBefore = listView.rowLayout.pendingRowCount
        _ = listView.rowLayout.drainPendingRows(
            intersecting: listView.preparationRect,
            anchoredAt: listView.viewportRect,
            deadline: CACurrentMediaTime() + ListView<InvariantItem>.sliceBudget
        )
        #expect(listView.rowLayout.pendingRowCount < pendingBefore)
        #expect(listView.rowLayout.hasPendingRows == true)

        // Once fast, draining converges to 0 pending rows and leaves no slice drain scheduled.
        stallOffscreen = false
        drainPending(listView)
        #expect(listView.rowLayout.pendingRowCount == 0)
        #expect(listView.isSliceDrainScheduled == false)
    }

    // MARK: - Anchor selection & targeted invalidation / append / update (cross-platform)

    @Test("A single row spanning past both top and bottom viewport edges anchors on itself")
    func viewportCoveringSingleRowAnchorsOnItself() {
        let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        var tallRowHeight: CGFloat = 600
        listView.rows {
            ListRow(ListRowView.self)
                .height { item, _ in item.id == 1 ? tallRowHeight : 50 }
                .configure { _, _, _ in }
        }
        listView.apply((0 ..< 5).map { InvariantItem(id: $0) })
        drainPending(listView)

        // Row 1 occupies 50..<650; viewport 200..<400 sits strictly inside row 1.
        listView.setContentOffset(CGPoint(x: 0, y: 200), animated: false)
        forceLayout(listView)
        #expect(listView.indicesForVisibleRows == [1])

        // Changing row 1's height must keep contentOffset stationary (no upward compensation).
        tallRowHeight = 450
        listView.invalidateLayout(forRowWith: 1)
        forceLayout(listView)
        #expect(listView.contentOffset.y == 200)
        #expect(listView.rectForRow(at: 1).height == 450)
    }

    @Test("append, update, and invalidateLayout(forRowWith:) isolate measurement to targeted rows")
    func targetedMutationsIsolateMeasurements() {
        let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        var measuredIDs: [Int] = []
        var overrides: [Int: CGFloat] = [:]

        listView.rows {
            ListRow(ListRowView.self)
                .height { item, _ in
                    measuredIDs.append(item.id)
                    return overrides[item.id] ?? 50
                }
                .configure { _, _, _ in }
        }

        listView.apply((0 ..< 4).map { InvariantItem(id: $0) })
        drainPending(listView)
        measuredIDs.removeAll()

        // append does not remeasure existing rows.
        listView.append(InvariantItem(id: 4))
        drainPending(listView)
        #expect(measuredIDs == [4])
        measuredIDs.removeAll()

        // update remeasures only the updated row.
        overrides[2] = 90
        listView.update(InvariantItem(id: 2, text: "changed"))
        forceLayout(listView)
        #expect(measuredIDs == [2])
        #expect(listView.rectForRow(at: 2).height == 90)
        measuredIDs.removeAll()

        // invalidateLayout(forRowWith:) remeasures only that row.
        overrides[1] = 75
        listView.invalidateLayout(forRowWith: 1)
        forceLayout(listView)
        #expect(measuredIDs == [1])
        #expect(listView.rectForRow(at: 1).height == 75)
    }

    @Test("Measuring a pending row in the upper overscan band above viewportRect compensates contentOffset")
    func upperOverscanMeasurementCompensatesViewportAnchor() throws {
        let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        listView.reducedMotionOverride = false
        listView.estimatedRowHeight = 44
        listView.rows {
            ListRow(ListRowView.self)
                .height { _, _ in 80 }
                .configure { _, _, _ in }
        }

        listView.apply((0 ..< 40).map { InvariantItem(id: $0) })
        forceLayout(listView)

        // Jump down without draining so rows just above the viewport remain pending at 44pt.
        listView.setContentOffset(CGPoint(x: 0, y: 1000), animated: false)
        forceLayout(listView)

        let anchorIndex = try #require(listView.indicesForVisibleRows.first)
        #expect(anchorIndex >= 3)
        #expect(listView.rowLayout.isPending(at: anchorIndex - 1) == true)

        let anchorScreenYBefore = listView.rectForRow(at: anchorIndex).minY - listView.contentOffset.y
        let offsetBefore = listView.contentOffset.y

        // Installing an animator widens mountRect into the pending band above viewportRect.
        var animator = RecordingAnimator()
        animator.claimedMaximum = 120
        listView.rowAnimator = animator
        forceLayout(listView)

        #expect(listView.rowLayout.isPending(at: anchorIndex - 1) == false)
        #expect(listView.contentOffset.y > offsetBefore)
        #expect(listView.rectForRow(at: anchorIndex).minY - listView.contentOffset.y == anchorScreenYBefore)
    }

    // MARK: - Scroller visibility & scroll interaction state

    @Test("showsVerticalScrollIndicator = false preserves full scrollable range")
    func hidingVerticalScrollIndicatorPreservesScrollRange() {
        let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        listView.showsVerticalScrollIndicator = false
        listView.rows {
            ListRow(ListRowView.self)
                .height { _, _ in 50 }
                .configure { _, _, _ in }
        }
        listView.apply((0 ..< 30).map { InvariantItem(id: $0) })
        drainPending(listView)

        #expect(listView.showsVerticalScrollIndicator == false)
        #expect(listView.maximumContentOffset.y == 1300)
        listView.setContentOffset(CGPoint(x: 0, y: 600), animated: false)
        #expect(listView.contentOffset.y == 600)
    }

    @Test("isUserInteractingWithScroll is false while a programmatic spring scroll is in flight")
    func programmaticScrollIsNotUserInteraction() {
        let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        listView.rows {
            ListRow(ListRowView.self)
                .height { _, _ in 50 }
                .configure { _, _, _ in }
        }
        listView.apply((0 ..< 60).map { InvariantItem(id: $0) })
        drainPending(listView)

        listView.scroll(to: CGPoint(x: 0, y: 1200), preserveVelocity: false)
        defer { listView.cancelCurrentScrolling() }

        #expect(listView.scrollingDisplayLink != nil)
        #expect(listView.isUserInteractingWithScroll == false)
        #expect(listView.isReaderHoldingScroll == false)
    }

    // MARK: - ListRowAnimator protocol defaults & contracts

    @Test("ListRowAnimator default extension methods are safe no-ops")
    func rowAnimatorNoOpDefaults() {
        var animator = MinimalNoOpAnimator()
        #expect(animator.wantsNextFrame == false)
        #expect(animator.maximumDisplacement == 0)

        let context = ListAnimatorContext(
            viewportRect: CGRect(x: 0, y: 0, width: 200, height: 400),
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 2000),
            interactionAnchorY: 400,
            scrollDelta: 20,
            deltaTime: 1.0 / 60.0,
            isUserInteracting: false
        )
        let row = ListRowView(frame: CGRect(x: 0, y: 0, width: 200, height: 44))
        animator.willUpdate(context)
        animator.update(row: row, at: 0, frame: row.placedFrame, in: context)
        animator.rebase(byContentOffset: 44)
        animator.reset()
        #expect(row.presentationOffset == 0)
    }

    @Test("maximumDisplacement clamps non-finite/negative to 0 and huge values to 1000")
    func maximumDisplacementClamping() {
        let listView = makeBaseListView()
        listView.reducedMotionOverride = false
        listView.rows {
            ListRow(ListRowView.self)
                .height { _, _ in 50 }
                .configure { _, _, _ in }
        }
        listView.apply((0 ..< 20).map { InvariantItem(id: $0) })
        forceLayout(listView)

        for (requested, expected): (CGFloat, CGFloat) in [
            (-50, 0),
            (.nan, 0),
            (.infinity, 0),
            (-.infinity, 0),
            (0, 0),
            (150, 150),
            (5_000, 1_000),
        ] {
            var animator = RecordingAnimator()
            animator.claimedMaximum = requested
            listView.rowAnimator = animator
            forceLayout(listView)
            #expect(listView.mountOverscan == expected)
        }
    }

    @Test("deltaTime passed to willUpdate is clamped to 1/30")
    func rowAnimatorDeltaTimeClamped() throws {
        let listView = makeBaseListView()
        listView.reducedMotionOverride = false
        listView.rows {
            ListRow(ListRowView.self)
                .height { _, _ in 50 }
                .configure { _, _, _ in }
        }
        listView.apply((0 ..< 20).map { InvariantItem(id: $0) })
        drainPending(listView)

        let animator = RecordingAnimator()
        listView.rowAnimator = animator
        forceLayout(listView)

        listView.tickRowAnimator(duration: 1.0)
        let last = try #require(animator.log.willUpdateContexts.last)
        #expect(last.deltaTime == 1.0 / 30.0)
    }

    @Test("Reduced motion drains scrollLedger so re-enabling produces zero displacement")
    func reducedMotionDrainsScrollLedger() {
        let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        listView.reducedMotionOverride = true
        listView.rows {
            ListRow(ListRowView.self)
                .height { _, _ in 50 }
                .configure { _, _, _ in }
        }
        listView.apply((0 ..< 60).map { InvariantItem(id: $0) })
        drainPending(listView)

        let animator = RecordingAnimator()
        listView.rowAnimator = animator
        forceLayout(listView)

        // Scroll while reduced motion is enabled.
        listView.contentOffset.y = 400
        forceLayout(listView)
        #expect(animator.log.willUpdateContexts.isEmpty)
        #expect(listView.scrollLedger.pending == 0)

        // Re-enabling motion without further scrolling must not spend the old travel.
        listView.reducedMotionOverride = false
        forceLayout(listView)
        #expect(animator.log.willUpdateContexts.isEmpty)
    }

    @Test("scrollToRow targets stationary placedFrame geometry while rows are displaced")
    func scrollToRowIgnoresPresentationDisplacement() {
        let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        listView.reducedMotionOverride = false
        listView.rows {
            ListRow(ListRowView.self)
                .height { _, _ in 50 }
                .configure { _, _, _ in }
        }
        listView.apply((0 ..< 40).map { InvariantItem(id: $0) })
        drainPending(listView)

        var animator = RecordingAnimator()
        animator.displacement = 75
        animator.claimedMaximum = 75
        listView.rowAnimator = animator
        forceLayout(listView)

        #expect(listView.visibleRowViews.allSatisfy { $0.presentationOffset == 75 })

        listView.scrollToRow(at: 10, at: .top, animated: false)
        #expect(listView.contentOffset.y == 500)
        #expect(listView.rectForRow(at: 10) == CGRect(x: 0, y: 500, width: 300, height: 50))
    }

    @Test("Rebasing, replacing, recycling, and reentrant apply obey ListRowAnimator contracts cross-platform")
    func rowAnimatorLifecycleAndReentrancyCrossPlatform() throws {
        let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        listView.reducedMotionOverride = false
        listView.rows {
            ListRow(ListRowView.self)
                .height { _, _ in 50 }
                .configure { _, _, _ in }
        }
        listView.apply((0 ..< 40).map { InvariantItem(id: $0) })
        drainPending(listView)

        var first = RecordingAnimator()
        first.displacement = 25
        first.claimedMaximum = 25
        listView.rowAnimator = first
        forceLayout(listView)

        // compensateScrollOffset rebases without triggering reset or travel.
        listView.compensateScrollOffset(by: 40)
        #expect(first.log.rebasedDeltas == [40])
        #expect(first.log.resetCount == 0)
        #expect(listView.scrollLedger.pending == 0)

        // Recycling clears presentationOffset (and UIKit transform).
        let recycled = try #require(listView.recycleRow(with: 0))
        #expect(recycled.presentationOffset == 0)
        #if canImport(UIKit)
            #expect(recycled.transform == .identity)
        #endif

        // Replacing or nil-ing resets the outgoing animator and clears mounted rows.
        listView.rowAnimator = nil
        #expect(first.log.resetCount == 1)
        #expect(listView.visibleRowViews.allSatisfy { $0.presentationOffset == 0 })

        // Reentrant apply inside update must not reenter applyRowAnimator/update.
        let reentrant = ReentrantApplyAnimator()
        reentrant.state.listView = listView
        listView.rowAnimator = reentrant
        forceLayout(listView)
        #expect(reentrant.state.didMutate == true)
        #expect(reentrant.state.deepestUpdateDepth == 1)
    }

    @Test("ScrollLedger excludes compensateScrollOffset, unanimated setContentOffset, and keepBottomAcrossResize")
    func scrollLedgerExclusionsCrossPlatform() {
        let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        listView.reducedMotionOverride = false
        listView.rows {
            ListRow(ListRowView.self)
                .height { _, _ in 50 }
                .configure { _, _, _ in }
        }
        listView.apply((0 ..< 40).map { InvariantItem(id: $0) })
        drainPending(listView)

        // Unanimated offset jump does not accrue travel.
        listView.setContentOffset(CGPoint(x: 0, y: 500), animated: false)
        listView.scrollLedger.accrue(offsetY: listView.contentOffset.y)
        #expect(listView.scrollLedger.consume() == 0)

        // Compensation does not accrue travel.
        listView.compensateScrollOffset(by: 80)
        listView.scrollLedger.accrue(offsetY: listView.contentOffset.y)
        #expect(listView.scrollLedger.consume() == 0)

        // Bottom-pinned resize via keepBottomAcrossResize does not accrue travel.
        listView.scrollToBottom(animated: false)
        forceLayout(listView)
        listView.scrollLedger.reset(offsetY: listView.contentOffset.y)

        listView.frame.size.height = 150
        forceLayout(listView)
        listView.scrollLedger.accrue(offsetY: listView.contentOffset.y)
        #expect(listView.scrollLedger.consume() == 0)
    }

    // MARK: - ListBouncyAnimator & SoftConstraint physics

    @Test("Underdamped attachment crossing zero displacement at speed stays active")
    func underdampedZeroCrossingStaysActive() throws {
        var animator = ListBouncyAnimator(damping: 0.2, frequency: 2)
        _ = animator.attach(at: 0, key: 1)

        // Seed near-zero displacement (<= 0.05) with significant velocity (> 0.5).
        animator.board.attachments[1]?.displacement = 0
        animator.board.attachments[1]?.velocity = 100

        let context = ListAnimatorContext(
            viewportRect: CGRect(x: 0, y: 0, width: 200, height: 400),
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 2000),
            interactionAnchorY: 400,
            scrollDelta: 0,
            deltaTime: 0.0001,
            isUserInteracting: false
        )
        animator.willUpdate(context)

        let attachment = try #require(animator.board.attachments[1])
        #expect(abs(attachment.displacement) <= 0.05)
        #expect(abs(attachment.velocity) > 0.5)
        #expect(animator.wantsNextFrame == true)
        #expect(attachment.displacement != 0)

        // Below both position and velocity thresholds -> snaps to exact zero.
        animator.board.attachments[1]?.displacement = 0.01
        animator.board.attachments[1]?.velocity = 0.1
        animator.willUpdate(context)
        let settled = try #require(animator.board.attachments[1])
        #expect(settled.displacement == 0)
        #expect(settled.velocity == 0)
        #expect(animator.wantsNextFrame == false)
    }

    @Test("Re-attaching a displaced attachment moves anchorY while preserving displacement")
    func bouncyReanchorPreservesDisplacement() throws {
        var animator = ListBouncyAnimator()
        _ = animator.attach(at: 100, key: 7)
        let context = ListAnimatorContext(
            viewportRect: CGRect(x: 0, y: 0, width: 200, height: 400),
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 2000),
            interactionAnchorY: 600,
            scrollDelta: 50,
            deltaTime: 0,
            isUserInteracting: false
        )
        animator.willUpdate(context)
        let displaced = animator.displacement(forKey: 7)
        #expect(displaced == 25)

        let preserved = animator.attach(at: 260, key: 7)
        #expect(preserved == displaced)
        let attachment = try #require(animator.board.attachments[7])
        #expect(attachment.anchorY == 260)
        #expect(attachment.displacement == displaced)
    }

    @Test("SoftConstraint.step matches Box2D semi-implicit recurrence and guards non-positive inputs")
    func softConstraintStepRecurrenceAndGuards() {
        // Non-positive dt or omega is a no-op.
        var pos: CGFloat = 50
        var vel: CGFloat = 12
        SoftConstraint.step(position: &pos, velocity: &vel, towards: 0, angularFrequency: 10, dampingRatio: 1, deltaTime: 0)
        #expect(pos == 50 && vel == 12)
        SoftConstraint.step(position: &pos, velocity: &vel, towards: 0, angularFrequency: 10, dampingRatio: 1, deltaTime: -0.01)
        #expect(pos == 50 && vel == 12)
        SoftConstraint.step(position: &pos, velocity: &vel, towards: 0, angularFrequency: 0, dampingRatio: 1, deltaTime: 1.0 / 60.0)
        #expect(pos == 50 && vel == 12)
        SoftConstraint.step(position: &pos, velocity: &vel, towards: 0, angularFrequency: -4, dampingRatio: 1, deltaTime: 1.0 / 60.0)
        #expect(pos == 50 && vel == 12)

        // Exact Box2D semi-implicit formula check.
        let dt: TimeInterval = 1.0 / 60.0
        let h = CGFloat(dt)
        let omega: CGFloat = 12
        let zeta: CGFloat = 0.7
        let target: CGFloat = 40
        pos = 100
        vel = 20

        let k = omega * omega
        let gamma = 1 / (h * (2 * zeta * omega + h * k))
        let bias = h * k * gamma * (pos - target)
        let expectedVel = vel + -(vel + bias) / (1 + gamma)
        let expectedPos = pos + h * expectedVel

        SoftConstraint.step(position: &pos, velocity: &vel, towards: target, angularFrequency: omega, dampingRatio: zeta, deltaTime: dt)
        #expect(abs(vel - expectedVel) < 1e-9)
        #expect(abs(pos - expectedPos) < 1e-9)
    }

    @Test("SoftSpring and SoftSpring2D converge and snap to exact target within threshold")
    func softSpringConvergence() {
        var spring = SoftSpring2D(angularFrequency: 16, dampingRatio: 1, threshold: 0.05)
        #expect(spring.completed == true)

        spring.setCurrent(.zero, vel: .zero)
        spring.setTarget(CGPoint(x: 10, y: 200))
        #expect(spring.completed == false)

        for _ in 0 ..< 300 where !spring.completed {
            spring.update(withDeltaTime: 1.0 / 120.0)
        }
        #expect(spring.completed == true)
        #expect(spring.x.value == 10 && spring.x.velocity == 0)
        #expect(spring.y.value == 200 && spring.y.velocity == 0)
    }

    // MARK: - Windowed display link lifecycle & weak deallocation

    #if !targetEnvironment(macCatalyst)
        @Test("Active rowAnimatorLink uses weak closure and window removal resets animator")
        func activeRowAnimatorLinkWeakAndWindowReset() {
            // 1. Window removal resets animator and drops link.
            let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
            listView.reducedMotionOverride = false
            listView.rows {
                ListRow(ListRowView.self)
                    .height { _, _ in 50 }
                    .configure { _, _, _ in }
            }
            listView.apply((0 ..< 40).map { InvariantItem(id: $0) })
            drainPending(listView)

            let window = hostInWindow(listView)
            var animator = RecordingAnimator()
            animator.displacement = 20
            animator.keepTicking = true
            listView.rowAnimator = animator
            forceLayout(listView)
            #expect(listView.rowAnimatorLink != nil)
            #expect(listView.rowAnimatorLink?.preferredFrameRateRange == .list)

            removeFromWindow(listView, window: window)
            #expect(listView.rowAnimatorLink == nil)
            #expect(animator.log.resetCount == 1)
            #expect(listView.visibleRowViews.allSatisfy { $0.presentationOffset == 0 })

            // 2. Releasing a windowed list with an active rowAnimatorLink does not leak it.
            weak var releasedList: ListView<InvariantItem>?
            autoreleasepool {
                let transient = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
                transient.reducedMotionOverride = false
                transient.rows {
                    ListRow(ListRowView.self)
                        .height { _, _ in 50 }
                        .configure { _, _, _ in }
                }
                transient.apply((0 ..< 10).map { InvariantItem(id: $0) })
                drainPending(transient)

                let transientWindow = hostInWindow(transient)
                var active = RecordingAnimator()
                active.keepTicking = true
                transient.rowAnimator = active
                forceLayout(transient)
                #expect(transient.rowAnimatorLink != nil)
                releasedList = transient
                withExtendedLifetime(transientWindow) {}
            }
            #expect(releasedList == nil)
        }
    #endif

    // MARK: - AppKit-specific parity checks

    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        @Test("Generic AppKit ListView subclass preserves isFlipped, layout, windowDidChange, and hitTest dispatch")
        func genericAppKitSubclassDispatch() {
            let listView = GenericAppKitListSubclass<InvariantItem>(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
            listView.rows {
                ListRow(ListRowView.self)
                    .height { _, _ in 50 }
                    .configure { _, _, _ in }
            }
            listView.apply([InvariantItem(id: 0), InvariantItem(id: 1)])

            #expect(listView.isFlipped == true)

            let layoutBefore = listView.layoutContentCalls
            listView.needsLayout = true
            listView.layoutSubtreeIfNeeded()
            #expect(listView.layoutContentCalls > layoutBefore)

            let windowCallsBefore = listView.windowDidChangeCalls
            let window = hostInWindow(listView)
            #expect(listView.windowDidChangeCalls == windowCallsBefore + 1)
            removeFromWindow(listView, window: window)
            #expect(listView.windowDidChangeCalls == windowCallsBefore + 2)

            let hitBefore = listView.hitTestCalls
            _ = listView.hitTest(NSPoint(x: 20, y: 20))
            #expect(listView.hitTestCalls == hitBefore + 1)
        }

        @Test("AppKit hitTest follows row presentation displacement")
        func appKitHitTestFollowsDisplacement() throws {
            let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
            let window = hostInWindow(listView)
            defer { removeFromWindow(listView, window: window) }

            listView.reducedMotionOverride = false
            listView.rows {
                ListRow(ListRowView.self)
                    .height { _, _ in 40 }
                    .configure { _, _, _ in }
            }
            listView.apply([InvariantItem(id: 0)])
            drainPending(listView)

            var animator = RecordingAnimator()
            animator.displacement = 60
            animator.claimedMaximum = 60
            listView.rowAnimator = animator
            forceLayout(listView)

            let row = try #require(listView.rowView(for: 0))
            #expect(row.placedFrame == CGRect(x: 0, y: 0, width: 300, height: 40))
            #expect(row.frame == CGRect(x: 0, y: 60, width: 300, height: 40))

            // Point in the displaced visual rect hits the row; point in vacated stationary rect misses it.
            let displacedPoint = listView.convert(NSPoint(x: 50, y: 80), to: listView.superview)
            let displacedHit = listView.hitTest(displacedPoint)
            #expect(displacedHit === row)
            let stationaryPoint = listView.convert(NSPoint(x: 50, y: 20), to: listView.superview)
            let stationaryHit = listView.hitTest(stationaryPoint)
            #expect(stationaryHit !== row)
        }

        @Test("ListAnimatorContext.isUserInteracting reflects direct hold only on AppKit")
        func appKitAnimatorContextIsUserInteracting() throws {
            let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
            listView.reducedMotionOverride = false
            listView.rows {
                ListRow(ListRowView.self)
                    .height { _, _ in 50 }
                    .configure { _, _, _ in }
            }
            listView.apply((0 ..< 40).map { InvariantItem(id: $0) })
            drainPending(listView)

            let animator = RecordingAnimator()
            listView.rowAnimator = animator
            forceLayout(listView)

            // Direct hold sets isUserInteracting == true.
            listView._isTracking = true
            listView.tickRowAnimator(duration: 1.0 / 60.0)
            #expect(try #require(animator.log.willUpdateContexts.last).isUserInteracting == true)

            // Release hold -> isUserInteracting == false (even while programmatic scroll runs).
            listView._isTracking = false
            listView.scroll(to: CGPoint(x: 0, y: 400), preserveVelocity: false)
            defer { listView.cancelCurrentScrolling() }
            listView.tickRowAnimator(duration: 1.0 / 60.0)
            #expect(try #require(animator.log.willUpdateContexts.last).isUserInteracting == false)
        }
    #endif

    // MARK: - Ablation-discovered recurring failure mode guards

    @Test("Unanimated scrollToBottom and scrollToRow measure destination rows lazily without measuring intervening rows")
    func unanimatedScrollDestinationMeasuresOnlyTargetViewport() {
        var measuredIDs: Set<Int> = []
        let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        listView.estimatedRowHeight = 50
        listView.rows {
            ListRow(ListRowView.self)
                .height { item, _ in
                    measuredIDs.insert(item.id)
                    return 60
                }
                .configure { _, _, _ in }
        }
        listView.apply((0 ..< 500).map { InvariantItem(id: $0) })
        forceLayout(listView)
        measuredIDs.removeAll()

        listView.scrollToBottom(animated: false)
        #expect(measuredIDs.contains(499))
        #expect(!measuredIDs.contains(250))
        #expect(measuredIDs.count < 20)
        #expect(listView.isScrolledToBottom())

        measuredIDs.removeAll()
        listView.scrollToRow(at: 200, at: .top, animated: false)
        #expect(measuredIDs.contains(200))
        #expect(!measuredIDs.contains(100))
        #expect(measuredIDs.count < 20)
        #expect(abs(listView.contentOffset.y - listView.rectForRow(at: 200).minY) < 0.5)
    }

    @Test("Animated programmatic scroll snaps to destination and clears link on window transition")
    func animatedScrollSnapsOnWindowTransition() {
        let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        listView.rows {
            ListRow(ListRowView.self)
                .height { _, _ in 50 }
                .configure { _, _, _ in }
        }
        listView.apply((0 ..< 40).map { InvariantItem(id: $0) })
        drainPending(listView)

        #if canImport(UIKit)
            #if targetEnvironment(macCatalyst)
                listView.scrollToBottom(animated: true)
                #expect(listView.scrollingDisplayLink != nil)
                listView.didMoveToWindow()
                #expect(listView.scrollingDisplayLink == nil)
                #expect(listView.isScrolledToBottom())
            #else
                let host = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
                host.addSubview(listView)
                listView.scrollToBottom(animated: true)
                #expect(listView.scrollingDisplayLink != nil)
                listView.removeFromSuperview()
                #expect(listView.scrollingDisplayLink == nil)
                #expect(listView.isScrolledToBottom())
            #endif
        #elseif canImport(AppKit)
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 300, height: 200),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.contentView = listView
            forceLayout(listView)
            listView.scrollToBottom(animated: true)
            #expect(listView.scrollingDisplayLink != nil)
            window.contentView = nil
            #expect(listView.scrollingDisplayLink == nil)
            #expect(listView.isScrolledToBottom())
        #endif
    }

    @Test("Incremental append preserves cached heights of existing rows without triggering a full rebuild")
    func incrementalAppendPreservesCachedHeightsWithoutRebuild() {
        var measureCounts: [Int: Int] = [:]
        let listView = makeBaseListView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        listView.rows {
            ListRow(ListRowView.self)
                .height { item, _ in
                    measureCounts[item.id, default: 0] += 1
                    return 50
                }
                .configure { _, _, _ in }
        }
        listView.apply((0 ..< 20).map { InvariantItem(id: $0) })
        drainPending(listView)
        let beforeCounts = measureCounts

        for nextID in 20 ..< 25 {
            listView.append(InvariantItem(id: nextID))
        }
        forceLayout(listView)

        for existingID in 0 ..< 20 {
            #expect(measureCounts[existingID] == beforeCounts[existingID])
        }
        #expect(listView.content.count == 25)
    }
}

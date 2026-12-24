//
//  Created by ktiays on 2025/1/14.
//  Copyright (c) 2025 ktiays. All rights reserved.
//

#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

/// A diffable, reusing list of `Item` with lazy measurement and incremental layout.
/// Subclasses overriding `open` lifecycle hooks must call `super` unless documented otherwise.
open class ListView<Item: Identifiable & Hashable & SendableMetatype>: ListScrollView {
    // Non-open members are marked `final` to preserve devirtualization on hot paths.
    private(set) final var items: [Item] = []
    final var indexByID: [Item.ID: Int] = [:]
    private final var registrations: [ListRowRegistration<Item>] = []
    final var hasAnyPrepareHandler = false
    final var hasUnconditionalRegistration = false
    private final var hasAnyHeightDependsOnIndex = false

    // Set in `init` rather than lazily because lazy initializers cannot reference a main-actor generic type.
    private(set) final var rowLayout: ListRowLayout<Item>!
    final var visibleRows: [Item.ID: (view: ListRowView, registration: Int)] = [:]
    final var reusePools: [[ListRowView]] = []
    typealias Prototype = (view: ListRowView, width: NSLayoutConstraint)
    private final var prototypes: [Int: Prototype] = [:]
    private final var rowsPendingRemoval: [ListRowView] = []
    private final var detachingRowsDepth = 0
    private final var mountsDeferredByDetach = false
    private final var poolGeneration = 0
    private final var rowsPendingSettle: [ListRowView] = []
    final var heldRows: [Item.ID: CFTimeInterval] = [:]
    private final var heldRowRelease: Timer?
    final var unfoldingRows: [Int: (clipped: Bool, count: Int)] = [:]

    /// Displaces rows on top of the layout while scrolling; ignored under reduced motion.
    public final var rowAnimator: (any ListRowAnimator)? {
        didSet {
            // Ignore in-place mutating writebacks while driving the current animator.
            guard !isDrivingRowAnimator else { return }
            rowAnimatorDidChange(from: oldValue)
        }
    }

    final var rowAnimatorLink: RowAnimatorDisplayLink?
    final var isDrivingRowAnimator = false
    final var mountOverscan: CGFloat = 0
    final var animatorTickCount: Int = 0
    final var reducedMotionOverride: Bool?
    final var rowAnimatorGripViewportY: CGFloat?

    /// How far past the viewport rows are prepared ahead of scrolling.
    public final var preparationRange: ListPreparationRange = .none {
        didSet {
            guard preparationRange != oldValue else { return }
            if !isPreparationEnabled { endPreparation() }
            else if oldValue.isEmpty { preparationReferenceOffsetY = contentOffset.y }
            requestLayout()
        }
    }

    final var preparationReach: (ahead: CGFloat, behind: CGFloat) = (0, 0)
    final var preparationBudget: (resting: CFTimeInterval, travelling: CFTimeInterval) = (0.004, 0.0015)
    final var layoutPassWorkedOnRows = false
    private final var layoutPassMountedRows = false
    final var isPreparationScheduled = false
    final var preparationWake: Timer?
    final var preparationPassCount: Int = 0
    final var preparedRowCount: Int = 0
    final var preparationChangedAt: [Item.ID: CFTimeInterval] = [:]
    final var preparationSlices: [Item.ID: Int] = [:]
    final var preparationReferenceOffsetY: CGFloat = 0
    final var preparationHeading: Int = 0
    final var preparationReverseTravel: CGFloat = 0
    final var lastPreparationTravelAt: CFTimeInterval = 0

    private(set) final var layoutContentDepth = 0
    final var deepestLayoutContentDepth = 0
    final var scrollDestination: ListScrollDestination<Item.ID>?
    final var isSliceDrainScheduled = false
    final var sliceDrainPassCount: Int = 0
    final var lastWidthChangeAt: CFTimeInterval = 0

    /// Default height assumed for unmeasured rows unless overridden by their registration.
    public final var estimatedRowHeight: CGFloat = 44
    /// Keeps on-screen rows stationary when rows are inserted or removed above the viewport.
    public final var maintainsVisibleContentPosition = false
    private final var appliedRowFramesGeneration: (layout: UInt64, inset: UInt64) = (0, 0)
    private final var insetGeneration: UInt64 = 0

    public final var topInset: CGFloat = 0 {
        didSet {
            if topInset != oldValue { insetGeneration &+= 1 }
            requestLayout()
        }
    }

    public final var bottomInset: CGFloat = 0 { didSet { requestLayout() } }

    override public init(frame: CGRect) {
        super.init(frame: frame)
        rowLayout = ListRowLayout(self)
        #if canImport(UIKit)
            alwaysBounceVertical = true
            clipsToBounds = true
        #elseif canImport(AppKit)
            layer?.masksToBounds = true
        #endif
    }

    public convenience init() { self.init(frame: .zero) }

    @available(*, unavailable)
    public required init?(coder _: NSCoder) { fatalError() }

    // MARK: - Rows

    /// Declares the row types this list displays, replacing previous registrations and measurements.
    open func rows(@ListRowsBuilder<Item> _ build: () -> [ListRowRegistration<Item>]) {
        registrations = build()
        precondition(!registrations.isEmpty, "A list needs at least one row type.")
        hasAnyPrepareHandler = registrations.contains { $0.prepare != nil }
        hasUnconditionalRegistration = registrations.contains { $0.matches == nil }
        hasAnyHeightDependsOnIndex = registrations.contains(where: \.heightDependsOnIndex)
        reusePools = .init(repeating: [], count: registrations.count)
        poolGeneration &+= 1
        for prototype in prototypes.values { prototype.view.removeFromSuperview() }
        prototypes.removeAll()
        reloadRowViews()
    }

    // MARK: - Content

    /// The items currently displayed.
    public final var content: [Item] { items }

    /// Replaces the content, animating the difference if requested.
    open func apply(_ newItems: [Item], animated: Bool = false) {
        let difference = ListDifference(from: items, to: newItems, indexByID: indexByID)
        guard !difference.isEmpty else { return }
        let isTailAppend = difference.isTailAppend(previousCount: items.count)
        let visiblePositions = maintainsVisibleContentPosition && !isTailAppend ? visibleRowPositions() : []

        // Snapshot before recycling: AppKit display() can trigger a layout pass that must see the old state.
        let leaving = animated ? prepareDisposals(of: difference.removed) : []
        detachRecycledRows { for identifier in difference.removed { recycleRow(with: identifier)?.removeFromSuperview() } }
        let departing = placeDisposals(leaving)

        let geometryBeforeApply = animated ? rowLayout.geometry : nil
        let previousIndexByID = indexByID, previousItems = items
        let previouslyMounted: Set<Item.ID> = animated ? Set(visibleRows.keys) : []

        items = newItems
        indexByID = difference.indexByID

        if isTailAppend { rowLayout.appendRows(count: difference.added.count) }
        else { rowLayout.reload(invalidating: difference.removed, difference.changed, movedRowsMeasuredByIndex(difference.moved)) }
        let offsetBeforeCompensation = contentOffset.y
        if !visiblePositions.isEmpty { holdVisibleContent(at: visiblePositions, previousItems: previousItems, previousIndexByID: previousIndexByID) }
        if animated || !visibleRows.isEmpty || layoutContentDepth > 0 { measureViewport() }
        let shift = animated ? contentOffset.y - offsetBeforeCompensation : 0
        if shift != 0 {
            for entry in visibleRows.values { setRowFrame(entry.view.placedFrame.offsetBy(dx: 0, dy: shift), on: entry.view, animated: false) }
            for (_, snapshot) in departing { placeView(snapshot.frame.offsetBy(dx: 0, dy: shift), on: snapshot) }
        }

        if !visibleRows.isEmpty {
            for identifier in difference.changed { reconfigureRow(with: identifier) }
        }
        notePreparationChanges(of: difference.changed)
        if !visibleRows.isEmpty, !difference.moved.isEmpty {
            for identifier in Array(visibleRows.keys) {
                guard let previousIndex = previousIndexByID[identifier], let index = indexByID[identifier],
                      previousIndex != index, previousItems[previousIndex] == items[index] else { continue }
                reconfigureRow(with: identifier)
            }
        }

        guard animated, let geometryBeforeApply else {
            if layoutContentDepth > 0 { prepareVisibleRows() }
            requestLayout()
            layoutNow()
            return
        }
        let previousGeometry = geometryBeforeApply.shifted(by: shift)
        prepareVisibleRows()
        let openingSeams = openingSeams(added: difference.added, previousItems: previousItems, previousIndexByID: previousIndexByID, previousGeometry: previousGeometry)
        var opening: [(view: ListRowView, mountID: Int, frame: CGRect)] = []
        var visibleAdded: [ListRowView] = []
        for identifier in difference.added {
            guard let view = visibleRows[identifier]?.view else { continue }
            visibleAdded.append(view)
            setAlpha(0, on: view, animated: false)
            guard let seamY = openingSeams[identifier] else { continue }
            let frame = view.placedFrame
            setRowFrame(CGRect(x: frame.minX, y: seamY, width: frame.width, height: 0), on: view, animated: false)
            beginUnfolding(view)
            opening.append((view, view.mountID, frame))
        }
        let unfolding = opening
        for (identifier, entry) in visibleRows where !previouslyMounted.contains(identifier) {
            guard let previousIndex = previousIndexByID[identifier],
                  let previousFrame = previousGeometry.frame(for: previousIndex) else { continue }
            setRowFrame(entryFrame(from: previousFrame, of: entry.view), on: entry.view, animated: false)
        }
        let hasMovingRows = visibleRows.contains { id, entry in
            indexByID[id].map { entry.view.placedFrame != rectForRow(at: $0) } ?? false
        }
        animatesContentSizeCorrection = true
        defer { animatesContentSizeCorrection = false }
        guard hasMovingRows || !visibleAdded.isEmpty || !departing.isEmpty else {
            // Pure off-screen change (e.g. prepend above viewport); skip hold so preparation stays active.
            updateVisibleRowFrames(animated: false)
            requestLayout()
            return
        }
        animateRowSlide(unfolding: unfolding.map { ($0.view, $0.frame) }, fadingIn: visibleAdded)
        if !unfolding.isEmpty {
            afterRowSlide { [weak self] in
                for row in unfolding { self?.endUnfolding(row.view, mountID: row.mountID) }
            }
        }
        guard !departing.isEmpty else { return }
        let closingSeams = closingSeams(removed: difference.removed, previousItems: previousItems, previousIndexByID: previousIndexByID, previousGeometry: previousGeometry)
        for (identifier, snapshot) in departing { finishDisposal(snapshot, toSeamAt: closingSeams[identifier]) }
    }

    private final func animateRowSlide(unfolding: [(view: ListRowView, frame: CGRect)], fadingIn: [ListRowView] = []) {
        holdMountedRows(for: listRowSlideDuration)
        withListAnimation {
            for row in unfolding {
                unfoldRow(to: row.frame, on: row.view)
                row.view.requestLayout()
            }
            self.updateVisibleRowFrames(animated: true)
            for view in fadingIn { self.setAlpha(1, on: view, animated: true) }
        } completion: { _ in
            MainActor.assumeIsolated { self.requestLayout() }
        }
    }

    private final func movedRowsMeasuredByIndex(_ moved: [Item.ID]) -> [Item.ID] {
        guard hasAnyHeightDependsOnIndex, !moved.isEmpty else { return [] }
        return moved.filter { identifier in
            guard let index = indexByID[identifier], let reg = registrationIndex(for: items[index]) else { return false }
            return registrations[reg].heightDependsOnIndex
        }
    }

    private final func entryFrame(from previousFrame: CGRect, of view: ListRowView) -> CGRect {
        let target = view.placedFrame, edge = mountRect
        let y = previousFrame.maxY <= edge.minY ? max(previousFrame.minY, edge.minY - target.height)
            : previousFrame.minY >= edge.maxY ? min(previousFrame.minY, edge.maxY) : previousFrame.minY
        return CGRect(x: target.minX, y: y, width: target.width, height: target.height)
    }

    open func append(contentsOf newItems: some Sequence<Item>) { appendItems(newItems) }

    // Bypass `open append(contentsOf:)` so `CollectionOfOne` specializes directly.
    open func append(_ item: Item) { appendItems(CollectionOfOne(item)) }

    private final func appendItems(_ newItems: some Sequence<Item>) {
        let previousCount = items.count
        for item in newItems {
            precondition(indexByID[item.id] == nil, "duplicate identifier \(item.id) in the list.")
            indexByID[item.id] = items.count
            items.append(item)
        }
        guard items.count > previousCount else { return }
        rowLayout.appendRows(count: items.count - previousCount)
        if layoutContentDepth > 0 { prepareVisibleRows() }
        requestLayout()
        layoutNow()
    }

    /// Updates one existing item in place without diffing. Returns `true` if the value changed.
    @discardableResult
    open func update(_ item: Item) -> Bool {
        guard let index = indexByID[item.id], items[index] != item else { return false }
        items[index] = item
        rowLayout.invalidateHeights(for: CollectionOfOne(item.id))
        reconfigureRow(with: item.id)
        notePreparationChange(of: item.id)
        requestLayout()
        layoutNow()
        return true
    }

    open func reloadData() { reloadRowViews() }

    private final func reloadRowViews() {
        removeUnusedRowsFromSuperview()
        for entry in visibleRows.values {
            entry.view.isMountedInList = false
            forgetRowAnimation(of: entry.view)
            stopUnfolding(entry.view)
            entry.view.removeFromSuperview()
        }
        visibleRows.removeAll(); heldRows.removeAll()
        preparationSlices.removeAll(); rowsPendingSettle.removeAll()
        for index in reusePools.indices { reusePools[index].removeAll() }
        poolGeneration &+= 1
        invalidateLayout()
    }

    open func invalidateLayout() {
        rowLayout.invalidateAll()
        requestLayout()
    }

    open func invalidateLayout(forRowWith identifier: Item.ID) {
        rowLayout.invalidateHeights(for: CollectionOfOne(identifier))
        requestLayout()
    }

    /// Invalidates and remeasures `identifiers`, optionally animating rows into their new frames.
    open func invalidateLayout(forRowsWith identifiers: [Item.ID], animated: Bool) {
        guard animated, window != nil, !identifiers.isEmpty else {
            for identifier in identifiers { invalidateLayout(forRowWith: identifier) }
            return
        }
        if layoutContentDepth == 0 { layoutNow() }
        let offsetBefore = contentOffset.y
        let shownBefore = viewportRect.offsetBy(dx: 0, dy: topInset)
        let placedBefore = visibleRows.mapValues(\.view.placedFrame)
        rowLayout.invalidateHeights(for: identifiers)
        for _ in 0 ..< 9 {
            measureViewport()
            if !rowLayout.hasPendingRows(intersecting: mountRect) { break }
        }
        prepareVisibleRows()
        settleNewlyPlacedRows()
        let shift = contentOffset.y - offsetBefore

        var rows: [(index: Int, view: ListRowView, from: CGRect?, onScreen: Bool, target: CGRect)] = []
        rows.reserveCapacity(visibleRows.count)
        for (identifier, entry) in visibleRows {
            guard let index = indexByID[identifier] else { continue }
            let target = rectForRow(at: index)
            var from = placedBefore[identifier]?.offsetBy(dx: 0, dy: shift)
            if let stood = from, abs(stood.minY - target.minY) <= 0.5,
               abs(stood.height - target.height) <= 0.5, abs(stood.width - target.width) <= 0.5 { from = target }
            let onScreen = placedBefore[identifier].map { $0.intersects(shownBefore) } ?? false
            rows.append((index, entry.view, from, onScreen, target))
        }
        rows.sort { $0.index < $1.index }

        let showing = rows.map { $0.from != nil }
        var carriedBy: [(entering: ListRowView, neighbour: ListRowView, lowerEdge: Bool)] = []
        for position in rows.indices where !showing[position] {
            var best: (move: CGFloat, distance: Int, onScreen: Bool, view: ListRowView, lowerEdge: Bool)?
            func scan(step: Int) {
                var i = position + step
                while rows.indices.contains(i), rows[i].index == rows[i - step].index + step {
                    if showing[i], let from = rows[i].from {
                        let move = step < 0 ? from.maxY - rows[i].target.maxY : from.minY - rows[i].target.minY
                        let distance = abs(i - position), onScreen = rows[i].onScreen
                        if best.map({ onScreen == $0.onScreen ? distance < $0.distance : onScreen }) ?? true {
                            best = (move, distance, onScreen, rows[i].view, step < 0)
                        }
                        break
                    }
                    i += step
                }
            }
            scan(step: -1); scan(step: 1)
            rows[position].from = rows[position].target.offsetBy(dx: 0, dy: best?.move ?? 0)
            if let best { carriedBy.append((rows[position].view, best.view, best.lowerEdge)) }
        }

        var moves = false
        var resized: [(view: ListRowView, frame: CGRect)] = []
        for row in rows {
            guard let from = row.from else { continue }
            if row.view.placedFrame != from { setRowFrame(from, on: row.view, animated: false) }
            if from != row.target {
                moves = true
                if abs(from.height - row.target.height) > 0.5 || abs(from.width - row.target.width) > 0.5 {
                    resized.append((row.view, row.target))
                }
            }
        }
        guard moves else {
            updateVisibleRowFrames(animated: false)
            settleNewlyPlacedRows()
            return
        }
        for pair in carriedBy { copyRowSlides(from: pair.neighbour, to: pair.entering, alongLowerEdge: pair.lowerEdge) }
        animatesContentSizeCorrection = true
        defer { animatesContentSizeCorrection = false }
        animateRowSlide(unfolding: resized)
        applyRowAnimator()
    }

    /// Copies additive vertical edge slides from `neighbour` onto `entering` so newly mounted rows stay aligned mid-slide.
    private final func copyRowSlides(from neighbour: ListRowView, to entering: ListRowView, alongLowerEdge: Bool) {
        #if canImport(UIKit)
            let source: CALayer = neighbour.layer, target: CALayer = entering.layer
        #else
            guard let source = neighbour.layer, let target = entering.layer else { return }
        #endif
        let share = alongLowerEdge ? 1 - source.anchorPoint.y : -source.anchorPoint.y
        for key in source.animationKeys() ?? [] {
            guard let slide = source.animation(forKey: key) as? CABasicAnimation, slide.isAdditive,
                  let copy = slide.copy() as? CABasicAnimation, let from = slide.fromValue as? NSValue
            else { continue }
            // Detach UIKit's completion delegate so the original animation block still fires once.
            copy.delegate = nil
            let dy: CGFloat? = switch slide.keyPath {
            case "position": Self.nsY(from)
            case "bounds.size", "bounds": share != 0 ? Self.nsHeight(from) * share : nil
            default: nil
            }
            guard let dy, dy != 0 else { continue }
            copy.keyPath = "position"
            copy.fromValue = Self.nsPoint(y: dy)
            copy.toValue = Self.nsPoint(y: 0)
            target.add(copy, forKey: "carried." + key)
        }
    }

    #if canImport(UIKit)
        private static func nsHeight(_ v: NSValue) -> CGFloat { String(cString: v.objCType).contains("CGRect") ? v.cgRectValue.height : v.cgSizeValue.height }
        private static func nsY(_ v: NSValue) -> CGFloat { v.cgPointValue.y }
        private static func nsPoint(y: CGFloat) -> NSValue { NSValue(cgPoint: CGPoint(x: 0, y: y)) }
    #else
        private static func nsHeight(_ v: NSValue) -> CGFloat { String(cString: v.objCType).contains("Rect") ? v.rectValue.height : v.sizeValue.height }
        private static func nsY(_ v: NSValue) -> CGFloat { v.pointValue.y }
        private static func nsPoint(y: CGFloat) -> NSValue { NSValue(point: CGPoint(x: 0, y: y)) }
    #endif

    // MARK: - Scrolling

    /// Scrolls until the row at `index` sits at `position`.
    open func scrollToRow(at index: Int, at position: ListRowPosition, animated: Bool = true) {
        guard index >= 0, index < content.count else { return }
        if !animated, let placement = resolvedPlacement(ofRowAt: index, at: position) { measureDestination(around: index, at: placement) }
        let placement = resolvedPlacement(ofRowAt: index, at: position)
        let targetOffset = placement.map { offset(showingRowAt: index, at: $0) } ?? contentOffset
        guard animated else {
            setContentOffset(targetOffset, animated: false)
            return
        }
        scroll(to: targetOffset)
        if let placement { scrollDestination = .init(place: .row(content[index].id, placement), serial: scrollingSerial) }
    }

    open func scrollToRow(with identifier: Item.ID, at position: ListRowPosition, animated: Bool = true) {
        guard let index = index(of: identifier) else { return }
        scrollToRow(at: index, at: position, animated: animated)
    }

    open func scrollToBottom(animated: Bool = true) {
        guard animated else {
            measureDestination(around: content.count - 1, at: .bottom)
            setContentOffset(maximumContentOffset, animated: false)
            return
        }
        scroll(to: maximumContentOffset)
        scrollDestination = .init(place: .bottom, serial: scrollingSerial)
    }

    private final func measureDestination(around index: Int, at position: ListRowPosition) {
        rowLayout.prepareForLayout()
        let dy = rowLayout.measureRows(around: index, at: position, filling: bounds.height + mountOverscan, anchoredAt: viewportRect)
        if dy != 0 { compensateScrollOffset(by: dy) }
        contentSize = supposedContentSize
    }

    // MARK: - Layout

    final var supposedContentSize: CGSize { CGSize(width: frame.width, height: rowLayout.contentHeight + topInset + bottomInset) }
    final var viewportRect: CGRect { CGRect(origin: CGPoint(x: contentOffset.x, y: contentOffset.y - topInset), size: bounds.size) }
    final var contentRect: CGRect { CGRect(x: 0, y: 0, width: bounds.width, height: rowLayout.contentHeight) }
    final var mountRect: CGRect { mountOverscan == 0 ? viewportRect : viewportRect.insetBy(dx: 0, dy: -mountOverscan) }

    override public final var contentOffset: CGPoint { get { super.contentOffset } set { super.contentOffset = newValue } }
    override public final var contentSize: CGSize { get { super.contentSize } set { super.contentSize = newValue } }

    // Assigning an unchanged frame cancels an in-flight scroll.
    override open var frame: CGRect {
        get { super.frame }
        set { guard super.frame != newValue else { return }; super.frame = newValue }
    }

    /// Measures the viewport, then mounts, places, and recycles rows.
    override open func layoutContent() {
        layoutContentDepth += 1
        deepestLayoutContentDepth = max(deepestLayoutContentDepth, layoutContentDepth)
        defer { layoutContentDepth -= 1 }
        let measurementsBefore = rowLayout.measurementCount
        layoutPassMountedRows = false
        refreshMountOverscan()
        measureViewport()
        contentSize = supposedContentSize
        while rowLayout.hasPendingRows(intersecting: mountRect) { measureViewport(); contentSize = supposedContentSize }
        retargetScrollDestination()

        let ambientDuration = ambientAnimationDuration
        if ambientDuration > 0 { holdMountedRows(for: ambientDuration) }
        if isPreparationEnabled { refreshPreparationReach(); notePreparationTravel() }
        if contentOffset.y >= minimumContentOffset.y, contentOffset.y <= maximumContentOffset.y { recycleRowsOutsideViewport() }
        else { recycleRowsOfRemovedItems() }
        prepareVisibleRows()
        // Read after mounting: a row's `configure` can move the geometry under the rows mounted before it.
        let currentGeneration = (layout: rowLayout.geometryGeneration, inset: insetGeneration)
        if appliedRowFramesGeneration != currentGeneration {
            withoutImplicitAnimation { updateMountedRowFrames(animated: false) }
            appliedRowFramesGeneration = currentGeneration
        }

        #if DEBUG
            var previousMaxY: CGFloat = 0
            for view in visibleRows.values.map(\.view).sorted(by: { $0.placedFrame.minY < $1.placedFrame.minY }) {
                assert(view.placedFrame.minY >= previousMaxY)
                previousMaxY = view.placedFrame.maxY
            }
        #endif

        // Outside ambient animations, the host layout pass descends into marked subviews on return.
        if ambientDuration > 0 { settleNewlyPlacedRows() }
        else if !rowsPendingSettle.isEmpty { rowsPendingSettle.removeAll(keepingCapacity: true) }
        applyRowAnimator()
        layoutPassWorkedOnRows = layoutPassMountedRows || rowLayout.measurementCount != measurementsBefore
        schedulePreparation()
        // Defer detaching off-screen recycled views when a queued preparation pass can reclaim them.
        if !isPreparationScheduled || rowsPendingRemoval.count > visibleRows.count { removeUnusedRowsFromSuperview() }
        else { removeUnusedRowsIntersectingMountRect() }
    }

    override open func windowDidChange() {
        super.windowDidChange()
        if window == nil { removeUnusedRowsFromSuperview() }
        guard rowAnimator != nil else { return }
        resetRowAnimator()
    }

    final func settleNewlyPlacedRows() {
        guard !rowsPendingSettle.isEmpty else { return }
        let pending = rowsPendingSettle
        rowsPendingSettle.removeAll(keepingCapacity: true)
        withoutImplicitAnimation { for view in pending where view.superview === self { view.layoutNow() } }
    }

    override open func compensateScrollOffset(by dy: CGFloat) {
        super.compensateScrollOffset(by: dy)
        preparationReferenceOffsetY += dy
        guard dy != 0, rowAnimator != nil else { return }
        // Save/restore in case compensation was triggered reentrantly from inside the animator.
        let wasRunning = isDrivingRowAnimator
        isDrivingRowAnimator = true
        defer { isDrivingRowAnimator = wasRunning }
        rowAnimator?.rebase(byContentOffset: dy)
    }

    private final func measureViewport() {
        rowLayout.prepareForLayout()
        let dy = rowLayout.measureRows(intersecting: mountRect, anchoredAt: viewportRect)
        if dy != 0 { compensateScrollOffset(by: dy) }
        scheduleSliceDrain()
    }

    final func updateVisibleRowFrames(animated: Bool) {
        rowLayout.prepareForLayout()
        contentSize = supposedContentSize
        updateMountedRowFrames(animated: animated)
        appliedRowFramesGeneration = (rowLayout.geometryGeneration, insetGeneration)
        removeUnusedRowsFromSuperview()
    }

    private final func updateMountedRowFrames(animated: Bool) {
        for (identifier, entry) in visibleRows {
            guard let index = indexByID[identifier] else { continue }
            updateFrame(of: entry.view, to: rectForRow(at: index), animated: animated)
        }
    }

    private final func updateFrame(of rowView: ListRowView, to targetFrame: CGRect, animated: Bool) {
        guard rowView.placedFrame != targetFrame else { return }
        let sizeChanged = rowView.placedFrame.size != targetFrame.size
        setRowFrame(targetFrame, on: rowView, animated: animated)
        guard sizeChanged else { return }
        rowView.requestLayout()
        if !animated { rowsPendingSettle.append(rowView) }
    }

    #if canImport(UIKit)
        final func requestLayout() { setNeedsLayout() }
        private final func layoutNow() { layoutIfNeeded() }
    #elseif canImport(AppKit)
        final func requestLayout() { needsLayout = true }
        private final func layoutNow() { layoutSubtreeIfNeeded() }
    #endif

    // MARK: - Row views

    /// Index of the registration claiming `item`, or `nil` if none matches.
    public final func registrationIndex(for item: Item) -> Int? {
        let count = registrations.count
        if count == 1, registrations[0].matches == nil { return 0 }
        for index in 0 ..< count {
            guard let matches = registrations[index].matches else { return index }
            if matches(item) { return index }
        }
        return nil
    }

    final func estimatedHeight(for item: Item) -> CGFloat {
        guard let index = registrationIndex(for: item) else { return estimatedRowHeight }
        return registrations[index].estimatedHeight ?? estimatedRowHeight
    }

    final var uniformEstimatedHeight: CGFloat? {
        guard let first = registrations.first else { return estimatedRowHeight }
        let estimate = first.estimatedHeight ?? estimatedRowHeight
        var hasUnconditional = first.matches == nil
        for registration in registrations.dropFirst() {
            guard (registration.estimatedHeight ?? estimatedRowHeight) == estimate else { return nil }
            if registration.matches == nil { hasUnconditional = true }
        }
        return hasUnconditional || estimate == estimatedRowHeight ? estimate : nil
    }

    final func registration(_ index: Int) -> ListRowRegistration<Item> { registrations[index] }

    final func context(at index: Int, purpose: ListRowPurpose, willMount: Bool) -> ListRowContext {
        .init(index: index, width: bounds.width, purpose: purpose, willMount: willMount)
    }

    final func prototype(for registrationIndex: Int) -> Prototype {
        if let existing = prototypes[registrationIndex] { return existing }
        let view = registrations[registrationIndex].makeRow()
        withoutListAnimation { view.isHidden = true }
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        let width = view.widthAnchor.constraint(equalToConstant: bounds.width)
        NSLayoutConstraint.activate([width, view.topAnchor.constraint(equalTo: topAnchor), view.leadingAnchor.constraint(equalTo: leadingAnchor)])
        let prototype: Prototype = (view, width)
        prototypes[registrationIndex] = prototype
        return prototype
    }

    private final func canMountRow(at index: Int) -> Bool {
        // A pass run from inside a detach mounts nothing; the detach asks for another pass when it is done.
        guard detachingRowsDepth == 0 else { mountsDeferredByDetach = true; return false }
        return index >= 0 && index < items.count && visibleRows[items[index].id] == nil && rowLayout.height(at: index) > 0
    }

    final func prepareVisibleRows() {
        let indices = rowLayout.indices(intersecting: mountRect)
        for index in indices where canMountRow(at: index) {
            withoutImplicitAnimation {
                for remaining in index ..< indices.upperBound { ensureRowView(at: remaining) }
            }
            return
        }
    }

    final func ensureRowView(at index: Int) {
        guard canMountRow(at: index) else { return }
        if layoutContentDepth > 0 { layoutPassMountedRows = true }
        mountRowView(at: index)
    }

    /// Mounts a row view for the currently unmounted item at `index`.
    /// If `configure` lays the list out and that pass mounts the row itself, the view dequeued here is enqueued again unused.
    open func mountRowView(at index: Int) {
        let item = items[index]
        assert(visibleRows[item.id] == nil, "row \(item.id) is already mounted")
        guard let registrationIndex = registrationIndex(for: item) else { return }

        let view = dequeueReusableRowView(forRegistrationAt: registrationIndex).map {
            cancelRowAnimations(on: $0)
            return $0
        } ?? makeRowView(forRegistrationAt: registrationIndex)
        view.beginMount()
        rowsPendingSettle.append(view)
        let generation = (rowLayout.geometryGeneration, insetGeneration)
        withoutImplicitAnimation {
            setRowFrame(rectForRow(at: index), on: view, animated: false)
            view.prepareForReuse()
            configureRowView(view, with: item, at: index, registrationIndex: registrationIndex)
        }
        // `configure` can lay the list out again (`layoutIfNeeded()` on it or a view containing it), and that pass saw this row unmounted.
        let moved = (rowLayout.geometryGeneration, insetGeneration) != generation
        guard visibleRows[item.id] == nil, let current = moved ? indexByID[item.id] : index else {
            enqueueReusableRowView(view, forRegistrationAt: registrationIndex)
            rowsPendingRemoval.append(view)
            return
        }
        if moved { withoutImplicitAnimation { setRowFrame(rectForRow(at: current), on: view, animated: false) } }
        view.requestLayout()
        view.isMountedInList = true
        visibleRows[item.id] = (view, registrationIndex)
        if view.superview !== self { addRowSubview(view) }
    }

    /// Reconfigures an already-mounted row in place without calling `prepareForReuse()`.
    open func reconfigureRow(with identifier: Item.ID) {
        guard let entry = visibleRows[identifier], let index = indexByID[identifier] else { return }
        let item = items[index]
        if registrationIndex(for: item) != entry.registration {
            detachRecycledRows { recycleRow(with: identifier)?.removeFromSuperview() }
            ensureRowView(at: index)
            return
        }
        if isKeptOnlyForPreparation(entry.view, at: index, identifier: identifier) { recycleRow(with: identifier); return }
        configureRowView(entry.view, with: item, at: index, registrationIndex: entry.registration)
        entry.view.requestLayout()
    }

    open func configureRowView(_ view: ListRowView, with item: Item, at index: Int, registrationIndex: Int) {
        registrations[registrationIndex].configure(view, item, context(at: index, purpose: .display, willMount: true))
    }

    open func makeRowView(forRegistrationAt registrationIndex: Int) -> ListRowView { registrations[registrationIndex].makeRow() }
    open func dequeueReusableRowView(forRegistrationAt registrationIndex: Int) -> ListRowView? { reusePools[registrationIndex].popLast() }
    open func enqueueReusableRowView(_ view: ListRowView, forRegistrationAt registrationIndex: Int) { reusePools[registrationIndex].append(view) }

    final func withholdRecycledRow(_ view: ListRowView, registration: Int) -> Int? {
        guard registration < reusePools.count,
              let index = reusePools[registration].lastIndex(where: { $0 === view }) else { return nil }
        reusePools[registration].remove(at: index)
        rowsPendingRemoval.removeAll { $0 === view }
        return poolGeneration
    }

    final func releaseWithheldRow(_ view: ListRowView, registration: Int, generation: Int) {
        guard generation == poolGeneration, registration < reusePools.count else { return }
        reusePools[registration].append(view)
    }

    private final func recycleRowsOutsideViewport() {
        guard !visibleRows.isEmpty else { return }
        let visibleRect = retentionRect
        if !heldRows.isEmpty { let now = CACurrentMediaTime(); heldRows = heldRows.filter { $0.value > now } }
        let horizontalOverlaps = rowLayout.width > 0 && visibleRect.width > 0
            && visibleRect.maxX > 0 && visibleRect.minX < rowLayout.width
        let retainedIndices = horizontalOverlaps ? rowLayout.indices(intersecting: visibleRect) : 0 ..< 0
        let hasHeldRows = !heldRows.isEmpty
        var stale: [Item.ID] = []
        for identifier in visibleRows.keys {
            guard let index = indexByID[identifier] else { stale.append(identifier); continue }
            if hasHeldRows, heldRows[identifier] != nil { continue }
            if !retainedIndices.contains(index) || rowLayout.height(at: index) == 0 { stale.append(identifier) }
        }
        for identifier in stale { recycleRow(with: identifier) }
    }

    /// Drops rows whose item has left the content; viewport recycling does so only while the offset is in bounds.
    private final func recycleRowsOfRemovedItems() {
        guard visibleRows.keys.contains(where: { indexByID[$0] == nil }) else { return }
        for identifier in visibleRows.keys.filter({ indexByID[$0] == nil }) { recycleRow(with: identifier) }
    }

    final func holdMountedRows(for duration: TimeInterval) {
        guard duration > 0 else { return }
        let releaseTime = CACurrentMediaTime() + duration
        for identifier in visibleRows.keys { heldRows[identifier] = max(heldRows[identifier] ?? 0, releaseTime) }
        heldRowRelease?.invalidate()
        let latest = heldRows.values.max() ?? releaseTime
        let timer = Timer(timeInterval: max(0, latest - CACurrentMediaTime()), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.heldRowRelease = nil; self?.requestLayout() }
        }
        heldRowRelease = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Unmounts the row for `identifier`, enqueues it for reuse, and returns it.
    @discardableResult
    open func recycleRow(with identifier: Item.ID) -> ListRowView? {
        guard let entry = visibleRows.removeValue(forKey: identifier) else { return nil }
        entry.view.isMountedInList = false
        if !preparationSlices.isEmpty { preparationSlices[identifier] = nil }
        if !heldRows.isEmpty { heldRows[identifier] = nil }
        if !unfoldingRows.isEmpty { stopUnfolding(entry.view) }
        clearRowDisplacement(on: entry.view)
        forgetRowAnimation(of: entry.view)
        enqueueReusableRowView(entry.view, forRegistrationAt: entry.registration)
        rowsPendingRemoval.append(entry.view)
        return entry.view
    }

    /// Takes recycled row views out of the list. UIKit can lay the list out before `removeFromSuperview()` returns
    /// (the removal hides the keyboard and a sheet lays out). A pass run then neither mounts nor detaches rows:
    /// the pool could hand back the view being detached, leaving a mounted row outside the list.
    private final func detachRecycledRows(_ detach: () -> Void) {
        detachingRowsDepth += 1
        detach()
        detachingRowsDepth -= 1
        // Requested here, not in the refused pass: UIKit would rerun a pass that marks itself at once.
        guard detachingRowsDepth == 0, mountsDeferredByDetach else { return }
        mountsDeferredByDetach = false
        requestLayout()
    }

    final func removeUnusedRowsFromSuperview() {
        guard detachingRowsDepth == 0, !rowsPendingRemoval.isEmpty else { return }
        let pending = rowsPendingRemoval
        rowsPendingRemoval.removeAll(keepingCapacity: true)
        detachRecycledRows { for view in pending where !view.isMountedInList { view.removeFromSuperview() } }
    }

    private final func removeUnusedRowsIntersectingMountRect() {
        guard detachingRowsDepth == 0, !rowsPendingRemoval.isEmpty else { return }
        let mounted = mountRect, pending = rowsPendingRemoval
        rowsPendingRemoval.removeAll(keepingCapacity: true)
        detachRecycledRows {
            for view in pending where !view.isMountedInList && view.superview === self {
                if view.placedFrame.offsetBy(dx: 0, dy: -topInset).intersects(mounted) { view.removeFromSuperview() }
                else { rowsPendingRemoval.append(view) }
            }
        }
    }

    private final func setAlpha(_ alpha: CGFloat, on view: ListRowView, animated: Bool) {
        #if canImport(UIKit)
            let apply = { view.alpha = alpha }
        #elseif canImport(AppKit)
            let apply = { view.alphaValue = alpha }
        #endif
        animated ? apply() : withoutListAnimation(apply)
    }
}

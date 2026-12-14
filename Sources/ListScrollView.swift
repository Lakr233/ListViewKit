import DisplayLink
import QuartzCore

#if canImport(UIKit)
    import UIKit

    open class ListScrollView: UIScrollView {
        final var scrollingDisplayLink: DisplayLink?
        static let defaultScrollingAngularFrequency: Double = 10
        final var scrollingContext = SoftSpring2D(angularFrequency: defaultScrollingAngularFrequency, dampingRatio: 1, threshold: 0.05)
        fileprivate final var scrollingClock = DisplayLinkClock()
        fileprivate final var scrollingTarget: CGPoint?
        private(set) final var scrollingSerial: UInt = 0
        final var scrollLedger = ScrollLedger()
        final var animatesContentSizeCorrection = false
        /// See ``suppressAutoScroll()``.
        public private(set) var isAutoScrollSuppressed = false
        final var autoScrollSuppressionDeadline: CFTimeInterval = 0
        final var autoScrollSuppressionTimer: Timer?
        final var lastLaidOutViewportSize: CGSize?
        final var isReboundingFromOverscroll: Bool { false }
        fileprivate final var resolvedContentSize: CGSize { contentSize }
        private final var clampsForContentSize = false
        private final var placesOffsetAfterCancel = false
        final var interactionLocationInViewportY: CGFloat? { isTracking ? panGestureRecognizer.location(in: self).y - contentOffset.y : nil }

        override open var contentSize: CGSize {
            get { super.contentSize }
            set {
                if super.contentSize != newValue {
                    let currentOffset = contentOffset, wasClamping = clampsForContentSize
                    clampsForContentSize = true
                    withoutListAnimation { super.contentSize = newValue }
                    clampsForContentSize = wasClamping
                    // Only restore if UIScrollView clamped: unconditional setContentOffset kills active flings.
                    if contentOffset != currentOffset { applyContentOffset(currentOffset) }
                }
                reconcileOffsetWithContentSize()
            }
        }

        override open var contentOffset: CGPoint {
            get { super.contentOffset }
            set {
                guard super.contentOffset != newValue else { return }
                super.contentOffset = newValue
                // A finger resting past an edge holds the scroll instead of cancelling it.
                if scrollingTarget != nil, !clampsForContentSize,
                   isDragging || isDecelerating || (isTracking && isContentOffsetWithinBounds(offset: newValue)) {
                    cancelCurrentScrolling()
                }
            }
        }

        /// Programmatically springs to `offset`. Overrides must call `super`.
        open func scroll(to offset: CGPoint, angularFrequency: Double? = nil, preserveVelocity: Bool = true) {
            scrollingSerial &+= 1
            runScroll(to: offset, angularFrequency: angularFrequency, preserveVelocity: preserveVelocity)
        }

        /// Stops the programmatic scroll, momentum, or rebound in flight. Overrides must call `super`.
        open func cancelCurrentScrolling() {
            scrollingSerial &+= 1
            guard scrollingDisplayLink != nil || scrollingTarget != nil || !scrollingContext.completed else { return }
            let current = contentOffset, wasScrolling = scrollingTarget != nil
            scrollingTarget = nil
            scrollingContext.setCurrent(current, vel: .zero)
            scrollingContext.setTarget(current)
            scrollingDisplayLink = nil
            // Snap out-of-bounds offset directly (not via reconcile) unless a drag/caller owns it next.
            if wasScrolling, !placesOffsetAfterCancel, !isDragging, !isDecelerating, !isContentOffsetWithinBounds(offset: current) {
                applyContentOffsetWithoutTravel(nearestScrollLocationInBounds(offset: current))
            }
        }

        private final func cancelPlacingTheOffsetAfter() {
            let wasPlacing = placesOffsetAfterCancel
            placesOffsetAfterCancel = true
            defer { placesOffsetAfterCancel = wasPlacing }
            cancelCurrentScrolling()
        }

        /// Shifts the offset and in-flight programmatic scroll by `dy` without cancelling it.
        open func compensateScrollOffset(by dy: CGFloat) {
            guard dy != 0 else { return }
            scrollLedger.exclude(dy)
            withoutListAnimation { super.contentOffset.y += dy }
            shiftScrollingTarget(by: dy)
        }

        final func handleScrollingAnimation(_ frame: DisplayLinkFrame) {
            if isDragging || isDecelerating || scrollingContext.completed { cancelCurrentScrolling(); return }
            if isTracking {
                let edge = nearestScrollLocationInBounds(offset: contentOffset)
                guard edge != contentOffset else { cancelCurrentScrolling(); return }
                // Resting finger past an edge holds in place, retargeted to `edge` until lift.
                if scrollingTarget != edge { scroll(to: edge, preserveVelocity: false) }
                scrollingContext.setCurrent(contentOffset, vel: .zero)
                _ = scrollingClock.elapsed(at: frame)
                return
            }
            scrollingContext.update(withDeltaTime: min(1 / 30, scrollingClock.elapsed(at: frame)))
            applyContentOffset(springFrameWithinBounds())
        }

        override open func setContentOffset(_ contentOffset: CGPoint, animated: Bool) {
            if animated { scroll(to: contentOffset) }
            else { cancelPlacingTheOffsetAfter(); applyContentOffsetWithoutTravel(contentOffset) }
        }

        fileprivate final func applyContentOffset(_ contentOffset: CGPoint) {
            withoutListAnimation { super.setContentOffset(contentOffset, animated: false) }
        }

        override open func layoutSubviews() {
            super.layoutSubviews()
            keepBottomAcrossResize() // Must run before suppression records the new size.
            suppressAutoScrollIfViewportResized()
            if isTracking || isDragging || isDecelerating { suppressAutoScroll() }
            scrollLedger.accrue(offsetY: contentOffset.y)
            layoutContent()
        }

        override open func didMoveToWindow() {
            super.didMoveToWindow()
            landScrollingOutsideTheDisplayLink()
            windowDidChange()
        }

        private final func landScrollingOutsideTheDisplayLink() {
            guard let target = scrollingTarget else { return }
            cancelPlacingTheOffsetAfter()
            applyContentOffsetWithoutTravel(nearestScrollLocationInBounds(offset: target))
        }

        /// Subclass hooks invoked per layout pass and after window changes settle active scrolls.
        open func layoutContent() {}
        open func windowDidChange() {}
        final func addRowSubview(_ view: UIView) { addSubview(view) }
    }

#elseif canImport(AppKit)
    import AppKit

    enum AppKitScrollPhysics {
        static let rubberBandCoefficient: CGFloat = 0.075
        static let touchRubberBandCoefficient: CGFloat = 0.55
        static let reboundAmplitude: CGFloat = 0.31
        static let reboundPeriod: TimeInterval = 1.6
        static let reboundStiffness: CGFloat = 20
        static let maximumReboundVelocity: CGFloat = 20_000

        static func elasticDelta(forReboundDelta delta: CGFloat, dimension: CGFloat, coefficient: CGFloat = rubberBandCoefficient) -> CGFloat {
            guard dimension > 0 else { return 0 }
            let m = abs(delta), elastic = dimension * m * coefficient / (dimension + m * coefficient)
            return delta < 0 ? -elastic : elastic
        }
        static func reboundDelta(forElasticDelta delta: CGFloat, dimension: CGFloat, coefficient: CGFloat = rubberBandCoefficient) -> CGFloat {
            guard dimension > 0 else { return 0 }
            let m = abs(delta)
            guard m < dimension else { return delta }
            let rebound = m * dimension / (coefficient * (dimension - m))
            return delta < 0 ? -rebound : rebound
        }
        /// Matches `_NSElasticDeltaForTimeDelta` without private SPI.
        static func elasticDelta(initialPosition: CGFloat, initialVelocity: CGFloat, elapsedTime: TimeInterval) -> CGFloat {
            let v = min(maximumReboundVelocity, max(-maximumReboundVelocity, initialVelocity))
            return (initialPosition - elapsedTime * v * reboundAmplitude) * exp(-elapsedTime * reboundStiffness / reboundPeriod)
        }
        static func momentumDuration(initialVelocity: CGFloat) -> TimeInterval {
            initialVelocity == 0 ? 0 : cbrt(abs(initialVelocity) / 4_000)
        }
        static func momentumDisplacement(initialVelocity: CGFloat, elapsedTime: TimeInterval, duration: TimeInterval) -> CGFloat {
            guard duration > 0 else { return 0 }
            return initialVelocity * duration / 4 * (1 - pow(1 - min(1, max(0, elapsedTime / duration)), 4))
        }
        static func momentumVelocity(initialVelocity: CGFloat, elapsedTime: TimeInterval, duration: TimeInterval) -> CGFloat {
            guard duration > 0 else { return 0 }
            return initialVelocity * pow(1 - min(1, max(0, elapsedTime / duration)), 3)
        }
        static func roundToDevicePixelTowardZero(_ value: CGFloat) -> CGFloat {
            let rounded = round(value)
            let v = abs(value - rounded) < 0.125 ? rounded : value
            return v > 0 ? ceil(v - 0.5) : floor(v + 0.5)
        }
    }

    private final class ListOverlayScroller: NSScroller {
        weak var owner: ListScrollView?
        weak var overlay: ListScrollerOverlay?
        nonisolated override class var isCompatibleWithOverlayScrollers: Bool { self == ListOverlayScroller.self }
        override func mouseDown(with event: NSEvent) {
            owner?.verticalScrollerTrackingDidBegin()
            overlay?.isHandlingScrollerInteraction = true
            defer { overlay?.isHandlingScrollerInteraction = false; owner?.verticalScrollerTrackingDidEnd() }
            super.mouseDown(with: event)
        }
    }

    private final class ListScrollerDocumentView: NSView { nonisolated override var isFlipped: Bool { true } }

    private final class ListScrollerOverlay: NSScrollView {
        weak var owner: ListScrollView?
        var isSynchronizing = false
        var isHandlingScrollerInteraction = false
        var needsGeometryLayout = true
        private var lastLaidOutSize: CGSize = .zero
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); needsGeometryLayout = true }
        override func layout() {
            guard needsGeometryLayout || frame.size != lastLaidOutSize else { return }
            lastLaidOutSize = frame.size
            needsGeometryLayout = false
            super.layout()
        }
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard !isHidden, let hit = super.hitTest(point), let verticalScroller else { return nil }
            return hit === verticalScroller || hit.isDescendant(of: verticalScroller) ? hit : nil
        }
        override func scrollWheel(with event: NSEvent) { owner?.scrollWheel(with: event) }
        func synchronize(_ body: () -> Void) {
            isSynchronizing = true
            defer { isSynchronizing = false }
            body()
        }
        func observeScrollWheel(_ event: NSEvent) {
            guard !isHidden else { return }
            synchronize { super.scrollWheel(with: event) }
        }
        override func reflectScrolledClipView(_ clipView: NSClipView) {
            super.reflectScrolledClipView(clipView)
            guard clipView === contentView, !isSynchronizing, isHandlingScrollerInteraction else { return }
            owner?.nativeScrollerDidScroll(to: clipView.bounds.origin.y)
        }
    }

    /// Separate Obj-C target/delegate for touch-display pan so selectors stay off `ListScrollView`.
    @MainActor
    private final class ListTouchPanDriver: NSObject, NSGestureRecognizerDelegate {
        weak var owner: ListScrollView?
        @objc func handlePan(_ recognizer: NSPanGestureRecognizer) { owner?.touchPanDidChange(recognizer) }
        func gestureRecognizer(_: NSGestureRecognizer, shouldReceive touch: NSTouch) -> Bool { owner?.shouldScroll(with: touch) ?? false }
        func gestureRecognizer(_: NSGestureRecognizer, shouldBeRequiredToFailBy other: NSGestureRecognizer) -> Bool {
            owner?.touchScrollTakesPrecedence(over: other) ?? false
        }
        func gestureRecognizerShouldBegin(_ recognizer: NSGestureRecognizer) -> Bool {
            guard let owner, let pan = recognizer as? NSPanGestureRecognizer else { return true }
            let t = pan.translation(in: owner)
            return abs(t.y) >= abs(t.x)
        }
    }

    open class ListScrollView: NSView {
        nonisolated override open var isFlipped: Bool { true }
        /// Whether the list draws a vertical overlay scroller.
        open var showsVerticalScrollIndicator: Bool = true {
            didSet { if showsVerticalScrollIndicator != oldValue { needsLayout = true } }
        }

        final var scrollingDisplayLink: DisplayLink?
        static let defaultScrollingAngularFrequency: Double = 16
        final var scrollingContext = SoftSpring2D(angularFrequency: defaultScrollingAngularFrequency, dampingRatio: 1, threshold: 0.05)
        fileprivate final var scrollingTarget: CGPoint?
        private(set) final var scrollingSerial: UInt = 0
        final var scrollLedger = ScrollLedger()
        private final var _contentOffset: CGPoint = .zero
        private final var _contentSize: CGSize = .zero
        private final var _contentInsets: NSEdgeInsets = .init()
        fileprivate final var resolvedContentSize: CGSize { _contentSize }
        final var adjustedContentInset: NSEdgeInsets { _contentInsets }

        final var _isTracking: Bool = false
        final var isTracking: Bool { _isTracking || _momentumAnimation != nil || _isVerticalScrollerTracking }
        private final var _trackingRawOffsetY: CGFloat = 0
        private final var _trackingRubberBandCoefficient = AppKitScrollPhysics.rubberBandCoefficient
        private final var _isTouchPanning = false
        private final var _touchPanViewportY: CGFloat = 0
        private final let touchPanDriver = ListTouchPanDriver()
        private final var _lastScrollWheelViewportY: CGFloat?
        final var interactionLocationInViewportY: CGFloat? { _lastScrollWheelViewportY }

        fileprivate final var _isBouncing: Bool = false
        private final var _ignoresMomentumEvents: Bool = false
        fileprivate final var _scrollAnimationIsExcludedFromTravel: Bool = false
        private final var _scrollVelocityY: CGFloat = 0
        private final var _prevScrollTime: CFTimeInterval = 0
        private final var _lastVelocitySampleTime: CFTimeInterval = 0

        fileprivate struct MomentumAnimation {
            var initialOffset: CGPoint, elapsedTime: TimeInterval = 0
            let initialVelocityY: CGFloat, duration: TimeInterval
        }
        fileprivate struct RubberBandAnimation {
            var targetOffset: CGPoint, elapsedTime: TimeInterval = 0
            let initialPositionY: CGFloat, initialVelocityY: CGFloat
        }
        fileprivate final var _momentumAnimation: MomentumAnimation?
        fileprivate final var _rubberBandAnimation: RubberBandAnimation?

        private final let scrollerOverlay = ListScrollerOverlay(frame: .zero)
        private final let scrollerDocumentView = ListScrollerDocumentView(frame: .zero)
        private final var _isVerticalScrollerTracking = false
        private final var isAddingRowSubview = false
        private final var lastScrollerFlashAt: CFTimeInterval = 0
        private static let overlayEndpointInset: CGFloat = ceil(NSScroller.scrollerWidth(for: .regular, scrollerStyle: .overlay) / 2)
        private static let scrollerFlashCoalesceInterval: CFTimeInterval = 0.25

        private struct ScrollerGeometry: Equatable {
            var boundsSize: CGSize, scrollableRange: CGFloat, showsScroller: Bool, knobTopInset: CGFloat, knobBottomInset: CGFloat
        }
        private final var appliedScrollerGeometry: ScrollerGeometry?
        private final var appliedScrollerPlacement: (origin: CGPoint, knobOffsetY: CGFloat)?
        private(set) final var scrollerGeometryPassCount: Int = 0

        final var animatesContentSizeCorrection = false
        /// See ``suppressAutoScroll()``.
        public private(set) var isAutoScrollSuppressed = false
        final var autoScrollSuppressionDeadline: CFTimeInterval = 0
        final var autoScrollSuppressionTimer: Timer?
        final var lastLaidOutViewportSize: CGSize?
        final var isReboundingFromOverscroll: Bool { _isBouncing }

        open var contentInsets: NSEdgeInsets {
            get { _contentInsets }
            set { _contentInsets = newValue; needsLayout = true }
        }

        /// The content offset of the scroll view, analogous to `UIScrollView.contentOffset`.
        open var contentOffset: CGPoint {
            get { _contentOffset }
            set {
                guard _contentOffset != newValue else { return }
                _contentOffset = newValue
                setBoundsOrigin(newValue)
                needsLayout = true
            }
        }

        /// The total content size, analogous to `UIScrollView.contentSize`.
        open var contentSize: CGSize {
            get { _contentSize }
            set {
                if _contentSize != newValue { _contentSize = newValue; needsLayout = true }
                reconcileOffsetWithContentSize()
            }
        }

        override public init(frame: CGRect) {
            super.init(frame: frame)
            wantsLayer = true
            let verticalScroller = ListOverlayScroller(frame: .zero)
            verticalScroller.owner = self
            verticalScroller.overlay = scrollerOverlay
            verticalScroller.scrollerStyle = .overlay
            verticalScroller.controlSize = .regular

            scrollerOverlay.owner = self
            scrollerOverlay.borderType = .noBorder
            scrollerOverlay.drawsBackground = false
            scrollerOverlay.contentView.drawsBackground = false
            scrollerOverlay.automaticallyAdjustsContentInsets = false
            scrollerOverlay.contentView.automaticallyAdjustsContentInsets = false
            scrollerOverlay.postsFrameChangedNotifications = false
            scrollerOverlay.postsBoundsChangedNotifications = false
            scrollerOverlay.hasHorizontalScroller = false
            scrollerOverlay.hasVerticalScroller = true
            scrollerOverlay.verticalScrollElasticity = .allowed
            scrollerOverlay.verticalScroller = verticalScroller
            scrollerOverlay.scrollerStyle = .overlay
            scrollerOverlay.autohidesScrollers = true
            scrollerOverlay.documentView = scrollerDocumentView
            addSubview(scrollerOverlay)
            updateVerticalScroller()
            installTouchScrolling()
        }

        private final func installTouchScrolling() {
            guard #available(macOS 27.0, *) else { return }
            touchPanDriver.owner = self
            let pan = NSPanGestureRecognizer(target: touchPanDriver, action: #selector(ListTouchPanDriver.handlePan(_:)))
            pan.buttonMask = 0
            pan.allowedTouchTypes = .direct
            pan.delegate = touchPanDriver
            addGestureRecognizer(pan)
            // Disable overlay's own macOS 27 touch scrolling via KVC so older SDKs still compile.
            scrollerOverlay.setValue(false, forKey: "touchScrollingEnabled")
        }

        @available(*, unavailable)
        public required init?(coder _: NSCoder) { fatalError() }

        override open func layout() {
            super.layout()
            keepBottomAcrossResize() // Must run before suppression records the new size.
            suppressAutoScrollIfViewportResized()
            scrollLedger.accrue(offsetY: contentOffset.y)
            layoutContent()
            updateVerticalScroller() // After `layoutContent()`, which may change `contentSize`.
        }

        /// Subclass hook invoked once per layout pass. Overrides must call `super`.
        open func layoutContent() {}

        override open func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let wasTracking = _isTracking
            _isTracking = false
            _isTouchPanning = false
            _ignoresMomentumEvents = false
            if wasTracking { reconcileOffsetWithContentSize() }
            landScrollingOutsideTheDisplayLink()
            windowDidChange()
        }

        private final func landScrollingOutsideTheDisplayLink() {
            if let target = scrollingTarget { cancelCurrentScrolling(); applyContentOffsetWithoutTravel(target) }
            else if _momentumAnimation != nil { cancelCurrentScrolling() }
        }

        /// Subclass hook invoked after window changes settle any active scroll.
        open func windowDidChange() {}

        override open func didAddSubview(_ subview: NSView) {
            super.didAddSubview(subview)
            guard !isAddingRowSubview, subview !== scrollerOverlay, scrollerOverlay.superview === self else { return }
            addSubview(scrollerOverlay, positioned: .above, relativeTo: subview)
        }

        final func addRowSubview(_ view: NSView) {
            guard scrollerOverlay.superview === self else { addSubview(view); return }
            isAddingRowSubview = true
            addSubview(view, positioned: .below, relativeTo: scrollerOverlay)
            isAddingRowSubview = false
        }

        /// Syncs the overlay scroller with current content; driven from `layout()`.
        private final func updateVerticalScroller() {
            let minOffset = minimumContentOffset.y, scrollableRange = maximumContentOffset.y - minOffset
            let showsScroller = showsVerticalScrollIndicator && scrollableRange > 0 && bounds.height > 0
            // Skip safe-area queries and overlay sync when already hidden at this bounds size.
            if !showsScroller, let applied = appliedScrollerGeometry, !applied.showsScroller, applied.boundsSize == bounds.size { return }

            let inset = Self.overlayEndpointInset, safeArea = safeAreaInsets
            let geometry = ScrollerGeometry(
                boundsSize: bounds.size, scrollableRange: showsScroller ? scrollableRange : 0, showsScroller: showsScroller,
                knobTopInset: max(inset, safeArea.top), knobBottomInset: max(inset, safeArea.bottom)
            )
            if geometry != appliedScrollerGeometry {
                let previous = appliedScrollerGeometry
                appliedScrollerGeometry = geometry
                scrollerGeometryPassCount &+= 1
                applyScrollerGeometry(geometry, previous: previous)
            }

            let placement = (origin: bounds.origin, knobOffsetY: contentOffset.y - minOffset)
            guard showsScroller else { return }
            if let applied = appliedScrollerPlacement, applied == placement { return }
            let isInitialPlacement = appliedScrollerPlacement == nil
            appliedScrollerPlacement = placement
            withoutImplicitAnimation {
                if scrollerOverlay.frame.origin != placement.origin { scrollerOverlay.setFrameOrigin(placement.origin) }
            }
            // Leave the knob stationary during rubber-band overscroll.
            if placement.knobOffsetY >= 0, placement.knobOffsetY <= scrollableRange {
                scrollerOverlay.synchronize {
                    scrollerOverlay.contentView.scroll(to: .init(x: 0, y: placement.knobOffsetY))
                    scrollerOverlay.reflectScrolledClipView(scrollerOverlay.contentView)
                }
            }
            let now = CACurrentMediaTime()
            if isInitialPlacement || now - lastScrollerFlashAt >= Self.scrollerFlashCoalesceInterval {
                lastScrollerFlashAt = now
                scrollerOverlay.flashScrollers()
            }
        }

        private final func applyScrollerGeometry(_ geometry: ScrollerGeometry, previous: ScrollerGeometry?) {
            func documentSize(for viewport: CGSize, shows: Bool) -> CGSize {
                CGSize(width: max(1, viewport.width), height: shows ? max(viewport.height, geometry.scrollableRange + viewport.height) : viewport.height)
            }
            func retileOverlay() {
                scrollerOverlay.tile()
                scrollerOverlay.needsGeometryLayout = true
                scrollerOverlay.layoutSubtreeIfNeeded()
            }

            // Fast path when only scrollableRange changed: resize document view without full re-tile.
            if let previous, previous.showsScroller, geometry.showsScroller, previous.boundsSize == geometry.boundsSize,
               previous.knobTopInset == geometry.knobTopInset, previous.knobBottomInset == geometry.knobBottomInset
            {
                withoutImplicitAnimation {
                    let targetSize = documentSize(for: scrollerOverlay.contentSize, shows: true)
                    if scrollerDocumentView.frame.size != targetSize { scrollerDocumentView.setFrameSize(targetSize) }
                    scrollerOverlay.synchronize { scrollerOverlay.reflectScrolledClipView(scrollerOverlay.contentView) }
                }
                appliedScrollerPlacement = nil
                return
            }

            withoutListAnimation {
                scrollerOverlay.needsGeometryLayout = true
                if scrollerOverlay.frame != bounds { scrollerOverlay.frame = bounds }
                scrollerOverlay.scrollerStyle = .overlay
                scrollerOverlay.autohidesScrollers = geometry.showsScroller
                scrollerOverlay.hasVerticalScroller = true
                scrollerOverlay.scrollerInsets = NSEdgeInsets(top: geometry.knobTopInset, left: 0, bottom: geometry.knobBottomInset, right: 0)
                scrollerOverlay.layoutSubtreeIfNeeded()
                scrollerDocumentView.frame = CGRect(origin: .zero, size: documentSize(for: scrollerOverlay.contentSize, shows: geometry.showsScroller))
                retileOverlay()
                // Two-pass tile: AppKit places the knob against the prior track size on pass 1.
                scrollerOverlay.isHidden = !geometry.showsScroller
                guard geometry.showsScroller else { return }
                retileOverlay()
            }
            appliedScrollerPlacement = nil
        }

        fileprivate final func verticalScrollerTrackingDidBegin() { _isVerticalScrollerTracking = true; cancelCurrentScrolling() }
        fileprivate final func verticalScrollerTrackingDidEnd() { _isVerticalScrollerTracking = false; suppressAutoScroll() }

        final func nativeScrollerDidScroll(to offsetY: CGFloat) {
            let minY = minimumContentOffset.y
            setContentOffset(.init(x: contentOffset.x, y: min(max(minY + offsetY, minY), maximumContentOffset.y)), animated: false)
        }

        open func flashScrollers() { if !scrollerOverlay.isHidden { scrollerOverlay.flashScrollers() } }

        override open func scrollWheel(with event: NSEvent) {
            guard !_isTouchPanning else { return }
            scrollerOverlay.observeScrollWheel(event)
            if event.window != nil {
                _lastScrollWheelViewportY = convert(event.locationInWindow, from: nil).y - contentOffset.y
            }

            let isDiscreteWheelEvent = event.phase.isEmpty && event.momentumPhase.isEmpty
            let startsDirectInteraction = !event.phase.isEmpty && (event.phase == .mayBegin || event.phase == .began || !_isTracking)

            // Consume native momentum tail from a gesture already handed off to local animation.
            if _ignoresMomentumEvents, !event.momentumPhase.isEmpty {
                if event.momentumPhase == .ended || event.momentumPhase == .cancelled { _ignoresMomentumEvents = false }
                return
            }

            // Below the ignored-momentum return so discarded tails cannot keep suppression alive.
            suppressAutoScroll()

            if _isBouncing {
                guard startsDirectInteraction || isDiscreteWheelEvent else { return }
                _isBouncing = false
            }

            if startsDirectInteraction || event.momentumPhase == .began || isDiscreteWheelEvent {
                // Keep `_ignoresMomentumEvents` intact: AppKit may still emit the prior momentum tail.
                beginTracking(timestamp: event.timestamp, rubberBandCoefficient: AppKitScrollPhysics.rubberBandCoefficient)
            }

            let deltaY = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 10)
            let visualY = trackedVisualOffsetY(applyingDelta: deltaY, timestamp: event.timestamp)
            let nextOffset = CGPoint(x: contentOffset.x, y: visualY)
            // Detented wheel steps are excluded from row-animator travel.
            if isDiscreteWheelEvent { applyContentOffsetWithoutTravel(nextOffset) }
            else { applyContentOffset(nextOffset) }

            if !event.momentumPhase.isEmpty {
                let clamped = nearestScrollLocationInBounds(offset: contentOffset)
                if clamped != contentOffset {
                    _ignoresMomentumEvents = true
                    startRubberBandAnimation(to: clamped, velocityY: _scrollVelocityY)
                    return
                }
            }

            if isDiscreteWheelEvent {
                _isTracking = false
                let clamped = nearestScrollLocationInBounds(offset: contentOffset)
                if clamped != contentOffset {
                    scroll(to: clamped, preserveVelocity: false)
                    _scrollAnimationIsExcludedFromTravel = true // Set after `scroll(to:)`, which clears it.
                }
                return
            }

            if event.phase == .ended || event.phase == .cancelled, endTracking(cancelled: event.phase == .cancelled) { return }

            if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                _isTracking = false
                let clamped = nearestScrollLocationInBounds(offset: contentOffset)
                if clamped != contentOffset { scroll(to: clamped, preserveVelocity: false) }
            }
        }

        private final func beginTracking(timestamp: TimeInterval, rubberBandCoefficient: CGFloat) {
            let minY = minimumContentOffset.y, maxY = maximumContentOffset.y
            _isTracking = true
            _isBouncing = false
            _trackingRubberBandCoefficient = rubberBandCoefficient
            cancelCurrentScrolling()
            let currentY = contentOffset.y
            _trackingRawOffsetY = if currentY < minY {
                minY - inverseRubberBand(minY - currentY, dimension: bounds.height)
            } else if currentY > maxY {
                maxY + inverseRubberBand(currentY - maxY, dimension: bounds.height)
            } else {
                currentY
            }
            _scrollVelocityY = 0
            _prevScrollTime = timestamp
            _lastVelocitySampleTime = timestamp
        }

        private final func trackedVisualOffsetY(applyingDelta deltaY: CGFloat, timestamp now: TimeInterval) -> CGFloat {
            let minY = minimumContentOffset.y, maxY = maximumContentOffset.y
            let previousRawOffsetY = _trackingRawOffsetY
            _trackingRawOffsetY -= deltaY
            let visualY: CGFloat = if _trackingRawOffsetY < minY {
                minY - rubberBand(minY - _trackingRawOffsetY, dimension: bounds.height)
            } else if _trackingRawOffsetY > maxY {
                maxY + rubberBand(_trackingRawOffsetY - maxY, dimension: bounds.height)
            } else {
                _trackingRawOffsetY
            }
            let dt = now - _prevScrollTime, rawDisplacement = _trackingRawOffsetY - previousRawOffsetY
            if dt > 0, dt < 0.1, abs(rawDisplacement) > 0.5 {
                _scrollVelocityY = rawDisplacement / dt
                _lastVelocitySampleTime = now
            } else if now - _lastVelocitySampleTime >= 0.1 {
                _scrollVelocityY = 0
            }
            _prevScrollTime = now
            return visualY
        }

        private final func endTracking(cancelled: Bool) -> Bool {
            _isTracking = false
            let clamped = nearestScrollLocationInBounds(offset: contentOffset)
            if clamped != contentOffset {
                _ignoresMomentumEvents = true
                startRubberBandAnimation(to: clamped, velocityY: _scrollVelocityY)
                return true
            }
            return !cancelled && startMomentumAnimation(velocityY: _scrollVelocityY)
        }

        // MARK: Touch display

        fileprivate final func shouldScroll(with touch: NSTouch) -> Bool {
            touch.type == .direct && scrollerOverlay.hitTest(touch.location(in: self)) == nil
        }

        final func touchScrollTakesPrecedence(over other: NSGestureRecognizer) -> Bool {
            // Only preempt AppKit's synthetic mouse-drag pan on descendant rows, not custom row pans.
            guard other is NSPanGestureRecognizer,
                  let view = other.view, view !== self, view.isDescendant(of: self),
                  let action = other.action
            else { return false }
            return NSStringFromSelector(action) == "_panForLeftMouseRecognized:"
        }

        final func touchPanDidChange(_ recognizer: NSPanGestureRecognizer) {
            let timestamp = ProcessInfo.processInfo.systemUptime
            let viewportY = recognizer.location(in: self).y - bounds.origin.y
            switch recognizer.state {
            case .began: touchScrollBegan(atViewportY: viewportY, timestamp: timestamp)
            case .changed: touchScrollMoved(toViewportY: viewportY, timestamp: timestamp)
            case .ended: touchScrollEnded(cancelled: false, timestamp: timestamp)
            case .cancelled, .failed: touchScrollEnded(cancelled: true, timestamp: timestamp)
            default: break
            }
        }

        final func touchScrollBegan(atViewportY viewportY: CGFloat, timestamp: TimeInterval) {
            _isTouchPanning = true
            _touchPanViewportY = viewportY
            _lastScrollWheelViewportY = viewportY
            suppressAutoScroll()
            beginTracking(timestamp: timestamp, rubberBandCoefficient: AppKitScrollPhysics.touchRubberBandCoefficient)
        }

        final func touchScrollMoved(toViewportY viewportY: CGFloat, timestamp: TimeInterval) {
            guard _isTouchPanning else { return }
            let deltaY = viewportY - _touchPanViewportY
            _touchPanViewportY = viewportY
            _lastScrollWheelViewportY = viewportY
            suppressAutoScroll()
            applyContentOffset(.init(x: contentOffset.x, y: trackedVisualOffsetY(applyingDelta: deltaY, timestamp: timestamp)))
        }

        final func touchScrollEnded(cancelled: Bool, timestamp: TimeInterval) {
            guard _isTouchPanning else { return }
            _isTouchPanning = false
            suppressAutoScroll()
            if timestamp - _lastVelocitySampleTime >= 0.1 { _scrollVelocityY = 0 }
            // Touch has no native momentum; preserve any trackpad momentum suppression already active.
            let ignoredMomentumEvents = _ignoresMomentumEvents
            _ = endTracking(cancelled: cancelled)
            _ignoresMomentumEvents = ignoredMomentumEvents
        }

        private final func rubberBand(_ offset: CGFloat, dimension: CGFloat) -> CGFloat {
            AppKitScrollPhysics.elasticDelta(forReboundDelta: offset, dimension: dimension, coefficient: _trackingRubberBandCoefficient)
        }

        private final func inverseRubberBand(_ offset: CGFloat, dimension: CGFloat) -> CGFloat {
            AppKitScrollPhysics.reboundDelta(forElasticDelta: offset, dimension: dimension, coefficient: _trackingRubberBandCoefficient)
        }

        private final func startRubberBandAnimation(to target: CGPoint, velocityY: CGFloat) {
            _isTracking = false
            _isBouncing = true
            _momentumAnimation = nil
            // AppKit's elastic delta uses the opposite sign from visual velocity.
            _rubberBandAnimation = .init(targetOffset: target, initialPositionY: contentOffset.y - target.y, initialVelocityY: -velocityY)
            scrollingTarget = target
            ensureScrollingDisplayLink()
        }

        @discardableResult
        private final func startMomentumAnimation(velocityY: CGFloat) -> Bool {
            let duration = AppKitScrollPhysics.momentumDuration(initialVelocity: velocityY)
            guard duration > 0 else { return false }
            _isTracking = false
            _isBouncing = false
            _ignoresMomentumEvents = true
            _rubberBandAnimation = nil
            _momentumAnimation = .init(initialOffset: contentOffset, initialVelocityY: velocityY, duration: duration)
            scrollingTarget = nil
            ensureScrollingDisplayLink()
            return true
        }

        /// Programmatically springs to `offset`. Overrides must call `super`.
        open func scroll(to offset: CGPoint, angularFrequency: Double? = nil, preserveVelocity: Bool = true) {
            scrollingSerial &+= 1
            runScroll(to: offset, angularFrequency: angularFrequency, preserveVelocity: preserveVelocity)
        }

        /// Stops the programmatic scroll, momentum, or rebound in flight. Overrides must call `super`.
        open func cancelCurrentScrolling() {
            scrollingSerial &+= 1
            guard scrollingDisplayLink != nil || scrollingTarget != nil || _isBouncing
                || _rubberBandAnimation != nil || _momentumAnimation != nil
                || _scrollAnimationIsExcludedFromTravel || !scrollingContext.completed
            else { return }
            let current = contentOffset
            scrollingContext.setCurrent(current, vel: .zero)
            scrollingTarget = nil
            _isBouncing = false
            _rubberBandAnimation = nil
            _momentumAnimation = nil
            _scrollAnimationIsExcludedFromTravel = false
            // Keep `_ignoresMomentumEvents` intact for any in-flight native momentum tail.
            scrollingContext.setTarget(current)
            scrollingDisplayLink = nil
        }

        /// Shifts the offset and in-flight scroll state by `dy` without cancelling active motion.
        open func compensateScrollOffset(by dy: CGFloat) {
            guard dy != 0 else { return }
            scrollLedger.exclude(dy)
            let previousOffsetY = _contentOffset.y
            _contentOffset.y += dy
            withoutImplicitAnimation { setBoundsOrigin(_contentOffset) }
            needsLayout = true
            let minY = minimumContentOffset.y
            if _isTracking, previousOffsetY < minY || _contentOffset.y < minY {
                // `minY` stays fixed as content grows above, so invert top overscroll back to raw space.
                _trackingRawOffsetY = _contentOffset.y < minY
                    ? minY - inverseRubberBand(minY - _contentOffset.y, dimension: bounds.height)
                    : _contentOffset.y
            } else {
                _trackingRawOffsetY += dy
            }
            _momentumAnimation?.initialOffset.y += dy
            _rubberBandAnimation?.targetOffset.y += dy
            shiftScrollingTarget(by: dy)
        }

        final func handleScrollingAnimation(_ frame: DisplayLinkFrame) {
            if _isTracking || _isVerticalScrollerTracking { cancelCurrentScrolling(); return }

            if var rb = _rubberBandAnimation {
                rb.elapsedTime += min(1 / 30, frame.duration)
                let displacement = AppKitScrollPhysics.elasticDelta(initialPosition: rb.initialPositionY, initialVelocity: rb.initialVelocityY, elapsedTime: rb.elapsedTime)
                let rounded = AppKitScrollPhysics.roundToDevicePixelTowardZero(displacement)
                if rounded == 0, rb.elapsedTime > 0.024 {
                    applyContentOffset(rb.targetOffset)
                    cancelCurrentScrolling()
                } else {
                    _rubberBandAnimation = rb
                    applyContentOffset(.init(x: rb.targetOffset.x, y: rb.targetOffset.y + rounded))
                }
                return
            }

            if var m = _momentumAnimation {
                m.elapsedTime += min(1 / 30, frame.duration)
                let displacement = AppKitScrollPhysics.momentumDisplacement(initialVelocity: m.initialVelocityY, elapsedTime: m.elapsedTime, duration: m.duration)
                let proposed = CGPoint(x: m.initialOffset.x, y: m.initialOffset.y + displacement)
                let clamped = nearestScrollLocationInBounds(offset: proposed)
                if proposed != clamped {
                    let visualOverscroll = AppKitScrollPhysics.elasticDelta(forReboundDelta: proposed.y - clamped.y, dimension: bounds.height)
                    let velocity = AppKitScrollPhysics.momentumVelocity(initialVelocity: m.initialVelocityY, elapsedTime: m.elapsedTime, duration: m.duration)
                    applyContentOffset(.init(x: clamped.x, y: clamped.y + visualOverscroll))
                    startRubberBandAnimation(to: clamped, velocityY: velocity)
                } else if m.elapsedTime >= m.duration {
                    applyContentOffset(proposed)
                    cancelCurrentScrolling()
                } else {
                    _momentumAnimation = m
                    applyContentOffset(proposed)
                }
                return
            }

            if scrollingContext.completed { cancelCurrentScrolling(); return }
            scrollingContext.update(withDeltaTime: min(1 / 30, frame.duration))
            let loc = springFrameWithinBounds()
            if _scrollAnimationIsExcludedFromTravel { applyContentOffsetWithoutTravel(loc) }
            else { applyContentOffset(loc) }
        }

        open func setContentOffset(_ contentOffset: CGPoint, animated: Bool) {
            if animated { scroll(to: contentOffset) }
            else { cancelCurrentScrolling(); applyContentOffsetWithoutTravel(contentOffset) }
        }

        fileprivate final func applyContentOffset(_ contentOffset: CGPoint) {
            withoutImplicitAnimation { self.contentOffset = contentOffset }
        }
    }

#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

extension ListScrollView: @MainActor DisplayLinkDelegate {
    public func displayLink(_: DisplayLink, didUpdate frame: DisplayLinkFrame) { handleScrollingAnimation(frame) }
}

extension ListScrollView {
    func isContentOffsetWithinBounds(offset: CGPoint) -> Bool {
        let min = minimumContentOffset, max = maximumContentOffset
        return offset.x >= min.x && offset.x <= max.x && offset.y >= min.y && offset.y <= max.y
    }

    func nearestScrollLocationInBounds(offset: CGPoint) -> CGPoint {
        let min = minimumContentOffset, max = maximumContentOffset
        return .init(x: CGFloat.minimum(CGFloat.maximum(min.x, offset.x), max.x), y: CGFloat.minimum(CGFloat.maximum(min.y, offset.y), max.y))
    }

    /// Retargets an active programmatic scroll without changing its velocity, pace, or `scrollingSerial`.
    func retargetScrolling(to offset: CGPoint) {
        guard let current = scrollingTarget else { return }
        let target = nearestScrollLocationInBounds(offset: offset)
        guard target != current else { return }
        runScroll(to: target, angularFrequency: scrollingContext.y.angularFrequency)
    }

    fileprivate func ensureScrollingDisplayLink() {
        guard scrollingDisplayLink == nil else { return }
        let link = DisplayLink(context: .view(self), preferredFrameRateRange: .list)
        link.delegate = self
        scrollingDisplayLink = link
        #if canImport(UIKit)
            scrollingClock = DisplayLinkClock()
        #endif
    }

    fileprivate func runScroll(to offset: CGPoint, angularFrequency: Double? = nil, preserveVelocity: Bool = true) {
        #if !canImport(UIKit) && canImport(AppKit)
            _rubberBandAnimation = nil
            _momentumAnimation = nil
            _isBouncing = false
            _scrollAnimationIsExcludedFromTravel = false
        #endif
        let target = nearestScrollLocationInBounds(offset: offset)
        let vel = preserveVelocity ? CGPoint(x: scrollingContext.x.velocity, y: scrollingContext.y.velocity) : .zero
        scrollingContext.setCurrent(.init(x: ceil(contentOffset.x), y: ceil(contentOffset.y)), vel: vel)
        let frequency = angularFrequency.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? Self.defaultScrollingAngularFrequency
        scrollingContext.x.angularFrequency = frequency
        scrollingContext.y.angularFrequency = frequency
        scrollingContext.setTarget(.init(x: ceil(target.x), y: ceil(target.y)))
        scrollingTarget = target
        ensureScrollingDisplayLink()
    }

    fileprivate func reconcileOffsetWithContentSize() {
        #if canImport(UIKit)
            // A scroll or animated correction under a resting finger still belongs to the list.
            let correctsUnderAFinger = scrollingTarget != nil || animatesContentSizeCorrection
            if correctsUnderAFinger ? (isDragging || isDecelerating) : isScrollOffsetOwnedByUser { return }
        #elseif canImport(AppKit)
            guard !isScrollOffsetOwnedByUser else { return }
        #endif
        if let target = scrollingTarget {
            let clamped = nearestScrollLocationInBounds(offset: target)
            if clamped != target { runScroll(to: clamped, angularFrequency: isReboundingFromOverscroll ? nil : scrollingContext.y.angularFrequency) }
            return
        }
        let clamped = nearestScrollLocationInBounds(offset: contentOffset)
        guard clamped != contentOffset else { return }
        if animatesContentSizeCorrection { scroll(to: clamped, preserveVelocity: false) }
        else { applyContentOffsetWithoutTravel(clamped) }
    }

    fileprivate func shiftScrollingTarget(by dy: CGFloat) {
        guard var target = scrollingTarget else { return }
        target.y += dy
        scrollingTarget = target
        scrollingContext.setCurrent(.init(x: scrollingContext.x.value, y: scrollingContext.y.value + dy),
                                    vel: .init(x: scrollingContext.x.velocity, y: scrollingContext.y.velocity))
        scrollingContext.setTarget(.init(x: ceil(target.x), y: ceil(target.y)))
    }

    /// Clamps the spring to `[min(bound, current), max(bound, current)]` so retargets cannot overshoot while out-of-bounds clamps can return.
    fileprivate func springFrameWithinBounds() -> CGPoint {
        let min = minimumContentOffset, max = maximumContentOffset, cur = contentOffset
        return .init(
            x: CGFloat.minimum(CGFloat.maximum(scrollingContext.x.value, CGFloat.minimum(min.x, cur.x)), CGFloat.maximum(max.x, cur.x)),
            y: CGFloat.minimum(CGFloat.maximum(scrollingContext.y.value, CGFloat.minimum(min.y, cur.y)), CGFloat.maximum(max.y, cur.y))
        )
    }

    fileprivate func applyContentOffsetWithoutTravel(_ offset: CGPoint) {
        scrollLedger.exclude(offset.y - contentOffset.y)
        applyContentOffset(offset)
    }

    static var autoScrollSuppressionWindow: TimeInterval { 0.25 }

    /// Debounces auto-scroll suppression for `autoScrollSuppressionWindow` seconds in `.common` run loop modes.
    func suppressAutoScroll() {
        isAutoScrollSuppressed = true
        autoScrollSuppressionDeadline = CACurrentMediaTime() + Self.autoScrollSuppressionWindow
        guard autoScrollSuppressionTimer == nil else { return }
        scheduleAutoScrollSuppressionTimer(delay: Self.autoScrollSuppressionWindow)
    }

    private func scheduleAutoScrollSuppressionTimer(delay: TimeInterval) {
        let timer = Timer(timeInterval: max(0.001, delay), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleAutoScrollSuppressionTimer() }
        }
        autoScrollSuppressionTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func handleAutoScrollSuppressionTimer() {
        autoScrollSuppressionTimer = nil
        let remaining = autoScrollSuppressionDeadline - CACurrentMediaTime()
        if remaining > 0.001 { scheduleAutoScrollSuppressionTimer(delay: remaining); return }
        isAutoScrollSuppressed = false
        // Only trigger layout when out of bounds; unconditional invalidation causes a 4 Hz loop under a resting finger on UIKit.
        guard !isContentOffsetWithinBounds(offset: contentOffset) else { return }
        #if canImport(UIKit)
            setNeedsLayout()
        #elseif canImport(AppKit)
            needsLayout = true
        #endif
    }

    /// Keeps a bottom-anchored list pinned across viewport height changes, riding any active host animation.
    func keepBottomAcrossResize() {
        let height = bounds.height
        guard height > 0, let previous = lastLaidOutViewportSize?.height, previous > 0, previous != height,
              !isScrollOffsetOwnedByUser
        else { return }
        let previousBottom = ceil(max(minimumContentOffset.y, contentSize.height - previous + adjustedContentInset.bottom))
        guard contentOffset.y >= previousBottom - 1 else { return }
        let dy = maximumContentOffset.y - contentOffset.y
        guard dy != 0 else { return }
        scrollLedger.exclude(dy)
        contentOffset.y += dy
    }

    func suppressAutoScrollIfViewportResized() {
        let size = bounds.size
        // Ignore zero-area layout passes so initial Auto Layout doesn't look like a resize.
        guard size.width > 0, size.height > 0 else { return }
        defer { lastLaidOutViewportSize = size }
        guard let previous = lastLaidOutViewportSize, previous != size else { return }
        suppressAutoScroll()
    }
}

public extension ListScrollView {
    /// The minimum point (in content view coordinates) that the view can be scrolled.
    var minimumContentOffset: CGPoint { .init(x: -adjustedContentInset.left, y: -adjustedContentInset.top) }

    /// The maximum point (in content view coordinates) that the view can be scrolled.
    var maximumContentOffset: CGPoint {
        let min = minimumContentOffset
        return .init(
            x: ceil(max(min.x, resolvedContentSize.width - bounds.width + adjustedContentInset.right)),
            y: ceil(max(min.y, resolvedContentSize.height - bounds.height + adjustedContentInset.bottom))
        )
    }

    /// Whether the list is under the reader's control (active scroll, rebound, or suppression window).
    var isUserInteractingWithScroll: Bool { isScrollOffsetOwnedByUser || isReboundingFromOverscroll || isAutoScrollSuppressed }

    /// Whether a finger, trackpad, or platform momentum currently owns the content offset.
    var isScrollOffsetOwnedByUser: Bool {
        #if canImport(UIKit)
            isTracking || isDragging || isDecelerating
        #elseif canImport(AppKit)
            isTracking
        #endif
    }

    /// Whether a finger or pointer is actively holding the content (excludes momentum and rebounds).
    var isReaderHoldingScroll: Bool {
        #if canImport(UIKit)
            isTracking || isDragging
        #elseif canImport(AppKit)
            _isTracking || _isVerticalScrollerTracking
        #endif
    }

    /// Returns whether the vertical offset is at or past the bottom edge within `tolerance`.
    func isScrolledToBottom(tolerance: CGFloat = 1) -> Bool {
        maximumContentOffset.y - contentOffset.y <= (tolerance.isFinite ? max(0, tolerance) : 0)
    }
}

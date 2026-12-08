//
//  Created by ktiays on 2025/2/18.
//  Copyright (c) 2025 ktiays. All rights reserved.
//

import DisplayLink
import QuartzCore

#if canImport(UIKit)
    import UIKit

    open class ListScrollView: UIScrollView {
        // Members that are not open are `final`, so the list's calls into
        // them stay direct now that `ListView` is open. See `ListView`.

        /// Bound to this view, so it ticks with the display showing it and
        /// holds the view weakly. `CADisplayLink(target:)` did neither: it
        /// ticked with the main screen wherever the list was, and kept the
        /// list alive until the scroll it was running had landed.
        final var scrollingDisplayLink: DisplayLink?
        static let defaultScrollingAngularFrequency: Double = 10
        final var scrollingContext = SoftSpring2D(
            angularFrequency: defaultScrollingAngularFrequency,
            dampingRatio: 1,
            threshold: 0.05
        )
        private final var scrollingClock = DisplayLinkClock()
        private final var scrollingTarget: CGPoint?

        /// Identifies the programmatic scroll in flight. Moved on by every
        /// scroll a caller starts and every one that ends; left alone when the
        /// running one is only retargeted. Whoever started a scroll compares
        /// against it to tell whether that scroll is still the one running.
        private(set) final var scrollingSerial: UInt = 0

        final var scrollLedger = ScrollLedger()

        /// While set, an offset that a content-size change pushed out of
        /// bounds travels to its new home instead of snapping there. A caller
        /// animating its rows has to move the viewport along with them, or the
        /// correction reads as a jump in the middle of the animation.
        final var animatesContentSizeCorrection = false

        /// See ``suppressAutoScroll()``.
        public private(set) var isAutoScrollSuppressed = false
        final var autoScrollSuppressionDeadline: CFTimeInterval = 0
        final var autoScrollSuppressionTimer: Timer?

        /// The viewport size the previous layout pass ran against. Offsets
        /// route through layout too, so a resize is only recognisable by
        /// comparing against what was laid out last.
        final var lastLaidOutViewportSize: CGSize?

        /// `UIScrollView` bounces as part of decelerating, which ownership
        /// already reports. Mirrors the AppKit property so the gate needs no
        /// platform split.
        final var isReboundingFromOverscroll: Bool { false }

        /// Where the finger currently holds the content, measured from the
        /// viewport's top edge, or `nil` when no finger is down.
        ///
        /// Viewport-relative on purpose: the consumer remembers it across the
        /// end of a gesture, and what stays put through momentum is the place
        /// on the glass, not a point in the content rushing past it.
        final var interactionLocationInViewportY: CGFloat? {
            guard isTracking else { return nil }
            return panGestureRecognizer.location(in: self).y - contentOffset.y
        }

        /// The minimum point (in content view coordinates) that the view can be scrolled.
        public final var minimumContentOffset: CGPoint {
            .init(x: -adjustedContentInset.left, y: -adjustedContentInset.top)
        }

        /// The maximum point (in content view coordinates) that the view can be scrolled.
        public final var maximumContentOffset: CGPoint {
            let min = minimumContentOffset
            return .init(
                x: ceil(max(min.x, contentSize.width - bounds.width + adjustedContentInset.right)),
                y: ceil(max(min.y, contentSize.height - bounds.height + adjustedContentInset.bottom))
            )
        }

        override open var contentSize: CGSize {
            get { super.contentSize }
            set {
                if super.contentSize != newValue {
                    let currentOffset = contentOffset
                    // Shrinking the content makes UIScrollView pull the offset
                    // back in by itself. That is a clamp, not a scroll, and
                    // inside a caller's block it would animate as one. Nor is
                    // it anyone's hand (``contentOffset``).
                    let wasClamping = clampsForContentSize
                    clampsForContentSize = true
                    withoutListAnimation { super.contentSize = newValue }
                    clampsForContentSize = wasClamping
                    // Only when it moved: `setContentOffset(_:animated:)` stops
                    // a fling even when handed the offset it already has, and
                    // streaming content grows under one on every update.
                    if contentOffset != currentOffset {
                        applyContentOffset(currentOffset)
                    }
                }
                reconcileOffsetWithContentSize()
            }
        }

        override open var contentOffset: CGPoint {
            get { super.contentOffset }
            set {
                guard super.contentOffset != newValue else { return }
                // A finger, or the momentum it leaves, moving the offset takes
                // over from a programmatic scroll in flight here, in the same
                // turn. The link's own check comes a tick later, and a busy
                // main thread can deliver the whole drag between two ticks:
                // the next tick then found the finger already lifted and put
                // the offset back where the spring had it, undoing the drag
                // at once (AppKit cancels as its gesture begins). Cancelled
                // after the write, so the scroll stops where the hand put it:
                // a tick already on its way finds nothing to move back.
                super.contentOffset = newValue
                // A finger resting on a list that is past an edge does not
                // take it over: the scroll holds there and brings it back in
                // once the finger lifts (``handleScrollingAnimation(_:)``).
                if scrollingTarget != nil, !clampsForContentSize,
                   isDragging || isDecelerating || (isTracking && isContentOffsetWithinBounds(offset: newValue))
                {
                    cancelCurrentScrolling()
                }
            }
        }

        /// Set while UIScrollView pulls the offset in after the content
        /// shrank: a clamp, not a hand on the list.
        private final var clampsForContentSize = false

        final func isContentOffsetWithinBounds(offset: CGPoint) -> Bool {
            let min = minimumContentOffset
            let max = maximumContentOffset
            return true
                && offset.x >= min.x && offset.x <= max.x
                && offset.y >= min.y && offset.y <= max.y
        }

        final func nearestScrollLocationInBounds(offset: CGPoint) -> CGPoint {
            let min = minimumContentOffset
            let max = maximumContentOffset
            return .init(
                x: CGFloat.minimum(CGFloat.maximum(min.x, offset.x), max.x),
                y: CGFloat.minimum(CGFloat.maximum(min.y, offset.y), max.y)
            )
        }

        /// Puts the offset back in bounds at the end of a layout pass. It runs
        /// even when the size is unchanged: a row shrinking above the anchor
        /// and one growing below it cancel out in the total while the offset
        /// still moved, and nothing else would notice it left the bounds.
        ///
        /// Whether the offset may sit outside the bounds is a question about
        /// who owns it, not about the offset itself: deferred measurement
        /// routinely shifts it past an edge on its way to the right place.
        private final func reconcileOffsetWithContentSize() {
            // A finger, momentum or a rebound already owns the offset. Those
            // either clamp themselves every frame or are holding a deliberate
            // overscroll, and interrupting one cancels the bounce. Asked of
            // ownership rather than of ``isUserInteractingWithScroll``: an
            // offset outside the content is wrong regardless of whether the
            // host is currently allowed to scroll, and this is the only thing
            // left running that would notice.
            // A scroll held under a resting finger, on its way back in from
            // past an edge, is still the list's, and still retargeted: only
            // a drag or momentum has the offset to itself. So is an animated
            // correction asked for while a finger rests — a row leaving the
            // end of a list the reader's finger is on: it waits under the
            // finger and travels back once it lifts, rather than standing
            // past the end until something lays the list out again.
            let correctsUnderAFinger = scrollingTarget != nil || animatesContentSizeCorrection
            if correctsUnderAFinger ? (isDragging || isDecelerating) : isScrollOffsetOwnedByUser {
                return
            }
            if let target = scrollingTarget {
                // A programmatic scroll keeps running, retargeted onto the new
                // edge so it lands there instead of short of it.
                let clamped = nearestScrollLocationInBounds(offset: target)
                if clamped != target {
                    // Still the same scroll, so still at the pace it was given.
                    runScroll(
                        to: clamped,
                        angularFrequency: isReboundingFromOverscroll ? nil : scrollingContext.y.angularFrequency
                    )
                }
                return
            }
            let clamped = nearestScrollLocationInBounds(offset: contentOffset)
            guard clamped != contentOffset else { return }
            if animatesContentSizeCorrection {
                scroll(to: clamped, preserveVelocity: false)
            } else {
                // Deferred measurement resizes the content over and over, so
                // an idle list lands on the new edge outright: animating every
                // correction restarts the slide on each pass and reads as the
                // list scrolling by itself.
                applyContentOffsetWithoutTravel(clamped)
            }
        }

        /// scroll to an offset
        ///
        /// The scroll view also calls this itself, to spring an offset left
        /// outside the content back into it. An override must call `super`.
        /// - Parameters:
        ///   - offset: where
        ///   - angularFrequency: bigger value will handle animation faster
        ///   - preserveVelocity: keep current velocity when retargeting
        open func scroll(
            to offset: CGPoint,
            angularFrequency: Double? = nil,
            preserveVelocity: Bool = true
        ) {
            scrollingSerial &+= 1
            runScroll(to: offset, angularFrequency: angularFrequency, preserveVelocity: preserveVelocity)
        }

        /// Points the programmatic scroll in flight somewhere else without
        /// starting a new one: it keeps its velocity, its pace and its
        /// ``scrollingSerial``. Does nothing when no such scroll is running
        /// or the target would not change.
        final func retargetScrolling(to offset: CGPoint) {
            guard let current = scrollingTarget else { return }
            let target = nearestScrollLocationInBounds(offset: offset)
            guard target != current else { return }
            runScroll(to: target, angularFrequency: scrollingContext.y.angularFrequency)
        }

        private final func runScroll(
            to offset: CGPoint,
            angularFrequency: Double? = nil,
            preserveVelocity: Bool = true
        ) {
            let target = nearestScrollLocationInBounds(offset: offset)
            // update the context, but we need to keep the velocity
            let velocity: CGPoint = if preserveVelocity {
                .init(
                    x: scrollingContext.x.velocity,
                    y: scrollingContext.y.velocity
                )
            } else {
                .init(x: 0, y: 0)
            }
            scrollingContext.setCurrent(
                .init(x: ceil(contentOffset.x), y: ceil(contentOffset.y)),
                vel: .init(x: velocity.x, y: velocity.y)
            )
            // Per call: a frequency one scroll asked for is not the next one's.
            // One the spring cannot run on — zero, negative, NaN, infinite —
            // would never arrive, so it falls back to the default as well.
            let frequency = angularFrequency.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
                ?? Self.defaultScrollingAngularFrequency
            scrollingContext.x.angularFrequency = frequency
            scrollingContext.y.angularFrequency = frequency
            scrollingContext.setTarget(.init(x: ceil(target.x), y: ceil(target.y)))
            scrollingTarget = target

            guard scrollingDisplayLink == nil else { return }
            let link = DisplayLink(context: .view(self), preferredFrameRateRange: .list)
            link.delegate = self
            scrollingDisplayLink = link
            scrollingClock = DisplayLinkClock()
        }

        /// Stops the programmatic scroll, momentum or rebound in flight where
        /// it is.
        ///
        /// The scroll view also calls this itself whenever a gesture or an
        /// unanimated offset takes over, sometimes once a frame. An override
        /// must call `super` and should stay cheap.
        open func cancelCurrentScrolling() {
            scrollingSerial &+= 1
            guard scrollingDisplayLink != nil
                || scrollingTarget != nil
                || !scrollingContext.completed
            else { return }
            let currentContentOffset = contentOffset
            scrollingContext.setCurrent(
                .init(x: currentContentOffset.x, y: currentContentOffset.y),
                vel: .init(x: 0, y: 0)
            )
            let wasScrolling = scrollingTarget != nil
            scrollingTarget = nil
            scrollingContext.setTarget(.init(x: currentContentOffset.x, y: currentContentOffset.y))
            scrollingDisplayLink = nil
            // A scroll stopped on its way back from past an edge would leave
            // the offset out there, with blank space beyond the content,
            // until something else laid the list out. Unless a drag or
            // momentum holds it, or the caller is about to set the offset
            // itself, it is put straight back in: not through
            // ``reconcileOffsetWithContentSize()``, which inside an animated
            // apply would start another scroll from here.
            if wasScrolling, !placesOffsetAfterCancel, !isDragging, !isDecelerating,
               !isContentOffsetWithinBounds(offset: currentContentOffset)
            {
                applyContentOffsetWithoutTravel(nearestScrollLocationInBounds(offset: currentContentOffset))
            }
        }

        /// Set while the list cancels a scroll only to put the offset
        /// somewhere itself, so the cancel does not move it first.
        private final var placesOffsetAfterCancel = false

        /// Cancels the scroll in flight without putting the offset back
        /// inside the content: the caller places it next.
        private final func cancelPlacingTheOffsetAfter() {
            let wasPlacing = placesOffsetAfterCancel
            placesOffsetAfterCancel = true
            defer { placesOffsetAfterCancel = wasPlacing }
            cancelCurrentScrolling()
        }

        /// Shifts the current offset and any in-flight programmatic scroll by
        /// `dy` without cancelling it. Deferred height correction uses this so
        /// rows above the viewport can change size while visible rows stay
        /// visually stationary.
        ///
        /// Overridable so a subclass holding positions in content space can
        /// move them along, as the list does for a row animator. An override
        /// must call `super`, which is what actually moves the offset.
        open func compensateScrollOffset(by dy: CGFloat) {
            guard dy != 0 else { return }
            // The whole point of this shift is that the reader cannot see it.
            // Animating it is exactly how it becomes visible — and by the same
            // argument it is not travel a row animator may spring on.
            scrollLedger.exclude(dy)
            withoutListAnimation { super.contentOffset.y += dy }
            if var target = scrollingTarget {
                target.y += dy
                scrollingTarget = target
                scrollingContext.setCurrent(
                    .init(x: scrollingContext.x.value, y: scrollingContext.y.value + dy),
                    vel: .init(
                        x: scrollingContext.x.velocity,
                        y: scrollingContext.y.velocity
                    )
                )
                scrollingContext.setTarget(.init(x: ceil(target.x), y: ceil(target.y)))
            }
        }

        final func handleScrollingAnimation(_ frame: DisplayLinkFrame) {
            // A drag, or the momentum and the bounce it leaves, owns the
            // offset, and UIKit brings one past an edge back itself.
            if isDragging || isDecelerating || scrollingContext.completed {
                cancelCurrentScrolling()
                return
            }
            if isTracking {
                let edge = nearestScrollLocationInBounds(offset: contentOffset)
                guard edge != contentOffset else {
                    cancelCurrentScrolling()
                    return
                }
                // A finger resting on a list still on its way back from past
                // an edge — a tap on a row, say — ends the scroll it came in
                // on, as anywhere, but the offset still has to come back in:
                // cancelled out there, it left blank space beyond the last
                // row, since a touch that never drags gives UIKit nothing to
                // bounce. It is held where it is, aimed at the nearest edge,
                // and goes there once the finger lifts — or gives way to the
                // drag the touch turns into.
                if scrollingTarget != edge {
                    scroll(to: edge, preserveVelocity: false)
                }
                scrollingContext.setCurrent(
                    .init(x: contentOffset.x, y: contentOffset.y),
                    vel: .init(x: 0, y: 0)
                )
                _ = scrollingClock.elapsed(at: frame)
                return
            }
            // Timestamps rather than `frame.duration`, which UIKit quotes at
            // the display's fastest rate however fast the link really runs.
            let delta = min(1 / 30, scrollingClock.elapsed(at: frame))
            scrollingContext.update(withDeltaTime: delta)
            applyContentOffset(springFrameWithinBounds())
        }

        /// The spring's position, kept from going any further outside the
        /// bounds than the offset already is — the AppKit rule.
        ///
        /// Content shrinking under an offset at its end, a row leaving the
        /// bottom, leaves the offset past the new end, and the correction
        /// is a scroll back from there (``reconcileOffsetWithContentSize()``).
        /// A plain clamp made its first step the whole way: every row on
        /// screen moved by the row's height in one frame (a chat's typing
        /// row, 36 pt, AirBuild 2026-11-25).
        private final func springFrameWithinBounds() -> CGPoint {
            let min = minimumContentOffset
            let max = maximumContentOffset
            let current = contentOffset
            return .init(
                x: CGFloat.minimum(
                    CGFloat.maximum(scrollingContext.x.value, CGFloat.minimum(min.x, current.x)),
                    CGFloat.maximum(max.x, current.x)
                ),
                y: CGFloat.minimum(
                    CGFloat.maximum(scrollingContext.y.value, CGFloat.minimum(min.y, current.y)),
                    CGFloat.maximum(max.y, current.y)
                )
            )
        }

        override open func setContentOffset(_ contentOffset: CGPoint, animated: Bool) {
            if animated {
                scroll(to: contentOffset)
            } else {
                cancelPlacingTheOffsetAfter()
                applyContentOffsetWithoutTravel(contentOffset)
            }
        }

        /// Moves the offset without calling it travel.
        ///
        /// A jump to an arbitrary offset and a clamp back inside the bounds
        /// both relocate the reader rather than carry them, so neither is
        /// scrolling a row animator should answer.
        private final func applyContentOffsetWithoutTravel(_ offset: CGPoint) {
            scrollLedger.exclude(offset.y - contentOffset.y)
            applyContentOffset(offset)
        }

        /// The funnel for every offset this class owns: display-link ticks, the
        /// clamp after a content-size change, and the unanimated branch of
        /// `setContentOffset`. None of those is a scroll anyone asked for, so
        /// none may ride an animation the caller happens to have open. The
        /// scrolls this class does animate run off the display link, which the
        /// suppression never touches; the public setter is left alone, since
        /// animating that one is a fair thing for a host to ask for.
        private final func applyContentOffset(_ contentOffset: CGPoint) {
            withoutListAnimation {
                super.setContentOffset(contentOffset, animated: false)
            }
        }

        override open func layoutSubviews() {
            super.layoutSubviews()
            // Before the suppression below, which records the new size.
            keepBottomAcrossResize()
            // Both of these before `layoutContent`, so the content-size change
            // it makes already sees the suppression.
            suppressAutoScrollIfViewportResized()
            // The platform's own drag and deceleration never call into this
            // class, so the tail after one is armed from here.
            if isTracking || isDragging || isDecelerating {
                suppressAutoScroll()
            }
            // Every offset change ends up here — changing the bounds is what
            // scrolling is — so this is where travel is counted, including the
            // dragging and deceleration `UIScrollView` performs without ever
            // calling into this class.
            scrollLedger.accrue(offsetY: contentOffset.y)
            layoutContent()
        }

        /// Where a subclass lays out its content, once per layout pass. Mirrors
        /// the AppKit hook so `ListView` needs no platform split.
        ///
        /// `ListView` mounts, places and recycles its rows here; a subclass of
        /// it must call `super`.
        open func layoutContent() {}

        override open func didMoveToWindow() {
            super.didMoveToWindow()
            landScrollingOutsideTheDisplayLink()
            windowDidChange()
        }

        /// Lands a programmatic scroll the display link can no longer be
        /// trusted to finish. See the AppKit twin.
        private final func landScrollingOutsideTheDisplayLink() {
            guard let target = scrollingTarget else { return }
            cancelPlacingTheOffsetAfter()
            // Inside the content, where the list stands now: a target the
            // content moved away from while a finger rested is not.
            applyContentOffsetWithoutTravel(nearestScrollLocationInBounds(offset: target))
        }

        /// Where a subclass hears about the view changing windows, after the
        /// scroll view has landed whatever its link was animating.
        ///
        /// `ListView` settles its row animator here; a subclass of it must
        /// call `super`.
        open func windowDidChange() {}

        final func addRowSubview(_ view: UIView) {
            addSubview(view)
        }
    }

#elseif canImport(AppKit)
    import AppKit

    enum AppKitScrollPhysics {
        // AppKit exports distinct hyperbolic coefficients for trackpads and
        // touch input. macOS trackpad scrolling uses 0.075; 0.55 is the touch
        // coefficient used by UIKit-style rubber banding.
        static let rubberBandCoefficient: CGFloat = 0.075
        static let touchRubberBandCoefficient: CGFloat = 0.55
        static let reboundAmplitude: CGFloat = 0.31
        static let reboundPeriod: TimeInterval = 1.6
        static let reboundStiffness: CGFloat = 20
        static let maximumReboundVelocity: CGFloat = 20_000

        static func elasticDelta(
            forReboundDelta delta: CGFloat,
            dimension: CGFloat,
            coefficient: CGFloat = rubberBandCoefficient
        ) -> CGFloat {
            guard dimension > 0 else { return 0 }
            let magnitude = abs(delta)
            let elasticMagnitude = dimension * magnitude * coefficient
                / (dimension + magnitude * coefficient)
            return delta < 0 ? -elasticMagnitude : elasticMagnitude
        }

        static func reboundDelta(
            forElasticDelta delta: CGFloat,
            dimension: CGFloat,
            coefficient: CGFloat = rubberBandCoefficient
        ) -> CGFloat {
            guard dimension > 0 else { return 0 }
            let magnitude = abs(delta)
            guard magnitude < dimension else { return delta }
            let reboundMagnitude = magnitude * dimension
                / (coefficient * (dimension - magnitude))
            return delta < 0 ? -reboundMagnitude : reboundMagnitude
        }

        /// Matches `_NSElasticDeltaForTimeDelta` without linking private SPI.
        static func elasticDelta(
            initialPosition: CGFloat,
            initialVelocity: CGFloat,
            elapsedTime: TimeInterval
        ) -> CGFloat {
            let clampedVelocity = min(
                maximumReboundVelocity,
                max(-maximumReboundVelocity, initialVelocity)
            )
            let decay = exp(-elapsedTime * reboundStiffness / reboundPeriod)
            return (initialPosition - elapsedTime * clampedVelocity * reboundAmplitude) * decay
        }

        static func momentumDuration(initialVelocity: CGFloat) -> TimeInterval {
            guard initialVelocity != 0 else { return 0 }
            return cbrt(abs(initialVelocity) / 4_000)
        }

        static func momentumDisplacement(
            initialVelocity: CGFloat,
            elapsedTime: TimeInterval,
            duration: TimeInterval
        ) -> CGFloat {
            guard duration > 0 else { return 0 }
            let progress = min(1, max(0, elapsedTime / duration))
            let remainingVelocityFraction = pow(1 - progress, 4)
            return initialVelocity * duration / 4 * (1 - remainingVelocityFraction)
        }

        static func momentumVelocity(
            initialVelocity: CGFloat,
            elapsedTime: TimeInterval,
            duration: TimeInterval
        ) -> CGFloat {
            guard duration > 0 else { return 0 }
            let progress = min(1, max(0, elapsedTime / duration))
            return initialVelocity * pow(1 - progress, 3)
        }

        static func roundToDevicePixelTowardZero(_ value: CGFloat) -> CGFloat {
            var value = value
            let roundedValue = round(value)
            if abs(value - roundedValue) < 0.125 {
                value = roundedValue
            }
            return value > 0 ? ceil(value - 0.5) : floor(value + 0.5)
        }
    }

    private final class ListOverlayScroller: NSScroller {
        weak var owner: ListScrollView?
        weak var overlay: ListScrollerOverlay?

        nonisolated override class var isCompatibleWithOverlayScrollers: Bool {
            self == ListOverlayScroller.self
        }

        override func mouseDown(with event: NSEvent) {
            owner?.verticalScrollerTrackingDidBegin()
            overlay?.isHandlingScrollerInteraction = true
            defer {
                overlay?.isHandlingScrollerInteraction = false
                owner?.verticalScrollerTrackingDidEnd()
            }
            super.mouseDown(with: event)
        }
    }

    private final class ListScrollerDocumentView: NSView {
        nonisolated override var isFlipped: Bool { true }
    }

    private final class ListScrollerOverlay: NSScrollView {
        weak var owner: ListScrollView?
        var isSynchronizing = false
        /// True only while NSScroller itself owns a mouse interaction. Wheel
        /// observation must never feed the driver's private offset back into the list.
        var isHandlingScrollerInteraction = false
        /// Set whenever geometry inputs changed and `NSScrollView.layout()`
        /// genuinely needs to tile. Pure scroll frames only reposition the
        /// overlay's origin and update the clip view, so re-tiling on every
        /// frame is pure waste.
        var needsGeometryLayout = true
        private var lastLaidOutSize: CGSize = .zero

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            needsGeometryLayout = true
        }

        override func layout() {
            guard needsGeometryLayout || frame.size != lastLaidOutSize else { return }
            lastLaidOutSize = frame.size
            needsGeometryLayout = false
            super.layout()
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard !isHidden, let hitView = super.hitTest(point),
                  let verticalScroller
            else { return nil }
            return hitView === verticalScroller || hitView.isDescendant(of: verticalScroller)
                ? hitView
                : nil
        }

        override func scrollWheel(with event: NSEvent) {
            owner?.scrollWheel(with: event)
        }

        func observeScrollWheel(_ event: NSEvent) {
            guard !isHidden else { return }
            // AppKit needs the real event to drive overlay visibility and its
            // native elastic knob. Driver offsets never flow back unless the
            // user is directly interacting with NSScroller.
            isSynchronizing = true
            defer { isSynchronizing = false }
            super.scrollWheel(with: event)
        }

        override func reflectScrolledClipView(_ clipView: NSClipView) {
            super.reflectScrolledClipView(clipView)
            guard clipView === contentView,
                  !isSynchronizing,
                  isHandlingScrollerInteraction
            else { return }
            owner?.nativeScrollerDidScroll(to: clipView.bounds.origin.y)
        }
    }

    /// Target and delegate of the touch-display pan. A separate object so the
    /// Objective-C surface it needs stays off the open scroll view.
    @MainActor
    private final class ListTouchPanDriver: NSObject, NSGestureRecognizerDelegate {
        weak var owner: ListScrollView?

        @objc func handlePan(_ recognizer: NSPanGestureRecognizer) {
            owner?.touchPanDidChange(recognizer)
        }

        func gestureRecognizer(_: NSGestureRecognizer, shouldReceive touch: NSTouch) -> Bool {
            owner?.shouldScroll(with: touch) ?? false
        }

        func gestureRecognizer(
            _: NSGestureRecognizer,
            shouldBeRequiredToFailBy other: NSGestureRecognizer
        ) -> Bool {
            owner?.touchScrollTakesPrecedence(over: other) ?? false
        }

        func gestureRecognizerShouldBegin(_ recognizer: NSGestureRecognizer) -> Bool {
            guard let owner, let pan = recognizer as? NSPanGestureRecognizer else { return true }
            // The list scrolls one way. A sideways drag belongs to whatever
            // is inside the row; magnitudes only, so flipping cannot matter.
            let translation = pan.translation(in: owner)
            return abs(translation.y) >= abs(translation.x)
        }
    }

    open class ListScrollView: NSView {
        // Members that are not open are `final`, so the list's calls into
        // them stay direct now that `ListView` is open. See `ListView`.

        nonisolated override open var isFlipped: Bool {
            true
        }

        /// Whether the list draws a scroller.
        ///
        /// Named after `UIScrollView`'s property, which the UIKit side of this
        /// class inherits for real, so a host that wants no scroller says the
        /// same sentence on both platforms.
        ///
        /// This is one more reason *not* to show a scroller, not a second
        /// mechanism: it feeds the same geometry pass that already decides
        /// whether the content is long enough to warrant one, so turning it
        /// off also stops that pass from tiling a scroller nobody can see.
        open var showsVerticalScrollIndicator: Bool = true {
            didSet {
                guard showsVerticalScrollIndicator != oldValue else { return }
                needsLayout = true
            }
        }

        final var scrollingDisplayLink: DisplayLink?
        static let defaultScrollingAngularFrequency: Double = 16
        final var scrollingContext = SoftSpring2D(
            angularFrequency: defaultScrollingAngularFrequency,
            dampingRatio: 1,
            threshold: 0.05
        )
        private final var scrollingTarget: CGPoint?

        /// Identifies the programmatic scroll in flight. Moved on by every
        /// scroll a caller starts and every one that ends; left alone when the
        /// running one is only retargeted. Whoever started a scroll compares
        /// against it to tell whether that scroll is still the one running.
        private(set) final var scrollingSerial: UInt = 0

        final var scrollLedger = ScrollLedger()

        private final var _contentOffset: CGPoint = .zero
        private final var _contentSize: CGSize = .zero

        /// Whether the user is currently interacting with scroll (trackpad/mouse).
        /// Internal (not private) so integration tests can simulate a grip.
        final var _isTracking: Bool = false
        final var isTracking: Bool {
            _isTracking || _momentumAnimation != nil || _isVerticalScrollerTracking
        }

        /// Raw (un-rubber-banded) Y offset during user scroll tracking.
        /// Delta is always applied to this value; rubber-band is applied only for display.
        private final var _trackingRawOffsetY: CGFloat = 0

        /// How hard the edge resists the gesture in progress. A finger on the
        /// display pulls the content further past an edge than a trackpad does.
        private final var _trackingRubberBandCoefficient = AppKitScrollPhysics.rubberBandCoefficient

        /// True while a finger on a touch display is dragging the list.
        ///
        /// AppKit turns a touch into scroll-wheel events only for views it
        /// takes for a non-AppKit framework's; a plain `NSView` overriding
        /// `scrollWheel(with:)` receives nothing. So the touch is tracked by a
        /// pan recognizer of our own, and feeds the same raw-offset tracking
        /// the wheel does.
        private final var _isTouchPanning = false
        private final var _touchPanViewportY: CGFloat = 0
        private final let touchPanDriver = ListTouchPanDriver()

        /// Where the pointer last delivered a scroll event, measured from the
        /// viewport's top edge. See the UIKit twin for why viewport-relative.
        ///
        /// Kept after the gesture ends: unlike a lifted finger, the pointer is
        /// still on screen, and the next wheel event will land in nearly the
        /// same place.
        private final var _lastScrollWheelViewportY: CGFloat?
        final var interactionLocationInViewportY: CGFloat? { _lastScrollWheelViewportY }

        /// True while AppKit-style overscroll rebound is active.
        private final var _isBouncing: Bool = false

        /// True while native momentum events are superseded by ListViewKit's
        /// AppKit-matched momentum or rebound animation.
        private final var _ignoresMomentumEvents: Bool = false

        /// True while the running programmatic scroll belongs to a discrete
        /// wheel — the clamp back in bounds after its notches overran an edge.
        /// Its motion is excluded from travel the same way the notches were:
        /// rows that stayed rigid through the scroll must not spring on the
        /// way back.
        private final var _scrollAnimationIsExcludedFromTravel: Bool = false

        /// Estimated raw scroll velocity (points/sec) for momentum and rebound handoff.
        private final var _scrollVelocityY: CGFloat = 0
        private final var _prevScrollTime: CFTimeInterval = 0
        private final var _lastVelocitySampleTime: CFTimeInterval = 0

        private struct MomentumAnimation {
            var initialOffset: CGPoint
            let initialVelocityY: CGFloat
            let duration: TimeInterval
            var elapsedTime: TimeInterval = 0
        }

        private final var _momentumAnimation: MomentumAnimation?

        private struct RubberBandAnimation {
            var targetOffset: CGPoint
            let initialPositionY: CGFloat
            let initialVelocityY: CGFloat
            var elapsedTime: TimeInterval = 0
        }

        private final var _rubberBandAnimation: RubberBandAnimation?

        private final let scrollerOverlay = ListScrollerOverlay(frame: .zero)
        private final let scrollerDocumentView = ListScrollerDocumentView(frame: .zero)
        private final var _isVerticalScrollerTracking = false
        private final var isAddingRowSubview = false
        private final var lastScrollerFlashAt: CFTimeInterval = 0
        private static let overlayEndpointInset: CGFloat = ceil(NSScroller.scrollerWidth(
            for: .regular,
            scrollerStyle: .overlay
        ) / 2)
        /// Minimum interval between programmatic `flashScrollers()` calls while
        /// continuously scrolling. AppKit keeps an overlay scroller visible for
        /// ~0.8s after each flash, so coalescing avoids cancelling and
        /// recreating CoreFoundation's hide timer 120 times per second.
        private static let scrollerFlashCoalesceInterval: CFTimeInterval = 0.25

        /// Everything ``applyScrollerGeometry(_:)`` reads. Re-tiling an
        /// `NSScrollView` walks the view tree, re-runs Auto Layout, and
        /// re-derives scroller metrics — an order of magnitude more work than
        /// a scroll frame's own layout. None of it depends on the content
        /// offset, so the pass runs only when one of these inputs moves.
        private struct ScrollerGeometry: Equatable {
            var boundsSize: CGSize
            /// Normalized to zero while hidden so a growing content size cannot
            /// re-tile a scroller nobody can see.
            var scrollableRange: CGFloat
            var showsScroller: Bool
            /// Padding that keeps overlay knob endpoints clear of rounded
            /// window corners, already netted against the overlay's own safe
            /// area so an underlapping titlebar is not counted twice.
            var knobEndpointInsets: (top: CGFloat, bottom: CGFloat)

            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.boundsSize == rhs.boundsSize
                    && lhs.scrollableRange == rhs.scrollableRange
                    && lhs.showsScroller == rhs.showsScroller
                    && lhs.knobEndpointInsets == rhs.knobEndpointInsets
            }
        }

        private final var appliedScrollerGeometry: ScrollerGeometry?

        /// Overlay placement already applied: where the chrome was pinned, and
        /// where the knob sits inside its track. Both derive from the content
        /// offset and the insets, so comparing them also answers "did the
        /// content move, should the overlay flash".
        private final var appliedScrollerPlacement: (origin: CGPoint, knobOffsetY: CGFloat)?

        /// Number of times the expensive geometry pass actually ran. Tests use
        /// this to prove that scrolling alone does not re-tile the scroller.
        private(set) final var scrollerGeometryPassCount: Int = 0

        /// Read through `_contentInsets` by the scroll view itself, which does
        /// so on every pass: an overridable read there would be dynamic.
        open var contentInsets: NSEdgeInsets {
            get { _contentInsets }
            set {
                _contentInsets = newValue
                needsLayout = true
            }
        }

        private final var _contentInsets: NSEdgeInsets = .init()

        /// While set, an offset that a content-size change pushed out of
        /// bounds travels to its new home instead of snapping there. A caller
        /// animating its rows has to move the viewport along with them, or the
        /// correction reads as a jump in the middle of the animation.
        final var animatesContentSizeCorrection = false

        /// See ``suppressAutoScroll()``.
        public private(set) var isAutoScrollSuppressed = false
        final var autoScrollSuppressionDeadline: CFTimeInterval = 0
        final var autoScrollSuppressionTimer: Timer?

        /// The viewport size the previous layout pass ran against. Offsets
        /// route through layout too, so a resize is only recognisable by
        /// comparing against what was laid out last.
        final var lastLaidOutViewportSize: CGSize?

        /// True while the rebound curve is still carrying the content back to
        /// an edge.
        ///
        /// Deliberately not part of ``isScrollOffsetOwnedByUser``: a rebound
        /// carries a `scrollingTarget`, and the clamp has to stay free to
        /// retarget that onto an edge the content moved.
        final var isReboundingFromOverscroll: Bool { _isBouncing }

        /// The minimum point (in content view coordinates) that the view can be scrolled.
        public final var minimumContentOffset: CGPoint {
            .init(x: -_contentInsets.left, y: -_contentInsets.top)
        }

        /// The maximum point (in content view coordinates) that the view can be scrolled.
        public final var maximumContentOffset: CGPoint {
            let min = minimumContentOffset
            return .init(
                x: ceil(max(min.x, _contentSize.width - bounds.width + _contentInsets.right)),
                y: ceil(max(min.y, _contentSize.height - bounds.height + _contentInsets.bottom))
            )
        }

        /// The content offset of the scroll view, analogous to UIScrollView.contentOffset.
        open var contentOffset: CGPoint {
            get { _contentOffset }
            set {
                guard _contentOffset != newValue else { return }
                _contentOffset = newValue
                setBoundsOrigin(newValue)
                needsLayout = true
            }
        }

        /// The total content size, analogous to UIScrollView.contentSize.
        open var contentSize: CGSize {
            get { _contentSize }
            set {
                if _contentSize != newValue {
                    _contentSize = newValue
                    needsLayout = true
                }
                reconcileOffsetWithContentSize()
            }
        }

        /// Analogous to UIScrollView.adjustedContentInset for cross-platform code.
        final var adjustedContentInset: NSEdgeInsets {
            _contentInsets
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

        /// Makes the list answer a finger on a touch display (macOS 27).
        ///
        /// Direct touches never reach the responder chain; a gesture
        /// recognizer is the only way to hear them. With no mouse button in
        /// its mask this one hears nothing else, so the mouse and the trackpad
        /// keep arriving through `scrollWheel(with:)` exactly as before.
        private final func installTouchScrolling() {
            guard #available(macOS 27.0, *) else { return }
            touchPanDriver.owner = self
            let pan = NSPanGestureRecognizer(
                target: touchPanDriver,
                action: #selector(ListTouchPanDriver.handlePan(_:))
            )
            pan.buttonMask = 0
            pan.allowedTouchTypes = .direct
            pan.delegate = touchPanDriver
            addGestureRecognizer(pan)
            // The overlay exists for its scroller. Its own touch scrolling
            // would move a document nobody sees, underneath a knob drag.
            // `isTouchScrollingEnabled`, set by key: the property is new in
            // the macOS 27 SDK, and an older one still has to build this file.
            scrollerOverlay.setValue(false, forKey: "touchScrollingEnabled")
        }

        @available(*, unavailable)
        public required init?(coder _: NSCoder) {
            fatalError()
        }

        override open func layout() {
            super.layout()
            // Before the suppression below, which records the new size.
            keepBottomAcrossResize()
            // Before `layoutContent`, so the content-size change it makes
            // already sees the suppression.
            suppressAutoScrollIfViewportResized()
            // Every offset write marks this view for layout, so this is where
            // travel is counted, whichever of the physics produced it.
            scrollLedger.accrue(offsetY: contentOffset.y)
            layoutContent()
            // After `layoutContent`, which may have changed `contentSize`.
            // AppKit will not re-enter `layout()` for an invalidation raised
            // from inside it, so a scroller synced first would stay stale.
            updateVerticalScroller()
        }

        /// Where a subclass lays out its content, once per layout pass. Runs
        /// inside the same layout pass that refreshes the scroller.
        ///
        /// `ListView` mounts, places and recycles its rows here; a subclass of
        /// it must call `super`.
        open func layoutContent() {}

        override open func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // A gesture's remaining events stay with the window it began in,
            // so a view that left it never hears the gesture end — nor the
            // end of the native momentum it was ignoring.
            let wasTracking = _isTracking
            _isTracking = false
            _isTouchPanning = false
            _ignoresMomentumEvents = false
            // Nothing else is left to bring back an overscroll the finger was
            // holding when it lost the view.
            if wasTracking { reconcileOffsetWithContentSize() }
            landScrollingOutsideTheDisplayLink()
            windowDidChange()
        }

        /// Lands whatever the display link was animating, now rather than on
        /// frames that may never come.
        ///
        /// The link is bound to this view and ticks only while it is in a
        /// window. A scroll the view carried out of one would stay frozen
        /// mid-flight with nothing left to finish it — and momentum frozen
        /// that way keeps the offset reported as the user's, which holds off
        /// clamping and keeps the slice drain polling for as long as the view
        /// is out. A scroll asked for before the view had a window is the
        /// same case seen from the other side: played on arrival, it would
        /// slide a list the reader is only now seeing for the first time.
        ///
        /// A spring or a rebound lands on its target; momentum has none, and
        /// stops where it is.
        private final func landScrollingOutsideTheDisplayLink() {
            if let target = scrollingTarget {
                cancelCurrentScrolling()
                applyContentOffsetWithoutTravel(target)
            } else if _momentumAnimation != nil {
                cancelCurrentScrolling()
            }
        }

        /// Where a subclass hears about the view changing windows, after the
        /// scroll view has landed whatever its link was animating.
        ///
        /// `ListView` settles its row animator here; a subclass of it must
        /// call `super`.
        open func windowDidChange() {}

        override open func didAddSubview(_ subview: NSView) {
            super.didAddSubview(subview)
            guard !isAddingRowSubview,
                  subview !== scrollerOverlay,
                  scrollerOverlay.superview === self
            else { return }
            addSubview(scrollerOverlay, positioned: .above, relativeTo: subview)
        }

        /// Inserts a row subview directly beneath ``scrollerOverlay`` so the
        /// overlay stays topmost without bridging `subviews` or re-adding the
        /// overlay on every row mount.
        final func addRowSubview(_ view: NSView) {
            if scrollerOverlay.superview === self {
                isAddingRowSubview = true
                addSubview(view, positioned: .below, relativeTo: scrollerOverlay)
                isAddingRowSubview = false
            } else {
                addSubview(view)
            }
        }

        final func isContentOffsetWithinBounds(offset: CGPoint) -> Bool {
            let min = minimumContentOffset
            let max = maximumContentOffset
            return true
                && offset.x >= min.x && offset.x <= max.x
                && offset.y >= min.y && offset.y <= max.y
        }

        final func nearestScrollLocationInBounds(offset: CGPoint) -> CGPoint {
            let min = minimumContentOffset
            let max = maximumContentOffset
            return .init(
                x: CGFloat.minimum(CGFloat.maximum(min.x, offset.x), max.x),
                y: CGFloat.minimum(CGFloat.maximum(min.y, offset.y), max.y)
            )
        }

        /// Brings the overlay scroller in line with the current content. Driven
        /// from ``layout()``, so any number of offset writes within one frame
        /// cost a single update.
        private final func updateVerticalScroller() {
            let minOffset = minimumContentOffset.y
            let scrollableRange = maximumContentOffset.y - minOffset
            let showsScroller = showsVerticalScrollIndicator
                && scrollableRange > 0
                && bounds.height > 0

            // Fast path when the indicator is hidden and already laid out at
            // this bounds size: skip KVO-backed safe-area queries and overlay
            // synchronization completely.
            if !showsScroller,
               let applied = appliedScrollerGeometry,
               !applied.showsScroller,
               applied.boundsSize == bounds.size
            {
                return
            }

            // With `automaticallyAdjustsContentInsets` disabled on the overlay,
            // AppKit no longer shifts the scroller for the window safe area,
            // so we apply the larger of the endpoint padding and the safe area
            // inset directly.
            let endpointInset = Self.overlayEndpointInset
            let safeAreaInsets = safeAreaInsets
            let geometry = ScrollerGeometry(
                boundsSize: bounds.size,
                scrollableRange: showsScroller ? scrollableRange : 0,
                showsScroller: showsScroller,
                knobEndpointInsets: (
                    top: max(endpointInset, safeAreaInsets.top),
                    bottom: max(endpointInset, safeAreaInsets.bottom)
                )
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
            // Scrolling moves the bounds origin, and the overlay is chrome
            // rather than content, so it has to be dragged back. Moving the
            // origin does not re-tile the way resizing does.
            withoutImplicitAnimation {
                if scrollerOverlay.frame.origin != placement.origin {
                    scrollerOverlay.setFrameOrigin(placement.origin)
                }
            }
            // Overscroll is owned by the rubber-band animation; leaving the knob
            // where it is matches AppKit's own behaviour at the edges.
            if placement.knobOffsetY >= 0, placement.knobOffsetY <= scrollableRange {
                scrollerOverlay.isSynchronizing = true
                scrollerOverlay.contentView.scroll(to: .init(x: 0, y: placement.knobOffsetY))
                scrollerOverlay.reflectScrolledClipView(scrollerOverlay.contentView)
                scrollerOverlay.isSynchronizing = false
            }
            // Wheel events reach the overlay directly and AppKit flashes it
            // itself; this covers programmatic and compensated motion,
            // throttled so continuous scrolling does not recreate the hide
            // timer on every frame.
            let now = CACurrentMediaTime()
            if isInitialPlacement || now - lastScrollerFlashAt >= Self.scrollerFlashCoalesceInterval {
                lastScrollerFlashAt = now
                scrollerOverlay.flashScrollers()
            }
        }

        /// Re-tiles the overlay. Expensive, and correct only for the inputs
        /// captured in ``ScrollerGeometry``.
        private final func applyScrollerGeometry(_ geometry: ScrollerGeometry, previous: ScrollerGeometry?) {
            // Fast path when only the scrollable range changed (e.g. deferred
            // row measurement growing/shrinking content while scrolling): the
            // overlay frame, visibility and insets are unchanged, so resizing
            // the document view and reflecting it updates `knobProportion`
            // without running three subtree layouts and two full tiles.
            if let previous,
               previous.showsScroller,
               geometry.showsScroller,
               previous.boundsSize == geometry.boundsSize,
               previous.knobEndpointInsets == geometry.knobEndpointInsets
            {
                withoutImplicitAnimation {
                    let viewportSize = scrollerOverlay.contentSize
                    let targetSize = CGSize(
                        width: max(1, viewportSize.width),
                        height: max(viewportSize.height, geometry.scrollableRange + viewportSize.height)
                    )
                    if scrollerDocumentView.frame.size != targetSize {
                        scrollerDocumentView.setFrameSize(targetSize)
                    }
                    scrollerOverlay.isSynchronizing = true
                    scrollerOverlay.reflectScrolledClipView(scrollerOverlay.contentView)
                    scrollerOverlay.isSynchronizing = false
                }
                appliedScrollerPlacement = nil
                return
            }

            // List updates may run inside an implicit AppKit animation context.
            // The overlay is infrastructure, not list content: keep its geometry
            // current even while hidden and never interpolate it into position.
            withoutListAnimation {
                scrollerOverlay.needsGeometryLayout = true
                if scrollerOverlay.frame != bounds {
                    scrollerOverlay.frame = bounds
                }
                scrollerOverlay.scrollerStyle = .overlay
                // Autohiding follows the system preference while a knob is
                // live. A hidden overlay pins it off so AppKit cannot fade
                // a scroller back in over content that cannot scroll.
                scrollerOverlay.autohidesScrollers = geometry.showsScroller
                scrollerOverlay.hasVerticalScroller = true

                scrollerOverlay.scrollerInsets = NSEdgeInsets(
                    top: geometry.knobEndpointInsets.top,
                    left: 0,
                    bottom: geometry.knobEndpointInsets.bottom,
                    right: 0
                )
                scrollerOverlay.layoutSubtreeIfNeeded()

                let viewportSize = scrollerOverlay.contentSize
                scrollerDocumentView.frame = CGRect(
                    origin: .zero,
                    size: CGSize(
                        width: max(1, viewportSize.width),
                        height: geometry.showsScroller
                            ? max(viewportSize.height, geometry.scrollableRange + viewportSize.height)
                            : viewportSize.height
                    )
                )
                scrollerOverlay.tile()
                scrollerOverlay.needsGeometryLayout = true
                scrollerOverlay.layoutSubtreeIfNeeded()

                // AppKit places the scroller against the track it knew about
                // when tiling, so the new document size needs a second pass.
                scrollerOverlay.isHidden = !geometry.showsScroller
                guard geometry.showsScroller else { return }
                scrollerOverlay.tile()
                scrollerOverlay.needsGeometryLayout = true
                scrollerOverlay.layoutSubtreeIfNeeded()
            }
            // The knob has to be re-placed against the new track.
            appliedScrollerPlacement = nil
        }

        /// Puts the offset back in bounds at the end of a layout pass. It runs
        /// even when the size is unchanged: a row shrinking above the anchor
        /// and one growing below it cancel out in the total while the offset
        /// still moved, and nothing else would notice it left the bounds.
        ///
        /// Whether the offset may sit outside the bounds is a question about
        /// who owns it, not about the offset itself: deferred measurement
        /// routinely shifts it past an edge on its way to the right place.
        private final func reconcileOffsetWithContentSize() {
            // A finger, momentum or a rebound already owns the offset. Those
            // either clamp themselves every frame or are holding a deliberate
            // overscroll, and interrupting one cancels the bounce. Asked of
            // ownership rather than of ``isUserInteractingWithScroll``: an
            // offset outside the content is wrong regardless of whether the
            // host is currently allowed to scroll, and this is the only thing
            // left running that would notice.
            guard !isScrollOffsetOwnedByUser else { return }
            if let target = scrollingTarget {
                // A programmatic scroll keeps running, retargeted onto the new
                // edge so it lands there instead of short of it.
                let clamped = nearestScrollLocationInBounds(offset: target)
                if clamped != target {
                    // Still the same scroll, so still at the pace it was given.
                    runScroll(
                        to: clamped,
                        angularFrequency: isReboundingFromOverscroll ? nil : scrollingContext.y.angularFrequency
                    )
                }
                return
            }
            let clamped = nearestScrollLocationInBounds(offset: contentOffset)
            guard clamped != contentOffset else { return }
            if animatesContentSizeCorrection {
                scroll(to: clamped, preserveVelocity: false)
            } else {
                // Deferred measurement resizes the content over and over, so
                // an idle list lands on the new edge outright: animating every
                // correction restarts the slide on each pass and reads as the
                // list scrolling by itself.
                applyContentOffsetWithoutTravel(clamped)
            }
        }

        fileprivate final func verticalScrollerTrackingDidBegin() {
            _isVerticalScrollerTracking = true
            cancelCurrentScrolling()
        }

        fileprivate final func verticalScrollerTrackingDidEnd() {
            _isVerticalScrollerTracking = false
            // The same grace the wheel gets. Letting go of the knob is a reader
            // finishing a scroll, not inviting one.
            suppressAutoScroll()
        }

        final func nativeScrollerDidScroll(to offsetY: CGFloat) {
            let targetOffsetY = minimumContentOffset.y + offsetY
            setContentOffset(.init(
                x: contentOffset.x,
                y: min(max(targetOffsetY, minimumContentOffset.y), maximumContentOffset.y)
            ), animated: false)
        }

        open func flashScrollers() {
            guard !scrollerOverlay.isHidden else { return }
            scrollerOverlay.flashScrollers()
        }

        override open func scrollWheel(with event: NSEvent) {
            // One hand at a time: a finger already dragging the list owns the
            // offset, and a wheel applied on top would count the motion twice.
            guard !_isTouchPanning else { return }
            scrollerOverlay.observeScrollWheel(event)

            // Every wheel event carries the pointer, including momentum ones.
            if event.window != nil {
                _lastScrollWheelViewportY = convert(event.locationInWindow, from: nil).y - contentOffset.y
            }

            let isDiscreteWheelEvent = event.phase.isEmpty && event.momentumPhase.isEmpty
            let hasDirectGesturePhase = !event.phase.isEmpty
            let startsDirectInteraction = hasDirectGesturePhase && (
                event.phase == .mayBegin
                    || event.phase == .began
                    || !_isTracking
            )

            // A local momentum or rebound animation owns deceleration after handoff. Keep
            // consuming native momentum from that gesture even if the animation finishes
            // before AppKit emits the terminal momentum event.
            if _ignoresMomentumEvents, !event.momentumPhase.isEmpty {
                if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                    _ignoresMomentumEvents = false
                }
                return
            }

            // Armed on every event this view acts on, rather than on the one
            // that ends the gesture: a discrete wheel has no end to speak of,
            // and a trackpad gesture has three of them (lift, momentum,
            // rebound), so re-arming a debounce costs the same as asking which
            // one this is. Below the return above, though — AppKit goes on
            // sending momentum for a second after a handoff the view already
            // stopped acting on, and a window held open by discarded events
            // would outlast a list that has visibly come to rest.
            suppressAutoScroll()

            // A new direct touch or phase-less wheel event interrupts the rebound
            // and starts a fresh interaction.
            if _isBouncing {
                if startsDirectInteraction || isDiscreteWheelEvent {
                    _isBouncing = false
                    // Keep consuming the previous gesture's native momentum tail.
                    // Direct events are still processed because they have no momentum phase.
                    // fall through to normal began handling
                } else {
                    return
                }
            }

            if startsDirectInteraction || event.momentumPhase == .began || isDiscreteWheelEvent {
                // AppKit may begin a new touch with .mayBegin, or resume with
                // .changed while the previous momentum stream is still ending.
                // Always rebase raw tracking on the current visual offset so a
                // tiny follow-up gesture cannot jump back to the prior release point.
                // Do not clear _ignoresMomentumEvents here. AppKit can deliver the
                // old momentum tail after a new direct touch has already started.
                beginTracking(
                    timestamp: event.timestamp,
                    rubberBandCoefficient: AppKitScrollPhysics.rubberBandCoefficient
                )
            }

            let deltaY = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 10)
            let visualY = trackedVisualOffsetY(applyingDelta: deltaY, timestamp: event.timestamp)

            if isDiscreteWheelEvent {
                // A detented wheel jumps a line at a time; there is no glide
                // for an elastic row lag to grade, only steps for it to wobble
                // on. The motion is real scrolling, but it is excluded from
                // travel so a row animator never springs on it — the effect
                // belongs to direct manipulation, the trackpad and the touch
                // screen.
                applyContentOffsetWithoutTravel(.init(x: contentOffset.x, y: visualY))
            } else {
                applyContentOffset(.init(x: contentOffset.x, y: visualY))
            }

            // Once momentum carries the content past an edge, AppKit hands the
            // remaining motion to its rebound curve and consumes subsequent
            // momentum events from that gesture.
            if !event.momentumPhase.isEmpty {
                let clamped = nearestScrollLocationInBounds(offset: contentOffset)
                if clamped != contentOffset {
                    _ignoresMomentumEvents = true
                    startRubberBandAnimation(to: clamped, velocityY: _scrollVelocityY)
                    return
                }
            }

            // Traditional mouse wheels do not report gesture phases. Treat every
            // event as a complete interaction so the next delta starts from the
            // current offset and programmatic scrolling is never left blocked.
            if isDiscreteWheelEvent {
                _isTracking = false
                let clamped = nearestScrollLocationInBounds(offset: contentOffset)
                if clamped != contentOffset {
                    scroll(to: clamped, preserveVelocity: false)
                    // After `scroll(to:)`, which clears it: the clamp is the
                    // wheel's own motion unwinding, not a scroll anyone asked
                    // for, so it is excluded from travel like the notches.
                    _scrollAnimationIsExcludedFromTravel = true
                }
                return
            }

            // Finger lifted while out of bounds → immediately rebound with velocity.
            // Do not wait for momentum; AppKit's decay curve owns the handoff.
            if event.phase == .ended || event.phase == .cancelled {
                if endTracking(cancelled: event.phase == .cancelled) { return }
            }

            // Momentum ended while out of bounds (e.g. momentum carried past bounds)
            if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                _isTracking = false
                let clamped = nearestScrollLocationInBounds(offset: contentOffset)
                if clamped != contentOffset {
                    scroll(to: clamped, preserveVelocity: false)
                }
            }
        }

        /// Starts a gesture that drags the content: rebases raw tracking on
        /// wherever the content visibly is, and stops whatever was moving it.
        private final func beginTracking(timestamp: TimeInterval, rubberBandCoefficient: CGFloat) {
            let min = minimumContentOffset
            let max = maximumContentOffset
            _isTracking = true
            _isBouncing = false
            _trackingRubberBandCoefficient = rubberBandCoefficient
            cancelCurrentScrolling()
            // Initialize raw offset from current visual position.
            // If out of bounds (e.g. grabbed during bounce-back animation),
            // invert the rubber-band to recover the raw position for continuity.
            let currentY = contentOffset.y
            if currentY < min.y {
                let visualOverscroll = min.y - currentY
                _trackingRawOffsetY = min.y - inverseRubberBand(visualOverscroll, dimension: bounds.height)
            } else if currentY > max.y {
                let visualOverscroll = currentY - max.y
                _trackingRawOffsetY = max.y + inverseRubberBand(visualOverscroll, dimension: bounds.height)
            } else {
                _trackingRawOffsetY = currentY
            }
            _scrollVelocityY = 0
            _prevScrollTime = timestamp
            _lastVelocitySampleTime = timestamp
        }

        /// Moves raw tracking by `deltaY` (positive carries the content down,
        /// as a wheel delta does) and answers where that puts the content on
        /// screen. The caller applies it.
        private final func trackedVisualOffsetY(
            applyingDelta deltaY: CGFloat,
            timestamp now: TimeInterval
        ) -> CGFloat {
            let min = minimumContentOffset
            let max = maximumContentOffset
            let previousRawOffsetY = _trackingRawOffsetY
            _trackingRawOffsetY -= deltaY

            // Apply rubber-band only for display
            var visualY = _trackingRawOffsetY
            if visualY < min.y {
                let overscroll = min.y - visualY
                visualY = min.y - rubberBand(overscroll, dimension: bounds.height)
            } else if visualY > max.y {
                let overscroll = visualY - max.y
                visualY = max.y + rubberBand(overscroll, dimension: bounds.height)
            }

            // AppKit feeds the undamped gesture velocity into its snap-back
            // curve. The ended event commonly carries a zero delta, so retain
            // the last meaningful estimate rather than replacing it with zero.
            let dt = now - _prevScrollTime
            let rawDisplacement = _trackingRawOffsetY - previousRawOffsetY
            if dt > 0 && dt < 0.1 && abs(rawDisplacement) > 0.5 {
                _scrollVelocityY = rawDisplacement / dt
                _lastVelocitySampleTime = now
            } else if now - _lastVelocitySampleTime >= 0.1 {
                _scrollVelocityY = 0
            }
            _prevScrollTime = now
            return visualY
        }

        /// Lets go of the content. Lifted while out of bounds, it rebounds
        /// with the gesture's velocity at once rather than waiting for
        /// momentum; AppKit's decay curve owns that handoff. Lifted in bounds,
        /// it glides. A cancelled gesture stops in place.
        ///
        /// - Returns: Whether a rebound or a glide took the offset over.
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
            guard touch.type == .direct else { return false }
            // A finger on the scroller is dragging the knob, not the list.
            return scrollerOverlay.hitTest(touch.location(in: self)) == nil
        }

        /// Whether `other` has to wait for the list's pan to give up.
        ///
        /// A row that overrides `mouseDown(with:)` — selectable text, say —
        /// is handed a pan by AppKit that replays the finger as a mouse drag.
        /// It is gathered alongside the list's, and left alone the two run at
        /// once: the list scrolls while the row selects. Scrolling goes
        /// first, as it does inside an `NSScrollView`; a sideways drag makes
        /// the list's pan fail, and the row gets its drag after all.
        ///
        /// Only that pan. One a row installed for itself — a nested list, a
        /// terminal — knows what it is doing and keeps its finger. AppKit
        /// offers nothing public to tell the two apart, so this goes by the
        /// action it sends; should that name change, rows are back to
        /// dragging while the list scrolls, and nothing worse.
        final func touchScrollTakesPrecedence(over other: NSGestureRecognizer) -> Bool {
            guard other is NSPanGestureRecognizer,
                  let view = other.view, view !== self, view.isDescendant(of: self),
                  let action = other.action
            else { return false }
            return NSStringFromSelector(action) == "_panForLeftMouseRecognized:"
        }

        final func touchPanDidChange(_ recognizer: NSPanGestureRecognizer) {
            let timestamp = ProcessInfo.processInfo.systemUptime
            // Measured from the viewport's top edge, which stays put while
            // the bounds origin scrolls underneath the finger.
            let viewportY = recognizer.location(in: self).y - bounds.origin.y
            switch recognizer.state {
            case .began:
                touchScrollBegan(atViewportY: viewportY, timestamp: timestamp)
            case .changed:
                touchScrollMoved(toViewportY: viewportY, timestamp: timestamp)
            case .ended:
                touchScrollEnded(cancelled: false, timestamp: timestamp)
            case .cancelled, .failed:
                touchScrollEnded(cancelled: true, timestamp: timestamp)
            default:
                break
            }
        }

        /// The three steps of a finger dragging the list, apart from the
        /// recognizer that reports them so tests can take its place.
        final func touchScrollBegan(atViewportY viewportY: CGFloat, timestamp: TimeInterval) {
            _isTouchPanning = true
            _touchPanViewportY = viewportY
            _lastScrollWheelViewportY = viewportY
            suppressAutoScroll()
            beginTracking(
                timestamp: timestamp,
                rubberBandCoefficient: AppKitScrollPhysics.touchRubberBandCoefficient
            )
        }

        final func touchScrollMoved(toViewportY viewportY: CGFloat, timestamp: TimeInterval) {
            guard _isTouchPanning else { return }
            // The view is flipped: a finger moving down the display grows the
            // viewport Y, and carries the content down with it.
            let deltaY = viewportY - _touchPanViewportY
            _touchPanViewportY = viewportY
            _lastScrollWheelViewportY = viewportY
            suppressAutoScroll()
            let visualY = trackedVisualOffsetY(applyingDelta: deltaY, timestamp: timestamp)
            applyContentOffset(.init(x: contentOffset.x, y: visualY))
        }

        final func touchScrollEnded(cancelled: Bool, timestamp: TimeInterval) {
            guard _isTouchPanning else { return }
            _isTouchPanning = false
            suppressAutoScroll()
            // The recognizer reports movement only, so a finger that came to
            // rest before lifting left the last estimate standing.
            if timestamp - _lastVelocitySampleTime >= 0.1 {
                _scrollVelocityY = 0
            }
            // A touch has no native momentum to ignore. Whatever a trackpad
            // gesture before it still has in flight keeps being ignored.
            let ignoredMomentumEvents = _ignoresMomentumEvents
            _ = endTracking(cancelled: cancelled)
            _ignoresMomentumEvents = ignoredMomentumEvents
        }

        private final func rubberBand(_ offset: CGFloat, dimension: CGFloat) -> CGFloat {
            AppKitScrollPhysics.elasticDelta(
                forReboundDelta: offset,
                dimension: dimension,
                coefficient: _trackingRubberBandCoefficient
            )
        }

        private final func inverseRubberBand(_ offset: CGFloat, dimension: CGFloat) -> CGFloat {
            AppKitScrollPhysics.reboundDelta(
                forElasticDelta: offset,
                dimension: dimension,
                coefficient: _trackingRubberBandCoefficient
            )
        }

        private final func startRubberBandAnimation(to target: CGPoint, velocityY: CGFloat) {
            _isTracking = false
            _isBouncing = true
            _momentumAnimation = nil
            _rubberBandAnimation = .init(
                targetOffset: target,
                initialPositionY: contentOffset.y - target.y,
                // AppKit's function uses the opposite sign from visual velocity.
                initialVelocityY: -velocityY
            )
            scrollingTarget = target

            guard scrollingDisplayLink == nil else { return }
            let link = DisplayLink(context: .view(self), preferredFrameRateRange: .list)
            link.delegate = self
            scrollingDisplayLink = link
        }

        @discardableResult
        private final func startMomentumAnimation(velocityY: CGFloat) -> Bool {
            let duration = AppKitScrollPhysics.momentumDuration(initialVelocity: velocityY)
            guard duration > 0 else { return false }

            _isTracking = false
            _isBouncing = false
            _ignoresMomentumEvents = true
            _rubberBandAnimation = nil
            _momentumAnimation = .init(
                initialOffset: contentOffset,
                initialVelocityY: velocityY,
                duration: duration
            )
            scrollingTarget = nil

            guard scrollingDisplayLink == nil else { return true }
            let link = DisplayLink(context: .view(self), preferredFrameRateRange: .list)
            link.delegate = self
            scrollingDisplayLink = link
            return true
        }

        /// scroll to an offset
        ///
        /// The scroll view also calls this itself, to spring an offset left
        /// outside the content back into it. An override must call `super`.
        /// - Parameters:
        ///   - offset: where
        ///   - angularFrequency: bigger value will handle animation faster
        ///   - preserveVelocity: keep current velocity when retargeting
        open func scroll(
            to offset: CGPoint,
            angularFrequency: Double? = nil,
            preserveVelocity: Bool = true
        ) {
            scrollingSerial &+= 1
            runScroll(to: offset, angularFrequency: angularFrequency, preserveVelocity: preserveVelocity)
        }

        /// Points the programmatic scroll in flight somewhere else without
        /// starting a new one: it keeps its velocity, its pace and its
        /// ``scrollingSerial``. Does nothing when no such scroll is running
        /// or the target would not change.
        final func retargetScrolling(to offset: CGPoint) {
            guard let current = scrollingTarget else { return }
            let target = nearestScrollLocationInBounds(offset: offset)
            guard target != current else { return }
            runScroll(to: target, angularFrequency: scrollingContext.y.angularFrequency)
        }

        private final func runScroll(
            to offset: CGPoint,
            angularFrequency: Double? = nil,
            preserveVelocity: Bool = true
        ) {
            _rubberBandAnimation = nil
            _momentumAnimation = nil
            _isBouncing = false
            // A scroll someone asked for is travel. Only the discrete-wheel
            // clamp re-marks itself, immediately after calling in here.
            _scrollAnimationIsExcludedFromTravel = false
            let target = nearestScrollLocationInBounds(offset: offset)
            let velocity: CGPoint = if preserveVelocity {
                .init(
                    x: scrollingContext.x.velocity,
                    y: scrollingContext.y.velocity
                )
            } else {
                .init(x: 0, y: 0)
            }
            scrollingContext.setCurrent(
                .init(x: ceil(contentOffset.x), y: ceil(contentOffset.y)),
                vel: .init(x: velocity.x, y: velocity.y)
            )
            // Per call: a frequency one scroll asked for is not the next one's.
            // One the spring cannot run on — zero, negative, NaN, infinite —
            // would never arrive, so it falls back to the default as well.
            let frequency = angularFrequency.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
                ?? Self.defaultScrollingAngularFrequency
            scrollingContext.x.angularFrequency = frequency
            scrollingContext.y.angularFrequency = frequency
            scrollingContext.setTarget(.init(x: ceil(target.x), y: ceil(target.y)))
            scrollingTarget = target

            guard scrollingDisplayLink == nil else { return }
            let link = DisplayLink(context: .view(self), preferredFrameRateRange: .list)
            link.delegate = self
            scrollingDisplayLink = link
        }

        /// Stops the programmatic scroll, momentum or rebound in flight where
        /// it is.
        ///
        /// The scroll view also calls this itself whenever a gesture or an
        /// unanimated offset takes over, sometimes once a frame. An override
        /// must call `super` and should stay cheap.
        open func cancelCurrentScrolling() {
            scrollingSerial &+= 1
            guard scrollingDisplayLink != nil
                || scrollingTarget != nil
                || _isBouncing
                || _rubberBandAnimation != nil
                || _momentumAnimation != nil
                || _scrollAnimationIsExcludedFromTravel
                || !scrollingContext.completed
            else { return }
            let currentContentOffset = contentOffset
            scrollingContext.setCurrent(
                .init(x: currentContentOffset.x, y: currentContentOffset.y),
                vel: .init(x: 0, y: 0)
            )
            scrollingTarget = nil
            _isBouncing = false
            _rubberBandAnimation = nil
            _momentumAnimation = nil
            _scrollAnimationIsExcludedFromTravel = false
            // Do not clear _ignoresMomentumEvents here. AppKit may still be
            // sending native momentum from a gesture owned by a local animation.
            scrollingContext.setTarget(.init(x: currentContentOffset.x, y: currentContentOffset.y))
            scrollingDisplayLink = nil
        }

        /// Shifts the current offset and every piece of in-flight scroll state
        /// by `dy` without cancelling tracking, momentum, rebound, or
        /// programmatic scrolling. Deferred height correction uses this so
        /// rows above the viewport can change size while visible rows stay
        /// visually stationary.
        ///
        /// Overridable so a subclass holding positions in content space can
        /// move them along, as the list does for a row animator. An override
        /// must call `super`, which is what actually moves the offset.
        open func compensateScrollOffset(by dy: CGFloat) {
            guard dy != 0 else { return }
            // The whole point of this shift is that the reader cannot see it.
            // Animating it is exactly how it becomes visible — and by the same
            // argument it is not travel a row animator may spring on.
            scrollLedger.exclude(dy)
            let previousOffsetY = _contentOffset.y
            _contentOffset.y += dy
            withoutImplicitAnimation { setBoundsOrigin(_contentOffset) }
            needsLayout = true
            let minY = minimumContentOffset.y
            if _isTracking, previousOffsetY < minY || _contentOffset.y < minY {
                // `minY` stays put while content grows above the viewport, so
                // top overscroll changes by `dy` and the raw offset has to be
                // inverted back from the new visual offset rather than shifted
                // linearly, or the next wheel event snaps by the rubber band's
                // slack. Bottom overscroll moves alongside `maximumContentOffset`,
                // so a linear shift stays exact there.
                if _contentOffset.y < minY {
                    _trackingRawOffsetY = minY - inverseRubberBand(minY - _contentOffset.y, dimension: bounds.height)
                } else {
                    _trackingRawOffsetY = _contentOffset.y
                }
            } else {
                _trackingRawOffsetY += dy
            }
            _momentumAnimation?.initialOffset.y += dy
            _rubberBandAnimation?.targetOffset.y += dy
            if var target = scrollingTarget {
                target.y += dy
                scrollingTarget = target
                scrollingContext.setCurrent(
                    .init(x: scrollingContext.x.value, y: scrollingContext.y.value + dy),
                    vel: .init(
                        x: scrollingContext.x.velocity,
                        y: scrollingContext.y.velocity
                    )
                )
                scrollingContext.setTarget(.init(x: ceil(target.x), y: ceil(target.y)))
            }
        }

        final func handleScrollingAnimation(_ frame: DisplayLinkFrame) {
            if _isTracking || _isVerticalScrollerTracking {
                cancelCurrentScrolling()
                return
            }

            if var rubberBandAnimation = _rubberBandAnimation {
                rubberBandAnimation.elapsedTime += min(1 / 30, frame.duration)
                let displacement = AppKitScrollPhysics.elasticDelta(
                    initialPosition: rubberBandAnimation.initialPositionY,
                    initialVelocity: rubberBandAnimation.initialVelocityY,
                    elapsedTime: rubberBandAnimation.elapsedTime
                )
                let roundedDisplacement = AppKitScrollPhysics.roundToDevicePixelTowardZero(displacement)
                let animationComplete = roundedDisplacement == 0
                    && rubberBandAnimation.elapsedTime > 0.024

                if animationComplete {
                    applyContentOffset(rubberBandAnimation.targetOffset)
                    cancelCurrentScrolling()
                } else {
                    _rubberBandAnimation = rubberBandAnimation
                    applyContentOffset(.init(
                        x: rubberBandAnimation.targetOffset.x,
                        y: rubberBandAnimation.targetOffset.y + roundedDisplacement
                    ))
                }
                return
            }

            if var momentumAnimation = _momentumAnimation {
                momentumAnimation.elapsedTime += min(1 / 30, frame.duration)
                let displacement = AppKitScrollPhysics.momentumDisplacement(
                    initialVelocity: momentumAnimation.initialVelocityY,
                    elapsedTime: momentumAnimation.elapsedTime,
                    duration: momentumAnimation.duration
                )
                let proposedOffset = CGPoint(
                    x: momentumAnimation.initialOffset.x,
                    y: momentumAnimation.initialOffset.y + displacement
                )
                let clampedOffset = nearestScrollLocationInBounds(offset: proposedOffset)

                if proposedOffset != clampedOffset {
                    let rawOverscroll = proposedOffset.y - clampedOffset.y
                    let visualOverscroll = AppKitScrollPhysics.elasticDelta(
                        forReboundDelta: rawOverscroll,
                        dimension: bounds.height
                    )
                    let velocity = AppKitScrollPhysics.momentumVelocity(
                        initialVelocity: momentumAnimation.initialVelocityY,
                        elapsedTime: momentumAnimation.elapsedTime,
                        duration: momentumAnimation.duration
                    )
                    applyContentOffset(.init(
                        x: clampedOffset.x,
                        y: clampedOffset.y + visualOverscroll
                    ))
                    startRubberBandAnimation(to: clampedOffset, velocityY: velocity)
                } else if momentumAnimation.elapsedTime >= momentumAnimation.duration {
                    applyContentOffset(proposedOffset)
                    cancelCurrentScrolling()
                } else {
                    _momentumAnimation = momentumAnimation
                    applyContentOffset(proposedOffset)
                }
                return
            }

            if scrollingContext.completed {
                cancelCurrentScrolling()
                return
            }
            let delta = min(1 / 30, frame.duration)
            scrollingContext.update(withDeltaTime: delta)
            let loc = springFrameWithinBounds()
            if _scrollAnimationIsExcludedFromTravel {
                applyContentOffsetWithoutTravel(loc)
            } else {
                applyContentOffset(loc)
            }
        }

        /// The spring's position, kept from going any further outside the
        /// bounds than the offset already is.
        ///
        /// A scroll retargeted onto a nearer edge keeps its velocity, and with
        /// velocity to spare it runs past the target into blank space. Not a
        /// plain clamp: the wheel's clamp and an animated
        /// content-size correction start outside the bounds on purpose, and
        /// have to travel back from there.
        private final func springFrameWithinBounds() -> CGPoint {
            let min = minimumContentOffset
            let max = maximumContentOffset
            let current = contentOffset
            return .init(
                x: CGFloat.minimum(
                    CGFloat.maximum(scrollingContext.x.value, CGFloat.minimum(min.x, current.x)),
                    CGFloat.maximum(max.x, current.x)
                ),
                y: CGFloat.minimum(
                    CGFloat.maximum(scrollingContext.y.value, CGFloat.minimum(min.y, current.y)),
                    CGFloat.maximum(max.y, current.y)
                )
            )
        }

        open func setContentOffset(_ contentOffset: CGPoint, animated: Bool) {
            if animated {
                scroll(to: contentOffset)
            } else {
                cancelCurrentScrolling()
                applyContentOffsetWithoutTravel(contentOffset)
            }
        }

        /// Moves the offset without calling it travel.
        ///
        /// A jump to an arbitrary offset and a clamp back inside the bounds
        /// both relocate the reader rather than carry them, so neither is
        /// scrolling a row animator should answer.
        private final func applyContentOffsetWithoutTravel(_ offset: CGPoint) {
            scrollLedger.exclude(offset.y - contentOffset.y)
            applyContentOffset(offset)
        }

        /// The funnel for every offset this class owns: display-link ticks, the
        /// clamp after a content-size change, and the unanimated branch of
        /// `setContentOffset`. None of those is a scroll anyone asked for, so
        /// none may ride an animation the caller happens to have open. The
        /// scrolls this class does animate run off the display link, which the
        /// suppression never touches; the open setter is left alone, since
        /// animating that one is a fair thing for a host to ask for.
        private final func applyContentOffset(_ contentOffset: CGPoint) {
            withoutImplicitAnimation { self.contentOffset = contentOffset }
        }
    }

#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

extension ListScrollView: @MainActor DisplayLinkDelegate {
    public func displayLink(_: DisplayLink, didUpdate frame: DisplayLinkFrame) {
        handleScrollingAnimation(frame)
    }
}

extension ListScrollView {
    /// How long auto scroll stays off after the event that suppressed it.
    ///
    /// Long enough to bridge the gap between the events of one gesture, and
    /// short enough that a reader who stops gets their list following the tail
    /// again without noticing they waited.
    ///
    /// The gap that sets the floor is a detented mouse wheel's: momentum
    /// frames and live-resize ticks arrive every frame, but a wheel turned
    /// deliberately — one notch at a time, reading back through a log — leaves
    /// a fifth of a second between notches, and every gap the window fails to
    /// cover is a frame where the host scrolls the reader back to the tail.
    /// That is the jitter this exists to remove, so the window is sized to
    /// outlast a slow notch rather than a fast one.
    static var autoScrollSuppressionWindow: TimeInterval { 0.25 }

    /// Holds auto scroll off for ``autoScrollSuppressionWindow`` seconds,
    /// restarting the window if one is already running.
    ///
    /// A reader who just moved the viewport — by scrolling it, or by resizing
    /// the window under it — is looking at what they moved it to. Following
    /// the content instead would take it away from them, and the events that
    /// say so arrive in bursts, so the window is a debounce rather than a
    /// timeout: it expires ``autoScrollSuppressionWindow`` seconds after the
    /// *last* one.
    ///
    /// Scheduled in the common run loop modes, so a live resize — which runs
    /// its own tracking loop — still both re-arms and expires the window
    /// while the drag is in progress.
    func suppressAutoScroll() {
        isAutoScrollSuppressed = true
        autoScrollSuppressionDeadline = CACurrentMediaTime() + Self.autoScrollSuppressionWindow
        guard autoScrollSuppressionTimer == nil else { return }
        scheduleAutoScrollSuppressionTimer(delay: Self.autoScrollSuppressionWindow)
    }

    private func scheduleAutoScrollSuppressionTimer(delay: TimeInterval) {
        let timer = Timer(timeInterval: max(0.001, delay), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleAutoScrollSuppressionTimer()
            }
        }
        autoScrollSuppressionTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func handleAutoScrollSuppressionTimer() {
        autoScrollSuppressionTimer = nil
        let remaining = autoScrollSuppressionDeadline - CACurrentMediaTime()
        if remaining > 0.001 {
            scheduleAutoScrollSuppressionTimer(delay: remaining)
            return
        }
        endAutoScrollSuppression()
    }

    private func endAutoScrollSuppression() {
        isAutoScrollSuppressed = false
        // An offset the content left outside its bounds while this was set
        // still has to be clamped: ``reconcileOffsetWithContentSize`` only ever
        // runs from a layout pass, and with the reader stopped nothing else
        // would schedule one.
        //
        // Only then, though. Invalidating on every expiry would close a loop on
        // UIKit, where the pass re-arms the window from `isTracking`: a finger
        // resting motionless on the list would drive a full layout ten times a
        // second, on content that is not moving at all.
        guard !isContentOffsetWithinBounds(offset: contentOffset) else { return }
        #if canImport(UIKit)
            setNeedsLayout()
        #elseif canImport(AppKit)
            needsLayout = true
        #endif
    }

    /// Suppresses auto scroll when the viewport changed size since the last
    /// layout pass.
    ///
    /// Reading the bounds rather than the frame is what makes this cheap to
    /// call from layout: the frame arrives through several setters the
    /// platforms do not agree on, while every one of them lands here, and
    /// scrolling moves only the bounds *origin*.
    /// Keeps a list resting at its end there when its viewport changes height.
    ///
    /// The keyboard is the case this is for: opening it shortens the list, and
    /// a reader at the end of a conversation expects the last message to rise
    /// with it rather than slip under it. Closing it again would otherwise
    /// leave the offset past the new end, to be clamped back in one step.
    ///
    /// The one offset change the list makes on the host's curve. The resize
    /// moving the list's bottom edge is that host's animation, and an offset
    /// that snapped while the edge slid would jump the rows ahead of it, so
    /// the offset is written inside whatever animation is open. It is not
    /// travel either: the rows hold still against the edge they rest on.
    func keepBottomAcrossResize() {
        let height = bounds.height
        guard height > 0,
              let previous = lastLaidOutViewportSize?.height,
              previous > 0, previous != height,
              !isScrollOffsetOwnedByUser
        else { return }
        let previousBottom = ceil(max(
            minimumContentOffset.y,
            contentSize.height - previous + bottomContentInset
        ))
        guard contentOffset.y >= previousBottom - 1 else { return }
        let dy = maximumContentOffset.y - contentOffset.y
        guard dy != 0 else { return }
        scrollLedger.exclude(dy)
        contentOffset.y += dy
    }

    /// The inset ``maximumContentOffset`` leaves below the content.
    private var bottomContentInset: CGFloat {
        #if canImport(UIKit)
            adjustedContentInset.bottom
        #elseif canImport(AppKit)
            _contentInsets.bottom
        #endif
    }

    func suppressAutoScrollIfViewportResized() {
        let size = bounds.size
        // Only a viewport with area is a viewport the reader saw, and only
        // those are worth remembering. Auto Layout lays a view out at zero
        // before it lays it out for real, and a list that took that second
        // pass for a resize would open a conversation at the top: the host's
        // first scroll to the end arrives well inside the window and would be
        // declined. Skipping the empty sizes rather than the transitions out
        // of them also gets a collapsed pane right — reopening one at the size
        // it had is not a change the reader needs protecting from, and
        // reopening it at a different size still is.
        guard size.width > 0, size.height > 0 else { return }
        defer { lastLaidOutViewportSize = size }
        guard let previous = lastLaidOutViewportSize, previous != size else { return }
        suppressAutoScroll()
    }
}

public extension ListScrollView {
    /// Whether the list is under the reader's control rather than free to be
    /// scrolled on its behalf.
    ///
    /// True while direct user scrolling, platform momentum or a rebound is
    /// active, and for ``autoScrollSuppressionWindow`` seconds after either
    /// that or a change to the viewport's size — see ``suppressAutoScroll()``.
    ///
    /// Consumers can use this to avoid retargeting programmatic scrolling while
    /// the user is inspecting earlier content. Programmatic spring scrolling is
    /// intentionally not reported as user interaction.
    ///
    /// This is the question a host asks — may I scroll this list for you —
    /// and not the question of who is holding the offset right now, which is
    /// ``isScrollOffsetOwnedByUser``. The two differ by the suppression
    /// window, and the list itself only ever asks the second one: an offset
    /// left outside the content has to be clamped whether or not the host
    /// would have been welcome to scroll.
    var isUserInteractingWithScroll: Bool {
        isScrollOffsetOwnedByUser || isReboundingFromOverscroll || isAutoScrollSuppressed
    }

    /// Whether a finger, a trackpad, or the platform's own momentum currently
    /// owns the content offset.
    var isScrollOffsetOwnedByUser: Bool {
        #if canImport(UIKit)
            isTracking || isDragging || isDecelerating
        #elseif canImport(AppKit)
            isTracking
        #endif
    }

    /// Whether a finger or a pointer is on the content right now.
    ///
    /// Stricter than ``isScrollOffsetOwnedByUser``, which keeps reporting
    /// through momentum: this is the direct-manipulation window only — a
    /// touch dragging, or a trackpad gesture before the lift, or the scroller
    /// knob held. Momentum and rebounds are the offset still owned but the
    /// hand already gone.
    var isReaderHoldingScroll: Bool {
        #if canImport(UIKit)
            isTracking || isDragging
        #elseif canImport(AppKit)
            _isTracking || _isVerticalScrollerTracking
        #endif
    }

    /// Returns whether the vertical offset is at the bottom edge, allowing a
    /// small tolerance for fractional layout and display-scale differences.
    ///
    /// Bottom overscroll also returns `true`. A negative or non-finite
    /// tolerance is treated as zero.
    func isScrolledToBottom(tolerance: CGFloat = 1) -> Bool {
        let normalizedTolerance = tolerance.isFinite ? max(0, tolerance) : 0
        return maximumContentOffset.y - contentOffset.y <= normalizedTolerance
    }
}

//
//  Created by ktiays on 2025/1/16.
//  Copyright (c) 2025 ktiays. All rights reserved.
//

import QuartzCore

let listAnimationDuration: TimeInterval = 0.5

#if canImport(UIKit)
    import UIKit

    let listRowSlideDuration = listAnimationDuration
    @MainActor var ambientAnimationDuration: TimeInterval { UIView.inheritedAnimationDuration }
    @MainActor private var isInsideWithoutListAnimation = false

    @MainActor func withListAnimation(
        _ animation: @escaping () -> Void,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        UIView.animate(
            withDuration: listAnimationDuration,
            delay: 0,
            usingSpringWithDamping: 0.85,
            initialSpringVelocity: 0.85,
            options: .allowUserInteraction,
            animations: animation,
            completion: completion
        )
    }

    @MainActor func withoutListAnimation(_ body: () -> Void) {
        // Also check `areAnimationsEnabled` in case caller code re-enabled animations mid-scope.
        if isInsideWithoutListAnimation, !UIView.areAnimationsEnabled {
            body()
            return
        }
        let wasInside = isInsideWithoutListAnimation
        isInsideWithoutListAnimation = true
        defer { isInsideWithoutListAnimation = wasInside }
        UIView.performWithoutAnimation(body)
    }

    @MainActor func withoutImplicitAnimation(_ body: () -> Void) { withoutListAnimation(body) }
    @MainActor func placeView(_ frame: CGRect, on view: UIView) { withoutListAnimation { view.frame = frame } }
    @MainActor func cancelRowAnimations(on view: ListRowView) { view.layer.removeAllAnimations() }
    @MainActor func unfoldRow(to frame: CGRect, on view: ListRowView) { setRowFrame(frame, on: view, animated: true) }
    @MainActor func rowClipsToBounds(_ view: ListRowView) -> Bool { view.clipsToBounds }
    @MainActor func setRowClipsToBounds(_ clips: Bool, on view: ListRowView) { view.clipsToBounds = clips }

    @MainActor func setRowFrame(_ frame: CGRect, on view: ListRowView, animated: Bool) {
        view.placedFrame = frame
        if animated {
            applyRowGeometry(frame, on: view)
        } else {
            withoutListAnimation { applyRowGeometry(frame, on: view) }
        }
    }

    // Write `bounds.size` and `center` rather than `frame`, which is undefined under a non-identity transform.
    @MainActor private func applyRowGeometry(_ frame: CGRect, on view: ListRowView) {
        if view.bounds.size != frame.size { view.bounds.size = frame.size }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if view.center != center { view.center = center }
    }

    @MainActor func setRowPresentationOffset(_ dy: CGFloat, on view: ListRowView) {
        guard view.presentationOffset != dy else { return }
        view.presentationOffset = dy
        view.transform = dy == 0 ? .identity : CGAffineTransform(translationX: 0, y: dy)
    }

#elseif canImport(AppKit)
    import AppKit

    private func makeRowSlide(keyPath: String = "position") -> CASpringAnimation {
        let slide = CASpringAnimation(keyPath: keyPath)
        let angularFrequency = 2 * Double.pi / listAnimationDuration
        slide.mass = 1
        slide.stiffness = angularFrequency * angularFrequency
        slide.damping = 2 * angularFrequency
        slide.duration = slide.settlingDuration
        // Hold the start value until transaction commit so rows never flash at their destination for 1 frame.
        slide.fillMode = .backwards
        return slide
    }

    let listRowSlideDuration = makeRowSlide().duration
    @MainActor private var slideSequence = 0

    @MainActor var ambientAnimationDuration: TimeInterval {
        let context = NSAnimationContext.current
        return context.allowsImplicitAnimation ? context.duration : 0
    }

    @MainActor func withListAnimation(
        _ animation: @escaping () -> Void,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = listAnimationDuration
            context.allowsImplicitAnimation = true
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animation()
        } completionHandler: {
            completion?(true)
        }
    }

    @MainActor func withoutListAnimation(_ body: () -> Void) {
        let current = NSAnimationContext.current
        if !current.allowsImplicitAnimation, current.duration == 0, CATransaction.disableActions() {
            body()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            CATransaction.setDisableActions(true)
            body()
        }
    }

    @MainActor private func withoutLayerActions<T>(_ body: () -> T) -> T {
        if CATransaction.disableActions() { return body() }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        return body()
    }

    @MainActor func withoutImplicitAnimation(_ body: () -> Void) {
        if !NSAnimationContext.current.allowsImplicitAnimation {
            withoutLayerActions(body)
        } else {
            withoutListAnimation(body)
        }
    }

    @MainActor private func applyFrame(_ frame: CGRect, to view: NSView) {
        if view.frame.size == frame.size {
            view.setFrameOrigin(frame.origin)
        } else {
            view.frame = frame
        }
    }

    @MainActor func placeView(_ frame: CGRect, on view: NSView) {
        guard view.frame != frame else { return }
        withoutImplicitAnimation { applyFrame(frame, to: view) }
    }

    @MainActor func cancelRowAnimations(on view: ListRowView) { view.layer?.removeAllAnimations() }
    @MainActor func rowClipsToBounds(_ view: ListRowView) -> Bool { view.layer?.masksToBounds ?? false }
    @MainActor func setRowClipsToBounds(_ clips: Bool, on view: ListRowView) { view.layer?.masksToBounds = clips }

    @MainActor private func addAdditiveSpring(
        keyPath: String = "position", from: Any, to: Any, keyPrefix: String, on layer: CALayer
    ) {
        let animation = makeRowSlide(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.isAdditive = true
        slideSequence &+= 1
        layer.add(animation, forKey: "\(keyPrefix)\(slideSequence)")
    }

    // Offset the view's frame rather than its layer transform so AppKit hit-testing and accessibility follow it.
    @MainActor func setRowPresentationOffset(_ dy: CGFloat, on view: ListRowView) {
        guard view.presentationOffset != dy else { return }
        view.presentationOffset = dy
        applyFrame(view.placedFrame.offsetBy(dx: 0, dy: dy), to: view)
    }

    @MainActor func setRowFrame(_ frame: CGRect, on view: ListRowView, animated: Bool) {
        view.placedFrame = frame
        let presented = frame.offsetBy(dx: 0, dy: view.presentationOffset)
        guard animated, let layer = view.layer else {
            placeView(presented, on: view)
            return
        }
        let previousPosition = layer.position
        withoutLayerActions { view.frame = presented }
        let offset = CGPoint(x: previousPosition.x - layer.position.x, y: previousPosition.y - layer.position.y)
        guard offset != .zero else { return }
        addAdditiveSpring(from: offset, to: CGPoint.zero, keyPrefix: "listRowSlide", on: layer)
    }

    @MainActor func unfoldRow(to frame: CGRect, on view: ListRowView) {
        guard let layer = view.layer else {
            setRowFrame(frame, on: view, animated: false)
            return
        }
        let previousSize = layer.bounds.size
        setRowFrame(frame, on: view, animated: true)
        let closed = CGSize(
            width: previousSize.width - layer.bounds.width,
            height: previousSize.height - layer.bounds.height
        )
        guard closed != .zero else { return }
        addAdditiveSpring(keyPath: "bounds.size", from: closed, to: CGSize.zero, keyPrefix: "listRowUnfold", on: layer)
    }

    // Animates only the layer presentation so AppKit still renders the non-zero-height snapshot view.
    @MainActor func foldView(_ view: NSView, toSeamAt seamY: CGFloat) {
        guard let layer = view.layer else { return }
        let standing = view.frame, position = layer.position, size = layer.bounds.size
        let (closedPosition, closedSize) = withoutLayerActions { () -> (CGPoint, CGSize) in
            view.frame = CGRect(x: standing.minX, y: seamY, width: standing.width, height: 0)
            defer { view.frame = standing }
            return (layer.position, layer.bounds.size)
        }
        for (keyPath, from, to, key) in [
            ("position", position as Any, closedPosition as Any, "listRowFoldPosition"),
            ("bounds.size", size as Any, closedSize as Any, "listRowFoldSize"),
        ] {
            let animation = makeRowSlide(keyPath: keyPath)
            animation.fromValue = from
            animation.toValue = to
            animation.fillMode = .both
            animation.isRemovedOnCompletion = false
            layer.add(animation, forKey: key)
        }
    }

#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

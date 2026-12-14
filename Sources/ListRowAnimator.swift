//
//  ListRowAnimator.swift
//  ListViewKit
//

import CoreGraphics
import Foundation

/// Displaces mounted rows on top of their layout placement.
@MainActor
public protocol ListRowAnimator {
    /// Called once per frame before that frame's `update` calls to advance time-based state.
    mutating func willUpdate(_ context: ListAnimatorContext)
    /// Displaces one mounted row for the current frame.
    func update(row: ListRowView, at index: Int, frame: CGRect, in context: ListAnimatorContext)
    /// Shifts stored content-space coordinates when deferred measurement rebases `contentOffset`.
    mutating func rebase(byContentOffset delta: CGFloat)
    /// Drops all state before the list stops using the animator and clears row displacements.
    mutating func reset()
    /// Whether the list should keep its display link running for another frame.
    var wantsNextFrame: Bool { get }
    /// Maximum vertical displacement applied by `update`, used to overscan row mounting.
    var maximumDisplacement: CGFloat { get }
}

protocol ListRowAnimatorOwnedState {
    mutating func takeOwnedState()
    func forgetRow(mountID: Int)
}

public extension ListRowAnimator {
    mutating func willUpdate(_: ListAnimatorContext) {}
    func update(row _: ListRowView, at _: Int, frame _: CGRect, in _: ListAnimatorContext) {}
    mutating func rebase(byContentOffset _: CGFloat) {}
    mutating func reset() {}
    var wantsNextFrame: Bool { false }
    var maximumDisplacement: CGFloat { 0 }
}

/// Per-frame geometry and scroll state delivered to a ``ListRowAnimator``.
public struct ListAnimatorContext: Sendable {
    public let viewportRect: CGRect
    public let contentRect: CGRect
    public let interactionAnchorY: CGFloat
    public let scrollDelta: CGFloat
    public let deltaTime: TimeInterval
    public let isUserInteracting: Bool
}

public extension ListRowView {
    /// Displaces this row vertically by `dy` from its layout placement.
    func setPresentationOffset(_ dy: CGFloat) {
        setRowPresentationOffset(dy, on: self)
    }
}

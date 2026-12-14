//
//  ListBouncyAnimator.swift
//  ListViewKit
//
//  Port of BouncyLayout by Robert-Hein Hooijmans (MIT, https://github.com/roberthein/BouncyLayout).
//

import CoreGraphics
import Foundation

/// Elastic per-row spring lag while scrolling, modelled after BouncyLayout.
public struct ListBouncyAnimator: Equatable {
    /// Spring presets matching BouncyLayout.
    public enum BounceStyle: Sendable, Hashable {
        case subtle, regular, prominent

        public var damping: CGFloat {
            switch self {
            case .subtle: 0.8
            case .regular: 0.7
            case .prominent: 0.5
            }
        }

        public var frequency: CGFloat {
            switch self {
            case .subtle: 2
            case .regular: 1.5
            case .prominent: 1
            }
        }
    }

    /// Attachment damping ratio, clamped to `0.01...10`.
    public var damping: CGFloat {
        didSet { damping = Self.validate(damping, in: 0.01 ... 10, default: BounceStyle.subtle.damping) }
    }

    /// Attachment oscillation frequency in hertz, clamped to `0.1...50`.
    public var frequency: CGFloat {
        didSet { frequency = Self.validate(frequency, in: 0.1 ... 50, default: BounceStyle.subtle.frequency) }
    }

    private static let restingDisplacement: CGFloat = 0.05
    private static let restingVelocity: CGFloat = 0.5

    // Reference storage so value copies share display state within one list; forked per list via `takeOwnedState()`.
    final class Board {
        struct Attachment {
            var displacement: CGFloat = 0
            var velocity: CGFloat = 0
            var anchorY: CGFloat
            var seen: TimeInterval
        }

        var attachments: [Int: Attachment] = [:]
        var clock: TimeInterval = 0
        var lastPrune: TimeInterval = 0
        var hasActiveAttachment = false

        func isActive(_ attachment: Attachment) -> Bool {
            abs(attachment.displacement) > ListBouncyAnimator.restingDisplacement
                || abs(attachment.velocity) > ListBouncyAnimator.restingVelocity
        }

        func recomputeActiveState() {
            hasActiveAttachment = attachments.values.contains(where: isActive)
        }
    }

    private(set) var board = Board()

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.damping == rhs.damping && lhs.frequency == rhs.frequency
    }

    public init(damping: CGFloat = BounceStyle.subtle.damping, frequency: CGFloat = BounceStyle.subtle.frequency) {
        self.damping = Self.validate(damping, in: 0.01 ... 10, default: BounceStyle.subtle.damping)
        self.frequency = Self.validate(frequency, in: 0.1 ... 50, default: BounceStyle.subtle.frequency)
    }

    public init(style: BounceStyle) { self.init(damping: style.damping, frequency: style.frequency) }

    func displacement(forKey key: Int) -> CGFloat { board.attachments[key]?.displacement ?? 0 }

    private static func validate(_ value: CGFloat, in range: ClosedRange<CGFloat>, default fallback: CGFloat) -> CGFloat {
        value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : fallback
    }
}

// Separate extension keeps `ListBouncyAnimator` nonisolated rather than inferring `@MainActor` on the struct.
extension ListBouncyAnimator: ListRowAnimator {
    public var maximumDisplacement: CGFloat { 200 }
    public var wantsNextFrame: Bool { board.hasActiveAttachment }

    public mutating func willUpdate(_ context: ListAnimatorContext) {
        board.clock += context.deltaTime
        guard !board.attachments.isEmpty else {
            board.hasActiveAttachment = false
            return
        }
        let omega = 2 * CGFloat.pi * frequency, zeta = damping
        let scrollDelta = context.scrollDelta, touchY = context.interactionAnchorY, deltaTime = context.deltaTime
        var anyActive = false
        var index = board.attachments.startIndex
        while index < board.attachments.endIndex {
            var attachment = board.attachments.values[index]
            if scrollDelta != 0 {
                attachment.displacement += scrollDelta * min(1, abs(touchY - attachment.anchorY) / 1000)
            }
            SoftConstraint.step(
                position: &attachment.displacement, velocity: &attachment.velocity, towards: 0,
                angularFrequency: omega, dampingRatio: zeta, deltaTime: deltaTime
            )
            if board.isActive(attachment) {
                anyActive = true
            } else {
                attachment.displacement = 0
                attachment.velocity = 0
            }
            board.attachments.values[index] = attachment
            board.attachments.formIndex(after: &index)
        }
        board.hasActiveAttachment = anyActive
        if board.clock - board.lastPrune > 1 {
            board.lastPrune = board.clock
            let clock = board.clock
            board.attachments = board.attachments.filter { clock - $0.value.seen < 1 }
            if board.hasActiveAttachment { board.recomputeActiveState() }
        }
    }

    @MainActor public func update(row: ListRowView, at _: Int, frame: CGRect, in _: ListAnimatorContext) {
        row.setPresentationOffset(attach(at: frame.midY, key: row.mountID))
    }

    func attach(at slotY: CGFloat, key: Int) -> CGFloat {
        if let index = board.attachments.index(forKey: key) {
            board.attachments.values[index].anchorY = slotY
            board.attachments.values[index].seen = board.clock
            return board.attachments.values[index].displacement
        }
        board.attachments[key] = .init(anchorY: slotY, seen: board.clock)
        return 0
    }

    public mutating func rebase(byContentOffset delta: CGFloat) {
        guard delta != 0, !board.attachments.isEmpty else { return }
        var index = board.attachments.startIndex
        while index < board.attachments.endIndex {
            board.attachments.values[index].anchorY += delta
            board.attachments.formIndex(after: &index)
        }
    }

    public mutating func reset() {
        board.attachments.removeAll()
        board.hasActiveAttachment = false
    }
}

extension ListBouncyAnimator: ListRowAnimatorOwnedState {
    mutating func takeOwnedState() { board = Board() }

    func forgetRow(mountID: Int) {
        guard let removed = board.attachments.removeValue(forKey: mountID) else { return }
        if board.hasActiveAttachment, board.isActive(removed) { board.recomputeActiveState() }
    }
}

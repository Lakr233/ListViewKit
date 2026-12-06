//
//  ListBouncyAnimator.swift
//  ListViewKit
//
//  A 1:1 port of BouncyLayout by Robert-Hein Hooijmans, MIT licensed.
//  https://github.com/roberthein/BouncyLayout
//

import Foundation

#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

/// The elastic lag rows show while the list scrolls — BouncyLayout's physics,
/// carried over verbatim onto ``ListRowAnimator``.
///
/// One spring **per row**, attached to the slot the list placed it at, exactly
/// as the original attaches a `UIAttachmentBehavior` to every visible cell.
/// A frame of scrolling displaces each row by the scroll delta scaled by its
/// distance from the touch — `|touch − anchor| / 1000`, the original's
/// resistance, capped at the full delta — and the spring then pulls the row
/// back to its slot. Rows near the hand move rigidly with the scroll; far
/// ones trail and catch up.
///
/// The pump is deliberately **not** gated on the hand. The original feeds
/// every bounds change through the same formula — a drag, momentum, a
/// rubber-band — using the pan gesture's last known location as the touch,
/// which is precisely what ``ListAnimatorContext/interactionAnchorY`` holds
/// while momentum carries on. Gating on `isUserInteracting` was the previous
/// model's choice, and it is one of the visible differences between the two.
///
/// What maps where:
/// - `UIAttachmentBehavior` (damping, frequency) → the solver the behaviour
///   runs on. UIKit Dynamics is Box2D underneath, and an attachment with a
///   damping and a frequency is its soft constraint: ω = 2πf, ζ = damping,
///   integrated semi-implicitly one step per frame — ``step(_:by:)`` is that
///   arithmetic, not a stand-in for it.
/// - `prepare()` adding behaviours for cells entering the buffered viewport →
///   a row unseen by `update` attaches on first sight, at its slot, holding no
///   displacement — the original anchors at the cell's current centre.
/// - behaviours removed once a cell leaves → followers unseen for a while are
///   pruned; the list stops offering a row the moment it unmounts.
/// - `shouldInvalidateLayout(forBoundsChange:)` → ``willUpdate(_:)``, whose
///   `scrollDelta` is the same bounds travel with compensation already
///   subtracted.
/// - `floor(item.center)` after each pump → dropped, deliberately. It exists
///   to pixel-align `UICollectionView` cell frames; on a transform channel it
///   only quantised the motion into visible 1pt stairs. See ``pump``.
/// - `VIEWPORT_BUFFER` (200pt) → ``maximumDisplacement``, which is what the
///   list overscans its mounting rectangle by.
/// - the original tears down and re-adds every behaviour when a visible cell
///   changes size → a row whose slot moved is re-anchored in place, keeping
///   its displacement, which is the same repair without the one-frame pop.
///
/// Nothing here knows about views or time sources beyond the context handed
/// in. Not `Sendable`: the board it stores is shared mutable state.
public struct ListBouncyAnimator: Equatable {
    /// The original's three presets, numbers untouched.
    public enum BounceStyle: Sendable, Hashable {
        case subtle
        case regular
        case prominent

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

    /// The attachment's damping ratio. Below 1 a row overshoots its slot and
    /// comes back; the presets all sit below 1 on purpose.
    public var damping: CGFloat {
        didSet { damping = Self.validate(damping, in: 0.01 ... 10, default: BounceStyle.subtle.damping) }
    }

    /// The attachment's oscillation frequency, in hertz.
    ///
    /// Both knobs are read on every step, so a change reaches the springs
    /// already in flight — there is no per-attachment tuning to go stale.
    public var frequency: CGFloat {
        didSet { frequency = Self.validate(frequency, in: 0.1 ... 50, default: BounceStyle.subtle.frequency) }
    }

    /// The original divides the distance from the touch by this to grade the
    /// pump: a row 1000pt away absorbs the full scroll delta, a row under the
    /// finger none of it.
    static var resistanceDistance: CGFloat { 1000 }

    /// The original insets its viewport by this much when deciding which
    /// cells deserve a behaviour, so fast scrolling does not outrun the
    /// springs. Here it is what the list widens its mounting rectangle by.
    static var viewportBuffer: CGFloat { 200 }

    /// Displacement below this, with velocity below ``restingVelocity``, is
    /// indistinguishable from rest at any scale factor a display has.
    private static var restingDisplacement: CGFloat { 0.05 }
    /// Points per second.
    private static var restingVelocity: Double { 0.5 }

    /// The per-row attachments.
    ///
    /// A reference on purpose: the list stores the animator as a value and
    /// mutates it in place, and every copy it takes along the way has to see
    /// the same attachments or a row would restart its spring on each frame.
    /// Attachment state is display state, not configuration — it never feeds
    /// back into the knobs.
    ///
    /// Sharing stops at the list, though. One value installed on two lists
    /// would otherwise pump and step each list's springs with the other's
    /// scrolling, so a list takes a board of its own when the animator is
    /// installed; see ``ListRowAnimatorOwnedState``.
    final class Board {
        struct Attachment {
            /// How far the row sits from its slot right now, in points.
            var displacement: CGFloat = 0
            /// Points per second, carried between steps the way a body's
            /// velocity persists between physics ticks.
            var velocity: CGFloat = 0
            /// The slot the spring is attached to, in content space.
            var anchorY: CGFloat
            var seen: TimeInterval
        }

        var attachments: [Int: Attachment] = [:]
        var clock: TimeInterval = 0
        var lastPrune: TimeInterval = 0
        var hasActiveAttachment = false

        func isActive(_ attachment: Attachment) -> Bool {
            abs(attachment.displacement) > ListBouncyAnimator.restingDisplacement
                || abs(attachment.velocity) > CGFloat(ListBouncyAnimator.restingVelocity)
        }

        func recomputeActiveState() {
            hasActiveAttachment = attachments.values.contains(where: isActive)
        }
    }

    private(set) var board = Board()

    /// Equality is over the knobs. The attachments are display state — two
    /// configurations are the same animator whatever each happens to be
    /// showing this frame.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.damping == rhs.damping && lhs.frequency == rhs.frequency
    }

    /// The no-argument animator is `.subtle` — the gentlest of the original's
    /// styles, and the requested default here. The original's own default is
    /// `.regular`; reach for it, or further, by name.
    public init(damping: CGFloat = BounceStyle.subtle.damping, frequency: CGFloat = BounceStyle.subtle.frequency) {
        self.damping = Self.validate(damping, in: 0.01 ... 10, default: BounceStyle.subtle.damping)
        self.frequency = Self.validate(frequency, in: 0.1 ... 50, default: BounceStyle.subtle.frequency)
    }

    public init(style: BounceStyle) {
        self.init(damping: style.damping, frequency: style.frequency)
    }

    // MARK: - Attachments

    /// How far the attachment for `key` is currently displacing its row.
    func displacement(forKey key: Int) -> CGFloat {
        board.attachments[key]?.displacement ?? 0
    }

    /// The original's `update(behavior:and:in:for:)`, for one attachment.
    ///
    /// `delta < 0 ? max(delta, delta · resistance) : min(delta, delta ·
    /// resistance)` — the resistance grades the pump by distance from the
    /// touch and the min/max caps it at the full delta, both branches picking
    /// the smaller magnitude. The velocity is untouched, exactly as moving a
    /// dynamic item's centre does not touch the body's velocity.
    ///
    /// The one line of the original deliberately not carried over is
    /// `item.center = floor(item.center)`. That floor pixel-aligns cell
    /// frames for `UICollectionView`; here the displacement lands on a
    /// transform, where sub-pixel is exactly what smoothness is made of, and
    /// carrying it over quantised every row to 1pt stairs — a slow scroll
    /// pumped fractions that the floor swallowed whole, then popped.
    private func pump(_ attachment: inout Board.Attachment, delta: CGFloat, touchY: CGFloat) {
        guard delta != 0 else { return }
        let resistance = abs(touchY - attachment.anchorY) / Self.resistanceDistance
        let bite = delta < 0 ? max(delta, delta * resistance) : min(delta, delta * resistance)
        attachment.displacement += bite
    }

    /// One physics step of the behaviour's spring: Box2D's soft constraint,
    /// which is what `UIDynamicAnimator` — a Box2D wrapper — runs for a
    /// `UIAttachmentBehavior` with a damping and a frequency. The behaviour's
    /// frequency is in hertz, so ω = 2πf, and its damping is the ratio ζ;
    /// ``SoftConstraint`` is the arithmetic itself. Afterwards the tail is
    /// snapped, so a settled row reads exactly its placement.
    private func step(
        _ attachment: inout Board.Attachment,
        angularFrequency: CGFloat,
        dampingRatio: CGFloat,
        by deltaTime: TimeInterval
    ) {
        SoftConstraint.step(
            position: &attachment.displacement,
            velocity: &attachment.velocity,
            towards: 0,
            angularFrequency: angularFrequency,
            dampingRatio: dampingRatio,
            deltaTime: deltaTime
        )
        if abs(attachment.displacement) <= Self.restingDisplacement,
           abs(attachment.velocity) <= CGFloat(Self.restingVelocity) {
            attachment.displacement = 0
            attachment.velocity = 0
        }
    }

    // MARK: - Validation

    /// Keeps a value inside the range the model is defined on.
    ///
    /// These are public knobs in the end, and a spring configured with a
    /// negative frequency or a `NaN` damping does not misbehave gracefully:
    /// it propagates the `NaN` into every row frame on the next pass.
    private static func validate<T: BinaryFloatingPoint>(
        _ value: T,
        in range: ClosedRange<T>,
        default fallback: T
    ) -> T {
        guard value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }
}

/// Stated in an extension rather than on the type: conforming to a
/// main-actor protocol at the declaration would infer that isolation for the
/// whole type, and the model is meant to be usable — and testable — without
/// one.
extension ListBouncyAnimator: ListRowAnimator {
    public var maximumDisplacement: CGFloat { Self.viewportBuffer }

    /// Frames are owed while any attachment is still on its way home.
    public var wantsNextFrame: Bool {
        board.hasActiveAttachment
    }

    /// The original's `shouldInvalidateLayout(forBoundsChange:)` and the
    /// dynamic animator's tick, in that order: the bounds travel lands on
    /// every attachment first, then time passes and the springs pull back.
    ///
    /// Every scroll pumps — momentum and rebounds included. The touch the
    /// resistance is measured from is wherever the hand was last seen, which
    /// is also what `panGestureRecognizer.location(in:)` answers after the
    /// lift.
    public mutating func willUpdate(_ context: ListAnimatorContext) {
        board.clock += context.deltaTime
        guard !board.attachments.isEmpty else {
            board.hasActiveAttachment = false
            return
        }
        let angularFrequency = 2 * CGFloat.pi * frequency
        let dampingRatio = damping
        let scrollDelta = context.scrollDelta
        let touchY = context.interactionAnchorY
        let deltaTime = context.deltaTime
        var anyActive = false
        var index = board.attachments.startIndex
        while index < board.attachments.endIndex {
            var attachment = board.attachments.values[index]
            pump(&attachment, delta: scrollDelta, touchY: touchY)
            step(&attachment, angularFrequency: angularFrequency, dampingRatio: dampingRatio, by: deltaTime)
            if board.isActive(attachment) {
                anyActive = true
            }
            board.attachments.values[index] = attachment
            board.attachments.formIndex(after: &index)
        }
        board.hasActiveAttachment = anyActive
        // Attachments whose rows have not been offered for a while belong to
        // rows that are no longer mounted; nothing on screen shows them.
        if board.clock - board.lastPrune > 1 {
            board.lastPrune = board.clock
            let clock = board.clock
            board.attachments = board.attachments.filter { clock - $0.value.seen < 1 }
            if board.hasActiveAttachment {
                board.recomputeActiveState()
            }
        }
    }

    /// Keyed by the row's mount rather than `index`. The original's
    /// behaviours hang off the cell's attributes; an index is only a slot,
    /// and an apply that inserts, removes or moves items mid-bounce would
    /// hand every shifted row its neighbour's spring.
    @MainActor
    public func update(row: ListRowView, at _: Int, frame: CGRect, in _: ListAnimatorContext) {
        row.setPresentationOffset(attach(at: frame.midY, key: row.mountID))
    }

    /// Looks an attachment up, making one the first time a row is seen.
    ///
    /// A new attachment anchors at the slot the list just placed the row at
    /// and holds no displacement — the original attaches at the cell's
    /// current centre, and a cell entering the buffered viewport is at its
    /// layout position. A row whose slot has moved since is re-anchored in
    /// place with its displacement kept: the original handles a resize by
    /// tearing every behaviour down and re-adding it, which zeroes the whole
    /// screen's springs for a frame, and keeping the displacement is that
    /// repair without the pop.
    func attach(at slotY: CGFloat, key: Int) -> CGFloat {
        if let index = board.attachments.index(forKey: key) {
            board.attachments.values[index].anchorY = slotY
            board.attachments.values[index].seen = board.clock
            return board.attachments.values[index].displacement
        }
        board.attachments[key] = .init(anchorY: slotY, seen: board.clock)
        return 0
    }

    /// Moves the stored anchors with the content coordinate space.
    ///
    /// Compensation shifts the offset so rows above it can resize without
    /// visible motion. The rows do not move, but the space they are addressed
    /// in does, and every anchor is a coordinate in it.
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
    mutating func takeOwnedState() {
        board = Board()
    }

    func forgetRow(mountID: Int) {
        guard let removed = board.attachments.removeValue(forKey: mountID) else { return }
        if board.hasActiveAttachment, board.isActive(removed) {
            board.recomputeActiveState()
        }
    }
}

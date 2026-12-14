import CoreGraphics

/// Tracks reader-perceived scroll travel by excluding intentional internal offset shifts.
struct ScrollLedger {
    private(set) var pending: CGFloat = 0
    private var reference: CGFloat = 0

    mutating func accrue(offsetY: CGFloat) {
        pending += offsetY - reference
        reference = offsetY
    }

    /// Order-independent exclusion: shifts `reference` rather than `pending`.
    mutating func exclude(_ dy: CGFloat) {
        reference += dy
    }

    mutating func consume() -> CGFloat {
        defer { pending = 0 }
        return pending
    }

    mutating func reset(offsetY: CGFloat) {
        pending = 0
        reference = offsetY
    }
}

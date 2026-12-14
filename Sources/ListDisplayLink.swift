import DisplayLink
import Foundation

extension DisplayLinkFrameRateRange {
    /// Shared rate range so scrolling and row-animator links coalesce; floor 60 fits 60 Hz displays.
    static let list = DisplayLinkFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
}

/// Measures actual inter-frame elapsed time (UIKit `frame.duration` is nominal, not elapsed).
struct DisplayLinkClock {
    private var lastTimestamp: TimeInterval?

    mutating func elapsed(at frame: DisplayLinkFrame) -> TimeInterval {
        defer { lastTimestamp = frame.timestamp }
        if let gap = lastTimestamp.map({ frame.timestamp - $0 }), gap.isFinite, gap > 0 {
            return gap
        }
        return frame.duration.isFinite ? max(0, frame.duration) : 0
    }
}

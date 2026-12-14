#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

/// Where a row should end up when the list scrolls to it.
public enum ListRowPosition: Sendable {
    /// Fully visible, with as little movement as possible.
    case nearest
    case top, middle, bottom
}

struct ListScrollDestination<ID: Hashable> {
    enum Place {
        // Never `.nearest`, which is resolved once against the starting offset.
        case row(ID, ListRowPosition)
        case bottom
    }

    let place: Place
    let serial: UInt
}

extension ListView {
    func retargetScrollDestination() {
        guard let destination = scrollDestination else { return }
        guard destination.serial == scrollingSerial else {
            scrollDestination = nil
            return
        }
        switch destination.place {
        case let .row(identifier, position):
            guard let index = index(of: identifier) else {
                scrollDestination = nil
                return
            }
            retargetScrolling(to: offset(showingRowAt: index, at: position))
        case .bottom:
            retargetScrolling(to: maximumContentOffset)
        }
    }

    func resolvedPlacement(ofRowAt index: Int, at position: ListRowPosition) -> ListRowPosition? {
        guard position == .nearest else { return position }
        let targetRect = rectForRow(at: index)
        let insets = adjustedContentInset
        let visibleMinY = contentOffset.y + insets.top
        let visibleHeight = max(0, bounds.height - insets.top - insets.bottom)
        if targetRect.height > visibleHeight || targetRect.minY < visibleMinY { return .top }
        if targetRect.maxY <= visibleMinY + visibleHeight { return nil }
        return .bottom
    }

    func offset(showingRowAt index: Int, at position: ListRowPosition) -> CGPoint {
        let targetRect = rectForRow(at: index)
        let insets = adjustedContentInset
        let visibleHeight = max(0, bounds.height - insets.top - insets.bottom)
        let targetOffsetY: CGFloat = switch position {
        case .nearest, .top: targetRect.minY - insets.top
        case .middle: targetRect.midY - insets.top - visibleHeight / 2
        case .bottom: targetRect.maxY - bounds.height + insets.bottom
        }
        return nearestScrollLocationInBounds(offset: CGPoint(x: contentOffset.x, y: targetOffsetY))
    }
}

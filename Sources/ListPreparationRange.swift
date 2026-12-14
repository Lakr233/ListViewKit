import CoreGraphics

/// How far past the viewport a list keeps rows ready.
public struct ListPreparationRange: Hashable, Sendable {
    enum Unit: Hashable, Sendable { case points, viewports }

    let unit: Unit
    let ahead, behind: CGFloat

    /// Nothing is made ready ahead of the scroll.
    public static let none = ListPreparationRange(unit: .points, ahead: 0, behind: 0)
    /// Rows within `distance` points above and below the viewport.
    public static func points(_ distance: CGFloat) -> ListPreparationRange { .init(unit: .points, ahead: distance, behind: distance) }
    /// Rows within `multiple` viewport heights above and below the viewport.
    public static func viewports(_ multiple: CGFloat) -> ListPreparationRange { .init(unit: .viewports, ahead: multiple, behind: multiple) }
    /// Rows within `ahead` points in the scroll direction and `behind` points opposite.
    public static func points(ahead: CGFloat, behind: CGFloat) -> ListPreparationRange { .init(unit: .points, ahead: ahead, behind: behind) }
    /// Rows within `ahead` viewport heights in the scroll direction and `behind` opposite.
    public static func viewports(ahead: CGFloat, behind: CGFloat) -> ListPreparationRange { .init(unit: .viewports, ahead: ahead, behind: behind) }

    var isEmpty: Bool { !(ahead > 0) && !(behind > 0) }

    func reach(viewportHeight: CGFloat) -> (ahead: CGFloat, behind: CGFloat) {
        let s: CGFloat = unit == .viewports ? viewportHeight : 1
        return (ahead * s > 0 ? ahead * s : 0, behind * s > 0 ? behind * s : 0)
    }
}

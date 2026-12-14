#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

public extension ListView {
    var visibleRowViews: [ListRowView] { visibleRows.values.map(\.view) }
    var indicesForVisibleRows: [Int] { Array(rowLayout.indices(intersecting: viewportRect)) }

    /// The row view showing `identifier`, if currently mounted (including overscan and preparation rows).
    func rowView(for identifier: Item.ID) -> ListRowView? { visibleRows[identifier]?.view }

    func rectForRow(at index: Int) -> CGRect {
        guard var frame = rowLayout.frame(for: index) else { return .zero }
        frame.origin.y += topInset
        return frame
    }

    func rectForRow(with identifier: Item.ID) -> CGRect {
        index(of: identifier).map { rectForRow(at: $0) } ?? .zero
    }
}

extension ListView {
    func index(of identifier: Item.ID) -> Int? { indexByID[identifier] }

    func measuredHeight(at index: Int, willMount: Bool) -> CGFloat? {
        let item = content[index]
        guard let registrationIndex = registrationIndex(for: item) else { return nil }
        let context = context(at: index, purpose: .measurement, willMount: willMount)
        return registration(registrationIndex).height?(item, context)
            ?? selfSizingHeight(for: item, registrationIndex: registrationIndex, context: context)
    }
}

#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

/// Why a row is being configured.
public enum ListRowPurpose: Sendable {
    case display, measurement
}

/// Positional and sizing context passed to row closures.
public struct ListRowContext: Sendable {
    public let index: Int
    public let width: CGFloat
    public let purpose: ListRowPurpose
    public let willMount: Bool
}

/// Declarative registration describing how to match, size, prepare, and configure a row type.
public struct ListRow<Item: Identifiable & Hashable & SendableMetatype, RowView: ListRowView> {
    var registration: ListRowRegistration<Item>

    public init(_: RowView.Type = RowView.self) {
        registration = .init(makeRow: { RowView() }, configure: { view, _, _ in _ = Self.cast(view) })
    }

    public func when(_ predicate: @escaping @MainActor (Item) -> Bool) -> Self { map { $0.matches = predicate } }
    public func height(_ height: @escaping @MainActor (Item, ListRowContext) -> CGFloat) -> Self { map { $0.height = height } }
    public func estimatedHeight(_ height: CGFloat) -> Self { map { $0.estimatedHeight = height } }
    public func heightDependsOnIndex() -> Self { map { $0.heightDependsOnIndex = true } }
    public func prepare(_ prepare: @escaping @MainActor (Item, ListRowContext) -> Bool) -> Self { map { $0.prepare = prepare } }
    public func configure(_ configure: @escaping @MainActor (RowView, Item, ListRowContext) -> Void) -> Self {
        map { $0.configure = { view, item, context in configure(Self.cast(view), item, context) } }
    }

    @MainActor
    private static func cast(_ view: ListRowView) -> RowView {
        guard let row = view as? RowView else { preconditionFailure("Expected \(RowView.self) but got \(type(of: view)).") }
        return row
    }

    private func map(_ transform: (inout ListRowRegistration<Item>) -> Void) -> Self {
        var copy = self
        transform(&copy.registration)
        return copy
    }
}

/// Type-erased row registration stored by `ListView`.
public struct ListRowRegistration<Item: Identifiable & Hashable & SendableMetatype> {
    var matches: (@MainActor (Item) -> Bool)?
    var makeRow: @MainActor () -> ListRowView
    var height: (@MainActor (Item, ListRowContext) -> CGFloat)?
    var estimatedHeight: CGFloat?
    var heightDependsOnIndex = false
    var prepare: (@MainActor (Item, ListRowContext) -> Bool)?
    var configure: @MainActor (ListRowView, Item, ListRowContext) -> Void
}

/// Result builder composing ``ListRow`` registrations for ``ListView/rows(_:)``.
@resultBuilder
public enum ListRowsBuilder<Item: Identifiable & Hashable & SendableMetatype> {
    public static func buildExpression<RowView: ListRowView>(_ row: ListRow<Item, RowView>) -> [ListRowRegistration<Item>] { [row.registration] }
    public static func buildBlock(_ registrations: [ListRowRegistration<Item>]...) -> [ListRowRegistration<Item>] { registrations.flatMap(\.self) }
    public static func buildArray(_ registrations: [[ListRowRegistration<Item>]]) -> [ListRowRegistration<Item>] { registrations.flatMap(\.self) }
    public static func buildOptional(_ registrations: [ListRowRegistration<Item>]?) -> [ListRowRegistration<Item>] { registrations ?? [] }
    public static func buildEither(first registrations: [ListRowRegistration<Item>]) -> [ListRowRegistration<Item>] { registrations }
    public static func buildEither(second registrations: [ListRowRegistration<Item>]) -> [ListRowRegistration<Item>] { registrations }
}

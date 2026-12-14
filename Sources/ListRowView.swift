// Copyright (c) 2025 ktiays

#if canImport(UIKit)
    import UIKit

    /// Base class for a list row view.
    open class ListRowView: UIView {
        public internal(set) var placedFrame: CGRect = .zero
        var presentationOffset: CGFloat = 0
        var mountID = 0
        var isOfferedToRowAnimator = false, isMountedInList = false

        open func prepareForReuse() {}
        open func withAnimation(_ block: @escaping () -> Void) { withListAnimation(block) }

        override public init(frame: CGRect) {
            super.init(frame: frame)
            clipsToBounds = true
        }

        @available(*, unavailable) public required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func requestLayout() { setNeedsLayout() }
        func layoutNow() { layoutIfNeeded() }
    }
#elseif canImport(AppKit)
    import AppKit

    /// Base class for a list row view.
    open class ListRowView: NSView {
        nonisolated override open var isFlipped: Bool { true }
        public internal(set) var placedFrame: CGRect = .zero
        var presentationOffset: CGFloat = 0
        var mountID = 0
        var isOfferedToRowAnimator = false, isMountedInList = false

        override open func prepareForReuse() { super.prepareForReuse() }
        open func withAnimation(_ block: @escaping () -> Void) { withListAnimation(block) }

        override public init(frame: CGRect) {
            super.init(frame: frame)
            postsFrameChangedNotifications = false
            postsBoundsChangedNotifications = false
            wantsLayer = true
            layer?.masksToBounds = true
        }

        @available(*, unavailable) public required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func requestLayout() { needsLayout = true }
        func layoutNow() { layoutSubtreeIfNeeded() }
    }
#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

extension ListRowView {
    private static var lastMountID = 0

    func beginMount() {
        Self.lastMountID &+= 1
        mountID = Self.lastMountID
        isOfferedToRowAnimator = false
    }
}

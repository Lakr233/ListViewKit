#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

extension ListView {
    /// Measures a row via Auto Layout on a hidden per-registration prototype.
    func selfSizingHeight(for item: Item, registrationIndex: Int, context: ListRowContext) -> CGFloat {
        let prototype = prototype(for: registrationIndex)
        prototype.width.constant = context.width
        prototype.view.prepareForReuse()
        // AppKit's `NSView.prepareForReuse()` resets `isHidden` to `false`.
        if !prototype.view.isHidden { withoutListAnimation { prototype.view.isHidden = true } }
        registration(registrationIndex).configure(prototype.view, item, context)
        prototype.view.requestLayout()
        prototype.view.layoutNow()
        #if canImport(UIKit)
            return prototype.view.systemLayoutSizeFitting(
                CGSize(width: context.width, height: 0),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            ).height
        #elseif canImport(AppKit)
            return prototype.view.fittingSize.height
        #endif
    }
}

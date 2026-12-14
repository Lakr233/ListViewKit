#if canImport(UIKit)
    import UIKit
    typealias DisposalPlatformView = UIView
#elseif canImport(AppKit)
    import AppKit
    typealias DisposalPlatformView = NSView
#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

extension ListView {
    struct LeavingRow {
        let identifier: Item.ID
        let frame: CGRect
        #if canImport(UIKit)
            let snapshot: DisposalSnapshotView
        #elseif canImport(AppKit)
            let view: ListRowView
            let registration: Int
        #endif
    }

    // UIKit snapshots rows immediately; AppKit records them to withhold from reusePools after recycling.
    func prepareDisposals(of removed: [Item.ID]) -> [LeavingRow] {
        removed.compactMap { identifier in
            guard let entry = visibleRows[identifier] else { return nil }
            if let index = indexByID[identifier], isKeptOnlyForPreparation(entry.view, at: index, identifier: identifier) {
                return nil
            }
            let frame = entry.view.convert(entry.view.bounds, to: self)
            #if canImport(UIKit)
                entry.view.layoutIfNeeded()
                guard let picture = entry.view.snapshotView(afterScreenUpdates: false) else { return nil }
                let snapshot = DisposalSnapshotView(holding: picture, size: frame.size)
                placeView(frame, on: snapshot)
                addSubview(snapshot)
                return LeavingRow(identifier: identifier, frame: frame, snapshot: snapshot)
            #elseif canImport(AppKit)
                return LeavingRow(identifier: identifier, frame: frame, view: entry.view, registration: entry.registration)
            #endif
        }
    }

    func placeDisposals(_ leaving: [LeavingRow]) -> [(identifier: Item.ID, snapshot: DisposalSnapshotView)] {
        #if canImport(UIKit)
            leaving.map { ($0.identifier, $0.snapshot) }
        #elseif canImport(AppKit)
            leaving.compactMap { row in
                guard let snapshot = disposalSnapshot(of: row) else { return nil }
                placeView(row.frame, on: snapshot)
                addSubview(snapshot)
                return (row.identifier, snapshot)
            }
        #endif
    }

    func fadeDisposal(_ snapshot: DisposalSnapshotView) { finishDisposal(snapshot, toSeamAt: nil) }
    func foldDisposal(_ snapshot: DisposalSnapshotView, toSeamAt seamY: CGFloat) { finishDisposal(snapshot, toSeamAt: seamY) }

    func finishDisposal(_ snapshot: DisposalSnapshotView, toSeamAt seamY: CGFloat?) {
        #if canImport(UIKit)
            withListAnimation {
                if let seamY {
                    snapshot.frame = CGRect(x: snapshot.frame.minX, y: seamY, width: snapshot.frame.width, height: 0)
                }
                snapshot.alpha = 0
            } completion: { _ in
                MainActor.assumeIsolated { snapshot.removeFromSuperview() }
            }
        #elseif canImport(AppKit)
            // Keep fold inside the list's animation group so its timing matches sliding rows.
            withListAnimation {
                if let seamY { foldView(snapshot, toSeamAt: seamY) }
                snapshot.alphaValue = 0
            }
            afterRowSlide { [weak self] in self?.endDisposal(snapshot) }
        #endif
    }

    #if !canImport(UIKit) && canImport(AppKit)
        private func disposalSnapshot(of row: LeavingRow) -> DisposalSnapshotView? {
            if let generation = withholdRecycledRow(row.view, registration: row.registration) {
                cancelRowAnimations(on: row.view)
                let snapshot = DisposalSnapshotView(holding: row.view, size: row.frame.size)
                snapshot.heldRow = (row.registration, generation)
                return snapshot
            }
            row.view.display()
            guard let bitmap = row.view.bitmapImageRepForCachingDisplay(in: row.view.bounds) else { return nil }
            row.view.cacheDisplay(in: row.view.bounds, to: bitmap)
            let image = NSImage(size: row.view.bounds.size)
            image.addRepresentation(bitmap)
            return DisposalSnapshotView(holding: NSImageView(image: image), size: row.frame.size)
        }

        private func endDisposal(_ snapshot: DisposalSnapshotView) {
            snapshot.removeFromSuperview()
            guard let held = snapshot.heldRow, let view = snapshot.subviews.first as? ListRowView else { return }
            snapshot.heldRow = nil
            view.removeFromSuperview()
            releaseWithheldRow(view, registration: held.registration, generation: held.generation)
        }
    #endif
}

final class DisposalSnapshotView: DisposalPlatformView {
    #if !canImport(UIKit) && canImport(AppKit)
        var heldRow: (registration: Int, generation: Int)?
        nonisolated override var isFlipped: Bool { true }
        override func hitTest(_: NSPoint) -> NSView? { nil }
    #endif

    init(holding picture: DisposalPlatformView, size: CGSize) {
        super.init(frame: CGRect(origin: .zero, size: size))
        #if canImport(UIKit)
            clipsToBounds = true
            isUserInteractionEnabled = false
        #elseif canImport(AppKit)
            wantsLayer = true
            layer?.masksToBounds = true
        #endif
        picture.frame = bounds
        picture.autoresizingMask = []
        addSubview(picture)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }
}

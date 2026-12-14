import QuartzCore

#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#else
    #error("ListViewKit requires UIKit or AppKit")
#endif

extension ListView {
    static var preparationTravelWindow: CFTimeInterval { 0.1 }
    static var preparationTravelBand: CGFloat { 0.5 }
    static var preparationQuietPeriod: CFTimeInterval { 0.25 }
    static var mostPreparationSlices: Int { 16 }
    private static var preparationWidthHoldOff: CFTimeInterval { 0.15 }
    private static var preparationTurnDistance: CGFloat { 48 }

    final var isPreparationEnabled: Bool { !preparationRange.isEmpty }
    final var isPreparing: Bool { preparationReach.ahead > 0 || preparationReach.behind > 0 }
    final var preparationRect: CGRect { widenedMountRect() }
    final var retentionRect: CGRect { widenedMountRect(margin: bounds.height / 4) }

    final func refreshPreparationReach(now: CFTimeInterval = CACurrentMediaTime()) {
        guard isPreparationEnabled, bounds.width > 0, bounds.height > 0, !isWidthChanging(now: now) else {
            preparationReach = (0, 0)
            return
        }
        preparationReach = preparationRange.reach(viewportHeight: bounds.height)
        let mounted = mountRect
        let atEnd = mounted.maxY >= rowLayout.contentHeight
        let edgeHeading = atEnd ? -1 : 1
        if (mounted.minY <= 0) != atEnd, preparationHeading != edgeHeading {
            preparationHeading = edgeHeading
            preparationReverseTravel = 0
        }
    }

    private final func isWidthChanging(now: CFTimeInterval) -> Bool {
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
            if inLiveResize { return true }
        #endif
        return now - lastWidthChangeAt < Self.preparationWidthHoldOff
    }

    private final func widenedMountRect(margin: CGFloat = 0) -> CGRect {
        let rect = mountRect
        guard isPreparing else { return rect }
        let (above, below) = preparationHeading >= 0 ? (preparationReach.behind, preparationReach.ahead) : (preparationReach.ahead, preparationReach.behind)
        let minY = min(rect.minY, max(0, rect.minY - (above + margin)))
        let maxY = max(rect.maxY, min(rowLayout.contentHeight, rect.maxY + (below + margin)))
        return CGRect(x: rect.minX, y: minY, width: rect.width, height: maxY - minY)
    }

    final func isKeptOnlyForPreparation(_ view: ListRowView, at index: Int, identifier: Item.ID, mounted: CGRect? = nil) -> Bool {
        guard isPreparing, heldRows.isEmpty || heldRows[identifier] == nil else { return false }
        let mounted = mounted ?? mountRect
        // Check stored placement in O(1) before querying the Fenwick tree.
        guard !view.placedFrame.offsetBy(dx: 0, dy: -topInset).intersects(mounted),
              let frame = rowLayout.frame(for: index)
        else { return false }
        return !frame.intersects(mounted)
    }

    final func notePreparationTravel() {
        let travel = contentOffset.y - preparationReferenceOffsetY
        preparationReferenceOffsetY = contentOffset.y
        guard abs(travel) > 0.1 else { return } // Ignore sub-pixel compensation rounding.
        lastPreparationTravelAt = CACurrentMediaTime()
        let direction = travel > 0 ? 1 : -1
        if direction != preparationHeading, preparationHeading != 0 {
            preparationReverseTravel += abs(travel)
            guard preparationReverseTravel >= Self.preparationTurnDistance else { return }
        }
        preparationHeading = direction
        preparationReverseTravel = 0
    }

    private final func isTravelling(now: CFTimeInterval) -> Bool { now - lastPreparationTravelAt < Self.preparationTravelWindow }

    final func notePreparationChange(of identifier: Item.ID) {
        guard isPreparationEnabled else { return }
        preparationSlices[identifier] = nil
        guard visibleRows[identifier] == nil else { return }
        let now = CACurrentMediaTime()
        if preparationChangedAt.count > 64 {
            preparationChangedAt = preparationChangedAt.filter { now - $0.value < Self.preparationQuietPeriod }
        }
        preparationChangedAt[identifier] = now
    }

    final func notePreparationChanges(of identifiers: [Item.ID]) {
        guard isPreparationEnabled, !identifiers.isEmpty else { return }
        if !preparationSlices.isEmpty { for id in identifiers { preparationSlices[id] = nil } }
        let kept = rowLayout.indices(intersecting: retentionRect)
        guard !kept.isEmpty else { return }
        let now = CACurrentMediaTime()
        for id in identifiers where visibleRows[id] == nil {
            if let index = indexByID[id], kept.contains(index) { preparationChangedAt[id] = now }
        }
    }

    private struct Outlook {
        enum Step { case measure(Int), slice(Int, registration: Int), mount(Int) }
        var step: Step?
        var retryAfter: CFTimeInterval?
        mutating func retry(after delay: CFTimeInterval) { retryAfter = min(retryAfter ?? delay, delay) }
    }

    final func schedulePreparation() {
        guard isPreparationEnabled, !isPreparationScheduled else { return }
        let now = CACurrentMediaTime()
        let outlook = preparationOutlook(now: now)
        guard outlook.step != nil else {
            if let delay = outlook.retryAfter { wakePreparation(after: delay) }
            return
        }
        if layoutContentDepth > 0, layoutPassWorkedOnRows, isTravelling(now: now) {
            wakePreparation(after: Self.preparationTravelWindow)
            return
        }
        isPreparationScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in MainActor.assumeIsolated { self?.prepareRows() } }
    }

    private final func wakePreparation(after delay: CFTimeInterval) {
        let fireDate = Date(timeIntervalSinceNow: max(delay, 0.01))
        if let pending = preparationWake, pending.isValid, pending.fireDate <= fireDate { return }
        preparationWake?.invalidate()
        let timer = Timer(fire: fireDate, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.preparationWake = nil
                self?.schedulePreparation()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        preparationWake = timer
    }

    final func endPreparation() {
        preparationWake?.invalidate()
        preparationWake = nil
        preparationChangedAt.removeAll()
        preparationSlices.removeAll()
        preparationReach = (0, 0)
        removeUnusedRowsFromSuperview()
    }

    private final func registrationOwedASlice(at index: Int) -> Int? {
        guard hasAnyPrepareHandler else { return nil }
        let item = items[index]
        guard (preparationSlices[item.id] ?? 0) < Self.mostPreparationSlices,
              let regIndex = registrationIndex(for: item),
              registration(regIndex).prepare != nil
        else { return nil }
        return regIndex
    }

    final func prepareRows() {
        isPreparationScheduled = false
        preparationPassCount &+= 1
        guard isPreparationEnabled, layoutContentDepth == 0 else {
            if layoutContentDepth == 0 { removeUnusedRowsFromSuperview() }
            return
        }

        rowLayout.prepareForLayout()
        var now = CACurrentMediaTime()
        refreshPreparationReach(now: now)
        if !preparationChangedAt.isEmpty {
            preparationChangedAt = preparationChangedAt.filter { now - $0.value < Self.preparationQuietPeriod }
        }

        let deadline = now + (isTravelling(now: now) ? preparationBudget.travelling : preparationBudget.resting)
        var measuredChangedAny = false, mountedAny = false
        var outlook = preparationOutlook(now: now)
        while let step = outlook.step {
            switch step {
            case let .measure(index):
                let (dy, heightChanged) = rowLayout.measureRow(at: index, anchoredAt: viewportRect)
                if dy != 0 { compensateScrollOffset(by: dy) }
                if heightChanged || dy != 0 { measuredChangedAny = true }
            case let .slice(index, registrationIndex):
                let item = items[index]
                let given = preparationSlices[item.id] ?? 0
                let wantsMore = registration(registrationIndex).prepare?(item, context(at: index, purpose: .display, willMount: true)) ?? false
                preparationSlices[item.id] = wantsMore ? given + 1 : .max
                if preparationSlices.count > 256 {
                    let indexByID = indexByID
                    preparationSlices = preparationSlices.filter { indexByID[$0.key] != nil }
                }
            case let .mount(index):
                let identifier = items[index].id
                withoutImplicitAnimation {
                    ensureRowView(at: index)
                    settleNewlyPlacedRows()
                }
                if visibleRows[identifier] == nil {
                    preparationChangedAt[identifier] = CACurrentMediaTime()
                } else {
                    mountedAny = true
                    preparedRowCount &+= 1
                }
            }
            now = CACurrentMediaTime()
            // Recompute outlook before checking deadline so post-loop scheduling sees remaining work.
            outlook = preparationOutlook(now: now)
            if now >= deadline { break }
        }

        removeUnusedRowsFromSuperview()
        if measuredChangedAny { contentSize = supposedContentSize }
        if measuredChangedAny || (mountedAny && rowAnimator != nil) { requestLayout() }
        if outlook.step != nil {
            if isTravelling(now: now) { wakePreparation(after: Self.preparationTravelWindow) } else { schedulePreparation() }
        } else if let delay = outlook.retryAfter {
            wakePreparation(after: delay)
        }
    }

    private final func preparationOutlook(now: CFTimeInterval) -> Outlook {
        var outlook = Outlook()
        guard isPreparing else {
            if isPreparationEnabled, isWidthChanging(now: now) { outlook.retry(after: Self.preparationWidthHoldOff) }
            return outlook
        }
        if !heldRows.isEmpty, let lastRelease = heldRows.values.max(), lastRelease > now {
            outlook.retry(after: lastRelease - now)
            return outlook
        }
        let mounted = mountRect
        var target = preparationRect
        let travelling = isTravelling(now: now)
        if travelling {
            let band = bounds.height * Self.preparationTravelBand
            let near = CGRect(x: target.minX, y: mounted.minY - band, width: target.width, height: mounted.height + band * 2)
            if !near.contains(target) {
                target = target.intersection(near)
                outlook.retry(after: Self.preparationTravelWindow)
            }
        }

        func nearest(in indices: some Sequence<Int>) -> Int? {
            for index in indices {
                let item = items[index]
                if visibleRows[item.id] != nil || (!rowLayout.isPending(at: index) && rowLayout.height(at: index) == 0) { continue }
                if let changedAt = preparationChangedAt[item.id] {
                    let wait = Self.preparationQuietPeriod - (now - changedAt)
                    if wait > 0 {
                        outlook.retry(after: wait)
                        continue
                    }
                }
                // Short-circuit before evaluating predicates when a catch-all registration exists.
                if !hasUnconditionalRegistration, registrationIndex(for: item) == nil { continue }
                return index
            }
            return nil
        }

        func nearestSide(_ below: Bool) -> Int? {
            let minY = below ? mounted.maxY : target.minY
            let maxY = below ? target.maxY : mounted.minY
            guard maxY > minY else { return nil }
            let indices = rowLayout.indices(intersecting: CGRect(x: 0, y: minY, width: 1, height: maxY - minY))
            return below ? nearest(in: indices) : nearest(in: indices.reversed())
        }

        let chosen: Int?
        if preparationHeading == 0 {
            switch (nearestSide(true), nearestSide(false)) {
            case let (b?, a?):
                let distBelow = (rowLayout.frame(for: b)?.minY ?? mounted.maxY) - mounted.maxY
                let distAbove = mounted.minY - (rowLayout.frame(for: a)?.maxY ?? mounted.minY)
                chosen = distBelow <= distAbove ? b : a
            case let (b?, nil): chosen = b
            case let (nil, a?): chosen = a
            case (nil, nil): chosen = nil
            }
        } else if let ahead = nearestSide(preparationHeading > 0) {
            chosen = ahead
        } else if travelling {
            chosen = nil
            if preparationHeading < 0 ? target.maxY > mounted.maxY : target.minY < mounted.minY {
                outlook.retry(after: Self.preparationTravelWindow)
            }
        } else {
            chosen = nearestSide(preparationHeading < 0)
        }

        if let chosen {
            outlook.step = rowLayout.isPending(at: chosen) ? .measure(chosen)
                : registrationOwedASlice(at: chosen).map { .slice(chosen, registration: $0) } ?? .mount(chosen)
        }
        return outlook
    }
}

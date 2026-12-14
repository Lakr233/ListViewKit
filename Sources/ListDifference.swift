/// Positional diff between two item snapshots, separating value changes from moves.
struct ListDifference<Item: Identifiable & Hashable & SendableMetatype> {
    let indexByID: [Item.ID: Int]
    let removed, added, changed, moved: [Item.ID]

    var isEmpty: Bool { removed.isEmpty && added.isEmpty && changed.isEmpty && moved.isEmpty }
    func isTailAppend(previousCount: Int) -> Bool {
        removed.isEmpty && changed.isEmpty && moved.isEmpty && !added.isEmpty && added.count == indexByID.count - previousCount
    }

    init(from old: [Item], to new: [Item], indexByID oldIndexByID: [Item.ID: Int]) {
        guard !old.isEmpty else {
            var indexByID = [Item.ID: Int](minimumCapacity: new.count)
            var added: [Item.ID] = []
            added.reserveCapacity(new.count)
            for index in new.indices {
                let id = new[index].id
                let displaced = indexByID.updateValue(index, forKey: id)
                precondition(displaced == nil, "duplicate identifier \(id) in the new content.")
                added.append(id)
            }
            (self.indexByID, self.removed, self.added, self.changed, self.moved) = (indexByID, [], added, [], [])
            return
        }

        // Match unchanged ID runs at both ends so typical edits touch only the middle.
        let shorter = min(old.count, new.count)
        var prefix = 0
        while prefix < shorter, old[prefix].id == new[prefix].id { prefix += 1 }
        var suffix = 0
        while suffix < shorter - prefix, old[old.count - 1 - suffix].id == new[new.count - 1 - suffix].id { suffix += 1 }
        let shift = new.count - old.count, oldMiddle = prefix ..< old.count - suffix
        let newMiddle = prefix ..< new.count - suffix, newSuffix = newMiddle.upperBound ..< new.count

        // Reuse oldIndexByID without rehashing when the prefix+suffix runs dominate.
        var indexByID: [Item.ID: Int]
        if oldMiddle.count < prefix + suffix {
            let oldSuffixStart = oldMiddle.upperBound
            indexByID = shift == 0 ? oldIndexByID : oldIndexByID.mapValues { $0 < oldSuffixStart ? $0 : $0 + shift }
            for index in oldMiddle { indexByID.removeValue(forKey: old[index].id) }
            indexByID.reserveCapacity(new.count)
        } else {
            indexByID = .init(minimumCapacity: new.count)
            for index in 0 ..< prefix { indexByID[new[index].id] = index }
            for index in newSuffix { indexByID[new[index].id] = index }
        }

        var (added, changed, moved): ([Item.ID], [Item.ID], [Item.ID]) = ([], [], [])
        for index in 0 ..< prefix where old[index] != new[index] { changed.append(new[index].id) }
        for index in newMiddle {
            let item = new[index], id = item.id
            let displaced = indexByID.updateValue(index, forKey: id)
            precondition(displaced == nil, "duplicate identifier \(id) in the new content.")
            guard let previousIndex = oldIndexByID[id] else {
                added.append(id)
                continue
            }
            if old[previousIndex] != item { changed.append(id) } else if previousIndex != index { moved.append(id) }
        }
        for index in newSuffix {
            if old[index - shift] != new[index] { changed.append(new[index].id) } else if shift != 0 { moved.append(new[index].id) }
        }
        var removed: [Item.ID] = []
        for index in oldMiddle {
            let id = old[index].id
            if indexByID[id] == nil { removed.append(id) }
        }
        (self.indexByID, self.removed, self.added, self.changed, self.moved) = (indexByID, removed, added, changed, moved)
    }
}

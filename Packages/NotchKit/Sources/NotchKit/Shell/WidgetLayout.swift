import Foundation

/// The order for all displays plus optional orders of single displays, keyed by a stable display id.
/// Pure value; `NotchFeature` stores `global` and `displays` under separate keys.
struct ArrangementSet: Equatable {
    var global = Arrangement()
    var displays: [String: Arrangement] = [:]

    /// A display without a stable id, or without its own order, uses the global one.
    func resolved(for key: String?) -> Arrangement { key.flatMap { displays[$0] } ?? global }
    func isCustom(_ key: String?) -> Bool { key.map { displays[$0] != nil } ?? false }

    /// Changes whichever order is in effect on that display.
    mutating func edit(for key: String?, _ body: (inout Arrangement) -> Void) {
        if let k = key, var a = displays[k] { body(&a); displays[k] = a } else { body(&global) }
    }
    /// Turning it on starts from the global order; turning it off forgets the display's own order.
    mutating func setCustom(_ on: Bool, for key: String) {
        if on { if displays[key] == nil { displays[key] = global } } else { displays[key] = nil }
    }
    /// For changes that concern every order, such as a folder taking a widget's place.
    mutating func editAll(_ body: (inout Arrangement) -> Void) {
        body(&global)
        for k in displays.keys.sorted() { var a = displays[k]!; body(&a); displays[k] = a }
    }
}

extension Arrangement {
    /// `new` takes the place of `old` in the saved order.
    mutating func put(_ new: String, at old: String) {
        guard new != old, order.contains(old) else { return }
        order.removeAll { $0 == new }
        if let i = order.firstIndex(of: old) { order[i] = new }
        if hidden.remove(old) != nil { hidden.insert(new) }
    }
    /// Ids that left `folder` go right after it, shown. A dissolved folder leaves its place to them.
    mutating func release(_ ids: [String], from folder: String, dissolved: Bool) {
        hidden.subtract(ids)
        if dissolved { hidden.remove(folder) }
        guard order.contains(folder) else { return }
        order.removeAll { ids.contains($0) }
        guard let j = order.firstIndex(of: folder) else { return }
        order.insert(contentsOf: ids, at: j + 1)
        if dissolved { order.remove(at: j) }
    }
}

/// Several widgets or launch items stacked into one tile that opens on click.
struct Folder: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var members: [String]
}

/// What a removal did, so that orders can be fixed up.
struct FolderChange: Equatable {
    var folder: String
    /// Ids back on the top level, in the order they should appear.
    var released: [String]
    var dissolved: Bool
}

/// Folders over plain string ids (widget ids, launch item ids). An id is in at most one folder.
struct Folders: Codable, Equatable {
    static let prefix = "folder."
    var list: [Folder] = []

    static func isFolder(_ id: String) -> Bool { id.hasPrefix(prefix) }
    func folder(_ id: String) -> Folder? { list.first { $0.id == id } }
    func folder(containing member: String) -> Folder? { list.first { $0.members.contains(member) } }
    var isEmpty: Bool { list.isEmpty }

    /// Stacks `item` onto `target`, an id or a folder. Joins the folder `target` is in, or makes a new one.
    /// Returns the folder, whether it is new, and what happened to the folder `item` left (if any).
    @discardableResult
    mutating func stack(_ item: String, onto target: String, newID: String = Folders.prefix + UUID().uuidString, title: String = "Folder")
        -> (folder: String, created: Bool, left: FolderChange?)? {
        guard item != target, !Self.isFolder(item) else { return nil }
        let dest: String?
        if Self.isFolder(target) { guard folder(target) != nil else { return nil }; dest = target } else { dest = folder(containing: target)?.id }
        if let dest, folder(dest)?.members.contains(item) == true { return (dest, false, nil) }
        var left = remove(item)
        if var l = left { l.released.removeAll { $0 == item }; left = l }
        if let dest, let i = list.firstIndex(where: { $0.id == dest }) {
            list[i].members.append(item)
            return (dest, false, left)
        }
        list.append(Folder(id: newID, title: title, members: [target, item]))
        return (newID, true, left)
    }

    /// Takes `member` out. A folder left with fewer than two members dissolves.
    @discardableResult
    mutating func remove(_ member: String) -> FolderChange? {
        guard let i = list.firstIndex(where: { $0.members.contains(member) }) else { return nil }
        list[i].members.removeAll { $0 == member }
        if list[i].members.count < 2 {
            let f = list.remove(at: i)
            return FolderChange(folder: f.id, released: f.members + [member], dissolved: true)
        }
        return FolderChange(folder: list[i].id, released: [member], dissolved: false)
    }

    @discardableResult
    mutating func dissolve(_ id: String) -> FolderChange? {
        guard let i = list.firstIndex(where: { $0.id == id }) else { return nil }
        return FolderChange(folder: id, released: list.remove(at: i).members, dissolved: true)
    }

    mutating func rename(_ id: String, _ title: String) {
        guard let i = list.firstIndex(where: { $0.id == id }) else { return }
        list[i].title = title
    }

    /// Members that are available right now, in folder order.
    func members(_ id: String, available: [String]) -> [String] {
        let set = Set(available)
        return folder(id)?.members.filter(set.contains) ?? []
    }

    /// Top-level ids in natural order: loose ids, and each folder where its first available member is.
    /// A folder with fewer than two available members shows that member on its own.
    func entries(_ available: [String]) -> [String] {
        var out: [String] = [], emitted = Set<String>()
        for id in available {
            if let f = folder(containing: id), members(f.id, available: available).count >= 2 {
                if emitted.insert(f.id).inserted { out.append(f.id) }
            } else {
                out.append(id)
            }
        }
        return out
    }
}

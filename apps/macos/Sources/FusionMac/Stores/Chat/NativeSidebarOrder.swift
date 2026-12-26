import Foundation
import FusionCore
import Observation

/// The sidebar's own order. Chats and Projects stay where they are until the
/// user moves them; anything the order has not seen yet starts at the top.
struct NativeSidebarOrder: Codable, Equatable, Sendable {
    /// Ids of deleted chats stay, so a chat restored from Trash returns to its
    /// place. They are dropped only once this many have piled up.
    static let maximumMissingChats = 1_000

    var projects: [String] = []
    var chats: [UUID] = []
    /// Every Project in Fusion, with or without chats, until the user removes it.
    var known: [String: NativeChatProjectReference] = [:]
    /// Chats archived by a removal that has not finished, by Project key. The Project is still in Fusion.
    var removing: [String: [UUID]] = [:]
    /// Chats archived by removing their Project, by Project key.
    var removed: [String: [UUID]] = [:]

    init(projects: [String] = [], chats: [UUID] = []) { self.projects = projects; self.chats = chats }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        projects = try values.decodeIfPresent([String].self, forKey: .projects) ?? []
        chats = try values.decodeIfPresent([UUID].self, forKey: .chats) ?? []
        known = try values.decodeIfPresent([String: NativeChatProjectReference].self, forKey: .known) ?? [:]
        removing = try values.decodeIfPresent([String: [UUID]].self, forKey: .removing) ?? [:]
        removed = try values.decodeIfPresent([String: [UUID]].self, forKey: .removed) ?? [:]
    }

    /// In the user's order.
    var listedProjects: [NativeChatProjectReference] { projects.compactMap { known[$0] } }

    /// `recent` is newest first, so a first run starts in the order the user last saw.
    mutating func admit(_ recent: [NativeChatThreadRecord]) {
        let knownChats = Set(chats)
        chats.insert(contentsOf: recent.lazy.map(\.id).filter { !knownChats.contains($0) }, at: 0)
        if chats.count > recent.count + Self.maximumMissingChats {
            let present = Set(recent.map(\.id))
            chats.removeAll { !present.contains($0) }
        }
        var placed = Set(projects), added: [String] = []
        for project in recent.lazy.compactMap(\.project) where removed[project.key] == nil {
            if known[project.key] == nil { known[project.key] = project }
            if placed.insert(project.key).inserted { added.append(project.key) }
        }
        projects.insert(contentsOf: added, at: 0)
    }

    /// The user opened this Project.
    mutating func admit(_ project: NativeChatProjectReference) {
        known[project.key] = project
        if !projects.contains(project.key) { projects.insert(project.key, at: 0) }
    }

    mutating func move(_ item: SidebarItem, to target: SidebarItem, after: Bool) {
        switch (item, target) {
        case let (.project(key), .project(other)): Self.move(key, to: other, after: after, in: &projects)
        case let (.chat(id), .chat(other)): Self.move(id, to: other, after: after, in: &chats)
        default: break
        }
    }

    private static func move<ID: Equatable>(_ id: ID, to target: ID, after: Bool, in list: inout [ID]) {
        guard id != target, list.contains(target), let from = list.firstIndex(of: id) else { return }
        list.remove(at: from)
        guard let place = list.firstIndex(of: target) else { return }
        list.insert(id, at: after ? place + 1 : place)
    }

    /// Written before the chat is archived, so a quit at that moment can still be undone.
    mutating func noteRemoving(_ chat: UUID, from projectKey: String) {
        if removing[projectKey]?.contains(chat) != true { removing[projectKey, default: []].append(chat) }
    }

    /// The last step of a removal. Until then the Project counts as being in Fusion.
    mutating func finishRemoval(projectKey: String) {
        projects.removeAll { $0 == projectKey }
        known[projectKey] = nil
        let earlier = removed[projectKey] ?? []
        removed[projectKey] = earlier + (removing.removeValue(forKey: projectKey) ?? []).filter { !earlier.contains($0) }
    }

    /// Everything a finished or unfinished removal archived.
    func chatsToBringBack(projectKey: String) -> [UUID]? {
        guard removed[projectKey] != nil || removing[projectKey] != nil else { return nil }
        return (removed[projectKey] ?? []) + (removing[projectKey] ?? [])
    }

    mutating func broughtBack(projectKey: String) { removed[projectKey] = nil; removing[projectKey] = nil }

    func sorted(_ threads: [NativeChatThreadRecord]) -> [NativeChatThreadRecord] {
        Self.sorted(threads, by: chats, id: \.id)
    }

    /// Unknown items keep their given order and come first.
    static func sorted<Item, ID: Hashable>(_ items: [Item], by order: [ID], id: (Item) -> ID) -> [Item] {
        let places = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return items.enumerated().sorted {
            let left = places[id($0.element)] ?? -1, right = places[id($1.element)] ?? -1
            return left == right ? $0.offset < $1.offset : left < right
        }.map(\.element)
    }
}

/// Keeps the order in its own small file. The chat library never sees it, so
/// older Fusion builds open the same chats unchanged.
@Observable @MainActor
final class NativeSidebarOrderStore {
    private(set) var order: NativeSidebarOrder
    @ObservationIgnored private var fileURL: URL?
    @ObservationIgnored private var changingProjects: Set<String> = []

    /// Without a file the order lasts as long as the store.
    init(fileURL: URL? = nil) {
        self.fileURL = fileURL
        order = .init()
        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do { order = try JSONDecoder().decode(NativeSidebarOrder.self, from: Data(contentsOf: fileURL)) }
        catch {
            // The order is rebuilt from the chats. The file also says which chats a removal
            // archived, so keep it. If it cannot be moved, do not write over it.
            let copy = fileURL.deletingLastPathComponent()
                .appendingPathComponent("order-unreadable-\(UUID().uuidString).json")
            do { try FileManager.default.moveItem(at: fileURL, to: copy) } catch { self.fileURL = nil }
        }
    }

    /// One removal or return at a time for each Project.
    func beginRemoval(_ projectKey: String) -> Bool { changingProjects.insert(projectKey).inserted }
    func endRemoval(_ projectKey: String) { changingProjects.remove(projectKey) }

    func update(_ change: (inout NativeSidebarOrder) -> Void) {
        var next = order
        change(&next)
        guard next != order else { return }
        order = next
        guard let fileURL, let data = try? JSONEncoder().encode(next) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? data.write(to: fileURL, options: .atomic)
    }
}

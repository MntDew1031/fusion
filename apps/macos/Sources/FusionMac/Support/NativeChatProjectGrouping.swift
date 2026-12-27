import CryptoKit
import Foundation
import FusionCore

extension NativeChatProjectReference {
    static func forFolder(_ url: URL, displayName: String) -> Self? {
        // Metadata only. Live tools still require an independently verified grant.
        let key = SHA256.hash(data: Data(url.standardizedFileURL.path.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return try? Self(key: key, displayName: displayName)
    }
}

struct NativeChatProjectGroup: Identifiable {
    let project: NativeChatProjectReference
    let threads: [NativeChatThreadRecord]
    var id: String { project.key }

    /// Selecting a project never moves it. `known` Projects have a row even when
    /// none of their chats are listed. A search shows only Projects with matches.
    static func groups(threads: [NativeChatThreadRecord], selected: NativeChatProjectReference?,
                       order: [String] = [], known: [NativeChatProjectReference] = [], isSearch: Bool = false) -> [Self] {
        var projects: [NativeChatProjectReference] = []
        var chats: [String: [NativeChatThreadRecord]] = [:]
        for thread in threads {
            guard let project = thread.project else { continue }
            if chats[project.key] == nil { projects.append(project) }
            chats[project.key, default: []].append(thread)
        }
        if let selected {
            if let index = projects.firstIndex(where: { $0.key == selected.key }) { projects[index] = selected }
            else if !isSearch { projects.insert(selected, at: 0) }
        }
        if !isSearch {
            let listed = Set(projects.map(\.key))
            projects += known.filter { !listed.contains($0.key) }
        }
        return NativeSidebarOrder.sorted(projects, by: order, id: \.key)
            .map { Self(project: $0, threads: chats[$0.key] ?? []) }
    }
}

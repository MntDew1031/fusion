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

    static func groups(threads: [NativeChatThreadRecord], selected: NativeChatProjectReference?) -> [Self] {
        var order: [String] = []
        var references: [String: NativeChatProjectReference] = [:]
        if let selected { order.append(selected.key); references[selected.key] = selected }
        for thread in threads {
            guard let project = thread.project else { continue }
            if references[project.key] == nil { order.append(project.key); references[project.key] = project }
        }
        return order.compactMap { key in
            references[key].map { Self(project: $0, threads: threads.filter { $0.project?.key == key }) }
        }
    }
}

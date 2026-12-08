import Foundation

/// Materialize only the verified hosted side of a reviewed conflict through the
/// existing create-only vault import transaction. The local original is untouched.
enum NativeVaultSyncConflictCopies {
    static func preview(for decision: NativeVaultSyncMigrationPreview, reviewID: UUID,
                        in vault: NativeMemoryVault) async throws -> NativeMemoryVault.ImportPreview {
        typealias Format = NativeMemoryVaultPortability
        let historyFolder = "shared/Hosted conflicts"
        let reviewFolder = historyFolder + "/" + reviewID.uuidString.lowercased()
        let documents: [Format.Document] = try decision.items.enumerated().compactMap { index, item in
            guard item.status == .conflict, let text = item.currentContent else { return nil }
            try Format.validatePath(item.targetPath, folder: false)
            let bytes = text.utf8.count
            let hash = Format.digest(text)
            guard bytes <= 100_000, item.currentRevision == hash else { throw NativeVaultSyncError.invalidResponse }
            let filename = (item.targetPath as NSString).lastPathComponent
            let stem = (filename as NSString).deletingPathExtension
            let ext = (filename as NSString).pathExtension
            // Keep a readable source stem while bounding the new portable path.
            let shortStem = String(stem.unicodeScalars.prefix(28))
            let path = reviewFolder + "/\(index + 1) \(shortStem) hosted conflict.\(ext)"
            try Format.validatePath(path, folder: false)
            return .init(path: path, size: bytes, updatedAt: 0, hash: hash, content: text)
        }
        let directories = documents.isEmpty ? [] : [historyFolder, reviewFolder]
        let archive = Format.Archive(kind: "fusion.memory-vault", version: 1,
            exportedAt: ISO8601DateFormatter().string(from: Date()), directories: directories,
            documents: documents, workspaceConfigs: [], history: nil,
            stats: .init(directories: directories.count, documents: documents.count, revisions: 0,
                         bytes: documents.reduce(0) { $0 + $1.size }))
        return try await vault.previewArchive(archive, mappings: [], includeHistory: false)
    }
}

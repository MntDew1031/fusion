import Foundation
import FusionCore

/// The existing per-profile picker record remains the only root authority.
@MainActor final class NativeMemoryVaultAccess {
    static let shared = NativeMemoryVaultAccess(bookmarks: .shared)
    let bookmarks: NativeMemoryGalaxyBookmarks
    private let importWitnessDirectory: URL

    init(bookmarks: NativeMemoryGalaxyBookmarks,
         importWitnessDirectory: URL = NativeMemoryVaultImportTransaction.defaultWitnessDirectory) {
        self.bookmarks = bookmarks
        self.importWitnessDirectory = importWitnessDirectory
    }

    func grant(_ profile: LocalProfileID) -> NativeMemoryGalaxyBookmarks.Record? {
        bookmarks.load(profile)
        guard let record = bookmarks.record(profile), record.version == 2 else { return nil }
        return record
    }

    func verifyPastedCitations(_ text: String, profile: LocalProfileID) async -> NativeMemoryCitationReceipt? {
        let paths = NativeMemoryCitationReceipt.userCitationPaths(in: text)
        guard !paths.isEmpty, let record = grant(profile),
              let opened = try? await vault(profile, matching: record) else { return nil }
        var verified: [String] = []
        for path in paths {
            if Task.isCancelled { return nil }
            if (try? await opened.containsCitationDocument(path)) == true { verified.append(path) }
        }
        guard !Task.isCancelled, (try? bookmarks.requireCurrent(record, profile: profile)) != nil else { return nil }
        return NativeMemoryCitationReceipt.capture(vaultID: record.id, paths: verified, text: text)
    }

    func available(_ profile: LocalProfileID) -> Bool { bookmarks.record(profile)?.version == 2 }

    func choose(_ url: URL, profile: LocalProfileID, intent: UUID? = nil) async throws {
        let intent = intent ?? bookmarks.beginIntent(profile)
        guard bookmarks.isCurrentIntent(intent, profile: profile) else { throw CancellationError() }
        let lease = NativeMemoryVault.Lease()
        let opened = try await Task.detached(priority: .utility) { [importWitnessDirectory] in
            try NativeMemoryVault(url: url, lease: lease, importWitnessDirectory: importWitnessDirectory)
        }.value
        try Task.checkCancellation()
        let record = try await bookmarks.rememberPickedFolder(url, profile: profile, intent: intent)
        try bookmarks.requireCurrent(record, profile: profile)
        if let current = bookmarks.writableVaults[profile], current.id == record.id {
            lease.revoke()
            return
        }
        bookmarks.writableVaults[profile] = (record.id, opened, lease)
    }

    func vault(_ profile: LocalProfileID) async throws -> NativeMemoryVault {
        guard let record = grant(profile) else { throw NativeMemoryVault.Failure.unavailable }
        return try await vault(profile, matching: record)
    }

    func vault(_ profile: LocalProfileID, matching record: NativeMemoryGalaxyBookmarks.Record) async throws -> NativeMemoryVault {
        guard record.version == 2 else { throw NativeMemoryVault.Failure.unavailable }
        try bookmarks.requireCurrent(record, profile: profile)
        if let current = bookmarks.writableVaults[profile], current.id == record.id { return current.vault }
        let url = try await bookmarks.restoreURL(record, profile: profile)
        let lease = NativeMemoryVault.Lease()
        let opened = try await Task.detached(priority: .utility) { [importWitnessDirectory] in
            try NativeMemoryVault(url: url, lease: lease, importWitnessDirectory: importWitnessDirectory)
        }.value
        try bookmarks.requireCurrent(record, profile: profile)
        try Task.checkCancellation()
        if let current = bookmarks.writableVaults[profile], current.id == record.id { return current.vault }
        bookmarks.writableVaults[profile] = (record.id, opened, lease)
        return opened
    }
}

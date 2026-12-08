import Foundation
import FusionCore

/// An observed menu snapshot, never an independent vault grant.
@MainActor struct NativeChatMemoryDestinationOptions {
    let threadID: UUID
    let selectionGeneration: UInt64
    let grant: NativeMemoryGalaxyBookmarks.Record
    let workspaceKey: String
    let folders: [String]

    static func capture(chat: NativeChatPaneStore, owner: LocalProfileID) async throws -> Self {
        let access = chat.composerMemoryVaultAccess
        guard chat.memoryToolsEnabled, let threadID = chat.selectedThreadID,
              let grant = access.grant(owner) else { throw NativeMemoryVault.Failure.unavailable }
        let generation = chat.selectionGeneration
        let workspaceKey = chat.memoryWorkspace(vaultID: grant.id) ?? ""
        let vault = try await access.vault(owner, matching: grant)
        let entries = try await vault.entries()
        let value = Self(threadID: threadID, selectionGeneration: generation, grant: grant,
            workspaceKey: workspaceKey,
            folders: entries.filter { $0.isFolder && eligible($0.path, workspaceKey: workspaceKey) }
                .map(\.path).sorted())
        try value.requireCurrent(chat: chat, owner: owner)
        return value
    }

    func requireCurrent(chat: NativeChatPaneStore, owner: LocalProfileID) throws {
        guard !Task.isCancelled, chat.memoryToolsEnabled, !chat.isRunning,
              chat.selectedThreadID == threadID, chat.selectionGeneration == selectionGeneration,
              (chat.memoryWorkspace(vaultID: grant.id) ?? "") == workspaceKey else {
            throw NativeMemoryVault.Failure.unavailable
        }
        try chat.composerMemoryVaultAccess.bookmarks.requireCurrent(grant, profile: owner)
    }

    func select(_ path: String?, chat: NativeChatPaneStore, owner: LocalProfileID,
                isCurrent: @MainActor () -> Bool = { true }) async throws {
        guard isCurrent() else { throw NativeMemoryVault.Failure.unavailable }
        try requireCurrent(chat: chat, owner: owner)
        let vault = try await chat.composerMemoryVaultAccess.vault(owner, matching: grant)
        let entries = try await vault.entries()
        if let path, path != "shared", path != "handoffs" {
            guard folders.contains(path), Self.eligible(path, workspaceKey: workspaceKey),
                  entries.contains(where: { $0.isFolder && $0.path == path }) else {
                throw NativeMemoryVault.Failure.unavailable
            }
        }
        try requireCurrent(chat: chat, owner: owner)
        guard isCurrent() else { throw NativeMemoryVault.Failure.unavailable }
        chat.setMemoryDestination(path, vaultID: grant.id, workspaceKey: workspaceKey)
    }

    private static func eligible(_ path: String, workspaceKey: String) -> Bool {
        if path == "shared" || path == "handoffs" || path.hasPrefix("shared/") || path.hasPrefix("handoffs/") { return true }
        let scope = "workspaces/" + workspaceKey
        return !workspaceKey.isEmpty && (path == scope || path.hasPrefix(scope + "/"))
    }
}

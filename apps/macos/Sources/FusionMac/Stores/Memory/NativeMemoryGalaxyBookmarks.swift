import Foundation
import FusionCore
import Observation

/// A profile's picker bookmark is shared by the editor and the read-only Galaxy viewer.
@MainActor @Observable final class NativeMemoryGalaxyBookmarks {
    static let shared = NativeMemoryGalaxyBookmarks()
    struct Record: Codable, Equatable, Sendable {
        let version: Int
        let profileID: LocalProfileID
        let id: UUID
        let bookmark: Data
        let path: String
        var name: String { URL(fileURLWithPath: path).lastPathComponent }
    }
    struct HostedUndo: Codable, Equatable, Sendable {
        let selected: UUID
        let previous: Record
        let backup: Record
        let fingerprint: String
        let binding: NativeVaultSyncJournal.Binding
    }

    private var pausedMoveSelections: [LocalProfileID: UUID] = [:]
    private var availableMoveUndo: [LocalProfileID: HostedUndo] = [:]
    private let defaults: UserDefaults
    private let scope: any SecurityScopedBookmarking
    private var records: [LocalProfileID: Record] = [:]
    @ObservationIgnored var writableVaults: [LocalProfileID: (id: UUID, vault: NativeMemoryVault, lease: NativeMemoryVault.Lease)] = [:]
    private var unavailable = Set<LocalProfileID>()
    private var loaded = Set<LocalProfileID>()
    @ObservationIgnored private var owners: [UUID: Owner] = [:]
    @ObservationIgnored private var intents: [LocalProfileID: UUID] = [:]
    private(set) var revisions: [LocalProfileID: UInt64] = [:]
    private(set) var contentRevisions: [LocalProfileID: UInt64] = [:]

    init(defaults: UserDefaults = .standard, scope: any SecurityScopedBookmarking = SecurityScopedBookmarks()) {
        self.defaults = defaults; self.scope = scope
    }
    static func key(_ profile: LocalProfileID) -> String { "nativeMemoryGalaxy.readOnlyVault.v1.\(profile.rawValue.uuidString.lowercased())" }
    func load(_ profile: LocalProfileID) {
        guard !loaded.contains(profile) else { return }
        loaded.insert(profile)
        guard defaults.object(forKey: Self.key(profile)) != nil else { return }
        guard let bytes = defaults.data(forKey: Self.key(profile)), bytes.count <= 2_097_152,
              (try? StrictLocalJSONDocument.validate(bytes)) != nil,
              let raw = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              Set(raw.keys) == Set(["version", "profileID", "id", "bookmark", "path"]),
              let record = try? JSONDecoder().decode(Record.self, from: bytes),
              (record.version == 1 || record.version == 2), record.profileID == profile,
              !record.bookmark.isEmpty, record.bookmark.count <= ProjectLimits.maximumBookmarkBytes,
              record.path.hasPrefix("/"), record.path.utf8.count <= 4_096,
              record.path.unicodeScalars.allSatisfy({ $0.value >= 32 && !(127...159).contains($0.value) && $0.properties.generalCategory != .format }),
              Data(URL(fileURLWithPath: record.path).standardizedFileURL.path.utf8) == Data(record.path.utf8) else {
            unavailable.insert(profile); return
        }
        records[profile] = record
        if defaults.string(forKey: localMovePauseKey(profile)) == record.id.uuidString {
            pausedMoveSelections[profile] = record.id
        }
        if let data = defaults.data(forKey: hostedUndoKey(profile)), data.count <= 6_500_000,
           let undo = try? JSONDecoder().decode(HostedUndo.self, from: data),
           undo.selected == record.id, undo.previous.profileID == profile, undo.backup.profileID == profile,
           undo.previous.version == 2, undo.backup.version == 2,
           undo.binding.vaultID == undo.previous.id.uuidString.lowercased(),
           NativeVaultSyncFeed.validRevision(undo.fingerprint) {
            availableMoveUndo[profile] = undo
        }
    }
    func record(_ profile: LocalProfileID) -> Record? { records[profile] }
    func name(_ profile: LocalProfileID) -> String? { records[profile]?.name }
    func isUnavailable(_ profile: LocalProfileID) -> Bool { unavailable.contains(profile) }
    func hasSavedVault(_ profile: LocalProfileID) -> Bool { records[profile] != nil || unavailable.contains(profile) }
    private final class Owner {
        weak var lifetime: AnyObject?
        let profile: LocalProfileID
        let invalidate: @MainActor () -> Void
        init(_ lifetime: AnyObject, profile: LocalProfileID, invalidate: @escaping @MainActor () -> Void) {
            self.lifetime = lifetime; self.profile = profile; self.invalidate = invalidate
        }
    }
    func observe(_ record: Record, owner: AnyObject, invalidate: @escaping @MainActor () -> Void) throws -> UUID {
        try requireCurrent(record, profile: record.profileID)
        owners = owners.filter { $0.value.lifetime != nil }
        let id = UUID(); owners[id] = Owner(owner, profile: record.profileID, invalidate: invalidate)
        return id
    }
    func removeObserver(_ id: UUID) { owners[id] = nil }
    private func invalidateOwners(_ profile: LocalProfileID) {
        writableVaults.removeValue(forKey: profile)?.lease.revoke()
        let matching = owners.filter { $0.value.profile == profile }
        for (id, _) in matching { owners[id] = nil }
        for (_, owner) in matching where owner.lifetime != nil { owner.invalidate() }
    }

    func beginIntent(_ profile: LocalProfileID) -> UUID {
        let id = UUID(); intents[profile] = id; return id
    }
    func invalidateIntent(_ id: UUID, profile: LocalProfileID) {
        if intents[profile] == id { intents[profile] = UUID() }
    }
    func isCurrentIntent(_ id: UUID, profile: LocalProfileID) -> Bool { intents[profile] == id }
    func requireCurrent(_ record: Record, profile: LocalProfileID) throws {
        guard record.profileID == profile, records[profile]?.id == record.id else { throw NativeMemoryGalaxyError.cancelled }
    }
    func noteDidChange(in record: Record) {
        guard (try? requireCurrent(record, profile: record.profileID)) != nil else { return }
        contentRevisions[record.profileID, default: 0] &+= 1
    }

    /// Only an explicit folder-picker result may create or upgrade write authority.
    /// Keep a usable grant for the exact same folder so editor leases and citations survive.
    func rememberPickedFolder(_ url: URL, profile: LocalProfileID, intent: UUID) async throws -> Record {
        guard isCurrentIntent(intent, profile: profile), url.isFileURL,
              url.host == nil || url.host == "", url.query == nil, url.fragment == nil else {
            throw NativeMemoryGalaxyError.cancelled
        }
        load(profile)
        if let current = records[profile], current.version == 2,
           Data(current.path.utf8) == Data(url.standardizedFileURL.path.utf8),
           (try? await restoreURL(current, profile: profile)) != nil {
            guard isCurrentIntent(intent, profile: profile), !Task.isCancelled else {
                throw NativeMemoryGalaxyError.cancelled
            }
            try requireCurrent(current, profile: profile)
            return current
        }
        // Pass the selection itself, never its parent, a common ancestor, or a resolved alias.
        return try await remember(url, profile: profile, intent: intent, writable: true)
    }

    /// A picker hint is not a grant and never upgrades a legacy read-only bookmark.
    func pickerDirectory(_ profile: LocalProfileID) -> URL? {
        records[profile].map { URL(fileURLWithPath: $0.path, isDirectory: true) }
    }

    func remember(_ url: URL, profile: LocalProfileID, intent: UUID, writable: Bool = false) async throws -> Record {
        guard isCurrentIntent(intent, profile: profile), url.isFileURL, url.host == nil || url.host == "",
              url.query == nil, url.fragment == nil, url.path.utf8.count <= 4_096 else { throw NativeMemoryGalaxyError.cancelled }
        let scope = scope
        let data = try await Task.detached(priority: .utility) { try writable ? scope.createReadWrite(url) : scope.createReadOnly(url) }.value
        guard isCurrentIntent(intent, profile: profile), !Task.isCancelled,
              !data.isEmpty, data.count <= ProjectLimits.maximumBookmarkBytes else { throw NativeMemoryGalaxyError.cancelled }
        let record = Record(version: writable ? 2 : 1, profileID: profile, id: UUID(), bookmark: data, path: url.standardizedFileURL.path)
        let bytes = try JSONEncoder().encode(record)
        guard bytes.count <= 2_097_152 else { throw NativeMemoryGalaxyError.tooLarge }
        invalidateOwners(profile)
        clearHostedUndo(profile)
        defaults.set(bytes, forKey: Self.key(profile))
        records[profile] = record; unavailable.remove(profile); loaded.insert(profile)
        revisions[profile, default: 0] &+= 1
        return record
    }
    func restoreURL(_ record: Record, profile: LocalProfileID) async throws -> URL {
        try requireCurrent(record, profile: profile)
        let scope = scope
        let resolved = try await Task.detached(priority: .utility) { try scope.resolve(record.bookmark) }.value
        try requireCurrent(record, profile: profile)
        guard !Task.isCancelled, !resolved.isStale,
              Data(resolved.url.standardizedFileURL.path.utf8) == Data(record.path.utf8) else {
            throw NativeMemoryGalaxyError.savedVaultUnavailable
        }
        return resolved.url
    }
    private func hostedUndoKey(_ profile: LocalProfileID) -> String { Self.key(profile) + ".hostedUndo" }

    private func localMovePauseKey(_ profile: LocalProfileID) -> String { Self.key(profile) + ".localMovePause" }

    func isLocalMovePaused(_ profile: LocalProfileID) -> Bool {
        guard let selected = records[profile]?.id else { return false }
        return pausedMoveSelections[profile] == selected
    }

    func resumeAfterLocalMove(_ current: Record) throws {
        try requireCurrent(current, profile: current.profileID)
        let profile = current.profileID
        guard isLocalMovePaused(profile) else { return }
        defaults.removeObject(forKey: localMovePauseKey(profile))
        guard defaults.synchronize() else {
            defaults.set(current.id.uuidString, forKey: localMovePauseKey(profile))
            throw NativeMemoryVault.Failure.uncertain
        }
        pausedMoveSelections[profile] = nil
    }

    func hostedUndo(_ profile: LocalProfileID) -> HostedUndo? { availableMoveUndo[profile] }

    private func clearHostedUndo(_ profile: LocalProfileID) {
        availableMoveUndo[profile] = nil
        defaults.removeObject(forKey: hostedUndoKey(profile))
    }

    func prepareHostedSelection(_ url: URL, replacing current: Record) async throws -> Record {
        try requireCurrent(current, profile: current.profileID)
        guard url.isFileURL, url.path.hasPrefix("/"), url.path.utf8.count <= 4_096,
              url.host == nil || url.host == "" else { throw NativeMemoryGalaxyError.cancelled }
        let scope = scope
        let bytes = try await Task.detached(priority: .utility) { try scope.createReadWrite(url) }.value
        try Task.checkCancellation()
        try requireCurrent(current, profile: current.profileID)
        guard !bytes.isEmpty, bytes.count <= ProjectLimits.maximumBookmarkBytes else { throw NativeMemoryGalaxyError.savedVaultUnavailable }
        return Record(version: 2, profileID: current.profileID, id: UUID(), bookmark: bytes, path: url.standardizedFileURL.path)
    }

    func resolveHostedUndoVaults(_ undo: HostedUndo, current: Record) async throws -> (previous: URL, backup: URL) {
        try requireCurrent(current, profile: current.profileID)
        guard undo.selected == current.id, hostedUndo(current.profileID) == undo else { throw NativeMemoryGalaxyError.cancelled }
        let scope = scope
        func resolve(_ record: Record) async throws -> URL {
            guard !record.bookmark.isEmpty, record.bookmark.count <= ProjectLimits.maximumBookmarkBytes,
                  record.path.hasPrefix("/"), record.path.utf8.count <= 4_096 else {
                throw NativeMemoryGalaxyError.savedVaultUnavailable
            }
            let resolution = try await Task.detached(priority: .utility) { try scope.resolve(record.bookmark) }.value
            guard !resolution.isStale, resolution.url.isFileURL,
                  Data(resolution.url.standardizedFileURL.path.utf8) == Data(record.path.utf8) else {
                throw NativeMemoryGalaxyError.savedVaultUnavailable
            }
            return resolution.url
        }
        let previous = try await resolve(undo.previous)
        let backup = try await resolve(undo.backup)
        try Task.checkCancellation()
        try requireCurrent(current, profile: current.profileID)
        return (previous, backup)
    }

    func publishHostedMove(from current: Record, to next: Record, undo: HostedUndo) throws {
        let profile = current.profileID
        try requireCurrent(current, profile: profile)
        guard next.profileID == profile, undo.previous == current, undo.backup.profileID == profile,
              undo.selected == next.id else { throw NativeMemoryGalaxyError.cancelled }
        let bytes = try JSONEncoder().encode(next)
        let undoBytes = try JSONEncoder().encode(undo)
        guard bytes.count <= 2_097_152, undoBytes.count <= 6_500_000 else { throw NativeMemoryGalaxyError.tooLarge }
        let oldUndo = defaults.data(forKey: hostedUndoKey(profile))
        defaults.set(undoBytes, forKey: hostedUndoKey(profile))
        guard defaults.synchronize() else {
            defaults.set(oldUndo, forKey: hostedUndoKey(profile))
            throw NativeMemoryVault.Failure.uncertain
        }
        defaults.set(bytes, forKey: Self.key(profile))
        guard defaults.synchronize() else {
            defaults.set(try JSONEncoder().encode(current), forKey: Self.key(profile))
            defaults.set(oldUndo, forKey: hostedUndoKey(profile))
            throw NativeMemoryVault.Failure.uncertain
        }
        availableMoveUndo[profile] = undo
        replaceSelection(next)
    }

    func publishHostedUndo(_ undo: HostedUndo, current: Record) throws {
        let profile = current.profileID
        try requireCurrent(current, profile: profile)
        guard hostedUndo(profile) == undo, undo.selected == current.id else { throw NativeMemoryGalaxyError.cancelled }
        defaults.set(undo.previous.id.uuidString, forKey: localMovePauseKey(profile))
        guard defaults.synchronize() else { throw NativeMemoryVault.Failure.uncertain }
        pausedMoveSelections[profile] = undo.previous.id
        defaults.set(try JSONEncoder().encode(undo.previous), forKey: Self.key(profile))
        guard defaults.synchronize() else {
            defaults.set(try JSONEncoder().encode(current), forKey: Self.key(profile))
            throw NativeMemoryVault.Failure.uncertain
        }
        clearHostedUndo(profile)
        replaceSelection(undo.previous)
    }

    func forgetRemovedHostedBackup(_ undo: HostedUndo) {
        let profile = undo.previous.profileID
        guard hostedUndo(profile) == undo else { return }
        clearHostedUndo(profile)
    }

    private func replaceSelection(_ record: Record) {
        let profile = record.profileID
        _ = beginIntent(profile)
        invalidateOwners(profile)
        records[profile] = record
        unavailable.remove(profile)
        revisions[profile, default: 0] &+= 1
    }

    func forget(_ profile: LocalProfileID) {
        _ = beginIntent(profile)
        invalidateOwners(profile)
        defaults.removeObject(forKey: Self.key(profile))
        clearHostedUndo(profile)
        records[profile] = nil; unavailable.remove(profile); loaded.insert(profile)
        revisions[profile, default: 0] &+= 1
    }
}

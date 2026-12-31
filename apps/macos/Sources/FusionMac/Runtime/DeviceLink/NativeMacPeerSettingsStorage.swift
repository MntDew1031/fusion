#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import Darwin
import Foundation
import FusionCore

/// Opened only by the explicit Linked Macs settings action. This namespace is
/// independent of phone pairing, QA profiles and ordinary profile backups.
@MainActor
struct NativeMacPeerSettingsStorage {
    let pair: NativeMacPeerFirstPair
    let preferences: any NativeDeviceLinkSecretStorage
    let applicationStorage: (@MainActor (String) -> any NativeDeviceLinkSecretStorage)?

    init(pair: NativeMacPeerFirstPair, preferences: any NativeDeviceLinkSecretStorage,
         applicationStorage: (@MainActor (String) -> any NativeDeviceLinkSecretStorage)? = nil) {
        self.pair = pair
        self.preferences = preferences
        self.applicationStorage = applicationStorage
    }

    static let keychainService = "com.obsidian-raven.fusion.mac.linked-macs"
    private static let directoryName = "com.obsidian-raven.fusion.mac.linked-macs.noindex"

    static func enabledPreference(profile: LocalProfileID) -> any NativeDeviceLinkSecretStorage {
        KeychainNativeDeviceLinkSecretStorage(serviceName: keychainService,
            accountName: "enabled." + profile.rawValue.uuidString.lowercased())
    }

    static func production(profile: LocalProfileID, account: NativeAccountKey?) throws -> Self {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw NativeDeviceLinkStorageError.unavailable
        }
        let root = support.appendingPathComponent(directoryName, isDirectory: true)
        let protectedItem: (String) -> any NativeDeviceLinkSecretStorage = { name in
            KeychainNativeDeviceLinkSecretStorage(serviceName: keychainService, accountName: name)
        }
        if let account {
            let previous = try scopeIdentifier(profile: profile, account: account)
            if try protectedItem(previous + ".installation").load() != nil {
                let legacy = try open(profile: profile, account: account, root: root, protectedItem: protectedItem)
                if legacy.pair.isPaired { return legacy }
            }
        }
        // New pairs use the local profile namespace so their Direct carrier
        // can reopen before an account is connected.
        return try open(profile: profile, account: nil, root: root, protectedItem: protectedItem)
    }

    /// Synthetic callers supply physical disposable directories and protected
    /// items implementing exact atomic replacement. There is no file fallback.
    static func open(profile: LocalProfileID, account: NativeAccountKey?, root: URL,
                     protectedItem: @escaping (String) -> any NativeDeviceLinkSecretStorage) throws -> Self {
        let stores = try scopedStores(profile: profile, account: account, root: root, protectedItem: protectedItem)
        let recovery = NativeMacPeerRecoveryStore(installation: stores.installation,
            profile: stores.profile, witness: stores.witness)
        let pair = NativeMacPeerFirstPair(recovery: recovery)
        try pair.readSavedPair()
        let scope = try scopeIdentifier(profile: profile, account: account)
        return Self(pair: pair, preferences: stores.preferences, applicationStorage: { linkID in
            protectedItem(scope + ".application." + stores.installation.uuidString.lowercased() + "." + linkID)
        })
    }

    static func scopeIdentifier(profile: LocalProfileID, account: NativeAccountKey?) throws -> String {
        var components = ["FusionMacLinkedMacsScope-v1", profile.rawValue.uuidString.lowercased()]
        if let account {
            guard !account.ownerId.isEmpty, account.ownerId.utf8.count <= 256,
                  !account.ownerId.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw NativeDeviceLinkStorageError.invalidRecord
            }
            components += ["account", account.issuer.rawValue, account.ownerId]
        } else {
            components += ["local"]
        }
        return NativeDeviceLinkCrypto.hash(NativeDeviceLinkCrypto.framed(components.map { Data($0.utf8) }))
            .map { String(format: "%02x", $0) }.joined()
    }

    struct Stores {
        let installation: UUID
        let profile: any NativeDeviceLinkSecretStorage
        let witness: any NativeDeviceLinkSecretStorage
        let preferences: any NativeDeviceLinkSecretStorage
    }

    private struct DirectoryIdentity: Codable, Equatable {
        let device: UInt64
        let inode: UInt64

        init(_ descriptor: Int32) throws {
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else {
                throw NativeDeviceLinkStorageError.invalidRecord
            }
            device = UInt64(bitPattern: Int64(info.st_dev))
            inode = UInt64(info.st_ino)
        }
    }

    private struct Installation: Codable {
        let version: Int
        let id: UUID
        let scope: String
        let profileDirectory: DirectoryIdentity
        let witnessDirectory: DirectoryIdentity
    }

    /// Two separate envelope directories and two independent protected anchors
    /// preserve the recovery store's profile/witness boundary. The installation
    /// item pins their physical identities and is never deleted by this factory.
    static func scopedStores(profile: LocalProfileID, account: NativeAccountKey?, root: URL,
                             protectedItem: (String) -> any NativeDeviceLinkSecretStorage) throws -> Stores {
        let scope = try scopeIdentifier(profile: profile, account: account)
        let directory = try NativeChatFolderIO.parent(root)
        defer { Darwin.close(directory) }
        _ = try DirectoryIdentity(directory)
        let lock = try NativeChatFolderIO.file(directory, "factory.lock", create: true)
        defer { Darwin.close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw NativeDeviceLinkStorageError.unavailable }
        defer { _ = flock(lock, LOCK_UN) }
        try NativeChatFolderIO.matches(lock, directory, "factory.lock")

        let profiles = try NativeChatFolderIO.directory(directory, "pairs", create: true)
        defer { Darwin.close(profiles) }
        let witnesses = try NativeChatFolderIO.directory(directory, "installations", create: true)
        defer { Darwin.close(witnesses) }
        let profileDirectory = try NativeChatFolderIO.directory(profiles, scope, create: true)
        defer { Darwin.close(profileDirectory) }
        let witnessDirectory = try NativeChatFolderIO.directory(witnesses, scope, create: true)
        defer { Darwin.close(witnessDirectory) }
        let profileIdentity = try DirectoryIdentity(profileDirectory)
        let witnessIdentity = try DirectoryIdentity(witnessDirectory)
        let installationItem = protectedItem(scope + ".installation")
        let profileAnchor = protectedItem(scope + ".pair-anchor")
        let witnessAnchor = protectedItem(scope + ".witness-anchor")
        let preferences = protectedItem(scope + ".preferences")
        let installation: Installation
        if let bytes = try installationItem.load() {
            guard bytes.count <= 4_096,
                  let saved = try? JSONDecoder().decode(Installation.self, from: bytes),
                  saved.version == 1, saved.scope == scope,
                  saved.profileDirectory == profileIdentity, saved.witnessDirectory == witnessIdentity else {
                throw NativeDeviceLinkStorageError.invalidRecord
            }
            installation = saved
        } else {
            // Missing installation authority cannot adopt copied envelopes,
            // protected tombstones, preferences or an interrupted old store.
            guard try NativeChatFolderIO.names(profileDirectory).isEmpty,
                  try NativeChatFolderIO.names(witnessDirectory).isEmpty,
                  try profileAnchor.load() == nil, try witnessAnchor.load() == nil,
                  try preferences.load() == nil else { throw NativeDeviceLinkStorageError.invalidRecord }
            installation = Installation(version: 1, id: UUID(), scope: scope,
                profileDirectory: profileIdentity, witnessDirectory: witnessIdentity)
            try installationItem.replace(JSONEncoder().encode(installation), expected: nil)
        }
        let profileStore = try NativeMacPeerProtectedWitness(
            directory: root.appendingPathComponent("pairs").appendingPathComponent(scope),
            installation: installation.id, keyStorage: profileAnchor)
        let witnessStore = try NativeMacPeerProtectedWitness(
            directory: root.appendingPathComponent("installations").appendingPathComponent(scope),
            installation: installation.id, keyStorage: witnessAnchor)
        _ = try profileStore.load()
        _ = try witnessStore.load()
        _ = try preferences.load()
        try NativeChatFolderIO.matches(profileDirectory, profiles, scope)
        try NativeChatFolderIO.matches(witnessDirectory, witnesses, scope)
        try NativeChatFolderIO.matches(profiles, directory, "pairs")
        try NativeChatFolderIO.matches(witnesses, directory, "installations")
        try NativeChatFolderIO.matches(lock, directory, "factory.lock")
        return Stores(installation: installation.id, profile: profileStore, witness: witnessStore, preferences: preferences)
    }
}
#endif

#if DEBUG && !FUSION_RELEASE_BUILD
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeMacPeerSettingsStorageTests: XCTestCase {
    func testProfileAndAccountScopesHaveIndependentNeutralHomesAndPreferences() throws {
        let root = try temporaryRoot()
        let bank = Items()
        let profile = LocalProfileID()
        let account = NativeAccountKey(issuer: try NativeIssuer("https://account.example.test"), ownerId: "private-owner")
        let otherServer = NativeAccountKey(issuer: try NativeIssuer("https://other.example.test"), ownerId: account.ownerId)
        let scopes: [(LocalProfileID, NativeAccountKey?)] = [(profile, nil), (profile, account),
            (profile, otherServer), (LocalProfileID(), account)]
        var identifiers = Set<String>()
        for (profile, account) in scopes {
            let id = try NativeMacPeerSettingsStorage.scopeIdentifier(profile: profile, account: account)
            XCTAssertEqual(id.count, 64)
            XCTAssertTrue(id.allSatisfy { $0.isHexDigit })
            identifiers.insert(id)
            let store = try NativeMacPeerSettingsStorage.open(profile: profile, account: account, root: root, protectedItem: bank.item)
            XCTAssertFalse(store.pair.isPaired)
            XCTAssertNil(try store.preferences.load())
            try store.preferences.replace(Data(id.utf8), expected: nil)
        }
        XCTAssertEqual(identifiers.count, scopes.count)
        for (profile, account) in scopes {
            let id = try NativeMacPeerSettingsStorage.scopeIdentifier(profile: profile, account: account)
            let reopened = try NativeMacPeerSettingsStorage.open(profile: profile, account: account, root: root, protectedItem: bank.item)
            XCTAssertEqual(try reopened.preferences.load(), Data(id.utf8))
        }
        XCTAssertTrue(bank.items.values.allSatisfy { $0.saveCalls == 0 }, "Production writes must use exact replacement")
    }

    func testProtectedPairReopensWithoutAnotherApprovalOrIdentityWrite() throws {
        let root = try temporaryRoot(), bank = Items(), profile = LocalProfileID()
        let stores = try NativeMacPeerSettingsStorage.scopedStores(profile: profile, account: nil, root: root, protectedItem: bank.item)
        let binding = try NativeMacPeerFirstPair.binding(for: UUID())
        let material = NativeDeviceLinkMaterial(origin: binding.issuer.rawValue, accountBinding: binding.accountBinding,
            linkId: String(repeating: "c", count: 32),
            localPublicKey: NativeDeviceLinkCrypto.base64url(Data(repeating: 1, count: 32)),
            peerPublicKey: NativeDeviceLinkCrypto.base64url(Data(repeating: 2, count: 32)),
            sendKey: Data(repeating: 3, count: 32), receiveKey: Data(repeating: 4, count: 32))
        let recovery = NativeMacPeerRecoveryStore(installation: stores.installation, profile: stores.profile, witness: stores.witness)
        try recovery.create(material: material, binding: binding, role: .host, allowHomeNetworkAfterComparison: true)
        let before = bank.snapshot()
        let saved = try stores.profile.load()
        let reopened = try NativeMacPeerSettingsStorage.open(profile: profile, account: nil, root: root, protectedItem: bank.item)
        XCTAssertTrue(reopened.pair.isPaired)
        XCTAssertTrue(reopened.pair.words.isEmpty)
        XCTAssertNil(reopened.pair.code)
        XCTAssertEqual(try stores.profile.load(), saved)
        XCTAssertEqual(bank.snapshot(), before)
    }

    func testCopiedDirectoriesAndMissingInstallationCannotAcquireFreshAuthority() throws {
        let root = try temporaryRoot(), bank = Items(), profile = LocalProfileID()
        let stores = try NativeMacPeerSettingsStorage.scopedStores(profile: profile, account: nil, root: root, protectedItem: bank.item)
        try stores.profile.replace(Data("retained pair".utf8), expected: nil)
        let copyParent = try temporaryRoot()
        let copy = copyParent.appendingPathComponent("copy")
        try FileManager.default.copyItem(at: root, to: copy)
        let before = bank.snapshot()
        XCTAssertThrowsError(try NativeMacPeerSettingsStorage.open(profile: profile, account: nil, root: copy, protectedItem: bank.item))
        XCTAssertEqual(bank.snapshot(), before)
        let identity = try NativeMacPeerSettingsStorage.scopeIdentifier(profile: profile, account: nil)
        try bank.item(identity + ".installation").delete()
        let missing = bank.snapshot()
        XCTAssertThrowsError(try NativeMacPeerSettingsStorage.open(profile: profile, account: nil, root: root, protectedItem: bank.item))
        XCTAssertEqual(bank.snapshot(), missing)
    }

    func testPreferenceReplacementRejectsStaleWriterAndWitnessRetainsDeletionTombstone() throws {
        let root = try temporaryRoot(), bank = Items(), profile = LocalProfileID()
        let stores = try NativeMacPeerSettingsStorage.scopedStores(profile: profile, account: nil, root: root, protectedItem: bank.item)
        let first = Data("on".utf8), second = Data("off".utf8)
        try stores.preferences.replace(first, expected: nil)
        try stores.preferences.replace(second, expected: first)
        XCTAssertThrowsError(try stores.preferences.replace(first, expected: first))
        XCTAssertEqual(try stores.preferences.load(), second)
        try stores.witness.replace(first, expected: nil)
        let id = try NativeMacPeerSettingsStorage.scopeIdentifier(profile: profile, account: nil)
        let envelope = root.appendingPathComponent("installations/" + id + "/witness.envelope")
        let old = try Data(contentsOf: envelope)
        try stores.witness.delete()
        XCTAssertNil(try stores.witness.load())
        try old.write(to: envelope)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: envelope.path)
        XCTAssertThrowsError(try NativeMacPeerSettingsStorage.open(profile: profile, account: nil, root: root, protectedItem: bank.item))
    }

    func testUnsafeDirectoriesAndUnavailableProtectedStorageFailClosed() throws {
        let root = try temporaryRoot(), bank = Items(), profile = LocalProfileID()
        let target = try temporaryRoot()
        let link = root.appendingPathComponent("pairs")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try NativeMacPeerSettingsStorage.open(profile: profile, account: nil, root: root, protectedItem: bank.item))
        XCTAssertTrue(bank.snapshot().isEmpty)
        let clean = try temporaryRoot()
        bank.unavailable = true
        XCTAssertThrowsError(try NativeMacPeerSettingsStorage.open(profile: profile, account: nil, root: clean, protectedItem: bank.item))
        XCTAssertTrue(bank.snapshot().isEmpty)
        let loose = try temporaryRoot()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: loose.path)
        XCTAssertThrowsError(try NativeMacPeerSettingsStorage.open(profile: profile, account: nil, root: loose, protectedItem: bank.item))
    }

    private func temporaryRoot() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-peer-settings-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private final class Items {
        var items: [String: Item] = [:]
        var unavailable = false
        func item(_ name: String) -> any NativeDeviceLinkSecretStorage {
            if let existing = items[name] { return existing }
            let result = Item(unavailable: unavailable)
            items[name] = result
            return result
        }
        func snapshot() -> [String: Data] { items.compactMapValues { try? $0.load() } }
    }

    private final class Item: NativeDeviceLinkSecretStorage, @unchecked Sendable {
        private let lock = NSLock()
        private var bytes: Data?
        private let unavailable: Bool
        private(set) var saveCalls = 0
        init(unavailable: Bool) { self.unavailable = unavailable }
        func load() throws -> Data? {
            try lock.withLock {
                guard !unavailable else { throw NativeDeviceLinkStorageError.unavailable }
                return bytes
            }
        }
        func save(_ data: Data) throws { lock.withLock { saveCalls += 1; bytes = data } }
        func delete() throws { lock.withLock { bytes = nil } }
        func replace(_ data: Data, expected: Data?) throws {
            try lock.withLock {
                guard !unavailable else { throw NativeDeviceLinkStorageError.unavailable }
                guard bytes == expected else { throw NativeDeviceLinkStorageError.recordChanged }
                bytes = data
            }
        }
    }
}
#endif

import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeAccountMetadataTests: XCTestCase {
    func testAccountPartitionsRoundtripAndContainNoCredentials() async throws {
        let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let store = NativeAccountMetadataStore(rootURL: root.appendingPathComponent("accounts", isDirectory: true))
        let a = try account("alice"), b = try account("bob"), c = try account("alice", issuer: "https://other.example")
        try await store.upsert(a); try await store.upsert(b); try await store.upsert(c)
        let saved = try await store.load()
        XCTAssertEqual(Set(saved.map(\.key)), Set([a.key, b.key, c.key]))
        let directory = root.appendingPathComponent("accounts"), file = directory.appendingPathComponent("accounts.json")
        let contents = try String(contentsOf: file, encoding: .utf8)
        for secretField in ["accessToken", "codeVerifier", "state", "Bearer", "fna1_"] { XCTAssertFalse(contents.contains(secretField)) }
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        try await store.remove(key: b.key, matchingSessionId: b.session.sessionId)
        let remaining = try await store.load(); XCTAssertEqual(Set(remaining.map(\.key)), Set([a.key, c.key]))
    }

    func testConditionalRollbackAndLogoutDoNotClobberNewerAccountSession() async throws {
        let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let store = NativeAccountMetadataStore(rootURL: root)
        let prior = try account("alice"), provisional = try account("alice"), newer = try account("alice")
        try await store.upsert(prior); try await store.upsert(provisional)
        try await store.restore(prior, replacing: provisional)
        var loaded = try await store.load(); XCTAssertEqual(loaded, [prior])
        try await store.upsert(provisional); try await store.upsert(newer)
        try await store.restore(prior, replacing: provisional)
        try await store.remove(key: prior.key, matchingSessionId: prior.session.sessionId)
        loaded = try await store.load(); XCTAssertEqual(loaded, [newer])
        try await store.restore(nil, replacing: newer)
        loaded = try await store.load(); XCTAssertTrue(loaded.isEmpty)
    }

    func testCompareAndSwapPublishesOnlyAgainstExactPriorRecord() async throws {
        let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let first = NativeAccountMetadataStore(rootURL: root), second = NativeAccountMetadataStore(rootURL: root)
        let original = try account("alice"), newer = try account("alice")
        let firstPublication = try await first.replace(original, expecting: nil)
        XCTAssertTrue(firstPublication)
        let duplicatePublication = try await second.replace(newer, expecting: nil)
        XCTAssertFalse(duplicatePublication)
        let refresh = try refreshed(original)
        let refreshedPublication = try await first.replace(refresh, expecting: original)
        XCTAssertTrue(refreshedPublication)

        let file = root.appendingPathComponent("accounts.json")
        let beforeStale = try Data(contentsOf: file)
        let staleRefresh = try await second.replace(original, expecting: original)
        XCTAssertFalse(staleRefresh, "same session ID is insufficient when metadata changed")
        XCTAssertEqual(try Data(contentsOf: file), beforeStale, "CAS rejection cannot rewrite storage")
        try await first.restore(nil, replacing: original)
        let afterStaleRollback = try await second.load()
        XCTAssertEqual(afterStaleRollback, [refresh], "rollback also compares the full provisional record")

        let newPublication = try await second.replace(newer, expecting: refresh)
        XCTAssertTrue(newPublication)
        let oldPublication = try await first.replace(original, expecting: refresh)
        XCTAssertFalse(oldPublication)
        try await first.restore(original, replacing: refresh)
        let loaded = try await first.load(); XCTAssertEqual(loaded, [newer])
        do {
            _ = try await first.replace(account("bob"), expecting: newer)
            XCTFail("An expected snapshot from another account is invalid")
        } catch { XCTAssertEqual(error as? NativeIdentityError, .metadataUnavailable) }
    }

    func testConcurrentOldRefreshCannotOverwriteNewSessionPublication() async throws {
        let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let first = NativeAccountMetadataStore(rootURL: root), second = NativeAccountMetadataStore(rootURL: root)
        for _ in 0..<12 {
            let original = try account("alice"), newer = try account("alice"), refresh = try refreshed(original)
            try await first.upsert(original)
            async let oldRefresh: Bool = first.replace(refresh, expecting: original)
            async let newPublication: Void = second.upsert(newer)
            _ = try await (oldRefresh, newPublication)
            let loaded = try await first.load()
            XCTAssertEqual(loaded, [newer], "a stale refresh cannot win after a new session publication")
        }
    }

    func testUnknownSchemaCorruptAndSecretBearingFilesAreNeverOverwritten() async throws {
        let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let store = NativeAccountMetadataStore(rootURL: root), value = try account("alice")
        let file = root.appendingPathComponent("accounts.json")
        for bytes in [Data("{\"schemaVersion\":2,\"accounts\":[]}".utf8), Data("broken".utf8),
                      Data("{\"schemaVersion\":1,\"accounts\":[],\"accessToken\":\"SECRET\"}".utf8), Data(repeating: 65, count: 65_537)] {
            try bytes.write(to: file); try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            do { try await store.upsert(value); XCTFail("Must preserve unsupported data") } catch { }
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }

    func testSymlinkRootFileAndParentFailClosed() async throws {
        let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: destination)
        for unsafeRoot in [link, link.appendingPathComponent("nested")] {
            do { _ = try await NativeAccountMetadataStore(rootURL: unsafeRoot).load(); XCTFail("Symlink path accepted") } catch { }
        }
        let sentinel = root.appendingPathComponent("sentinel")
        try Data("keep".utf8).write(to: sentinel)
        try FileManager.default.createSymbolicLink(at: destination.appendingPathComponent("accounts.json"), withDestinationURL: sentinel)
        do { try await NativeAccountMetadataStore(rootURL: destination).upsert(account("alice")); XCTFail("Symlink file accepted") } catch { }
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
    }

    func testIndependentActorsSerializeUpdatesWithoutLosingAccounts() async throws {
        let root = try fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let first = NativeAccountMetadataStore(rootURL: root), second = NativeAccountMetadataStore(rootURL: root)
        let a = try account("alice"), b = try account("bob")
        async let one: Void = first.upsert(a)
        async let two: Void = second.upsert(b)
        _ = try await (one, two)
        let loaded = try await first.load(); XCTAssertEqual(Set(loaded.map(\.key)), [a.key, b.key])
    }

    private func account(_ owner: String, issuer: String = "https://fusion.example") throws -> NativeStoredAccount {
        NativeStoredAccount(session: try NativeSession(issuer: NativeIssuer(issuer), sessionId: UUID(),
            account: NativeAccount(ownerId: owner, displayName: owner, email: owner + "@example.com"),
            expiresAt: Date(timeIntervalSince1970: 2_000_000_000), capabilities: NativeCapability.allCases))
    }
    private func refreshed(_ stored: NativeStoredAccount) throws -> NativeStoredAccount {
        NativeStoredAccount(session: try NativeSession(issuer: stored.session.issuer, sessionId: stored.session.sessionId,
            account: NativeAccount(ownerId: stored.session.account.ownerId, displayName: "Updated name", email: stored.session.account.email),
            expiresAt: stored.session.expiresAt, capabilities: stored.session.capabilities))
    }
    private func fixtureRoot() throws -> URL {
        let resolved = try XCTUnwrap(realpath(NSTemporaryDirectory(), nil))
        let parent = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        free(resolved)
        let root = parent.appendingPathComponent("native-metadata-test-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }
}

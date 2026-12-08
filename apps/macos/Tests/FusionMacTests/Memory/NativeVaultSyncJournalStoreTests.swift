import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeVaultSyncJournalStoreTests: XCTestCase {
    private typealias Journal = NativeVaultSyncJournal
    private typealias Store = NativeVaultSyncJournalStore
    private let binding = Journal.Binding(issuer: "https://fusion.example", owner: "owner", vaultID: "vault-1")
    private enum Injected: Error { case failure }

    private func root() -> URL {
        URL(fileURLWithPath: "/private/tmp/fusion-sync-store-" + UUID().uuidString, isDirectory: true)
    }
    private func ready() throws -> Journal {
        var journal = try Journal(binding: binding)
        try journal.installReviewedBaseline(revisions: [:], cursor: "baseline", sequence: 0)
        return journal
    }
    private func record(in root: URL) throws -> URL {
        try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "json" })
    }

    func testDurablePendingDispatchSurvivesNewStore() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Store(binding: binding, rootURL: root)
        let absent = try await store.load()
        XCTAssertNil(absent)
        var journal = try ready()
        try journal.enqueue(.init(kind: .write, path: "shared/local.md", expectedRevision: nil, content: "private draft"))
        _ = try journal.beginDispatch()
        let saved = try await store.save(journal, expectedSHA256: nil)
        let restarted = try Store(binding: binding, rootURL: root)
        let loaded = try await restarted.load()
        XCTAssertEqual(loaded, saved)
        var recovered = try XCTUnwrap(loaded).journal
        XCTAssertThrowsError(try recovered.beginDispatch())
        var attributes = stat()
        XCTAssertEqual(lstat(try record(in: root).path, &attributes), 0)
        XCTAssertEqual(attributes.st_mode & 0o7777, 0o600)
    }

    func testIndependentConcurrentStoresCannotOverwriteSameGeneration() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try Store(binding: binding, rootURL: root), second = try Store(binding: binding, rootURL: root)
        let initial = try ready()
        let saved = try await first.save(initial, expectedSHA256: nil)
        var a = initial, b = initial
        try a.enqueue(.init(kind: .write, path: "shared/a.md", expectedRevision: nil, content: "a"))
        try b.enqueue(.init(kind: .write, path: "shared/b.md", expectedRevision: nil, content: "b"))
        let candidates = [(first, a), (second, b)]
        let successes = try await withThrowingTaskGroup(of: Bool.self) { group in
            for (store, journal) in candidates {
                group.addTask {
                    do { _ = try await store.save(journal, expectedSHA256: saved.sha256); return true }
                    catch Store.Failure.changed { return false }
                    catch Store.Failure.busy { return false }
                }
            }
            var count = 0
            for try await success in group where success { count += 1 }
            return count
        }
        XCTAssertEqual(successes, 1)
        let loaded = try await first.load()
        XCTAssertTrue(loaded?.journal == a || loaded?.journal == b)
        do {
            _ = try await second.save(initial, expectedSHA256: saved.sha256)
            XCTFail("A stale CAS replaced the winner")
        } catch Store.Failure.changed {}
    }

    func testMalformedAndWrongBindingRecordsAreRetained() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Store(binding: binding, rootURL: root)
        let saved = try await store.save(ready(), expectedSHA256: nil)
        let file = try record(in: root)
        let malformed = Data("{broken".utf8)
        try malformed.write(to: file)
        do { _ = try await store.load(); XCTFail("Malformed data loaded") } catch {}
        do { _ = try await store.save(ready(), expectedSHA256: saved.sha256); XCTFail("Malformed data overwritten") } catch {}
        XCTAssertEqual(try Data(contentsOf: file), malformed)
        let foreignBinding = Journal.Binding(issuer: binding.issuer, owner: "other", vaultID: binding.vaultID)
        let foreign = try Journal(binding: foreignBinding)
        let foreignBytes = try foreign.encoded()
        try foreignBytes.write(to: file)
        do { _ = try await store.load(); XCTFail("Foreign journal loaded") }
        catch Journal.Failure.wrongBinding {}
        do { _ = try await store.save(foreign, expectedSHA256: nil); XCTFail("Foreign journal saved") }
        catch Journal.Failure.wrongBinding {}
        XCTAssertEqual(try Data(contentsOf: file), foreignBytes)
    }

    func testSymlinkAndHardLinkRecordsAreRefusedWithoutTouchingTarget() async throws {
        let root = root(), external = self.root().appendingPathExtension("json")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: external) }
        let store = try Store(binding: binding, rootURL: root)
        _ = try await store.save(ready(), expectedSHA256: nil)
        let record = try record(in: root), original = try Data(contentsOf: record)
        try original.write(to: external)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: external.path)
        try FileManager.default.removeItem(at: record)
        try FileManager.default.createSymbolicLink(at: record, withDestinationURL: external)
        do { _ = try await store.load(); XCTFail("Symlink record loaded") } catch {}
        XCTAssertEqual(try Data(contentsOf: external), original)
        try FileManager.default.removeItem(at: record)
        XCTAssertEqual(link(external.path, record.path), 0)
        do { _ = try await store.load(); XCTFail("Hard link record loaded") } catch {}
        XCTAssertEqual(try Data(contentsOf: external), original)
    }

    func testUnsafeRootAndSymlinkRootAreRefused() async throws {
        let root = root(), alias = self.root()
        defer { try? FileManager.default.removeItem(at: alias); try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        let store = try Store(binding: binding, rootURL: root)
        do { _ = try await store.load(); XCTFail("Shared root accepted") } catch {}
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let aliased = try Store(binding: binding, rootURL: alias)
        do { _ = try await aliased.load(); XCTFail("Symlink root accepted") } catch {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testPrepublicationFailureKeepsOldRecordAndStagedEvidence() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Store(binding: binding, rootURL: root)
        let saved = try await store.save(ready(), expectedSHA256: nil)
        var next = saved.journal
        try next.enqueue(.init(kind: .write, path: "shared/draft.md", expectedRevision: nil, content: "retained"))
        let failing = try Store(binding: binding, rootURL: root) { boundary in
            if case .staged = boundary { throw Injected.failure }
        }
        do { _ = try await failing.save(next, expectedSHA256: saved.sha256); XCTFail("Injected failure ignored") }
        catch Injected.failure {}
        let reloaded = try await store.load()
        XCTAssertEqual(reloaded, saved)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".pending-") }.count, 1)
    }

    func testPostpublicationFailureRequiresLoadInsteadOfBlindRetry() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Store(binding: binding, rootURL: root)
        let saved = try await store.save(ready(), expectedSHA256: nil)
        var next = saved.journal
        try next.enqueue(.init(kind: .write, path: "shared/draft.md", expectedRevision: nil, content: "retained"))
        _ = try next.beginDispatch()
        let failing = try Store(binding: binding, rootURL: root) { boundary in
            if case .published = boundary { throw Injected.failure }
        }
        do { _ = try await failing.save(next, expectedSHA256: saved.sha256); XCTFail("Injected failure ignored") }
        catch Injected.failure {}
        let restarted = try Store(binding: binding, rootURL: root)
        let loaded = try await restarted.load()
        XCTAssertEqual(loaded?.journal, next)
        do { _ = try await restarted.save(saved.journal, expectedSHA256: saved.sha256); XCTFail("Old revision overwrote pending dispatch") }
        catch Store.Failure.changed {}
    }
}

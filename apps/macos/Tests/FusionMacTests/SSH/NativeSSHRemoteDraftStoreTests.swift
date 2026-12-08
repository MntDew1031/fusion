import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeSSHRemoteDraftStoreTests: XCTestCase {
    private let expected = String(repeating: "a", count: 64)

    func testDraftSurvivesFreshStoreAndIsFencedToExactHostRootAndPath() throws {
        try fixture { directory in
            let host = UUID()
            let key = try NativeSSHRemoteDraftStore.Key(hostID: host, root: "/fixture", path: "nested/note.txt")
            let original = NativeSSHRemoteDraftStore(directory: directory)
            let draft = try original.save(key, expected: expected, bytes: Data("local edit".utf8), replacing: nil)

            let reopened = NativeSSHRemoteDraftStore(directory: directory)
            XCTAssertEqual(try reopened.load(key), draft)
            XCTAssertNil(try reopened.load(.init(hostID: UUID(), root: "/fixture", path: "nested/note.txt")))
            XCTAssertNil(try reopened.load(.init(hostID: host, root: "/different", path: "nested/note.txt")))
            XCTAssertNil(try reopened.load(.init(hostID: host, root: "/fixture", path: "note.txt")))

            var info = stat()
            XCTAssertEqual(lstat(directory.appendingPathComponent(key.filename).path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o777, 0o600)
            XCTAssertEqual(info.st_uid, getuid())
        }
    }

    func testFailureAndConflictCannotClearNewerDraft() throws {
        try fixture { directory in
            let key = try NativeSSHRemoteDraftStore.Key(hostID: UUID(), root: "/fixture", path: "note.txt")
            let first = NativeSSHRemoteDraftStore(directory: directory)
            let second = NativeSSHRemoteDraftStore(directory: directory)
            let original = try first.save(key, expected: expected, bytes: Data("first".utf8), replacing: nil)
            try first.requireCurrent(key, id: original.id)
            // A failed or unconfirmed remote operation leaves the persisted draft untouched.
            let interrupted = NativeSSHRemoteDraftStore(directory: directory)
            XCTAssertEqual(try interrupted.load(key), original)
            let updated = try second.save(key, expected: expected, bytes: Data("newer".utf8), replacing: original.id)
            XCTAssertThrowsError(try first.remove(key, id: original.id)) {
                XCTAssertEqual($0 as? NativeSSHRemoteDraftStore.Failure, .changed)
            }
            XCTAssertThrowsError(try first.requireCurrent(key, id: original.id))
            XCTAssertEqual(try first.load(key), updated)
            try second.remove(key, id: updated.id)
            XCTAssertNil(try first.load(key))
        }
    }

    func testRejectsUnboundedOrUnsafeDraftAdmission() throws {
        try fixture { directory in
            let store = NativeSSHRemoteDraftStore(directory: directory)
            XCTAssertThrowsError(try NativeSSHRemoteDraftStore.Key(hostID: UUID(), root: "/fixture", path: "../outside"))
            let key = try NativeSSHRemoteDraftStore.Key(hostID: UUID(), root: "/fixture", path: "note.txt")
            XCTAssertThrowsError(try store.save(key, expected: expected, bytes: Data(repeating: 0x61, count: 4_194_305), replacing: nil))
            XCTAssertThrowsError(try store.save(key, expected: "bad", bytes: Data(), replacing: nil))
            XCTAssertNil(try store.load(key))
            let link = directory.appendingPathComponent(key.filename).path
            XCTAssertEqual(symlink("/nonexistent-owned-fixture", link), 0)
            XCTAssertThrowsError(try store.load(key))
            XCTAssertThrowsError(try store.save(key, expected: expected, bytes: Data(), replacing: nil))
        }
    }

    @MainActor
    func testPinnedHostRefusalKeepsDraftAcrossStoreRestart() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let keyPath = environment["FUSION_HELPER_QA_KEY"], keyPath.hasPrefix("/private/tmp/fusion-62c-sshd."),
              let port = environment["FUSION_HELPER_QA_PORT"].flatMap(Int.init),
              let fingerprint = environment["FUSION_HELPER_QA_FINGERPRINT"] else {
            throw XCTSkip("Enable only for the owned 62C Linux loopback fixture.")
        }
        let directory = URL(fileURLWithPath: "/private/tmp/fusion-ssh-draft-auth-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let auth = try NativeSSHStore.keyFile(URL(fileURLWithPath: keyPath))
        var host = NativeSSHHost(name: "62C draft fixture", hostname: "127.0.0.1", port: port,
                                 user: "fusionqa", authentication: auth)
        let sessions = directory.appendingPathComponent("sessions")
        let observed = try await NativeSSHTransport.observe(host: host, sessionsDirectory: sessions)
        XCTAssertEqual(observed.fingerprint, fingerprint)
        var publicKey = try XCTUnwrap(Data(base64Encoded: observed.key))
        publicKey[publicKey.index(before: publicKey.endIndex)] ^= 1
        host.pin = NativeSSHHostKey(algorithm: observed.algorithm, key: publicKey.base64EncodedString())
        let draftDirectory = directory.appendingPathComponent("drafts")
        let store = NativeSSHRemoteDraftStore(directory: draftDirectory)
        let key = try NativeSSHRemoteDraftStore.Key(hostID: host.id, root: "/home/fusionqa/project", path: "draft.txt")
        let draft = try store.save(key, expected: expected, bytes: Data("uncommitted fixture edit".utf8), replacing: nil)
        do {
            try await NativeSSHTransport.test(host: host, agentSocket: nil, sessionsDirectory: sessions)
            XCTFail("Unexpected auth against a different pinned key")
        } catch {
            XCTAssertEqual(error as? NativeSSHFailure, .hostKeyChanged)
        }
        XCTAssertEqual(try NativeSSHRemoteDraftStore(directory: draftDirectory).load(key), draft)
    }

    private func fixture(_ body: (URL) throws -> Void) throws {
        let url = URL(fileURLWithPath: "/private/tmp/fusion-remote-draft-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: url) }
        try body(url)
    }
}

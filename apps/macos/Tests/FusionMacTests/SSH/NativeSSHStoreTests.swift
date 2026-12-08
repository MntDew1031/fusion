import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeSSHStoreTests: XCTestCase {
    func testEnrollmentTrustRequiresExactPriorPinAndPersistsPrivately() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NativeSSHStore(directory: root)
        let host = try store.add(name: "Fixture", hostname: "127.0.0.1", port: 22222, user: "fixture", authentication: .agent)
        XCTAssertNil(host.pin)
        let first = key(1), second = key(2)
        try store.trust(key: first, for: host.id)
        XCTAssertThrowsError(try store.trust(key: second, for: host.id))
        XCTAssertEqual(store.hosts.first?.pin, first)
        try store.trust(key: second, for: host.id, replacing: first)
        XCTAssertThrowsError(try store.trust(key: first, for: host.id, replacing: first))
        let reloaded = NativeSSHStore(directory: root)
        XCTAssertEqual(reloaded.hosts.first?.pin, second)
        for name in ["hosts.json", "known_hosts"] {
            let mode = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(name).path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(mode?.intValue, 0o600)
        }
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        try store.remove(try XCTUnwrap(store.hosts.first))
        XCTAssertTrue(store.hosts.isEmpty)
        XCTAssertThrowsError(try store.trust(key: first, for: host.id))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("known_hosts")), "")
    }

    func testRemovingHostDropsOnlyItsPrivateKnownHostsAlias() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NativeSSHStore(directory: root)
        let removed = try store.add(name: "Remove", hostname: "127.0.0.1", port: 22222,
                                    user: "fixture", authentication: .agent)
        let survivor = try store.add(name: "Keep", hostname: "127.0.0.1", port: 22222,
                                     user: "fixture", authentication: .agent)
        let unpinned = try store.add(name: "Unpinned", hostname: "127.0.0.1", port: 22222,
                                     user: "fixture", authentication: .agent)
        let storage = try NativeSSHPrivateStorage(directory: root)
        let pin = key(1)
        let removedLine = "\(removed.knownHostsName) \(pin.algorithm) \(pin.key)\n"
        let survivingLine = "\(survivor.knownHostsName) \(pin.algorithm) \(pin.key)\n"
        try store.trust(key: pin, for: removed.id)
        try store.trust(key: pin, for: survivor.id)
        let original = Data((removedLine + survivingLine).utf8)
        XCTAssertEqual(try storage.read("known_hosts"), original)

        try store.remove(unpinned)
        XCTAssertEqual(try storage.read("known_hosts"), original)

        try store.remove(try XCTUnwrap(store.hosts.first))
        XCTAssertEqual(try storage.read("known_hosts"), Data(survivingLine.utf8))
        let reopened = NativeSSHStore(directory: root)
        XCTAssertEqual(reopened.hosts.map(\.id), [survivor.id])
        XCTAssertEqual(reopened.hosts.first?.pin, pin)
    }

    func testKnownHostsWriteFailureLeavesEnrollmentUnchanged() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NativeSSHStore(directory: root)
        let host = try store.add(name: "Fixture", hostname: "127.0.0.1", port: 22222,
                                 user: "fixture", authentication: .agent)
        try store.trust(key: key(1), for: host.id)
        let reviewed = try XCTUnwrap(store.hosts.first)
        let storage = try NativeSSHPrivateStorage(directory: root)
        let previous = try storage.read("hosts.json")
        let projection = root.appendingPathComponent("known_hosts")
        try FileManager.default.removeItem(at: projection)
        try FileManager.default.createDirectory(at: projection, withIntermediateDirectories: false)

        XCTAssertThrowsError(try store.remove(reviewed)) {
            XCTAssertEqual($0 as? NativeSSHFailure, .storageUnavailable)
        }
        XCTAssertEqual(store.hosts, [reviewed])
        XCTAssertEqual(try storage.read("hosts.json"), previous)
        XCTAssertEqual(NativeSSHStore(directory: root).hosts, [reviewed])
    }

    func testRenamePreservesEnrollmentAndRecordedCheckAcrossReopen() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NativeSSHStore(directory: root)
        let host = try store.add(name: "Original", hostname: "127.0.0.1", port: 22222,
                                 user: "fixture", authentication: .agent)
        let legacy = NativeSSHStore(directory: root)
        XCTAssertEqual(legacy.hosts.first, host)
        XCTAssertNil(legacy.hosts.first?.lastCheck)

        let pinned = key(1)
        try store.trust(key: pinned, for: host.id)
        let current = try XCTUnwrap(store.hosts.first)
        XCTAssertThrowsError(try store.rename(current, to: "  "))
        XCTAssertEqual(store.hosts.first, current)
        let checked = try store.recordCheck(.succeeded, for: current)
        try store.rename(checked, to: "Renamed")
        let renamed = try XCTUnwrap(NativeSSHStore(directory: root).hosts.first)
        XCTAssertEqual(renamed.name, "Renamed")
        XCTAssertEqual(renamed.id, host.id)
        XCTAssertEqual(renamed.hostname, host.hostname)
        XCTAssertEqual(renamed.user, host.user)
        XCTAssertEqual(renamed.port, host.port)
        XCTAssertEqual(renamed.authentication, host.authentication)
        XCTAssertEqual(renamed.pin, pinned)
        XCTAssertEqual(renamed.lastCheck, .succeeded)
        XCTAssertThrowsError(try store.remove(checked)) {
            XCTAssertEqual($0 as? NativeSSHFailure, .enrollmentChanged)
        }
        XCTAssertThrowsError(try store.recordCheck(.failed(.timeout), for: checked))
        XCTAssertEqual(store.hosts.first, renamed)
        let failed = try store.recordCheck(.failed(.refused), for: renamed)
        XCTAssertEqual(NativeSSHStore(directory: root).hosts.first?.lastCheck, .failed(.refused))
        try store.remove(failed)
        XCTAssertTrue(NativeSSHStore(directory: root).hosts.isEmpty)
    }

    func testSettingsCheckIsRetainedAndCancelledForQuit() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NativeSSHStore(directory: root)
        let quit = NativeQuitCoordinator { _, _ in XCTFail("SSH checks do not have drafts to review") }
        var cancelled = false
        let task = try XCTUnwrap(store.beginSettingsCheck(quitCoordinator: quit) {
            do { try await Task.sleep(for: .seconds(30)) }
            catch is CancellationError { cancelled = true }
            catch { XCTFail("Unexpected fixture error: \(error)") }
        })
        XCTAssertNil(store.beginSettingsCheck(quitCoordinator: quit) { XCTFail("Unexpected duplicate SSH check") })
        XCTAssertEqual(quit.requestTermination { _ in XCTFail("The first quit is refused synchronously") }, .terminateCancel)
        XCTAssertTrue(quit.errorMessage?.contains("stopping an SSH connection check") == true)
        await task.value
        XCTAssertTrue(cancelled)
        let accepted = expectation(description: "Quit after the check settles")
        XCTAssertEqual(quit.requestTermination {
            XCTAssertTrue($0)
            accepted.fulfill()
        }, .terminateLater)
        XCTAssertNil(store.beginSettingsCheck(quitCoordinator: quit) { XCTFail("Quit must close SSH admission") })
        await fulfillment(of: [accepted], timeout: 2)
    }

    func testCorruptRecordsAreNotSilentlyReplaced() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try NativeSSHPrivateStorage(directory: root)
        try storage.write(Data("not valid JSON".utf8), to: "hosts.json")
        let store = NativeSSHStore(directory: root)
        XCTAssertNotNil(store.error)
        XCTAssertThrowsError(try store.add(name: "Fixture", hostname: "127.0.0.1", port: 22222, user: "fixture", authentication: .agent))
        XCTAssertEqual(try storage.read("hosts.json"), Data("not valid JSON".utf8))
    }

    func testPrivateStorageRejectsSymlinkAndPublicPermissions() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try NativeSSHPrivateStorage(directory: root)
        let target = root.appendingPathComponent("fixture")
        try Data("fixture".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("hosts.json"), withDestinationURL: target)
        XCTAssertThrowsError(try storage.read("hosts.json"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        XCTAssertThrowsError(try NativeSSHPrivateStorage(directory: root))
    }

    private func scratch() -> URL { URL(fileURLWithPath: "/private/tmp/fssh-store-" + UUID().uuidString, isDirectory: true) }
    private func key(_ byte: UInt8) -> NativeSSHHostKey {
        let blob = Data([0, 0, 0, 11] + Array("ssh-ed25519".utf8) + [0, 0, 0, 32] + Array(repeating: byte, count: 32))
        return NativeSSHHostKey(algorithm: "ssh-ed25519", key: blob.base64EncodedString())
    }
}

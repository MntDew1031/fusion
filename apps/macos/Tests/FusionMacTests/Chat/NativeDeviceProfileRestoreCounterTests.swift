import Darwin
import Foundation
import FusionCore
@testable import FusionMac
import XCTest

private struct RestoreCounterProjectStore: ProjectGrantStoring {
    func load() async throws -> ProjectGrantDocument? { nil }
    func replace(_: ProjectGrantRecord, expecting _: ProjectGrantRecord?) async throws -> Bool { false }
    func remove(_: ProjectGrantRecord) async throws -> Bool { false }
}

private actor RestoreCounterLegacyProvider: NativeDeviceProfileProviding {
    let owner = LocalProfileID()
    func bootstrap() async throws -> LocalProfileID { owner }
    func mintChatMutationID(for _: LocalProfileID) async throws -> NativeChatMutationID {
        try NativeChatMutationID(sequence: 1)
    }
}

final class NativeDeviceProfileRestoreCounterTests: XCTestCase {
    func testAdvanceIsMonotonePreservesProfileIdentityAndDispatchesThroughProtocol() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("profile", isDirectory: true)
        let store = NativeDeviceProfileStore(
            rootURL: root, projectStorage: RestoreCounterProjectStore()
        )
        let owner = try await store.bootstrap()
        let file = root.appendingPathComponent("device-profile.json")

        let zero = try await store.advanceChatMutationSequence(
            toAtLeast: 0, for: owner, reserving: UInt64.max
        )
        XCTAssertEqual(zero, 0)
        let advanced = try await store.advanceChatMutationSequence(
            toAtLeast: 37, for: owner, reserving: 4
        )
        XCTAssertEqual(advanced, 37)
        let bytes = try Data(contentsOf: file), identity = try fileIdentity(file)

        let provider: any NativeDeviceProfileProviding = store
        let retained = try await provider.advanceChatMutationSequence(
            toAtLeast: 9, for: owner, reserving: 4
        )
        XCTAssertEqual(retained, 37)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try fileIdentity(file), identity)

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        )
        XCTAssertEqual((object["version"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual(object["profileID"] as? String, owner.rawValue.uuidString)
        XCTAssertEqual(
            (object["lastChatMutationSequence"] as? NSNumber)?.uint64Value, 37
        )
    }

    func testExactRemainingBoundarySucceedsAndInsufficientOrForeignRequestsPreserveBytes() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("profile", isDirectory: true)
        let store = NativeDeviceProfileStore(
            rootURL: root, projectStorage: RestoreCounterProjectStore()
        )
        let owner = try await store.bootstrap()
        let target = UInt64.max - 2
        let value = try await store.advanceChatMutationSequence(
            toAtLeast: target, for: owner, reserving: 2
        )
        XCTAssertEqual(value, target)
        let file = root.appendingPathComponent("device-profile.json")
        let bytes = try Data(contentsOf: file), identity = try fileIdentity(file)

        await assertProfileError(.revisionOverflow) {
            _ = try await store.advanceChatMutationSequence(
                toAtLeast: target, for: owner, reserving: 3
            )
        }
        await assertProfileError(.ownerConflict) {
            _ = try await store.advanceChatMutationSequence(
                toAtLeast: UInt64.max, for: LocalProfileID(), reserving: 0
            )
        }
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try fileIdentity(file), identity)
        let read = try await store.readChatMutationSequence(for: owner)
        XCTAssertEqual(read, target)
    }

    func testDurabilityFaultRetriesConvergeWithoutLoweringOrLeavingTemporaryFiles() async throws {
        for checkpoint in [
            NativeDeviceProfileStore.Checkpoint.temporarySynced,
            .renamed,
            .directorySynced,
        ] {
            let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
            let root = fixture.root.appendingPathComponent("profile", isDirectory: true)
            let bootstrap = NativeDeviceProfileStore(
                rootURL: root, projectStorage: RestoreCounterProjectStore()
            )
            let owner = try await bootstrap.bootstrap()
            let file = root.appendingPathComponent("device-profile.json")
            let originalBytes = try Data(contentsOf: file)
            let fault = RestoreCounterOneShotFault(checkpoint)
            let interrupted = NativeDeviceProfileStore(
                rootURL: root,
                projectStorage: RestoreCounterProjectStore(),
                checkpoint: fault.check
            )

            await assertProfileError(.unavailable) {
                _ = try await interrupted.advanceChatMutationSequence(
                    toAtLeast: 50, for: owner, reserving: 7
                )
            }
            let afterFault = try Data(contentsOf: file)
            if checkpoint == .temporarySynced {
                XCTAssertEqual(afterFault, originalBytes)
            } else {
                XCTAssertEqual(try sequence(in: afterFault), 50)
            }

            let clean = NativeDeviceProfileStore(
                rootURL: root, projectStorage: RestoreCounterProjectStore()
            )
            let converged = try await clean.advanceChatMutationSequence(
                toAtLeast: 50, for: owner, reserving: 7
            )
            XCTAssertEqual(converged, 50)
            let finalBytes = try Data(contentsOf: file)
            XCTAssertEqual(try sequence(in: finalBytes), 50)
            XCTAssertEqual(
                try Set(FileManager.default.contentsOfDirectory(atPath: root.path)),
                Set([".profile.lock", "device-profile.json"])
            )
        }
    }

    func testCompatibilityDefaultRefusesToPretendRestoreCounterAdvanced() async throws {
        let provider: any NativeDeviceProfileProviding = RestoreCounterLegacyProvider()
        let owner = try await provider.bootstrap()
        await assertProfileError(.unavailable) {
            _ = try await provider.advanceChatMutationSequence(
                toAtLeast: 1, for: owner, reserving: 0
            )
        }
    }

    private struct FileIdentity: Equatable {
        let device: UInt64
        let inode: UInt64
        let links: UInt64
        let mode: mode_t
    }

    private func fileIdentity(_ url: URL) throws -> FileIdentity {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw NativeDeviceProfileError.unavailable }
        return FileIdentity(
            device: UInt64(info.st_dev), inode: UInt64(info.st_ino),
            links: UInt64(info.st_nlink), mode: info.st_mode & 0o7777
        )
    }

    private func sequence(in data: Data) throws -> UInt64 {
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        return try XCTUnwrap((object["lastChatMutationSequence"] as? NSNumber)?.uint64Value)
    }

    private func assertProfileError(
        _ expected: NativeDeviceProfileError,
        file: StaticString = #filePath,
        line: UInt = #line,
        operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? NativeDeviceProfileError, expected, file: file, line: line)
        }
    }
}

private final class RestoreCounterOneShotFault: @unchecked Sendable {
    private let lock = NSLock()
    private let target: NativeDeviceProfileStore.Checkpoint
    private var fired = false

    init(_ target: NativeDeviceProfileStore.Checkpoint) { self.target = target }

    func check(_ checkpoint: NativeDeviceProfileStore.Checkpoint) throws {
        try lock.withLock {
            if checkpoint == target, !fired {
                fired = true
                throw NativeDeviceProfileError.unavailable
            }
        }
    }
}

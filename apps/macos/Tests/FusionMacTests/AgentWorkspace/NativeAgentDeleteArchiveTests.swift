import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeAgentDeleteArchiveTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp/FusionDeleteArchive-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func call(_ host: NativeAgentWorkspaceHost, _ path: String) -> NativeWorkspaceToolCall {
        .init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
              toolName: "trashPath", arguments: .init(path: path))
    }
    private func apply(_ host: NativeAgentWorkspaceHost, _ review: NativeAgentMutationReview) async throws -> NativeWorkspaceToolResult {
        await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
    }
    private func receiptPath(_ result: NativeWorkspaceToolResult) throws -> String {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        return try XCTUnwrap(json["recoveryPath"] as? String)
    }
    private func edit(_ host: NativeAgentWorkspaceHost) async throws -> NativeWorkspaceToolResult {
        let hash = SHA256.hash(data: Data("before".utf8)).map { String(format: "%02x", $0) }.joined()
        let review = try await host.prepareMutation(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "replaceFile", arguments: .init(path: "keeper", text: "after", expectedHash: hash)))
        return try await apply(host, review)
    }

    func testThirtyThreeHealthyDeletesArchiveExactSnapshotsAndAllowNormalEdit() async throws {
        let fixture = try DeleteArchiveFixture(root: root)
        let recycler = DeleteArchiveRecycler(destination: fixture.trash)
        let host = try fixture.host(recycler)
        var paths: [String] = []
        for index in 0..<33 {
            let path = "item-\(index)"
            try Data("reviewed contents \(index)\n".utf8).write(to: fixture.project.appendingPathComponent(path))
            let review = try await host.prepareMutation(call(host, path))
            let result = try await apply(host, review)
            XCTAssertTrue(result.success, "Healthy delete \(index + 1) must not exhaust recovery: \(result.output)")
            guard result.success else { return }
            paths.append(try receiptPath(result))
        }
        let normal = try await edit(host)
        XCTAssertTrue(normal.success, normal.output)
        XCTAssertEqual(try String(contentsOf: fixture.project.appendingPathComponent("keeper"), encoding: .utf8), "after")
        let observations = await recycler.observations
        XCTAssertEqual(observations.count, 33)
        for (logical, observed) in zip(paths, observations) {
            XCTAssertTrue(logical.hasPrefix(AgentWorkspaceRoot.recoveryArchiveName + "/"), logical)
            let archived = observed.journal.deletingLastPathComponent().appendingPathComponent(logical)
            XCTAssertFalse(FileManager.default.fileExists(atPath: observed.journal.path))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: archived.path).sorted(),
                           ["intent.json", "original-tree.json", "verified.json"])
            let original = archived.appendingPathComponent("original-tree.json")
            XCTAssertEqual(try Data(contentsOf: original), observed.snapshot)
            var metadata = stat()
            XCTAssertEqual(lstat(original.path, &metadata), 0)
            XCTAssertEqual(UInt64(metadata.st_ino), observed.snapshotInode, "Archive moves evidence intact instead of rewriting it")
        }
        let store = try XCTUnwrap(observations.first).journal.deletingLastPathComponent()
        let active = try FileManager.default.contentsOfDirectory(atPath: store.path).filter {
            $0.hasPrefix(".fusion-agent-recovery-") && $0 != ".fusion-agent-recovery-lock" && $0 != AgentWorkspaceRoot.recoveryArchiveName
        }
        XCTAssertTrue(active.isEmpty, "Healthy deletes and normal edit must leave no active completed journal")
    }

    func testLargeCompleteDeleteSnapshotArchivesWithoutRelaxingNormalEditLimit() async throws {
        let fixture = try DeleteArchiveFixture(root: root)
        let original = Data(repeating: 120, count: 300_000)
        try original.write(to: fixture.project.appendingPathComponent("large"))
        let recycler = DeleteArchiveRecycler(destination: fixture.trash)
        let host = try fixture.host(recycler)
        let review = try await host.prepareMutation(call(host, "large"))
        let result = try await apply(host, review)
        XCTAssertTrue(result.success, result.output)
        let path = try receiptPath(result)
        XCTAssertTrue(path.hasPrefix(AgentWorkspaceRoot.recoveryArchiveName + "/"))
        let observations = await recycler.observations
        let observed = try XCTUnwrap(observations.first)
        XCTAssertGreaterThan(observed.snapshot.count, NativeWorkspaceToolLimits.maximumTextBytes)
        let archived = observed.journal.deletingLastPathComponent().appendingPathComponent(path)
        XCTAssertEqual(try Data(contentsOf: archived.appendingPathComponent("original-tree.json")), observed.snapshot)
        let records = try JSONDecoder().decode([NativeAgentDeleteRecord].self, from: observed.snapshot)
        XCTAssertEqual(records.first?.bytes, original)
        let ordinary = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "createFile", arguments: .init(path: "too-large-edit", text: String(decoding: original, as: UTF8.self)))
        do { _ = try await host.prepareMutation(ordinary); XCTFail("Delete archival must not widen normal text mutation admission") }
        catch { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent("too-large-edit").path))
    }

    func testTamperedDeleteJournalAndUnknownJournalsStayIntactAndCounted() async throws {
        try await assertIncompleteRemainsCounted(tamper: true)
    }

    func testStagedDeleteWithPretendVerifiedMarkerStaysIntactAndCounted() async throws {
        try await assertIncompleteRemainsCounted(tamper: false)
    }

    private func assertIncompleteRemainsCounted(tamper: Bool) async throws {
        let fixture = try DeleteArchiveFixture(root: root)
        try Data("reviewed".utf8).write(to: fixture.project.appendingPathComponent("item"))
        let recycler = DeleteArchiveRecycler(destination: fixture.trash, keepStaged: !tamper, tamper: tamper)
        let host = try fixture.host(recycler)
        let review = try await host.prepareMutation(call(host, "item"))
        let failed = try await apply(host, review)
        XCTAssertFalse(failed.success)
        let observations = await recycler.observations
        let observed = try XCTUnwrap(observations.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: observed.journal.path))
        // A pathname marker is not authority to archive a staged or tampered item.
        try Data("{\"operation\":\"trashPath\",\"status\":\"verified\"}".utf8)
            .write(to: observed.journal.appendingPathComponent("verified.json"))
        let store = observed.journal.deletingLastPathComponent()
        var unknown: [URL] = []
        for _ in 0..<31 {
            let item = store.appendingPathComponent(".fusion-agent-recovery-" + UUID().uuidString.lowercased())
            try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try Data("unknown must remain".utf8).write(to: item.appendingPathComponent("intent.json"))
            unknown.append(item)
        }
        let beforeNames = try FileManager.default.contentsOfDirectory(atPath: store.path).sorted()
        let beforeOriginal = try Data(contentsOf: observed.journal.appendingPathComponent("original-tree.json"))
        let blocked = try await edit(host)
        XCTAssertFalse(blocked.success)
        XCTAssertTrue(blocked.output.contains("32 retained"), blocked.output)
        XCTAssertEqual(try String(contentsOf: fixture.project.appendingPathComponent("keeper"), encoding: .utf8), "before")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.path).sorted(), beforeNames)
        XCTAssertEqual(try Data(contentsOf: observed.journal.appendingPathComponent("original-tree.json")), beforeOriginal)
        if !tamper {
            XCTAssertEqual(try String(contentsOf: observed.journal.appendingPathComponent("deleted"), encoding: .utf8), "reviewed")
        }
        for item in unknown {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: item.path), ["intent.json"])
            XCTAssertEqual(try String(contentsOf: item.appendingPathComponent("intent.json"), encoding: .utf8), "unknown must remain")
        }
        let afterCalls = await recycler.observations
        XCTAssertEqual(afterCalls.count, 1)
    }
}

private struct DeleteArchiveFixture {
    let project: URL, recovery: URL, trash: URL
    init(root: URL) throws {
        project = root.appendingPathComponent("project"); recovery = root.appendingPathComponent("recovery")
        trash = root.appendingPathComponent("synthetic-trash")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
        try Data("before".utf8).write(to: project.appendingPathComponent("keeper"))
    }
    func host(_ recycler: DeleteArchiveRecycler) throws -> NativeAgentWorkspaceHost {
        try .init(rootURL: project, allowsEditing: true, recoveryLocation: .custom(recovery),
            deleteRecycler: { await recycler.recycle($0) })
    }
}

private actor DeleteArchiveRecycler {
    struct Observation: Sendable { let journal: URL; let snapshot: Data; let snapshotInode: UInt64 }
    let destination: URL
    let keepStaged: Bool, tamper: Bool
    private(set) var observations: [Observation] = []
    init(destination: URL, keepStaged: Bool = false, tamper: Bool = false) {
        self.destination = destination; self.keepStaged = keepStaged; self.tamper = tamper
    }
    func recycle(_ item: URL) -> URL? {
        do {
            let journal = item.deletingLastPathComponent(), original = journal.appendingPathComponent("original-tree.json")
            var metadata = stat()
            guard lstat(original.path, &metadata) == 0 else { return nil }
            observations.append(.init(journal: journal, snapshot: try Data(contentsOf: original), snapshotInode: UInt64(metadata.st_ino)))
            if keepStaged { return nil }
            let moved = destination.appendingPathComponent("item-\(observations.count)")
            try FileManager.default.moveItem(at: item, to: moved)
            if tamper { try Data("tampered".utf8).write(to: original) }
            return moved
        } catch { return nil }
    }
}

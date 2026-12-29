import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeProjectCheckpointStoreTests: XCTestCase {
    private func fixture() throws -> (URL, URL, NativeProjectCheckpointStore) {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("checkpoint-store-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let physical = scratch.path.hasPrefix("/var/")
            ? URL(fileURLWithPath: "/private" + scratch.path, isDirectory: true) : scratch
        let root = physical.appendingPathComponent("records", isDirectory: true)
        return (scratch, root, NativeProjectCheckpointStore(rootURL: root))
    }

    private func key(_ byte: UInt8 = 1) throws -> NativeProjectCheckpointStore.ProjectKey {
        NativeProjectCheckpointStore.ProjectKey(
            profileID: LocalProfileID(UUID(uuidString: "00000000-0000-0000-0000-000000000001")!),
            rootIdentity: try ProjectFileIdentity(bytes: Data([byte])))
    }

    private func file(_ name: String = "sample.bin", data: Data? = Data([0, 255, 7]),
                      mode: UInt16? = 0o755) throws -> NativeProjectCheckpointFile {
        NativeProjectCheckpointFile(path: try ProjectRelativePath(components: [ProjectRawName(bytes: Data(name.utf8))]),
                                    data: data, mode: mode)
    }

    func testPreimageSurvivesReopenAndVerifiedPostimageIsExact() async throws {
        let (scratch, root, store) = try fixture()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let project = try key()
        let before = try file()
        let absent = try file("created.bin", data: nil, mode: nil)
        let after = try file(data: Data([8, 9]), mode: 0o600)
        let created = try file("created.bin", data: Data([0, 1]), mode: 0o644)
        let pending = try await store.create(project: project, files: [before, absent], plannedAfter: [after, created],
                                             chatID: "chat-1", turnID: "turn-1")
        XCTAssertFalse(pending.isVerified)
        let reopened = NativeProjectCheckpointStore(rootURL: root)
        let loadedPending = try await reopened.load(id: pending.id, project: project)
        XCTAssertEqual(loadedPending.files.map(\.before), [before, absent])
        XCTAssertFalse(loadedPending.isVerified)
        let verified = try await reopened.markVerified(id: pending.id, project: project,
                                                        expectedAfter: [after, created])
        XCTAssertTrue(verified.isVerified)
        XCTAssertEqual(verified.files.compactMap(\.expectedAfter), [after, created])
        let summaries = try await store.list(project: project)
        XCTAssertEqual(summaries.map(\.id), [pending.id])
        await XCTAssertThrowsErrorAsync(try await store.markVerified(id: pending.id, project: project,
                                                                     expectedAfter: [after, created]))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int, 0o700)
    }

    func testVersionOneRecordWithoutDirectoryOrPlannedMetadataFields() async throws {
        let (scratch, root, store) = try fixture()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let project = try key()
        let first = try await store.create(project: project, files: [file()], plannedAfter: [file()])
        let body = Data("""
        {"version":1,"id":"\(first.id.uuidString)","profileID":"00000000-0000-0000-0000-000000000001","rootIdentity":"AQ==","createdAt":2,"files":[{"path":["YQ=="],"beforeData":"AQ==","beforeMode":384,"verified":true,"afterData":"Ag==","afterMode":420,"actualGroupID":20}],"padding":""}
        """.utf8)
        var record = Data("FUSCP001".utf8)
        record.append(contentsOf: SHA256.hash(data: body))
        record.append(body)
        try record.write(to: root.appendingPathComponent(first.id.uuidString.lowercased()))
        let actual = try await store.load(id: first.id, project: project)
        XCTAssertTrue(actual.isVerified)
        XCTAssertEqual(actual.files[0].before, try file("a", data: Data([1]), mode: 0o600))
        XCTAssertEqual(actual.files[0].plannedAfter, try file("a", data: Data([2]), mode: 0o644))
        XCTAssertFalse(try XCTUnwrap(actual.files[0].expectedAfter).isDirectory)
        XCTAssertEqual(actual.files[0].expectedAfter?.groupID, 20)
    }

    func testDirectoryFlagsAndPlannedMetadataSurviveReopenAndFenceVerification() async throws {
        let (scratch, root, store) = try fixture()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let project = try key(), path = try file("folder").path
        let bytes = try NativeProjectCheckpointTree.empty()
        let tree = NativeProjectCheckpointFile(path: path, data: bytes, mode: 0o755,
                                               groupID: 20, isDirectory: true)
        let pending = try await store.create(project: project, files: [tree], plannedAfter: [tree])
        let reopened = NativeProjectCheckpointStore(rootURL: root)
        let loaded = try await reopened.load(id: pending.id, project: project)
        XCTAssertEqual(loaded.files[0].before, tree)
        XCTAssertEqual(loaded.files[0].plannedAfter, tree)
        for wrong in [
            NativeProjectCheckpointFile(path: path, data: bytes, mode: 0o755, groupID: 20),
            NativeProjectCheckpointFile(path: path, data: bytes, mode: 0o755, groupID: 21, isDirectory: true)
        ] {
            await XCTAssertThrowsErrorAsync(try await reopened.markVerified(id: pending.id, project: project, expectedAfter: [wrong]))
        }
        let sameTree = NativeProjectCheckpointFile(path: path, data: bytes, mode: 0o755,
                                                   groupID: 20, provenance: Data([1]), isDirectory: true)
        _ = try await reopened.markVerified(id: pending.id, project: project, expectedAfter: [sameTree])
        let verified = try await store.load(id: pending.id, project: project)
        XCTAssertEqual(verified.files[0].expectedAfter, tree)
        let bad = NativeProjectCheckpointFile(path: path, data: Data(), mode: 0o700, groupID: 20, isDirectory: true)
        await XCTAssertThrowsErrorAsync(try await store.create(project: project, files: [bad], plannedAfter: [tree]))
    }

    func testSeparateOperationsInSameTurnNeverReplaceEarlierPreimage() async throws {
        let (scratch, _, store) = try fixture()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let project = try key()
        let first = try await store.create(project: project, files: [file(data: Data("first".utf8))],
                                           plannedAfter: [file(data: Data("first".utf8))], turnID: "same")
        let second = try await store.create(project: project, files: [file(data: Data("second".utf8))],
                                            plannedAfter: [file(data: Data("second".utf8))], turnID: "same")
        XCTAssertNotEqual(first.id, second.id)
        let firstRead = try await store.load(id: first.id, project: project)
        let secondRead = try await store.load(id: second.id, project: project)
        let summaries = try await store.list(project: project)
        XCTAssertEqual(firstRead.files[0].before.data, Data("first".utf8))
        XCTAssertEqual(secondRead.files[0].before.data, Data("second".utf8))
        XCTAssertEqual(summaries.count, 2)
    }

    func testWrongProjectAndChangedPathSetRefuseUpdate() async throws {
        let (scratch, _, store) = try fixture()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let project = try key()
        let record = try await store.create(project: project, files: [file()], plannedAfter: [file()])
        await XCTAssertThrowsErrorAsync(try await store.load(id: record.id, project: key(2)))
        await XCTAssertThrowsErrorAsync(try await store.markVerified(id: record.id, project: project,
                                                                     expectedAfter: [file("other.bin")]))
        await XCTAssertThrowsErrorAsync(try await store.markVerified(id: record.id, project: project,
                                                                     expectedAfter: [file(data: Data([9]))]))
        let unchanged = try await store.load(id: record.id, project: project)
        XCTAssertFalse(unchanged.isVerified)
    }

    func testPruneKeepsNewestPerProjectAndPendingEvidence() async throws {
        let (scratch, _, store) = try fixture()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let project = try key()
        let otherProject = try key(2)
        let base = Date(timeIntervalSince1970: 1_000)
        var ids: [UUID] = []
        for offset in 0..<3 {
            let item = try await store.create(project: project, files: [file()], plannedAfter: [file()],
                                              createdAt: base.addingTimeInterval(Double(offset)))
            ids.append(item.id)
            if offset != 1 { _ = try await store.markVerified(id: item.id, project: project, expectedAfter: [file()]) }
        }
        for offset in 0..<2 {
            let item = try await store.create(project: otherProject, files: [file()], plannedAfter: [file()],
                                              createdAt: base.addingTimeInterval(Double(offset)))
            _ = try await store.markVerified(id: item.id, project: otherProject, expectedAfter: [file()])
        }
        try await store.prune(project: project, keepingAtMost: 1)
        let retained = try await store.list(project: project)
        XCTAssertEqual(Set(retained.map(\.id)), Set([ids[1], ids[2]]))
        let otherRetained = try await store.list(project: otherProject)
        XCTAssertEqual(otherRetained.count, 2)
    }

    func testCorruptRecordIsRefusedWithoutRepair() async throws {
        let (scratch, root, store) = try fixture()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let project = try key()
        let item = try await store.create(project: project, files: [file()], plannedAfter: [file()])
        let record = root.appendingPathComponent(item.id.uuidString.lowercased())
        var data = try Data(contentsOf: record)
        data[data.count - 1] ^= 1
        try data.write(to: record)
        await XCTAssertThrowsErrorAsync(try await store.list(project: project))
        XCTAssertEqual(try Data(contentsOf: record), data)
    }

    func testAggregateLimitRefusesBeforeAnyRecordIsPublished() async throws {
        let (scratch, _, store) = try fixture()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let project = try key()
        let files = try (0..<5).map { try file("f\($0)", data: Data(repeating: 1, count: 4 * 1_048_576)) }
        do {
            _ = try await store.create(project: project, files: files, plannedAfter: files)
            XCTFail("Expected size refusal")
        } catch {
            XCTAssertEqual(error as? NativeProjectCheckpointStore.Failure, .tooLarge)
        }
        let summaries = try await store.list(project: project)
        XCTAssertTrue(summaries.isEmpty)
    }

    func testUnsafePrivateRootModeIsRefusedWithoutRepair() async throws {
        let (scratch, root, store) = try fixture()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let project = try key()
        _ = try await store.create(project: project, files: [file()], plannedAfter: [file()])
        XCTAssertEqual(chmod(root.path, 0o755), 0)
        await XCTAssertThrowsErrorAsync(try await store.list(project: project))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int, 0o755)
    }

    func testExplicitRemovalIsProjectScoped() async throws {
        let (scratch, _, store) = try fixture()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let firstProject = try key(), secondProject = try key(2)
        _ = try await store.create(project: firstProject, files: [file()], plannedAfter: [file()])
        let kept = try await store.create(project: secondProject, files: [file()], plannedAfter: [file()])
        try await store.removeAll(project: firstProject)
        let firstList = try await store.list(project: firstProject)
        let secondList = try await store.list(project: secondProject)
        XCTAssertTrue(firstList.isEmpty)
        XCTAssertEqual(secondList.map(\.id), [kept.id])
    }

    func testPlannedPostimageReservesCapacityBeforeVerification() async throws {
        let (scratch, root, store) = try fixture()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let project = try key()
        let payload = Data(repeating: 0xa5, count: 3 * 1_048_576)
        let before = try (0..<3).map { try file("f\($0)", data: payload, mode: 0o600) }
        let plan = try (0..<3).map { try file("f\($0)", data: payload, mode: 0o644) }
        let pending = try await store.create(project: project, files: before, plannedAfter: plan)
        let record = root.appendingPathComponent(pending.id.uuidString.lowercased())
        let pendingSize = try Data(contentsOf: record).count
        let actual = plan.map { NativeProjectCheckpointFile(path: $0.path, data: $0.data, mode: $0.mode,
                                                            groupID: 20, provenance: Data(repeating: 7, count: 256)) }
        let verified = try await store.markVerified(id: pending.id, project: project, expectedAfter: actual)
        XCTAssertEqual(verified.files.compactMap(\.expectedAfter), actual)
        XCTAssertLessThanOrEqual(try Data(contentsOf: record).count, pendingSize)
    }
}

private func XCTAssertThrowsErrorAsync<T>(_ expression: @autoclosure () async throws -> T,
                                         file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await expression(); XCTFail("Expected error", file: file, line: line) }
    catch { }
}

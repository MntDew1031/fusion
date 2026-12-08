import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeGitRecoveryMetadataTests: XCTestCase {
    func testNativeCreateReplaceAndEditJournalsRecognizedWithoutChangingEvidence() async throws {
        let f = try Fixture(); defer { f.close() }
        let created = try await f.writeJournal()
        let replaced = try await f.writeJournal(path: "script.sh", old: "old\n", mode: 0o755)
        let edited = try await f.writeJournal(path: "edit.txt", old: "old\n", edit: true)
        let files = f.paths(created) + f.paths(replaced, replacement: true) + f.paths(edited, replacement: true) + [f.lock, "new.txt", "script.sh", "edit.txt"]
        let before = try Dictionary(uniqueKeysWithValues: files.map { ($0, try Data(contentsOf: f.url($0))) })
        let recognized = try f.classify(files)
        XCTAssertEqual(recognized, Set(files.filter { $0.hasPrefix(".fusion-agent-recovery-") }.map { Data($0.utf8) }))
        for (path, bytes) in before { XCTAssertEqual(try Data(contentsOf: f.url(path)), bytes) }
        // A later user edit does not invalidate the retained recovery format.
        try Data("later user content".utf8).write(to: f.url("script.sh"))
        XCTAssertEqual(try f.classify(files), recognized)
        XCTAssertEqual(f.budget.snapshot().reservations, 0)
        XCTAssertGreaterThanOrEqual(fcntl(f.fd, F_GETFD), 0)
    }

    func testNestedGrantedRootRecognizesOnlyItsOwnSiblingLock() async throws {
        let f = try Fixture(); defer { f.close() }
        try FileManager.default.createDirectory(at: f.url("nested"), withIntermediateDirectories: false)
        let journal = try await f.writeJournal(parent: "nested")
        try f.privateWrite(f.lock, Data())
        let files = f.paths(journal) + ["nested/" + f.lock, f.lock, "nested/new.txt"]
        XCTAssertEqual(try f.classify(files), Set((f.paths(journal) + ["nested/" + f.lock]).map { Data($0.utf8) }))
    }

    func testMalformedUnexpectedIncompleteAndLooseMetadataStayOrdinary() async throws {
        for change in ["extra", "invalidJSON", "duplicateKey", "wrongVersion", "missingVerified", "directoryMode", "intentMode", "oversize"] {
            let f = try Fixture(); defer { f.close() }
            let journal = try await f.writeJournal()
            switch change {
            case "extra": try f.privateWrite(journal + "/user-notes.txt", Data("keep me".utf8))
            case "invalidJSON": try f.privateWrite(journal + "/intent.json", Data("{}".utf8))
            case "duplicateKey": try f.privateWrite(journal + "/verified.json", Data("{\"verified\":true,\"verified\":true}".utf8))
            case "wrongVersion":
                let bytes = try Data(contentsOf: f.url(journal + "/intent.json"))
                var object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                object["version"] = 2
                try f.privateWrite(journal + "/intent.json", JSONSerialization.data(withJSONObject: object))
            case "missingVerified": try FileManager.default.removeItem(at: f.url(journal + "/verified.json"))
            case "directoryMode": XCTAssertEqual(chmod(f.url(journal).path, 0o755), 0)
            case "intentMode": XCTAssertEqual(chmod(f.url(journal + "/intent.json").path, 0o644), 0)
            case "oversize": try f.privateWrite(journal + "/intent.json", Data(repeating: 65, count: 8193))
            default: XCTFail("Unknown fixture")
            }
            XCTAssertTrue(try f.classify(f.paths(journal) + [f.lock]).isEmpty, change)
            XCTAssertEqual(f.budget.snapshot().reservations, 0, change)
        }
    }

    func testActualInterruptedJournalRemainsOrdinary() async throws {
        let f = try Fixture(); defer { f.close() }
        let host = try NativeAgentWorkspaceHost(rootURL: f.root, allowsEditing: true, mutationCheckpoint: {
            if case .beforeCommit = $0 { throw CancellationError() }
        })
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "createFile", arguments: .init(path: "new.txt", text: "new\n"))
        let review = try await host.prepareMutation(call)
        let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertFalse(result.success)
        let journal = ".fusion-agent-recovery-" + review.id.uuidString.lowercased()
        XCTAssertTrue(try f.classify([journal + "/intent.json", journal + "/proposed", f.lock]).isEmpty)
    }

    func testWrongSnapshotHashCannotClassifyReplacement() async throws {
        let f = try Fixture(); defer { f.close() }
        let journal = try await f.writeJournal(old: "old\n")
        try f.privateWrite(journal + "/proposed", Data("unrelated user content".utf8))
        XCTAssertTrue(try f.classify(f.paths(journal, replacement: true) + [f.lock]).isEmpty)
    }

    func testTrackedEvidenceNeverClassifiesOrCorroboratesLock() async throws {
        let f = try Fixture(); defer { f.close() }
        let journal = try await f.writeJournal()
        XCTAssertTrue(try f.classify(f.paths(journal) + [f.lock], tracked: [journal + "/intent.json"]).isEmpty)
        // A tracked lock remains actionable even beside recognized metadata.
        XCTAssertEqual(try f.classify(f.paths(journal) + [f.lock], tracked: [f.lock]), Set(f.paths(journal).map { Data($0.utf8) }))
    }

    func testNamingCollisionsAndStandaloneLockRemainOrdinary() throws {
        let f = try Fixture(); defer { f.close() }
        try f.privateWrite(f.lock, Data())
        let names = [".fusion-agent-recovery-not-a-uuid", ".fusion-agent-recovery-" + UUID().uuidString]
        for name in names {
            try FileManager.default.createDirectory(at: f.url(name), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try f.privateWrite(name + "/intent.json", Data("user document".utf8))
        }
        XCTAssertTrue(try f.classify(names.map { $0 + "/intent.json" } + [f.lock]).isEmpty)
    }

    func testExactV1ReplicaIsRecognizedFormatNotAuthenticatedOwnership() async throws {
        let original = try Fixture(); defer { original.close() }
        let replica = try Fixture(); defer { replica.close() }
        let archived = try await original.writeJournal()
        let journal = original.url(archived).lastPathComponent
        try FileManager.default.copyItem(at: original.url(archived), to: replica.url(journal))
        // v1 carries no root/inode provenance. An intentional exact copy matches
        // the format; recognition must never grant deletion/restoration authority.
        XCTAssertEqual(try replica.classify(replica.paths(journal)), Set(replica.paths(journal).map { Data($0.utf8) }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: replica.url(journal).path))
    }

    func testSymlinkHardlinkFIFOAndSymlinkAncestorRemainOrdinary() async throws {
        for change in ["symlink", "hardlink", "fifo", "journalLink", "ancestorLink"] {
            let f = try Fixture(); defer { f.close() }
            let nested = change == "ancestorLink"
            if nested { try FileManager.default.createDirectory(at: f.url("nested"), withIntermediateDirectories: false) }
            let journal = try await f.writeJournal(parent: nested ? "nested" : "")
            let intent = f.url(journal + "/intent.json")
            if change == "journalLink" {
                try FileManager.default.moveItem(at: f.url(journal), to: f.url("saved"))
                try FileManager.default.createSymbolicLink(at: f.url(journal), withDestinationURL: f.url("saved"))
            } else if nested {
                try FileManager.default.moveItem(at: f.url("nested"), to: f.url("saved"))
                try FileManager.default.createSymbolicLink(at: f.url("nested"), withDestinationURL: f.url("saved"))
            } else if change == "hardlink" {
                try FileManager.default.linkItem(at: intent, to: f.url("other"))
            } else {
                try FileManager.default.moveItem(at: intent, to: f.url("other"))
                if change == "fifo" { XCTAssertEqual(mkfifo(intent.path, 0o600), 0) }
                else { try FileManager.default.createSymbolicLink(at: intent, withDestinationURL: f.url("other")) }
            }
            XCTAssertTrue(try f.classify(f.paths(journal) + [nested ? "nested/" + f.lock : f.lock]).isEmpty, change)
            XCTAssertEqual(f.budget.snapshot().reservations, 0)
        }
    }

    func testNativeStageTargetCannotBeCrowdedOutByMalformedLookalikes() async throws {
        let f = try Fixture(); defer { f.close() }
        let journal = try await f.writeJournal()
        let fake = (0..<128).map { _ in ".fusion-agent-recovery-" + UUID().uuidString.lowercased() + "/intent.json" }
        let target = journal + "/intent.json"
        let paths = fake + f.paths(journal) + [f.lock]
        var wire = Data("# branch.oid (initial)\0# branch.head main\0".utf8)
        for path in paths { wire.append(Data(("? " + path + "\0").utf8)) }
        let status = try GitStatusParser.parse(wire)
        let recognized = try NativeGitRecoveryMetadata(budget: f.budget).classify(root: f.fd,
            expectedRoot: f.identity, status: status, prioritizing: Data(target.utf8), check: {})
        XCTAssertTrue(recognized.contains(Data(target.utf8)))
        XCTAssertEqual(f.budget.snapshot().reservations, 0)
    }

    func testCallerCancellationAndDeadlineErrorPropagateAndReleaseDescriptors() async throws {
        let f = try Fixture(); defer { f.close() }
        let journal = try await f.writeJournal()
        enum Stop: Error { case deadline }
        var count = 0
        XCTAssertThrowsError(try f.classify(f.paths(journal) + [f.lock], check: {
            count += 1
            if count == 9 { throw Stop.deadline }
        })) { XCTAssertTrue($0 is Stop) }
        XCTAssertEqual(f.budget.snapshot().reservations, 0)
        XCTAssertThrowsError(try f.classify(f.paths(journal), check: { throw CancellationError() })) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertGreaterThanOrEqual(fcntl(f.fd, F_GETFD), 0)
    }

    private final class Fixture {
        let root: URL, fd: Int32, identity: ProjectFileIdentity
        let budget = ProjectResourceBudget()
        let lock = ".fusion-agent-recovery-lock"
        init() throws {
            root = URL(fileURLWithPath: "/private/tmp/FusionGitRecoveryMetadata-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
            identity = try ProjectDescriptorIdentity.read(fd).fileIdentity
        }
        func close() { Darwin.close(fd); try? FileManager.default.removeItem(at: root) }
        func url(_ path: String) -> URL { root.appendingPathComponent(path) }
        func paths(_ journal: String, replacement: Bool = false) -> [String] {
            (["intent.json", "verified.json"] + (replacement ? ["original", "proposed"] : [])).map { journal + "/" + $0 }
        }
        func privateWrite(_ path: String, _ bytes: Data) throws {
            try bytes.write(to: url(path))
            guard chmod(url(path).path, 0o600) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        func writeJournal(parent: String = "", path: String = "new.txt", old: String? = nil,
                          mode: mode_t = 0o600, edit: Bool = false) async throws -> String {
            let base = parent.isEmpty ? "" : parent + "/"
            if let old {
                try privateWrite(base + path, Data(old.utf8))
                guard chmod(url(base + path).path, mode) == 0 else { throw CocoaError(.fileWriteUnknown) }
            }
            let host = try NativeAgentWorkspaceHost(rootURL: parent.isEmpty ? root : url(parent), allowsEditing: true)
            let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
                toolName: edit ? "editFile" : old == nil ? "createFile" : "replaceFile",
                arguments: .init(path: path, text: edit ? nil : "new\n", expectedHash: old.map {
                    SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined()
                }, oldText: edit ? old : nil, newText: edit ? "new\n" : nil))
            let review = try await host.prepareMutation(call)
            let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
            XCTAssertTrue(result.success, result.output)
            let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            return base + (try XCTUnwrap(receipt["recoveryPath"] as? String))
        }
        func classify(_ paths: [String], tracked: Set<String> = [], check: () throws -> Void = {}) throws -> Set<Data> {
            var porcelain = "# branch.oid (initial)\0# branch.head main\0"
            for path in paths {
                if tracked.contains(path) {
                    let oid = String(repeating: "0", count: 40)
                    porcelain += "1 .M N... 100644 100644 100644 \(oid) \(oid) \(path)\0"
                } else { porcelain += "? \(path)\0" }
            }
            let status = try GitStatusParser.parse(Data(porcelain.utf8))
            return try NativeGitRecoveryMetadata(budget: budget).classify(root: fd, expectedRoot: identity, status: status, check: check)
        }
    }
}

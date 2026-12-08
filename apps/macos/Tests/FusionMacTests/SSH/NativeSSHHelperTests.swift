import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeSSHHelperTests: XCTestCase {
    func testProbeAllowsOnlyExactLinuxArchNames() throws {
        XCTAssertEqual(try NativeSSHHelperArchitecture.detected(in: Data("Linux aarch64\n".utf8)), .arm64)
        XCTAssertEqual(try NativeSSHHelperArchitecture.detected(in: Data("Linux x86_64\n".utf8)), .amd64)
        for unsupported in ["Darwin arm64\n", "Linux ppc64le\n", "Linux aarch64\nextra", "Linux aarch64"] {
            XCTAssertThrowsError(try NativeSSHHelperArchitecture.detected(in: Data(unsupported.utf8))) {
                XCTAssertEqual($0 as? NativeSSHHelperError, .unsupportedArchitecture)
            }
        }
    }

    func testRootAndPathValidationRefuseAbsoluteTraversalAndControls() {
        XCTAssertTrue(NativeSSHHelperWire.validRoot("/home/owned fixture/a'quote"))
        for root in ["/", "relative", "/root/../elsewhere", "/root//elsewhere", "/root/fixture/"] {
            XCTAssertFalse(NativeSSHHelperWire.validRoot(root))
        }
        for path in ["../etc", "/etc/secret", "parent/./child", "parent//child", "hidden\u{0}item"] {
            XCTAssertFalse(NativeSSHHelperWire.validRelative(path, allowEmpty: true))
        }
    }

    func testLoginShellReceivesOneLineWithBoundedOpaqueArguments() throws {
        let component = String(repeating: "'", count: 255)
        let root = "/" + component + "/" + component
        XCTAssertTrue(NativeSSHHelperWire.validRoot(root))
        let pin = try NativeSSHHelperPin(architecture: .arm64, bytes: 1000, digest: String(repeating: "a", count: 64))
        let commands: [NativeSSHHelperCommand] = [.probe, .status(pin), .install(pin, replacing: false),
            .install(pin, replacing: true), .launch(pin, root: root), .uninstall(pin),
            .terminal(pin, .start), .terminal(pin, .list),
            .terminal(pin, .attach(String(repeating: "ab", count: 16), UInt64.max)),
            .terminal(pin, .close(String(repeating: "ab", count: 16)))]
        for command in commands.map(\.argument) {
            XCTAssertFalse(command.contains(where: \.isNewline))
            XCTAssertFalse(command.contains(root))
            XCTAssertLessThanOrEqual(command.utf8.count, 4096)
        }
    }

    func testStartupFailuresAreSpecificAndPreserveHostKeyRefusal() throws {
        let marker = Data((NativeSSHHelperCommand.bootstrapMarker + "\n").utf8)
        for (exit, expected) in [(45, NativeSSHHelperError.openat2Unavailable), (46, .procUnavailable),
                                 (47, .loginShellUnsupported)] as [(Int32, NativeSSHHelperError)] {
            XCTAssertThrowsError(try NativeSSHHelper.requireSuccess(exit: exit, stderr: marker,
                otherwise: .handshake, bootstrap: true)) {
                XCTAssertEqual($0 as? NativeSSHHelperError, expected)
                XCTAssertNotEqual(expected.errorDescription, NativeSSHHelperError.handshake.errorDescription)
            }
        }
        for exit: Int32 in [0, 1, 2, 126, 127] {
            XCTAssertThrowsError(try NativeSSHHelper.requireSuccess(exit: exit, stderr: Data(),
                otherwise: .handshake, bootstrap: true)) {
                XCTAssertEqual($0 as? NativeSSHHelperError, .loginShellUnsupported)
            }
        }
        let sshError = Data("WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!\n".utf8)
        XCTAssertThrowsError(try NativeSSHHelper.requireSuccess(exit: 255, stderr: sshError,
            otherwise: .handshake, bootstrap: true)) {
            XCTAssertEqual($0 as? NativeSSHFailure, .hostKeyChanged)
        }
    }

    func testHandshakeBindsIDVersionArchitectureCapabilitiesAndRoot() throws {
        let root = "/private/fixture"
        let good: [String: Any] = ["version": 3, "build": "1.5.0", "arch": "arm64", "root": root,
            "capabilities": ["list", "stat", "read", "write", "trash", "checkpoints", "transactions", "gitConflict"], "maxFrame": 65_536,
            "maxRead": 32_768, "maxFile": 4_194_304]
        func frame(_ fields: [String: Any], id: UInt8 = 1) throws -> Data {
            Data([0, 0, 0, 0, id]) + (try JSONSerialization.data(withJSONObject: fields))
        }
        try NativeSSHHelperWire.validateHello(frame(good), root: root, architecture: .arm64)
        for (key, value) in [("version", 1), ("version", 2), ("build", "1.0.0"), ("build", "1.1.0"), ("build", "1.2.0"), ("arch", "amd64"), ("root", "/elsewhere"),
                             ("capabilities", ["list", "stat", "read", "write"]), ("maxRead", 65_536),
                             ("maxFile", 4_194_305)] as [(String, Any)] {
            var changed = good
            changed[key] = value
            XCTAssertThrowsError(try NativeSSHHelperWire.validateHello(frame(changed), root: root, architecture: .arm64)) {
                XCTAssertEqual($0 as? NativeSSHHelperError, .handshake)
            }
        }
        XCTAssertThrowsError(try NativeSSHHelperWire.validateHello(frame(good, id: 2), root: root, architecture: .arm64))
    }

    func testPurgedUndoHasItsOwnDefinitiveRefusal() throws {
        let frame = Data([11, 0, 0, 0, 2]) + Data("{}".utf8)
        XCTAssertThrowsError(try NativeSSHHelperWire.decode(NativeSSHHelperWire.Empty.self, frame: frame, id: 2)) {
            XCTAssertEqual($0 as? NativeSSHHelperError, .noLongerUndoable)
            XCTAssertEqual($0.localizedDescription, "No longer undoable")
        }
    }

    func testPinnedPreviousHelperKeepsOnlyPerFileOperations() throws {
        let pin = try NativeSSHHelperPin.previous(for: .arm64)
        XCTAssertFalse(pin.supportsGroupedEdits)
        XCTAssertEqual(pin.destination, "~/.fusion-remote-helper/v1.4.2/arm64/fusion-remote-helper")
        XCTAssertEqual(pin.bytes, 3_407_996)
        let root = "/fixture/project"
        let body: [String: Any] = ["version": 3, "build": "1.4.2", "arch": "arm64", "root": root,
            "capabilities": ["list", "stat", "read", "write", "trash", "checkpoints"], "maxFrame": 65_536,
            "maxRead": 32_768, "maxFile": 4_194_304]
        let frame = Data([0, 0, 0, 0, 1]) + (try JSONSerialization.data(withJSONObject: body))
        XCTAssertEqual(try NativeSSHHelperWire.validateHello(frame, root: root, architecture: .arm64,
            build: pin.releaseVersion), .arm64)
        XCTAssertThrowsError(try NativeSSHHelperWire.validateHello(frame, root: root, architecture: .arm64))
    }

    func testGitConflictWireUsesOnlySelectedPathAndSavedRevision() throws {
        let path = "Sources/conflicted.swift"
        let revision = String(repeating: "a", count: 64)
        let observation = try NativeSSHHelperWire.frame(.gitConflict, id: 2, payload: ["path": path])
        let resolution = try NativeSSHHelperWire.frame(.gitResolve, id: 3,
                                                        payload: ["path": path, "expected": revision])
        XCTAssertEqual(observation.first, 47)
        XCTAssertEqual(resolution.first, 45)
        XCTAssertTrue(String(decoding: resolution.dropFirst(5), as: UTF8.self).contains(revision))
    }

    func testChunkedReadValidatesTotalOffsetStableRevisionAndDigest() async throws {
        typealias Wire = NativeSSHHelperWire
        let input = Data(repeating: 0x61, count: Wire.maxFile)
        let digest = NativeSSHHelperRelease.digest(input)
        let revision = String(repeating: "b", count: 64)
        let entry = Wire.Entry(name: "note.txt", kind: .file, size: Int64(input.count), mode: 0o600, mtime: 0)
        func chunk(_ offset: Int, advertisedOffset: Int? = nil, revision: String = revision,
                   digest: String = digest) -> Wire.ReadChunk {
            Wire.ReadChunk(entry: entry, data: input.subdata(in: offset..<(offset + Wire.maxRead)),
                           sha256: digest, revision: revision, offset: advertisedOffset ?? offset, total: input.count)
        }
        var offsets = [Int]()
        let read = try await Wire.collectRead { offset in
            offsets.append(offset)
            return chunk(offset)
        }
        XCTAssertEqual(read.data, input)
        XCTAssertEqual(read.revision, revision)
        XCTAssertEqual(offsets, Array(stride(from: 0, to: Wire.maxFile, by: Wire.maxRead)))
        await expect(.invalidResponse) {
            _ = try await Wire.collectRead { offset in chunk(offset, advertisedOffset: offset + 1) }
        }
        await expect(.invalidResponse) {
            _ = try await Wire.collectRead { offset in
                chunk(offset, revision: offset == 0 ? revision : String(repeating: "f", count: 64))
            }
        }
        await expect(.invalidResponse) {
            _ = try await Wire.collectRead { offset in chunk(offset, digest: revision) }
        }
    }

    func testWorstCaseBase64ChunkFitsTheWireAndReceiptsAreChecked() throws {
        typealias Wire = NativeSSHHelperWire
        let data = Data(repeating: 0xff, count: Wire.maxRead)
        let frame = try Wire.frame(.writeChunk, id: 3, payload: ["data": data.base64EncodedString()])
        XCTAssertLessThan(frame.count, Wire.maxFrame)
        XCTAssertEqual(frame.first, 6)
        let revision = String(repeating: "a", count: 64)
        let recoveryId = String(repeating: "b", count: 32)
        XCTAssertNoThrow(try Wire.WriteReceipt(outcome: .saved, recoveryId: nil, revision: revision)
            .validate(expected: Wire.missingRevision))
        XCTAssertThrowsError(try Wire.WriteReceipt(outcome: .displaced, recoveryId: nil, revision: revision)
            .validate(expected: revision))
        XCTAssertNoThrow(try Wire.WriteReceipt(outcome: .displaced, recoveryId: recoveryId, revision: revision)
            .validate(expected: revision))
        XCTAssertThrowsError(try Wire.WriteReceipt(outcome: .saved, recoveryId: recoveryId, revision: revision)
            .validate(expected: Wire.missingRevision))
    }

    func testCheckpointWireRefusesEscapingPathsDuplicateIDsAndContradictoryRevisions() throws {
        typealias Wire = NativeSSHHelperWire
        let id = String(repeating: "a", count: 32)
        let rev = String(repeating: "b", count: 64)
        let entry = Wire.CheckpointEntry(id: id, path: "notes/report", destination: nil,
                                         kind: .file, action: .save, state: .committed, recoveryId: nil)
        XCTAssertTrue(Wire.CheckpointList(entries: [entry], limit: 16).valid)
        XCTAssertFalse(Wire.CheckpointList(entries: [entry, entry], limit: 16).valid)
        XCTAssertFalse(Wire.CheckpointList(entries: [entry], limit: 64).valid)
        for bad in ["../outside", "/outside", ".fusion-trash/inode"] {
            XCTAssertFalse(Wire.CheckpointEntry(id: id, path: bad, destination: nil, kind: .file,
                                               action: .save, state: .committed, recoveryId: nil).valid)
            XCTAssertFalse(Wire.CheckpointEntry(id: id, path: "note", destination: bad, kind: .file,
                                               action: .rename, state: .committed, recoveryId: nil).valid)
        }
        let contradictory = Wire.CheckpointMetadata(entry: entry, beforeRevision: Wire.missingRevision,
                                                    postRevision: rev, currentRevision: rev, beforeExists: true,
                                                    currentExists: true, conflict: false)
        XCTAssertThrowsError(try contradictory.validate(id: id))
        let wrongRevision = Wire.CheckpointMetadata(entry: entry, beforeRevision: rev,
            postRevision: rev, currentRevision: Wire.missingRevision, beforeExists: true,
            currentExists: false, conflict: false)
        XCTAssertThrowsError(try wrongRevision.validate(id: id))
        let refused = Data([10, 0, 0, 0, 2]) + Data("{}".utf8)
        XCTAssertThrowsError(try Wire.decode(Wire.Empty.self, frame: refused, id: 2)) {
            XCTAssertEqual($0 as? NativeSSHHelperError, .checkpointReferenced)
        }
    }

    func testReleaseRefusesWrongBytesOrMissingArchitecture() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let content = Data("owned artifact".utf8)
        let digest = NativeSSHHelperRelease.digest(content)
        let artifact: [String: Any] = ["bytes": content.count, "sha256": digest]
        let manifest = folder.appendingPathComponent("pins.json")
        let helper = folder.appendingPathComponent("fusion-remote-helper-arm64")
        let release = try NativeSSHHelperRelease(directory: folder)
        func writeManifest(_ artifacts: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: ["version": NativeSSHHelperPin.version, "artifacts": artifacts])
            try data.write(to: manifest)
        }
        try writeManifest(["arm64": artifact])
        XCTAssertThrowsError(try release.pin(for: .arm64))
        try writeManifest(["amd64": artifact, "arm64": artifact])
        let pin = try release.pin(for: .arm64)
        try content.write(to: helper)
        XCTAssertEqual(try release.bytes(for: pin), content)
        try Data("wrong artifact".utf8).write(to: helper)
        XCTAssertThrowsError(try release.bytes(for: pin))
    }

    func testUpgradeBrowseWriteConflictsTrashAndUninstallOverPinnedLinuxSSH() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let key = env["FUSION_HELPER_QA_KEY"], let port = env["FUSION_HELPER_QA_PORT"].flatMap(Int.init),
              let expectedFingerprint = env["FUSION_HELPER_QA_FINGERPRINT"],
              let artifacts = env["FUSION_HELPER_QA_ARTIFACTS"], key.hasPrefix("/private/tmp/fusion-62e-sshd."),
              artifacts.hasPrefix("/private/tmp/fusion-") else {
            throw XCTSkip("Enable only with an owned Linux loopback fixture and release artifacts.")
        }
        let sessions = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: sessions) }
        let authentication = try NativeSSHStore.keyFile(URL(fileURLWithPath: key))
        var host = NativeSSHHost(name: "Owned 62E fixture", hostname: "127.0.0.1", port: port, user: "fusionregress",
                                 authentication: authentication)
        let observed = try await NativeSSHTransport.observe(host: host, sessionsDirectory: sessions)
        guard observed.fingerprint == expectedFingerprint else {
            XCTFail("Owned fixture fingerprint changed")
            return
        }
        host.pin = observed
        let helper = NativeSSHHelper(host: host, agentSocket: nil, sessionsDirectory: sessions,
                                     releaseDirectory: URL(fileURLWithPath: artifacts, isDirectory: true))
        let root = "/home/fusionregress/project"
        let pin = try await helper.pin()
        let missing = try await helper.status(pin: pin)
        XCTAssertEqual(missing, .updateRequired)
        await expect(.updateRequired) { _ = try await helper.list(pin: pin, root: root, path: "") }
        let fallback = NativeSSHSFTPReadOnly(host: host, agentSocket: nil, sessionsDirectory: sessions)
        let fallbackPage = try await fallback.list(root: root, path: "", cursor: nil)
        XCTAssertTrue(fallbackPage.entries.contains { $0.name == "outside-link" && $0.kind == .symlink })
        let fallbackRead = try await fallback.read(root: root, path: "hello.txt")
        XCTAssertFalse(fallbackRead.data.isEmpty)
        await expect(.pathRefused) { _ = try await fallback.read(root: root, path: "outside-link") }
        let wrongArch = try NativeSSHHelperPin(architecture: pin.architecture == .arm64 ? .amd64 : .arm64,
                                                bytes: pin.bytes, digest: pin.digest)
        await expect(.unsupportedArchitecture) { _ = try await helper.status(pin: wrongArch) }
        try await helper.install(pin: pin, replacing: false)
        do {
            let installed = try await helper.status(pin: pin)
            XCTAssertEqual(installed, .installed)
            let page = try await helper.list(pin: pin, root: root, path: "")
            XCTAssertTrue(page.entries.contains { $0.name == "outside-link" && $0.kind == .symlink })
            let paged = try await helper.list(pin: pin, root: root + "/page's fixture", path: "")
            XCTAssertEqual(paged.entries.count, 40)
            XCTAssertNil(paged.nextCursor)
            let read = try await helper.read(pin: pin, root: root, path: "nested/note.txt")
            XCTAssertFalse(read.data.isEmpty)
            XCTAssertNotNil(read.revision)
            await expect(.pathRefused) { _ = try await helper.read(pin: pin, root: root, path: "outside-link") }
            await expect(.pathRefused) { _ = try await helper.read(pin: pin, root: root, path: "../outside.txt") }
            await expect(.pathRefused) { _ = try await helper.read(pin: pin, root: root, path: "/home/fusionregress/outside.txt") }
            let wrongHash = try NativeSSHHelperPin(architecture: pin.architecture, bytes: pin.bytes,
                                                    digest: String(repeating: "0", count: 64))
            let mismatch = try await helper.status(pin: wrongHash)
            XCTAssertEqual(mismatch, .mismatch)
            await expect(.mismatch) { _ = try await helper.list(pin: wrongHash, root: root, path: "") }
            await expect(.handshake) { _ = try await helper.list(pin: pin, root: root + "/missing", path: "") }
            try await exerciseWrites(helper, pin: pin, root: root)
        } catch {
            try? await helper.uninstall(pin: pin)
            throw error
        }
        try await helper.uninstall(pin: pin)
        let uninstalled = try await helper.status(pin: pin)
        XCTAssertEqual(uninstalled, .updateRequired)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: sessions.path), [])
    }

    private func exerciseWrites(_ helper: NativeSSHHelper, pin: NativeSSHHelperPin, root: String) async throws {
        typealias Wire = NativeSSHHelperWire
        let directory = "transport-test-" + UUID().uuidString.lowercased()
        try await helper.create(pin: pin, root: root, path: directory, kind: .directory)
        let workspace = root + "/" + directory
        let note = "note.txt"
        let neighbor = "neighbor.txt"
        try await helper.create(pin: pin, root: workspace, path: note, kind: .file)
        let original = try await helper.read(pin: pin, root: workspace, path: note)
        let initial = try XCTUnwrap(original.revision)
        let data = Data(repeating: 0x61, count: Wire.maxRead + 17)
        let saved = try await helper.write(pin: pin, root: workspace, path: note, expected: initial, data: data)
        XCTAssertEqual(saved.outcome, .saved)
        let kept = try await helper.readRecovery(pin: pin, root: workspace, id: XCTUnwrap(saved.recoveryId))
        XCTAssertEqual(kept.data, Data())
        let savedReadback = try await helper.read(pin: pin, root: workspace, path: note)
        XCTAssertEqual(savedReadback.revision, saved.revision)
        XCTAssertEqual(savedReadback.data, data)
        let checkpointList = try await helper.checkpoints(pin: pin, root: workspace)
        let checkpoint = try XCTUnwrap(checkpointList.entries.first { $0.action == .save && $0.path == note })
        let preview = try await helper.checkpointPreview(pin: pin, root: workspace, id: checkpoint.id)
        XCTAssertEqual(preview.before?.data, Data())
        XCTAssertEqual(preview.current?.data, data)
        let draftFolder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: draftFolder) }
        let drafts = NativeSSHRemoteDraftStore(directory: draftFolder)
        let key = try NativeSSHRemoteDraftStore.Key(hostID: UUID(), root: workspace, path: note)
        let draft = try drafts.save(key, expected: saved.revision, bytes: Data("private fixture draft".utf8), replacing: nil)
        let undoID = try await helper.rollbackCheckpoint(pin: pin, root: workspace, preview: preview)
        XCTAssertEqual(try drafts.load(key), draft)
        let rolledBack = try await helper.read(pin: pin, root: workspace, path: note)
        XCTAssertEqual(rolledBack.data, Data())
        let undo = try await helper.checkpointPreview(pin: pin, root: workspace, id: undoID)
        _ = try await helper.rollbackCheckpoint(pin: pin, root: workspace, preview: undo)
        let edited = try await helper.read(pin: pin, root: workspace, path: note)
        XCTAssertNotNil(edited.revision)
        XCTAssertEqual(edited.data, data)
        await expect(.conflict) {
            _ = try await helper.write(pin: pin, root: workspace, path: note, expected: initial, data: Data())
        }
        let copy = try await helper.write(pin: pin, root: workspace, path: neighbor,
                                          expected: Wire.missingRevision, data: Data("new".utf8))
        XCTAssertNil(copy.recoveryId)
        await expect(.conflict) {
            _ = try await helper.write(pin: pin, root: workspace, path: neighbor,
                                       expected: Wire.missingRevision, data: Data())
        }
        await expect(.conflict) {
            try await helper.rename(pin: pin, root: workspace, path: note, destination: neighbor)
        }
        let trashId = try await helper.moveToTrash(pin: pin, root: workspace, path: note)
        try await helper.create(pin: pin, root: workspace, path: note, kind: .file)
        await expect(.conflict) { try await helper.restore(pin: pin, root: workspace, id: trashId) }
        try await helper.rename(pin: pin, root: workspace, path: note, destination: "restored-neighbor.txt")
        try await helper.restore(pin: pin, root: workspace, id: trashId)
        let restored = try await helper.read(pin: pin, root: workspace, path: note)
        XCTAssertEqual(restored.data, data)
        _ = try await helper.moveToTrash(pin: pin, root: workspace, path: note)
        let trash = try await helper.trash(pin: pin, root: workspace)
        XCTAssertEqual(Set(trash.map(\.reason)), ["deleted", "displaced"])
        await expect(.checkpointReferenced) {
            _ = try await helper.emptyTrash(pin: pin, root: workspace, ids: trash.map(\.id))
        }
        let retained = try await helper.checkpoints(pin: pin, root: workspace)
        for entry in retained.entries where entry.recoveryId != nil {
            try await helper.purgeCheckpoint(pin: pin, root: workspace, id: entry.id)
        }
        let count = try await helper.emptyTrash(pin: pin, root: workspace, ids: trash.map(\.id))
        XCTAssertEqual(count, trash.count)
    }

    private func temporaryFolder() throws -> URL {
        let folder = URL(fileURLWithPath: "/private/tmp/fusion-helper-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return folder
    }

    private func expect(_ expected: NativeSSHHelperError, _ action: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do { try await action(); XCTFail("Expected helper refusal", file: file, line: line) }
        catch { XCTAssertEqual(error as? NativeSSHHelperError, expected, file: file, line: line) }
    }
}

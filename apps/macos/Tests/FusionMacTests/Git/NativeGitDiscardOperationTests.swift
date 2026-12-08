import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeGitDiscardOperationTests: XCTestCase {
    func testRestoresExactStagedBytesAndModeWithoutChangingIndexOrHead() throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let file = fixture.root.appendingPathComponent("file.bin")
        let committed = Data("committed\n".utf8)
        let staged = Data([0, 1, 2, 255, 10])
        try committed.write(to: file)
        try fixture.git("add", "--", "file.bin")
        try fixture.git("commit", "-m", "initial")
        try staged.write(to: file)
        XCTAssertEqual(chmod(file.path, 0o755), 0)
        try fixture.git("add", "--", "file.bin")
        let index = try Data(contentsOf: fixture.root.appendingPathComponent(".git/index"))
        let head = try fixture.gitOutput("rev-parse", "HEAD")
        try Data("working only\n".utf8).write(to: file)
        XCTAssertEqual(chmod(file.path, 0o600), 0)

        let selected = try fixture.observe("file.bin")
        try NativeGitDiscardOperation.restore(root: fixture.fd, expectedRoot: fixture.identity,
            path: Data("file.bin".utf8), expectedFile: selected,
            indexBytes: index, blobBytes: staged, budget: fixture.budget, check: {})

        XCTAssertEqual(try Data(contentsOf: file), staged)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent(".git/index")), index)
        XCTAssertEqual(try fixture.gitOutput("rev-parse", "HEAD"), head)
        XCTAssertEqual(try fixture.gitOutput("show", ":file.bin"), staged)
        XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
    }

    func testRestoresDeletedTrackedFileButNeverOverwritesNewUntrackedReplacement() throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let file = fixture.root.appendingPathComponent("file.txt")
        let staged = Data("stage\n".utf8)
        try staged.write(to: file)
        try fixture.git("add", "--", "file.txt")
        let index = try Data(contentsOf: fixture.root.appendingPathComponent(".git/index"))
        try FileManager.default.removeItem(at: file)
        let absent = try fixture.observe("file.txt", allowAbsent: true)
        try NativeGitDiscardOperation.restore(root: fixture.fd, expectedRoot: fixture.identity,
            path: Data("file.txt".utf8), expectedFile: absent,
            indexBytes: index, blobBytes: staged, budget: fixture.budget, check: {})
        XCTAssertEqual(try Data(contentsOf: file), staged)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)

        try FileManager.default.removeItem(at: file)
        let second = try fixture.observe("file.txt", allowAbsent: true)
        let replacement = Data("new user file".utf8)
        try replacement.write(to: file)
        XCTAssertThrowsError(try NativeGitDiscardOperation.restore(root: fixture.fd, expectedRoot: fixture.identity,
            path: Data("file.txt".utf8), expectedFile: second,
            indexBytes: index, blobBytes: staged, budget: fixture.budget, check: {}))
        XCTAssertEqual(try Data(contentsOf: file), replacement)
        XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
    }

    func testRejectsChangedFileWrongBlobAndUntrackedPathWithoutWriting() throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let file = fixture.root.appendingPathComponent("file.txt")
        let staged = Data("stage\n".utf8)
        try staged.write(to: file)
        try fixture.git("add", "--", "file.txt")
        let index = try Data(contentsOf: fixture.root.appendingPathComponent(".git/index"))
        try Data("working\n".utf8).write(to: file)
        let selected = try fixture.observe("file.txt")
        try Data("newer\n".utf8).write(to: file)
        XCTAssertThrowsError(try NativeGitDiscardOperation.restore(root: fixture.fd, expectedRoot: fixture.identity,
            path: Data("file.txt".utf8), expectedFile: selected,
            indexBytes: index, blobBytes: staged, budget: fixture.budget, check: {}))
        XCTAssertEqual(try Data(contentsOf: file), Data("newer\n".utf8))

        let current = try fixture.observe("file.txt")
        XCTAssertThrowsError(try NativeGitDiscardOperation.restore(root: fixture.fd, expectedRoot: fixture.identity,
            path: Data("file.txt".utf8), expectedFile: current,
            indexBytes: index, blobBytes: Data("wrong".utf8), budget: fixture.budget, check: {}))
        XCTAssertEqual(try Data(contentsOf: file), Data("newer\n".utf8))

        let extra = fixture.root.appendingPathComponent("extra.txt")
        try Data("keep".utf8).write(to: extra)
        let untracked = try fixture.observe("extra.txt")
        XCTAssertThrowsError(try NativeGitDiscardOperation.restore(root: fixture.fd, expectedRoot: fixture.identity,
            path: Data("extra.txt".utf8), expectedFile: untracked,
            indexBytes: index, blobBytes: staged, budget: fixture.budget, check: {}))
        XCTAssertEqual(try Data(contentsOf: extra), Data("keep".utf8))
        XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
    }

    func testReplacementAtPublicationIsRetainedForInspectionWithoutSecondSwap() throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let file = fixture.root.appendingPathComponent("file.txt")
        let parked = fixture.root.appendingPathComponent("parked-original.txt")
        let staged = Data("stage\n".utf8)
        let working = Data("working\n".utf8)
        let replacement = Data("new writer\n".utf8)
        try staged.write(to: file)
        try fixture.git("add", "--", "file.txt")
        let index = try Data(contentsOf: fixture.root.appendingPathComponent(".git/index"))
        try working.write(to: file)
        let selected = try fixture.observe("file.txt")
        var retainedName: String?

        XCTAssertThrowsError(try NativeGitDiscardOperation.restore(root: fixture.fd, expectedRoot: fixture.identity,
            path: Data("file.txt".utf8), expectedFile: selected,
            indexBytes: index, blobBytes: staged, budget: fixture.budget, check: {},
            admitPublication: { move in
                try FileManager.default.moveItem(at: file, to: parked)
                try replacement.write(to: file)
                return move()
            })) { error in
                guard let failure = error as? NativeGitDiscardOperation.Failure,
                      case .publicationUnknown(let name) = failure else {
                    XCTFail("Expected retained inspection evidence, got \(error)")
                    return
                }
                retainedName = name
            }

        let name = try XCTUnwrap(retainedName)
        XCTAssertTrue(name.hasPrefix(".fusion-discard-"))
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent(name)), replacement)
        XCTAssertEqual(try Data(contentsOf: file), staged)
        XCTAssertEqual(try Data(contentsOf: parked), working)
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent(".git/index")), index)
        XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
    }

    private final class Fixture {
        let root: URL
        let fd: Int32
        let identity: ProjectFileIdentity
        let budget = ProjectResourceBudget()
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("FusionGitDiscard-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
            fd = descriptor
            identity = try ProjectDescriptorIdentity.read(fd).fileIdentity
            try git("init", "-q")
            try git("config", "user.name", "Fixture")
            try git("config", "user.email", "fixture@example.invalid")
        }
        func observe(_ path: String, allowAbsent: Bool = false) throws -> NativeGitSelectedFileObservation.Snapshot {
            try NativeGitSelectedFileObservation(budget: budget).capture(root: fd, expectedRoot: identity,
                path: Data(path.utf8), allowAbsent: allowAbsent, check: {})
        }
        func git(_ arguments: String...) throws { _ = try gitOutput(arguments) }
        func gitOutput(_ arguments: String...) throws -> Data { try gitOutput(arguments) }
        private func gitOutput(_ arguments: [String]) throws -> Data {
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = arguments; process.currentDirectoryURL = root
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path,
                                   "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                                   "GIT_TERMINAL_PROMPT": "0"]
            let output = Pipe(); process.standardOutput = output; process.standardError = Pipe()
            try process.run(); let bytes = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
            return bytes
        }
        func close() { Darwin.close(fd); try? FileManager.default.removeItem(at: root) }
    }
}

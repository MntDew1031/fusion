import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeAgentCommandHostTests: XCTestCase {
    private var fixture: URL!
    private var root: URL!
    private let python = "/Applications/Xcode.app/Contents/Developer/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python"
    private let git = "/Applications/Xcode.app/Contents/Developer/usr/bin/git"
    private let swift = "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift"

    override func setUpWithError() throws {
        fixture = URL(fileURLWithPath: "/private/tmp/FusionCommandTests-" + UUID().uuidString)
        root = fixture.appendingPathComponent("workspace with spaces", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.trashItem(at: fixture, resultingItemURL: nil) }
    private func host() throws -> NativeAgentCommandHost {
        try .init(rootURL: root, grantID: UUID().uuidString.lowercased())
    }
    private func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    private func text(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
    private func write(_ path: String, _ value: String) throws { try Data(value.utf8).write(to: root.appendingPathComponent(path)) }
    private func decode(_ result: NativeWorkspaceToolResult) throws -> Receipt {
        try JSONDecoder().decode(Receipt.self, from: Data(result.output.utf8))
    }
    private func run(_ command: String, timeout: Int = 5, cwd: String = ".") async throws -> (NativeWorkspaceToolResult, Receipt) {
        let host = try host()
        let review = try await host.prepare(command: command, workingDirectory: cwd, timeoutSeconds: timeout)
        let result = await host.execute(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        let receipt = try decode(result)
        XCTAssertFalse(receipt.cleanupIncomplete, result.output)
        return (result, receipt)
    }
    private struct Receipt: Decodable {
        let status: String
        let output: String
        let message: String
        let exitCode: Int?
        let terminationSignal: Int?
        let launched: Bool
        let cancelled: Bool
        let timedOut: Bool
        let truncated: Bool
        let cleanupIncomplete: Bool
        let workspaceChanged: Bool
    }
    private func awaitFile(_ path: String) async throws {
        for _ in 0..<300 {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path) { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Command did not publish its disposable synchronization file.")
        throw NativeAgentCommandFailure.unavailable
    }
    private func assertNotLive(_ pid: pid_t, file: StaticString = #filePath, line: UInt = #line) {
        var info = proc_bsdinfo()
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        if result == 0, kill(pid, 0) < 0, errno == ESRCH { return }
        XCTAssertEqual(info.pbi_status, UInt32(SZOMB), "A command process is still live", file: file, line: line)
    }

    func test74VFullShellCannotReadOrWriteSyntheticRecoveryRecords() async throws {
        let recovery = ".fusion-agent-recovery-fixture"
        try FileManager.default.createDirectory(at: root.appendingPathComponent(recovery), withIntermediateDirectories: false)
        try write(recovery + "/original", "synthetic recovery")
        for command in ["cat \(quote(recovery + "/original"))", "printf changed > \(quote(recovery + "/original"))",
                        "ln \(quote(recovery + "/original")) recovery-alias", "mv \(quote(recovery)) moved-recovery"] {
            let host = try NativeAgentCommandHost(rootURL: root, grantID: UUID().uuidString.lowercased(),
                protectedPaths: .init(protectedRoots: []))
            let review = try await host.prepare(command: command, fullAccess: true)
            let result = await host.execute(reviewID: review.id, authorization: try .init(grantID: host.grantID))
            let receipt = try decode(result)
            XCTAssertTrue(receipt.launched, result.output)
            XCTAssertNotEqual(receipt.exitCode, 0, result.output)
            XCTAssertFalse(receipt.output.contains("synthetic recovery"))
        }
        XCTAssertEqual(try text(recovery + "/original"), "synthetic recovery")
    }

    func test74VFullGitAddAllSkipsPreexistingRecoveryArtifactsAndPreservesLocalExcludes() async throws {
        let gitCommand = try initializeSyntheticGit(in: root)
        let info = root.appendingPathComponent(".git/info", isDirectory: true)
        try FileManager.default.createDirectory(at: info, withIntermediateDirectories: true)
        let exclude = info.appendingPathComponent("exclude")
        let previousExcludeBytes = Data("# Synthetic local exclusions\r\nlocal-only.txt".utf8)
        try previousExcludeBytes.write(to: exclude)
        try write("ordinary.swift", "let ordinary = 1\n")
        try write("local-only.txt", "Synthetic user-excluded file\n")
        let directories = [".fusion-agent-recovery-old-one", ".fusion-agent-recovery-old-two"]
        for directory in directories {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(directory), withIntermediateDirectories: false)
            try write(directory + "/original", "Synthetic reserved recovery bytes")
        }
        try write(".fusion-agent-recovery-lock", "Synthetic reserved recovery lock")
        let commandHost = try NativeAgentCommandHost(rootURL: root, grantID: UUID().uuidString.lowercased(),
            protectedPaths: .init(protectedRoots: []))
        func execute(_ command: String) async throws -> (NativeWorkspaceToolResult, Receipt) {
            let review = try await commandHost.prepare(command: command, fullAccess: true)
            let result = await commandHost.execute(reviewID: review.id, authorization: try .init(grantID: commandHost.grantID))
            let receipt = try decode(result)
            XCTAssertTrue(receipt.launched, result.output)
            XCTAssertFalse(receipt.cleanupIncomplete, result.output)
            return (result, receipt)
        }
        let (staged, stageReceipt) = try await execute(gitCommand + " add -A")
        XCTAssertTrue(staged.success, staged.output)
        XCTAssertEqual(stageReceipt.exitCode, 0, staged.output)
        let (listed, listReceipt) = try await execute(gitCommand + " ls-files")
        XCTAssertTrue(listed.success, listed.output)
        XCTAssertEqual(listReceipt.output, "ordinary.swift\n", "Only ordinary source belongs in the Git index")
        XCTAssertTrue(try Data(contentsOf: exclude).starts(with: previousExcludeBytes),
            "Preserve every existing local exclude byte and its user-defined rule")
        for path in directories.map({ $0 + "/original" }) + [".fusion-agent-recovery-lock"] {
            let before = try text(path)
            let command = "if cat " + quote(path) + "; then exit 81; fi; if printf changed > " + quote(path) + "; then exit 82; fi; printf denied"
            let (denied, receipt) = try await execute(command)
            XCTAssertTrue(denied.success, denied.output)
            XCTAssertEqual(receipt.exitCode, 0, denied.output)
            XCTAssertFalse(receipt.output.contains(before), "Recovery bytes must remain unreadable to Full shell commands")
            XCTAssertEqual(try text(path), before, "Recovery bytes must remain immutable to Full shell commands")
        }
    }

    private func initializeSyntheticGit(in repository: URL) throws -> String {
        guard FileManager.default.isExecutableFile(atPath: git) else { throw XCTSkip("Requires installed Xcode Git") }
        let scratch = fixture.appendingPathComponent("git-home-" + UUID().uuidString, isDirectory: true)
        let template = scratch.appendingPathComponent("empty-template", isDirectory: true)
        try FileManager.default.createDirectory(at: template, withIntermediateDirectories: true)
        let environment = NativeGitReadSandbox.environment(scratch: scratch)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        process.arguments = ["init", "--initial-branch=main", "--template=" + template.path, repository.path]
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return "/usr/bin/env -i " + environment.keys.sorted().map {
            quote($0 + "=" + environment[$0]!)
        }.joined(separator: " ") + " " + quote(git)
    }

    func test74VFirstApprovedEditPreparesRecoveryExcludesAndRepeatedCommandsAreIdempotent() async throws {
        let gitCommand = try initializeSyntheticGit(in: root)
        let exclude = root.appendingPathComponent(".git/info/exclude")
        XCTAssertFalse(FileManager.default.fileExists(atPath: exclude.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".fusion-agent-recovery-") })
        let recoveryReady = expectation(description: "Ignore rule exists when first recovery is ready")
        let editor = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true,
            protectedPaths: .init(protectedRoots: []), mutationCheckpoint: { boundary in
                if case .recoveryReady = boundary {
                    let bytes = try Data(contentsOf: exclude)
                    XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains(".fusion-agent-recovery-"))
                    recoveryReady.fulfill()
                }
            })
        let review = try await editor.prepareMutation(.init(callID: UUID().uuidString.lowercased(), grantID: editor.grantID,
            toolName: "createFile", arguments: .init(path: "edited.swift", text: "let edited = true\n")))
        let edited = await editor.commitMutation(reviewID: review.id, authorization: try .init(grantID: editor.grantID))
        XCTAssertTrue(edited.success, edited.output)
        await fulfillment(of: [recoveryReady], timeout: 1)
        let installed = try Data(contentsOf: exclude)
        XCTAssertEqual(installed, Data("/.fusion-agent-recovery-*/\n/.fusion-agent-recovery-lock\n".utf8))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".fusion-agent-recovery-") })
        for _ in 0..<2 {
            let commandHost = try host()
            let commandReview = try await commandHost.prepare(command: gitCommand + " add -A && " + gitCommand + " ls-files", fullAccess: true)
            let result = await commandHost.execute(reviewID: commandReview.id, authorization: try .init(grantID: commandHost.grantID))
            let receipt = try decode(result)
            XCTAssertTrue(result.success, result.output)
            XCTAssertEqual(receipt.output, "edited.swift\n")
            XCTAssertFalse(receipt.cleanupIncomplete, result.output)
            XCTAssertEqual(try Data(contentsOf: exclude), installed, "Repeated admission must not duplicate or rewrite exclude bytes")
        }
    }

    func test74VRecoveryExcludeSymlinksLeaveOutsideFixtureUntouchedAndOrdinaryCommandsRun() async throws {
        for linkedInfo in [true, false] {
            let suffix = linkedInfo ? "info-link" : "exclude-link"
            let repository = root.appendingPathComponent(suffix, isDirectory: true)
            _ = try initializeSyntheticGit(in: repository)
            let outside = fixture.appendingPathComponent("outside-" + suffix, isDirectory: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
            let outsideExclude = outside.appendingPathComponent("exclude")
            let original = Data("# Synthetic outside bytes must not change\noutside-rule\n".utf8)
            try original.write(to: outsideExclude)
            let info = repository.appendingPathComponent(".git/info", isDirectory: true)
            let link: URL
            let destination: URL
            if linkedInfo {
                if FileManager.default.fileExists(atPath: info.path) {
                    try FileManager.default.moveItem(at: info, to: fixture.appendingPathComponent("saved-synthetic-info"))
                }
                link = info; destination = outside
            } else {
                try FileManager.default.createDirectory(at: info, withIntermediateDirectories: true)
                link = info.appendingPathComponent("exclude"); destination = outsideExclude
            }
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: destination)
            try Data().write(to: repository.appendingPathComponent(".fusion-agent-recovery-lock"))
            let commandHost = try NativeAgentCommandHost(rootURL: repository, grantID: UUID().uuidString.lowercased(),
                protectedPaths: .init(protectedRoots: []))
            let review = try await commandHost.prepare(command: "printf ordinary > ordinary.txt", fullAccess: true)
            let result = await commandHost.execute(reviewID: review.id, authorization: try .init(grantID: commandHost.grantID))
            let receipt = try decode(result)
            XCTAssertTrue(result.success, result.output)
            XCTAssertTrue(receipt.launched, result.output)
            XCTAssertFalse(receipt.cleanupIncomplete, result.output)
            XCTAssertEqual(try String(contentsOf: repository.appendingPathComponent("ordinary.txt"), encoding: .utf8), "ordinary")
            XCTAssertEqual(try Data(contentsOf: outsideExclude), original)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), ["exclude"])
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), destination.path)
        }
    }

    func test74VSourceSaveRecoveryFilesAreProtectedInTypedAndShellPaths() async throws {
        let path = ".fusion-source-save-v1-" + UUID().uuidString.lowercased()
        try write(path, "synthetic source-save recovery")
        let policy = NativeAgentProtectedPaths(protectedRoots: [])
        let reader = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, protectedPaths: policy)
        for requested in [path, root.appendingPathComponent(path).path] {
            let result = await reader.execute(.init(callID: UUID().uuidString.lowercased(), grantID: reader.grantID,
                toolName: "readFile", arguments: .init(path: requested)), allowOutsidePaths: true)
            XCTAssertFalse(result.success, result.output)
            do {
                _ = try await reader.prepareMutation(.init(callID: UUID().uuidString.lowercased(), grantID: reader.grantID,
                    toolName: "createFile", arguments: .init(path: requested + "-new", text: "changed")), allowOutsidePaths: true)
                XCTFail("A reserved source-save path was admitted")
            } catch { }
        }
        for command in ["cat \(quote(path))", "printf changed > \(quote(path))", "ln \(quote(path)) recovery-alias",
                        "mv \(quote(path)) moved-recovery"] {
            let host = try NativeAgentCommandHost(rootURL: root, grantID: UUID().uuidString.lowercased(), protectedPaths: policy)
            let review = try await host.prepare(command: command, fullAccess: true)
            let result = await host.execute(reviewID: review.id, authorization: try .init(grantID: host.grantID))
            let receipt = try decode(result)
            XCTAssertTrue(receipt.launched, result.output)
            XCTAssertNotEqual(receipt.exitCode, 0, result.output)
            XCTAssertFalse(receipt.output.contains("synthetic source-save recovery"))
        }
        XCTAssertEqual(try text(path), "synthetic source-save recovery")
        try write("ordinary-source-save.txt", "ordinary contents")
        let ordinaryRead = await reader.execute(.init(callID: UUID().uuidString.lowercased(), grantID: reader.grantID,
            toolName: "readFile", arguments: .init(path: "ordinary-source-save.txt")), allowOutsidePaths: true)
        XCTAssertTrue(ordinaryRead.success, ordinaryRead.output)
        let host = try NativeAgentCommandHost(rootURL: root, grantID: UUID().uuidString.lowercased(), protectedPaths: policy)
        let review = try await host.prepare(command: "printf changed > ordinary-source-save.txt", fullAccess: true)
        let result = await host.execute(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try text("ordinary-source-save.txt"), "changed")
    }

    func test74VFullProtectsRecoveryAncestorsButAllowsSiblingRename() async throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".fusion-agent-recovery-fixture"), withIntermediateDirectories: false)
        try write(".fusion-agent-recovery-fixture/original", "synthetic recovery")
        for source in [root!, fixture!] {
            let host = try NativeAgentCommandHost(rootURL: root, grantID: UUID().uuidString.lowercased(),
                protectedPaths: .init(protectedRoots: []))
            let review = try await host.prepare(command: "mv \(quote(source.path)) \(quote(source.path + "-moved"))", fullAccess: true)
            let result = await host.execute(reviewID: review.id, authorization: try .init(grantID: host.grantID))
            let receipt = try decode(result)
            XCTAssertTrue(receipt.launched, result.output)
            XCTAssertNotEqual(receipt.exitCode, 0, result.output)
            XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        }
        XCTAssertEqual(try text(".fusion-agent-recovery-fixture/original"), "synthetic recovery")
        let sibling = fixture.appendingPathComponent("ordinary-sibling")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
        let host = try NativeAgentCommandHost(rootURL: root, grantID: UUID().uuidString.lowercased(),
            protectedPaths: .init(protectedRoots: []))
        let review = try await host.prepare(command: "mv \(quote(sibling.path)) \(quote(sibling.path + "-moved"))", fullAccess: true)
        let result = await host.execute(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertTrue(result.success, result.output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sibling.path + "-moved"))
    }

    func test74VFullProtectsOwnedRecoveryRootAndPreservesOrdinaryFiles() async throws {
        let storage = fixture.appendingPathComponent("owned-recovery")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false)
        let record = storage.appendingPathComponent("record")
        try Data("synthetic checkpoint".utf8).write(to: record)
        let policy = NativeAgentProtectedPaths(protectedRoots: [storage], recoveryRoots: [storage])
        let reader = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, protectedPaths: policy)
        let read = await reader.execute(.init(callID: UUID().uuidString.lowercased(), grantID: reader.grantID,
            toolName: "readFile", arguments: .init(path: record.path)), allowOutsidePaths: true)
        XCTAssertFalse(read.success)
        for command in ["cat \(quote(record.path))", "printf changed > \(quote(record.path))",
                        "ln \(quote(record.path)) checkpoint-alias", "mv \(quote(storage.path)) \(quote(storage.path + "-moved"))"] {
            let host = try NativeAgentCommandHost(rootURL: root, grantID: UUID().uuidString.lowercased(), protectedPaths: policy)
            let review = try await host.prepare(command: command, fullAccess: true)
            let result = await host.execute(reviewID: review.id, authorization: try .init(grantID: host.grantID))
            let receipt = try decode(result)
            XCTAssertTrue(receipt.launched, result.output)
            XCTAssertNotEqual(receipt.exitCode, 0, result.output)
            XCTAssertFalse(receipt.output.contains("synthetic checkpoint"))
        }
        XCTAssertEqual(try String(contentsOf: record, encoding: .utf8), "synthetic checkpoint")
        let ordinary = fixture.appendingPathComponent("ordinary")
        try Data("ordinary contents".utf8).write(to: ordinary)
        let alias = fixture.appendingPathComponent("ordinary-alias")
        try FileManager.default.linkItem(at: ordinary, to: alias)
        let ordinaryRead = await reader.execute(.init(callID: UUID().uuidString.lowercased(), grantID: reader.grantID,
            toolName: "readFile", arguments: .init(path: alias.path)), allowOutsidePaths: true)
        XCTAssertTrue(ordinaryRead.success, ordinaryRead.output)
        let host = try NativeAgentCommandHost(rootURL: root, grantID: UUID().uuidString.lowercased(), protectedPaths: policy)
        let review = try await host.prepare(command: "cat \(quote(alias.path))", fullAccess: true)
        let ordinaryResult = await host.execute(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertTrue(ordinaryResult.success, ordinaryResult.output)
    }

    func testReviewDoesNotExecuteAndIsSingleUse() async throws {
        let host = try host()
        let review = try await host.prepare(command: "printf complete > created.txt")
        XCTAssertEqual(review.projectRootPath, root.path)
        XCTAssertEqual(review.workingDirectory, ".")
        XCTAssertEqual(review.timeoutSeconds, 30)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("created.txt").path))
        let result = await host.execute(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try text("created.txt"), "complete")
        let replay = try decode(await host.execute(reviewID: review.id, authorization: try .init(grantID: host.grantID)))
        XCTAssertFalse(replay.launched)
    }

    func testReviewCapturesFullRootAndNestedWorkingDirectory() async throws {
        let nested = root.appendingPathComponent("src/deep", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let first = try host()
        let review = try await first.prepare(command: "printf ready", workingDirectory: "src/deep")
        XCTAssertEqual(review.projectRootPath, root.path)
        XCTAssertEqual(review.workingDirectory, "src/deep")

        let sameBasename = fixture.appendingPathComponent("another/workspace with spaces", isDirectory: true)
        try FileManager.default.createDirectory(at: sameBasename, withIntermediateDirectories: true)
        let second = try NativeAgentCommandHost(rootURL: sameBasename, grantID: UUID().uuidString.lowercased())
        let otherReview = try await second.prepare(command: "printf ready")
        XCTAssertEqual(otherReview.projectRootPath, sameBasename.path)
        XCTAssertNotEqual(review.projectRootPath, otherReview.projectRootPath)
        XCTAssertEqual(root.lastPathComponent, sameBasename.lastPathComponent)
    }

    func testRevokedWrongAndCancelledReviewNeverLaunch() async throws {
        for mode in 0..<3 {
            let host = try host()
            let review = try await host.prepare(command: "printf bad > forbidden.txt")
            let fence = try NativeWorkspacePublicationFence(grantID: mode == 0 ? UUID().uuidString.lowercased() : host.grantID)
            if mode == 1 { fence.revoke() }
            if mode == 2 { await host.cancelPending(reviewID: review.id) }
            let receipt = try decode(await host.execute(reviewID: review.id, authorization: fence))
            XCTAssertFalse(receipt.launched)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("forbidden.txt").path))
        }
    }

    func testPinnedWorkingDirectoryAndInvalidArguments() async throws {
        let host = try host()
        for path in ["../outside", "/tmp", ".fusion-agent-recovery-a", "nested/../parent"] {
            do { _ = try await host.prepare(command: "true", workingDirectory: path); XCTFail("Accepted invalid cwd") } catch { }
        }
        for timeout in [0, 121] {
            do { _ = try await host.prepare(command: "true", timeoutSeconds: timeout); XCTFail("Accepted invalid timeout") } catch { }
        }
        do { _ = try await host.prepare(command: String(repeating: "x", count: 8193)); XCTFail("Accepted oversized command") } catch { }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("child"), withIntermediateDirectories: false)
        let review = try await host.prepare(command: "printf bad > marker", workingDirectory: "child")
        try FileManager.default.moveItem(at: root.appendingPathComponent("child"), to: root.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("child"), withIntermediateDirectories: false)
        let receipt = try decode(await host.execute(reviewID: review.id, authorization: try .init(grantID: host.grantID)))
        XCTAssertFalse(receipt.launched)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("child/marker").path))
    }

    func testDeclaredLocalWorkerTimeoutPolicyAcceptsTenMinutesOnly() async throws {
        let host = try NativeAgentCommandHost(
            rootURL: root,
            grantID: UUID().uuidString.lowercased(),
            timeoutPolicy: .declaredLocalWorkerCommand
        )
        let review = try await host.prepare(command: "true", timeoutSeconds: 600)
        XCTAssertEqual(review.timeoutSeconds, 600)
        await host.cancelPending(reviewID: review.id)
        do {
            _ = try await host.prepare(command: "true", timeoutSeconds: 601)
            XCTFail("Declared Local Worker host accepted a timeout above ten minutes")
        } catch { }
    }

    func testShellPipelineFullWritesAndRelativeWorkingDirectory() async throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("child"), withIntermediateDirectories: false)
        let (result, receipt) = try await run("printf complete | /usr/bin/tr a-z A-Z > result; cat result; printf error >&2", cwd: "child")
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try text("child/result"), "COMPLETE")
        XCTAssertEqual(receipt.output, "COMPLETEerror")
        XCTAssertEqual(receipt.exitCode, 0)
    }

    func testPersonalSymlinkAndRecoveryNamespaceDeniedRootRemains() async throws {
        let personal = fixture.appendingPathComponent("personal.txt")
        try Data("private".utf8).write(to: personal)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("escape"), withDestinationURL: personal)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".fusion-agent-recovery-test"), withIntermediateDirectories: false)
        try write(".fusion-agent-recovery-test/original", "preserved")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("nested"), withIntermediateDirectories: false)
        let command = """
        if cat \(quote(personal.path)); then exit 11; fi
        if cat escape; then exit 12; fi
        if printf bad > \(quote(personal.path)); then exit 13; fi
        if cat .fusion-agent-recovery-test/original; then exit 14; fi
        if printf bad > .fusion-agent-recovery-test/original; then exit 15; fi
        if mkdir nested/.FUSION-AGENT-RECOVERY-new; then exit 16; fi
        if mv \(quote(root.path)) "$TMPDIR/moved-root"; then exit 17; fi
        printf safe > ordinary
        """
        let (result, _) = try await run(command)
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try String(contentsOf: personal, encoding: .utf8), "private")
        XCTAssertEqual(try text(".fusion-agent-recovery-test/original"), "preserved")
        XCTAssertEqual(try text("ordinary"), "safe")
    }

    func testOrdinaryPython3RunsProjectUnittestThroughSandbox() async throws {
        guard FileManager.default.isExecutableFile(atPath: python) else { throw XCTSkip("Requires installed Xcode Python") }
        try write("test_python.py", """
        import unittest
        class Check(unittest.TestCase):
            def test_addition(self):
                self.assertEqual(2 + 3, 5)
        """)
        let (result, receipt) = try await run("python3 -m unittest -v")
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(receipt.exitCode, 0)
        XCTAssertTrue(receipt.output.contains("Ran 1 test"), receipt.output)
        XCTAssertTrue(receipt.output.contains("OK"), receipt.output)
    }

    func testBareGitUsesPrivateXcodeAliasForDiffChecks() async throws {
        guard FileManager.default.isExecutableFile(atPath: git) else { throw XCTSkip("Requires installed Xcode Git") }
        let dotGit = root.appendingPathComponent(".git", isDirectory: true)
        for directory in [dotGit, dotGit.appendingPathComponent("objects"), dotGit.appendingPathComponent("refs")] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data("[core]\nrepositoryformatversion = 0\nbare = false\n".utf8).write(to: dotGit.appendingPathComponent("config"))
        try Data("ref: refs/heads/main\n".utf8).write(to: dotGit.appendingPathComponent("HEAD"))
        let (rootResult, rootReceipt) = try await run("git diff --check")
        XCTAssertTrue(rootResult.success, rootResult.output)
        XCTAssertEqual(rootReceipt.exitCode, 0)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("nested"), withIntermediateDirectories: false)
        let (nestedResult, nestedReceipt) = try await run("git diff --check", cwd: "nested")
        XCTAssertTrue(nestedResult.success, nestedResult.output)
        XCTAssertEqual(nestedReceipt.exitCode, 0)
        try write("tracked.txt", "clean\n")
        let stage = Process()
        stage.executableURL = URL(fileURLWithPath: git)
        stage.arguments = ["-C", root.path, "add", "--", "tracked.txt"]
        try stage.run()
        stage.waitUntilExit()
        XCTAssertEqual(stage.terminationStatus, 0)
        try write("tracked.txt", "trailing space \n")
        let (invalidResult, invalidReceipt) = try await run("git diff --check")
        XCTAssertFalse(invalidResult.success)
        XCTAssertNotEqual(invalidReceipt.exitCode, 0)
        XCTAssertTrue(invalidReceipt.output.contains("trailing whitespace"), invalidReceipt.output)
    }

    func testProjectCommandProtectsGitControlsWithoutBlockingOrdinaryWrites() async throws {
        let gitRoot = root.appendingPathComponent(".git", isDirectory: true)
        let nestedGit = root.appendingPathComponent("nested/.GIT", isDirectory: true)
        for directory in [gitRoot, nestedGit] {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("hooks"),
                withIntermediateDirectories: true)
            try Data("original-config".utf8).write(to: directory.appendingPathComponent("config"))
            try Data("original-hook".utf8).write(to: directory.appendingPathComponent("hooks/pre-commit"))
        }
        try write("payload", "changed")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("config-alias"),
            withDestinationURL: gitRoot.appendingPathComponent("config"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("hooks-alias"),
            withDestinationURL: gitRoot.appendingPathComponent("hooks"))

        let command = """
        if printf changed > .git/config; then exit 41; fi
        if mv payload .git/config; then exit 42; fi
        if mv .git/config escaped-config; then exit 43; fi
        if printf changed > .git/hooks/pre-commit; then exit 44; fi
        if printf changed > .git/hooks/post-commit; then exit 45; fi
        if mv payload .git/hooks/new-hook; then exit 46; fi
        if mv .git/hooks/pre-commit escaped-hook; then exit 47; fi
        if printf changed > config-alias; then exit 48; fi
        if printf changed > hooks-alias/new-hook; then exit 49; fi
        if mv .git escaped-git; then exit 50; fi
        if printf changed > nested/.GIT/config; then exit 51; fi
        if printf changed > nested/.GIT/hooks/pre-commit; then exit 52; fi
        if mv nested/.GIT nested/escaped-git; then exit 53; fi
        printf safe > ordinary
        if printf staged > .git/index.lock; then exit 54; fi
        """
        let (result, receipt) = try await run(command)
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(receipt.exitCode, 0)
        XCTAssertEqual(try text("ordinary"), "safe")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".git/index.lock").path))
        XCTAssertEqual(try text(".git/config"), "original-config")
        XCTAssertEqual(try text(".git/hooks/pre-commit"), "original-hook")
        XCTAssertEqual(try text("nested/.GIT/config"), "original-config")
        XCTAssertEqual(try text("nested/.GIT/hooks/pre-commit"), "original-hook")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("escaped-git").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("nested/escaped-git").path))
    }

    func testProjectCommandRejectsGitMetadataRedirectBeforeLaunch() async throws {
        let actualGit = root.appendingPathComponent("actualgit", isDirectory: true)
        try FileManager.default.createDirectory(at: actualGit, withIntermediateDirectories: false)
        try Data("original".utf8).write(to: actualGit.appendingPathComponent("config"))
        let dotGit = root.appendingPathComponent(".git")
        try FileManager.default.createSymbolicLink(at: dotGit, withDestinationURL: actualGit)
        do {
            _ = try await run("printf changed > .git/config; printf launched > marker")
            XCTFail("A linked Git metadata boundary reached execution")
        } catch { }
        XCTAssertEqual(try String(contentsOf: actualGit.appendingPathComponent("config"), encoding: .utf8), "original")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("marker").path))

        try FileManager.default.removeItem(at: dotGit)
        try Data("gitdir: actualgit\n".utf8).write(to: dotGit)
        let (fileResult, fileReceipt) = try await run("printf changed > actualgit/config; printf launched > marker")
        XCTAssertFalse(fileResult.success)
        XCTAssertFalse(fileReceipt.launched)
        XCTAssertEqual(fileReceipt.message, "Command access cannot verify this project’s Git metadata boundary. No command was launched.")
        XCTAssertEqual(try String(contentsOf: actualGit.appendingPathComponent("config"), encoding: .utf8), "original")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("marker").path))
    }

    func testProjectCommandAllowsExternalLinkedGitdirForOrdinaryOutput() async throws {
        let externalGitdir = fixture.appendingPathComponent("external-gitdir", isDirectory: true)
        try FileManager.default.createDirectory(at: externalGitdir, withIntermediateDirectories: false)
        try Data("gitdir: \(externalGitdir.path)\n".utf8).write(to: root.appendingPathComponent(".git"))

        let (result, receipt) = try await run("printf safe > ordinary-output")
        XCTAssertTrue(result.success, result.output)
        XCTAssertTrue(receipt.launched)
        XCTAssertEqual(try text("ordinary-output"), "safe")
    }

    func testBareSwiftUsesPrivateXcodeAlias() async throws {
        guard FileManager.default.isExecutableFile(atPath: swift) else {
            throw XCTSkip("Requires installed Xcode Swift toolchain")
        }

        let (result, receipt) = try await run("swift --version")
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(receipt.exitCode, 0)
        XCTAssertTrue(receipt.output.contains("Swift version"), receipt.output)
        XCTAssertFalse(receipt.output.contains("couldn't spawn"), receipt.output)
    }

    func testUnavailableOrOutOfLocationGitNeverFallsBackToSystemShim() throws {
        func assertUnavailable(_ candidate: URL, scratchName: String) throws {
            let scratch = fixture.appendingPathComponent(scratchName, isDirectory: true)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
            try NativeAgentCommandSandbox.prepareTools(scratch: scratch, gitCandidate: candidate)
            let alias = scratch.appendingPathComponent("bin/git")
            XCTAssertFalse(alias.resolvingSymlinksInPath().path == "/usr/bin/git")
            let process = Process()
            let output = Pipe()
            process.executableURL = alias
            process.standardOutput = output
            process.standardError = output
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 127)
            XCTAssertEqual(String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8),
                           "Fusion: Git requires the Xcode Git executable, which is unavailable.\n")
        }
        try assertUnavailable(URL(fileURLWithPath: "/usr/bin/git"), scratchName: "private-tools-outside")
        try assertUnavailable(URL(fileURLWithPath: "/Applications/Xcode.app/Contents/Developer/usr/bin/missing-git"),
                              scratchName: "private-tools-missing")
    }

    func testDirectInterpreterNetworkBindConnectAndGroupEscapeDenied() async throws {
        guard FileManager.default.isExecutableFile(atPath: python) else { throw XCTSkip("Fixture requires the installed Xcode Python interpreter") }
        try write("policy.py", """
        import os, socket, errno
        for name, action in [('connect', lambda s: s.connect(('127.0.0.1',9))), ('bind', lambda s: s.bind(('127.0.0.1',0)))]:
            s=socket.socket(socket.AF_INET,socket.SOCK_STREAM)
            try:
                action(s)
                raise AssertionError(name+' allowed')
            except OSError as e:
                assert e.errno == errno.EPERM, (name,e)
            s.close()
            print(name+'-denied')
        for action in [lambda: os.setsid(), lambda: os.setpgid(0,0), lambda: os.posix_spawn('/bin/true',['true'],{},setpgroup=0)]:
            try:
                action()
                raise AssertionError('group escape allowed')
            except OSError as e:
                assert e.errno == errno.EPERM, e
        assert set(os.environ).issubset({'PATH','HOME','TMPDIR','CFFIXED_USER_HOME','XDG_CACHE_HOME','LANG','LC_ALL','PWD','SHLVL','_'})
        print('policy-passed')
        """)
        let (result, receipt) = try await run("python3 policy.py")
        XCTAssertTrue(result.success, result.output)
        XCTAssertTrue(receipt.output.contains("connect-denied\nbind-denied"))
        XCTAssertTrue(receipt.output.contains("policy-passed"))
        let (setuid, _) = try await run("/bin/ps -p 1")
        XCTAssertFalse(setuid.success, "Setuid executable unexpectedly ran")
    }

    func testSuccessfulExitKillsBackgroundDescendantWithRealPID() async throws {
        let (result, receipt) = try await run("sleep 30 & printf '%s' $! > child.pid; printf finished")
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(receipt.output, "finished")
        assertNotLive(try XCTUnwrap(pid_t(try text("child.pid"))))
    }

    func testCancellationKillsLeaderAndBackgroundDescendant() async throws {
        let host = try host()
        let review = try await host.prepare(command: "printf '%s' $$ > leader.pid; sleep 30 & printf '%s' $! > child.pid; wait", timeoutSeconds: 30)
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID)
        let task = Task { await host.execute(reviewID: review.id, authorization: fence) }
        try await awaitFile("child.pid")
        task.cancel()
        let receipt = try decode(await task.value)
        XCTAssertTrue(receipt.cancelled)
        XCTAssertFalse(receipt.cleanupIncomplete)
        assertNotLive(try XCTUnwrap(pid_t(try text("leader.pid"))))
        assertNotLive(try XCTUnwrap(pid_t(try text("child.pid"))))
        let settled = await host.waitForSettlement()
        XCTAssertTrue(settled)
    }

    func testFullAccessCancellationAndRevocationDrainOwnedProcessGroups() async throws {
        for stop in ["cancel", "revoke"] {
            let host = try host()
            let leaderFile = "\(stop)-leader.pid"
            let childFile = "\(stop)-child.pid"
            let command = "printf '%s' $$ > \(leaderFile); sleep 30 & printf '%s' $! > \(childFile); wait"
            let review = try await host.prepare(command: command, timeoutSeconds: 30, fullAccess: true)
            let fence = try NativeWorkspacePublicationFence(grantID: host.grantID)
            let task = Task { await host.execute(reviewID: review.id, authorization: fence) }
            defer { task.cancel() }
            try await awaitFile(childFile)
            if stop == "cancel" { task.cancel() } else { await host.revoke() }
            let receipt = try decode(await task.value)
            XCTAssertTrue(receipt.launched)
            XCTAssertTrue(receipt.cancelled)
            XCTAssertFalse(receipt.cleanupIncomplete)
            assertNotLive(try XCTUnwrap(pid_t(try text(leaderFile))))
            assertNotLive(try XCTUnwrap(pid_t(try text(childFile))))
            let settled = await host.waitForSettlement()
            XCTAssertTrue(settled)
        }
    }

    func testRevocationWhileRunningKillsProcessGroup() async throws {
        let host = try host()
        let review = try await host.prepare(command: "printf '%s' $$ > leader.pid; sleep 30", timeoutSeconds: 30)
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID)
        let task = Task { await host.execute(reviewID: review.id, authorization: fence) }
        try await awaitFile("leader.pid")
        await host.revoke()
        let receipt = try decode(await task.value)
        XCTAssertTrue(receipt.cancelled)
        XCTAssertFalse(receipt.cleanupIncomplete)
        assertNotLive(try XCTUnwrap(pid_t(try text("leader.pid"))))
    }

    func testTimeoutAndOutputFloodAreBoundedAndSettled() async throws {
        let started = Date()
        let (result, timeout) = try await run("printf '%s' $$ > leader.pid; while :; do :; done", timeout: 1)
        XCTAssertFalse(result.success)
        XCTAssertTrue(timeout.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 8)
        assertNotLive(try XCTUnwrap(pid_t(try text("leader.pid"))))
        let (flood, output) = try await run("while :; do printf 'abcdefghijklmnopqrstuvwxyz0123456789'; done")
        XCTAssertFalse(flood.success)
        XCTAssertTrue(output.truncated)
        XCTAssertEqual(output.output.utf8.count, 65_536)
    }

    func testPreexistingHardlinkAndFIFORejectBeforeLaunch() async throws {
        let sentinel = fixture.appendingPathComponent("outside.txt")
        try Data("preserved".utf8).write(to: sentinel)
        let alias = root.appendingPathComponent("alias")
        XCTAssertEqual(link(sentinel.path, alias.path), 0)
        let (result, receipt) = try await run("printf changed > alias; printf launched > marker")
        XCTAssertFalse(result.success)
        XCTAssertFalse(receipt.launched)
        XCTAssertEqual(try String(contentsOf: sentinel, encoding: .utf8), "preserved")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("marker").path))
        try FileManager.default.removeItem(at: alias)
        XCTAssertEqual(mkfifo(root.appendingPathComponent("named-pipe").path, 0o600), 0)
        let (_, fifo) = try await run("printf launched > marker")
        XCTAssertFalse(fifo.launched)
    }

    func testCommandCannotCreateNewHardlinks() async throws {
        try write("ordinary", "preserved")
        let (result, _) = try await run("if ln ordinary another; then exit 7; fi; printf denied")
        XCTAssertTrue(result.success, result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("another").path))
        XCTAssertEqual(try text("ordinary"), "preserved")
    }

    func testNonzeroExitHasTruthfulOutputAndDiskSideEffect() async throws {
        let (result, receipt) = try await run("printf written > changed; printf failure >&2; exit 9")
        XCTAssertFalse(result.success)
        XCTAssertEqual(receipt.exitCode, 9)
        XCTAssertEqual(receipt.output, "failure")
        XCTAssertEqual(try text("changed"), "written")
        XCTAssertTrue(receipt.launched)
    }
}

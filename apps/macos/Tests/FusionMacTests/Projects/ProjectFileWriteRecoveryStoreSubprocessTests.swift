import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class ProjectFileWriteRecoveryStoreSubprocessTests: XCTestCase {
    private static let selected = "FUSION_T3C_RECOVERY_CHILD"
    private static let appRoot = "FUSION_T3C_APP_ROOT"
    private static let profile = "FUSION_T3C_PROFILE"
    private static let projectRoot = "FUSION_T3C_PROJECT_ROOT"

    func testHarnessUsesCloseOnExecDefaultRatherThanFoundationProcess() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath),
                                encoding: .utf8)
        XCTAssertTrue(source.contains("POSIX_SPAWN_" + "CLOEXEC_DEFAULT"))
        XCTAssertFalse(source.contains("let process = " + "Process()"))
    }

    func testFreshSubprocessObservesInterprocessContentionWithoutInheritedRecoveryDescriptor() throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let profileID = UUID()
        let session = try ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget())
            .beginSession(profileID: profileID)
        defer { session.close() }

        let result = try runChild(appRoot: fixture.appRoot, profileID: profileID)

        XCTAssertEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("T3C:busy:no-inherited-recovery-fd"))
    }

    func testFreshSubprocessClassifiesDurableAnchorWithoutProjectSelectionOrInheritedDescriptor() throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let profileID = UUID()
        let attempt = try fixture.makeAttempt(profileID: profileID)
        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget())
        let session = try store.beginSession(profileID: profileID)
        let request = try session.projectSelectionRequest(
            expectedRootIdentity: attempt.input.projectRootIdentity,
            scoping: RecoveryTestScoping())
        let grant = try request.selectedProjectFolder(fixture.projectRoot)
        _ = try session.arm(attempt.input, using: grant)
        grant.close(); session.close()

        let result = try runChild(appRoot: fixture.appRoot, profileID: profileID)

        XCTAssertEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("T3C:reauthorization:no-inherited-recovery-fd"))
    }

    func testFreshDescriptorFreeSubprocessClassifiesEveryLegalProjectPrefix() throws {
        let cases: [(String, RecoveryFutureFixtureState?)] = [
            ("anchored", nil),
            ("namespace", nil),
            ("stage-unpublished", .stageUnpublished),
            ("stage-ready", .stageReadyPreCommit),
            ("post-commit", .postCommitUnverified),
        ] + (0...8).map { ("verified-\($0)", .verifiedCleanup(prefix: $0)) }
        for (expected, future) in cases {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            let profileID = UUID()
            let attempt = try fixture.makeAttempt(profileID: profileID)
            let store = ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: ProjectResourceBudget())
            try fixture.arm(store: store, profileID: profileID, attempt: attempt)
            if expected == "anchored" {
                try FileManager.default.removeItem(at: attempt.transactionDirectory)
            } else if let future {
                try fixture.installFutureState(
                    future, profileID: profileID, attempt: attempt)
            }

            let result = try runChild(
                appRoot: fixture.appRoot, profileID: profileID,
                projectRoot: fixture.projectRoot)
            XCTAssertEqual(result.status, 0, expected)
            XCTAssertTrue(result.output.contains(
                "T3C:\(expected):no-inherited-recovery-fd"), result.output)
        }
    }

    func testFreshSubprocessRejectsFIFOAndWrongTypeFixedLeavesWithoutHanging()
        throws {
        enum Damage: Equatable {
            case appRecordFIFO, namespaceFIFO, stageFIFO, sourceFIFO
            case regularTransactionLeaf, symlinkTransactionLeaf
        }
        let cases: [(Damage, String)] = [
            (.appRecordFIFO, "corrupt"),
            (.namespaceFIFO, "mismatched"),
            (.stageFIFO, "mismatched"),
            (.sourceFIFO, "mismatched"),
            (.regularTransactionLeaf, "unknown-project"),
            (.symlinkTransactionLeaf, "unknown-project"),
        ]
        for (damage, expected) in cases {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            let profileID = UUID()
            let attempt = try fixture.makeAttempt(profileID: profileID)
            let store = ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: ProjectResourceBudget())
            try fixture.arm(store: store, profileID: profileID, attempt: attempt)
            let active = fixture.profile(profileID).appendingPathComponent("active")
            switch damage {
            case .appRecordFIFO:
                try replaceWithFIFO(active.appendingPathComponent(
                    ProjectFileWriteRecoveryRecordCodec.anchorLeaf))
            case .namespaceFIFO:
                try replaceWithFIFO(attempt.transactionDirectory
                    .appendingPathComponent(
                        ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf))
            case .stageFIFO:
                try fixture.installFutureState(
                    .stageReadyPreCommit, profileID: profileID, attempt: attempt)
                try replaceWithFIFO(attempt.transactionDirectory
                    .appendingPathComponent(
                        ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf))
            case .sourceFIFO:
                try fixture.installFutureState(
                    .stageReadyPreCommit, profileID: profileID, attempt: attempt)
                try replaceWithFIFO(fixture.source)
            case .regularTransactionLeaf:
                try FileManager.default.removeItem(at: attempt.transactionDirectory)
                XCTAssertTrue(FileManager.default.createFile(
                    atPath: attempt.transactionDirectory.path,
                    contents: Data("wrong type".utf8)))
            case .symlinkTransactionLeaf:
                try FileManager.default.removeItem(at: attempt.transactionDirectory)
                XCTAssertEqual(Darwin.symlink(
                    "source.txt", attempt.transactionDirectory.path), 0)
            }

            let result = try runChild(
                appRoot: fixture.appRoot, profileID: profileID,
                projectRoot: damage == .appRecordFIFO ? nil : fixture.projectRoot,
                timeout: 3)
            XCTAssertEqual(result.status, 0, "\(damage): \(result.output)")
            XCTAssertTrue(result.output.contains(
                "T3C:\(expected):no-inherited-recovery-fd"),
                "\(damage): \(result.output)")
        }
    }

    func testFreshSubprocessClassifiesWrongTypeRecoveryAndProfileLeavesAsCorrupt()
        throws {
        for structuralLeaf in ["recovery", "profile"] {
            for kind in ["fifo", "regular", "symlink"] {
                let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
                let profileID = UUID()
                let recovery = fixture.appRoot.appendingPathComponent(
                    "source-save-recovery", isDirectory: true)
                let target: URL
                if structuralLeaf == "recovery" {
                    target = recovery
                } else {
                    try FileManager.default.createDirectory(
                        at: recovery, withIntermediateDirectories: false)
                    XCTAssertEqual(Darwin.chmod(recovery.path, 0o700), 0)
                    target = recovery.appendingPathComponent(
                        profileID.uuidString.lowercased(), isDirectory: true)
                }
                switch kind {
                case "fifo":
                    XCTAssertEqual(Darwin.mkfifo(target.path, 0o600), 0)
                case "regular":
                    XCTAssertTrue(FileManager.default.createFile(
                        atPath: target.path, contents: Data("wrong".utf8),
                        attributes: [.posixPermissions: 0o600]))
                default:
                    XCTAssertEqual(Darwin.symlink(
                        fixture.projectRoot.path, target.path), 0)
                }

                let result = try runChild(
                    appRoot: fixture.appRoot, profileID: profileID, timeout: 3)
                XCTAssertEqual(result.status, 0,
                               "\(structuralLeaf)/\(kind): \(result.output)")
                XCTAssertTrue(result.output.contains(
                    "T3C:corrupt:no-inherited-recovery-fd"),
                    "\(structuralLeaf)/\(kind): \(result.output)")
            }
        }
    }

    func testRecoveryStoreSubprocessWorker() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment[Self.selected] == "1" else { return }
        guard let root = environment[Self.appRoot], !root.isEmpty,
              root.utf8.count < Int(PATH_MAX),
              let rawProfile = environment[Self.profile],
              let profileID = UUID(uuidString: rawProfile),
              profileID.uuidString.lowercased() == rawProfile else {
            Darwin._exit(90)
        }
        let selectedProject = environment[Self.projectRoot].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        let inherited = hasInheritedRecoveryDescriptor(
            appRoot: URL(fileURLWithPath: root), profileID: profileID,
            projectRoot: selectedProject)
        if inherited { Darwin._exit(91) }
        let store = ProjectFileWriteRecoveryStore(
            appRoot: URL(fileURLWithPath: root), budget: ProjectResourceBudget())
        let classification = try store.classifyStartup(profileID: profileID)
        let value: String
        switch classification {
        case .busy: value = "busy"
        case .projectReauthorizationRequired(let candidate):
            if let selectedProject {
                let request = try store.projectSelectionRequest(
                    for: candidate, scoping: RecoveryTestScoping())
                let grant = try request.selectedProjectFolder(selectedProject)
                defer { grant.close() }
                value = Self.name(try store.classifyProject(
                    candidate: candidate, using: grant))
            } else {
                value = "reauthorization"
            }
        case .available: value = "available"
        case .unknownRetained: value = "unknown"
        case .unsupportedRetained: value = "unsupported"
        case .corruptRetained: value = "corrupt"
        case .partialRetained: value = "partial"
        }
        FileHandle.standardOutput.write(
            Data("T3C:\(value):no-inherited-recovery-fd\n".utf8))
    }

    private static func name(
        _ value: ProjectFileWriteRecoveryProjectClassification
    ) -> String {
        switch value {
        case .anchoredBeforeProjectMutation: return "anchored"
        case .namespaceReadyPreStage: return "namespace"
        case .stageUnpublishedRetained: return "stage-unpublished"
        case .stageReadyPreCommit: return "stage-ready"
        case .postCommitUnverified: return "post-commit"
        case .verifiedNeedsCleanup(let prefix): return "verified-\(prefix)"
        case .unknownProjectNamespaceRetained: return "unknown-project"
        case .mismatchedRetained: return "mismatched"
        }
    }

    private func runChild(
        appRoot: URL, profileID: UUID, projectRoot: URL? = nil,
        timeout: TimeInterval = 15
    ) throws
        -> (status: Int32, output: String) {
        let executable = "/usr/bin/xcrun"
        let arguments = [
            executable,
            "xctest", "-XCTest",
            "FusionMacTests.ProjectFileWriteRecoveryStoreSubprocessTests/testRecoveryStoreSubprocessWorker",
            Bundle(for: Self.self).bundleURL.path,
        ]
        var environment = ProcessInfo.processInfo.environment
        environment[Self.selected] = "1"
        environment[Self.appRoot] = appRoot.path
        environment[Self.profile] = profileID.uuidString.lowercased()
        if let projectRoot { environment[Self.projectRoot] = projectRoot.path }

        var outputDescriptors = [Int32](repeating: -1, count: 2)
        guard Darwin.pipe(&outputDescriptors) == 0 else { throw posixError() }
        let readDescriptor = outputDescriptors[0]
        let writeDescriptor = outputDescriptors[1]
        defer { _ = Darwin.close(readDescriptor) }
        var writerIsOpen = true
        defer { if writerIsOpen { _ = Darwin.close(writeDescriptor) } }
        guard Darwin.fcntl(readDescriptor, F_SETFD, FD_CLOEXEC) == 0,
              Darwin.fcntl(writeDescriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            _ = Darwin.close(writeDescriptor); throw posixError()
        }

        var attributes: posix_spawnattr_t?
        try spawnCheck(Darwin.posix_spawnattr_init(&attributes))
        defer { _ = Darwin.posix_spawnattr_destroy(&attributes) }
        try spawnCheck(Darwin.posix_spawnattr_setflags(
            &attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)))
        var actions: posix_spawn_file_actions_t?
        try spawnCheck(Darwin.posix_spawn_file_actions_init(&actions))
        defer { _ = Darwin.posix_spawn_file_actions_destroy(&actions) }
        try spawnCheck(Darwin.posix_spawn_file_actions_adddup2(
            &actions, writeDescriptor, STDOUT_FILENO))
        try spawnCheck(Darwin.posix_spawn_file_actions_adddup2(
            &actions, writeDescriptor, STDERR_FILENO))
        try spawnCheck(Darwin.posix_spawn_file_actions_addclose(
            &actions, readDescriptor))
        try spawnCheck(Darwin.posix_spawn_file_actions_addclose(
            &actions, writeDescriptor))

        let environmentStrings = try environment.keys.sorted().map { key -> String in
            guard !key.contains("="), !key.utf8.contains(0),
                  let value = environment[key], !value.utf8.contains(0) else {
                throw POSIXError(.EINVAL)
            }
            return "\(key)=\(value)"
        }
        var pid: pid_t = 0
        let result = try withCStringArray(arguments) { argv in
            try withCStringArray(environmentStrings) { envp in
                executable.withCString {
                    Darwin.posix_spawn(
                        &pid, $0, &actions, &attributes, argv, envp)
                }
            }
        }
        do { try spawnCheck(result) }
        catch { throw error }
        guard Darwin.close(writeDescriptor) == 0 else {
            _ = Darwin.kill(pid, SIGKILL); throw posixError()
        }
        writerIsOpen = false
        let flags = Darwin.fcntl(readDescriptor, F_GETFL)
        guard flags >= 0,
              Darwin.fcntl(readDescriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            _ = Darwin.kill(pid, SIGKILL); throw posixError()
        }
        var output = Data()
        var status: Int32 = 0
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try drain(readDescriptor, into: &output)
            let waited = Darwin.waitpid(pid, &status, WNOHANG)
            if waited == pid {
                try drain(readDescriptor, into: &output)
                let exitStatus = status & 0x7f == 0 ? (status >> 8) & 0xff : -1
                return (exitStatus, String(decoding: output, as: UTF8.self))
            }
            guard waited == 0 else { throw posixError() }
            usleep(10_000)
        }
        _ = Darwin.kill(pid, SIGKILL)
        _ = Darwin.waitpid(pid, &status, 0)
        throw POSIXError(.ETIMEDOUT)
    }

    private func replaceWithFIFO(_ url: URL) throws {
        try FileManager.default.removeItem(at: url)
        guard Darwin.mkfifo(url.path, 0o600) == 0 else { throw posixError() }
    }

    private func hasInheritedRecoveryDescriptor(
        appRoot: URL, profileID: UUID, projectRoot: URL? = nil
    ) -> Bool {
        let profile = appRoot.appendingPathComponent("source-save-recovery")
            .appendingPathComponent(profileID.uuidString.lowercased())
        var paths = [appRoot,
                     appRoot.appendingPathComponent("source-save-recovery"),
                     profile,
                     profile.appendingPathComponent(".recovery.lock"),
                     profile.appendingPathComponent("active")]
        if let projectRoot { paths.append(projectRoot) }
        let identities: Set<FileIdentity> = Set(paths.compactMap { path in
            var value = Darwin.stat()
            guard Darwin.lstat(path.path, &value) == 0 else { return nil }
            return FileIdentity(device: value.st_dev, inode: value.st_ino)
        })
        for descriptor in 3..<256 {
            var value = Darwin.stat()
            if Darwin.fstat(Int32(descriptor), &value) == 0,
               identities.contains(FileIdentity(device: value.st_dev, inode: value.st_ino)) {
                return true
            }
        }
        return false
    }

    private func drain(_ descriptor: Int32, into output: inout Data) throws {
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, $0.count)
            }
            if count > 0 {
                output.append(contentsOf: buffer.prefix(count))
                guard output.count <= 32_768 else { throw POSIXError(.EOVERFLOW) }
            } else if count == 0 {
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                throw posixError()
            }
        }
    }

    private func spawnCheck(_ value: Int32) throws {
        guard value == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: value) ?? .EIO)
        }
    }

    private func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private func withCStringArray<T>(
        _ strings: [String],
        _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws -> T
    ) throws -> T {
        var pointers = [UnsafeMutablePointer<CChar>?]()
        pointers.reserveCapacity(strings.count + 1)
        defer { pointers.forEach { if let pointer = $0 { Darwin.free(pointer) } } }
        for string in strings {
            guard !string.utf8.contains(0),
                  let pointer = string.withCString({ Darwin.strdup($0) }) else {
                throw POSIXError(.ENOMEM)
            }
            pointers.append(pointer)
        }
        pointers.append(nil)
        return try pointers.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { throw POSIXError(.ENOMEM) }
            return try body(base)
        }
    }
}

private struct FileIdentity: Hashable {
    let device: dev_t
    let inode: ino_t
}

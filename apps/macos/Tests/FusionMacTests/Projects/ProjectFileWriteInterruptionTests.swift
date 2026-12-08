import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class ProjectFileWriteInterruptionTests: XCTestCase {
    private static let selected = "FUSION_T7_MODE"
    private static let boundary = "FUSION_T7_BOUNDARY"
    private static let info = "FUSION_T7_INFO"
    private static let grant = "FUSION_T7_GRANT"

    private struct FixtureInfo: Codable {
        let root: String
        let app: String
        let project: String
        let source: String
        let profile: UUID
    }

    func testProductionWriterProcessExitAtEveryPreparationAndCommitBoundary() throws {
        let recovery: [ProjectFileWriteRecoveryStoreBoundary] = [
            .createRecoveryRoot, .syncRecoveryRoot, .syncAppAfterRecoveryRoot,
            .createProfile, .syncProfile, .syncRecoveryAfterProfile,
            .createLock, .syncLockFile, .syncProfileAfterLock,
            .createActive, .syncActive, .syncProfileAfterActive,
            .createBaseline, .writeBaseline, .syncBaselineFile, .syncActiveAfterBaseline,
            .createProposal, .writeProposal, .syncProposalFile, .syncActiveAfterProposal,
            .createSourceContract, .writeSourceContract, .syncSourceContractFile, .syncActiveAfterSourceContract,
            .createAnchor, .writeAnchor, .syncAnchorFile, .syncActiveAfterAnchor,
            .syncProfileAfterAnchor, .syncRecoveryAfterAnchor, .syncAppAfterAnchor,
            .preflightProjectNamespace, .createProjectNamespace, .syncProjectRoot,
            .createNamespaceReady, .writeNamespaceReady, .syncNamespaceReadyFile, .syncProjectNamespace,
        ]
        let stages = ProjectFileWriteRecoveryStageBoundary.allCases.filter { $0 != .descriptorAcquired }
        let exchangeIndex = try XCTUnwrap(stages.firstIndex(of: .commitExchangeReturned))
        let rows = recovery.map { ("recovery:" + $0.rawValue, false) }
            + stages.enumerated().map { ("stage:" + $0.element.rawValue, $0.offset >= exchangeIndex) }
        for (boundary, exchanged) in rows {
            let crash = try runChild(mode: "write", boundary: boundary)
            XCTAssertEqual(crash.status, 73, "\(boundary): \(crash.output)")
            XCTAssertTrue(crash.output.contains("T7:EXIT:\(boundary)"), crash.output)
            let info = try fixtureInfo(crash.output)
            defer { try? FileManager.default.removeItem(atPath: info.root) }
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: info.source)), Data((exchanged ? "after\n" : "before\n").utf8), boundary)
            let restart = try runChild(mode: "inspect", info: info)
            XCTAssertEqual(restart.status, 0, "\(boundary): \(restart.output)")
            XCTAssertTrue(restart.output.contains("T7:NO-INHERITED-DESCRIPTORS"), restart.output)
            XCTAssertTrue(restart.output.contains("T7:DRAINED:no-receipt"), restart.output)
            if exchanged { XCTAssertTrue(restart.output.contains("admit=0"), "\(boundary): \(restart.output)") }
            XCTAssertFalse(restart.output.contains("project="), "App-only inspection must not enter a project grant")
            if restart.output.contains("startup=reauthorization") {
                let exact = try runChild(mode: "inspect", info: info, grant: "exact")
                XCTAssertEqual(exact.status, 0, "\(boundary): \(exact.output)")
                XCTAssertTrue(exact.output.contains("admit=0"), exact.output)
                XCTAssertTrue(exact.output.contains("project="), exact.output)
                XCTAssertTrue(exact.output.contains("T7:DRAINED:no-receipt"), exact.output)
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: info.source)), Data((exchanged ? "after\n" : "before\n").utf8))
            }
        }
    }

    func testProductionWriterExitAtEveryFinalizationBoundaryAndFreshExactGrantPrefix() throws {
        let boundaries: [ProjectFileWriteFinalizationBoundary] = [
            .beforePendingPublication,
            .createPendingTemporary, .writePendingTemporary, .syncPendingTemporary, .publishPending, .syncProfileAfterPending,
            .removeStage, .syncAfterStageRemoval, .removeNamespaceReady, .syncAfterNamespaceReadyRemoval,
            .removeTransaction, .syncAfterTransactionRemoval,
            .removeBaseline, .syncAfterBaselineRemoval, .removeProposal, .syncAfterProposalRemoval,
            .removeSourceContract, .syncAfterSourceContractRemoval, .removeAnchor, .syncAfterAnchorRemoval,
            .removeStageReady, .syncAfterStageReadyRemoval, .removeVerified, .syncAfterVerifiedRemoval,
            .removeActive, .syncAfterActiveRemoval,
            .createCompletedTemporary, .writeCompletedTemporary, .syncCompletedTemporary, .publishCompleted,
            .syncProfileAfterCompleted, .removeCompletedPredecessor, .syncProfileAfterCompletedPredecessor,
        ]
        for boundary in boundaries {
            let raw = "finalization:" + boundary.rawValue
            let crash = try runChild(mode: "write", boundary: raw)
            XCTAssertEqual(crash.status, 73, "\(boundary): \(crash.output)")
            XCTAssertTrue(crash.output.contains("T7:EXIT:\(raw)"), crash.output)
            let info = try fixtureInfo(crash.output)
            defer { try? FileManager.default.removeItem(atPath: info.root) }
            let sourceBefore = try Data(contentsOf: URL(fileURLWithPath: info.source))
            XCTAssertEqual(sourceBefore, Data("after\n".utf8))
            if boundary == .syncAfterActiveRemoval {
                let profile = URL(fileURLWithPath: info.app).appendingPathComponent("source-save-recovery")
                    .appendingPathComponent(info.profile.uuidString.lowercased())
                XCTAssertFalse(FileManager.default.fileExists(atPath: profile.appendingPathComponent("active").path))
                XCTAssertEqual(try ProjectFileWriteFinalizationCodec.decode(Data(contentsOf: profile.appendingPathComponent(ProjectFileWriteFinalizationCodec.currentLeaf))).state, .pending)
            }
            let appOnly = try runChild(mode: "inspect", info: info)
            XCTAssertEqual(appOnly.status, 0, "\(boundary): \(appOnly.output)")
            let completedVisible = [.syncProfileAfterCompleted, .removeCompletedPredecessor, .syncProfileAfterCompletedPredecessor].contains(boundary)
            XCTAssertTrue(appOnly.output.contains(completedVisible ? "admit=1" : "admit=0"), "\(boundary): \(appOnly.output)")
            XCTAssertFalse(appOnly.output.contains("project="))
            if appOnly.output.contains("startup=reauthorization") {
                let wrong = try runChild(mode: "inspect", info: info, grant: "wrong")
                XCTAssertEqual(wrong.status, 0, wrong.output)
                XCTAssertTrue(wrong.output.contains("project=wrong-folder-refused"), wrong.output)
                let exact = try runChild(mode: "inspect", info: info, grant: "exact")
                XCTAssertEqual(exact.status, 0, exact.output)
                XCTAssertTrue(exact.output.contains("project=verified-"), "\(boundary): \(exact.output)")
                XCTAssertTrue(exact.output.contains("admit=0"), exact.output)
                XCTAssertTrue(exact.output.contains("T7:DRAINED:no-receipt"), exact.output)
            }
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: info.source)), sourceBefore,
                "Fresh classification never writes/restores/cleans the source")
        }
    }

    func testFinalActiveRemovalThenInjectedSyncFailureRemainsBlockedInFreshProcess() throws {
        let boundary = "finalization:syncAfterActiveRemoval"
        let child = try runChild(mode: "fail-final-sync", boundary: boundary)
        XCTAssertEqual(child.status, 74, child.output)
        XCTAssertTrue(child.output.contains("T7:FAIL:" + boundary), child.output)
        XCTAssertTrue(child.output.contains("T7:FAILED-WRITER-DRAINED:no-receipt"), child.output)
        let info = try fixtureInfo(child.output)
        defer { try? FileManager.default.removeItem(atPath: info.root) }
        let profile = URL(fileURLWithPath: info.app).appendingPathComponent("source-save-recovery")
            .appendingPathComponent(info.profile.uuidString.lowercased())
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.appendingPathComponent("active").path),
            "The actual final rmdir succeeded before the required sync failed")
        let current = profile.appendingPathComponent(ProjectFileWriteFinalizationCodec.currentLeaf)
        XCTAssertEqual(try ProjectFileWriteFinalizationCodec.decode(Data(contentsOf: current)).state, .pending)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: info.project), ["source.txt"])
        let before = try Data(contentsOf: URL(fileURLWithPath: info.source))
        XCTAssertEqual(before, Data("after\n".utf8))
        for grant in ["none", "exact"] {
            let restarted = try runChild(mode: "inspect", info: info, grant: grant)
            XCTAssertEqual(restarted.status, 0, restarted.output)
            XCTAssertTrue(restarted.output.contains("startup=partial;admit=0"), restarted.output)
            XCTAssertTrue(restarted.output.contains("T7:NO-INHERITED-DESCRIPTORS"), restarted.output)
            XCTAssertTrue(restarted.output.contains("T7:DRAINED:no-receipt"), restarted.output)
            XCTAssertFalse(restarted.output.contains("project="), "Absent source-contract evidence cannot yield a grant candidate")
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: info.source)), before)
            XCTAssertEqual(try ProjectFileWriteFinalizationCodec.decode(Data(contentsOf: current)).state, .pending)
        }
    }

    func testSeparateProfileProcessesCannotOverwriteACompetingCompletedSave() async throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        try Data("before\n".utf8).write(to: fixture.source)
        XCTAssertEqual(Darwin.chmod(fixture.source.path, 0o644), 0)
        let firstInfo = FixtureInfo(root: fixture.root.path, app: fixture.appRoot.path,
            project: fixture.projectRoot.path, source: fixture.source.path, profile: UUID())
        let secondInfo = FixtureInfo(root: fixture.root.path, app: fixture.appRoot.path,
            project: fixture.projectRoot.path, source: fixture.source.path, profile: UUID())
        XCTAssertNotEqual(firstInfo.profile, secondInfo.profile)
        let first = Task.detached { try self.runChild(mode: "contend-first", info: firstInfo, timeout: 25) }
        let second = Task.detached { try self.runChild(mode: "contend-second", info: secondInfo, timeout: 25) }
        // Each helper has its own exact-PID kill/reap defer even if either row fails.
        let firstResult = await first.result
        let secondResult = await second.result
        let a = try firstResult.get()
        let b = try secondResult.get()
        XCTAssertEqual(a.status, 0, a.output)
        XCTAssertEqual(b.status, 0, b.output)
        XCTAssertTrue(a.output.contains("T7:CONTENTION:first-saved-drained"), a.output)
        XCTAssertTrue(b.output.contains("T7:CONTENTION:second-refused-drained"), b.output)
        for marker in ["first-prepared", "second-prepared", "first-accessor", "second-coordinate-attempt", "first-exchanged", "second-accessor", "first-completed"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(marker).path), marker)
        }
        XCTAssertEqual(try Data(contentsOf: fixture.source), Data("first proposal\n".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.projectRoot.path), ["source.txt"])
        let completedURL = fixture.profile(firstInfo.profile).appendingPathComponent(ProjectFileWriteFinalizationCodec.currentLeaf)
        let savedRecord = try Data(contentsOf: fixture.root.appendingPathComponent("first-completed"))
        XCTAssertEqual(try Data(contentsOf: completedURL), savedRecord,
            "The competing profile must not rewrite or remove the first profile's evidence")
        XCTAssertEqual(try ProjectFileWriteFinalizationCodec.decode(savedRecord).state, .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.profile(secondInfo.profile).appendingPathComponent("active").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.profile(secondInfo.profile).appendingPathComponent(ProjectFileWriteFinalizationCodec.currentLeaf).path))
        for info in [firstInfo, secondInfo] {
            let fresh = try runChild(mode: "inspect", info: info)
            XCTAssertEqual(fresh.status, 0, fresh.output)
            XCTAssertTrue(fresh.output.contains("startup=available;admit=1"), fresh.output)
            XCTAssertTrue(fresh.output.contains("T7:NO-INHERITED-DESCRIPTORS"), fresh.output)
        }
        XCTAssertEqual(try Data(contentsOf: fixture.source), Data("first proposal\n".utf8))
        XCTAssertEqual(try Data(contentsOf: completedURL), savedRecord)
    }

    @MainActor
    private func runContendingWriter(mode: String, encoded: String) async throws {
        let info = try JSONDecoder().decode(FixtureInfo.self, from: XCTUnwrap(Data(base64Encoded: encoded)))
        let root = URL(fileURLWithPath: info.root)
        let first = mode == "contend-first"
        guard !hasInheritedRecoveryDescriptor(appRoot: URL(fileURLWithPath: info.app),
            profileID: info.profile, projectRoot: URL(fileURLWithPath: info.project)) else { throw POSIXError(.EBADF) }
        let marker: @Sendable (String) throws -> Void = { name in
            try Data([1]).write(to: root.appendingPathComponent(name))
        }
        let wait: @Sendable (String) throws -> Void = { name in
            let deadline = Date().addingTimeInterval(15)
            while !FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) {
                guard Date() < deadline else { throw POSIXError(.ETIMEDOUT) }
                usleep(10_000)
            }
        }
        let harness = try await T5Harness(retainingVerifiedFixture: false,
            existingFixtureRoot: root, suppliedProfileID: LocalProfileID(info.profile),
            proposal: Data((first ? "first proposal\n" : "second proposal\n").utf8),
            checkpoint: { boundary in
                if boundary == .commitExchangeReturned {
                    guard first else { throw POSIXError(.EACCES) }
                    try marker("first-exchanged")
                }
            })
        XCTAssertNil(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
        try marker(first ? "first-prepared" : "second-prepared")
        if first { try wait("second-prepared") }
        else { try wait("first-accessor") }
        let factory = T7ContentionCoordinatorFactory(before: {
            if !first { try marker("second-coordinate-attempt") }
        }, entered: {
            if first {
                // Both T1 snapshots are current before A mutates the project.
                // Hold the actual NSFileCoordinator accessor before its body.
                try marker("first-accessor")
                try wait("second-coordinate-attempt")
            } else {
                guard FileManager.default.fileExists(atPath: root.appendingPathComponent("first-exchanged").path) else {
                    throw POSIXError(.EBUSY)
                }
                try marker("second-accessor")
            }
        })
        if first {
            _ = try await harness.execute(coordinatorFactory: factory)
            let result = try XCTUnwrap(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
            XCTAssertTrue(result.consume(expecting: harness.operation.key) { payload in
                payload.proposedBytes == Data("first proposal\n".utf8)
            })
            let record = try Data(contentsOf: harness.fixture.profile(info.profile)
                .appendingPathComponent(ProjectFileWriteFinalizationCodec.currentLeaf))
            XCTAssertEqual(try ProjectFileWriteFinalizationCodec.decode(record).state, .completed)
            try record.write(to: root.appendingPathComponent("first-completed"))
        } else {
            do {
                _ = try await harness.execute(coordinatorFactory: factory)
                XCTFail("The competing writer must refuse its stale prepared target")
            } catch {
                let terminal = await harness.operation.terminalObservation()
                XCTAssertFalse(terminal.commitMayHaveHappened)
            }
            XCTAssertNil(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
            XCTAssertFalse(FileManager.default.fileExists(atPath: harness.transactionDirectoryURL.path))
        }
        await harness.close()
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
        XCTAssertEqual(harness.budget.snapshot().count(.activeSourceSave), 0)
        XCTAssertEqual(harness.budget.snapshot().count(.retainedSourceSaveByte), 0)
        XCTAssertEqual(harness.scopes.snapshot().starts, harness.scopes.snapshot().stops)
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), Data("first proposal\n".utf8))
        FileHandle.standardOutput.write(Data("T7:CONTENTION:\(first ? "first-saved" : "second-refused")-drained\n".utf8))
    }

    @MainActor
    func testInterruptionSubprocessWorker() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let mode = environment[Self.selected] else { return }
        if mode == "contend-first" || mode == "contend-second" {
            try await runContendingWriter(mode: mode, encoded: XCTUnwrap(environment[Self.info]))
            return
        }
        if mode == "write" || mode == "fail-final-sync" {
            let selected = try XCTUnwrap(environment[Self.boundary])
            let stop: @Sendable (String) throws -> Void = { boundary in
                if selected == boundary {
                    if mode == "fail-final-sync" {
                        FileHandle.standardOutput.write(Data("T7:FAIL:\(boundary)\n".utf8))
                        throw T7InjectedSyncFailure()
                    }
                    FileHandle.standardOutput.write(Data("T7:EXIT:\(boundary)\n".utf8))
                    Darwin._exit(73)
                }
            }
            let harness = try await T5Harness(retainingVerifiedFixture: false,
                recoveryCheckpoint: { try stop("recovery:" + $0.rawValue) },
                finalizationCheckpoint: { try stop("finalization:" + $0.rawValue) },
                checkpoint: { try stop("stage:" + $0.rawValue) })
            let info = FixtureInfo(root: harness.fixture.root.path, app: harness.fixture.appRoot.path,
                project: harness.fixture.projectRoot.path, source: harness.sourceURL.path, profile: harness.profileID.rawValue)
            let encoded = try JSONEncoder().encode(info).base64EncodedString()
            FileHandle.standardOutput.write(Data("T7:FIXTURE:\(encoded)\n".utf8))
            XCTAssertNil(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
            do { _ = try await harness.execute() }
            catch {
                guard mode == "fail-final-sync" else { throw error }
                let terminal = await harness.operation.terminalObservation()
                XCTAssertTrue(terminal.commitMayHaveHappened)
                XCTAssertNil(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
                await harness.close()
                XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
                XCTAssertEqual(harness.budget.snapshot().count(.activeSourceSave), 0)
                XCTAssertEqual(harness.budget.snapshot().count(.retainedSourceSaveByte), 0)
                XCTAssertEqual(harness.scopes.snapshot().starts, harness.scopes.snapshot().stops)
                FileHandle.standardOutput.write(Data("T7:FAILED-WRITER-DRAINED:no-receipt\n".utf8))
                Darwin._exit(74)
            }
            XCTFail("Requested production boundary was not reached: \(selected)")
            harness.remove()
            return
        }
        guard mode == "inspect", let encoded = environment[Self.info],
              encoded.utf8.count < 16_384, let bytes = Data(base64Encoded: encoded) else { Darwin._exit(90) }
        let info = try JSONDecoder().decode(FixtureInfo.self, from: bytes)
        let requestedGrant = environment[Self.grant] ?? "none"
        guard !hasInheritedRecoveryDescriptor(appRoot: URL(fileURLWithPath: info.app),
            profileID: info.profile, projectRoot: requestedGrant == "none" ? nil : URL(fileURLWithPath: info.project)) else { Darwin._exit(91) }
        FileHandle.standardOutput.write(Data("T7:NO-INHERITED-DESCRIPTORS\n".utf8))
        let budget = ProjectResourceBudget()
        let store = ProjectFileWriteRecoveryStore(appRoot: URL(fileURLWithPath: info.app), budget: budget)
        let state = try store.classifyStartup(profileID: info.profile)
        let startup: String
        var project: String?
        switch state {
        case .available: startup = "available"
        case .busy: startup = "busy"
        case .partialRetained: startup = "partial"
        case .unknownRetained: startup = "unknown"
        case .corruptRetained: startup = "corrupt"
        case .unsupportedRetained: startup = "unsupported"
        case .projectReauthorizationRequired(let candidate):
            startup = "reauthorization"
            if requestedGrant != "none" {
                let scopes = RecoveryTestScoping()
                let request = try store.projectSelectionRequest(for: candidate, scoping: scopes)
                if requestedGrant == "wrong" {
                    let wrong = URL(fileURLWithPath: info.root).appendingPathComponent("wrong-folder")
                    try FileManager.default.createDirectory(at: wrong, withIntermediateDirectories: false)
                    XCTAssertEqual(Darwin.chmod(wrong.path, 0o700), 0)
                    XCTAssertThrowsError(try request.selectedProjectFolder(wrong))
                    project = "wrong-folder-refused"
                } else {
                    let grant = try request.selectedProjectFolder(URL(fileURLWithPath: info.project))
                    project = Self.name(try store.classifyProject(candidate: candidate, using: grant))
                    grant.close()
                }
                XCTAssertEqual(scopes.counts[0], scopes.counts[1])
            }
        }
        let admitted: Bool
        do { let session = try store.beginSession(profileID: info.profile); session.close(); admitted = true }
        catch { admitted = false }
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
        XCTAssertEqual(budget.snapshot().count(.activeSourceSave), 0)
        XCTAssertEqual(budget.snapshot().count(.retainedSourceSaveByte), 0)
        let selected = project.map { ";project=\($0)" } ?? ""
        FileHandle.standardOutput.write(Data("T7:CLASS:startup=\(startup);admit=\(admitted ? 1 : 0)\(selected)\nT7:DRAINED:no-receipt\n".utf8))
    }

    private func fixtureInfo(_ output: String) throws -> FixtureInfo {
        let line = try XCTUnwrap(output.split(separator: "\n").first { $0.hasPrefix("T7:FIXTURE:") })
        let bytes = try XCTUnwrap(Data(base64Encoded: String(line.dropFirst("T7:FIXTURE:".count))))
        let info = try JSONDecoder().decode(FixtureInfo.self, from: bytes)
        guard URL(fileURLWithPath: info.root).lastPathComponent.hasPrefix("fusion-recovery-store-"),
              info.app == info.root + "/app", info.project == info.root + "/project",
              info.source == info.project + "/source.txt" else { throw POSIXError(.EINVAL) }
        return info
    }

    private static func name(_ value: ProjectFileWriteRecoveryProjectClassification) -> String {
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
    private func runChild(mode: String, boundary: String = "", info: FixtureInfo? = nil,
                          grant: String = "none", timeout: TimeInterval = 15
    ) throws
        -> (status: Int32, output: String) {
        let executable = "/usr/bin/xcrun"
        let arguments = [
            executable,
            "xctest", "-XCTest",
            "FusionMacTests.ProjectFileWriteInterruptionTests/testInterruptionSubprocessWorker",
            Bundle(for: Self.self).bundleURL.path,
        ]
        var environment = ProcessInfo.processInfo.environment
        environment[Self.selected] = mode
        environment[Self.boundary] = boundary
        environment[Self.grant] = grant
        if let info { environment[Self.info] = try JSONEncoder().encode(info).base64EncodedString() }

        var outputDescriptors = [Int32](repeating: -1, count: 2)
        guard Darwin.pipe(&outputDescriptors) == 0 else { throw posixError() }
        let readDescriptor = outputDescriptors[0]
        let writeDescriptor = outputDescriptors[1]
        defer { _ = Darwin.close(readDescriptor) }
        var writerIsOpen = true
        defer { if writerIsOpen { _ = Darwin.close(writeDescriptor) } }
        guard Darwin.fcntl(readDescriptor, F_SETFD, FD_CLOEXEC) == 0,
              Darwin.fcntl(writeDescriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            throw posixError()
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
        var childReaped = false
        defer {
            if !childReaped {
                var cleanupStatus: Int32 = 0
                var waited: pid_t
                repeat { waited = Darwin.waitpid(pid, &cleanupStatus, WNOHANG) }
                while waited < 0 && errno == EINTR
                if waited == 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                    repeat { waited = Darwin.waitpid(pid, &cleanupStatus, 0) }
                    while waited < 0 && errno == EINTR
                }
            }
        }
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
                childReaped = true
                try drain(readDescriptor, into: &output)
                let exitStatus = status & 0x7f == 0 ? (status >> 8) & 0xff : -1
                let text = String(decoding: output, as: UTF8.self)
                // _exit intentionally skips XCTest teardown. An assertion
                // emitted before the cut must still fail the parent row.
                let assertedFailure = text.contains("error: -[") || text.contains(": error: ")
                return (assertedFailure ? -2 : exitStatus, text)
            }
            if waited < 0 && errno == EINTR { continue }
            guard waited == 0 else { throw posixError() }
            usleep(10_000)
        }
        _ = Darwin.kill(pid, SIGKILL)
        var waited: pid_t
        repeat { waited = Darwin.waitpid(pid, &status, 0) }
        while waited < 0 && errno == EINTR
        childReaped = waited == pid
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

private struct T7InjectedSyncFailure: Error {}

private struct T7ContentionCoordinatorFactory: ProjectFileWriteCoordinatorMaking {
    let before: @Sendable () throws -> Void
    let entered: @Sendable () throws -> Void
    func makeCoordinator() -> any ProjectFileWriteCoordinating {
        T7ContentionCoordinator(before: before, entered: entered)
    }
}
private struct T7ContentionCoordinator: ProjectFileWriteCoordinating {
    let before: @Sendable () throws -> Void
    let entered: @Sendable () throws -> Void
    func coordinate(writingItemAt selectedURL: URL, accessor: (URL) throws -> Void) throws {
        try before()
        try ProjectFileWriteCoordinator().coordinate(writingItemAt: selectedURL) { url in
            try entered()
            try accessor(url)
        }
    }
}

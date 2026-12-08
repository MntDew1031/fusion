import Darwin
import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class ProjectFileWriteRecoveryStoreTests: XCTestCase {
    func testClassifierFirstRaceRereadsProfileOnlyAfterOwningRecoveryLock()
        throws {
        let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
        let profileID = UUID()
        let bootstrap = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget())
        let bootstrapSession = try bootstrap.beginSession(profileID: profileID)
        bootstrapSession.close()
        let snapshotReached = DispatchSemaphore(value: 0)
        let continueClassification = DispatchSemaphore(value: 0)
        let result = RecoveryResultBox<
            ProjectFileWriteRecoveryStartupClassification>()
        let finished = DispatchSemaphore(value: 0)
        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget(),
            checkpoint: { boundary in
                guard boundary == .classifyProfileBeforeLock else { return }
                snapshotReached.signal()
                guard continueClassification.wait(timeout: .now() + 2) == .success
                else { throw RecoveryInjectedFailure() }
            })
        DispatchQueue.global().async {
            result.set(Result { try store.classifyStartup(profileID: profileID) })
            finished.signal()
        }
        XCTAssertEqual(snapshotReached.wait(timeout: .now() + 2), .success)

        let profile = fixture.profile(profileID)
        let lockURL = profile.appendingPathComponent(".recovery.lock")
        let peerLock = Darwin.open(lockURL.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(peerLock, 0)
        XCTAssertEqual(flock(peerLock, LOCK_EX), 0)
        let active = profile.appendingPathComponent("active", isDirectory: true)
        try FileManager.default.createDirectory(
            at: active, withIntermediateDirectories: false)
        XCTAssertEqual(Darwin.chmod(active.path, 0o700), 0)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: active.appendingPathComponent("unknown").path,
            contents: Data([0x41]), attributes: [.posixPermissions: 0o600]))
        XCTAssertEqual(flock(peerLock, LOCK_UN), 0)
        XCTAssertEqual(Darwin.close(peerLock), 0)
        continueClassification.signal()

        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(try result.get().get(), .unknownRetained)
    }

    func testClassifierRejectsProfileReplacementBetweenInitialOpenAndLock()
        throws {
        let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
        let profileID = UUID()
        let bootstrap = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget())
        let bootstrapSession = try bootstrap.beginSession(profileID: profileID)
        bootstrapSession.close()
        let reached = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let result = RecoveryResultBox<
            ProjectFileWriteRecoveryStartupClassification>()
        let finished = DispatchSemaphore(value: 0)
        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget(),
            checkpoint: { boundary in
                guard boundary == .classifyProfileBeforeLock else { return }
                reached.signal()
                guard resume.wait(timeout: .now() + 2) == .success else {
                    throw RecoveryInjectedFailure()
                }
            })
        DispatchQueue.global().async {
            result.set(Result { try store.classifyStartup(profileID: profileID) })
            finished.signal()
        }
        XCTAssertEqual(reached.wait(timeout: .now() + 2), .success)
        let profile = fixture.profile(profileID)
        let displaced = profile.deletingLastPathComponent()
            .appendingPathComponent("displaced-profile")
        XCTAssertEqual(Darwin.rename(profile.path, displaced.path), 0)
        try FileManager.default.createDirectory(
            at: profile, withIntermediateDirectories: false)
        XCTAssertEqual(Darwin.chmod(profile.path, 0o700), 0)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: profile.appendingPathComponent(".recovery.lock").path,
            contents: Data(), attributes: [.posixPermissions: 0o600]))
        resume.signal()

        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(try result.get().get(), .corruptRetained)
    }

    func testCloseJoinsInFlightSessionAndProjectGrantUses() throws {
        for closeGrant in [false, true] {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            let profileID = UUID()
            let attempt = try fixture.makeAttempt(profileID: profileID)
            let reached = DispatchSemaphore(value: 0)
            let resume = DispatchSemaphore(value: 0)
            let armResult = RecoveryResultBox<ProjectFileWriteRecoveryArmedAttempt>()
            let armDone = DispatchSemaphore(value: 0)
            let target: ProjectFileWriteRecoveryStoreBoundary = closeGrant
                ? .createProjectNamespace : .writeBaseline
            let budget = ProjectResourceBudget()
            let store = ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: budget,
                checkpoint: { boundary in
                    guard boundary == target else { return }
                    reached.signal()
                    guard resume.wait(timeout: .now() + 2) == .success else {
                        throw RecoveryInjectedFailure()
                    }
                })
            let session = try store.beginSession(profileID: profileID)
            let scoping = RecoveryTestScoping()
            let request = try session.projectSelectionRequest(
                expectedRootIdentity: attempt.input.projectRootIdentity,
                scoping: scoping)
            let grant = try request.selectedProjectFolder(fixture.projectRoot)
            DispatchQueue.global().async {
                armResult.set(Result { try session.arm(attempt.input, using: grant) })
                armDone.signal()
            }
            XCTAssertEqual(reached.wait(timeout: .now() + 2), .success)
            let heldDescriptorCount = budget.snapshot().count(.fileDescriptor)

            let closeDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                if closeGrant { grant.close() } else { session.close() }
                closeDone.signal()
            }
            XCTAssertEqual(closeDone.wait(timeout: .now() + 0.05), .timedOut)
            XCTAssertEqual(scoping.counts, [1, 0])
            XCTAssertEqual(budget.snapshot().count(.fileDescriptor),
                           heldDescriptorCount)
            resume.signal()
            XCTAssertEqual(armDone.wait(timeout: .now() + 2), .success)
            XCTAssertNoThrow(try armResult.get().get())
            XCTAssertEqual(closeDone.wait(timeout: .now() + 2), .success)
            if closeGrant { session.close() } else { grant.close() }
            XCTAssertEqual(scoping.counts, [1, 1])
            XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
        }
    }

    func testSimultaneousExternalCloseCallersAllJoinOneCleanup() throws {
        for closeGrant in [false, true] {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            let profileID = UUID()
            let attempt = try fixture.makeAttempt(profileID: profileID)
            let reached = DispatchSemaphore(value: 0)
            let resume = DispatchSemaphore(value: 0)
            let armResult = RecoveryResultBox<ProjectFileWriteRecoveryArmedAttempt>()
            let armDone = DispatchSemaphore(value: 0)
            let target: ProjectFileWriteRecoveryStoreBoundary = closeGrant
                ? .createProjectNamespace : .writeBaseline
            let budget = ProjectResourceBudget()
            let store = ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: budget,
                checkpoint: { boundary in
                    guard boundary == target else { return }
                    reached.signal()
                    guard resume.wait(timeout: .now() + 2) == .success else {
                        throw RecoveryInjectedFailure()
                    }
                })
            let session = try store.beginSession(profileID: profileID)
            let scoping = RecoveryTestScoping()
            let request = try session.projectSelectionRequest(
                expectedRootIdentity: attempt.input.projectRootIdentity,
                scoping: scoping)
            let grant = try request.selectedProjectFolder(fixture.projectRoot)
            DispatchQueue.global().async {
                armResult.set(Result { try session.arm(attempt.input, using: grant) })
                armDone.signal()
            }
            XCTAssertEqual(reached.wait(timeout: .now() + 2), .success)
            let heldDescriptorCount = budget.snapshot().count(.fileDescriptor)

            let callers = 6
            let closeStarted = DispatchSemaphore(value: 0)
            let closeGroup = DispatchGroup()
            for _ in 0..<callers {
                closeGroup.enter()
                DispatchQueue.global().async {
                    closeStarted.signal()
                    if closeGrant { grant.close() } else { session.close() }
                    closeGroup.leave()
                }
            }
            for _ in 0..<callers {
                XCTAssertEqual(closeStarted.wait(timeout: .now() + 2), .success)
            }
            XCTAssertEqual(closeGroup.wait(timeout: .now() + 0.05), .timedOut)
            XCTAssertEqual(scoping.counts, [1, 0])
            XCTAssertEqual(budget.snapshot().count(.fileDescriptor),
                           heldDescriptorCount)
            let peer = ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: ProjectResourceBudget())
            XCTAssertEqual(try peer.classifyStartup(profileID: profileID), .busy)

            resume.signal()
            XCTAssertEqual(armDone.wait(timeout: .now() + 2), .success)
            XCTAssertNoThrow(try armResult.get().get())
            XCTAssertEqual(closeGroup.wait(timeout: .now() + 2), .success)
            if closeGrant { session.close() } else { grant.close() }
            XCTAssertEqual(scoping.counts, [1, 1])
            XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
            if case .projectReauthorizationRequired = try peer.classifyStartup(
                profileID: profileID) {
                // Expected: cleanup released the shared process gate/flock exactly once.
            } else {
                XCTFail("completed close callers left recovery ownership retained")
            }
        }
    }

    func testReentrantCloseDefersCleanupUntilSessionAndGrantUseReturns()
        throws {
        for closeGrant in [false, true] {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            let profileID = UUID()
            let attempt = try fixture.makeAttempt(profileID: profileID)
            let sessionBox = RecoveryObjectBox<ProjectFileWriteRecoverySession>()
            let grantBox = RecoveryObjectBox<ProjectFileWriteRecoveryProjectGrant>()
            let scoping = RecoveryTestScoping()
            let store = ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: ProjectResourceBudget(),
                checkpoint: { boundary in
                    let target: ProjectFileWriteRecoveryStoreBoundary = closeGrant
                        ? .createProjectNamespace : .writeBaseline
                    guard boundary == target else { return }
                    if closeGrant { grantBox.get()?.close() }
                    else { sessionBox.get()?.close() }
                    XCTAssertEqual(scoping.counts, [1, 0])
                })
            let session = try store.beginSession(profileID: profileID)
            sessionBox.set(session)
            let request = try session.projectSelectionRequest(
                expectedRootIdentity: attempt.input.projectRootIdentity,
                scoping: scoping)
            let grant = try request.selectedProjectFolder(fixture.projectRoot)
            grantBox.set(grant)

            XCTAssertNoThrow(try session.arm(attempt.input, using: grant))
            if closeGrant { session.close() } else { grant.close() }
            XCTAssertEqual(scoping.counts, [1, 1])
        }
    }

    func testCloseFirstPreventsSessionAndGrantUseWithoutMutation() throws {
        for closeGrant in [false, true] {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            let profileID = UUID()
            let attempt = try fixture.makeAttempt(profileID: profileID)
            let store = ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: ProjectResourceBudget())
            let session = try store.beginSession(profileID: profileID)
            let scoping = RecoveryTestScoping()
            let request = try session.projectSelectionRequest(
                expectedRootIdentity: attempt.input.projectRootIdentity,
                scoping: scoping)
            let grant = try request.selectedProjectFolder(fixture.projectRoot)
            let before = try fixture.snapshotAll()

            if closeGrant { grant.close() } else { session.close() }
            XCTAssertThrowsError(try session.arm(attempt.input, using: grant)) {
                XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError,
                               .invalidState)
            }
            XCTAssertEqual(try fixture.snapshotAll(), before)
            if closeGrant { session.close() } else { grant.close() }
            XCTAssertEqual(scoping.counts, [1, 1])
        }
    }

    func testSelectedNestedRootDriftFailsBeforeFirstProjectMutation() throws {
        for drift in ["mode", "flags"] {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            let profileID = UUID()
            let (attempt, _) = try fixture.makeNestedAttempt(profileID: profileID)
            let store = ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: ProjectResourceBudget())
            let session = try store.beginSession(profileID: profileID)
            let request = try session.projectSelectionRequest(
                expectedRootIdentity: attempt.input.projectRootIdentity,
                scoping: RecoveryTestScoping())
            let grant = try request.selectedProjectFolder(fixture.projectRoot)
            if drift == "mode" {
                XCTAssertEqual(Darwin.chmod(fixture.projectRoot.path, 0o755), 0)
            } else {
                XCTAssertEqual(Darwin.chflags(fixture.projectRoot.path, UInt32(UF_NODUMP)), 0)
            }
            defer {
                _ = Darwin.chmod(fixture.projectRoot.path, 0o700)
                _ = Darwin.chflags(fixture.projectRoot.path, 0)
            }
            let projectAfterIntentionalDrift = try fixture.projectSnapshot()

            XCTAssertThrowsError(try session.arm(attempt.input, using: grant)) {
                XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .changed)
            }
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: attempt.transactionDirectory.path), drift)
            XCTAssertEqual(try fixture.projectSnapshot(),
                           projectAfterIntentionalDrift, drift)
            grant.close(); session.close()
        }
    }

    func testRootDriftAtMutationBoundaryCreatesNoTransactionNamespace() throws {
        let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
        let profileID = UUID()
        let (attempt, _) = try fixture.makeNestedAttempt(profileID: profileID)
        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget(),
            checkpoint: { boundary in
                guard boundary == .createProjectNamespace else { return }
                guard Darwin.chmod(fixture.projectRoot.path, 0o755) == 0 else {
                    throw RecoveryInjectedFailure()
                }
            })
        let session = try store.beginSession(profileID: profileID)
        let request = try session.projectSelectionRequest(
            expectedRootIdentity: attempt.input.projectRootIdentity,
            scoping: RecoveryTestScoping())
        let grant = try request.selectedProjectFolder(fixture.projectRoot)
        defer {
            _ = Darwin.chmod(fixture.projectRoot.path, 0o700)
            grant.close(); session.close()
        }

        XCTAssertThrowsError(try session.arm(attempt.input, using: grant)) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .changed)
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: attempt.transactionDirectory.path))
    }

    func testRootContinuityRejectsOwnerModeAndFlagsIndependently() throws {
        let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
        let value = try fixture.recoveryIdentity(fixture.projectRoot)
        for changed in [
            fixture.identity(value, owner: value.owner + 1),
            fixture.identity(value, permissions: 0o755),
            fixture.identity(value, flags: 1),
        ] {
            XCTAssertFalse(ProjectFileWriteRecoveryStore.rootIdentityIsCurrent(
                expected: value, actual: changed))
        }
    }

    func testRecoveryConsumptionRevalidatesSelectedNestedRoot() throws {
        for drift in ["mode", "flags"] {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            let profileID = UUID()
            let (attempt, _) = try fixture.makeNestedAttempt(profileID: profileID)
            let store = ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: ProjectResourceBudget())
            try fixture.arm(store: store, profileID: profileID, attempt: attempt)
            guard case .projectReauthorizationRequired(let candidate) =
                try store.classifyStartup(profileID: profileID) else {
                XCTFail("\(drift): missing candidate"); continue
            }
            let request = try store.projectSelectionRequest(
                for: candidate, scoping: RecoveryTestScoping())
            let grant = try request.selectedProjectFolder(fixture.projectRoot)
            if drift == "mode" {
                XCTAssertEqual(Darwin.chmod(fixture.projectRoot.path, 0o755), 0)
            } else {
                XCTAssertEqual(Darwin.chflags(fixture.projectRoot.path, UInt32(UF_NODUMP)), 0)
            }
            defer {
                _ = Darwin.chmod(fixture.projectRoot.path, 0o700)
                _ = Darwin.chflags(fixture.projectRoot.path, 0)
            }
            let before = try fixture.snapshotAll()

            XCTAssertThrowsError(try store.classifyProject(
                candidate: candidate, using: grant)) {
                XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError,
                               .staleCandidate)
            }
            XCTAssertEqual(try fixture.snapshotAll(), before)
            grant.close()
        }
    }

    func testClassifiesEveryLiveStageAndVerifiedCleanupStateWithoutMutation() throws {
        let cases: [(RecoveryFutureFixtureState,
                     ProjectFileWriteRecoveryProjectClassification)] = [
            (.stageUnpublished, .stageUnpublishedRetained),
            (.stageReadyPreCommit, .stageReadyPreCommit),
            (.postCommitUnverified, .postCommitUnverified),
        ] + (0...8).map {
            (.verifiedCleanup(prefix: $0), .verifiedNeedsCleanup(prefix: $0))
        }
        for (state, expected) in cases {
            let fixture = try RecoveryStoreFixture()
            defer { fixture.remove() }
            let profileID = UUID()
            let attempt = try fixture.makeAttempt(profileID: profileID)
            let store = ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: ProjectResourceBudget())
            try fixture.arm(store: store, profileID: profileID, attempt: attempt)
            try fixture.installFutureState(
                state, profileID: profileID, attempt: attempt)
            let before = try fixture.snapshotAll()

            guard case .projectReauthorizationRequired(let candidate) =
                try store.classifyStartup(profileID: profileID) else {
                XCTFail("\(state): missing reauthorization candidate")
                continue
            }
            let request = try store.projectSelectionRequest(
                for: candidate, scoping: RecoveryTestScoping())
            let grant = try request.selectedProjectFolder(fixture.projectRoot)
            XCTAssertEqual(try store.classifyProject(
                candidate: candidate, using: grant), expected, "\(state)")
            grant.close()
            XCTAssertEqual(try fixture.snapshotAll(), before, "\(state)")
        }
    }

    func testStartupClassificationCoversAvailablePartialUnsupportedAndCorrupt()
        throws {
        do {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            XCTAssertEqual(try ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: ProjectResourceBudget())
                .classifyStartup(profileID: UUID()), .available)
        }
        for expected in [
            ProjectFileWriteRecoveryStartupClassification.partialRetained,
            .unsupportedRetained, .corruptRetained,
        ] {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            let profileID = UUID()
            let attempt = try fixture.makeAttempt(profileID: profileID)
            let store = ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: ProjectResourceBudget())
            try fixture.arm(store: store, profileID: profileID, attempt: attempt)
            let anchor = fixture.profile(profileID).appendingPathComponent("active")
                .appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.anchorLeaf)
            switch expected {
            case .partialRetained:
                try FileManager.default.removeItem(at: anchor)
            case .unsupportedRetained:
                let value = try String(contentsOf: anchor, encoding: .utf8)
                    .replacingOccurrences(of: "\"schemaVersion\":1",
                                          with: "\"schemaVersion\":2")
                try Data(value.utf8).write(to: anchor)
                XCTAssertEqual(Darwin.chmod(anchor.path, 0o600), 0)
            default:
                var value = try Data(contentsOf: anchor); value.append(0x20)
                try value.write(to: anchor)
                XCTAssertEqual(Darwin.chmod(anchor.path, 0o600), 0)
            }
            XCTAssertEqual(try store.classifyStartup(profileID: profileID), expected)
        }
    }

    func testFutureRecordsFailClosedAcrossPartialUnsupportedCorruptAndDrift()
        throws {
        enum Damage {
            case removeAnchor
            case unsupportedStage
            case corruptVerified
            case committedSourceDrift
            case illegalProjectCleanupGap
        }
        let cases: [(Damage, ProjectFileWriteRecoveryStartupClassification?,
                     ProjectFileWriteRecoveryProjectClassification?)] = [
            (.removeAnchor, .partialRetained, nil),
            (.unsupportedStage, .unsupportedRetained, nil),
            (.corruptVerified, .corruptRetained, nil),
            (.committedSourceDrift, nil, .mismatchedRetained),
            (.illegalProjectCleanupGap, nil, .mismatchedRetained),
        ]
        for (damage, startupExpected, projectExpected) in cases {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            let profileID = UUID()
            let attempt = try fixture.makeAttempt(profileID: profileID)
            let store = ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: ProjectResourceBudget())
            try fixture.arm(store: store, profileID: profileID, attempt: attempt)
            switch damage {
            case .removeAnchor:
                try fixture.installFutureState(
                    .stageReadyPreCommit, profileID: profileID, attempt: attempt)
                try FileManager.default.removeItem(at: fixture.profile(profileID)
                    .appendingPathComponent("active")
                    .appendingPathComponent(
                        ProjectFileWriteRecoveryRecordCodec.anchorLeaf))
            case .unsupportedStage:
                try fixture.installFutureState(
                    .stageReadyPreCommit, profileID: profileID, attempt: attempt)
                let url = fixture.profile(profileID).appendingPathComponent("active")
                    .appendingPathComponent(
                        ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf)
                let text = try String(contentsOf: url, encoding: .utf8)
                    .replacingOccurrences(of: "\"schemaVersion\":1",
                                          with: "\"schemaVersion\":2")
                try Data(text.utf8).write(to: url)
                XCTAssertEqual(Darwin.chmod(url.path, 0o600), 0)
            case .corruptVerified:
                try fixture.installFutureState(
                    .verifiedCleanup(prefix: 0), profileID: profileID,
                    attempt: attempt)
                let url = fixture.profile(profileID).appendingPathComponent("active")
                    .appendingPathComponent(
                        ProjectFileWriteRecoveryRecordCodec.verifiedLeaf)
                var bytes = try Data(contentsOf: url); bytes.append(0x20)
                try bytes.write(to: url)
                XCTAssertEqual(Darwin.chmod(url.path, 0o600), 0)
            case .committedSourceDrift:
                try fixture.installFutureState(
                    .verifiedCleanup(prefix: 0), profileID: profileID,
                    attempt: attempt)
                try Data("drift".utf8).write(to: fixture.source)
            case .illegalProjectCleanupGap:
                try fixture.installFutureState(
                    .verifiedCleanup(prefix: 0), profileID: profileID,
                    attempt: attempt)
                try FileManager.default.removeItem(at:
                    attempt.transactionDirectory.appendingPathComponent(
                        ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf))
            }

            if let startupExpected {
                XCTAssertEqual(
                    try store.classifyStartup(profileID: profileID),
                    startupExpected, "\(damage)")
                continue
            }
            guard case .projectReauthorizationRequired(let candidate) =
                try store.classifyStartup(profileID: profileID) else {
                XCTFail("\(damage): missing reauthorization candidate")
                continue
            }
            let request = try store.projectSelectionRequest(
                for: candidate, scoping: RecoveryTestScoping())
            let grant = try request.selectedProjectFolder(fixture.projectRoot)
            XCTAssertEqual(try store.classifyProject(
                candidate: candidate, using: grant), projectExpected, "\(damage)")
            grant.close()
        }
    }

    func testProjectClassificationDistinguishesUnknownAndMismatchedRetention()
        throws {
        for expected in [
            ProjectFileWriteRecoveryProjectClassification
                .unknownProjectNamespaceRetained,
            .mismatchedRetained,
        ] {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            let profileID = UUID()
            let attempt = try fixture.makeAttempt(profileID: profileID)
            let store = ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: ProjectResourceBudget())
            try fixture.arm(store: store, profileID: profileID, attempt: attempt)
            let namespace = attempt.transactionDirectory.appendingPathComponent(
                ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf)
            if expected == .unknownProjectNamespaceRetained {
                try FileManager.default.removeItem(at: namespace)
            } else {
                var value = try Data(contentsOf: namespace); value.append(0x20)
                try value.write(to: namespace)
                XCTAssertEqual(Darwin.chmod(namespace.path, 0o600), 0)
            }
            let before = try fixture.snapshotAll()
            guard case .projectReauthorizationRequired(let candidate) =
                try store.classifyStartup(profileID: profileID) else {
                XCTFail("missing candidate"); continue
            }
            let request = try store.projectSelectionRequest(
                for: candidate, scoping: RecoveryTestScoping())
            let grant = try request.selectedProjectFolder(fixture.projectRoot)
            XCTAssertEqual(try store.classifyProject(
                candidate: candidate, using: grant), expected)
            grant.close()
            XCTAssertEqual(try fixture.snapshotAll(), before)
        }
    }

    func testAppRootClassificationDoesNotEnterProjectAndReleasesAllExclusion()
        throws {
        let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
        let profileID = UUID()
        let attempt = try fixture.makeAttempt(profileID: profileID)
        let budget = ProjectResourceBudget()
        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: budget)
        try fixture.arm(store: store, profileID: profileID, attempt: attempt)
        let before = try fixture.projectSnapshot()
        XCTAssertEqual(Darwin.chmod(fixture.projectRoot.path, 0), 0)
        defer { _ = Darwin.chmod(fixture.projectRoot.path, 0o700) }

        guard case .projectReauthorizationRequired =
            try store.classifyStartup(profileID: profileID) else {
            return XCTFail("app-root classification unexpectedly needed project access")
        }
        guard case .projectReauthorizationRequired =
            try ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: budget)
                .classifyStartup(profileID: profileID) else {
            return XCTFail("process gate or flock escaped candidate creation")
        }
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
        XCTAssertEqual(Darwin.chmod(fixture.projectRoot.path, 0o700), 0)
        XCTAssertEqual(try fixture.projectSnapshot(), before)
    }

    func testPublicationBoundariesHaveOneExactDurabilityOrder() throws {
        let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
        let profileID = UUID()
        let attempt = try fixture.makeAttempt(profileID: profileID)
        let recorder = RecoveryBoundaryRecorder()
        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget(),
            checkpoint: { recorder.record($0) })
        try fixture.arm(store: store, profileID: profileID, attempt: attempt)
        XCTAssertEqual(recorder.values, [
            .createRecoveryRoot, .syncRecoveryRoot, .syncAppAfterRecoveryRoot,
            .createProfile, .syncProfile, .syncRecoveryAfterProfile,
            .createLock, .syncLockFile, .syncProfileAfterLock,
            .preflightProjectNamespace,
            .createActive, .syncActive, .syncProfileAfterActive,
            .createBaseline, .writeBaseline, .syncBaselineFile,
            .syncActiveAfterBaseline,
            .createProposal, .writeProposal, .syncProposalFile,
            .syncActiveAfterProposal,
            .createSourceContract, .writeSourceContract,
            .syncSourceContractFile, .syncActiveAfterSourceContract,
            .createAnchor, .writeAnchor, .syncAnchorFile, .syncActiveAfterAnchor,
            .syncProfileAfterAnchor, .syncRecoveryAfterAnchor, .syncAppAfterAnchor,
            .createProjectNamespace, .syncProjectRoot,
            .createNamespaceReady, .writeNamespaceReady,
            .syncNamespaceReadyFile, .syncProjectNamespace,
        ])
    }

    func testSeparateProfilesCannotAdoptTheSameTransactionNamespace() throws {
        let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
        let transactionID = UUID()
        let firstProfile = UUID(), secondProfile = UUID()
        let firstAttempt = try fixture.makeAttempt(
            profileID: firstProfile, transactionID: transactionID)
        let firstStore = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget())
        try fixture.arm(
            store: firstStore, profileID: firstProfile, attempt: firstAttempt)
        let before = try fixture.projectSnapshot()

        let secondAttempt = try fixture.makeAttempt(
            profileID: secondProfile, transactionID: transactionID)
        let secondStore = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget())
        let secondSession = try secondStore.beginSession(profileID: secondProfile)
        let request = try secondSession.projectSelectionRequest(
            expectedRootIdentity: secondAttempt.input.projectRootIdentity,
            scoping: RecoveryTestScoping())
        let grant = try request.selectedProjectFolder(fixture.projectRoot)
        XCTAssertThrowsError(try secondSession.arm(secondAttempt.input, using: grant)) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .collision)
        }
        grant.close(); secondSession.close()
        XCTAssertEqual(try fixture.projectSnapshot(), before)
        XCTAssertEqual(try fixture.sourceSnapshot().bytes,
                       firstAttempt.input.baseline)
    }

    func testUnknownEntryInActiveIsRetainedByteExactAndBlocksNewSession() throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let profileID = UUID(uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")!
        let profile = fixture.appRoot
            .appendingPathComponent("source-save-recovery", isDirectory: true)
            .appendingPathComponent(profileID.uuidString.lowercased(), isDirectory: true)
        let active = profile.appendingPathComponent("active", isDirectory: true)
        try FileManager.default.createDirectory(at: active,
                                                withIntermediateDirectories: true)
        XCTAssertEqual(Darwin.chmod(profile.deletingLastPathComponent().path, 0o700), 0)
        XCTAssertEqual(Darwin.chmod(profile.path, 0o700), 0)
        XCTAssertEqual(Darwin.chmod(active.path, 0o700), 0)
        let lock = profile.appendingPathComponent(".recovery.lock")
        XCTAssertTrue(FileManager.default.createFile(
            atPath: lock.path, contents: Data(),
            attributes: [.posixPermissions: 0o600]))
        let unknown = active.appendingPathComponent("unknown.retained")
        let sentinel = Data([0x00, 0xff, 0x41, 0x42])
        XCTAssertTrue(FileManager.default.createFile(
            atPath: unknown.path, contents: sentinel,
            attributes: [.posixPermissions: 0o600]))
        let before = try fixture.snapshot()

        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget())

        XCTAssertEqual(try store.classifyStartup(profileID: profileID),
                       .unknownRetained)
        XCTAssertThrowsError(try store.beginSession(profileID: profileID)) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .retained)
        }
        XCTAssertEqual(try fixture.snapshot(), before)
        XCTAssertEqual(try Data(contentsOf: unknown), sentinel)
    }

    func testArmingPublishesAnchorBeforeProjectMutationAndLeavesSourceUnchanged() throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let profileID = UUID(uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")!
        let attempt = try fixture.makeAttempt(profileID: profileID)
        let beforeSource = try fixture.sourceSnapshot()
        let recorder = RecoveryBoundaryRecorder()
        let budget = ProjectResourceBudget()
        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: budget,
            checkpoint: { recorder.record($0) })
        let session = try store.beginSession(profileID: profileID)
        let scoping = RecoveryTestScoping()
        let request = try session.projectSelectionRequest(
            expectedRootIdentity: attempt.input.projectRootIdentity,
            scoping: scoping)
        let grant = try request.selectedProjectFolder(fixture.projectRoot)

        let result = try session.arm(attempt.input, using: grant)

        XCTAssertEqual(result.classification, .namespaceReadyPreStage)
        let boundaries = recorder.values
        let anchorBoundary = try XCTUnwrap(boundaries.firstIndex(of: .syncAppAfterAnchor))
        let projectBoundary = try XCTUnwrap(boundaries.firstIndex(of: .createProjectNamespace))
        XCTAssertLessThan(anchorBoundary, projectBoundary)
        XCTAssertEqual(try fixture.sourceSnapshot(), beforeSource)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: attempt.transactionDirectory
                .appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf).path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: attempt.transactionDirectory
                .appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf).path))
        XCTAssertLessThanOrEqual(budget.snapshot().count(.fileDescriptor), 7)
        grant.close()
        session.close()
        XCTAssertEqual(scoping.counts, [1, 1])
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testDistinctStoreInstancesShareProcessGateAndDrainReleasesIt() throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let profileID = UUID()
        let budget = ProjectResourceBudget()
        let first = ProjectFileWriteRecoveryStore(appRoot: fixture.appRoot, budget: budget)
        let second = ProjectFileWriteRecoveryStore(appRoot: fixture.appRoot, budget: budget)
        let session = try first.beginSession(profileID: profileID)
        XCTAssertThrowsError(try second.beginSession(profileID: profileID)) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .busy)
        }
        XCTAssertEqual(try second.classifyStartup(profileID: profileID), .busy)
        session.close()
        let replacement = try second.beginSession(profileID: profileID)
        replacement.close()
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testPreexistingTransactionLeafIsNeverAdoptedOrChanged() throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let profileID = UUID()
        let transactionID = UUID()
        let transactionLeaf = try ProjectFileWriteRecoveryRecordCodec
            .transactionDirectoryLeaf(transactionID: transactionID.uuidString.lowercased())
        let transactionDirectory = fixture.projectRoot
            .appendingPathComponent(transactionLeaf, isDirectory: true)
        try FileManager.default.createDirectory(
            at: transactionDirectory, withIntermediateDirectories: false)
        let sentinel = transactionDirectory.appendingPathComponent("sentinel")
        try Data("owned elsewhere".utf8).write(to: sentinel)
        let attempt = try fixture.makeAttempt(
            profileID: profileID, transactionID: transactionID)
        let before = try fixture.projectSnapshot()
        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget())
        let session = try store.beginSession(profileID: profileID)
        let request = try session.projectSelectionRequest(
            expectedRootIdentity: attempt.input.projectRootIdentity,
            scoping: RecoveryTestScoping())
        let grant = try request.selectedProjectFolder(fixture.projectRoot)

        XCTAssertThrowsError(try session.arm(attempt.input, using: grant)) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .collision)
        }
        XCTAssertEqual(try fixture.projectSnapshot(), before)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.profile(profileID).appendingPathComponent("active").path))
        grant.close(); session.close()
    }

    func testEveryAppPublicationFaultBeforeDurableAnchorPerformsNoProjectMutation() throws {
        let projectMutationBoundaries: Set<ProjectFileWriteRecoveryStoreBoundary> = [
            .createProjectNamespace, .syncProjectRoot, .createNamespaceReady,
            .writeNamespaceReady, .syncNamespaceReadyFile, .syncProjectNamespace,
        ]
        let classificationBoundaries: Set<ProjectFileWriteRecoveryStoreBoundary> = [
            .classifyProfileBeforeLock, .classifyLockedState,
        ]
        for boundary in ProjectFileWriteRecoveryStoreBoundary.allCases
            where !projectMutationBoundaries.contains(boundary)
                && !classificationBoundaries.contains(boundary) {
            let fixture = try RecoveryStoreFixture()
            defer { fixture.remove() }
            let profileID = UUID()
            let attempt = try fixture.makeAttempt(profileID: profileID)
            let before = try fixture.projectSnapshot()
            let hit = RecoveryBoundaryRecorder()
            let store = ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: ProjectResourceBudget(),
                checkpoint: {
                    hit.record($0)
                    if $0 == boundary { throw RecoveryInjectedFailure() }
                })
            do {
                let session = try store.beginSession(profileID: profileID)
                let request = try session.projectSelectionRequest(
                    expectedRootIdentity: attempt.input.projectRootIdentity,
                    scoping: RecoveryTestScoping())
                let grant = try request.selectedProjectFolder(fixture.projectRoot)
                XCTAssertThrowsError(try session.arm(attempt.input, using: grant), boundary.rawValue)
                grant.close(); session.close()
            } catch {
                // Infrastructure boundaries may fail before a session exists.
            }
            XCTAssertTrue(hit.values.contains(boundary), boundary.rawValue)
            XCTAssertEqual(try fixture.projectSnapshot(), before, boundary.rawValue)
        }
    }

    func testTwoPhaseClassificationReleasesCandidateResourcesAndRereadsUnderFreshLock() throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let profileID = UUID()
        let attempt = try fixture.makeAttempt(profileID: profileID)
        let budget = ProjectResourceBudget()
        let store = ProjectFileWriteRecoveryStore(appRoot: fixture.appRoot, budget: budget)
        let session = try store.beginSession(profileID: profileID)
        let liveRequest = try session.projectSelectionRequest(
            expectedRootIdentity: attempt.input.projectRootIdentity,
            scoping: RecoveryTestScoping())
        let liveGrant = try liveRequest.selectedProjectFolder(fixture.projectRoot)
        _ = try session.arm(attempt.input, using: liveGrant)
        liveGrant.close(); session.close()
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)

        let startup = try store.classifyStartup(profileID: profileID)
        guard case .projectReauthorizationRequired(let candidate) = startup else {
            return XCTFail("expected project reauthorization, got \(startup)")
        }
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
        let request = try store.projectSelectionRequest(
            for: candidate, scoping: RecoveryTestScoping())
        let grant = try request.selectedProjectFolder(fixture.projectRoot)
        XCTAssertEqual(
            try store.classifyProject(candidate: candidate, using: grant),
            .namespaceReadyPreStage)
        XCTAssertThrowsError(try store.classifyProject(
            candidate: candidate, using: grant)) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .staleCandidate)
        }
        XCTAssertThrowsError(try store.projectSelectionRequest(
            for: candidate, scoping: RecoveryTestScoping())) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .staleCandidate)
        }
        grant.close()
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testWrongFolderAndChangedCandidateAreRejectedWithoutProjectMutation() throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let profileID = UUID()
        let attempt = try fixture.makeAttempt(profileID: profileID)
        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget())
        let session = try store.beginSession(profileID: profileID)
        let live = try session.projectSelectionRequest(
            expectedRootIdentity: attempt.input.projectRootIdentity,
            scoping: RecoveryTestScoping())
        let liveGrant = try live.selectedProjectFolder(fixture.projectRoot)
        _ = try session.arm(attempt.input, using: liveGrant)
        liveGrant.close(); session.close()

        guard case .projectReauthorizationRequired(let wrongCandidate) =
            try store.classifyStartup(profileID: profileID) else {
            return XCTFail("missing candidate")
        }
        let wrong = fixture.root.appendingPathComponent("wrong", isDirectory: true)
        try FileManager.default.createDirectory(at: wrong, withIntermediateDirectories: false)
        let before = try fixture.projectSnapshot()
        let wrongRequest = try store.projectSelectionRequest(
            for: wrongCandidate, scoping: RecoveryTestScoping())
        XCTAssertThrowsError(try wrongRequest.selectedProjectFolder(wrong)) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .changed)
        }
        XCTAssertEqual(try fixture.projectSnapshot(), before)

        guard case .projectReauthorizationRequired(let staleCandidate) =
            try store.classifyStartup(profileID: profileID) else {
            return XCTFail("missing second candidate")
        }
        let staleRequest = try store.projectSelectionRequest(
            for: staleCandidate, scoping: RecoveryTestScoping())
        let staleGrant = try staleRequest.selectedProjectFolder(fixture.projectRoot)
        let anchor = fixture.profile(profileID).appendingPathComponent("active")
            .appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.anchorLeaf)
        var changed = try Data(contentsOf: anchor)
        changed.append(0x20)
        try changed.write(to: anchor)
        XCTAssertThrowsError(try store.classifyProject(
            candidate: staleCandidate, using: staleGrant))
        XCTAssertEqual(try fixture.projectSnapshot(), before)
        staleGrant.close()
    }

    func testCreatedInfrastructureHasExactPrivateShapeAndPermanentLock() throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let profileID = UUID()
        let budget = ProjectResourceBudget()
        let session = try ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: budget)
            .beginSession(profileID: profileID)
        session.close()
        let recovery = fixture.appRoot.appendingPathComponent("source-save-recovery")
        let profile = fixture.profile(profileID)
        let lock = profile.appendingPathComponent(".recovery.lock")
        XCTAssertEqual(try RecoveryStoreFixture.mode(recovery), 0o700)
        XCTAssertEqual(try RecoveryStoreFixture.mode(profile), 0o700)
        XCTAssertEqual(try RecoveryStoreFixture.mode(lock), 0o600)
        XCTAssertEqual(try RecoveryStoreFixture.owner(recovery), geteuid())
        XCTAssertEqual(try RecoveryStoreFixture.owner(profile), geteuid())
        XCTAssertEqual(try RecoveryStoreFixture.owner(lock), geteuid())
        XCTAssertEqual(try RecoveryStoreFixture.flags(recovery), 0)
        XCTAssertEqual(try RecoveryStoreFixture.flags(profile), 0)
        XCTAssertEqual(try RecoveryStoreFixture.flags(lock), 0)
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testBoundedEnumerationRejectsKnownMaximumPlusOneWithoutChangingBytes() throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let profileID = UUID()
        let profile = fixture.profile(profileID)
        let active = profile.appendingPathComponent("active", isDirectory: true)
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        XCTAssertEqual(Darwin.chmod(
            profile.deletingLastPathComponent().path, 0o700), 0)
        XCTAssertEqual(Darwin.chmod(profile.path, 0o700), 0)
        XCTAssertEqual(Darwin.chmod(active.path, 0o700), 0)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: profile.appendingPathComponent(".recovery.lock").path,
            contents: Data(), attributes: [.posixPermissions: 0o600]))
        for index in 0..<8 {
            XCTAssertTrue(FileManager.default.createFile(
                atPath: active.appendingPathComponent("unknown-\(index)").path,
                contents: Data([UInt8(index)]), attributes: [.posixPermissions: 0o600]))
        }
        let before = try fixture.snapshot()
        XCTAssertEqual(try ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget())
            .classifyStartup(profileID: profileID), .unknownRetained)
        XCTAssertEqual(try fixture.snapshot(), before)
    }

    func testOversizedObjectAndSymlinkAreRejectedBeforePayloadTrust() throws {
        for corruption in ["oversized", "symlink"] {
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
            let active = fixture.profile(profileID).appendingPathComponent("active")
            if corruption == "oversized" {
                let baseline = active.appendingPathComponent(
                    ProjectFileWriteRecoveryRecordCodec.baselineLeaf)
                let descriptor = Darwin.open(baseline.path, O_WRONLY | O_CLOEXEC)
                XCTAssertGreaterThanOrEqual(descriptor, 0)
                XCTAssertEqual(Darwin.ftruncate(descriptor, 1_048_577), 0)
                XCTAssertEqual(Darwin.close(descriptor), 0)
                XCTAssertEqual(try store.classifyStartup(profileID: profileID),
                               .unsupportedRetained)
            } else {
                let anchor = active.appendingPathComponent(
                    ProjectFileWriteRecoveryRecordCodec.anchorLeaf)
                try FileManager.default.removeItem(at: anchor)
                XCTAssertEqual(Darwin.symlink("baseline.bytes", anchor.path), 0)
                XCTAssertEqual(try store.classifyStartup(profileID: profileID),
                               .corruptRetained)
            }
        }
    }

    func testEveryProjectPublicationFaultRetainsAnchorAndNeverMutatesSource() throws {
        let boundaries: [ProjectFileWriteRecoveryStoreBoundary] = [
            .createProjectNamespace, .syncProjectRoot, .createNamespaceReady,
            .writeNamespaceReady, .syncNamespaceReadyFile, .syncProjectNamespace,
        ]
        for boundary in boundaries {
            let fixture = try RecoveryStoreFixture()
            defer { fixture.remove() }
            let profileID = UUID()
            let attempt = try fixture.makeAttempt(profileID: profileID)
            let sourceBefore = try fixture.sourceSnapshot()
            let hit = RecoveryBoundaryRecorder()
            let store = ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: ProjectResourceBudget(),
                checkpoint: {
                    hit.record($0)
                    if $0 == boundary { throw RecoveryInjectedFailure() }
                })
            let session = try store.beginSession(profileID: profileID)
            let request = try session.projectSelectionRequest(
                expectedRootIdentity: attempt.input.projectRootIdentity,
                scoping: RecoveryTestScoping())
            let grant = try request.selectedProjectFolder(fixture.projectRoot)
            XCTAssertThrowsError(try session.arm(attempt.input, using: grant),
                                 boundary.rawValue)
            XCTAssertTrue(hit.values.contains(boundary))
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: fixture.profile(profileID).appendingPathComponent("active")
                    .appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.anchorLeaf).path))
            XCTAssertEqual(try fixture.sourceSnapshot(), sourceBefore)
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: attempt.transactionDirectory
                    .appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf).path))
            grant.close(); session.close()
            XCTAssertThrowsError(try store.beginSession(profileID: profileID))
        }
    }

    func testPrivateAppSlotModeDriftIsCorruptAndNeverRepaired() throws {
        for target in ["app", "recovery", "profile", "lock", "active"] {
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
            let profile = fixture.profile(profileID)
            let url: URL
            switch target {
            case "app": url = fixture.appRoot
            case "recovery": url = profile.deletingLastPathComponent()
            case "profile": url = profile
            case "lock": url = profile.appendingPathComponent(".recovery.lock")
            default: url = profile.appendingPathComponent("active")
            }
            let driftMode: mode_t = target == "lock" ? 0o644 : 0o755
            XCTAssertEqual(Darwin.chmod(url.path, driftMode), 0)
            let before = try fixture.snapshot()
            XCTAssertEqual(try store.classifyStartup(profileID: profileID),
                           .corruptRetained, target)
            XCTAssertEqual(try fixture.snapshot(), before, target)
        }
    }

    func testArmingFitsExactlySevenAdditionalDescriptorBudgetUnits() throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let profileID = UUID()
        let attempt = try fixture.makeAttempt(profileID: profileID)
        let budget = ProjectResourceBudget()
        // One unit remains owned by the already-budgeted scoped project grant;
        // the recovery store may require no more than seven further units.
        let occupied = try budget.reserve([.init(.fileDescriptor, 88)])
        let store = ProjectFileWriteRecoveryStore(appRoot: fixture.appRoot, budget: budget)
        let session = try store.beginSession(profileID: profileID)
        let request = try session.projectSelectionRequest(
            expectedRootIdentity: attempt.input.projectRootIdentity,
            scoping: RecoveryTestScoping())
        let grant = try request.selectedProjectFolder(fixture.projectRoot)

        XCTAssertEqual(try session.arm(attempt.input, using: grant).classification,
                       .namespaceReadyPreStage)
        XCTAssertLessThanOrEqual(budget.snapshot().count(.fileDescriptor), 96)
        grant.close(); session.close(); occupied.release()
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testRestartClassificationFitsSevenAdditionalDescriptorBudgetUnits()
        throws {
        for state in [
            RecoveryFutureFixtureState.stageReadyPreCommit,
            .verifiedCleanup(prefix: 0),
        ] {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            let profileID = UUID()
            let attempt = try fixture.makeAttempt(profileID: profileID)
            try fixture.arm(
                store: ProjectFileWriteRecoveryStore(
                    appRoot: fixture.appRoot, budget: ProjectResourceBudget()),
                profileID: profileID, attempt: attempt)
            try fixture.installFutureState(
                state, profileID: profileID, attempt: attempt)

            let budget = ProjectResourceBudget()
            let occupied = try budget.reserve([.init(.fileDescriptor, 88)])
            let store = ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: budget)
            guard case .projectReauthorizationRequired(let candidate) =
                try store.classifyStartup(profileID: profileID) else {
                occupied.release(); XCTFail("\(state): missing candidate"); continue
            }
            let request = try store.projectSelectionRequest(
                for: candidate, scoping: RecoveryTestScoping())
            let grant = try request.selectedProjectFolder(fixture.projectRoot)

            _ = try store.classifyProject(candidate: candidate, using: grant)

            XCTAssertLessThanOrEqual(
                budget.snapshot().count(.fileDescriptor), 89, "\(state)")
            grant.close(); occupied.release()
            XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
        }
    }

    func testCreateRaceCollisionNeverAdoptsWinner() throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let profileID = UUID()
        let transactionID = UUID()
        let attempt = try fixture.makeAttempt(
            profileID: profileID, transactionID: transactionID)
        let created = RecoveryBoundaryRecorder()
        let sentinel = attempt.transactionDirectory.appendingPathComponent("other-owner")
        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget(),
            checkpoint: { boundary in
                guard boundary == .createProjectNamespace,
                      !created.values.contains(boundary) else { return }
                created.record(boundary)
                try FileManager.default.createDirectory(
                    at: attempt.transactionDirectory,
                    withIntermediateDirectories: false)
                try Data("race winner".utf8).write(to: sentinel)
            })
        let session = try store.beginSession(profileID: profileID)
        let request = try session.projectSelectionRequest(
            expectedRootIdentity: attempt.input.projectRootIdentity,
            scoping: RecoveryTestScoping())
        let grant = try request.selectedProjectFolder(fixture.projectRoot)

        XCTAssertThrowsError(try session.arm(attempt.input, using: grant)) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .collision)
        }
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("race winner".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(
            atPath: attempt.transactionDirectory.path), ["other-owner"])
        grant.close(); session.close()
    }

    func testRealAPFSProjectDirectoryLinkCountTransitionClassifiesAcrossPublication()
        throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let profileID = UUID()
        let attempt = try fixture.makeAttempt(profileID: profileID)
        let rootBeforePublication = try fixture.recoveryIdentity(fixture.projectRoot)
        XCTAssertEqual(rootBeforePublication, attempt.input.projectRootIdentity)

        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget())
        let session = try store.beginSession(profileID: profileID)
        let request = try session.projectSelectionRequest(
            expectedRootIdentity: attempt.input.projectRootIdentity,
            scoping: RecoveryTestScoping())
        let grant = try request.selectedProjectFolder(fixture.projectRoot)
        XCTAssertEqual(try session.arm(attempt.input, using: grant).classification,
                       .namespaceReadyPreStage)

        let rootAfterPublication = try fixture.recoveryIdentity(fixture.projectRoot)
        XCTAssertTrue(ProjectFileWriteRecoveryIdentityContinuity.validLinkCount(
            rootBeforePublication.linkCount))
        XCTAssertTrue(ProjectFileWriteRecoveryIdentityContinuity.validLinkCount(
            rootAfterPublication.linkCount))
        XCTAssertNotEqual(rootAfterPublication.linkCount,
                          rootBeforePublication.linkCount)
        XCTAssertTrue(ProjectFileWriteRecoveryIdentityContinuity.directory(
            rootBeforePublication, rootAfterPublication))

        let active = fixture.profile(profileID).appendingPathComponent(
            "active", isDirectory: true)
        let anchor = try ProjectFileWriteRecoveryRecordCodec.decodeAnchor(
            Data(contentsOf: active.appendingPathComponent(
                ProjectFileWriteRecoveryRecordCodec.anchorLeaf)))
        let namespace = try ProjectFileWriteRecoveryRecordCodec.decodeNamespaceReady(
            Data(contentsOf: attempt.transactionDirectory.appendingPathComponent(
                ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf)))
        XCTAssertEqual(anchor.project.rootIdentity, rootBeforePublication)
        XCTAssertEqual(namespace.project.rootIdentity, rootAfterPublication)

        grant.close(); session.close()
        guard case .projectReauthorizationRequired(let candidate) =
            try store.classifyStartup(profileID: profileID) else {
            return XCTFail("expected project reauthorization")
        }
        let recoveryRequest = try store.projectSelectionRequest(
            for: candidate, scoping: RecoveryTestScoping())
        let recoveryGrant = try recoveryRequest.selectedProjectFolder(fixture.projectRoot)
        XCTAssertEqual(try store.classifyProject(
            candidate: candidate, using: recoveryGrant), .namespaceReadyPreStage)
        recoveryGrant.close()
    }

    func testRecoveryRootChildGrowthRemainsClassifiableButStableDriftDoesNot()
        throws {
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

        let recoveryRoot = fixture.profile(profileID).deletingLastPathComponent()
        let otherProfile = recoveryRoot.appendingPathComponent(
            UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(
            at: otherProfile, withIntermediateDirectories: false)
        XCTAssertEqual(Darwin.chmod(otherProfile.path, 0o700), 0)
        guard case .projectReauthorizationRequired =
            try store.classifyStartup(profileID: profileID) else {
            return XCTFail("legal recovery-root child growth must remain classifiable")
        }

        XCTAssertEqual(Darwin.chmod(recoveryRoot.path, 0o755), 0)
        XCTAssertEqual(try store.classifyStartup(profileID: profileID),
                       .corruptRetained)
    }

    func testArmingAcceptsOnlyProjectRootAndSourceParentLinkGrowth() throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let profileID = UUID()
        let attempt = try fixture.makeAttempt(profileID: profileID)
        let unrelated = fixture.projectRoot.appendingPathComponent(
            "unrelated-directory", isDirectory: true)
        try FileManager.default.createDirectory(
            at: unrelated, withIntermediateDirectories: false)
        let currentRoot = try fixture.recoveryIdentity(fixture.projectRoot)
        XCTAssertTrue(ProjectFileWriteRecoveryIdentityContinuity.directory(
            attempt.input.projectRootIdentity, currentRoot))
        XCTAssertNotEqual(attempt.input.projectRootIdentity.linkCount,
                          currentRoot.linkCount)

        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget())
        let session = try store.beginSession(profileID: profileID)
        let request = try session.projectSelectionRequest(
            expectedRootIdentity: attempt.input.projectRootIdentity,
            scoping: RecoveryTestScoping())
        let grant = try request.selectedProjectFolder(fixture.projectRoot)
        XCTAssertEqual(try session.arm(attempt.input, using: grant).classification,
                       .namespaceReadyPreStage)
        grant.close(); session.close()
    }

    func testPrivateDirectoryProductionPredicateRejectsInvalidLinkCounts() throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let valid = try fixture.recoveryIdentity(fixture.appRoot)
        XCTAssertTrue(ProjectFileWriteRecoveryStore
            .privateDirectoryIdentityIsValid(valid))
        XCTAssertFalse(ProjectFileWriteRecoveryStore.privateDirectoryIdentityIsValid(
            fixture.identity(valid, linkCount: 0)))
        if UInt64(nlink_t.max) < UInt64.max {
            XCTAssertFalse(ProjectFileWriteRecoveryStore
                .privateDirectoryIdentityIsValid(fixture.identity(
                    valid, linkCount: UInt64(nlink_t.max) + 1)))
        }
    }

    func testNamespaceReadyRecordsFreshDirectoryPhaseIdentities() throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let profileID = UUID()
        let attempt = try fixture.makeAttempt(profileID: profileID)
        let profile = fixture.profile(profileID)
        let recoveryRoot = profile.deletingLastPathComponent()
        let active = profile.appendingPathComponent("active", isDirectory: true)
        let recoveryChild = recoveryRoot.appendingPathComponent(
            UUID().uuidString.lowercased(), isDirectory: true)
        let activeChild = active.appendingPathComponent("phase-child", isDirectory: true)
        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget(),
            checkpoint: { boundary in
                guard boundary == .syncAppAfterAnchor else { return }
                try FileManager.default.createDirectory(
                    at: recoveryChild, withIntermediateDirectories: false)
                try FileManager.default.createDirectory(
                    at: activeChild, withIntermediateDirectories: false)
                guard Darwin.chmod(recoveryChild.path, 0o700) == 0,
                      Darwin.chmod(activeChild.path, 0o700) == 0 else {
                    throw RecoveryInjectedFailure()
                }
            })
        let session = try store.beginSession(profileID: profileID)
        let request = try session.projectSelectionRequest(
            expectedRootIdentity: attempt.input.projectRootIdentity,
            scoping: RecoveryTestScoping())
        let grant = try request.selectedProjectFolder(fixture.projectRoot)
        _ = try session.arm(attempt.input, using: grant)

        let anchor = try ProjectFileWriteRecoveryRecordCodec.decodeAnchor(
            Data(contentsOf: active.appendingPathComponent(
                ProjectFileWriteRecoveryRecordCodec.anchorLeaf)))
        let namespace = try ProjectFileWriteRecoveryRecordCodec.decodeNamespaceReady(
            Data(contentsOf: attempt.transactionDirectory.appendingPathComponent(
                ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf)))
        XCTAssertEqual(namespace.slot.recoveryRootIdentity,
                       try fixture.recoveryIdentity(recoveryRoot))
        XCTAssertEqual(namespace.slot.activeIdentity,
                       try fixture.recoveryIdentity(active))
        XCTAssertEqual(namespace.slot.lockIdentity, anchor.slot.lockIdentity)
        XCTAssertEqual(namespace.slot.slotGeneration, anchor.slot.slotGeneration)
        XCTAssertNotEqual(namespace.slot.recoveryRootIdentity.linkCount,
                          anchor.slot.recoveryRootIdentity.linkCount)
        XCTAssertNotEqual(namespace.slot.activeIdentity.linkCount,
                          anchor.slot.activeIdentity.linkCount)

        try FileManager.default.removeItem(at: activeChild)
        try FileManager.default.removeItem(at: recoveryChild)
        grant.close(); session.close()
    }

    func testOpenedButUnlinkedDirectoryIdentityFailsClosedAtZeroLinks() throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let directory = fixture.root.appendingPathComponent(
            "opened-then-unlinked", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false)
        let before = try fixture.recoveryIdentity(directory)
        let descriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { XCTAssertEqual(Darwin.close(descriptor), 0) }

        XCTAssertEqual(Darwin.rmdir(directory.path), 0)
        var metadata = Darwin.stat()
        XCTAssertEqual(Darwin.fstat(descriptor, &metadata), 0)
        guard metadata.st_nlink == 0 else {
            throw XCTSkip(
                "this APFS kernel retains the opened directory link count after unlink")
        }
        let after = ProjectFileWriteRecoveryIdentityV1(
            device: UInt64(metadata.st_dev), inode: UInt64(metadata.st_ino),
            generation: UInt64(metadata.st_gen), kind: .directory,
            linkCount: UInt64(metadata.st_nlink), owner: UInt64(metadata.st_uid),
            group: UInt64(metadata.st_gid),
            permissions: UInt64(metadata.st_mode & 0o7777),
            flags: UInt64(metadata.st_flags))
        XCTAssertFalse(ProjectFileWriteRecoveryIdentityContinuity.directory(before, after))
    }
}

final class RecoveryStoreFixture {
    let root: URL
    let appRoot: URL
    let projectRoot: URL
    let source: URL

    init() throws {
        let template = FileManager.default.temporaryDirectory
            .appendingPathComponent("fusion-recovery-store-XXXXXX").path
        var bytes = template.utf8CString
        let pointer = bytes.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress!) }
        guard let pointer else {
            throw POSIXError(.EIO)
        }
        root = URL(fileURLWithFileSystemRepresentation: pointer,
                   isDirectory: true, relativeTo: nil)
        appRoot = root.appendingPathComponent("app", isDirectory: true)
        projectRoot = root.appendingPathComponent("project", isDirectory: true)
        source = projectRoot.appendingPathComponent("source.txt")
        try FileManager.default.createDirectory(at: appRoot, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: false)
        XCTAssertEqual(Darwin.chmod(appRoot.path, 0o700), 0)
        XCTAssertEqual(Darwin.chmod(projectRoot.path, 0o700), 0)
    }

    /// Reopens only an exact test-owned directory tree; no chmod, source write,
    /// namespace creation or automatic removal occurs during attachment.
    init(existingRoot: URL) throws {
        guard existingRoot.lastPathComponent.hasPrefix("fusion-recovery-store-") else { throw POSIXError(.EINVAL) }
        root = existingRoot
        appRoot = root.appendingPathComponent("app", isDirectory: true)
        projectRoot = root.appendingPathComponent("project", isDirectory: true)
        source = projectRoot.appendingPathComponent("source.txt")
        for directory in [root, appRoot, projectRoot] {
            var metadata = Darwin.stat()
            guard Darwin.lstat(directory.path, &metadata) == 0,
                  metadata.st_mode & S_IFMT == S_IFDIR,
                  metadata.st_uid == getuid() else { throw POSIXError(.EINVAL) }
        }
    }

    func profile(_ id: UUID) -> URL {
        appRoot.appendingPathComponent("source-save-recovery", isDirectory: true)
            .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
    }

    private func observedContract(source: URL, baseline: Data, path: ProjectRelativePath) throws
        -> ProjectFileWriteSourceContract {
        let descriptor = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        defer { _ = Darwin.close(descriptor) }
        var metadata = Darwin.stat()
        guard Darwin.fstat(descriptor, &metadata) == 0 else { throw POSIXError(.EIO) }
        let observation = try baseline.withUnsafeBytes {
            try ProjectFileWriteSourceObserver().observe(descriptor: descriptor,
                expectedIdentity: ProjectDescriptorIdentity(metadata: metadata), baseline: $0)
        }
        return try ProjectFileWriteSourceContractCodec.decode(
            ProjectFileWriteSourceContractCodec.encode(path: path, observation: observation))
    }

    func makeAttempt(profileID: UUID, transactionID: UUID = UUID()) throws
        -> RecoveryAttemptFixture {
        let baseline = Data("before\n".utf8)
        let proposal = Data("after\n".utf8)
        try baseline.write(to: source)
        XCTAssertEqual(Darwin.chmod(source.path, 0o644), 0)
        let rootIdentity = try recoveryIdentity(projectRoot)
        let sourceIdentity = try recoveryIdentity(source)
        let parentIdentity = rootIdentity
        let contract = try observedContract(
            source: source, baseline: baseline,
            path: ProjectRelativePath(components: [ProjectRawName(bytes: Data("source.txt".utf8))]))
        let input = ProjectFileWriteRecoveryAttemptInput(
            attemptKey: recoveryStoreAttemptKey(), transactionID: transactionID,
            projectRootIdentity: rootIdentity, sourceIdentity: sourceIdentity,
            sourceParentIdentity: parentIdentity, baseline: baseline,
            proposal: proposal,
            sourceContract: try ProjectFileWriteSourceContractCodec.encode(contract))
        let leaf = try ProjectFileWriteRecoveryRecordCodec.transactionDirectoryLeaf(
            transactionID: transactionID.uuidString.lowercased())
        return RecoveryAttemptFixture(
            input: input,
            transactionDirectory: projectRoot.appendingPathComponent(leaf, isDirectory: true))
    }

    func makeNestedAttempt(profileID: UUID) throws
        -> (RecoveryAttemptFixture, URL) {
        let directory = projectRoot.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false)
        let nestedSource = directory.appendingPathComponent("source.txt")
        let baseline = Data("nested-before\n".utf8)
        let proposal = Data("nested-after\n".utf8)
        try baseline.write(to: nestedSource)
        XCTAssertEqual(Darwin.chmod(nestedSource.path, 0o644), 0)
        let rootIdentity = try recoveryIdentity(projectRoot)
        let sourceIdentity = try recoveryIdentity(nestedSource)
        let parentIdentity = try recoveryIdentity(directory)
        let contract = try observedContract(
            source: nestedSource, baseline: baseline,
            path: ProjectRelativePath(components: [
                ProjectRawName(bytes: Data("nested".utf8)),
                ProjectRawName(bytes: Data("source.txt".utf8)),
            ]))
        let transactionID = UUID()
        let input = ProjectFileWriteRecoveryAttemptInput(
            attemptKey: recoveryStoreAttemptKey(), transactionID: transactionID,
            projectRootIdentity: rootIdentity, sourceIdentity: sourceIdentity,
            sourceParentIdentity: parentIdentity, baseline: baseline,
            proposal: proposal,
            sourceContract: try ProjectFileWriteSourceContractCodec.encode(contract))
        let leaf = try ProjectFileWriteRecoveryRecordCodec.transactionDirectoryLeaf(
            transactionID: transactionID.uuidString.lowercased())
        return (RecoveryAttemptFixture(
            input: input,
            transactionDirectory: projectRoot.appendingPathComponent(
                leaf, isDirectory: true)), nestedSource)
    }

    func sourceSnapshot() throws -> RecoveryStoreSnapshotEntry {
        try snapshotEntry(source)
    }

    func snapshotAll() throws -> [String: RecoveryStoreSnapshotEntry] {
        try snapshot(root: root)
    }

    func projectSnapshot() throws -> [String: RecoveryStoreSnapshotEntry] {
        try snapshot(root: projectRoot)
    }

    func snapshot() throws -> [String: RecoveryStoreSnapshotEntry] {
        try snapshot(root: appRoot)
    }

    private func snapshot(root snapshotRoot: URL) throws
        -> [String: RecoveryStoreSnapshotEntry] {
        let rootPath = snapshotRoot.path
        guard let enumerator = FileManager.default.enumerator(
            at: snapshotRoot,
            includingPropertiesForKeys: nil,
            options: [],
            errorHandler: { _, _ in false }) else {
            throw POSIXError(.EIO)
        }
        var result = [String: RecoveryStoreSnapshotEntry]()
        for case let url as URL in enumerator {
            let relative = String(url.path.dropFirst(rootPath.count + 1))
            result[relative] = try snapshotEntry(url)
        }
        return result
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    static func mode(_ url: URL) throws -> mode_t {
        var value = Darwin.stat()
        guard Darwin.lstat(url.path, &value) == 0 else { throw POSIXError(.EIO) }
        return value.st_mode & 0o7777
    }

    static func owner(_ url: URL) throws -> uid_t {
        var value = Darwin.stat()
        guard Darwin.lstat(url.path, &value) == 0 else { throw POSIXError(.EIO) }
        return value.st_uid
    }

    static func flags(_ url: URL) throws -> UInt32 {
        var value = Darwin.stat()
        guard Darwin.lstat(url.path, &value) == 0 else { throw POSIXError(.EIO) }
        return value.st_flags
    }


    private func snapshotEntry(_ url: URL) throws -> RecoveryStoreSnapshotEntry {
        var metadata = Darwin.stat()
        guard Darwin.lstat(url.path, &metadata) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let kind = metadata.st_mode & mode_t(S_IFMT)
        return RecoveryStoreSnapshotEntry(
            kind: kind, permissions: metadata.st_mode & 0o7777,
            device: metadata.st_dev, inode: metadata.st_ino,
            size: metadata.st_size,
            bytes: kind == mode_t(S_IFREG) ? try Data(contentsOf: url) : nil)
    }

    func recoveryIdentity(_ url: URL) throws
        -> ProjectFileWriteRecoveryIdentityV1 {
        var value = Darwin.stat()
        guard Darwin.lstat(url.path, &value) == 0 else { throw POSIXError(.EIO) }
        let kind: ProjectFileWriteRecoveryObjectKind
        switch value.st_mode & mode_t(S_IFMT) {
        case mode_t(S_IFREG): kind = .regular
        case mode_t(S_IFDIR): kind = .directory
        case mode_t(S_IFLNK): kind = .symlink
        default: kind = .other
        }
        return ProjectFileWriteRecoveryIdentityV1(
            device: UInt64(value.st_dev), inode: UInt64(value.st_ino),
            generation: UInt64(value.st_gen), kind: kind,
            linkCount: UInt64(value.st_nlink), owner: UInt64(value.st_uid),
            group: UInt64(value.st_gid),
            permissions: UInt64(value.st_mode & 0o7777),
            flags: UInt64(value.st_flags))
    }

    func identity(
        _ value: ProjectFileWriteRecoveryIdentityV1,
        linkCount: UInt64
    ) -> ProjectFileWriteRecoveryIdentityV1 {
        ProjectFileWriteRecoveryIdentityV1(
            device: value.device, inode: value.inode,
            generation: value.generation, kind: value.kind,
            linkCount: linkCount, owner: value.owner, group: value.group,
            permissions: value.permissions, flags: value.flags)
    }

    func identity(
        _ value: ProjectFileWriteRecoveryIdentityV1,
        owner: UInt64? = nil,
        permissions: UInt64? = nil,
        flags: UInt64? = nil
    ) -> ProjectFileWriteRecoveryIdentityV1 {
        ProjectFileWriteRecoveryIdentityV1(
            device: value.device, inode: value.inode,
            generation: value.generation, kind: value.kind,
            linkCount: value.linkCount, owner: owner ?? value.owner,
            group: value.group, permissions: permissions ?? value.permissions,
            flags: flags ?? value.flags)
    }

    func arm(
        store: ProjectFileWriteRecoveryStore,
        profileID: UUID,
        attempt: RecoveryAttemptFixture
    ) throws {
        let session = try store.beginSession(profileID: profileID)
        let request = try session.projectSelectionRequest(
            expectedRootIdentity: attempt.input.projectRootIdentity,
            scoping: RecoveryTestScoping())
        let grant = try request.selectedProjectFolder(projectRoot)
        _ = try session.arm(attempt.input, using: grant)
        grant.close(); session.close()
    }

    func installFutureState(
        _ state: RecoveryFutureFixtureState,
        profileID: UUID,
        attempt: RecoveryAttemptFixture
    ) throws {
        let active = profile(profileID).appendingPathComponent(
            "active", isDirectory: true)
        let anchorURL = active.appendingPathComponent(
            ProjectFileWriteRecoveryRecordCodec.anchorLeaf)
        let namespaceURL = attempt.transactionDirectory.appendingPathComponent(
            ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf)
        let stageURL = attempt.transactionDirectory.appendingPathComponent(
            ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf)
        let anchor = try ProjectFileWriteRecoveryRecordCodec.decodeAnchor(
            Data(contentsOf: anchorURL))
        _ = try ProjectFileWriteRecoveryRecordCodec.decodeNamespaceReady(
            Data(contentsOf: namespaceURL))

        try attempt.input.proposal.write(to: stageURL, options: .withoutOverwriting)
        XCTAssertEqual(Darwin.chmod(stageURL.path, 0o644), 0)
        let sourceContract = try ProjectFileWriteSourceContractCodec.decode(attempt.input.sourceContract)
        // Foundation may add an accepted provenance xattr when making these
        // disposable files. Model the actual captured contract, not empty
        // metadata, and reproduce that exact supported state on the stage.
        for xattr in sourceContract.metadata.xattrs {
            let name = xattr.name.map { CChar(bitPattern: $0) } + [0]
            let result = xattr.value.withUnsafeBytes { bytes in
                name.withUnsafeBufferPointer { name in
                    Darwin.setxattr(stageURL.path, name.baseAddress!, bytes.baseAddress, bytes.count, 0, 0)
                }
            }
            guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        let stageDescriptor = Darwin.open(stageURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard stageDescriptor >= 0 else { throw POSIXError(.EIO) }
        defer { _ = Darwin.close(stageDescriptor) }
        XCTAssertEqual(try ProjectFileWriteStageWorker().verifyExisting(descriptor: stageDescriptor,
            bytes: attempt.input.proposal, contract: sourceContract), try recoveryIdentity(stageURL))
        if state == .stageUnpublished { return }

        let stageValue = StoreStageReadyV1(
            schemaVersion: 1, recordKind: "stageReady",
            transaction: anchor.transaction,
            slot: try currentSlot(anchor: anchor, profileID: profileID),
            recordLinks: StoreStageReadyLinksV1(
                anchor: try recordLink(anchorURL,
                    leaf: ProjectFileWriteRecoveryRecordCodec.anchorLeaf),
                namespaceReady: try recordLink(namespaceURL,
                    leaf: ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf)),
            project: ProjectFileWriteRecoveryProjectV1(
                rootIdentity: try recoveryIdentity(projectRoot),
                transactionDirectoryIdentity:
                    try recoveryIdentity(attempt.transactionDirectory)),
            stage: StoreStageV1(
                identity: try recoveryIdentity(stageURL),
                leaf: ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf,
                payload: payload(attempt.input.proposal),
                sourceContract: payload(attempt.input.sourceContract)),
            syncEvidence: StoreStageReadySyncV1(
                stageFileSynced: true, transactionDirectorySynced: true,
                projectRootSynced: true))
        let stageReadyURL = active.appendingPathComponent(
            ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf)
        try canonicalJSON(stageValue).write(
            to: stageReadyURL, options: .withoutOverwriting)
        XCTAssertEqual(Darwin.chmod(stageReadyURL.path, 0o600), 0)
        if state == .stageReadyPreCommit { return }

        let temporary = attempt.transactionDirectory.appendingPathComponent("swap.tmp")
        XCTAssertEqual(Darwin.rename(source.path, temporary.path), 0)
        XCTAssertEqual(Darwin.rename(stageURL.path, source.path), 0)
        XCTAssertEqual(Darwin.rename(temporary.path, stageURL.path), 0)
        if state == .postCommitUnverified { return }

        guard case .verifiedCleanup(let prefix) = state else {
            throw POSIXError(.EINVAL)
        }
        let stageReadyObject = try recoveryObject(stageReadyURL)
        let verified = StoreVerifiedV1(
            schemaVersion: 1, recordKind: "verified", cleanupPolicyVersion: 1,
            transaction: anchor.transaction,
            slot: try currentSlot(anchor: anchor, profileID: profileID),
            copies: anchor.copies,
            recordLinks: StoreVerifiedLinksV1(
                anchor: try recordLink(anchorURL,
                    leaf: ProjectFileWriteRecoveryRecordCodec.anchorLeaf),
                namespaceReady: try recordLink(namespaceURL,
                    leaf: ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf),
                stageReady: ProjectFileWriteRecoveryRecordLinkV1(
                    identity: stageReadyObject.identity,
                    leaf: ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf,
                    sha256: hexSHA256(stageReadyObject.bytes))),
            project: ProjectFileWriteRecoveryProjectV1(
                rootIdentity: try recoveryIdentity(projectRoot),
                transactionDirectoryIdentity:
                    try recoveryIdentity(attempt.transactionDirectory)),
            source: StoreVerifiedSourceV1(
                committed: StoreVerifiedEndpointV1(
                    identity: try recoveryIdentity(source),
                    payload: payload(attempt.input.proposal),
                    sourceContract: payload(attempt.input.sourceContract)),
                displaced: StoreVerifiedEndpointV1(
                    identity: try recoveryIdentity(stageURL),
                    payload: payload(attempt.input.baseline),
                    sourceContract: payload(attempt.input.sourceContract)),
                parentIdentity: try recoveryIdentity(projectRoot)),
            stage: StoreStageV1(
                identity: try recoveryIdentity(stageURL),
                leaf: ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf,
                payload: payload(attempt.input.baseline),
                sourceContract: payload(attempt.input.sourceContract)),
            syncEvidence: StoreVerifiedSyncV1(
                sourceFileSynced: true, sourceParentSynced: true,
                stageFileSynced: true, transactionDirectorySynced: true,
                projectRootSynced: true))
        let verifiedURL = active.appendingPathComponent(
            ProjectFileWriteRecoveryRecordCodec.verifiedLeaf)
        try canonicalJSON(verified).write(
            to: verifiedURL, options: .withoutOverwriting)
        XCTAssertEqual(Darwin.chmod(verifiedURL.path, 0o600), 0)

        let cleanup: [URL] = [
            stageURL, namespaceURL, attempt.transactionDirectory,
            active.appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.baselineLeaf),
            active.appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.proposalLeaf),
            active.appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.sourceContractLeaf),
            anchorURL, stageReadyURL,
        ]
        for url in cleanup.prefix(prefix) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func currentSlot(
        anchor: ProjectFileWriteAnchorV1, profileID: UUID
    ) throws -> ProjectFileWriteRecoverySlotV1 {
        let profileURL = profile(profileID)
        return ProjectFileWriteRecoverySlotV1(
            recoveryRootIdentity:
                try recoveryIdentity(profileURL.deletingLastPathComponent()),
            lockIdentity: try recoveryIdentity(
                profileURL.appendingPathComponent(".recovery.lock")),
            activeIdentity: try recoveryIdentity(
                profileURL.appendingPathComponent("active")),
            slotGeneration: anchor.slot.slotGeneration)
    }

    private func recoveryObject(_ url: URL) throws
        -> ProjectFileWriteRecoveryObject {
        ProjectFileWriteRecoveryObject(
            identity: try recoveryIdentity(url), bytes: try Data(contentsOf: url))
    }

    private func recordLink(_ url: URL, leaf: String) throws
        -> ProjectFileWriteRecoveryRecordLinkV1 {
        let object = try recoveryObject(url)
        return ProjectFileWriteRecoveryRecordLinkV1(
            identity: object.identity, leaf: leaf, sha256: hexSHA256(object.bytes))
    }

    private func payload(_ bytes: Data) -> ProjectFileWriteRecoveryPayloadLinkV1 {
        ProjectFileWriteRecoveryPayloadLinkV1(
            byteCount: UInt64(bytes.count), sha256: hexSHA256(bytes))
    }

    private func canonicalJSON<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private func hexSHA256(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

private func recoveryStoreAttemptKey() -> EditorWriteAttemptKey {
    EditorWriteAttemptKey(
        attemptID: UUID(),
        preconditionID: UUID(),
        documentID: UUID(),
        revision: 0,
        source: nil,
        ownerGeneration: UUID())
}

enum RecoveryFutureFixtureState: Equatable, CustomStringConvertible {
    case stageUnpublished
    case stageReadyPreCommit
    case postCommitUnverified
    case verifiedCleanup(prefix: Int)

    var description: String {
        switch self {
        case .stageUnpublished: return "stageUnpublished"
        case .stageReadyPreCommit: return "stageReadyPreCommit"
        case .postCommitUnverified: return "postCommitUnverified"
        case .verifiedCleanup(let prefix): return "verifiedCleanup(\(prefix))"
        }
    }
}

private struct StoreStageReadyLinksV1: Codable {
    let anchor: ProjectFileWriteRecoveryRecordLinkV1
    let namespaceReady: ProjectFileWriteRecoveryRecordLinkV1
}

private struct StoreStageV1: Codable {
    let identity: ProjectFileWriteRecoveryIdentityV1
    let leaf: String
    let payload: ProjectFileWriteRecoveryPayloadLinkV1
    let sourceContract: ProjectFileWriteRecoveryPayloadLinkV1
}

private struct StoreStageReadySyncV1: Codable {
    let stageFileSynced: Bool
    let transactionDirectorySynced: Bool
    let projectRootSynced: Bool
}

private struct StoreStageReadyV1: Codable {
    let schemaVersion: UInt64
    let recordKind: String
    let transaction: ProjectFileWriteRecoveryTransactionV1
    let slot: ProjectFileWriteRecoverySlotV1
    let recordLinks: StoreStageReadyLinksV1
    let project: ProjectFileWriteRecoveryProjectV1
    let stage: StoreStageV1
    let syncEvidence: StoreStageReadySyncV1
}

private struct StoreVerifiedLinksV1: Codable {
    let anchor: ProjectFileWriteRecoveryRecordLinkV1
    let namespaceReady: ProjectFileWriteRecoveryRecordLinkV1
    let stageReady: ProjectFileWriteRecoveryRecordLinkV1
}

private struct StoreVerifiedEndpointV1: Codable {
    let identity: ProjectFileWriteRecoveryIdentityV1
    let payload: ProjectFileWriteRecoveryPayloadLinkV1
    let sourceContract: ProjectFileWriteRecoveryPayloadLinkV1
}

private struct StoreVerifiedSourceV1: Codable {
    let committed: StoreVerifiedEndpointV1
    let displaced: StoreVerifiedEndpointV1
    let parentIdentity: ProjectFileWriteRecoveryIdentityV1
}

private struct StoreVerifiedSyncV1: Codable {
    let sourceFileSynced: Bool
    let sourceParentSynced: Bool
    let stageFileSynced: Bool
    let transactionDirectorySynced: Bool
    let projectRootSynced: Bool
}

private struct StoreVerifiedV1: Codable {
    let schemaVersion: UInt64
    let recordKind: String
    let cleanupPolicyVersion: UInt64
    let transaction: ProjectFileWriteRecoveryTransactionV1
    let slot: ProjectFileWriteRecoverySlotV1
    let copies: ProjectFileWriteRecoveryCopiesV1
    let recordLinks: StoreVerifiedLinksV1
    let project: ProjectFileWriteRecoveryProjectV1
    let source: StoreVerifiedSourceV1
    let stage: StoreStageV1
    let syncEvidence: StoreVerifiedSyncV1
}

struct RecoveryAttemptFixture {
    let input: ProjectFileWriteRecoveryAttemptInput
    let transactionDirectory: URL
}

final class RecoveryTestScoping: ProjectFileWriteRecoverySecurityScoping,
    @unchecked Sendable {
    private let lock = NSLock()
    private var starts = 0
    private var stops = 0
    func start(_ url: URL) -> Bool {
        lock.lock(); starts += 1; lock.unlock(); return true
    }
    func stop(_ url: URL) {
        lock.lock(); stops += 1; lock.unlock()
    }
    var counts: [Int] {
        lock.lock(); defer { lock.unlock() }; return [starts, stops]
    }
}

private final class RecoveryBoundaryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = [ProjectFileWriteRecoveryStoreBoundary]()
    func record(_ value: ProjectFileWriteRecoveryStoreBoundary) {
        lock.lock(); storage.append(value); lock.unlock()
    }
    var values: [ProjectFileWriteRecoveryStoreBoundary] {
        lock.lock(); defer { lock.unlock() }; return storage
    }
}

private struct RecoveryInjectedFailure: Error {}

private final class RecoveryResultBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<Value, Error>?
    func set(_ result: Result<Value, Error>) {
        lock.lock(); value = result; lock.unlock()
    }
    func get() throws -> Result<Value, Error> {
        lock.lock(); defer { lock.unlock() }
        return try XCTUnwrap(value)
    }
}

private final class RecoveryObjectBox<Value: AnyObject>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?
    func set(_ newValue: Value) {
        lock.lock(); value = newValue; lock.unlock()
    }
    func get() -> Value? {
        lock.lock(); defer { lock.unlock() }; return value
    }
}

struct RecoveryStoreSnapshotEntry: Equatable {
    let kind: mode_t
    let permissions: mode_t
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let bytes: Data?
}

extension ProjectFileWriteRecoveryStoreTests {
    func testT6CompletedFinalizationAllowsRepeatedAdmissionWithoutDeletingWitness() throws {
        let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
        let profileID = UUID()
        let budget = ProjectResourceBudget()
        let store = ProjectFileWriteRecoveryStore(appRoot: fixture.appRoot, budget: budget)
        let attempt = try fixture.makeAttempt(profileID: profileID)
        try fixture.arm(store: store, profileID: profileID, attempt: attempt)
        try fixture.installFutureState(.verifiedCleanup(prefix: 0), profileID: profileID, attempt: attempt)
        let final = try installT6Finalization(fixture, profileID: profileID, completed: true)
        try FileManager.default.removeItem(at: fixture.profile(profileID).appendingPathComponent("active"))
        try FileManager.default.removeItem(at: attempt.transactionDirectory)
        let before = try Data(contentsOf: final)
        XCTAssertEqual(try store.classifyStartup(profileID: profileID), .available)
        for _ in 0..<2 {
            let session = try store.beginSession(profileID: profileID)
            session.close()
            XCTAssertEqual(try Data(contentsOf: final), before)
        }
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testT6PendingBlocksBothAdmissionAndStartupEvenAfterActiveDisappears() throws {
        for hasActive in [false, true] {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            let profileID = UUID()
            let store = ProjectFileWriteRecoveryStore(appRoot: fixture.appRoot, budget: ProjectResourceBudget())
            let attempt = try fixture.makeAttempt(profileID: profileID)
            try fixture.arm(store: store, profileID: profileID, attempt: attempt)
            try fixture.installFutureState(.verifiedCleanup(prefix: 0), profileID: profileID, attempt: attempt)
            _ = try installT6Finalization(fixture, profileID: profileID, completed: false)
            if !hasActive {
                try FileManager.default.removeItem(at: fixture.profile(profileID).appendingPathComponent("active"))
            }
            XCTAssertNotEqual(try store.classifyStartup(profileID: profileID), .available)
            XCTAssertThrowsError(try store.beginSession(profileID: profileID))
        }
    }

    func testT6CompletedNeverOverridesActiveOrUnknownPublicationTemporary() throws {
        for retainActive in [false, true] {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            let profileID = UUID()
            let store = ProjectFileWriteRecoveryStore(appRoot: fixture.appRoot, budget: ProjectResourceBudget())
            let attempt = try fixture.makeAttempt(profileID: profileID)
            try fixture.arm(store: store, profileID: profileID, attempt: attempt)
            try fixture.installFutureState(.verifiedCleanup(prefix: 0), profileID: profileID, attempt: attempt)
            _ = try installT6Finalization(fixture, profileID: profileID, completed: true)
            if !retainActive {
                try FileManager.default.removeItem(at: fixture.profile(profileID).appendingPathComponent("active"))
                try Data("unpublished".utf8).write(to: fixture.profile(profileID)
                    .appendingPathComponent(ProjectFileWriteFinalizationCodec.nextLeaf))
            }
            XCTAssertNotEqual(try store.classifyStartup(profileID: profileID), .available)
            XCTAssertThrowsError(try store.beginSession(profileID: profileID))
        }
    }

    func testT6AdmissionRequiresCapacityForPendingAndCompletedGenerations() throws {
        for generation in [UInt64.max - 2, UInt64.max - 1, UInt64.max] {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            let profileID = UUID()
            let store = ProjectFileWriteRecoveryStore(appRoot: fixture.appRoot, budget: ProjectResourceBudget())
            let attempt = try fixture.makeAttempt(profileID: profileID)
            try fixture.arm(store: store, profileID: profileID, attempt: attempt)
            try fixture.installFutureState(.verifiedCleanup(prefix: 0), profileID: profileID, attempt: attempt)
            let final = try installT6Finalization(fixture, profileID: profileID, completed: true)
            let text = try XCTUnwrap(String(data: Data(contentsOf: final), encoding: .utf8))
            let changed = text.replacingOccurrences(of: "\"generation\":2", with: "\"generation\":\(generation)")
            XCTAssertNotEqual(changed, text)
            try Data(changed.utf8).write(to: final)
            XCTAssertEqual(try ProjectFileWriteFinalizationCodec.decode(Data(contentsOf: final)).generation, generation)
            try FileManager.default.removeItem(at: fixture.profile(profileID).appendingPathComponent("active"))
            try FileManager.default.removeItem(at: attempt.transactionDirectory)
            if generation == UInt64.max - 2 {
                XCTAssertEqual(try store.classifyStartup(profileID: profileID), .available)
                let session = try store.beginSession(profileID: profileID); session.close()
            } else {
                XCTAssertNotEqual(try store.classifyStartup(profileID: profileID), .available)
                XCTAssertThrowsError(try store.beginSession(profileID: profileID))
            }
        }
    }

    private func installT6Finalization(_ fixture: RecoveryStoreFixture, profileID: UUID,
                                       completed: Bool) throws -> URL {
        let profile = fixture.profile(profileID)
        let verifiedURL = profile.appendingPathComponent("active")
            .appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.verifiedLeaf)
        let verified = ProjectFileWriteRecoveryObject(identity: try fixture.recoveryIdentity(verifiedURL),
            bytes: try Data(contentsOf: verifiedURL))
        let final = profile.appendingPathComponent(ProjectFileWriteFinalizationCodec.currentLeaf)
        let pending = try ProjectFileWriteFinalizationCodec.pending(verified: verified,
            profileIdentity: fixture.recoveryIdentity(profile), predecessor: nil)
        try pending.write(to: final, options: .withoutOverwriting)
        XCTAssertEqual(Darwin.chmod(final.path, 0o600), 0)
        if completed {
            let object = ProjectFileWriteRecoveryObject(identity: try fixture.recoveryIdentity(final), bytes: pending)
            try ProjectFileWriteFinalizationCodec.completed(pending: object).write(to: final)
            XCTAssertEqual(Darwin.chmod(final.path, 0o600), 0)
        }
        return final
    }
}
extension ProjectFileWriteRecoveryStoreTests {
    func testT6RestartRetiresOnlyAuthenticatedPublicationTemporaryInBothDirections() throws {
        for afterSwap in [false, true] {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            let profileID = UUID()
            let budget = ProjectResourceBudget()
            let store = ProjectFileWriteRecoveryStore(appRoot: fixture.appRoot, budget: budget)
            let pair = try installT6CompletedPublicationPair(fixture, profileID: profileID, store: store, afterSwap: afterSwap)
            let currentBefore = try Data(contentsOf: pair.current)
            let currentIdentity = try fixture.recoveryIdentity(pair.current)
            let result = try store.classifyStartup(profileID: profileID)
            XCTAssertEqual(result, afterSwap ? .available : .partialRetained)
            XCTAssertFalse(FileManager.default.fileExists(atPath: pair.next.path))
            XCTAssertEqual(try Data(contentsOf: pair.current), currentBefore)
            XCTAssertEqual(try fixture.recoveryIdentity(pair.current), currentIdentity)
            XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
            if afterSwap {
                let session = try store.beginSession(profileID: profileID); session.close()
            } else { XCTAssertThrowsError(try store.beginSession(profileID: profileID)) }
        }
    }

    func testT6RestartPairRetirementRechecksObjectsAndFullNamedHierarchy() throws {
        for target in ["lock", "profile", "current", "next"] {
            let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
            let profileID = UUID()
            let initial = ProjectFileWriteRecoveryStore(appRoot: fixture.appRoot, budget: ProjectResourceBudget())
            let pair = try installT6CompletedPublicationPair(fixture, profileID: profileID, store: initial, afterSwap: true)
            let reached = RecoveryLockedCounter()
            let retained = RecoveryLockedURL()
            let profile = fixture.profile(profileID)
            let store = ProjectFileWriteRecoveryStore(appRoot: fixture.appRoot, budget: ProjectResourceBudget(), finalizationCheckpoint: { boundary in
                guard boundary.rawValue == "retirePublicationTemporary" else { return }
                let selected: URL
                switch target {
                case "profile": selected = profile
                case "lock": selected = profile.appendingPathComponent(".recovery.lock")
                case "current": selected = pair.current
                default: selected = pair.next
                }
                let moved = selected.appendingPathExtension("moved")
                try FileManager.default.moveItem(at: selected, to: moved)
                if target == "profile" {
                    try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
                    XCTAssertEqual(Darwin.chmod(selected.path, 0o700), 0)
                    retained.value = moved.appendingPathComponent(ProjectFileWriteFinalizationCodec.nextLeaf)
                } else {
                    try Data("foreign".utf8).write(to: selected, options: .withoutOverwriting)
                    XCTAssertEqual(Darwin.chmod(selected.path, 0o600), 0)
                    retained.value = target == "next" ? moved : pair.next
                }
                reached.increment()
            })
            XCTAssertNotEqual(try store.classifyStartup(profileID: profileID), .available)
            XCTAssertEqual(reached.value, 1, target)
            if let retained = retained.value {
                XCTAssertTrue(FileManager.default.fileExists(atPath: retained.path), target)
            }
        }
    }

    private func installT6CompletedPublicationPair(_ fixture: RecoveryStoreFixture, profileID: UUID,
        store: ProjectFileWriteRecoveryStore, afterSwap: Bool) throws -> (current: URL, next: URL) {
        let attempt = try fixture.makeAttempt(profileID: profileID)
        try fixture.arm(store: store, profileID: profileID, attempt: attempt)
        try fixture.installFutureState(.verifiedCleanup(prefix: 0), profileID: profileID, attempt: attempt)
        let current = try installT6Finalization(fixture, profileID: profileID, completed: false)
        let pending = ProjectFileWriteRecoveryObject(identity: try fixture.recoveryIdentity(current), bytes: try Data(contentsOf: current))
        let next = fixture.profile(profileID).appendingPathComponent(ProjectFileWriteFinalizationCodec.nextLeaf)
        try ProjectFileWriteFinalizationCodec.completed(pending: pending).write(to: next, options: .withoutOverwriting)
        XCTAssertEqual(Darwin.chmod(next.path, 0o600), 0)
        try FileManager.default.removeItem(at: fixture.profile(profileID).appendingPathComponent("active"))
        try FileManager.default.removeItem(at: attempt.transactionDirectory)
        if afterSwap {
            XCTAssertEqual(Darwin.renameatx_np(AT_FDCWD, current.path, AT_FDCWD, next.path, UInt32(RENAME_SWAP)), 0)
        }
        return (current, next)
    }
}
private final class RecoveryLockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
private final class RecoveryLockedURL: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: URL?
    var value: URL? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
extension ProjectFileWriteRecoveryStoreTests {
    func testT6PendingMustBindExactSurvivingVerifiedObjectBeforeReturningCandidate() throws {
        let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
        let profileID = UUID()
        let store = ProjectFileWriteRecoveryStore(appRoot: fixture.appRoot, budget: ProjectResourceBudget())
        let attempt = try fixture.makeAttempt(profileID: profileID)
        try fixture.arm(store: store, profileID: profileID, attempt: attempt)
        try fixture.installFutureState(.verifiedCleanup(prefix: 0), profileID: profileID, attempt: attempt)
        let profile = fixture.profile(profileID)
        let verifiedURL = profile.appendingPathComponent("active").appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.verifiedLeaf)
        let original = try Data(contentsOf: verifiedURL)
        let proof = try ProjectFileWriteRecoveryRecordCodec.inspectVerified(original)
        let text = try XCTUnwrap(String(data: original, encoding: .utf8))
        let altered = Data(text.replacingOccurrences(of: proof.transaction.attemptID, with: UUID().uuidString.lowercased()).utf8)
        XCTAssertNotEqual(altered, original)
        let alteredProof = try ProjectFileWriteRecoveryRecordCodec.inspectVerified(altered)
        XCTAssertNotEqual(alteredProof.transaction.attemptID, proof.transaction.attemptID)
        let pending = try ProjectFileWriteFinalizationCodec.pending(
            verified: .init(identity: fixture.recoveryIdentity(verifiedURL), bytes: altered),
            profileIdentity: fixture.recoveryIdentity(profile), predecessor: nil)
        let current = profile.appendingPathComponent(ProjectFileWriteFinalizationCodec.currentLeaf)
        try pending.write(to: current, options: .withoutOverwriting)
        XCTAssertEqual(Darwin.chmod(current.path, 0o600), 0)
        let state = try store.classifyStartup(profileID: profileID)
        if case .projectReauthorizationRequired = state { XCTFail("Mismatched pending/Verified must not yield a candidate") }
        XCTAssertNotEqual(state, .available)
        XCTAssertThrowsError(try store.beginSession(profileID: profileID))
        XCTAssertEqual(try Data(contentsOf: current), pending)
        XCTAssertEqual(try Data(contentsOf: verifiedURL), original)
    }
}

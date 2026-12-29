import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@_silgen_name("mbr_uid_to_uuid")
private func t4UIDToUUID(
    _ id: uid_t,
    _ value: UnsafeMutablePointer<UInt8>
) -> Int32

final class ProjectFileWriteWorkerTests: XCTestCase {
    func testStageStartsPrivateAndT4DurabilityOrderIsExact() throws {
        let harnessBox = T4HarnessBox()
        let boundaries = T4BoundaryRecorder()
        let initialMode = T4IntegerRecorder()
        let harness = try T4Harness(
            proposal: Data("proposal\n".utf8),
            checkpoint: { boundary in
                boundaries.record(boundary)
                if boundary == .writeStage, let value = harnessBox.value {
                    initialMode.record(Int(try RecoveryStoreFixture.mode(value.stageURL)))
                    let identity = try value.fixture.recoveryIdentity(value.stageURL)
                    guard identity.owner == UInt64(geteuid()),
                          identity.flags == 0,
                          identity.linkCount == 1 else {
                        throw T4InjectedFailure()
                    }
                }
            })
        harnessBox.value = harness
        defer { harness.remove() }

        let prepared = try harness.armed.prepareStage()

        XCTAssertEqual(initialMode.maximum, 0o600)
        let expected: [ProjectFileWriteRecoveryStageBoundary] = [
            .createStage, .writeStage,
            .reproduceStageOwnership, .reproduceStageACL,
            .reproduceStageXattr, .reproduceStageMode, .reproduceStageFlags,
            .verifyStageReadback, .syncStageFile,
            .syncProjectNamespaceAfterStage, .syncProjectRootAfterStage,
            .createStageReady, .writeStageReady, .syncStageReadyFile,
            .syncActiveAfterStageReady, .precommitRevalidation,
        ]
        let expectedSet = Set(expected)
        XCTAssertEqual(boundaries.values.filter(expectedSet.contains), expected)
        prepared.close(); harness.closeOwnership()
    }

    func testStagePreservesExactSupportedTextShapesWithoutMutatingSource() throws {
        let cases: [(String, Data)] = [
            ("empty", Data()),
            ("bom", Data([0xEF, 0xBB, 0xBF]) + Data("hello\n".utf8)),
            ("mixed-line-endings", Data("a\r\nb\nc\r".utf8)),
            ("no-final-newline", Data("last line".utf8)),
            ("canonical-equivalent", Data("\u{00e9} e\u{0301}\n".utf8)),
            ("one-mebibyte", Data(repeating: 0x61, count: 1_048_576)),
        ]
        for (name, proposal) in cases {
            let harness = try T4Harness(proposal: proposal)
            defer { harness.remove() }
            let sourceBefore = try Data(contentsOf: harness.fixture.source)

            let prepared = try harness.armed.prepareStage()

            XCTAssertEqual(try Data(contentsOf: harness.stageURL), proposal, name)
            XCTAssertEqual(try Data(contentsOf: harness.fixture.source), sourceBefore, name)
            XCTAssertEqual(try RecoveryStoreFixture.mode(harness.stageURL), 0o644, name)
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: harness.stageReadyURL.path), name)
            let inspection = try ProjectFileWriteRecoveryRecordCodec.inspectStageReady(
                Data(contentsOf: harness.stageReadyURL))
            XCTAssertEqual(inspection.stagePayload.byteCount, UInt64(proposal.count), name)
            XCTAssertEqual(inspection.stageIdentity,
                           try harness.fixture.recoveryIdentity(harness.stageURL), name)
            let namespaceURL = harness.attempt.transactionDirectory
                .appendingPathComponent(
                    ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf)
            let namespaceBytes = try Data(contentsOf: namespaceURL)
            XCTAssertEqual(
                inspection.namespaceReadyLink,
                ProjectFileWriteRecoveryRecordLinkV1(
                    identity: try harness.fixture.recoveryIdentity(namespaceURL),
                    leaf: ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf,
                    sha256: ProjectFileWriteRecoveryStore.sha256(namespaceBytes)), name)
            let anchorURL = harness.fixture.profile(harness.profileID)
                .appendingPathComponent("active")
                .appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.anchorLeaf)
            let anchorBytes = try Data(contentsOf: anchorURL)
            XCTAssertEqual(
                inspection.anchorLink,
                ProjectFileWriteRecoveryRecordLinkV1(
                    identity: try harness.fixture.recoveryIdentity(anchorURL),
                    leaf: ProjectFileWriteRecoveryRecordCodec.anchorLeaf,
                    sha256: ProjectFileWriteRecoveryStore.sha256(anchorBytes)), name)
            XCTAssertEqual(try RecoveryStoreFixture.mode(harness.stageReadyURL), 0o600)
            prepared.close()
            harness.closeOwnership()
        }
    }

    func testShortWritesAndEINTRStillProduceExactStage() throws {
        let writer = T4ScriptedByteWriter(actions: [
            .eintr, .maximum(1), .maximum(2), .maximum(3),
            .maximum(3), .maximum(3), .maximum(3),
        ])
        let proposal = Data("short writes must be retried exactly\n".utf8)
        let harness = try T4Harness(proposal: proposal, byteWriter: writer)
        defer { harness.remove() }

        let prepared = try harness.armed.prepareStage()

        XCTAssertEqual(try Data(contentsOf: harness.stageURL), proposal)
        XCTAssertGreaterThan(writer.callCount, 6)
        prepared.close(); harness.closeOwnership()
    }

    func testStorageFullRetainsUnpublishedStageAndNeverMutatesSource() throws {
        let writer = T4ScriptedByteWriter(actions: [.maximum(2), .noSpace])
        let harness = try T4Harness(
            proposal: Data("proposal\n".utf8), byteWriter: writer)
        defer { harness.remove() }
        let sourceBefore = try Data(contentsOf: harness.fixture.source)

        XCTAssertThrowsError(try harness.armed.prepareStage()) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .system)
        }
        XCTAssertEqual(try Data(contentsOf: harness.fixture.source), sourceBefore)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.stageURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.stageReadyURL.path))
        harness.closeOwnership()
    }

    func testEveryT4SyncFailureLeavesSourceUnchangedAndTruthfulDurablePrefix()
        throws {
        let boundaries: [ProjectFileWriteRecoveryStageBoundary] = [
            .syncStageFile,
            .syncProjectNamespaceAfterStage,
            .syncProjectRootAfterStage,
            .syncStageReadyFile,
            .syncActiveAfterStageReady,
        ]
        for boundary in boundaries {
            let harness = try T4Harness(
                proposal: Data("proposal\n".utf8),
                checkpoint: { if $0 == boundary { throw T4InjectedFailure() } })
            defer { harness.remove() }
            let before = try Data(contentsOf: harness.fixture.source)

            XCTAssertThrowsError(try harness.armed.prepareStage(), boundary.rawValue)

            XCTAssertEqual(try Data(contentsOf: harness.fixture.source), before,
                           boundary.rawValue)
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: harness.stageURL.path), boundary.rawValue)
            let shouldHaveRecord = boundary == .syncStageReadyFile
                || boundary == .syncActiveAfterStageReady
            XCTAssertEqual(FileManager.default.fileExists(
                atPath: harness.stageReadyURL.path), shouldHaveRecord,
                boundary.rawValue)
            harness.closeOwnership()
        }
    }

    func testPreparedStageCollisionIsNeverAdoptedOrOverwritten() throws {
        let harness = try T4Harness(proposal: Data("proposal\n".utf8))
        defer { harness.remove() }
        let sentinel = Data("foreign\n".utf8)
        try sentinel.write(to: harness.stageURL)
        let sourceBefore = try Data(contentsOf: harness.fixture.source)

        XCTAssertThrowsError(try harness.armed.prepareStage()) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .collision)
        }
        XCTAssertEqual(try Data(contentsOf: harness.stageURL), sentinel)
        XCTAssertEqual(try Data(contentsOf: harness.fixture.source), sourceBefore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.stageReadyURL.path))
        harness.closeOwnership()
    }

    func testStageReadyCollisionIsNeverAdoptedOrOverwritten() throws {
        let harnessBox = T4HarnessBox()
        let sentinel = Data("foreign-stage-ready\n".utf8)
        let harness = try T4Harness(
            proposal: Data("proposal\n".utf8),
            checkpoint: { boundary in
                guard boundary == .createStageReady,
                      let value = harnessBox.value else { return }
                try sentinel.write(to: value.stageReadyURL)
                guard Darwin.chmod(value.stageReadyURL.path, 0o600) == 0 else {
                    throw T4InjectedFailure()
                }
            })
        harnessBox.value = harness
        defer { harness.remove() }

        XCTAssertThrowsError(try harness.armed.prepareStage())

        XCTAssertEqual(try Data(contentsOf: harness.stageReadyURL), sentinel)
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
        harness.closeOwnership()
    }

    func testStageReadyReadbackAndNamedIdentityDriftAreRejected() throws {
        for boundary in [
            ProjectFileWriteRecoveryStageBoundary.syncStageReadyFile,
            .syncActiveAfterStageReady,
        ] {
            let harnessBox = T4HarnessBox()
            let harness = try T4Harness(
                proposal: Data("proposal\n".utf8),
                checkpoint: { value in
                    guard value == boundary,
                          let fixture = harnessBox.value else { return }
                    if boundary == .syncStageReadyFile {
                        let descriptor = Darwin.open(
                            fixture.stageReadyURL.path,
                            O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
                        guard descriptor >= 0 else { throw T4InjectedFailure() }
                        defer { _ = Darwin.close(descriptor) }
                        var byte: UInt8 = 0x78
                        guard Darwin.write(descriptor, &byte, 1) == 1 else {
                            throw T4InjectedFailure()
                        }
                    } else {
                        let displaced = fixture.stageReadyURL
                            .deletingLastPathComponent()
                            .appendingPathComponent("displaced-stage-ready")
                        guard Darwin.rename(
                            fixture.stageReadyURL.path, displaced.path) == 0 else {
                            throw T4InjectedFailure()
                        }
                        try Data("foreign\n".utf8).write(to: fixture.stageReadyURL)
                        guard Darwin.chmod(fixture.stageReadyURL.path, 0o600) == 0 else {
                            throw T4InjectedFailure()
                        }
                    }
                })
            harnessBox.value = harness
            defer { harness.remove() }

            XCTAssertThrowsError(try harness.armed.prepareStage(), boundary.rawValue) {
                XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .changed)
            }

            XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
            harness.closeOwnership()
        }
    }

    func testPublicationRereadsExactNamespaceAnchorAndCopies() throws {
        enum Target: String, CaseIterable { case namespace, anchor, proposal }
        for target in Target.allCases {
            let harnessBox = T4HarnessBox()
            let harness = try T4Harness(
                proposal: Data("proposal\n".utf8),
                checkpoint: { boundary in
                    guard boundary == .createStageReady,
                          let value = harnessBox.value else { return }
                    let targetURL: URL
                    switch target {
                    case .namespace:
                        targetURL = value.attempt.transactionDirectory
                            .appendingPathComponent(
                                ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf)
                    case .anchor:
                        targetURL = value.fixture.profile(value.profileID)
                            .appendingPathComponent("active")
                            .appendingPathComponent(
                                ProjectFileWriteRecoveryRecordCodec.anchorLeaf)
                    case .proposal:
                        targetURL = value.fixture.profile(value.profileID)
                            .appendingPathComponent("active")
                            .appendingPathComponent(
                                ProjectFileWriteRecoveryRecordCodec.proposalLeaf)
                    }
                    let displaced = targetURL.deletingLastPathComponent()
                        .appendingPathComponent("displaced-\(target.rawValue)")
                    guard Darwin.rename(targetURL.path, displaced.path) == 0 else {
                        throw T4InjectedFailure()
                    }
                    let bytes = target == .proposal
                        ? Data("foreign\n".utf8)
                        : try Data(contentsOf: displaced)
                    try bytes.write(to: targetURL)
                    guard Darwin.chmod(targetURL.path, 0o600) == 0 else {
                        throw T4InjectedFailure()
                    }
                })
            harnessBox.value = harness
            defer { harness.remove() }

            XCTAssertThrowsError(try harness.armed.prepareStage(), target.rawValue) {
                XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .changed)
            }

            XCTAssertFalse(FileManager.default.fileExists(
                atPath: harness.stageReadyURL.path), target.rawValue)
            XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
            harness.closeOwnership()
        }
    }

    func testStageReadbackDriftRefusesPublication() throws {
        let proposal = Data("proposal\n".utf8)
        let fixtureBox = T4URLBox()
        let harness = try T4Harness(
            proposal: proposal,
            checkpoint: { boundary in
                guard boundary == .verifyStageReadback,
                      let stage = fixtureBox.value else { return }
                let descriptor = Darwin.open(stage.path, O_WRONLY | O_APPEND | O_NOFOLLOW)
                guard descriptor >= 0 else { throw T4InjectedFailure() }
                defer { _ = Darwin.close(descriptor) }
                var byte: UInt8 = 0x78
                guard Darwin.write(descriptor, &byte, 1) == 1 else {
                    throw T4InjectedFailure()
                }
            })
        fixtureBox.value = harness.stageURL
        defer { harness.remove() }

        XCTAssertThrowsError(try harness.armed.prepareStage()) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .changed)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.stageReadyURL.path))
        XCTAssertEqual(try Data(contentsOf: harness.fixture.source), harness.baseline)
        harness.closeOwnership()
    }

    func testPrecommitSourceContentAndLeafReplacementAreRejectedAfterStageReady()
        throws {
        for replaceLeaf in [false, true] {
            let harnessBox = T4HarnessBox()
            let harness = try T4Harness(
                proposal: Data("proposal\n".utf8),
                checkpoint: { boundary in
                    guard boundary == .precommitRevalidation,
                          let value = harnessBox.value else { return }
                    if replaceLeaf {
                        let displaced = value.fixture.projectRoot
                            .appendingPathComponent("displaced-source")
                        guard Darwin.rename(value.fixture.source.path, displaced.path) == 0
                        else { throw T4InjectedFailure() }
                        try value.baseline.write(to: value.fixture.source)
                        guard Darwin.chmod(value.fixture.source.path, 0o644) == 0
                        else { throw T4InjectedFailure() }
                    } else {
                        try Data("changed\n".utf8).write(to: value.fixture.source)
                    }
                })
            harnessBox.value = harness
            defer { harness.remove() }

            XCTAssertThrowsError(try harness.armed.prepareStage()) {
                XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .changed)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: harness.stageURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: harness.stageReadyURL.path))
            harness.closeOwnership()
        }
    }

    func testPrecommitStageLeafReplacementIsRejectedAfterStageReady() throws {
        let harnessBox = T4HarnessBox()
        let harness = try T4Harness(
            proposal: Data("proposal\n".utf8),
            checkpoint: { boundary in
                guard boundary == .precommitRevalidation,
                      let value = harnessBox.value else { return }
                let displaced = value.attempt.transactionDirectory
                    .appendingPathComponent("displaced-stage")
                guard Darwin.rename(value.stageURL.path, displaced.path) == 0 else {
                    throw T4InjectedFailure()
                }
                try value.proposal.write(to: value.stageURL)
                guard Darwin.chmod(value.stageURL.path, 0o644) == 0 else {
                    throw T4InjectedFailure()
                }
            })
        harnessBox.value = harness
        defer { harness.remove() }

        XCTAssertThrowsError(try harness.armed.prepareStage()) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .changed)
        }
        XCTAssertEqual(try Data(contentsOf: harness.fixture.source), harness.baseline)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.stageReadyURL.path))
        harness.closeOwnership()
    }

    func testStageReproducesModeAndExactXattrs() throws {
        let xattrs = [Data("com.example.fusion-a".utf8): Data([0, 1, 2]),
                      Data("com.example.fusion-b".utf8): Data("value".utf8)]
        let harness = try T4Harness(
            proposal: Data("#!/bin/sh\necho fusion\n".utf8),
            mode: 0o755,
            xattrs: xattrs)
        defer { harness.remove() }

        let prepared = try harness.armed.prepareStage()

        let descriptor = Darwin.open(
            harness.stageURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { _ = Darwin.close(descriptor) }
        let status = try ProjectFileWriteObservationPOSIXFileSystem().status(descriptor)
        let observation = try harness.proposal.withUnsafeBytes {
            try ProjectFileWriteSourceObserver().observe(
                descriptor: descriptor, expectedIdentity: status.identity, baseline: $0)
        }
        XCTAssertEqual(observation.metadata, harness.sourceObservation.metadata)
        XCTAssertEqual(observation.metadata.owner, UInt32(geteuid()))
        XCTAssertEqual(observation.metadata.group,
                       harness.sourceObservation.metadata.group)
        XCTAssertEqual(observation.metadata.flags, 0)
        XCTAssertEqual(
            Set(observation.metadata.xattrs.keys),
            Set(harness.sourceObservation.metadata.xattrs.keys))
        XCTAssertTrue(Set(xattrs.keys).isSubset(of: observation.metadata.xattrs.keys))
        prepared.close(); harness.closeOwnership()
    }

    func testAbsentACLAndUnexpectedStageXattrAreRemovedExactly() throws {
        let harnessBox = T4HarnessBox()
        let injected = T4Once()
        let unexpected = Data("com.example.fusion-unexpected".utf8)
        let harness = try T4Harness(
            proposal: Data("proposal\n".utf8),
            checkpoint: { boundary in
                guard let value = harnessBox.value else { return }
                if boundary == .reproduceStageACL, injected.claim("acl") {
                    try installT4ACL(value.stageURL)
                }
                if boundary == .reproduceStageXattr, injected.claim("xattr") {
                    try setT4Xattr(
                        value.stageURL, name: unexpected,
                        value: Data("remove-me".utf8))
                }
            })
        harnessBox.value = harness
        defer { harness.remove() }
        XCTAssertEqual(harness.sourceObservation.metadata.acl, .absent)

        let prepared = try harness.armed.prepareStage()

        let observation = try observeT4File(
            harness.stageURL, expectedBytes: harness.proposal)
        XCTAssertEqual(observation.metadata.acl, .absent)
        XCTAssertNil(observation.metadata.xattrs[unexpected])
        XCTAssertEqual(observation.metadata, harness.sourceObservation.metadata)
        prepared.close(); harness.closeOwnership()
    }

    func testSupportedNonemptyACLReproducesAndReadsBackExactly() throws {
        let harness = try T4Harness(
            proposal: Data("proposal\n".utf8), installACL: true)
        defer { harness.remove() }
        guard case .present(_, let sourceEntries, let sourceFlags) =
                harness.sourceObservation.metadata.acl else {
            return XCTFail("expected source ACL fixture")
        }

        let prepared = try harness.armed.prepareStage()

        let observation = try observeT4File(
            harness.stageURL, expectedBytes: harness.proposal)
        guard case .present(_, let stagedEntries, let stagedFlags) =
                observation.metadata.acl else {
            return XCTFail("expected staged ACL")
        }
        XCTAssertEqual(stagedEntries, sourceEntries)
        XCTAssertEqual(stagedFlags, sourceFlags)
        XCTAssertEqual(observation.metadata, harness.sourceObservation.metadata)
        prepared.close(); harness.closeOwnership()
    }

    func testStageExplicitlyReproducesAcceptedGroupAndClearsFlags() throws {
        let groups = try t4CurrentGroups()
        guard let alternateGroup = groups.first(where: { $0 != getegid() }) else {
            throw XCTSkip("Current account has no alternate reproducible group")
        }
        let harnessBox = T4HarnessBox()
        let harness = try T4Harness(
            proposal: Data("proposal\n".utf8),
            group: alternateGroup,
            checkpoint: { boundary in
                guard boundary == .reproduceStageFlags,
                      let value = harnessBox.value else { return }
                guard Darwin.chflags(
                    value.stageURL.path, UInt32(UF_NODUMP)) == 0 else {
                    throw T4InjectedFailure()
                }
            })
        harnessBox.value = harness
        defer {
            _ = Darwin.chflags(harness.stageURL.path, 0)
            harness.remove()
        }
        XCTAssertEqual(
            harness.sourceObservation.metadata.group, UInt32(alternateGroup))
        XCTAssertEqual(harness.sourceObservation.metadata.flags, 0)

        let prepared = try harness.armed.prepareStage()

        let observation = try observeT4File(
            harness.stageURL, expectedBytes: harness.proposal)
        XCTAssertEqual(observation.metadata.owner, UInt32(geteuid()))
        XCTAssertEqual(observation.metadata.group, UInt32(alternateGroup))
        XCTAssertEqual(observation.metadata.flags, 0)
        XCTAssertEqual(observation.metadata, harness.sourceObservation.metadata)
        prepared.close(); harness.closeOwnership()
    }

    func testPrecommitACLAndFlagsDriftAfterPublicationAreRejected() throws {
        enum Drift: String, CaseIterable {
            case sourceACL, stageACL, sourceFlags, stageFlags
        }
        for drift in Drift.allCases {
            let harnessBox = T4HarnessBox()
            let harness = try T4Harness(
                proposal: Data("proposal\n".utf8),
                checkpoint: { boundary in
                    guard boundary == .precommitRevalidation,
                          let value = harnessBox.value else { return }
                    switch drift {
                    case .sourceACL:
                        try installT4ACL(value.sourceURL)
                    case .stageACL:
                        try installT4ACL(value.stageURL)
                    case .sourceFlags:
                        guard Darwin.chflags(
                            value.sourceURL.path, UInt32(UF_NODUMP)) == 0 else {
                            throw T4InjectedFailure()
                        }
                    case .stageFlags:
                        guard Darwin.chflags(
                            value.stageURL.path, UInt32(UF_NODUMP)) == 0 else {
                            throw T4InjectedFailure()
                        }
                    }
                })
            harnessBox.value = harness
            defer {
                _ = Darwin.chflags(harness.sourceURL.path, 0)
                _ = Darwin.chflags(harness.stageURL.path, 0)
                harness.remove()
            }

            XCTAssertThrowsError(try harness.armed.prepareStage(), drift.rawValue) {
                XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .changed)
            }
            XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: harness.stageReadyURL.path), drift.rawValue)
            harness.closeOwnership()
        }
    }

    func testEveryMetadataPhaseFailureRetainsTruthfulUnpublishedStage() throws {
        let boundaries: [ProjectFileWriteRecoveryStageBoundary] = [
            .writeStage,
            .reproduceStageOwnership,
            .reproduceStageACL,
            .reproduceStageXattr,
            .reproduceStageMode,
            .reproduceStageFlags,
            .verifyStageReadback,
        ]
        for boundary in boundaries {
            let harness = try T4Harness(
                proposal: Data("proposal\n".utf8),
                checkpoint: { if $0 == boundary { throw T4InjectedFailure() } })
            defer { harness.remove() }
            let before = try Data(contentsOf: harness.sourceURL)

            XCTAssertThrowsError(try harness.armed.prepareStage(), boundary.rawValue)

            XCTAssertEqual(try Data(contentsOf: harness.sourceURL), before,
                           boundary.rawValue)
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: harness.stageURL.path), boundary.rawValue)
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: harness.stageReadyURL.path), boundary.rawValue)
            harness.closeOwnership()
        }
    }

    func testDriftAfterEveryCompletedMetadataPhaseRefusesPublication() throws {
        enum Drift: String, CaseIterable {
            case ownership, acl, xattr, mode, flags
        }
        let groups = try t4CurrentGroups()
        guard let alternateGroup = groups.first(where: { $0 != getegid() }) else {
            throw XCTSkip("Current account has no alternate reproducible group")
        }
        for drift in Drift.allCases {
            let harnessBox = T4HarnessBox()
            let harness = try T4Harness(
                proposal: Data("proposal\n".utf8),
                checkpoint: { boundary in
                    guard let value = harnessBox.value else { return }
                    switch (drift, boundary) {
                    case (.ownership, .reproduceStageACL):
                        guard Darwin.chown(
                            value.stageURL.path, uid_t.max, alternateGroup) == 0 else {
                            throw T4InjectedFailure()
                        }
                    case (.acl, .reproduceStageXattr):
                        try installT4ACL(value.stageURL)
                    case (.xattr, .reproduceStageMode):
                        try setT4Xattr(
                            value.stageURL,
                            name: Data("com.example.fusion-post-phase".utf8),
                            value: Data("drift".utf8))
                    case (.mode, .reproduceStageFlags):
                        guard Darwin.chmod(value.stageURL.path, 0o600) == 0 else {
                            throw T4InjectedFailure()
                        }
                    case (.flags, .verifyStageReadback):
                        guard Darwin.chflags(
                            value.stageURL.path, UInt32(UF_NODUMP)) == 0 else {
                            throw T4InjectedFailure()
                        }
                    default:
                        break
                    }
                })
            harnessBox.value = harness
            defer {
                _ = Darwin.chflags(harness.stageURL.path, 0)
                harness.remove()
            }

            XCTAssertThrowsError(try harness.armed.prepareStage(), drift.rawValue) {
                XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .changed)
            }
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: harness.stageReadyURL.path), drift.rawValue)
            XCTAssertEqual(
                try Data(contentsOf: harness.sourceURL), harness.baseline,
                drift.rawValue)
            harness.closeOwnership()
        }
    }

    func testPermissionLossBeforeStageCreateRefusesWithoutSourceMutation() throws {
        let harness = try T4Harness(proposal: Data("proposal\n".utf8))
        defer {
            _ = Darwin.chmod(harness.attempt.transactionDirectory.path, 0o700)
            harness.remove()
        }
        let before = try Data(contentsOf: harness.sourceURL)
        XCTAssertEqual(
            Darwin.chmod(harness.attempt.transactionDirectory.path, 0o500), 0)

        XCTAssertThrowsError(try harness.armed.prepareStage())

        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.stageURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.stageReadyURL.path))
        harness.closeOwnership()
    }

    func testStageReadyClassifiesAfterAllLiveOwnersClose() throws {
        let harness = try T4Harness(proposal: Data("proposal\n".utf8))
        defer { harness.remove() }
        let prepared = try harness.armed.prepareStage()
        prepared.close(); harness.closeOwnership()
        let store = ProjectFileWriteRecoveryStore(
            appRoot: harness.fixture.appRoot, budget: ProjectResourceBudget())
        let startup = try store.classifyStartup(profileID: harness.profileID)
        guard case .projectReauthorizationRequired(let candidate) = startup else {
            return XCTFail("expected project reauthorization, got \(startup)")
        }
        let request = try store.projectSelectionRequest(
            for: candidate, scoping: RecoveryTestScoping())
        let grant = try request.selectedProjectFolder(harness.fixture.projectRoot)
        defer { grant.close() }
        XCTAssertEqual(try store.classifyProject(candidate: candidate, using: grant),
                       .stageReadyPreCommit)
    }

    func testHistoricalProvenanceContractStagesAndRecoversWithoutReproduction() throws {
        let retained = Data("com.fusion.accepted".utf8)
        let harness = try T4Harness(
            proposal: Data("proposal\n".utf8),
            xattrs: [retained: Data("retained".utf8)],
            persistedProvenance: Data("historical-system-value".utf8))
        defer { harness.remove() }
        let prepared = try harness.armed.prepareStage()
        let staged = try observeT4File(harness.stageURL, expectedBytes: harness.proposal)
        XCTAssertEqual(staged.metadata, harness.sourceObservation.metadata)
        XCTAssertEqual(staged.metadata.xattrs[retained], Data("retained".utf8))
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
        prepared.close(); harness.closeOwnership()

        let store = ProjectFileWriteRecoveryStore(
            appRoot: harness.fixture.appRoot, budget: ProjectResourceBudget())
        let startup = try store.classifyStartup(profileID: harness.profileID)
        guard case .projectReauthorizationRequired(let candidate) = startup else {
            return XCTFail("expected project reauthorization, got \(startup)")
        }
        let request = try store.projectSelectionRequest(
            for: candidate, scoping: RecoveryTestScoping())
        let grant = try request.selectedProjectFolder(harness.fixture.projectRoot)
        defer { grant.close() }
        XCTAssertEqual(try store.classifyProject(candidate: candidate, using: grant),
                       .stageReadyPreCommit)
    }

    func testPrepareIsOneUseAndExposesNoCommitOrExchangeSurface() throws {
        let harness = try T4Harness(proposal: Data("proposal\n".utf8))
        defer { harness.remove() }
        let prepared = try harness.armed.prepareStage()

        XCTAssertThrowsError(try harness.armed.prepareStage()) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .invalidState)
        }
        var package = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { package.deleteLastPathComponent() }
        let source = try String(contentsOf: package
            .appendingPathComponent(
                "Sources/FusionMac/Runtime/Projects/ProjectFileWriteWorker.swift"))
        XCTAssertFalse(source.contains("renameatx_np"))
        XCTAssertFalse(source.contains("RENAME_SWAP"))
        XCTAssertFalse(source.contains("unlinkat"))
        prepared.close(); harness.closeOwnership()
    }

    func testCloseDuringBlockedStageWriteJoinsAndPreventsLaterMutation() throws {
        let reached = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let harness = try T4Harness(
            proposal: Data("proposal\n".utf8),
            checkpoint: { boundary in
                guard boundary == .writeStage else { return }
                reached.signal()
                guard resume.wait(timeout: .now() + 2) == .success else {
                    throw T4InjectedFailure()
                }
            })
        defer { harness.remove() }
        let result = T4ResultBox<ProjectFileWritePreparedAttempt>()
        let preparationDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            result.set(Result { try harness.armed.prepareStage() })
            preparationDone.signal()
        }
        XCTAssertEqual(reached.wait(timeout: .now() + 2), .success)
        let closeDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            harness.grant.close()
            closeDone.signal()
        }
        XCTAssertEqual(closeDone.wait(timeout: .now() + 0.05), .timedOut)
        resume.signal()
        XCTAssertEqual(preparationDone.wait(timeout: .now() + 2), .success)
        XCTAssertThrowsError(try result.get().get()) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .invalidState)
        }
        XCTAssertEqual(closeDone.wait(timeout: .now() + 2), .success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.stageReadyURL.path))
        XCTAssertEqual(try Data(contentsOf: harness.fixture.source), harness.baseline)
        harness.armed.close(); harness.session.close()
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testSessionCloseDuringBlockedStageReadyWriteJoinsAndStopsPublication()
        throws {
        let reached = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let harness = try T4Harness(
            proposal: Data("proposal\n".utf8),
            checkpoint: { boundary in
                guard boundary == .writeStageReady else { return }
                reached.signal()
                guard resume.wait(timeout: .now() + 2) == .success else {
                    throw T4InjectedFailure()
                }
            })
        defer { harness.remove() }
        let result = T4ResultBox<ProjectFileWritePreparedAttempt>()
        let preparationDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            result.set(Result { try harness.armed.prepareStage() })
            preparationDone.signal()
        }
        XCTAssertEqual(reached.wait(timeout: .now() + 2), .success)
        let closeDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            harness.session.close()
            closeDone.signal()
        }
        XCTAssertEqual(closeDone.wait(timeout: .now() + 0.05), .timedOut)

        resume.signal()

        XCTAssertEqual(preparationDone.wait(timeout: .now() + 2), .success)
        XCTAssertThrowsError(try result.get().get()) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .invalidState)
        }
        XCTAssertEqual(closeDone.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.stageURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.stageReadyURL.path))
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
        harness.armed.close(); harness.grant.close()
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testArmedAndPreparedCloseEachDrainOwnedResourcesDespiteRawAliases()
        throws {
        do {
            let harness = try T4Harness(proposal: Data("proposal\n".utf8))
            defer { harness.remove() }
            XCTAssertGreaterThan(
                harness.budget.snapshot().count(.fileDescriptor), 0)

            harness.armed.close()

            XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
            XCTAssertEqual(harness.scopingCounts, [1, 1])
            withExtendedLifetime((harness.grant, harness.session)) {}
        }
        do {
            let harness = try T4Harness(proposal: Data("proposal\n".utf8))
            defer { harness.remove() }
            let prepared = try harness.armed.prepareStage()

            prepared.close()

            XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
            XCTAssertEqual(harness.scopingCounts, [1, 1])
            withExtendedLifetime((harness.grant, harness.session)) {}
        }
    }

    func testArmedCloseBeforePreparedTransferWinsAndCannotReturnClosedWrapper()
        throws {
        let reached = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let harness = try T4Harness(
            proposal: Data("proposal\n".utf8),
            checkpoint: { boundary in
                guard boundary == .preparedBeforeTransfer else { return }
                reached.signal()
                guard resume.wait(timeout: .now() + 2) == .success else {
                    throw T4InjectedFailure()
                }
            })
        defer { harness.remove() }
        let result = T4ResultBox<ProjectFileWritePreparedAttempt>()
        let preparationDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            result.set(Result { try harness.armed.prepareStage() })
            preparationDone.signal()
        }
        XCTAssertEqual(reached.wait(timeout: .now() + 2), .success)
        let closeDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            harness.armed.close()
            closeDone.signal()
        }

        XCTAssertEqual(closeDone.wait(timeout: .now() + 0.05), .timedOut)
        resume.signal()
        XCTAssertEqual(preparationDone.wait(timeout: .now() + 2), .success)
        XCTAssertThrowsError(try result.get().get()) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .invalidState)
        }
        XCTAssertEqual(closeDone.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
        XCTAssertEqual(harness.scopingCounts, [1, 1])
        withExtendedLifetime((harness.grant, harness.session)) {}
    }

    func testReentrantOwnerCloseAtFinalProofCannotReturnPreparedContinuation()
        throws {
        enum Target: String, CaseIterable { case grant, session }
        for target in Target.allCases {
            let harnessBox = T4HarnessBox()
            let harness = try T4Harness(
                proposal: Data("proposal\n".utf8),
                checkpoint: { boundary in
                    guard boundary == .precommitRevalidation,
                          let value = harnessBox.value else { return }
                    switch target {
                    case .grant: value.grant.close()
                    case .session: value.session.close()
                    }
                })
            harnessBox.value = harness
            defer { harness.remove() }

            XCTAssertThrowsError(try harness.armed.prepareStage(), target.rawValue) {
                XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .invalidState)
            }
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: harness.stageReadyURL.path), target.rawValue)
            XCTAssertEqual(
                try Data(contentsOf: harness.sourceURL), harness.baseline,
                target.rawValue)
            harness.armed.close()
            harness.grant.close()
            harness.session.close()
            XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
        }
    }

    func testExternalOwnerCloseDuringFinalValidationCannotReturnContinuation()
        throws {
        enum Target: String, CaseIterable { case grant, session }
        for target in Target.allCases {
            let reached = DispatchSemaphore(value: 0)
            let resume = DispatchSemaphore(value: 0)
            let harness = try T4Harness(
                proposal: Data("proposal\n".utf8),
                checkpoint: { boundary in
                    guard boundary == .precommitSourceWalk else { return }
                    reached.signal()
                    guard resume.wait(timeout: .now() + 2) == .success else {
                        throw T4InjectedFailure()
                    }
                })
            defer { harness.remove() }
            let result = T4ResultBox<ProjectFileWritePreparedAttempt>()
            let preparationDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                result.set(Result { try harness.armed.prepareStage() })
                preparationDone.signal()
            }
            XCTAssertEqual(reached.wait(timeout: .now() + 2), .success)
            let closeDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                switch target {
                case .grant: harness.grant.close()
                case .session: harness.session.close()
                }
                closeDone.signal()
            }
            XCTAssertEqual(
                closeDone.wait(timeout: .now() + 0.05), .timedOut,
                target.rawValue)

            resume.signal()
            XCTAssertEqual(
                preparationDone.wait(timeout: .now() + 2), .success,
                target.rawValue)
            XCTAssertThrowsError(try result.get().get(), target.rawValue) {
                XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .invalidState)
            }
            XCTAssertEqual(
                closeDone.wait(timeout: .now() + 2), .success,
                target.rawValue)
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: harness.stageReadyURL.path), target.rawValue)
            XCTAssertEqual(
                try Data(contentsOf: harness.sourceURL), harness.baseline,
                target.rawValue)
            harness.armed.close()
            harness.grant.close()
            harness.session.close()
            XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
        }
    }

    func testPrecommitRootReplacementAfterStageReadyIsRejected() throws {
        let harnessBox = T4HarnessBox()
        let harness = try T4Harness(
            proposal: Data("proposal\n".utf8),
            checkpoint: { boundary in
                guard boundary == .precommitRevalidation,
                      let value = harnessBox.value else { return }
                let displaced = value.fixture.root.appendingPathComponent(
                    "displaced-project", isDirectory: true)
                guard Darwin.rename(
                    value.fixture.projectRoot.path, displaced.path) == 0 else {
                    throw T4InjectedFailure()
                }
                try FileManager.default.createDirectory(
                    at: value.fixture.projectRoot,
                    withIntermediateDirectories: false)
                guard Darwin.chmod(value.fixture.projectRoot.path, 0o700) == 0 else {
                    throw T4InjectedFailure()
                }
            })
        harnessBox.value = harness
        defer { harness.remove() }

        XCTAssertThrowsError(try harness.armed.prepareStage()) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .changed)
        }

        let displacedSource = harness.fixture.root
            .appendingPathComponent("displaced-project/source.txt")
        XCTAssertEqual(try Data(contentsOf: displacedSource), harness.baseline)
        harness.closeOwnership()
    }

    func testPrecommitParentReplacementWithSameSourceLeafIsRejected() throws {
        let harnessBox = T4HarnessBox()
        let harness = try T4Harness(
            proposal: Data("proposal\n".utf8),
            relativeDirectories: ["parent"],
            checkpoint: { boundary in
                guard boundary == .precommitRevalidation,
                      let value = harnessBox.value else { return }
                let parent = value.fixture.projectRoot.appendingPathComponent(
                    "parent", isDirectory: true)
                let displaced = value.fixture.projectRoot.appendingPathComponent(
                    "displaced-parent", isDirectory: true)
                guard Darwin.rename(parent.path, displaced.path) == 0 else {
                    throw T4InjectedFailure()
                }
                try FileManager.default.createDirectory(
                    at: parent, withIntermediateDirectories: false)
                guard Darwin.rename(
                    displaced.appendingPathComponent("source.txt").path,
                    parent.appendingPathComponent("source.txt").path) == 0 else {
                    throw T4InjectedFailure()
                }
            })
        harnessBox.value = harness
        defer { harness.remove() }

        XCTAssertThrowsError(try harness.armed.prepareStage()) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .changed)
        }

        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.stageReadyURL.path))
        harness.closeOwnership()
    }

    func testPrecommitSourceAndStageMetadataDriftAfterPublicationAreRejected()
        throws {
        enum Drift: String, CaseIterable { case sourceMode, sourceXattr, stageMode }
        for drift in Drift.allCases {
            let harnessBox = T4HarnessBox()
            let harness = try T4Harness(
                proposal: Data("proposal\n".utf8),
                checkpoint: { boundary in
                    guard boundary == .precommitRevalidation,
                          let value = harnessBox.value else { return }
                    switch drift {
                    case .sourceMode:
                        guard Darwin.chmod(value.sourceURL.path, 0o600) == 0 else {
                            throw T4InjectedFailure()
                        }
                    case .sourceXattr:
                        try setT4Xattr(
                            value.sourceURL,
                            name: Data("com.example.fusion-drift".utf8),
                            value: Data("changed".utf8))
                    case .stageMode:
                        guard Darwin.chmod(value.stageURL.path, 0o600) == 0 else {
                            throw T4InjectedFailure()
                        }
                    }
                })
            harnessBox.value = harness
            defer { harness.remove() }

            XCTAssertThrowsError(try harness.armed.prepareStage(), drift.rawValue) {
                XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .changed)
            }
            XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: harness.stageReadyURL.path), drift.rawValue)
            harness.closeOwnership()
        }
    }

    func testStagePreparationKeepsDescriptorUseBoundedAndFullyDrains() throws {
        let recorder = T4IntegerRecorder()
        let budget = ProjectResourceBudget()
        let harness = try T4Harness(
            proposal: Data(repeating: 0x61, count: 1_048_576),
            relativeDirectories: ["one", "two", "three", "four"],
            checkpoint: { _ in
                recorder.record(budget.snapshot().count(.fileDescriptor))
            },
            budget: budget)
        defer { harness.remove() }

        let prepared = try harness.armed.prepareStage()

        XCTAssertLessThanOrEqual(recorder.maximum, 12)
        prepared.close(); harness.closeOwnership()
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
        XCTAssertEqual(harness.budget.snapshot().reservations, 0)
    }

    func testStagePreparationFitsExactSevenDescriptorAllowanceUnderPressure()
        throws {
        let budget = ProjectResourceBudget()
        let occupied = try budget.reserve([.init(.fileDescriptor, 88)])
        let recorder = T4IntegerRecorder()
        let harness = try T4Harness(
            proposal: Data("proposal\n".utf8),
            relativeDirectories: ["ancestor", "parent"],
            checkpoint: { _ in
                recorder.record(budget.snapshot().count(.fileDescriptor))
            },
            budget: budget)
        defer { harness.remove() }

        let prepared = try harness.armed.prepareStage()

        XCTAssertEqual(recorder.maximum, 96)
        prepared.close()
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 88)
        occupied.release()
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testPrecommitAncestorReplacementRefusesContinuationAndRetainsStageTruth()
        throws {
        let fixture = try RecoveryStoreFixture(); defer { fixture.remove() }
        let profileID = UUID()
        let ancestor = fixture.projectRoot.appendingPathComponent(
            "ancestor", isDirectory: true)
        let parent = ancestor.appendingPathComponent("parent", isDirectory: true)
        try FileManager.default.createDirectory(
            at: parent, withIntermediateDirectories: true)
        let source = parent.appendingPathComponent("source.txt")
        let baseline = Data("before\n".utf8)
        let proposal = Data("after\n".utf8)
        try baseline.write(to: source)
        XCTAssertEqual(Darwin.chmod(source.path, 0o644), 0)
        let rootIdentity = try fixture.recoveryIdentity(fixture.projectRoot)
        let sourceIdentity = try fixture.recoveryIdentity(source)
        let parentIdentity = try fixture.recoveryIdentity(parent)
        let sourcePath = try ProjectRelativePath(components: [
                ProjectRawName(bytes: Data("ancestor".utf8)),
                ProjectRawName(bytes: Data("parent".utf8)),
                ProjectRawName(bytes: Data("source.txt".utf8)),
            ])
        let sourceFD = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(sourceFD, 0)
        defer { _ = Darwin.close(sourceFD) }
        let sourceStatus = try ProjectFileWriteObservationPOSIXFileSystem()
            .status(sourceFD)
        let sourceObservation = try baseline.withUnsafeBytes {
            try ProjectFileWriteSourceObserver().observe(
                descriptor: sourceFD,
                expectedIdentity: sourceStatus.identity,
                baseline: $0)
        }
        let sourceContract = try ProjectFileWriteSourceContractCodec.encode(
            path: sourcePath, observation: sourceObservation)
        let transactionID = UUID()
        let input = ProjectFileWriteRecoveryAttemptInput(
            attemptKey: t5AttemptKey(), transactionID: transactionID,
            projectRootIdentity: rootIdentity,
            sourceIdentity: sourceIdentity,
            sourceParentIdentity: parentIdentity,
            baseline: baseline, proposal: proposal,
            sourceContract: sourceContract)
        let leaf = try ProjectFileWriteRecoveryRecordCodec
            .transactionDirectoryLeaf(
                transactionID: transactionID.uuidString.lowercased())
        let attempt = RecoveryAttemptFixture(
            input: input,
            transactionDirectory: fixture.projectRoot.appendingPathComponent(
                leaf, isDirectory: true))
        let boundaries = T4BoundaryRecorder()
        let replaced = T4Once()
        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: ProjectResourceBudget(),
            stageCheckpoint: { boundary in
                boundaries.record(boundary)
                guard boundary == .precommitRevalidation,
                      replaced.claim("ancestor") else { return }
                let displaced = fixture.projectRoot.appendingPathComponent(
                    "displaced-ancestor", isDirectory: true)
                guard Darwin.rename(ancestor.path, displaced.path) == 0 else {
                    throw T4InjectedFailure()
                }
                try FileManager.default.createDirectory(
                    at: ancestor, withIntermediateDirectories: false)
                guard Darwin.rename(
                    displaced.appendingPathComponent("parent").path,
                    ancestor.appendingPathComponent("parent").path) == 0 else {
                    throw T4InjectedFailure()
                }
            })
        let session = try store.beginSession(profileID: profileID)
        let request = try session.projectSelectionRequest(
            expectedRootIdentity: rootIdentity, scoping: RecoveryTestScoping())
        let grant = try request.selectedProjectFolder(fixture.projectRoot)
        let armed = try session.arm(input, using: grant)
        let sourceBefore = try Data(contentsOf: source)

        XCTAssertThrowsError(try armed.prepareStage()) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .changed)
        }
        XCTAssertEqual(try Data(contentsOf: source), sourceBefore)
        let stageURL = attempt.transactionDirectory.appendingPathComponent(
            ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf)
        let stageFD = Darwin.open(stageURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if stageFD >= 0 {
            defer { _ = Darwin.close(stageFD) }
            do {
                let status = try ProjectFileWriteObservationPOSIXFileSystem()
                    .status(stageFD)
                let observation = try proposal.withUnsafeBytes {
                    try ProjectFileWriteSourceObserver().observe(
                        descriptor: stageFD, expectedIdentity: status.identity,
                        baseline: $0)
                }
                XCTAssertEqual(observation.metadata, sourceObservation.metadata)
            } catch {
                XCTFail("stage observation failed: \(error)")
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: attempt.transactionDirectory.appendingPathComponent(
                ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf).path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: fixture.profile(profileID).appendingPathComponent("active")
                .appendingPathComponent(
                    ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf).path),
            "\(boundaries.values)")
        let values = boundaries.values
        XCTAssertLessThan(
            try XCTUnwrap(values.firstIndex(of: .syncActiveAfterStageReady)),
            try XCTUnwrap(values.firstIndex(of: .precommitRevalidation)))
        armed.close()
        grant.close()
        session.close()
    }

    func testCoordinatorWaitPrecedesStageAndPostWaitFullAncestryRewalk()
        throws {
        let harness = try T4Harness(
            proposal: Data("proposal\n".utf8),
            relativeDirectories: ["ancestor", "parent"])
        defer { harness.remove() }
        let coordinator = T4HeldCoordinator()
        let result = T4ResultBox<ProjectFileWritePreparedAttempt>()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do {
                try coordinator.coordinate(writingItemAt: harness.sourceURL) { _ in
                    result.set(Result { try harness.armed.prepareStage() })
                }
            } catch {
                result.set(.failure(error))
            }
            done.signal()
        }
        XCTAssertEqual(coordinator.waitUntilEntered(), .success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.stageURL.path))

        let ancestor = harness.fixture.projectRoot.appendingPathComponent(
            "ancestor", isDirectory: true)
        let displaced = harness.fixture.projectRoot.appendingPathComponent(
            "displaced-during-coordinator-wait", isDirectory: true)
        XCTAssertEqual(Darwin.rename(ancestor.path, displaced.path), 0)
        try FileManager.default.createDirectory(
            at: ancestor, withIntermediateDirectories: false)
        XCTAssertEqual(Darwin.rename(
            displaced.appendingPathComponent("parent").path,
            ancestor.appendingPathComponent("parent").path), 0)

        coordinator.release()
        XCTAssertEqual(done.wait(timeout: .now() + 3), .success)
        XCTAssertThrowsError(try result.get().get()) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryStoreError, .changed)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.stageURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.stageReadyURL.path))
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
        harness.closeOwnership()
    }

    @MainActor
    func testT6SuccessfulSaveCleansBothNamespacesAndKeepsCompletedWitness() async throws {
        let harness = try await T5Harness(retainingVerifiedFixture: false)
        defer { harness.remove() }
        _ = try await harness.execute()
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.proposal)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.transactionDirectoryURL.path))
        let profile = harness.fixture.profile(harness.profileID.rawValue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.appendingPathComponent("active").path))
        let final = profile.appendingPathComponent(ProjectFileWriteFinalizationCodec.currentLeaf)
        XCTAssertTrue(FileManager.default.fileExists(atPath: final.path))
        if FileManager.default.fileExists(atPath: final.path) {
            XCTAssertEqual(try ProjectFileWriteFinalizationCodec.decode(Data(contentsOf: final)).state, .completed)
        }
        await harness.close()
    }

    @MainActor
    func testT6EveryCleanupRemovalAndParentSyncFailureRetainsExactPrefix() async throws {
        let removals: [ProjectFileWriteFinalizationBoundary] = [
            .removeStage, .removeNamespaceReady, .removeTransaction,
            .removeBaseline, .removeProposal, .removeSourceContract,
            .removeAnchor, .removeStageReady, .removeVerified, .removeActive,
        ]
        let syncs: [ProjectFileWriteFinalizationBoundary] = [
            .syncAfterStageRemoval, .syncAfterNamespaceReadyRemoval, .syncAfterTransactionRemoval,
            .syncAfterBaselineRemoval, .syncAfterProposalRemoval, .syncAfterSourceContractRemoval,
            .syncAfterAnchorRemoval, .syncAfterStageReadyRemoval, .syncAfterVerifiedRemoval, .syncAfterActiveRemoval,
        ]
        for step in 0..<10 {
            for failsSync in [false, true] {
                let target = failsSync ? syncs[step] : removals[step]
                let events = T6BoundaryRecorder()
                let harness = try await T5Harness(retainingVerifiedFixture: false, finalizationCheckpoint: {
                    events.record($0)
                    if $0 == target { throw T5InjectedFailure() }
                })
                defer { harness.remove() }
                do { _ = try await harness.execute(); XCTFail("Expected cleanup failure: \(target)") } catch {}
                XCTAssertEqual(events.values.last, target, "must actually reach intended boundary")
                XCTAssertEqual(events.values.filter { $0 == target }.count, 1)
                let prefix = step + (failsSync ? 1 : 0)
                let profile = harness.fixture.profile(harness.profileID.rawValue)
                let active = profile.appendingPathComponent("active")
                let removedPaths = [harness.stageURL,
                    harness.transactionDirectoryURL.appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf),
                    harness.transactionDirectoryURL,
                    active.appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.baselineLeaf),
                    active.appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.proposalLeaf),
                    active.appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.sourceContractLeaf),
                    active.appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.anchorLeaf),
                    active.appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf),
                    active.appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.verifiedLeaf), active]
                for (index, path) in removedPaths.enumerated() {
                    XCTAssertEqual(FileManager.default.fileExists(atPath: path.path), index >= prefix, "\(target): \(index)")
                }
                let final = profile.appendingPathComponent(ProjectFileWriteFinalizationCodec.currentLeaf)
                XCTAssertEqual(try ProjectFileWriteFinalizationCodec.decode(Data(contentsOf: final)).state, .pending)
                XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.proposal)
                XCTAssertNotEqual(try harness.store.classifyStartup(profileID: harness.profileID.rawValue), .available)
                XCTAssertThrowsError(try harness.store.beginSession(profileID: harness.profileID.rawValue))
                XCTAssertEqual(harness.budget.snapshot().count(.activeSourceSave), 0)
                XCTAssertEqual(harness.budget.snapshot().count(.retainedSourceSaveByte), 0)
                XCTAssertEqual(harness.scopes.snapshot().starts, harness.scopes.snapshot().stops)
                await harness.close()
            }
        }
    }

    @MainActor
    func testT6PublicationFailuresStopCleanupOrReportPostCleanupFinalizationFailure() async throws {
        let pending: [ProjectFileWriteFinalizationBoundary] = [
            .createPendingTemporary, .writePendingTemporary, .syncPendingTemporary,
            .publishPending, .syncProfileAfterPending,
        ]
        let completed: [ProjectFileWriteFinalizationBoundary] = [
            .createCompletedTemporary, .writeCompletedTemporary, .syncCompletedTemporary,
            .publishCompleted, .syncProfileAfterCompleted, .removeCompletedPredecessor,
            .syncProfileAfterCompletedPredecessor,
        ]
        for target in pending + completed {
            let events = T6BoundaryRecorder()
            let harness = try await T5Harness(retainingVerifiedFixture: false, finalizationCheckpoint: {
                events.record($0)
                if $0 == target { throw T5InjectedFailure() }
            })
            defer { harness.remove() }
            do { _ = try await harness.execute(); XCTFail("Expected publication failure: \(target)") }
            catch {
                if completed.contains(target) {
                    XCTAssertEqual(error as? ProjectFileWritePostCommitFailure, .finalizationPublication)
                } else { XCTAssertEqual(error as? ProjectFileWriteOperationError, .coordinationFailed) }
            }
            XCTAssertEqual(events.values.last, target)
            let profile = harness.fixture.profile(harness.profileID.rawValue)
            XCTAssertEqual(FileManager.default.fileExists(atPath: profile.appendingPathComponent("active").path), pending.contains(target))
            XCTAssertEqual(FileManager.default.fileExists(atPath: harness.transactionDirectoryURL.path), pending.contains(target))
            XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.proposal)
            let state = try harness.store.classifyStartup(profileID: harness.profileID.rawValue)
            if [.syncProfileAfterCompleted, .removeCompletedPredecessor, .syncProfileAfterCompletedPredecessor].contains(target) {
                // Completed bytes can exist only after durable cleanup. A fresh
                // successful stabilization may permit another save, no receipt.
                XCTAssertEqual(state, .available)
            } else { XCTAssertNotEqual(state, .available, target.rawValue) }
            XCTAssertNil(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
            XCTAssertEqual(harness.budget.snapshot().count(.activeSourceSave), 0)
            XCTAssertEqual(harness.budget.snapshot().count(.retainedSourceSaveByte), 0)
            await harness.close()
        }
    }

    @MainActor
    func testT6PredecessorRetirementRechecksNamedHierarchyBeforeUnlink() async throws {
        for replaceProfile in [false, true] {
            let profileBox = T4URLBox()
            let retiredPath = T4URLBox()
            let mutated = T6BoundaryRecorder()
            let harness = try await T5Harness(retainingVerifiedFixture: false, finalizationCheckpoint: { boundary in
                guard boundary == .removeCompletedPredecessor else { return }
                let profile = try XCTUnwrap(profileBox.value)
                if replaceProfile {
                    let moved = profile.appendingPathExtension("moved")
                    try FileManager.default.moveItem(at: profile, to: moved)
                    try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
                    XCTAssertEqual(Darwin.chmod(profile.path, 0o700), 0)
                    retiredPath.value = moved.appendingPathComponent(ProjectFileWriteFinalizationCodec.nextLeaf)
                } else {
                    let lock = profile.appendingPathComponent(".recovery.lock")
                    try FileManager.default.moveItem(at: lock, to: profile.appendingPathComponent("original-lock"))
                    try Data().write(to: lock, options: .withoutOverwriting)
                    XCTAssertEqual(Darwin.chmod(lock.path, 0o600), 0)
                    retiredPath.value = profile.appendingPathComponent(ProjectFileWriteFinalizationCodec.nextLeaf)
                }
                mutated.record(boundary) // only after the intended substitution succeeded
            })
            defer { harness.remove() }
            profileBox.value = harness.fixture.profile(harness.profileID.rawValue)
            do { _ = try await harness.execute(); XCTFail("Expected substituted hierarchy refusal") } catch {}
            XCTAssertEqual(mutated.values, [.removeCompletedPredecessor])
            XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(retiredPath.value).path),
                "Must refuse before deleting the displaced predecessor")
            await harness.close()
        }
    }

    @MainActor
    func testT6VerifiedResultOwnsEmptyAndMaximumProposalUntilOneShotConsume() async throws {
        for count in [0, 1_048_576] {
            let proposal = Data(repeating: 0x61, count: count)
            let harness = try await T5Harness(retainingVerifiedFixture: false, proposal: proposal)
            defer { harness.remove() }
            XCTAssertNil(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
            _ = try await harness.execute()
            let result = try XCTUnwrap(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
            XCTAssertNil(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
            XCTAssertEqual(harness.budget.snapshot().count(.activeSourceSave), 1)
            XCTAssertEqual(harness.budget.snapshot().count(.retainedSourceSaveByte), count)
            XCTAssertTrue(try result.consume(expecting: harness.operation.key) { payload in
                XCTAssertEqual(payload.operationKey, harness.operation.key)
                XCTAssertEqual(payload.oldSource, harness.operation.key.accessKey.context.source)
                XCTAssertEqual(payload.oldIdentity, harness.operation.key.accessKey.oldSourceIdentity)
                XCTAssertNotEqual(payload.committedIdentity, payload.oldIdentity)
                XCTAssertEqual(payload.oldBaseline.byteCount, UInt64(harness.baseline.count))
                XCTAssertEqual(payload.oldBaseline.sha256, ProjectFileWriteRecoveryStore.sha256(harness.baseline))
                XCTAssertEqual(payload.proposedBytes, proposal)
                XCTAssertEqual(payload.format, .utf8)
                XCTAssertEqual(payload.sourceContractSHA256.count, 64)
                return true
            })
            XCTAssertFalse(result.consume(expecting: harness.operation.key) { _ in XCTFail("Replay"); return true })
            XCTAssertEqual(harness.budget.snapshot().count(.activeSourceSave), 0)
            XCTAssertEqual(harness.budget.snapshot().count(.retainedSourceSaveByte), 0)
            await harness.close()
        }
    }

    @MainActor
    func testT6VerifiedResultDropOrForeignConsumerReleasesPartitionWithoutApplication() async throws {
        for foreign in [false, true] {
            let harness = try await T5Harness(retainingVerifiedFixture: false)
            defer { harness.remove() }
            _ = try await harness.execute()
            var result = try XCTUnwrap(harness.operation.takeVerifiedResult(expecting: harness.operation.key)) as ProjectFileWriteVerifiedResult?
            XCTAssertEqual(harness.budget.snapshot().count(.activeSourceSave), 1)
            if foreign {
                let wrong = ProjectFileWriteOperationKey(accessKey: harness.operation.key.accessKey, generation: UUID())
                XCTAssertFalse(result!.consume(expecting: wrong) { _ in XCTFail("Foreign application"); return true })
                XCTAssertFalse(result!.consume(expecting: harness.operation.key) { _ in XCTFail("Already consumed"); return true })
            }
            result = nil
            XCTAssertEqual(harness.budget.snapshot().count(.activeSourceSave), 0)
            XCTAssertEqual(harness.budget.snapshot().count(.retainedSourceSaveByte), 0)
            await harness.close()
        }
    }

    @MainActor
    func testT6ResultCarriesCapturedFormatWithoutInferringFromProposalPrefix() async throws {
        let bom = Data([0xef, 0xbb, 0xbf])
        let cases: [(Data, Data, String, EditorTextFormat)] = [
            (Data("before".utf8), bom + Data("literal".utf8), "\u{feff}literal", .utf8),
            (bom + Data("before".utf8), bom + Data("after".utf8), "after", .utf8WithBOM),
            (bom + Data("before".utf8), bom, "", .utf8WithBOM),
            (bom + Data("before".utf8), bom + bom + Data("literal".utf8), "\u{feff}literal", .utf8WithBOM),
        ]
        for (baseline, proposal, text, format) in cases {
            let harness = try await T5Harness(retainingVerifiedFixture: false, baseline: baseline, proposal: proposal, proposedTextOverride: text)
            defer { harness.remove() }
            _ = try await harness.execute()
            let result = try XCTUnwrap(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
            XCTAssertTrue(try result.consume(expecting: harness.operation.key) { payload in
                XCTAssertEqual(payload.format, format)
                XCTAssertEqual(payload.proposedBytes, proposal)
                let decoded = try EditorTextCodec.decodeOwnedSubmittedBytes(payload.proposedBytes, format: payload.format)
                XCTAssertEqual(decoded.text, text)
                XCTAssertEqual(decoded.bytes, proposal)
                return true
            })
            await harness.close()
        }
    }

    @MainActor
    func testT6LateCancellationDuringCleanupPreservesResultOrTypedFailure() async throws {
        for failure in [false, true] {
            let gate = T5SynchronousGate()
            let reached = T6BoundaryRecorder()
            let harness = try await T5Harness(retainingVerifiedFixture: false, finalizationCheckpoint: {
                let target: ProjectFileWriteFinalizationBoundary = failure ? .createCompletedTemporary : .removeProposal
                if $0 == target {
                    reached.record($0); gate.enterAndWait()
                    if failure { throw T5InjectedFailure() }
                }
            })
            defer { harness.remove() }
            let execution = Task { try await harness.execute() }
            let entered = await Task.detached { gate.waitUntilEntered() }.value
            XCTAssertEqual(entered, .success)
            XCTAssertNil(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
            execution.cancel()
            gate.release()
            if failure {
                do { _ = try await execution.value; XCTFail("Expected typed post-cleanup failure") }
                catch { XCTAssertEqual(error as? ProjectFileWritePostCommitFailure, .finalizationPublication) }
                XCTAssertNil(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
            } else {
                let terminal = try await execution.value
                XCTAssertTrue(terminal.commitMayHaveHappened)
                XCTAssertTrue(terminal.cancellationRequested)
                let result = try XCTUnwrap(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
                XCTAssertTrue(result.consume(expecting: harness.operation.key) { $0.proposedBytes == harness.proposal })
            }
            XCTAssertEqual(reached.values.count, 1)
            await harness.close()
        }
    }

    @MainActor
    func testT6ResultCannotBeTakenAtFixedTerminalCaptureBeforeSubmissionRelease() async throws {
        let operationBox = T6OperationBox()
        let budgetBox = T5BudgetBox()
        let observations = T4ResultBox<[Int]>()
        let harness = try await T5Harness(retainingVerifiedFixture: false, terminalCapturedCheckpoint: {
            guard let operation = operationBox.value, let budget = budgetBox.value else { return }
            let hidden = operation.takeVerifiedResult(expecting: operation.key) == nil
            observations.set(.success([hidden ? 1 : 0,
                budget.snapshot().count(.activeSourceSave),
                budget.snapshot().count(.retainedSourceSaveByte)]))
        })
        defer { harness.remove() }
        operationBox.value = harness.operation; budgetBox.value = harness.budget
        _ = try await harness.execute()
        XCTAssertEqual(try observations.get().get(), [1, 1, 3_571_712])
        let result = try XCTUnwrap(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
        XCTAssertEqual(harness.budget.snapshot().count(.retainedSourceSaveByte), harness.proposal.count)
        XCTAssertFalse(harness.operation.requestCancellation(expecting: harness.operation.key))
        XCTAssertTrue(result.consume(expecting: harness.operation.key) { $0.proposedBytes == harness.proposal })
        await harness.close()
    }

    @MainActor
    func testT6TwoRealSavesSupersedeCompletedWitnessWithoutReusingAuthority() async throws {
        let harness = try await T5Harness(retainingVerifiedFixture: false)
        defer { harness.remove() }
        _ = try await harness.execute()
        let first = try XCTUnwrap(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
        XCTAssertTrue(first.consume(expecting: harness.operation.key) { $0.proposedBytes == harness.proposal })
        let finalURL = harness.fixture.profile(harness.profileID.rawValue)
            .appendingPathComponent(ProjectFileWriteFinalizationCodec.currentLeaf)
        let old = try ProjectFileWriteFinalizationCodec.decode(Data(contentsOf: finalURL))
        let proposal = Data("third version\n".utf8)
        let next = try await makeT6NextOperation(harness, proposal: proposal)
        let store = ProjectFileWriteRecoveryStore(appRoot: harness.fixture.appRoot, budget: harness.budget)
        _ = try await ProjectFileWriter(coordinatorFactory: ProjectFileWriteCoordinatorFactory(), worker: ProjectFileWriteCommitWorker(store: store)).execute(next.operation)
        let second = try XCTUnwrap(next.operation.takeVerifiedResult(expecting: next.operation.key))
        XCTAssertTrue(second.consume(expecting: next.operation.key) { payload in
            XCTAssertEqual(payload.proposedBytes, proposal)
            XCTAssertEqual(payload.oldBaseline.sha256, ProjectFileWriteRecoveryStore.sha256(harness.proposal))
            return true
        })
        let current = try ProjectFileWriteFinalizationCodec.decode(Data(contentsOf: finalURL))
        XCTAssertEqual(current.generation, 4)
        XCTAssertEqual(current.state, .completed)
        XCTAssertNotEqual(current.verified, old.verified)
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), proposal)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: finalURL.deletingLastPathComponent().path)),
            [".recovery.lock", ProjectFileWriteFinalizationCodec.currentLeaf])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: harness.fixture.projectRoot.path), ["source.txt"])
        XCTAssertEqual(harness.budget.snapshot().count(.activeSourceSave), 0)
        withExtendedLifetime(next.buffer) {}
        withExtendedLifetime(next.broker) {}
        await harness.close()
    }

    @MainActor
    private func makeT6NextOperation(_ harness: T5Harness, proposal: Data) async throws
        -> (operation: ProjectFileWriteOperation, buffer: EditorBufferStore, broker: ProjectFileWriteConsentBroker) {
        let old = harness.operation.key.accessKey.context.source
        var metadata = Darwin.stat()
        XCTAssertEqual(Darwin.lstat(harness.sourceURL.path, &metadata), 0)
        let source = try EditorSourceBinding(profileID: old.profileID, windowID: old.windowID,
            paneID: old.paneID, grantID: old.grantID, grantRevision: old.grantRevision,
            authorityEpoch: UUID(), rootIdentity: old.rootIdentity, relativePath: old.relativePath,
            fileIdentity: ProjectDescriptorIdentity(metadata: metadata).fileIdentity)
        var document = EditorDocument(source: source, baseline: try EditorTextCodec.decode(Data(contentsOf: harness.sourceURL)))
        try document.replaceText(try XCTUnwrap(String(data: proposal, encoding: .utf8)))
        let buffer = EditorBufferStore(document: document, displayName: "source.txt")
        let broker = ProjectFileWriteConsentBroker(budget: harness.budget)
        let ticket = try XCTUnwrap(buffer.makeFileWriteConsentOwnerTicket(
            selection: harness.operation.key.accessKey.context.selection, paneID: source.paneID,
            bufferID: buffer.id, documentID: buffer.document.id, sourceGeneration: buffer.sourceGeneration))
        let consent = try broker.request(ticket: ticket)
        let authorization = try broker.confirmConsent(id: consent.id)
        let request = try await harness.service.beginFileWriteSelection(authorization: authorization)
        let callback = try request.selectedProjectFolder(harness.fixture.projectRoot)
        let lease = try await harness.service.fileWriteLease(selection: callback)
        let operation = try await lease.claimOperation(expecting: lease.key)
        return (operation, buffer, broker)
    }

    @MainActor
    func testT6FinalizationFitsSevenRecoveryDescriptorsAtGlobalPressure() async throws {
        let budget = ProjectResourceBudget()
        let occupied = try budget.reserve([.init(.fileDescriptor, 85)])
        defer { occupied.release() }
        let descriptors = T4IntegerRecorder()
        let boundaries = T6BoundaryRecorder()
        let harness = try await T5Harness(retainingVerifiedFixture: false, budget: budget, finalizationCheckpoint: {
            boundaries.record($0)
            descriptors.record(budget.snapshot().count(.fileDescriptor))
        })
        defer { harness.remove() }
        _ = try await harness.execute()
        XCTAssertTrue(boundaries.values.contains(.syncProfileAfterCompletedPredecessor))
        XCTAssertLessThanOrEqual(descriptors.maximum, 96)
        let result = try XCTUnwrap(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
        XCTAssertTrue(result.consume(expecting: harness.operation.key) { $0.proposedBytes == harness.proposal })
        await harness.close()
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 85)
    }

    @MainActor
    func testT6InterruptedNextSavePublicationRepairsMetadataButActiveStillBlocks() async throws {
        for boundary in [ProjectFileWriteFinalizationBoundary.publishPending, .syncProfileAfterPending] {
            let harness = try await T5Harness(retainingVerifiedFixture: false)
            defer { harness.remove() }
            _ = try await harness.execute()
            let first = try XCTUnwrap(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
            XCTAssertTrue(first.consume(expecting: harness.operation.key) { _ in true })
            let next = try await makeT6NextOperation(harness, proposal: Data("third\n".utf8))
            let reached = T6BoundaryRecorder()
            let store = ProjectFileWriteRecoveryStore(appRoot: harness.fixture.appRoot, budget: harness.budget,
                finalizationCheckpoint: {
                    if $0 == boundary { reached.record($0); throw T5InjectedFailure() }
                })
            do {
                _ = try await ProjectFileWriter(coordinatorFactory: ProjectFileWriteCoordinatorFactory(),
                    worker: ProjectFileWriteCommitWorker(store: store)).execute(next.operation)
                XCTFail("Expected interrupted next-save publication")
            } catch {}
            XCTAssertEqual(reached.values, [boundary])
            XCTAssertNil(next.operation.takeVerifiedResult(expecting: next.operation.key))
            let profile = harness.fixture.profile(harness.profileID.rawValue)
            let current = profile.appendingPathComponent(ProjectFileWriteFinalizationCodec.currentLeaf)
            let temporary = profile.appendingPathComponent(ProjectFileWriteFinalizationCodec.nextLeaf)
            let before = try Data(contentsOf: current)
            XCTAssertTrue(FileManager.default.fileExists(atPath: temporary.path))
            let restart = ProjectFileWriteRecoveryStore(appRoot: harness.fixture.appRoot, budget: ProjectResourceBudget())
            guard case .projectReauthorizationRequired = try restart.classifyStartup(profileID: harness.profileID.rawValue) else {
                return XCTFail("Active graph must retain fresh-grant classification")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
            XCTAssertEqual(try Data(contentsOf: current), before)
            XCTAssertThrowsError(try restart.beginSession(profileID: harness.profileID.rawValue))
            XCTAssertEqual(try Data(contentsOf: harness.sourceURL), Data("third\n".utf8))
            withExtendedLifetime(next.buffer) {}; withExtendedLifetime(next.broker) {}
            await harness.close()
        }
    }

    @MainActor
    func testT6PendingPredecessorRetirementRefusesLatePermanentLockSubstitution() async throws {
        let harness = try await T5Harness(retainingVerifiedFixture: false)
        defer { harness.remove() }
        _ = try await harness.execute()
        let first = try XCTUnwrap(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
        XCTAssertTrue(first.consume(expecting: harness.operation.key) { _ in true })
        let next = try await makeT6NextOperation(harness, proposal: Data("third\n".utf8))
        let profile = harness.fixture.profile(harness.profileID.rawValue)
        let reached = T6BoundaryRecorder()
        let store = ProjectFileWriteRecoveryStore(appRoot: harness.fixture.appRoot, budget: harness.budget,
            finalizationCheckpoint: { boundary in
                guard boundary == .removePendingPredecessor else { return }
                let lock = profile.appendingPathComponent(".recovery.lock")
                try FileManager.default.moveItem(at: lock, to: profile.appendingPathComponent("original-lock"))
                try Data().write(to: lock, options: .withoutOverwriting)
                XCTAssertEqual(Darwin.chmod(lock.path, 0o600), 0)
                reached.record(boundary)
            })
        do {
            _ = try await ProjectFileWriter(coordinatorFactory: ProjectFileWriteCoordinatorFactory(),
                worker: ProjectFileWriteCommitWorker(store: store)).execute(next.operation)
            XCTFail("Expected lock substitution refusal")
        } catch {}
        XCTAssertEqual(reached.values, [.removePendingPredecessor])
        XCTAssertTrue(FileManager.default.fileExists(atPath: profile.appendingPathComponent(ProjectFileWriteFinalizationCodec.nextLeaf).path))
        XCTAssertNil(next.operation.takeVerifiedResult(expecting: next.operation.key))
        withExtendedLifetime(next.buffer) {}; withExtendedLifetime(next.broker) {}
        await harness.close()
    }

    @MainActor
    func testT6MaximumBaselineAndProposalKeepOnePartitionedSubmissionEnvelope() async throws {
        let baseline = Data(repeating: 0x61, count: 1_048_576)
        let proposal = Data(repeating: 0x62, count: 1_048_576)
        let budget = ProjectResourceBudget()
        let observed = T4IntegerRecorder()
        let harness = try await T5Harness(retainingVerifiedFixture: false,
            baseline: baseline, proposal: proposal, budget: budget, finalizationCheckpoint: { _ in
                observed.record(budget.snapshot().count(.retainedSourceSaveByte))
            })
        defer { harness.remove() }
        _ = try await harness.execute()
        XCTAssertEqual(observed.maximum, 3_571_712)
        XCTAssertEqual(budget.snapshot().count(.retainedSourceSaveByte), proposal.count)
        let result = try XCTUnwrap(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
        XCTAssertTrue(result.consume(expecting: harness.operation.key) { payload in
            XCTAssertEqual(payload.oldBaseline.byteCount, UInt64(baseline.count))
            XCTAssertEqual(payload.oldBaseline.sha256, ProjectFileWriteRecoveryStore.sha256(baseline))
            return payload.proposedBytes == proposal
        })
        XCTAssertEqual(budget.snapshot().count(.retainedSourceSaveByte), 0)
        await harness.close()
    }

    @MainActor
    func testT6KernelDescriptorLossBeforeTemporaryWriteRetainsUnpublishedEvidence() async throws {
        let temporaryBox = T4URLBox()
        let reached = T6BoundaryRecorder()
        let harness = try await T5Harness(retainingVerifiedFixture: false, finalizationCheckpoint: { boundary in
            guard boundary == .writePendingTemporary else { return }
            let temporary = try XCTUnwrap(temporaryBox.value)
            var named = Darwin.stat()
            guard Darwin.lstat(temporary.path, &named) == 0 else { throw POSIXError(.EIO) }
            let descriptors = (3..<256).filter { descriptor in
                var opened = Darwin.stat()
                return Darwin.fstat(Int32(descriptor), &opened) == 0
                    && opened.st_dev == named.st_dev && opened.st_ino == named.st_ino
            }
            // Revoke only the exact exclusively created fixture descriptor;
            // the next production descriptor proof must fail with EBADF.
            guard descriptors.count == 1, Darwin.close(Int32(descriptors[0])) == 0 else { throw POSIXError(.EIO) }
            reached.record(boundary)
        })
        let temporary = harness.fixture.profile(harness.profileID.rawValue)
            .appendingPathComponent(ProjectFileWriteFinalizationCodec.nextLeaf)
        temporaryBox.value = temporary
        defer { harness.remove() }
        do { _ = try await harness.execute(); XCTFail("Expected kernel write refusal") }
        catch { XCTAssertEqual(error as? ProjectFileWriteOperationError, .coordinationFailed) }
        XCTAssertEqual(reached.values, [.writePendingTemporary])
        XCTAssertEqual(try Data(contentsOf: temporary), Data(), "Descriptor loss must prevent any publication bytes")
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.proposal)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.verifiedURL.path))
        XCTAssertNil(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
        XCTAssertThrowsError(try harness.store.beginSession(profileID: harness.profileID.rawValue))
        XCTAssertEqual(harness.budget.snapshot().count(.retainedSourceSaveByte), 0)
        await harness.close()
    }

    @MainActor
    func testT6EveryTemporaryMutationRechecksLateNamedHierarchyBeforeProceeding() async throws {
        let targets: [ProjectFileWriteFinalizationBoundary] = [
            .createPendingTemporary, .writePendingTemporary, .syncPendingTemporary,
            .createCompletedTemporary, .writeCompletedTemporary, .syncCompletedTemporary,
        ]
        for target in targets {
            for replaceProfile in [false, true] {
                let profileBox = T4URLBox()
                let retainedTemporary = T4URLBox()
                let mutations = T6BoundaryRecorder()
                let events = T6BoundaryRecorder()
                let harness = try await T5Harness(retainingVerifiedFixture: false, finalizationCheckpoint: { boundary in
                    events.record(boundary)
                    guard boundary == target else { return }
                    let profile = try XCTUnwrap(profileBox.value)
                    if replaceProfile {
                        let moved = profile.appendingPathExtension("moved")
                        try FileManager.default.moveItem(at: profile, to: moved)
                        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
                        XCTAssertEqual(Darwin.chmod(profile.path, 0o700), 0)
                        retainedTemporary.value = moved.appendingPathComponent(ProjectFileWriteFinalizationCodec.nextLeaf)
                    } else {
                        let lock = profile.appendingPathComponent(".recovery.lock")
                        try FileManager.default.moveItem(at: lock, to: profile.appendingPathComponent("original-lock"))
                        try Data().write(to: lock, options: .withoutOverwriting)
                        XCTAssertEqual(Darwin.chmod(lock.path, 0o600), 0)
                        retainedTemporary.value = profile.appendingPathComponent(ProjectFileWriteFinalizationCodec.nextLeaf)
                    }
                    mutations.record(boundary)
                })
                defer { harness.remove() }
                profileBox.value = harness.fixture.profile(harness.profileID.rawValue)
                do { _ = try await harness.execute(); XCTFail("Expected substituted hierarchy refusal") } catch {}
                XCTAssertEqual(mutations.values, [target])
                XCTAssertEqual(events.values.last, target, "No dependent mutation/checkpoint may follow \(target)")
                let temporary = try XCTUnwrap(retainedTemporary.value)
                if target == .createPendingTemporary || target == .createCompletedTemporary {
                    XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path), "No creation in retired hierarchy")
                } else if target == .writePendingTemporary || target == .writeCompletedTemporary {
                    XCTAssertEqual(try Data(contentsOf: temporary), Data(), "No write after hierarchy loss")
                }
                XCTAssertNil(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
                await harness.close()
            }
        }
    }

    @MainActor
    func testT7RealWriterLifetimeInvalidationBeforeGateAndThroughoutCleanup() async throws {
        for phase in ["before-admission", "after-exchange", "during-cleanup", "completion-publication"] {
            for action in ["source-detach", "session-close", "window-close", "profile-recovery"] {
                let gate = T5SynchronousGate()
                let invalidationStarted = DispatchSemaphore(value: 0)
                let source = ProjectFileWriteLivenessLeaf { invalidationStarted.signal() }
                let harness = try await T5Harness(retainingVerifiedFixture: false,
                    sourceLiveness: source,
                    serviceLivenessFactory: { ProjectFileWriteLivenessLeaf { invalidationStarted.signal() } },
                    finalizationCheckpoint: { boundary in
                        if (phase == "during-cleanup" && boundary == .removeProposal)
                            || (phase == "completion-publication" && boundary == .createCompletedTemporary) { gate.enterAndWait() }
                    }, checkpoint: { boundary in
                        if (phase == "before-admission" && boundary == .commitBeforeAdmission)
                            || (phase == "after-exchange" && boundary == .commitExchangeReturned) { gate.enterAndWait() }
                    })
                defer { harness.remove() }
                let execution = Task { try await harness.execute() }
                let entered = await Task.detached { gate.waitUntilEntered() }.value
                XCTAssertEqual(entered, .success, "\(phase)/\(action)")
                let releaser = Task.detached {
                    let started = T5Semaphore.wait(invalidationStarted)
                    gate.release()
                    return started
                }
                let recoveryID = UUID()
                let invalidation = Task { @MainActor in
                    switch action {
                    case "source-detach": harness.buffer.detachSource()
                    case "session-close": harness.buffer.session.dispose()
                    case "window-close": try await harness.service.closeWindow(harness.windowID)
                    default:
                        try await harness.service.beginProfileRecovery(recoveryID: recoveryID)
                        _ = try await harness.service.drainProfileRecovery(recoveryID: recoveryID)
                    }
                }
                let started = await releaser.value
                XCTAssertEqual(started, .success, "\(phase)/\(action)")
                if phase == "before-admission" {
                    do { _ = try await execution.value; XCTFail("Expected pre-admission invalidation") } catch {}
                    XCTAssertNil(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
                    XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
                } else {
                    let terminal = try await execution.value
                    XCTAssertTrue(terminal.commitMayHaveHappened)
                    let result = try XCTUnwrap(harness.operation.takeVerifiedResult(expecting: harness.operation.key))
                    // Closed/detached UI owners cannot apply this receipt. Drop
                    // its exact owned payload after proving cleanup completed.
                    XCTAssertFalse(result.consume(expecting: harness.operation.key) { payload in
                        XCTAssertEqual(payload.proposedBytes, harness.proposal)
                        return false
                    })
                    let current = harness.fixture.profile(harness.profileID.rawValue)
                        .appendingPathComponent(ProjectFileWriteFinalizationCodec.currentLeaf)
                    XCTAssertEqual(try ProjectFileWriteFinalizationCodec.decode(Data(contentsOf: current)).state, .completed)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: harness.transactionDirectoryURL.path))
                }
                try await invalidation.value
                let terminal = await harness.operation.terminalObservation()
                XCTAssertEqual(terminal.commitMayHaveHappened, phase != "before-admission")
                await harness.close()
                XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
                XCTAssertEqual(harness.budget.snapshot().count(.activeSourceSave), 0)
                XCTAssertEqual(harness.budget.snapshot().count(.retainedSourceSaveByte), 0)
                XCTAssertEqual(harness.scopes.snapshot().starts, harness.scopes.snapshot().stops)
            }
        }
    }

    func testT5WriterConstructsOnlyFromRecoveryDependencies() throws {
        let fixture = try RecoveryStoreFixture()
        defer { fixture.remove() }
        let worker = ProjectFileWriteCommitWorker(
            store: ProjectFileWriteRecoveryStore(
                appRoot: fixture.appRoot, budget: ProjectResourceBudget()))
        XCTAssertEqual(worker.description, "ProjectFileWriteCommitWorker([redacted])")
    }

    @MainActor
    func testT5PreparedGraphIsBoundToTheCapabilityAttempt() async throws {
        let harness = try await T5Harness()
        defer { harness.remove() }

        _ = try await harness.execute()
        let verified = try ProjectFileWriteRecoveryRecordCodec.inspectVerified(
            Data(contentsOf: harness.verifiedURL))
        XCTAssertEqual(
            verified.transaction.attemptID,
            harness.operation.key.accessKey.attemptKey.attemptID
                .uuidString.lowercased())
        await harness.close()
    }

    @MainActor
    func testT5WorkerDrainsPreparedOwnerBeforeS1cTerminalCapture()
        async throws {
        let probe = T5DrainProbeBox()
        let harness = try await T5Harness(
            terminalCapturedCheckpoint: {
                guard let input = probe.input else {
                    probe.record(.missing)
                    return
                }
                let store = ProjectFileWriteRecoveryStore(
                    appRoot: input.fixture.appRoot,
                    budget: ProjectResourceBudget())
                let result: ProjectFileWriteRecoveryStoreError?
                do {
                    let unexpected = try store.beginSession(
                        profileID: input.profileID)
                    unexpected.close()
                    result = nil
                } catch {
                    result = error as? ProjectFileWriteRecoveryStoreError
                }
                probe.record(.captured(
                    scopes: input.scopes.snapshot(),
                    descriptors: input.budget.snapshot().count(.fileDescriptor),
                    freshSessionError: result))
            })
        probe.input = .init(
            scopes: harness.scopes,
            fixture: harness.fixture,
            profileID: harness.profileID.rawValue,
            budget: harness.budget)
        defer { harness.remove() }

        _ = try await harness.execute()

        guard case .captured(let scopes, let descriptors, let error) = probe.value
        else {
            return XCTFail("Missing terminal drain observation")
        }
        XCTAssertEqual(scopes.starts, 1)
        XCTAssertEqual(scopes.stops, 1)
        XCTAssertEqual(descriptors, 1)
        XCTAssertEqual(error, .retained)
        await harness.close()
    }

    @MainActor
    func testT5FailureDrainsRecoveryOwnersBeforeS1cTerminalCapture()
        async throws {
        for failure in [ProjectFileWriteRecoveryStageBoundary.createStage, .commitBeforeAdmission, .commitExchangeReturned, .createVerified] {
        let probe = T5DrainProbeBox()
        let harness = try await T5Harness(
            checkpoint: { if $0 == failure { throw T5InjectedFailure() } },
            terminalCapturedCheckpoint: {
                guard let input = probe.input else {
                    probe.record(.missing)
                    return
                }
                let store = ProjectFileWriteRecoveryStore(
                    appRoot: input.fixture.appRoot,
                    budget: ProjectResourceBudget())
                let result: ProjectFileWriteRecoveryStoreError?
                do {
                    let unexpected = try store.beginSession(
                        profileID: input.profileID)
                    unexpected.close()
                    result = nil
                } catch {
                    result = error as? ProjectFileWriteRecoveryStoreError
                }
                probe.record(.captured(
                    scopes: input.scopes.snapshot(),
                    descriptors: input.budget.snapshot().count(.fileDescriptor),
                    freshSessionError: result))
            })
        probe.input = .init(
            scopes: harness.scopes,
            fixture: harness.fixture,
            profileID: harness.profileID.rawValue,
            budget: harness.budget)
        defer { harness.remove() }

        do { _ = try await harness.execute(); XCTFail("Expected boundary failure") } catch {}

        guard case .captured(let scopes, let descriptors, let error) = probe.value
        else {
            return XCTFail("Missing terminal drain observation")
        }
        XCTAssertEqual(scopes.starts, 1)
        XCTAssertEqual(scopes.stops, 1)
        XCTAssertEqual(descriptors, 1)
        XCTAssertEqual(error, .retained)
        await harness.close()
        }
    }

    @MainActor
    func testT5RealCoordinatorCapabilityExchangesOnceAndPublishesVerified()
        async throws {
        let harness = try await T5Harness()
        defer { harness.remove() }

        let terminal = try await harness.execute()

        XCTAssertEqual(terminal.resolution, .commitRisk)
        XCTAssertTrue(terminal.commitMayHaveHappened)
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.proposal)
        XCTAssertEqual(try Data(contentsOf: harness.stageURL), harness.baseline)
        let verified = try ProjectFileWriteRecoveryRecordCodec.inspectVerified(
            Data(contentsOf: harness.verifiedURL))
        let active = harness.verifiedURL.deletingLastPathComponent()
        let anchorURL = active.appendingPathComponent(
            ProjectFileWriteRecoveryRecordCodec.anchorLeaf)
        let stageReadyURL = active.appendingPathComponent(
            ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf)
        let namespaceURL = harness.transactionDirectoryURL
            .appendingPathComponent(
                ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf)
        let baselineURL = active.appendingPathComponent(
            ProjectFileWriteRecoveryRecordCodec.baselineLeaf)
        let proposalURL = active.appendingPathComponent(
            ProjectFileWriteRecoveryRecordCodec.proposalLeaf)
        let contractURL = active.appendingPathComponent(
            ProjectFileWriteRecoveryRecordCodec.sourceContractLeaf)
        XCTAssertEqual(
            verified.transaction.attemptID,
            harness.operation.key.accessKey.attemptKey.attemptID
                .uuidString.lowercased())
        XCTAssertEqual(
            verified.transaction.transactionID,
            harness.transactionID.uuidString.lowercased())
        XCTAssertEqual(
            verified.committed.identity,
            try harness.fixture.recoveryIdentity(harness.sourceURL))
        XCTAssertEqual(
            verified.displaced.identity,
            try harness.fixture.recoveryIdentity(harness.stageURL))
        XCTAssertTrue(ProjectFileWriteRecoveryIdentityContinuity.directory(
            try harness.fixture.recoveryIdentity(
                harness.sourceURL.deletingLastPathComponent()),
            verified.sourceParentIdentity))
        XCTAssertEqual(verified.stageIdentity, verified.displaced.identity)
        XCTAssertEqual(
            verified.committed.payload,
            t5Payload(harness.proposal))
        XCTAssertEqual(
            verified.displaced.payload,
            t5Payload(harness.baseline))
        XCTAssertEqual(verified.stagePayload, t5Payload(harness.baseline))
        XCTAssertEqual(
            verified.anchorLink,
            try t5RecordLink(
                anchorURL,
                leaf: ProjectFileWriteRecoveryRecordCodec.anchorLeaf,
                fixture: harness.fixture))
        XCTAssertEqual(
            verified.namespaceReadyLink,
            try t5RecordLink(
                namespaceURL,
                leaf: ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf,
                fixture: harness.fixture))
        XCTAssertEqual(
            verified.stageReadyLink,
            try t5RecordLink(
                stageReadyURL,
                leaf: ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf,
                fixture: harness.fixture))
        XCTAssertEqual(
            verified.copies.baseline,
            try t5Copy(
                baselineURL,
                leaf: ProjectFileWriteRecoveryRecordCodec.baselineLeaf,
                fixture: harness.fixture))
        XCTAssertEqual(
            verified.copies.proposal,
            try t5Copy(
                proposalURL,
                leaf: ProjectFileWriteRecoveryRecordCodec.proposalLeaf,
                fixture: harness.fixture))
        XCTAssertEqual(
            verified.copies.sourceContract,
            try t5Copy(
                contractURL,
                leaf: ProjectFileWriteRecoveryRecordCodec.sourceContractLeaf,
                fixture: harness.fixture))
        await harness.close()
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
        XCTAssertEqual(harness.budget.snapshot().reservations, 0)
    }

    @MainActor
    func testT5CancellationBeforeGateWinsWithoutExchange() async throws {
        let gate = T5SynchronousGate()
        let exchanger = T5ScriptedExchanger(.succeed)
        let harness = try await T5Harness(
            exchanger: exchanger,
            checkpoint: { boundary in
                if boundary == .commitBeforeAdmission { gate.enterAndWait() }
            })
        defer { harness.remove() }
        let execution = Task { try await harness.execute() }
        let entered = await Task.detached { gate.waitUntilEntered() }.value
        XCTAssertEqual(entered, .success)

        XCTAssertTrue(harness.operation.requestCancellation(
            expecting: harness.operation.key))
        gate.release()
        do {
            _ = try await execution.value
            XCTFail("Expected refused admission")
        } catch {
            XCTAssertEqual(
                error as? ProjectFileWriteOperationError, .coordinationFailed)
        }
        let terminal = await harness.operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .cancelledBeforeCommit)
        XCTAssertFalse(terminal.commitMayHaveHappened)
        XCTAssertEqual(exchanger.callCount, 0)
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
        XCTAssertEqual(try Data(contentsOf: harness.stageURL), harness.proposal)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.verifiedURL.path))
        await harness.close()
    }

    @MainActor
    func testT5SourceInvalidationBeforeAdmissionRefusesExchangeAndJoins()
        async throws {
        let gate = T5SynchronousGate()
        let sourceLiveness = ProjectFileWriteLivenessLeaf()
        let exchanger = T5ScriptedExchanger(.succeed)
        let harness = try await T5Harness(
            sourceLiveness: sourceLiveness,
            exchanger: exchanger,
            checkpoint: { boundary in
                if boundary == .commitBeforeAdmission { gate.enterAndWait() }
            })
        defer { harness.remove() }
        let execution = Task { try await harness.execute() }
        let entered = await Task.detached { gate.waitUntilEntered() }.value
        XCTAssertEqual(entered, .success)

        harness.buffer.detachSource()
        gate.release()
        do {
            _ = try await execution.value
            XCTFail("Expected source invalidation to refuse commit admission")
        } catch {
            XCTAssertEqual(
                error as? ProjectFileWriteOperationError, .coordinationFailed)
        }
        let terminal = await harness.operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .failedBeforeCommit)
        XCTAssertFalse(terminal.commitMayHaveHappened)
        XCTAssertEqual(exchanger.callCount, 0)
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
        XCTAssertEqual(try Data(contentsOf: harness.stageURL), harness.proposal)
        await harness.close()
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
    }

    @MainActor
    func testT5ServiceInvalidationBeforeAdmissionRefusesExchangeAndJoins()
        async throws {
        let gate = T5SynchronousGate()
        let invalidationStarted = DispatchSemaphore(value: 0)
        let exchanger = T5ScriptedExchanger(.succeed)
        let harness = try await T5Harness(
            serviceLivenessFactory: {
                ProjectFileWriteLivenessLeaf {
                    invalidationStarted.signal()
                }
            },
            exchanger: exchanger,
            checkpoint: { boundary in
                if boundary == .commitBeforeAdmission { gate.enterAndWait() }
            })
        defer { harness.remove() }
        let execution = Task { try await harness.execute() }
        let entered = await Task.detached { gate.waitUntilEntered() }.value
        XCTAssertEqual(entered, .success)

        let closing = Task { try await harness.service.closeWindow(harness.windowID) }
        let invalidation = await Task.detached {
            T5Semaphore.wait(invalidationStarted)
        }.value
        XCTAssertEqual(invalidation, .success)
        gate.release()
        do {
            _ = try await execution.value
            XCTFail("Expected service invalidation to refuse commit admission")
        } catch {
            XCTAssertEqual(
                error as? ProjectFileWriteOperationError, .coordinationFailed)
        }
        try await closing.value
        let terminal = await harness.operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .failedBeforeCommit)
        XCTAssertFalse(terminal.commitMayHaveHappened)
        XCTAssertEqual(exchanger.callCount, 0)
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
        XCTAssertEqual(try Data(contentsOf: harness.stageURL), harness.proposal)
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
    }

    @MainActor
    func testT5IntegratedCommitStartsOnlyTheSingleS1ProjectScope()
        async throws {
        let harness = try await T5Harness()
        defer { harness.remove() }
        let terminal = try await harness.execute()

        XCTAssertEqual(terminal.resolution, .commitRisk)
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.proposal)
        XCTAssertEqual(try Data(contentsOf: harness.stageURL), harness.baseline)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.verifiedURL.path))
        await harness.close()
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
        let scopeCounts = harness.scopes.snapshot()
        XCTAssertEqual(scopeCounts.starts, 1)
        XCTAssertEqual(scopeCounts.stops, 1)
    }

    @MainActor
    func testT5WriterAndPreparedContinuationAreOneUseAfterSuccess()
        async throws {
        let exchanger = T5ScriptedExchanger(.succeed)
        let harness = try await T5Harness(exchanger: exchanger)
        defer { harness.remove() }

        _ = try await harness.execute()
        do {
            _ = try await harness.execute()
            XCTFail("Expected writer replay to be rejected")
        } catch {
            XCTAssertEqual(error as? ProjectFileWriteOperationError, .invalidState)
        }

        XCTAssertEqual(exchanger.callCount, 1)
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.proposal)
        XCTAssertEqual(try Data(contentsOf: harness.stageURL), harness.baseline)
        await harness.close()
    }

    @MainActor
    func testT5AdmissionBeforeCancellationCompletesOneExchangeAndVerification()
        async throws {
        let gate = T5SynchronousGate()
        let exchanger = T5ScriptedExchanger(.blockAfterSwap, gate: gate)
        let harness = try await T5Harness(exchanger: exchanger)
        defer { harness.remove() }
        let execution = Task { try await harness.execute() }
        let entered = await Task.detached { gate.waitUntilEntered() }.value
        XCTAssertEqual(entered, .success)

        XCTAssertTrue(harness.operation.requestCancellation(
            expecting: harness.operation.key))
        gate.release()
        let terminal = try await execution.value
        XCTAssertEqual(terminal.resolution, .commitRisk)
        XCTAssertTrue(terminal.cancellationRequested)
        XCTAssertEqual(exchanger.callCount, 1)
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.proposal)
        XCTAssertEqual(try Data(contentsOf: harness.stageURL), harness.baseline)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.verifiedURL.path))
        await harness.close()
    }

    @MainActor
    func testT5AdmissionBeforeSessionInvalidationFinishesVerification()
        async throws {
        let gate = T5SynchronousGate()
        let invalidationStarted = DispatchSemaphore(value: 0)
        let sourceLiveness = ProjectFileWriteLivenessLeaf {
            invalidationStarted.signal()
        }
        let exchanger = T5ScriptedExchanger(.blockAfterSwap, gate: gate)
        let harness = try await T5Harness(
            sourceLiveness: sourceLiveness,
            exchanger: exchanger)
        defer { harness.remove() }
        let execution = Task { try await harness.execute() }
        let entered = await Task.detached { gate.waitUntilEntered() }.value
        XCTAssertEqual(entered, .success)

        let releaser = Task.detached {
            let started = T5Semaphore.wait(invalidationStarted)
            gate.release()
            return started
        }
        harness.buffer.session.dispose()
        let invalidation = await releaser.value
        XCTAssertEqual(invalidation, .success)
        let terminal = try await execution.value

        XCTAssertEqual(terminal.resolution, .commitRisk)
        XCTAssertEqual(exchanger.callCount, 1)
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.proposal)
        XCTAssertEqual(try Data(contentsOf: harness.stageURL), harness.baseline)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.verifiedURL.path))
        await harness.close()
    }

    @MainActor
    func testT5AdmissionBeforeServiceCloseFinishesVerificationAndJoins()
        async throws {
        let gate = T5SynchronousGate()
        let invalidationStarted = DispatchSemaphore(value: 0)
        let exchanger = T5ScriptedExchanger(.blockAfterSwap, gate: gate)
        let harness = try await T5Harness(
            serviceLivenessFactory: {
                ProjectFileWriteLivenessLeaf {
                    invalidationStarted.signal()
                }
            },
            exchanger: exchanger)
        defer { harness.remove() }
        let execution = Task { try await harness.execute() }
        let entered = await Task.detached { gate.waitUntilEntered() }.value
        XCTAssertEqual(entered, .success)

        let closing = Task { try await harness.service.closeWindow(harness.windowID) }
        let releaser = Task.detached {
            let started = T5Semaphore.wait(invalidationStarted)
            gate.release()
            return started
        }
        let invalidation = await releaser.value
        XCTAssertEqual(invalidation, .success)
        let terminal = try await execution.value
        try await closing.value

        XCTAssertEqual(terminal.resolution, .commitRisk)
        XCTAssertEqual(exchanger.callCount, 1)
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.proposal)
        XCTAssertEqual(try Data(contentsOf: harness.stageURL), harness.baseline)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.verifiedURL.path))
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
    }

    @MainActor
    func testT5LateSourceAndStageTypeSubstitutionsNeverReachExchange()
        async throws {
        for target in T5PreExchangeTarget.allCases {
            for replacement in T5LeafReplacement.allCases {
                do {
                    let gate = T5SynchronousGate()
                    let exchanger = T5ScriptedExchanger(.succeed)
                    let harness = try await T5Harness(
                        exchanger: exchanger,
                        checkpoint: { boundary in
                            if boundary == .commitBeforeAdmission {
                                gate.enterAndWait()
                            }
                        })
                    defer { harness.remove() }
                    let execution = Task { try await harness.execute() }
                    let entered = await Task.detached {
                        gate.waitUntilEntered()
                    }.value
                    XCTAssertEqual(entered, .success, "\(target)-\(replacement)")
                    let targetURL = target == .source
                        ? harness.sourceURL : harness.stageURL
                    let original = target == .source
                        ? harness.baseline : harness.proposal
                    let backup = try replaceT5Leaf(
                        at: targetURL,
                        with: replacement,
                        preserving: original)
                    gate.release()

                    do {
                        _ = try await execution.value
                        XCTFail("Expected \(target)-\(replacement) refusal")
                    } catch {
                        XCTAssertEqual(
                            error as? ProjectFileWriteOperationError,
                            .coordinationFailed,
                            "\(target)-\(replacement)")
                    }
                    let terminal = await harness.operation.terminalObservation()
                    XCTAssertEqual(
                        terminal.resolution, .failedBeforeCommit,
                        "\(target)-\(replacement)")
                    XCTAssertEqual(exchanger.callCount, 0, "\(target)-\(replacement)")
                    XCTAssertEqual(try Data(contentsOf: backup), original)
                    try assertT5Leaf(
                        targetURL, has: replacement,
                        label: "\(target)-\(replacement)")
                    XCTAssertFalse(FileManager.default.fileExists(
                        atPath: harness.verifiedURL.path))
                    await harness.close()
                }
            }
        }
    }

    @MainActor
    func testT5ExchangeFailureBeforeAndAfterKernelSwapRetainsTruthfulState()
        async throws {
        for behavior in [
            T5ScriptedExchanger.Behavior.failBefore,
            .swapThenFail,
        ] {
            let exchanger = T5ScriptedExchanger(behavior)
            let harness = try await T5Harness(exchanger: exchanger)
            defer { harness.remove() }
            do {
                _ = try await harness.execute()
                XCTFail("Expected exchange ambiguity")
            } catch {
                XCTAssertEqual(
                    error as? ProjectFileWriteOperationError, .coordinationFailed)
            }
            let terminal = await harness.operation.terminalObservation()
            XCTAssertEqual(terminal.resolution, .commitRisk)
            XCTAssertEqual(exchanger.callCount, 1)
            if behavior == .failBefore {
                XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
                XCTAssertEqual(try Data(contentsOf: harness.stageURL), harness.proposal)
            } else {
                XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.proposal)
                XCTAssertEqual(try Data(contentsOf: harness.stageURL), harness.baseline)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: harness.verifiedURL.path))
            await harness.close()
            XCTAssertEqual(
                try harness.restartClassification(),
                behavior == .failBefore ? .stageReadyPreCommit : .postCommitUnverified)
        }
    }

    @MainActor
    func testT5EveryPostExchangeSyncAndVerifiedPublicationFailureIsAmbiguous()
        async throws {
        let boundaries: [ProjectFileWriteRecoveryStageBoundary] = [
            .commitExchangeReturned,
            .verifyCommittedEndpoint, .syncCommittedFile,
            .verifyDisplacedEndpoint, .syncDisplacedFile,
            .syncSourceParentAfterExchange, .syncTransactionAfterExchange,
            .syncProjectRootAfterExchange,
            .createVerified, .writeVerified,
            .syncVerifiedFile, .syncActiveAfterVerified, .verifiedReadback,
        ]
        for boundary in boundaries {
            let harness = try await T5Harness(checkpoint: {
                if $0 == boundary { throw T5InjectedFailure() }
            })
            defer { harness.remove() }
            do {
                _ = try await harness.execute()
                XCTFail("Expected \(boundary.rawValue) failure")
            } catch {
                XCTAssertEqual(
                    error as? ProjectFileWriteOperationError,
                    .coordinationFailed,
                    boundary.rawValue)
            }
            let terminal = await harness.operation.terminalObservation()
            XCTAssertEqual(terminal.resolution, .commitRisk, boundary.rawValue)
            XCTAssertEqual(
                try Data(contentsOf: harness.sourceURL),
                harness.proposal,
                boundary.rawValue)
            XCTAssertEqual(
                try Data(contentsOf: harness.stageURL),
                harness.baseline,
                boundary.rawValue)
            await harness.close()
            XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
            try harness.assertFreshSessionBlocked()
        }
    }

    @MainActor
    func testT5PostExchangeEndpointDriftRetainsBothObjectsAndBlocksRecovery()
        async throws {
        for target in T5PostExchangeTarget.allCases {
            for drift in T5EndpointDrift.allCases {
                do {
                    let once = T4Once()
                    let box = T5URLsBox()
                    let exchanger = T5ScriptedExchanger(.succeed)
                    let harness = try await T5Harness(
                        exchanger: exchanger,
                        checkpoint: { boundary in
                            let expected: ProjectFileWriteRecoveryStageBoundary =
                                target == .committed
                                    ? .verifyCommittedEndpoint
                                    : .verifyDisplacedEndpoint
                            if boundary == expected, once.claim("mutate") {
                                guard let urls = box.value else {
                                    throw T5InjectedFailure()
                                }
                                try driftT5Endpoint(
                                    target == .committed
                                        ? urls.source : urls.stage,
                                    drift: drift)
                            }
                        })
                    box.value = .init(
                        source: harness.sourceURL,
                        stage: harness.stageURL,
                        verified: harness.verifiedURL)
                    defer { harness.remove() }

                    do {
                        _ = try await harness.execute()
                        XCTFail("Expected \(target)-\(drift) ambiguity")
                    } catch {
                        XCTAssertEqual(
                            error as? ProjectFileWriteOperationError,
                            .coordinationFailed,
                            "\(target)-\(drift)")
                    }
                    let terminal = await harness.operation.terminalObservation()
                    XCTAssertEqual(
                        terminal.resolution, .commitRisk,
                        "\(target)-\(drift)")
                    XCTAssertEqual(exchanger.callCount, 1, "\(target)-\(drift)")
                    XCTAssertFalse(FileManager.default.fileExists(
                        atPath: harness.verifiedURL.path))
                    if target == .committed {
                        XCTAssertEqual(
                            try Data(contentsOf: harness.stageURL),
                            harness.baseline,
                            "\(target)-\(drift)")
                    } else {
                        XCTAssertEqual(
                            try Data(contentsOf: harness.sourceURL),
                            harness.proposal,
                            "\(target)-\(drift)")
                    }
                    await harness.close()
                    let expectedRestart:
                        ProjectFileWriteRecoveryProjectClassification =
                        target == .displaced && drift.addsTransactionEntry
                            ? .unknownProjectNamespaceRetained
                            : .mismatchedRetained
                    XCTAssertEqual(
                        try harness.restartClassification(),
                        expectedRestart,
                        "\(target)-\(drift)")
                }
            }
        }
    }

    @MainActor
    func testT5VerifiedCollisionAndReadbackDriftAreNeverAdopted()
        async throws {
        do {
            let foreign = Data("foreign verified\n".utf8)
            let once = T4Once()
            let box = T5URLsBox()
            let harness = try await T5Harness(checkpoint: { boundary in
                if boundary == .createVerified, once.claim("collision") {
                    guard let urls = box.value else {
                        throw T5InjectedFailure()
                    }
                    try foreign.write(to: urls.verified)
                }
            })
            box.value = .init(
                source: harness.sourceURL,
                stage: harness.stageURL,
                verified: harness.verifiedURL)
            defer { harness.remove() }
            do {
                _ = try await harness.execute()
                XCTFail("Expected verified collision")
            } catch {
                XCTAssertEqual(
                    error as? ProjectFileWriteOperationError,
                    .coordinationFailed)
            }
            let terminal = await harness.operation.terminalObservation()
            XCTAssertEqual(terminal.resolution, .commitRisk)
            XCTAssertEqual(try Data(contentsOf: harness.verifiedURL), foreign)
            await harness.close()
            try harness.assertFreshSessionBlocked()
        }

        do {
            let suffix = Data("drift".utf8)
            let once = T4Once()
            let box = T5URLsBox()
            let harness = try await T5Harness(checkpoint: { boundary in
                if boundary == .verifiedReadback, once.claim("readback") {
                    guard let urls = box.value else {
                        throw T5InjectedFailure()
                    }
                    try appendT5Bytes(suffix, to: urls.verified)
                }
            })
            box.value = .init(
                source: harness.sourceURL,
                stage: harness.stageURL,
                verified: harness.verifiedURL)
            defer { harness.remove() }
            do {
                _ = try await harness.execute()
                XCTFail("Expected verified readback drift")
            } catch {
                XCTAssertEqual(
                    error as? ProjectFileWriteOperationError,
                    .coordinationFailed)
            }
            let terminal = await harness.operation.terminalObservation()
            XCTAssertEqual(terminal.resolution, .commitRisk)
            let retained = try Data(contentsOf: harness.verifiedURL)
            XCTAssertEqual(Data(retained.suffix(suffix.count)), suffix)
            await harness.close()
            try harness.assertFreshSessionBlocked()
        }
    }

    @MainActor
    func testT5SuccessfulDurabilityOrderIsExact() async throws {
        let recorder = T4BoundaryRecorder()
        let exchanger = T5ScriptedExchanger(.succeed)
        let harness = try await T5Harness(
            exchanger: exchanger,
            checkpoint: { recorder.record($0) })
        defer { harness.remove() }

        _ = try await harness.execute()

        let expected: [ProjectFileWriteRecoveryStageBoundary] = [
            .commitBeforeAdmission,
            .commitExchangeReturned,
            .verifyCommittedEndpoint, .syncCommittedFile,
            .verifyDisplacedEndpoint, .syncDisplacedFile,
            .syncSourceParentAfterExchange,
            .syncTransactionAfterExchange,
            .syncProjectRootAfterExchange,
            .createVerified, .writeVerified, .syncVerifiedFile,
            .syncActiveAfterVerified, .verifiedReadback,
        ]
        XCTAssertEqual(
            recorder.values.filter { expected.contains($0) }, expected)
        XCTAssertEqual(exchanger.callCount, 1)
        await harness.close()
    }

    @MainActor
    func testT5FailureBeforeAdmissionNeverMutatesSource() async throws {
        let exchanger = T5ScriptedExchanger(.succeed)
        let harness = try await T5Harness(
            exchanger: exchanger,
            checkpoint: {
                if $0 == .commitBeforeAdmission { throw T5InjectedFailure() }
            })
        defer { harness.remove() }

        do {
            _ = try await harness.execute()
            XCTFail("Expected pre-admission failure")
        } catch {
            XCTAssertEqual(
                error as? ProjectFileWriteOperationError, .coordinationFailed)
        }
        let terminal = await harness.operation.terminalObservation()
        XCTAssertEqual(terminal.resolution, .failedBeforeCommit)
        XCTAssertFalse(terminal.commitMayHaveHappened)
        XCTAssertEqual(exchanger.callCount, 0)
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
        XCTAssertEqual(try Data(contentsOf: harness.stageURL), harness.proposal)
        await harness.close()
    }

    @MainActor
    func testT5VerifiedRestartPrefixIsAuthenticated() async throws {
        let harness = try await T5Harness()
        defer { harness.remove() }

        _ = try await harness.execute()
        await harness.close()

        XCTAssertEqual(
            try harness.restartClassification(),
            .verifiedNeedsCleanup(prefix: 0))
    }

    @MainActor
    func testT5ExchangesExactTextShapesWithoutByteTransformation() async throws {
        let ordinaryBaseline = Data("before\n".utf8)
        let bom = Data([0xEF, 0xBB, 0xBF])
        let cases: [(String, Data, Data)] = [
            ("empty", ordinaryBaseline, Data()),
            ("bom", bom + Data("before\n".utf8), bom + Data("hello\n".utf8)),
            ("mixed", ordinaryBaseline, Data("a\r\nb\nc\r".utf8)),
            ("no-final-newline", ordinaryBaseline, Data("last line".utf8)),
            ("canonical-equivalent", ordinaryBaseline,
             Data("\u{00e9} e\u{0301}\n".utf8)),
            ("one-mebibyte", ordinaryBaseline,
             Data(repeating: 0x61, count: 1_048_576)),
        ]
        for (label, baseline, proposal) in cases {
            do {
                let harness = try await T5Harness(
                    baseline: baseline, proposal: proposal)
                defer { harness.remove() }

                _ = try await harness.execute()

                XCTAssertEqual(try Data(contentsOf: harness.sourceURL), proposal, label)
                XCTAssertEqual(try Data(contentsOf: harness.stageURL), harness.baseline, label)
                await harness.close()
                XCTAssertEqual(harness.budget.snapshot().reservations, 0, label)
            } catch {
                XCTFail("\(label): \(error)")
                return
            }
        }
    }

    @MainActor
    func testT5RecoveryDescriptorsStayWithinSevenBeyondScopedOwner()
        async throws {
        let recorder = T4IntegerRecorder()
        let budgetBox = T5BudgetBox()
        let harness = try await T5Harness(checkpoint: { _ in
            if let budget = budgetBox.value {
                recorder.record(budget.snapshot().count(.fileDescriptor))
            }
        })
        budgetBox.value = harness.budget
        defer { harness.remove() }

        _ = try await harness.execute()

        // Four descriptors belong to the already-budgeted selected-root and
        // T1 scoped source owner;
        // T5's retained recovery graph and scratch descriptors add at most seven.
        XCTAssertLessThanOrEqual(recorder.maximum, 11)
        await harness.close()
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
        XCTAssertEqual(harness.budget.snapshot().reservations, 0)
    }

    @MainActor
    func testT5FitsGlobalDescriptorCeilingUnderIntegratedPressure() async throws {
        let budget = ProjectResourceBudget()
        let occupied = try budget.reserve([.init(.fileDescriptor, 85)])
        let recorder = T4IntegerRecorder()
        let harness = try await T5Harness(
            budget: budget,
            checkpoint: { _ in
                recorder.record(budget.snapshot().count(.fileDescriptor))
            })
        defer { harness.remove() }

        _ = try await harness.execute()

        XCTAssertLessThanOrEqual(recorder.maximum, 96)
        await harness.close()
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 85)
        occupied.release()
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testT5CallerSuppliedAdmissionCannotExchangeWithoutExecutionCapability() throws {
        let exchanger = T5ScriptedExchanger(.succeed)
        let harness = try T4Harness(proposal: Data("after\n".utf8), exchanger: exchanger)
        defer { harness.remove() }
        let prepared = try harness.armed.prepareStage()
        defer { prepared.close() }
        XCTAssertThrowsError(try harness.baseline.withUnsafeBytes { baseline in
            try harness.proposal.withUnsafeBytes { proposed in
                try prepared.commit(
                    source: harness.sourceObservation, baseline: baseline, proposed: proposed)
            }
        })
        XCTAssertEqual(exchanger.callCount, 0)
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
    }

    @MainActor
    func testT5LatePreAdmissionProofRejectsSameInodeBytesAndRecoveryGraphDrift() async throws {
        for target in ["source", "stage", "baseline.bytes", "proposal.bytes", "source-contract.bin", "anchor.v1.json", "stage-ready.v1.json", "namespace-ready.v1.json", "unknown-app", "unknown-project"] {
            let box = T5URLsBox()
            let exchanger = T5ScriptedExchanger(.succeed)
            let harness = try await T5Harness(exchanger: exchanger, checkpoint: { boundary in
                guard boundary == .commitBeforeAdmission, let urls = box.value else { return }
                let url: URL
                switch target {
                case "source": url = urls.source
                case "stage": url = urls.stage
                case "namespace-ready.v1.json", "unknown-project": url = urls.stage.deletingLastPathComponent().appendingPathComponent(target)
                default: url = urls.verified.deletingLastPathComponent().appendingPathComponent(target)
                }
                if target.hasPrefix("unknown") { try Data("foreign".utf8).write(to: url) }
                else { try appendT5Bytes(Data("drift".utf8), to: url) }
            })
            defer { harness.remove() }
            box.value = .init(source: harness.sourceURL, stage: harness.stageURL, verified: harness.verifiedURL)
            do { _ = try await harness.execute(); XCTFail("Expected late pre-gate refusal: \(target)") } catch {}
            let terminal = await harness.operation.terminalObservation()
            XCTAssertFalse(terminal.commitMayHaveHappened, target)
            XCTAssertEqual(exchanger.callCount, 0, target)
            XCTAssertFalse(FileManager.default.fileExists(atPath: harness.verifiedURL.path), target)
            await harness.close()
        }
    }

    @MainActor
    func testT5FinalProofRejectsEndpointDriftAfterSyncAndBeforeVerified() async throws {
        for boundary in [ProjectFileWriteRecoveryStageBoundary.syncProjectRootAfterExchange, .createVerified] {
            for target in T5PostExchangeTarget.allCases {
                let box = T5URLsBox()
                let harness = try await T5Harness(checkpoint: {
                    guard $0 == boundary, let urls = box.value else { return }
                    try appendT5Bytes(Data("drift".utf8), to: target == .committed ? urls.source : urls.stage)
                })
                defer { harness.remove() }
                box.value = .init(source: harness.sourceURL, stage: harness.stageURL, verified: harness.verifiedURL)
                do { _ = try await harness.execute(); XCTFail("Expected final endpoint refusal") } catch {}
                let terminal = await harness.operation.terminalObservation()
                XCTAssertTrue(terminal.commitMayHaveHappened)
                XCTAssertFalse(FileManager.default.fileExists(atPath: harness.verifiedURL.path))
                await harness.close()
                try harness.assertFreshSessionBlocked()
            }
        }
    }

    @MainActor
    func testT5PostExchangeRenamedTransactionIsNeverVerified() async throws {
        let box = T5URLsBox()
        let harness = try await T5Harness(checkpoint: {
            guard $0 == .commitExchangeReturned, let urls = box.value else { return }
            let original = urls.stage.deletingLastPathComponent()
            let displaced = original.appendingPathExtension("displaced")
            guard Darwin.rename(original.path, displaced.path) == 0 else { throw POSIXError(.EIO) }
            try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
        })
        defer { harness.remove() }
        box.value = .init(source: harness.sourceURL, stage: harness.stageURL, verified: harness.verifiedURL)
        do { _ = try await harness.execute(); XCTFail("Renamed transaction must be uncertain") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.verifiedURL.path))
        await harness.close()
    }

    @MainActor
    func testT5VerifiedRestartWrongTypeAndMissingSourceAreRetainedWithoutThrow() async throws {
        for target in ["source", "stage", "namespace"] {
            for replacement in T5LeafReplacement.allCases {
                let harness = try await T5Harness()
                defer { harness.remove() }
                _ = try await harness.execute()
                await harness.close()
                let url = target == "source" ? harness.sourceURL : target == "stage" ? harness.stageURL : harness.transactionDirectoryURL.appendingPathComponent("namespace-ready.v1.json")
                _ = try replaceT5Leaf(at: url, with: replacement, preserving: Data(contentsOf: url))
                do {
                    let result = try harness.restartClassification()
                    if case .verifiedNeedsCleanup = result { XCTFail("Unexpected cleanup authority: \(target), \(replacement)") }
                } catch { XCTFail("Restart must classify retained: \(target), \(replacement): \(error)") }
            }
        }
    }

    @MainActor
    func testT5InvalidationStopsTheNextPreparationSyscall() async throws {
        for invalidateService in [false, true] {
            for boundary in [ProjectFileWriteRecoveryStageBoundary.createStage, .writeStage, .reproduceStageMode, .createStageReady] {
                let source = ProjectFileWriteLivenessLeaf()
                let service = ProjectFileWriteLivenessLeaf()
                let exchanger = T5ScriptedExchanger(.succeed)
                let harness = try await T5Harness(sourceLiveness: source,
                    serviceLivenessFactory: { service }, exchanger: exchanger,
                    checkpoint: { if $0 == boundary { (invalidateService ? service : source).invalidateAndWait() } })
                defer { harness.remove() }
                do { _ = try await harness.execute(); XCTFail("Invalidated preparation must stop") } catch {}
                let terminal = await harness.operation.terminalObservation()
                XCTAssertFalse(terminal.commitMayHaveHappened)
                XCTAssertEqual(exchanger.callCount, 0)
                let stageReady = harness.verifiedURL.deletingLastPathComponent().appendingPathComponent("stage-ready.v1.json")
                XCTAssertFalse(FileManager.default.fileExists(atPath: stageReady.path))
                if boundary == .createStage { XCTAssertFalse(FileManager.default.fileExists(atPath: harness.stageURL.path)) }
                if boundary == .writeStage { XCTAssertEqual(try Data(contentsOf: harness.stageURL), Data()) }
                await harness.close()
                XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
            }
        }
    }

    @MainActor
    func testT5VerifiedRestartRechecksNamedSourceAndTransactionAfterOpen() async throws {
        for boundary in [ProjectFileWriteRecoveryInspectionBoundary.sourceOpened, .transactionOpened, .beforeVerifiedResult] {
            let harness = try await T5Harness()
            defer { harness.remove() }
            _ = try await harness.execute()
            await harness.close()
            let source = harness.sourceURL
            let transaction = harness.transactionDirectoryURL
            let once = T4Once()
            let classification = try harness.restartClassification(inspectionCheckpoint: {
                guard $0 == boundary, once.claim("swap") else { return }
                if boundary == .transactionOpened {
                    guard Darwin.rename(transaction.path, transaction.appendingPathExtension("foreign").path) == 0 else { throw POSIXError(.EIO) }
                    try FileManager.default.createDirectory(at: transaction, withIntermediateDirectories: false)
                } else {
                    _ = try replaceT5Leaf(at: source, with: .regular, preserving: Data(contentsOf: source))
                }
            })
            if case .verifiedNeedsCleanup = classification { XCTFail("Named/opened substitution must be retained") }
            XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
        }
    }

    @MainActor
    func testT5ActualKernelExchangePermissionFailureRetainsCommitRisk() async throws {
        guard geteuid() != 0 else { throw XCTSkip("Permission-denial fixture requires non-root") }
        let exchanger = T5PermissionDeniedExchanger()
        let harness = try await T5Harness(exchanger: exchanger)
        defer { harness.remove() }
        do { _ = try await harness.execute(); XCTFail("Expected actual rename permission failure") } catch {}
        let terminal = await harness.operation.terminalObservation()
        XCTAssertTrue(terminal.commitMayHaveHappened)
        XCTAssertTrue([EACCES, EPERM].contains(exchanger.observedErrno))
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
        XCTAssertEqual(try Data(contentsOf: harness.stageURL), harness.proposal)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.verifiedURL.path))
        await harness.close()
        XCTAssertEqual(try harness.restartClassification(), .stageReadyPreCommit)
    }

    @MainActor
    func testT5RealAccessorContainsEveryRecoveryAndStageMutation() async throws {
        let coordinator = T5ObservedCoordinator()
        let recorder = T4BoundaryRecorder()
        let harness = try await T5Harness(checkpoint: {
            XCTAssertTrue(coordinator.isInsideAccessor, $0.rawValue)
            recorder.record($0)
        })
        defer { harness.remove() }
        _ = try await harness.execute(coordinatorFactory: T5CoordinatorFactory(coordinator: coordinator))
        XCTAssertEqual(coordinator.calls, 1)
        XCTAssertTrue(recorder.values.contains(.createStage))
        XCTAssertTrue(recorder.values.contains(.commitBeforeAdmission))
        XCTAssertTrue(recorder.values.contains(.verifiedReadback))
        await harness.close()
    }

    @MainActor
    func testT5CoordinatorRefusalCreatesNoRecoveryOrProjectGraph() async throws {
        let coordinator = T5ObservedCoordinator(refuse: true)
        let harness = try await T5Harness()
        defer { harness.remove() }
        do { _ = try await harness.execute(coordinatorFactory: T5CoordinatorFactory(coordinator: coordinator)); XCTFail("Expected coordinator refusal") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.verifiedURL.deletingLastPathComponent().path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.transactionDirectoryURL.path))
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
        await harness.close()
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
    }

    @MainActor
    func testT5LateRootAndRecoveryHierarchySubstitutionAreRetained() async throws {
        for target in ["project", "profile", "app", "active", "lock"] {
            for boundary in [ProjectFileWriteRecoveryStageBoundary.commitBeforeAdmission, .commitExchangeReturned] {
                let box = T5URLsBox()
                let substituted = T4IntegerRecorder()
                let exchanger = T5ScriptedExchanger(.succeed)
                let harness = try await T5Harness(exchanger: exchanger, checkpoint: {
                    guard $0 == boundary, let urls = box.value else { return }
                    let active = urls.verified.deletingLastPathComponent()
                    let url: URL
                    switch target {
                    case "project": url = urls.source.deletingLastPathComponent()
                    case "profile": url = active.deletingLastPathComponent()
                    case "app": url = active.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                    case "lock": url = active.deletingLastPathComponent().appendingPathComponent(".recovery.lock")
                    default: url = active
                    }
                    guard Darwin.rename(url.path, url.appendingPathExtension("displaced").path) == 0 else { throw POSIXError(.EIO) }
                    if target == "lock" { try Data().write(to: url); _ = Darwin.chmod(url.path, 0o600) }
                    else { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false); _ = Darwin.chmod(url.path, 0o700) }
                    substituted.record(1)
                })
                defer { harness.remove() }
                box.value = .init(source: harness.sourceURL, stage: harness.stageURL, verified: harness.verifiedURL)
                do { _ = try await harness.execute(); XCTFail("Expected graph hierarchy refusal: \(target)") } catch {}
                XCTAssertEqual(substituted.maximum, 1, "Expected completed substitution: \(target), \(boundary)")
                let terminal = await harness.operation.terminalObservation()
                XCTAssertEqual(terminal.commitMayHaveHappened, boundary == .commitExchangeReturned, target)
                XCTAssertEqual(exchanger.callCount, boundary == .commitExchangeReturned ? 1 : 0, target)
                XCTAssertFalse(FileManager.default.fileExists(atPath: harness.verifiedURL.path))
                await harness.close()
                XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
            }
        }
    }

    @MainActor
    func testT5PostExchangeAncestorRenameCannotPublishVerified() async throws {
        let box = T5URLsBox()
        let harness = try await T5Harness(relativeDirectories: ["one", "two"], checkpoint: {
            guard $0 == .commitExchangeReturned, let urls = box.value else { return }
            let ancestor = urls.source.deletingLastPathComponent().deletingLastPathComponent()
            guard Darwin.rename(ancestor.path, ancestor.appendingPathExtension("displaced").path) == 0 else { throw POSIXError(.EIO) }
            try FileManager.default.createDirectory(at: ancestor, withIntermediateDirectories: false)
        })
        defer { harness.remove() }
        box.value = .init(source: harness.sourceURL, stage: harness.stageURL, verified: harness.verifiedURL)
        do { _ = try await harness.execute(); XCTFail("Renamed source ancestry must be retained") } catch {}
        let terminal = await harness.operation.terminalObservation()
        XCTAssertTrue(terminal.commitMayHaveHappened)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.verifiedURL.path))
        await harness.close()
    }

    @MainActor
    func testT5OrdinaryProjectRootPermissionsRemainSupportedAndExact() async throws {
        for mode: mode_t in [0o755, 0o775] {
            let harness = try await T5Harness(projectRootMode: mode)
            defer { harness.remove() }
            do {
                let terminal = try await harness.execute()
                XCTAssertTrue(terminal.commitMayHaveHappened)
            } catch {
                XCTFail("Legal project root mode refused: \(String(mode, radix: 8))")
                await harness.close()
                continue
            }
            let verified = try ProjectFileWriteRecoveryRecordCodec.inspectVerified(Data(contentsOf: harness.verifiedURL))
            XCTAssertEqual(verified.project.rootIdentity.permissions, UInt64(mode))
            XCTAssertEqual(try harness.fixture.recoveryIdentity(harness.fixture.projectRoot).permissions, UInt64(mode))
            XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.proposal)
            await harness.close()
            XCTAssertEqual(try harness.restartClassification(), .verifiedNeedsCleanup(prefix: 0))
        }
    }

    @MainActor
    func testT5VerifiedRestartRejectsEndpointACLAndXattrDrift() async throws {
        for endpoint in ["source", "stage"] {
            for mutation in ["added-xattr", "changed-xattr", "added-acl", "changed-acl", "resource-fork"] {
                let harness = try await T5Harness()
                defer { harness.remove() }
                let supportedName = Data("com.openai.fusion.t5-metadata".utf8)
                if mutation == "changed-xattr" {
                    try setT4Xattr(harness.sourceURL, name: supportedName, value: Data("original".utf8))
                }
                if mutation == "changed-acl" { try installT4ACL(harness.sourceURL) }
                _ = try await harness.execute()
                await harness.close()
                XCTAssertEqual(try harness.restartClassification(), .verifiedNeedsCleanup(prefix: 0))
                let url = endpoint == "source" ? harness.sourceURL : harness.stageURL
                if mutation == "added-acl" { try installT4ACL(url) }
                else if mutation == "changed-acl" {
                    try installT4ACL(url, permissions: acl_permset_mask_t(ACL_READ_DATA.rawValue | ACL_WRITE_DATA.rawValue))
                } else {
                    try setT4Xattr(url,
                        name: mutation == "resource-fork" ? Data("com.apple.ResourceFork".utf8) : supportedName,
                        value: Data("changed-metadata".utf8))
                }
                let retained = try harness.restartClassification()
                XCTAssertEqual(retained, .mismatchedRetained, "\(endpoint): \(mutation)")
                XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.proposal)
                XCTAssertEqual(try Data(contentsOf: harness.stageURL), harness.baseline)
                try harness.assertFreshSessionBlocked()
            }
        }
    }

    @MainActor
    func testT5CapturedOrdinaryRootModeMustRemainExactBeforeCommit() async throws {
        let box = T5URLsBox()
        let exchanger = T5ScriptedExchanger(.succeed)
        let harness = try await T5Harness(projectRootMode: 0o755, exchanger: exchanger, checkpoint: {
            guard $0 == .commitBeforeAdmission, let urls = box.value else { return }
            guard Darwin.chmod(urls.source.deletingLastPathComponent().path, 0o775) == 0 else { throw POSIXError(.EIO) }
        })
        defer { harness.remove() }
        box.value = .init(source: harness.sourceURL, stage: harness.stageURL, verified: harness.verifiedURL)
        do { _ = try await harness.execute(); XCTFail("Changed captured root mode must refuse commit") } catch {}
        let terminal = await harness.operation.terminalObservation()
        XCTAssertFalse(terminal.commitMayHaveHappened)
        XCTAssertEqual(exchanger.callCount, 0)
        XCTAssertEqual(try Data(contentsOf: harness.sourceURL), harness.baseline)
        XCTAssertEqual(try harness.fixture.recoveryIdentity(harness.fixture.projectRoot).permissions, 0o775)
        await harness.close()
    }

    @MainActor
    func testT5VerifiedRestartRechecksMetadataAtFinalClassificationBoundary() async throws {
        for endpoint in ["source", "stage"] {
            for acl in [false, true] {
                let harness = try await T5Harness()
                defer { harness.remove() }
                _ = try await harness.execute()
                await harness.close()
                let url = endpoint == "source" ? harness.sourceURL : harness.stageURL
                let reached = T4IntegerRecorder()
                let classification = try harness.restartClassification(inspectionCheckpoint: {
                    guard $0 == .beforeVerifiedResult else { return }
                    if acl { try installT4ACL(url) }
                    else { try setT4Xattr(url, name: Data("com.openai.fusion.final-metadata".utf8), value: Data("drift".utf8)) }
                    reached.record(1)
                })
                XCTAssertEqual(reached.maximum, 1)
                XCTAssertEqual(classification, .mismatchedRetained, "\(endpoint): \(acl)")
            }
        }
    }

    func testT5ProductionExchangeUsesOnlyFrozenFlagsAndHasNoPublicSurface()
        throws {
        var package = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { package.deleteLastPathComponent() }
        let workerSource = try String(contentsOf: package.appendingPathComponent(
            "Sources/FusionMac/Runtime/Projects/ProjectFileWriteCommitWorker.swift"),
            encoding: .utf8)
        let recoverySource = try String(contentsOf: package.appendingPathComponent(
            "Sources/FusionMac/Runtime/Projects/ProjectFileWriteRecoveryStore.swift"),
            encoding: .utf8)
        XCTAssertTrue(workerSource.contains(
            "RENAME_SWAP | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH"))
        XCTAssertEqual(workerSource.components(separatedBy: "renameatx_np").count - 1, 1)
        let publicDeclaration = #"\b(?:public|open)\s+(?:(?:final|nonisolated|static|class|override|mutating)\s+)*(?:class|struct|enum|protocol|extension|func|init|var|let)\b"#
        for sample in ["public final class Example", "public\nstruct Example", "open class Example", "public extension Example"] {
            XCTAssertNotNil(sample.range(of: publicDeclaration, options: .regularExpression))
        }
        for source in [workerSource, recoverySource] {
            let code = source.replacingOccurrences(of: #"(?s)/\*.*?\*/|//[^\n]*|"(?:\\.|[^"\\])*""#, with: "", options: .regularExpression)
            XCTAssertNil(code.range(of: publicDeclaration, options: .regularExpression))
        }
        XCTAssertFalse(workerSource.contains("public class ProjectFileWriteCommitWorker"))
        XCTAssertFalse(workerSource.contains("public struct ProjectFileWriteCommitWorker"))
        XCTAssertFalse(workerSource.contains("init(prepared:"),
            "T5 must not accept a graph prepared before the real coordinator accessor")
        XCTAssertFalse(workerSource.contains("ProjectFileWriteNonmutatingWorking"),
            "The production exchange worker must not travel through a non-mutating seam")
        XCTAssertFalse(recoverySource.contains("swapBack"))
        XCTAssertFalse(recoverySource.contains("cleanupPrepared"))
    }
}

private final class T4BoundaryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = [ProjectFileWriteRecoveryStageBoundary]()
    func record(_ value: ProjectFileWriteRecoveryStageBoundary) {
        lock.lock(); storage.append(value); lock.unlock()
    }
    var values: [ProjectFileWriteRecoveryStageBoundary] {
        lock.lock(); defer { lock.unlock() }; return storage
    }
}

private final class T4Once: @unchecked Sendable {
    private let lock = NSLock()
    private var values = Set<String>()
    func claim(_ value: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return values.insert(value).inserted
    }
}

private final class T4IntegerRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values = [Int]()
    func record(_ value: Int) {
        lock.lock(); values.append(value); lock.unlock()
    }
    var maximum: Int {
        lock.lock(); defer { lock.unlock() }; return values.max() ?? 0
    }
}

private struct T4InjectedFailure: Error {}
private struct T5InjectedFailure: Error {}

private final class T5SynchronousGate: @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let releaseSignal = DispatchSemaphore(value: 0)
    func enterAndWait() {
        entered.signal()
        releaseSignal.wait()
    }
    func waitUntilEntered() -> DispatchTimeoutResult {
        entered.wait(timeout: .now() + 3)
    }
    func release() { releaseSignal.signal() }
}

private struct T5CoordinatorFactory: ProjectFileWriteCoordinatorMaking {
    let coordinator: T5ObservedCoordinator
    func makeCoordinator() -> any ProjectFileWriteCoordinating { coordinator }
}

private final class T5ObservedCoordinator: ProjectFileWriteCoordinating, @unchecked Sendable {
    private let lock = NSLock()
    private var inside = false
    private var count = 0
    private let refuse: Bool
    init(refuse: Bool = false) { self.refuse = refuse }
    var isInsideAccessor: Bool { lock.lock(); defer { lock.unlock() }; return inside }
    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
    func coordinate(writingItemAt selectedURL: URL, accessor: (URL) throws -> Void) throws {
        guard !refuse else { throw T5InjectedFailure() }
        try ProjectFileWriteCoordinator().coordinate(writingItemAt: selectedURL) { url in
            lock.lock(); count += 1; inside = true; lock.unlock()
            defer { lock.lock(); inside = false; lock.unlock() }
            try accessor(url)
        }
    }
}

private final class T5PermissionDeniedExchanger: ProjectFileWriteDescriptorExchanging, @unchecked Sendable {
    private let lock = NSLock()
    private var savedErrno: Int32 = 0
    var observedErrno: Int32 { lock.lock(); defer { lock.unlock() }; return savedErrno }
    func exchange(sourceParent: Int32, sourceLeaf: Data, transactionDirectory: Int32, stageLeaf: Data) throws {
        var metadata = Darwin.stat()
        guard Darwin.fstat(sourceParent, &metadata) == 0 else { throw POSIXError(.EIO) }
        defer { _ = Darwin.fchmod(sourceParent, metadata.st_mode & 0o777) }
        guard Darwin.fchmod(sourceParent, 0o555) == 0 else { throw POSIXError(.EIO) }
        do {
            try ProjectFileWritePOSIXDescriptorExchanger().exchange(sourceParent: sourceParent,
                sourceLeaf: sourceLeaf, transactionDirectory: transactionDirectory, stageLeaf: stageLeaf)
        } catch {
            let actual = errno
            lock.lock(); savedErrno = actual; lock.unlock()
            throw error
        }
    }
}

private final class T5ScriptedExchanger: ProjectFileWriteDescriptorExchanging,
    @unchecked Sendable {
    enum Behavior: Equatable { case succeed, failBefore, swapThenFail, blockAfterSwap }
    private let behavior: Behavior
    private let gate: T5SynchronousGate?
    private let lock = NSLock()
    private var calls = 0

    init(_ behavior: Behavior, gate: T5SynchronousGate? = nil) {
        self.behavior = behavior; self.gate = gate
    }

    var callCount: Int { lock.lock(); defer { lock.unlock() }; return calls }

    func exchange(
        sourceParent: Int32,
        sourceLeaf: Data,
        transactionDirectory: Int32,
        stageLeaf: Data
    ) throws {
        lock.lock(); calls += 1; lock.unlock()
        if behavior == .failBefore { throw T5InjectedFailure() }
        try ProjectFileWritePOSIXDescriptorExchanger().exchange(
            sourceParent: sourceParent,
            sourceLeaf: sourceLeaf,
            transactionDirectory: transactionDirectory,
            stageLeaf: stageLeaf)
        if behavior == .blockAfterSwap { gate?.enterAndWait() }
        if behavior == .swapThenFail { throw T5InjectedFailure() }
    }
}

private final class T4URLBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: URL?
    var value: URL? {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}

private final class T4HarnessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T4Harness?
    var value: T4Harness? {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}

private final class T5BudgetBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: ProjectResourceBudget?
    var value: ProjectResourceBudget? {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}

private final class T5URLsBox: @unchecked Sendable {
    struct Value: Sendable {
        let source: URL
        let stage: URL
        let verified: URL
    }
    private let lock = NSLock()
    private var storage: Value?
    var value: Value? {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}

private final class T5DrainProbeBox: @unchecked Sendable {
    struct Input: @unchecked Sendable {
        let scopes: WriteAccessScopes
        let fixture: RecoveryStoreFixture
        let profileID: UUID
        let budget: ProjectResourceBudget
    }
    enum Value {
        case missing
        case captured(
            scopes: WriteAccessScopes.Counts,
            descriptors: Int,
            freshSessionError: ProjectFileWriteRecoveryStoreError?)
    }
    private let lock = NSLock()
    private var storedInput: Input?
    private var storedValue: Value = .missing
    var input: Input? {
        get { lock.lock(); defer { lock.unlock() }; return storedInput }
        set { lock.lock(); storedInput = newValue; lock.unlock() }
    }
    var value: Value {
        lock.lock(); defer { lock.unlock() }; return storedValue
    }
    func record(_ value: Value) {
        lock.lock(); storedValue = value; lock.unlock()
    }
}

private enum T5Semaphore {
    static func wait(
        _ semaphore: DispatchSemaphore,
        timeout: DispatchTimeInterval = .seconds(3)
    ) -> DispatchTimeoutResult {
        semaphore.wait(timeout: .now() + timeout)
    }
}

private struct T5FixedTransactionIDGenerator:
    ProjectFileWriteTransactionIDGenerating {
    let value: UUID
    func nextTransactionID() -> UUID { value }
}

private enum T5PreExchangeTarget: CaseIterable { case source, stage }
private enum T5PostExchangeTarget: CaseIterable { case committed, displaced }
private enum T5LeafReplacement: CaseIterable {
    case regular
    case symlink
    case nonemptyDirectory
    case missing
}

private enum T5EndpointDrift: CaseIterable {
    case bytes
    case metadata
    case identityRegular
    case symlink
    case nonemptyDirectory
    case missing

    var addsTransactionEntry: Bool {
        switch self {
        case .identityRegular, .symlink, .nonemptyDirectory, .missing:
            true
        case .bytes, .metadata:
            false
        }
    }
}

private func replaceT5Leaf(
    at url: URL,
    with replacement: T5LeafReplacement,
    preserving expected: Data
) throws -> URL {
    guard try Data(contentsOf: url) == expected else {
        throw T5InjectedFailure()
    }
    let backup = url.deletingLastPathComponent().appendingPathComponent(
        url.lastPathComponent + ".externally-displaced")
    guard Darwin.rename(url.path, backup.path) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    switch replacement {
    case .regular:
        try Data("foreign replacement\n".utf8).write(to: url)
    case .symlink:
        guard Darwin.symlink(backup.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    case .nonemptyDirectory:
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false)
        try Data("foreign child\n".utf8).write(
            to: url.appendingPathComponent("child"))
    case .missing:
        break
    }
    return backup
}

private func assertT5Leaf(
    _ url: URL,
    has replacement: T5LeafReplacement,
    label: String,
    file: StaticString = #filePath,
    line: UInt = #line
) throws {
    var metadata = Darwin.stat()
    let result = Darwin.lstat(url.path, &metadata)
    if replacement == .missing {
        XCTAssertEqual(result, -1, label, file: file, line: line)
        XCTAssertEqual(errno, ENOENT, label, file: file, line: line)
        return
    }
    XCTAssertEqual(result, 0, label, file: file, line: line)
    let kind = metadata.st_mode & S_IFMT
    switch replacement {
    case .regular:
        XCTAssertEqual(kind, S_IFREG, label, file: file, line: line)
        XCTAssertEqual(
            try Data(contentsOf: url),
            Data("foreign replacement\n".utf8),
            label,
            file: file,
            line: line)
    case .symlink:
        XCTAssertEqual(kind, S_IFLNK, label, file: file, line: line)
    case .nonemptyDirectory:
        XCTAssertEqual(kind, S_IFDIR, label, file: file, line: line)
        XCTAssertEqual(
            try Data(contentsOf: url.appendingPathComponent("child")),
            Data("foreign child\n".utf8),
            label,
            file: file,
            line: line)
    case .missing:
        break
    }
}

private func driftT5Endpoint(_ url: URL, drift: T5EndpointDrift) throws {
    switch drift {
    case .bytes:
        try appendT5Bytes(Data("drift".utf8), to: url)
    case .metadata:
        guard Darwin.chmod(url.path, 0o600) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    case .identityRegular, .symlink, .nonemptyDirectory, .missing:
        let bytes = try Data(contentsOf: url)
        let replacement: T5LeafReplacement
        switch drift {
        case .identityRegular: replacement = .regular
        case .symlink: replacement = .symlink
        case .nonemptyDirectory: replacement = .nonemptyDirectory
        case .missing: replacement = .missing
        case .bytes, .metadata: throw T5InjectedFailure()
        }
        _ = try replaceT5Leaf(at: url, with: replacement, preserving: bytes)
    }
}

private func appendT5Bytes(_ bytes: Data, to url: URL) throws {
    let descriptor = Darwin.open(
        url.path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    defer { _ = Darwin.close(descriptor) }
    try bytes.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            let count = Darwin.write(
                descriptor,
                raw.baseAddress!.advanced(by: offset),
                raw.count - offset)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            offset += count
        }
    }
}

private func t5Payload(_ bytes: Data)
    -> ProjectFileWriteRecoveryPayloadLinkV1 {
    ProjectFileWriteRecoveryPayloadLinkV1(
        byteCount: UInt64(bytes.count),
        sha256: ProjectFileWriteRecoveryStore.sha256(bytes))
}

private func t5AttemptKey(attemptID: UUID = UUID()) -> EditorWriteAttemptKey {
    EditorWriteAttemptKey(
        attemptID: attemptID,
        preconditionID: UUID(),
        documentID: UUID(),
        revision: 0,
        source: nil,
        ownerGeneration: UUID())
}

private func t5RecordLink(
    _ url: URL,
    leaf: String,
    fixture: RecoveryStoreFixture
) throws -> ProjectFileWriteRecoveryRecordLinkV1 {
    let bytes = try Data(contentsOf: url)
    return ProjectFileWriteRecoveryRecordLinkV1(
        identity: try fixture.recoveryIdentity(url),
        leaf: leaf,
        sha256: ProjectFileWriteRecoveryStore.sha256(bytes))
}

private func t5Copy(
    _ url: URL,
    leaf: String,
    fixture: RecoveryStoreFixture
) throws -> ProjectFileWriteRecoveryCopyV1 {
    let bytes = try Data(contentsOf: url)
    return ProjectFileWriteRecoveryCopyV1(
        identity: try fixture.recoveryIdentity(url),
        leaf: leaf,
        payload: t5Payload(bytes))
}

private final class T4ResultBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Result<Value, Error>?
    func set(_ value: Result<Value, Error>) {
        lock.lock(); storage = value; lock.unlock()
    }
    func get() throws -> Result<Value, Error> {
        lock.lock(); defer { lock.unlock() }
        return try XCTUnwrap(storage)
    }
}

private final class T4HeldCoordinator: ProjectFileWriteCoordinating,
    @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)

    func coordinate(
        writingItemAt selectedURL: URL,
        accessor: (_ coordinatedURL: URL) throws -> Void
    ) throws {
        entered.signal()
        guard released.wait(timeout: .now() + 3) == .success else {
            throw T4InjectedFailure()
        }
        try accessor(selectedURL)
    }

    func waitUntilEntered() -> DispatchTimeoutResult {
        entered.wait(timeout: .now() + 3)
    }
    func release() { released.signal() }
}

private final class T4ScriptedByteWriter: ProjectFileWriteStageByteWriting,
    @unchecked Sendable {
    enum Action {
        case eintr
        case maximum(Int)
        case noSpace
    }

    private let lock = NSLock()
    private var actions: [Action]
    private var calls = 0

    init(actions: [Action]) { self.actions = actions }

    func write(_ descriptor: Int32, bytes: UnsafeRawBufferPointer) throws -> Int {
        lock.lock()
        calls += 1
        let action = actions.isEmpty ? nil : actions.removeFirst()
        lock.unlock()
        switch action {
        case .eintr:
            throw POSIXError(.EINTR)
        case .noSpace:
            throw POSIXError(.ENOSPC)
        case .maximum(let maximum):
            return Darwin.write(
                descriptor, bytes.baseAddress, min(bytes.count, maximum))
        case nil:
            return Darwin.write(descriptor, bytes.baseAddress, bytes.count)
        }
    }

    var callCount: Int {
        lock.lock(); defer { lock.unlock() }; return calls
    }
}

private final class T4Harness: @unchecked Sendable {
    let fixture: RecoveryStoreFixture
    let profileID: UUID
    let baseline: Data
    let proposal: Data
    let sourceURL: URL
    let sourceObservation: ProjectFileWriteSourceObservation
    let attempt: RecoveryAttemptFixture
    let budget: ProjectResourceBudget
    let session: ProjectFileWriteRecoverySession
    let grant: ProjectFileWriteRecoveryProjectGrant
    let armed: ProjectFileWriteRecoveryArmedAttempt
    private let scoping: RecoveryTestScoping
    private let lock = NSLock()
    private var ownershipClosed = false
    private var removed = false

    var stageURL: URL {
        attempt.transactionDirectory.appendingPathComponent(
            ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf)
    }

    var stageReadyURL: URL {
        fixture.profile(profileID).appendingPathComponent("active")
            .appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf)
    }

    var scopingCounts: [Int] { scoping.counts }

    init(
        proposal: Data,
        baseline: Data = Data("before\n".utf8),
        mode: mode_t = 0o644,
        group: gid_t? = nil,
        xattrs: [Data: Data] = [:],
        persistedProvenance: Data? = nil,
        installACL: Bool = false,
        relativeDirectories: [String] = [],
        fixture suppliedFixture: RecoveryStoreFixture? = nil,
        profileID: UUID = UUID(),
        attemptID: UUID = UUID(),
        executionAttemptKey: EditorWriteAttemptKey? = nil,
        writeSource: Bool = true,
        byteWriter: any ProjectFileWriteStageByteWriting =
            ProjectFileWritePOSIXStageByteWriter(),
        exchanger: any ProjectFileWriteDescriptorExchanging =
            ProjectFileWritePOSIXDescriptorExchanger(),
        checkpoint: @escaping @Sendable
            (ProjectFileWriteRecoveryStageBoundary) throws -> Void = { _ in },
        budget: ProjectResourceBudget = ProjectResourceBudget()
    ) throws {
        let fixture = try suppliedFixture ?? RecoveryStoreFixture()
        self.fixture = fixture
        self.profileID = profileID
        self.baseline = baseline; self.proposal = proposal
        var parentURL = fixture.projectRoot
        for directory in relativeDirectories {
            parentURL.appendPathComponent(directory, isDirectory: true)
            try FileManager.default.createDirectory(
                at: parentURL, withIntermediateDirectories: false)
        }
        let sourceURL = parentURL.appendingPathComponent("source.txt")
        self.sourceURL = sourceURL
        if writeSource {
            try baseline.write(to: sourceURL)
        } else {
            guard try Data(contentsOf: sourceURL) == baseline else {
                fixture.remove(); throw POSIXError(.EIO)
            }
        }
        guard Darwin.chmod(sourceURL.path, mode) == 0 else {
            fixture.remove(); throw POSIXError(.EIO)
        }
        if let group,
           Darwin.chown(sourceURL.path, uid_t.max, group) != 0 {
            fixture.remove()
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        for (name, value) in xattrs {
            let result = try Self.withName(name) { pointer in
                value.withUnsafeBytes {
                    Darwin.setxattr(
                        sourceURL.path, pointer,
                        $0.baseAddress, $0.count, 0, 0)
                }
            }
            guard result == 0 else {
                fixture.remove(); throw POSIXError(.EIO)
            }
        }
        if installACL {
            do { try installT4ACL(sourceURL) }
            catch { fixture.remove(); throw error }
        }
        let rootIdentity = try fixture.recoveryIdentity(fixture.projectRoot)
        let sourceIdentity = try fixture.recoveryIdentity(sourceURL)
        let parentIdentity = try fixture.recoveryIdentity(parentURL)
        let descriptor = Darwin.open(
            sourceURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            fixture.remove(); throw POSIXError(.EIO)
        }
        let status = try ProjectFileWriteObservationPOSIXFileSystem().status(descriptor)
        let observation = try baseline.withUnsafeBytes {
            try ProjectFileWriteSourceObserver().observe(
                descriptor: descriptor, expectedIdentity: status.identity,
                baseline: $0)
        }
        _ = Darwin.close(descriptor)
        sourceObservation = observation
        let path = try ProjectRelativePath(components:
            relativeDirectories.map {
                try ProjectRawName(bytes: Data($0.utf8))
            } + [ProjectRawName(bytes: Data("source.txt".utf8))])
        var sourceContract = try ProjectFileWriteSourceContractCodec.encode(
            path: path, observation: observation)
        if let persistedProvenance {
            // Model an old recovery record without setting any OS provenance.
            let decoded = try ProjectFileWriteSourceContractCodec.decode(sourceContract)
            let metadata = decoded.metadata
            let historicalXattrs = (metadata.xattrs + [ProjectFileWriteSourceContractXattr(
                name: NativeAgentFileMetadata.systemProvenanceAttribute,
                value: persistedProvenance)]).sorted {
                    $0.name.lexicographicallyPrecedes($1.name)
                }
            sourceContract = try ProjectFileWriteSourceContractCodec.encode(
                ProjectFileWriteSourceContract(path: decoded.path,
                    metadata: ProjectFileWriteSourceContractMetadata(
                        mode: metadata.mode, owner: metadata.owner, group: metadata.group,
                        flags: metadata.flags, acl: metadata.acl, xattrs: historicalXattrs)))
        }
        let transactionID = UUID()
        let input = ProjectFileWriteRecoveryAttemptInput(
            attemptKey: executionAttemptKey ?? t5AttemptKey(attemptID: attemptID),
            transactionID: transactionID,
            projectRootIdentity: rootIdentity,
            sourceIdentity: sourceIdentity,
            sourceParentIdentity: parentIdentity,
            baseline: baseline,
            proposal: proposal,
            sourceContract: sourceContract)
        let leaf = try ProjectFileWriteRecoveryRecordCodec.transactionDirectoryLeaf(
            transactionID: transactionID.uuidString.lowercased())
        attempt = RecoveryAttemptFixture(
            input: input,
            transactionDirectory: fixture.projectRoot.appendingPathComponent(
                leaf, isDirectory: true))
        self.budget = budget
        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot,
            budget: budget,
            stageByteWriter: byteWriter,
            exchanger: exchanger,
            stageCheckpoint: checkpoint)
        session = try store.beginSession(profileID: profileID)
        let scoping = RecoveryTestScoping()
        self.scoping = scoping
        let request = try session.projectSelectionRequest(
            expectedRootIdentity: rootIdentity, scoping: scoping)
        grant = try request.selectedProjectFolder(fixture.projectRoot)
        armed = try session.arm(input, using: grant)
    }

    func closeOwnership() {
        lock.lock()
        guard !ownershipClosed else { lock.unlock(); return }
        ownershipClosed = true
        lock.unlock()
        armed.close(); grant.close(); session.close()
    }

    func remove() {
        lock.lock()
        guard !removed else { lock.unlock(); return }
        removed = true
        lock.unlock()
        closeOwnership()
        fixture.remove()
    }

    deinit { remove() }

    private static func withName<T>(
        _ name: Data,
        _ body: (UnsafePointer<CChar>) throws -> T
    ) throws -> T {
        let bytes = name.map { CChar(bitPattern: $0) } + [0]
        return try bytes.withUnsafeBufferPointer { try body($0.baseAddress!) }
    }
}

private final class T6BoundaryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [ProjectFileWriteFinalizationBoundary] = []
    func record(_ boundary: ProjectFileWriteFinalizationBoundary) {
        lock.lock(); stored.append(boundary); lock.unlock()
    }
    var values: [ProjectFileWriteFinalizationBoundary] {
        lock.lock(); defer { lock.unlock() }; return stored
    }
}

private final class T6OperationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ProjectFileWriteOperation?
    var value: ProjectFileWriteOperation? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// Shared native test fixture. A receipt requires the real writer, filesystem
/// exchange, complete cleanup and terminal drain; no receipt constructor exists.
@MainActor
final class T5Harness {
    let fixture: RecoveryStoreFixture
    let profileID: LocalProfileID
    let baseline: Data
    let proposal: Data
    let budget: ProjectResourceBudget
    let service: ProjectAccessService
    let buffer: EditorBufferStore
    let broker: ProjectFileWriteConsentBroker
    let windowID = UUID()
    let operation: ProjectFileWriteOperation
    let store: ProjectFileWriteRecoveryStore
    let transactionID = UUID()
    private let bookmarks: WriteAccessBookmarks
    let scopes: WriteAccessScopes
    private var removed = false
    private let retainingVerifiedFixture: Bool

    let sourceURL: URL
    var transactionDirectoryURL: URL {
        let leaf = try! ProjectFileWriteRecoveryRecordCodec
            .transactionDirectoryLeaf(
                transactionID: transactionID.uuidString.lowercased())
        return fixture.projectRoot.appendingPathComponent(leaf, isDirectory: true)
    }
    var stageURL: URL {
        transactionDirectoryURL.appendingPathComponent(
            ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf)
    }
    var verifiedURL: URL {
        fixture.profile(profileID.rawValue).appendingPathComponent("active")
            .appendingPathComponent(ProjectFileWriteRecoveryRecordCodec.verifiedLeaf)
    }

    init(
        retainingVerifiedFixture: Bool = true,
        existingFixtureRoot: URL? = nil,
        suppliedProfileID: LocalProfileID? = nil,
        bufferFactory: (@MainActor (EditorSourceBinding, Data, ProjectSelectionContext, ProjectResourceBudget) async throws -> EditorBufferStore)? = nil,
        baseline: Data = Data("before\n".utf8),
        proposal: Data = Data("after\n".utf8),
        proposedTextOverride: String? = nil,
        relativeDirectories: [String] = [],
        projectRootMode: mode_t = 0o700,
        budget suppliedBudget: ProjectResourceBudget = ProjectResourceBudget(),
        sourceLiveness: ProjectFileWriteLivenessLeaf? = nil,
        serviceLivenessFactory: @escaping @Sendable () -> ProjectFileWriteLivenessLeaf = {
            ProjectFileWriteLivenessLeaf()
        },
        exchanger: any ProjectFileWriteDescriptorExchanging =
            ProjectFileWritePOSIXDescriptorExchanger(),
        recoveryCheckpoint: @escaping @Sendable (ProjectFileWriteRecoveryStoreBoundary) throws -> Void = { _ in },
        finalizationCheckpoint: @escaping @Sendable (ProjectFileWriteFinalizationBoundary) throws -> Void = { _ in },
        checkpoint: @escaping @Sendable
            (ProjectFileWriteRecoveryStageBoundary) throws -> Void = { _ in },
        terminalCapturedCheckpoint:
            @escaping @Sendable () async -> Void = {}
    ) async throws {
        self.retainingVerifiedFixture = retainingVerifiedFixture
        let fixture = try existingFixtureRoot.map { try RecoveryStoreFixture(existingRoot: $0) } ?? RecoveryStoreFixture()
        self.fixture = fixture
        if existingFixtureRoot == nil {
            guard Darwin.chmod(fixture.projectRoot.path, projectRootMode) == 0 else { throw POSIXError(.EIO) }
        }
        self.baseline = baseline; self.proposal = proposal
        if existingFixtureRoot != nil && !relativeDirectories.isEmpty { throw POSIXError(.EINVAL) }
        var parent = fixture.projectRoot
        for component in relativeDirectories {
            parent.appendPathComponent(component, isDirectory: true)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        }
        let sourceURL = parent.appendingPathComponent("source.txt")
        self.sourceURL = sourceURL
        if existingFixtureRoot == nil {
            try baseline.write(to: sourceURL)
            guard Darwin.chmod(sourceURL.path, 0o644) == 0 else {
                fixture.remove()
                throw POSIXError(.EIO)
            }
        } else {
            guard relativeDirectories.isEmpty, try Data(contentsOf: sourceURL) == baseline else {
                throw POSIXError(.EINVAL)
            }
        }
        let budget = suppliedBudget
        self.budget = budget
        let profileID = suppliedProfileID ?? LocalProfileID()
        self.profileID = profileID
        let bookmarks = WriteAccessBookmarks()
        let scopes = WriteAccessScopes()
        self.bookmarks = bookmarks; self.scopes = scopes
        let storage = ProjectGrantStorage(
            rootURL: fixture.root.appendingPathComponent(existingFixtureRoot == nil
                ? "t1-metadata" : "t1-metadata-" + profileID.rawValue.uuidString.lowercased()),
            budget: budget)
        let service = ProjectAccessService(
            storage: storage,
            bookmarks: bookmarks,
            opener: T5RootOpener(),
            budget: budget,
            writeSecurityScoping: scopes,
            fileWriteLivenessFactory: serviceLivenessFactory,
            profileID: profileID)
        self.service = service
        let selection = try await service.prepareSelection(
            pickerURL: fixture.projectRoot,
            windowID: windowID,
            requestID: UUID())
        let published = try await service.publishSelection(selection)
        try await service.acknowledgeSelection(published)

        var metadata = Darwin.stat()
        guard Darwin.lstat(sourceURL.path, &metadata) == 0 else {
            if existingFixtureRoot == nil { fixture.remove() }
            throw POSIXError(.EIO)
        }
        let path = try ProjectRelativePath(components: (relativeDirectories + ["source.txt"]).map {
            try ProjectRawName(bytes: Data($0.utf8))
        })
        let source = try EditorSourceBinding(
            profileID: published.profileID,
            windowID: windowID,
            paneID: UUID(),
            grantID: published.grantID,
            grantRevision: published.grantRevision,
            authorityEpoch: UUID(),
            rootIdentity: published.rootIdentity,
            relativePath: path,
            fileIdentity: ProjectDescriptorIdentity(metadata: metadata).fileIdentity)
        var document = EditorDocument(
            source: source,
            baseline: try EditorTextCodec.decode(baseline))
        guard let proposedText = proposedTextOverride ?? String(data: proposal, encoding: .utf8) else {
            if existingFixtureRoot == nil { fixture.remove() }
            throw POSIXError(.EINVAL)
        }
        try document.replaceText(proposedText)
        let buffer: EditorBufferStore
        if let bufferFactory {
            buffer = try await bufferFactory(source, baseline, published, budget)
            try buffer.session.replaceText(proposedText)
        } else {
            buffer = EditorBufferStore(document: document, displayName: "source.txt",
                fileWriteSourceLiveness: sourceLiveness)
        }
        let broker = ProjectFileWriteConsentBroker(budget: budget)
        self.buffer = buffer; self.broker = broker
        let ticket = try XCTUnwrap(buffer.makeFileWriteConsentOwnerTicket(
            selection: published,
            paneID: source.paneID,
            bufferID: buffer.id,
            documentID: buffer.document.id,
            sourceGeneration: buffer.sourceGeneration))
        let consent = try broker.request(ticket: ticket)
        let authorization = try broker.confirmConsent(id: consent.id)
        store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot,
            budget: budget,
            exchanger: exchanger,
            transactionIDGenerator: T5FixedTransactionIDGenerator(
                value: transactionID),
            finalizationCheckpoint: { boundary in
                try finalizationCheckpoint(boundary)
                // T5 fixtures intentionally interrupt only after full Verified
                // readback. Production cleanup has no disabling switch.
                if retainingVerifiedFixture, boundary == .beforePendingPublication {
                    throw ProjectFileWritePostCommitFailure.verifiedRecoveryRetained
                }
            },
            stageCheckpoint: checkpoint,
            checkpoint: recoveryCheckpoint)

        let request = try await service.beginFileWriteSelection(
            authorization: authorization)
        let callback = try request.selectedProjectFolder(fixture.projectRoot)
        let lease = try await service.fileWriteLease(selection: callback)
        operation = try await lease.claimOperation(
            expecting: lease.key,
            terminalCapturedCheckpoint: terminalCapturedCheckpoint)
    }

    func execute(coordinatorFactory: any ProjectFileWriteCoordinatorMaking = ProjectFileWriteCoordinatorFactory()) async throws -> ProjectFileWriteOperation.TerminalObservation {
        do {
            return try await ProjectFileWriter(
                coordinatorFactory: coordinatorFactory,
                worker: ProjectFileWriteCommitWorker(store: store)).execute(operation)
        } catch ProjectFileWritePostCommitFailure.verifiedRecoveryRetained {
            guard retainingVerifiedFixture else { throw ProjectFileWritePostCommitFailure.verifiedRecoveryRetained }
            return await operation.terminalObservation()
        }
    }

    func close() async {
        try? await service.closeWindow(windowID)
    }

    func restartClassification(
        inspectionCheckpoint: @escaping @Sendable (ProjectFileWriteRecoveryInspectionBoundary) throws -> Void = { _ in }
    ) throws
        -> ProjectFileWriteRecoveryProjectClassification {
        let restartBudget = ProjectResourceBudget()
        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: restartBudget,
            inspectionCheckpoint: inspectionCheckpoint)
        let startup = try store.classifyStartup(profileID: profileID.rawValue)
        guard case .projectReauthorizationRequired(let candidate) = startup else {
            throw T5InjectedFailure()
        }
        let scoping = RecoveryTestScoping()
        let request = try store.projectSelectionRequest(
            for: candidate, scoping: scoping)
        let grant = try request.selectedProjectFolder(fixture.projectRoot)
        let classification = try store.classifyProject(
            candidate: candidate, using: grant)
        grant.close()
        guard restartBudget.snapshot().count(.fileDescriptor) == 0 else {
            throw T5InjectedFailure()
        }
        return classification
    }

    func assertFreshSessionBlocked(
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let restartBudget = ProjectResourceBudget()
        let store = ProjectFileWriteRecoveryStore(
            appRoot: fixture.appRoot, budget: restartBudget)
        do {
            let unexpected = try store.beginSession(profileID: profileID.rawValue)
            unexpected.close()
            XCTFail("Expected retained recovery slot", file: file, line: line)
        } catch {
            XCTAssertEqual(
                error as? ProjectFileWriteRecoveryStoreError,
                .retained,
                file: file,
                line: line)
        }
        XCTAssertEqual(
            restartBudget.snapshot().count(.fileDescriptor), 0,
            file: file,
            line: line)
    }

    func remove() {
        guard !removed else { return }
        removed = true
        fixture.remove()
    }
}

private struct T5RootOpener: ProjectSelectedRootOpening {
    func open(_ pickerURL: URL, budget: ProjectResourceBudget) throws
        -> ProjectOpenedRoot {
        let reservation = try budget.reserve([.init(.fileDescriptor)])
        let descriptor = Darwin.open(
            pickerURL.path,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            reservation.release()
            throw ProjectError.permissionLost
        }
        do {
            return try ProjectOpenedRoot(
                descriptor: descriptor, reservation: reservation)
        } catch {
            Darwin.close(descriptor); reservation.release(); throw error
        }
    }
}

private func observeT4File(
    _ url: URL,
    expectedBytes: Data
) throws -> ProjectFileWriteSourceObservation {
    let descriptor = Darwin.open(
        url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw POSIXError(.EIO) }
    defer { _ = Darwin.close(descriptor) }
    let status = try ProjectFileWriteObservationPOSIXFileSystem().status(descriptor)
    return try expectedBytes.withUnsafeBytes {
        try ProjectFileWriteSourceObserver().observe(
            descriptor: descriptor,
            expectedIdentity: status.identity,
            baseline: $0)
    }
}

private func setT4Xattr(_ url: URL, name: Data, value: Data) throws {
    let terminated = name.map { CChar(bitPattern: $0) } + [0]
    let result = terminated.withUnsafeBufferPointer { pointer in
        value.withUnsafeBytes {
            Darwin.setxattr(
                url.path, pointer.baseAddress!, $0.baseAddress, $0.count, 0, 0)
        }
    }
    guard result == 0 else { throw POSIXError(.EIO) }
}

private func installT4ACL(_ url: URL,
    permissions: acl_permset_mask_t = acl_permset_mask_t(ACL_READ_DATA.rawValue)) throws {
    let descriptor = Darwin.open(
        url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw POSIXError(.EIO) }
    defer { _ = Darwin.close(descriptor) }
    guard let initial = Darwin.acl_init(1) else { throw POSIXError(.ENOMEM) }
    var acl: acl_t? = initial
    defer {
        if let acl { Darwin.acl_free(UnsafeMutableRawPointer(acl)) }
    }
    var entry: acl_entry_t?
    guard Darwin.acl_create_entry(&acl, &entry) == 0, let entry,
          Darwin.acl_set_tag_type(entry, ACL_EXTENDED_ALLOW) == 0 else {
        throw POSIXError(.EIO)
    }
    var principal = UUID().uuid
    let principalResult = withUnsafeMutableBytes(of: &principal) { raw -> Int32 in
        guard let pointer = raw.bindMemory(to: UInt8.self).baseAddress else {
            return EINVAL
        }
        return t4UIDToUUID(Darwin.geteuid(), pointer)
    }
    guard principalResult == 0 else {
        if principalResult == ENOENT || principalResult == ESRCH {
            throw XCTSkip("Current-user ACL principal is unavailable")
        }
        throw POSIXError(POSIXErrorCode(rawValue: principalResult) ?? .EIO)
    }
    guard withUnsafeBytes(of: &principal, {
              Darwin.acl_set_qualifier(entry, $0.baseAddress)
          }) == 0,
          Darwin.acl_set_permset_mask_np(
              entry, permissions) == 0,
          let acl, Darwin.acl_valid(acl) == 0 else {
        throw POSIXError(.EIO)
    }
    guard Darwin.acl_set_fd_np(descriptor, acl, ACL_TYPE_EXTENDED) == 0 else {
        if errno == ENOTSUP || errno == EOPNOTSUPP {
            throw XCTSkip(
                "Disposable APFS fixture does not support extended ACLs")
        }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

private func t4CurrentGroups() throws -> [gid_t] {
    let count = Darwin.getgroups(0, nil)
    guard count >= 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    var groups = [gid_t](repeating: 0, count: Int(count))
    if count > 0 {
        guard Darwin.getgroups(count, &groups) == count else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
    if !groups.contains(Darwin.getegid()) { groups.append(Darwin.getegid()) }
    return groups
}

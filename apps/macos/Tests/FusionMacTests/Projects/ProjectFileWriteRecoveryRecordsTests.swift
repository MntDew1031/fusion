import Darwin
import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class ProjectFileWriteRecoveryRecordsTests: XCTestCase {
    func testMinimumSourceContractRoundTripsWithFrozenMagicAndCanonicalLength() throws {
        let path = try ProjectRelativePath(components: [ProjectRawName(bytes: Data([0x80]))])
        let observation = ProjectFileWriteSourceObservation(
            identity: try syntheticDescriptor(kind: mode_t(S_IFREG), inode: 11),
            byteCount: 0,
            metadata: ProjectFileWriteSourceMetadata(
                mode: 0o644, owner: 501, group: 20, flags: 0,
                acl: .absent, xattrs: [:]))

        let bytes = try ProjectFileWriteSourceContractCodec.encode(
            path: path, observation: observation)

        XCTAssertEqual(bytes.prefix(8), Data("FUSSC001".utf8))
        XCTAssertEqual(bytes.count, 86)
        let decoded = try ProjectFileWriteSourceContractCodec.decode(bytes)
        XCTAssertEqual(decoded.path, path)
        XCTAssertEqual(decoded.metadata.mode, 0o644)
        XCTAssertEqual(decoded.metadata.acl, .absent)
        XCTAssertEqual(decoded.metadata.xattrs, [])
        XCTAssertEqual(try ProjectFileWriteSourceContractCodec.encode(decoded), bytes)
    }

    func testHistoricalProvenanceContractRetainsWireBytesButNotOperationalValue() throws {
        let path = try ProjectRelativePath(components: [ProjectRawName(bytes: Data("a".utf8))])
        let provenance = ProjectFileWriteSourceContractXattr(
            name: NativeAgentFileMetadata.systemProvenanceAttribute,
            value: Data("historical-system-value".utf8))
        let retained = ProjectFileWriteSourceContractXattr(
            name: Data("com.fusion.accepted".utf8), value: Data("retained".utf8))
        let contract = ProjectFileWriteSourceContract(
            path: path,
            metadata: ProjectFileWriteSourceContractMetadata(
                mode: 0o644, owner: 501, group: 20, flags: 0,
                acl: .absent, xattrs: [provenance, retained]))
        let bytes = try ProjectFileWriteSourceContractCodec.encode(contract)
        let decoded = try ProjectFileWriteSourceContractCodec.decode(bytes)

        XCTAssertEqual(decoded, contract)
        XCTAssertEqual(decoded.metadata.reproducibleXattrs, [retained])
        XCTAssertEqual(try ProjectFileWriteSourceContractCodec.encode(decoded), bytes)
        var corrupt = bytes
        corrupt[corrupt.count - 1] ^= 1
        XCTAssertThrowsError(try ProjectFileWriteSourceContractCodec.decode(corrupt)) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .checksumMismatch)
        }
    }

    func testMaximumSourceContractShapeIsExactBoundedAndRawByteCanonical() throws {
        let components = try (0..<64).map { _ in
            var bytes = Data([0x80, 0x81])
            bytes.append(Data(repeating: UInt8(ascii: "p"), count: 254))
            return try ProjectRawName(bytes: bytes)
        }
        let path = try ProjectRelativePath(components: components)
        XCTAssertEqual(path.rawByteCount, 16_384)
        let entries = (0..<128).map { index in
            ProjectFileWriteACLEntry(
                tag: index.isMultiple(of: 2)
                    ? UInt32(ACL_EXTENDED_ALLOW.rawValue)
                    : UInt32(ACL_EXTENDED_DENY.rawValue),
                qualifier: Data(repeating: UInt8(index), count: 16),
                permissions: UInt64(ACL_READ_DATA.rawValue),
                flags: 0)
        }
        let xattrs = Dictionary(uniqueKeysWithValues: (0..<64).map { index in
            var name = Data([UInt8(index + 1)])
            name.append(Data(repeating: UInt8(ascii: "x"), count: 126))
            return (name, Data(repeating: UInt8(index), count: 4_096))
        })
        let observation = ProjectFileWriteSourceObservation(
            identity: try syntheticDescriptor(kind: mode_t(S_IFREG), inode: 12),
            byteCount: 1_048_576,
            metadata: ProjectFileWriteSourceMetadata(
                mode: 0o755, owner: .max, group: .max, flags: 0,
                acl: .present(external: Data([1]), entries: entries, globalFlags: 0),
                xattrs: xattrs))

        let bytes = try ProjectFileWriteSourceContractCodec.encode(
            path: path, observation: observation)

        XCTAssertEqual(bytes.count, 291_603)
        XCTAssertEqual(ProjectFileWriteSourceContractCodec.exactMaximumShapeByteCount, 291_603)
        XCTAssertEqual(ProjectFileWriteSourceContractCodec.exactMaximumShapeHeadroom, 101_613)
        XCTAssertLessThanOrEqual(bytes.count,
            ProjectFileWriteSourceContractCodec.maximumEncodedByteCount)
        let decoded = try ProjectFileWriteSourceContractCodec.decode(bytes)
        XCTAssertEqual(decoded.path, path)
        XCTAssertEqual(decoded.metadata.xattrs.count, 64)
        XCTAssertEqual(try ProjectFileWriteSourceContractCodec.encode(decoded), bytes)
    }

    func testSourceContractRejectsCapAndSemanticCeilingsBeforeEncoding() throws {
        XCTAssertThrowsError(try ProjectFileWriteSourceContractCodec.decode(
            Data(count: ProjectFileWriteSourceContractCodec.maximumEncodedByteCount + 1))) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .oversized)
        }
        let path = try ProjectRelativePath(components: [ProjectRawName(bytes: Data("a".utf8))])
        let invalid = ProjectFileWriteSourceContract(
            path: path,
            metadata: ProjectFileWriteSourceContractMetadata(
                mode: 0o4644, owner: 1, group: 1, flags: 0,
                acl: .absent, xattrs: []))
        XCTAssertThrowsError(try ProjectFileWriteSourceContractCodec.encode(invalid)) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .invalidSemantic)
        }
        let highTypeBitMode = ProjectFileWriteSourceContract(
            path: path,
            metadata: ProjectFileWriteSourceContractMetadata(
                mode: 0o10_644, owner: 1, group: 1, flags: 0,
                acl: .absent, xattrs: []))
        XCTAssertThrowsError(try ProjectFileWriteSourceContractCodec.encode(highTypeBitMode)) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .invalidSemantic)
        }

        let highTypeBitWire = recalculateChecksum(try minimumContractBytes()) { bytes in
            bytes.replaceSubrange(23..<25, with: [0x11, 0xa4])
        }
        XCTAssertThrowsError(try ProjectFileWriteSourceContractCodec.decode(highTypeBitWire)) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .invalidSemantic)
        }
        let tooManyXattrs = ProjectFileWriteSourceContract(
            path: path,
            metadata: ProjectFileWriteSourceContractMetadata(
                mode: 0o644, owner: 1, group: 1, flags: 0,
                acl: .absent,
                xattrs: (0..<65).map {
                    ProjectFileWriteSourceContractXattr(
                        name: Data([UInt8($0 + 1)]), value: Data())
                }))
        XCTAssertThrowsError(try ProjectFileWriteSourceContractCodec.encode(tooManyXattrs)) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .invalidSemantic)
        }
    }

    func testSourceContractRejectsDeclaredLengthsCountsAndMalformedComponents() throws {
        let canonical = try minimumContractBytes()
        let mutations: [(Int, [UInt8], ProjectFileWriteRecoveryRecordError)] = [
            (10, [0, 0], .invalidSemantic),
            (12, [0, 0, 0, 2], .invalidSemantic),
            (16, [0, 0], .invalidSemantic),
            (19, [0, 0, 0, 13], .invalidWire),
            (37, [0, 0, 0, 6], .invalidWire),
            (41, [2], .invalidSemantic),
            (48, [0, 0, 0, 1], .invalidWire),
            (52, [0, 65], .invalidSemantic),
        ]
        for (offset, replacement, expected) in mutations {
            let changed = recalculateChecksum(canonical) { bytes in
                bytes.replaceSubrange(offset..<(offset + replacement.count), with: replacement)
            }
            XCTAssertThrowsError(try ProjectFileWriteSourceContractCodec.decode(changed),
                "offset \(offset)") {
                XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, expected,
                    "offset \(offset)")
            }
        }
    }

    func testSourceContractRejectsTruncationTrailingBytesAndDigestMismatch() throws {
        let canonical = try minimumContractBytes()
        var badDigest = canonical
        badDigest[badDigest.count - 1] ^= 0xff
        XCTAssertThrowsError(try ProjectFileWriteSourceContractCodec.decode(badDigest)) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .checksumMismatch)
        }

        let truncated = recalculateChecksum(canonical) { $0.remove(at: 36) }
        XCTAssertThrowsError(try ProjectFileWriteSourceContractCodec.decode(truncated)) {
            XCTAssertTrue([
                ProjectFileWriteRecoveryRecordError.truncated,
                .invalidWire,
            ].contains($0 as? ProjectFileWriteRecoveryRecordError))
        }

        let trailing = recalculateChecksum(canonical) { $0.append(0) }
        XCTAssertThrowsError(try ProjectFileWriteSourceContractCodec.decode(trailing)) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .invalidWire)
        }
    }

    func testSourceContractSortsRawXattrsAndRejectsDuplicateOrUnsortedModels() throws {
        let path = try ProjectRelativePath(components: [ProjectRawName(bytes: Data("a".utf8))])
        let sorted = [
            ProjectFileWriteSourceContractXattr(name: Data([0x80]), value: Data([2])),
            ProjectFileWriteSourceContractXattr(name: Data([0xff]), value: Data([1])),
        ]
        let metadata = ProjectFileWriteSourceContractMetadata(
            mode: 0o644, owner: 1, group: 1, flags: 0,
            acl: .absent, xattrs: sorted)
        let canonical = try ProjectFileWriteSourceContractCodec.encode(
            ProjectFileWriteSourceContract(path: path, metadata: metadata))
        XCTAssertEqual(try ProjectFileWriteSourceContractCodec.decode(canonical).metadata.xattrs,
            sorted)
        for invalid in [[sorted[1], sorted[0]], [sorted[0], sorted[0]]] {
            XCTAssertThrowsError(try ProjectFileWriteSourceContractCodec.encode(
                ProjectFileWriteSourceContract(
                    path: path,
                    metadata: ProjectFileWriteSourceContractMetadata(
                        mode: 0o644, owner: 1, group: 1, flags: 0,
                        acl: .absent, xattrs: invalid)))) {
                XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .invalidSemantic)
            }
        }
    }

    func testSourceContractRejectsEveryACLSemanticAndXattrCeilingViolation() throws {
        let path = try ProjectRelativePath(components: [ProjectRawName(bytes: Data("a".utf8))])
        let validEntry = ProjectFileWriteACLEntry(
            tag: UInt32(ACL_EXTENDED_ALLOW.rawValue),
            qualifier: Data(repeating: 1, count: 16),
            permissions: UInt64(ACL_READ_DATA.rawValue), flags: 0)
        let invalidACLs: [ProjectFileWriteSourceContractACL] = [
            .present(entries: [], globalFlags: 0),
            .present(entries: [ProjectFileWriteACLEntry(
                tag: 0, qualifier: validEntry.qualifier,
                permissions: validEntry.permissions, flags: 0)], globalFlags: 0),
            .present(entries: [ProjectFileWriteACLEntry(
                tag: validEntry.tag, qualifier: Data(count: 15),
                permissions: validEntry.permissions, flags: 0)], globalFlags: 0),
            .present(entries: [ProjectFileWriteACLEntry(
                tag: validEntry.tag, qualifier: validEntry.qualifier,
                permissions: UInt64.max, flags: 0)], globalFlags: 0),
            .present(entries: [ProjectFileWriteACLEntry(
                tag: validEntry.tag, qualifier: validEntry.qualifier,
                permissions: validEntry.permissions, flags: UInt32.max)], globalFlags: 0),
            .present(entries: [validEntry], globalFlags: UInt32.max),
        ]
        for acl in invalidACLs {
            XCTAssertThrowsError(try ProjectFileWriteSourceContractCodec.encode(
                ProjectFileWriteSourceContract(
                    path: path,
                    metadata: ProjectFileWriteSourceContractMetadata(
                        mode: 0o644, owner: 1, group: 1, flags: 0,
                        acl: acl, xattrs: [])))) {
                XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .invalidSemantic)
            }
        }

        let invalidXattrs: [[ProjectFileWriteSourceContractXattr]] = [
            [ProjectFileWriteSourceContractXattr(
                name: Data(repeating: 1, count: Int(XATTR_MAXNAMELEN) + 1),
                value: Data())],
            [ProjectFileWriteSourceContractXattr(
                name: Data("com.apple.ResourceFork".utf8), value: Data())],
            [ProjectFileWriteSourceContractXattr(
                name: Data("x".utf8), value: Data(count: 65_537))],
            (0..<5).map { ProjectFileWriteSourceContractXattr(
                name: Data("x\($0)".utf8), value: Data(count: 65_536)) },
        ]
        for xattrs in invalidXattrs {
            XCTAssertThrowsError(try ProjectFileWriteSourceContractCodec.encode(
                ProjectFileWriteSourceContract(
                    path: path,
                    metadata: ProjectFileWriteSourceContractMetadata(
                        mode: 0o644, owner: 1, group: 1, flags: 0,
                        acl: .absent, xattrs: xattrs)))) {
                XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .invalidSemantic)
            }
        }
    }

    func testAnchorAndNamespaceReadyRoundTripAsCanonicalGoldenJSON() throws {
        let fixture = try RecoveryRecordFixture()
        XCTAssertEqual(try ProjectFileWriteRecoveryRecordCodec.decodeAnchor(
            fixture.anchor.bytes), fixture.anchorValue)
        XCTAssertEqual(try ProjectFileWriteRecoveryRecordCodec.decodeNamespaceReady(
            fixture.namespaceReady.bytes), fixture.namespaceValue)
        XCTAssertEqual(try ProjectFileWriteRecoveryRecordCodec.classifyRecord(
            fixture.anchor.bytes), .anchor)
        XCTAssertEqual(try ProjectFileWriteRecoveryRecordCodec.classifyRecord(
            fixture.namespaceReady.bytes), .namespaceReady)
        XCTAssertLessThanOrEqual(fixture.anchor.bytes.count, 8_192)
        XCTAssertLessThanOrEqual(fixture.namespaceReady.bytes.count, 8_192)
        XCTAssertEqual(hexSHA256(fixture.anchor.bytes),
            "ad1d698f4e452dd5eb1c8d7741faad14c23956588b97d36d387d9c5c81126033")
        XCTAssertEqual(hexSHA256(fixture.namespaceReady.bytes),
            "e5404ccce4fedcc0934474a579d64e901c4e5f90a32b08f86e0bd2780168b063")
    }

    func testCanonicalJSONRejectsDuplicateUnknownMissingNullAndWrongTypeKeys() throws {
        let fixture = try RecoveryRecordFixture()
        let canonical = try XCTUnwrap(String(data: fixture.anchor.bytes, encoding: .utf8))
        let invalid = [
            canonical.replacingOccurrences(of: "{", with: "{\"copies\":{},", options: [], range: canonical.startIndex..<canonical.index(after: canonical.startIndex)),
            canonical.replacingOccurrences(of: "{", with: "{\"unknown\":0,", options: [], range: canonical.startIndex..<canonical.index(after: canonical.startIndex)),
            canonical.replacingOccurrences(of: "\"schemaVersion\":1,", with: ""),
            canonical.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":null"),
            canonical.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":\"1\""),
        ]
        for value in invalid {
            XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.decodeAnchor(
                Data(value.utf8)))
        }
    }

    func testCanonicalJSONRejectsEveryNoncanonicalNumberFormAndOverflow() throws {
        let fixture = try RecoveryRecordFixture()
        let canonical = try XCTUnwrap(String(data: fixture.anchor.bytes, encoding: .utf8))
        for number in ["-1", "+1", "1.0", "1e0", "01", "18446744073709551616"] {
            let changed = canonical.replacingOccurrences(
                of: "\"schemaVersion\":1",
                with: "\"schemaVersion\":\(number)")
            XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.decodeAnchor(
                Data(changed.utf8)), number)
        }
        XCTAssertTrue(canonical.contains("\"device\":9007199254740993"))
        XCTAssertEqual(try ProjectFileWriteRecoveryRecordCodec.decodeAnchor(
            fixture.anchor.bytes).slot.activeIdentity.device, 9_007_199_254_740_993)
    }

    func testCanonicalJSONRejectsWhitespaceKeyOrderAndEscapedEquivalentStrings() throws {
        let fixture = try RecoveryRecordFixture()
        let anchor = try XCTUnwrap(String(data: fixture.anchor.bytes, encoding: .utf8))
        let whitespace = " \(anchor)"
        let reordered = anchor
            .replacingOccurrences(of: "{\"copies\":", with: "{\"schemaVersion\":1,\"copies\":")
            .replacingOccurrences(of: ",\"schemaVersion\":1", with: "")
        let unicodeEscape = anchor.replacingOccurrences(
            of: "\"recordKind\":\"anchor\"",
            with: "\"recordKind\":\"\\u0061nchor\"")
        let namespace = try XCTUnwrap(String(
            data: fixture.namespaceReady.bytes, encoding: .utf8))
        let slashEscape = namespace.replacingOccurrences(
            of: ".fusion-source-save-v1-",
            with: ".fusion-source-save-v1-\\/")
        for value in [whitespace, reordered, unicodeEscape, slashEscape] {
            XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.classifyRecord(
                Data(value.utf8)))
        }
    }

    func testCanonicalJSONRejectsNoncanonicalUUIDSHAKindSchemaAndRecordCap() throws {
        let fixture = try RecoveryRecordFixture()
        let anchor = try XCTUnwrap(String(data: fixture.anchor.bytes, encoding: .utf8))
        let upperUUID = anchor.replacingOccurrences(
            of: RecoveryRecordFixture.attemptID,
            with: RecoveryRecordFixture.attemptID.uppercased())
        let upperSHA = anchor.replacingOccurrences(
            of: fixture.baselineHash,
            with: fixture.baselineHash.uppercased())
        let badKind = anchor.replacingOccurrences(
            of: "\"recordKind\":\"anchor\"",
            with: "\"recordKind\":\"Anchor\"")
        let badSchema = anchor.replacingOccurrences(
            of: "\"schemaVersion\":1",
            with: "\"schemaVersion\":2")
        for value in [upperUUID, upperSHA, badKind, badSchema] {
            XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.classifyRecord(
                Data(value.utf8)))
        }
        XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.classifyRecord(
            Data(repeating: UInt8(ascii: "x"), count: 8_193))) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .oversized)
        }
    }

    func testRecordSemanticBoundsRejectInvalidIdentitiesLinksAndPayloads() throws {
        let fixture = try RecoveryRecordFixture()
        let invalidIdentities = [
            ProjectFileWriteRecoveryIdentityV1(
                device: 0, inode: 1, generation: 0, kind: .regular,
                linkCount: 1, owner: 1, group: 1, permissions: 0o600, flags: 0),
            ProjectFileWriteRecoveryIdentityV1(
                device: 1, inode: 0, generation: 0, kind: .regular,
                linkCount: 1, owner: 1, group: 1, permissions: 0o600, flags: 0),
            ProjectFileWriteRecoveryIdentityV1(
                device: 1, inode: 1, generation: 0, kind: .directory,
                linkCount: 1, owner: 1, group: 1, permissions: 0o600, flags: 0),
            ProjectFileWriteRecoveryIdentityV1(
                device: 1, inode: 1, generation: 0, kind: .regular,
                linkCount: 2, owner: 1, group: 1, permissions: 0o600, flags: 0),
            ProjectFileWriteRecoveryIdentityV1(
                device: 1, inode: 1, generation: 0, kind: .regular,
                linkCount: 1, owner: UInt64(UInt32.max) + 1,
                group: 1, permissions: 0o600, flags: 0),
            ProjectFileWriteRecoveryIdentityV1(
                device: 1, inode: 1, generation: 0, kind: .regular,
                linkCount: 1, owner: 1, group: 1,
                permissions: 0o10_000, flags: 0),
            ProjectFileWriteRecoveryIdentityV1(
                device: 1, inode: 1, generation: 0, kind: .regular,
                linkCount: 1, owner: 1, group: 1,
                permissions: 0o600, flags: UInt64(UInt32.max) + 1),
        ]
        for identity in invalidIdentities {
            let copy = ProjectFileWriteRecoveryCopyV1(
                identity: identity,
                leaf: ProjectFileWriteRecoveryRecordCodec.baselineLeaf,
                payload: fixture.anchorValue.copies.baseline.payload)
            let changed = ProjectFileWriteAnchorV1(
                schemaVersion: 1, recordKind: "anchor",
                transaction: fixture.transaction, slot: fixture.slot,
                project: fixture.anchorValue.project,
                source: fixture.anchorValue.source,
                namespace: fixture.anchorValue.namespace,
                copies: ProjectFileWriteRecoveryCopiesV1(
                    baseline: copy,
                    proposal: fixture.anchorValue.copies.proposal,
                    sourceContract: fixture.anchorValue.copies.sourceContract),
                projectMutationMayFollowOrHaveOccurred: true)
            XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.encode(changed))
        }

        let oversized = ProjectFileWriteRecoveryCopyV1(
            identity: fixture.anchorValue.copies.baseline.identity,
            leaf: ProjectFileWriteRecoveryRecordCodec.baselineLeaf,
            payload: ProjectFileWriteRecoveryPayloadLinkV1(
                byteCount: 1_048_577,
                sha256: fixture.anchorValue.copies.baseline.payload.sha256))
        let changed = ProjectFileWriteAnchorV1(
            schemaVersion: 1, recordKind: "anchor",
            transaction: fixture.transaction, slot: fixture.slot,
            project: fixture.anchorValue.project,
            source: fixture.anchorValue.source,
            namespace: fixture.anchorValue.namespace,
            copies: ProjectFileWriteRecoveryCopiesV1(
                baseline: oversized,
                proposal: fixture.anchorValue.copies.proposal,
                sourceContract: fixture.anchorValue.copies.sourceContract),
            projectMutationMayFollowOrHaveOccurred: true)
        XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.encode(changed)) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .oversized)
        }
    }

    func testGraphClassifiesOnlyCompleteLegalPrefixes() throws {
        let fixture = try RecoveryRecordFixture()
        XCTAssertEqual(try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
            fixture.graph(namespace: nil, stage: nil, verified: nil)),
            .anchoredBeforeProjectMutation)
        XCTAssertEqual(try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
            fixture.graph(namespace: fixture.namespaceReady, stage: nil, verified: nil)),
            .namespaceReadyPreStage)
        XCTAssertEqual(try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
            fixture.graph(namespace: fixture.namespaceReady,
                          stage: fixture.stageReady, verified: nil)),
            .stageReadyPreCommit)
        XCTAssertEqual(try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
            fixture.graph(namespace: fixture.namespaceReady,
                          stage: fixture.stageReady, verified: fixture.verified)),
            .verifiedNeedsCleanup)
        XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
            fixture.graph(namespace: nil, stage: fixture.stageReady, verified: nil))) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .invalidGraph)
        }
        XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
            fixture.graph(namespace: fixture.namespaceReady,
                          stage: nil, verified: fixture.verified))) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .invalidGraph)
        }
    }

    func testLegalGraphPrefixesPermitAPFSDirectoryLinkCountTransitions() throws {
        let fixture = try RecoveryRecordFixture()
        let graph = try fixture.graphWithDirectoryLinkCountTransitions()
        XCTAssertEqual(try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
            ProjectFileWriteRecoveryGraphObjects(
                baseline: graph.baseline, proposal: graph.proposal,
                sourceContract: graph.sourceContract, anchor: graph.anchor,
                namespaceReady: nil, stageReady: nil, verified: nil)),
            .anchoredBeforeProjectMutation)
        XCTAssertEqual(try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
            ProjectFileWriteRecoveryGraphObjects(
                baseline: graph.baseline, proposal: graph.proposal,
                sourceContract: graph.sourceContract, anchor: graph.anchor,
                namespaceReady: graph.namespaceReady, stageReady: nil, verified: nil)),
            .namespaceReadyPreStage)
        XCTAssertEqual(try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
            ProjectFileWriteRecoveryGraphObjects(
                baseline: graph.baseline, proposal: graph.proposal,
                sourceContract: graph.sourceContract, anchor: graph.anchor,
                namespaceReady: graph.namespaceReady,
                stageReady: graph.stageReady, verified: nil)),
            .stageReadyPreCommit)
        XCTAssertEqual(try ProjectFileWriteRecoveryRecordCodec.classifyGraph(graph),
                       .verifiedNeedsCleanup)
    }

    func testDirectoryContinuityIgnoresOnlyBoundedPositiveLinkCount() throws {
        let fixture = try RecoveryRecordFixture()
        let base = fixture.projectRootIdentity
        XCTAssertTrue(ProjectFileWriteRecoveryIdentityContinuity.directory(
            base, fixture.identity(base, linkCount: base.linkCount + 7)))
        XCTAssertFalse(ProjectFileWriteRecoveryIdentityContinuity.directory(
            base, fixture.identity(base, linkCount: 0)))
        if UInt64(nlink_t.max) < UInt64.max {
            XCTAssertFalse(ProjectFileWriteRecoveryIdentityContinuity.directory(
                base, fixture.identity(base, linkCount: UInt64(nlink_t.max) + 1)))
        }
        let drifts: [ProjectFileWriteRecoveryIdentityV1] = [
            fixture.identity(base, device: base.device + 1),
            fixture.identity(base, inode: base.inode + 1),
            fixture.identity(base, generation: base.generation + 1),
            fixture.identity(base, kind: .regular),
            fixture.identity(base, owner: base.owner + 1),
            fixture.identity(base, group: base.group + 1),
            fixture.identity(base, permissions: 0o700),
            fixture.identity(base, flags: 1),
        ]
        for drift in drifts {
            XCTAssertFalse(ProjectFileWriteRecoveryIdentityContinuity.directory(
                base, drift))
        }
        XCTAssertFalse(ProjectFileWriteRecoveryIdentityContinuity.regular(
            fixture.sourceIdentity,
            fixture.identity(fixture.sourceIdentity, linkCount: 2)))
    }

    func testCanonicalRecordsRejectZeroAndUnrepresentableDirectoryLinkCounts() throws {
        let fixture = try RecoveryRecordFixture()
        var values: [UInt64] = [0]
        if UInt64(nlink_t.max) < UInt64.max {
            values.append(UInt64(nlink_t.max) + 1)
        }
        for linkCount in values {
            let root = fixture.identity(
                fixture.projectRootIdentity, linkCount: linkCount)
            let changed = ProjectFileWriteAnchorV1(
                schemaVersion: 1, recordKind: "anchor",
                transaction: fixture.transaction, slot: fixture.slot,
                project: ProjectFileWriteAnchorProjectV1(rootIdentity: root),
                source: fixture.anchorValue.source,
                namespace: fixture.anchorValue.namespace,
                copies: fixture.anchorValue.copies,
                projectMutationMayFollowOrHaveOccurred: true)
            XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.encode(changed)) {
                XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError,
                               .invalidSemantic)
            }
        }
    }

    func testSlotGenerationAndRegularLockIdentityRemainExactAcrossPhases() throws {
        let fixture = try RecoveryRecordFixture()
        let changedGeneration = ProjectFileWriteRecoverySlotV1(
            recoveryRootIdentity: fixture.slot.recoveryRootIdentity,
            lockIdentity: fixture.slot.lockIdentity,
            activeIdentity: fixture.slot.activeIdentity,
            slotGeneration: "55555555-5555-5555-5555-555555555555")
        let changedLock = ProjectFileWriteRecoverySlotV1(
            recoveryRootIdentity: fixture.slot.recoveryRootIdentity,
            lockIdentity: fixture.identity(fixture.slot.lockIdentity, linkCount: 2),
            activeIdentity: fixture.slot.activeIdentity,
            slotGeneration: fixture.slot.slotGeneration)
        for slot in [changedGeneration, changedLock] {
            XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
                fixture.graph(
                    namespace: try fixture.namespaceObject(slot: slot),
                    stage: nil, verified: nil))) {
                let value = $0 as? ProjectFileWriteRecoveryRecordError
                XCTAssertTrue(value == .invalidGraph || value == .invalidSemantic)
            }
        }
    }

    func testVerifiedSourceParentAcceptsOnlyDirectoryLinkCountDrift() throws {
        let fixture = try RecoveryRecordFixture()
        XCTAssertEqual(try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
            fixture.verifiedGraph(sourceParent: fixture.identity(
                fixture.sourceParentIdentity,
                linkCount: fixture.sourceParentIdentity.linkCount + 1))),
            .verifiedNeedsCleanup)
        let base = fixture.sourceParentIdentity
        let drifts: [ProjectFileWriteRecoveryIdentityV1] = [
            fixture.identity(base, device: base.device + 1),
            fixture.identity(base, inode: base.inode + 1),
            fixture.identity(base, generation: base.generation + 1),
            fixture.identity(base, kind: .regular),
            fixture.identity(base, owner: base.owner + 1),
            fixture.identity(base, group: base.group + 1),
            fixture.identity(base, permissions: 0o700),
            fixture.identity(base, flags: 1),
        ]
        for drift in drifts {
            XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
                fixture.verifiedGraph(sourceParent: drift))) {
                let value = $0 as? ProjectFileWriteRecoveryRecordError
                XCTAssertTrue(value == .invalidGraph || value == .invalidSemantic)
            }
        }
    }

    func testGraphRejectsTupleIdentityDigestAndLinkDriftFieldByField() throws {
        let fixture = try RecoveryRecordFixture()
        let anotherTransaction = "dddddddd-dddd-dddd-dddd-dddddddddddd"
        let changedNamespace = try fixture.namespaceObject(
            transaction: ProjectFileWriteRecoveryTransactionV1(
                attemptID: RecoveryRecordFixture.attemptID,
                profileID: RecoveryRecordFixture.profileID,
                transactionID: anotherTransaction))
        let changedStageProject = try fixture.stageObject(
            project: ProjectFileWriteRecoveryProjectV1(
                rootIdentity: fixture.changed(fixture.projectRootIdentity),
                transactionDirectoryIdentity: fixture.transactionDirectoryIdentity))
        let changedStagePayload = try fixture.stageObject(
            payload: ProjectFileWriteRecoveryPayloadLinkV1(
                byteCount: UInt64(fixture.proposal.bytes.count),
                sha256: String(repeating: "a", count: 64)))
        let changedVerifiedCopies = try fixture.verifiedObject(
            copies: ProjectFileWriteRecoveryCopiesV1(
                baseline: ProjectFileWriteRecoveryCopyV1(
                    identity: fixture.anchorValue.copies.proposal.identity,
                    leaf: ProjectFileWriteRecoveryRecordCodec.baselineLeaf,
                    payload: fixture.anchorValue.copies.proposal.payload),
                proposal: fixture.anchorValue.copies.proposal,
                sourceContract: fixture.anchorValue.copies.sourceContract))
        let graphs = [
            fixture.graph(namespace: changedNamespace, stage: nil, verified: nil),
            fixture.graph(namespace: fixture.namespaceReady,
                          stage: changedStageProject, verified: nil),
            fixture.graph(namespace: fixture.namespaceReady,
                          stage: changedStagePayload, verified: nil),
            fixture.graph(namespace: fixture.namespaceReady,
                          stage: fixture.stageReady, verified: changedVerifiedCopies),
        ]
        for graph in graphs {
            XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.classifyGraph(graph)) {
                XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .invalidGraph)
            }
        }

        var changedBaseline = fixture.baseline
        changedBaseline = ProjectFileWriteRecoveryObject(
            identity: changedBaseline.identity,
            bytes: changedBaseline.bytes + Data([0]))
        XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
            ProjectFileWriteRecoveryGraphObjects(
                baseline: changedBaseline, proposal: fixture.proposal,
                sourceContract: fixture.sourceContract, anchor: fixture.anchor,
                namespaceReady: nil, stageReady: nil, verified: nil))) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .invalidGraph)
        }

        let changedAnchorIdentity = ProjectFileWriteRecoveryObject(
            identity: fixture.changed(fixture.anchor.identity),
            bytes: fixture.anchor.bytes)
        XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
            ProjectFileWriteRecoveryGraphObjects(
                baseline: fixture.baseline, proposal: fixture.proposal,
                sourceContract: fixture.sourceContract, anchor: changedAnchorIdentity,
                namespaceReady: fixture.namespaceReady,
                stageReady: nil, verified: nil))) {
            XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .invalidGraph)
        }

        var changedContractBytes = fixture.sourceContract.bytes
        changedContractBytes[changedContractBytes.count - 1] ^= 0xff
        XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
            ProjectFileWriteRecoveryGraphObjects(
                baseline: fixture.baseline, proposal: fixture.proposal,
                sourceContract: ProjectFileWriteRecoveryObject(
                    identity: fixture.sourceContract.identity,
                    bytes: changedContractBytes),
                anchor: fixture.anchor, namespaceReady: nil,
                stageReady: nil, verified: nil)))
    }

    func testEveryGraphPrefixRejectsUnsafeTransactionDirectoryMetadata() throws {
        let fixture = try RecoveryRecordFixture()
        let unsafeIdentities = [
            fixture.replacing(fixture.transactionDirectoryIdentity, permissions: 0o777),
            fixture.replacing(fixture.transactionDirectoryIdentity, flags: 1),
        ]
        for identity in unsafeIdentities {
            let graph = try fixture.graph(transactionDirectoryIdentity: identity)
            let prefixes = [
                ProjectFileWriteRecoveryGraphObjects(
                    baseline: graph.baseline, proposal: graph.proposal,
                    sourceContract: graph.sourceContract, anchor: graph.anchor,
                    namespaceReady: graph.namespaceReady,
                    stageReady: nil, verified: nil),
                ProjectFileWriteRecoveryGraphObjects(
                    baseline: graph.baseline, proposal: graph.proposal,
                    sourceContract: graph.sourceContract, anchor: graph.anchor,
                    namespaceReady: graph.namespaceReady,
                    stageReady: graph.stageReady, verified: nil),
                graph,
            ]
            for prefix in prefixes {
                XCTAssertThrowsError(
                    try ProjectFileWriteRecoveryRecordCodec.classifyGraph(prefix),
                    "permissions=\(identity.permissions), flags=\(identity.flags)")
            }
        }
    }

    func testStageAndVerifiedGraphsRequireSourceContractScalarMetadata() throws {
        let fixture = try RecoveryRecordFixture()
        let mismatches = [
            fixture.replacing(fixture.stageIdentity, permissions: 0o600),
            fixture.replacing(fixture.stageIdentity, owner: 502),
            fixture.replacing(fixture.stageIdentity, group: 21),
            fixture.replacing(fixture.stageIdentity, flags: 1),
        ]
        for identity in mismatches {
            let graph = try fixture.graph(stageIdentity: identity)
            for candidate in [
                ProjectFileWriteRecoveryGraphObjects(
                    baseline: graph.baseline, proposal: graph.proposal,
                    sourceContract: graph.sourceContract, anchor: graph.anchor,
                    namespaceReady: graph.namespaceReady,
                    stageReady: graph.stageReady, verified: nil),
                graph,
            ] {
                XCTAssertThrowsError(
                    try ProjectFileWriteRecoveryRecordCodec.classifyGraph(candidate),
                    "permissions=\(identity.permissions), owner=\(identity.owner), "
                        + "group=\(identity.group), flags=\(identity.flags)") {
                    XCTAssertEqual($0 as? ProjectFileWriteRecoveryRecordError, .invalidGraph)
                }
            }
        }
    }

    func testNestedNamespaceAndFutureRecordsRejectHostileCanonicalJSON() throws {
        let fixture = try RecoveryRecordFixture()
        let namespace = try XCTUnwrap(String(
            data: fixture.namespaceReady.bytes, encoding: .utf8))
        let stage = try XCTUnwrap(String(data: fixture.stageReady.bytes, encoding: .utf8))
        let verified = try XCTUnwrap(String(data: fixture.verified.bytes, encoding: .utf8))
        let hostileRecords = [
            namespace.replacingOccurrences(
                of: "\"namespaceVersion\":1",
                with: "\"namespaceVersion\":null"),
            namespace.replacingOccurrences(
                of: "\"namespaceReadyLeaf\":",
                with: "\"unknownNested\":0,\"namespaceReadyLeaf\":"),
            namespace.replacingOccurrences(
                of: RecoveryRecordFixture.attemptID,
                with: RecoveryRecordFixture.attemptID.uppercased()),
            namespace.replacingOccurrences(
                of: fixture.anchorHash,
                with: String(repeating: "a", count: 63)),
            namespace.replacingOccurrences(
                of: ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf,
                with: "wrong.v1.json"),
            stage.replacingOccurrences(
                of: "\"schemaVersion\":1",
                with: "\"schemaVersion\":2"),
            stage.replacingOccurrences(
                of: "\"recordKind\":\"stageReady\"",
                with: "\"recordKind\":\"namespaceReady\""),
            stage.replacingOccurrences(
                of: "\"byteCount\":8",
                with: "\"byteCount\":1048577"),
            verified.replacingOccurrences(
                of: "\"cleanupPolicyVersion\":1",
                with: "\"cleanupPolicyVersion\":null"),
            verified.replacingOccurrences(
                of: "\"recordKind\":\"verified\"",
                with: "\"recordKind\":\"stageReady\""),
            verified.replacingOccurrences(
                of: "\"device\":9007199254740993",
                with: "\"device\":\"9007199254740993\""),
        ]
        for value in hostileRecords {
            XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.classifyRecord(
                Data(value.utf8)))
        }
    }

    func testEveryFutureSyncBooleanMustBeTrueAndRecordsRemainReadOnly() throws {
        let fixture = try RecoveryRecordFixture()
        for index in 0..<3 {
            XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.classifyRecord(
                try fixture.stageBytes(syncFalseAt: index)))
        }
        for index in 0..<5 {
            XCTAssertThrowsError(try ProjectFileWriteRecoveryRecordCodec.classifyRecord(
                try fixture.verifiedBytes(syncFalseAt: index)))
        }
        XCTAssertEqual(try ProjectFileWriteRecoveryRecordCodec.classifyRecord(
            fixture.stageReady.bytes), .stageReady)
        XCTAssertEqual(try ProjectFileWriteRecoveryRecordCodec.classifyRecord(
            fixture.verified.bytes), .verified)

        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FusionMac/Runtime/Projects/ProjectFileWriteRecoveryRecords.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        XCTAssertTrue(source.contains("private struct ProjectFileWriteStageReadyV1"))
        XCTAssertTrue(source.contains("private struct ProjectFileWriteVerifiedV1"))
        XCTAssertFalse(source.contains("static func encode(_ value: ProjectFileWriteStageReadyV1"))
        XCTAssertFalse(source.contains("static func encode(_ value: ProjectFileWriteVerifiedV1"))
    }

    private func minimumContractBytes() throws -> Data {
        let path = try ProjectRelativePath(components: [ProjectRawName(bytes: Data("a".utf8))])
        let observation = ProjectFileWriteSourceObservation(
            identity: try syntheticDescriptor(kind: mode_t(S_IFREG), inode: 13),
            byteCount: 0,
            metadata: ProjectFileWriteSourceMetadata(
                mode: 0o644, owner: 501, group: 20, flags: 0,
                acl: .absent, xattrs: [:]))
        return try ProjectFileWriteSourceContractCodec.encode(
            path: path, observation: observation)
    }

    private func recalculateChecksum(_ data: Data,
                                     mutate: (inout Data) -> Void) -> Data {
        var body = Data(data.dropLast(32))
        mutate(&body)
        body.append(contentsOf: SHA256.hash(data: body))
        return body
    }

    private func syntheticDescriptor(kind: mode_t, inode: ino_t) throws
        -> ProjectDescriptorIdentity {
        var value = Darwin.stat()
        value.st_dev = 71
        value.st_ino = inode
        value.st_gen = 3
        value.st_mode = kind | 0o644
        return try ProjectDescriptorIdentity(metadata: value)
    }
}

private struct RecoveryRecordFixture {
    static let attemptID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
    static let profileID = "22222222-2222-2222-2222-222222222222"
    static let transactionID = "33333333-3333-3333-3333-333333333333"
    static let slotGeneration = "44444444-4444-4444-4444-444444444444"
    private static let device: UInt64 = 9_007_199_254_740_993

    let transaction: ProjectFileWriteRecoveryTransactionV1
    let slot: ProjectFileWriteRecoverySlotV1
    let projectRootIdentity: ProjectFileWriteRecoveryIdentityV1
    let sourceParentIdentity: ProjectFileWriteRecoveryIdentityV1
    let sourceIdentity: ProjectFileWriteRecoveryIdentityV1
    let transactionDirectoryIdentity: ProjectFileWriteRecoveryIdentityV1
    let stageIdentity: ProjectFileWriteRecoveryIdentityV1
    let anchorValue: ProjectFileWriteAnchorV1
    let namespaceValue: ProjectFileWriteNamespaceReadyV1
    let baseline: ProjectFileWriteRecoveryObject
    let proposal: ProjectFileWriteRecoveryObject
    let sourceContract: ProjectFileWriteRecoveryObject
    let anchor: ProjectFileWriteRecoveryObject
    let namespaceReady: ProjectFileWriteRecoveryObject
    let stageReady: ProjectFileWriteRecoveryObject
    let verified: ProjectFileWriteRecoveryObject
    let baselineHash: String
    var anchorHash: String { hexSHA256(anchor.bytes) }

    init() throws {
        transaction = ProjectFileWriteRecoveryTransactionV1(
            attemptID: Self.attemptID, profileID: Self.profileID,
            transactionID: Self.transactionID)
        slot = ProjectFileWriteRecoverySlotV1(
            recoveryRootIdentity: Self.identity(inode: 1, kind: .directory,
                                                permissions: 0o700, links: 2),
            lockIdentity: Self.identity(inode: 2, kind: .regular,
                                        permissions: 0o600),
            activeIdentity: Self.identity(inode: 3, kind: .directory,
                                          permissions: 0o700, links: 2),
            slotGeneration: Self.slotGeneration)
        projectRootIdentity = Self.identity(inode: 10, kind: .directory,
                                            permissions: 0o755, links: 3)
        sourceParentIdentity = Self.identity(inode: 11, kind: .directory,
                                             permissions: 0o755, links: 2)
        sourceIdentity = Self.identity(inode: 12, kind: .regular,
                                       permissions: 0o644)
        transactionDirectoryIdentity = Self.identity(
            inode: 13, kind: .directory, permissions: 0o700, links: 2)
        stageIdentity = Self.identity(inode: 14, kind: .regular,
                                      permissions: 0o644)

        let baselineBytes = Data("baseline".utf8)
        let proposalBytes = Data("proposal".utf8)
        baselineHash = hexSHA256(baselineBytes)
        let contractPath = try ProjectRelativePath(components: [
            ProjectRawName(bytes: Data("source.txt".utf8)),
        ])
        let contract = ProjectFileWriteSourceContract(
            path: contractPath,
            metadata: ProjectFileWriteSourceContractMetadata(
                mode: 0o644, owner: 501, group: 20, flags: 0,
                acl: .absent, xattrs: []))
        let contractBytes = try ProjectFileWriteSourceContractCodec.encode(contract)
        baseline = ProjectFileWriteRecoveryObject(
            identity: Self.identity(inode: 4, kind: .regular, permissions: 0o600),
            bytes: baselineBytes)
        proposal = ProjectFileWriteRecoveryObject(
            identity: Self.identity(inode: 5, kind: .regular, permissions: 0o600),
            bytes: proposalBytes)
        sourceContract = ProjectFileWriteRecoveryObject(
            identity: Self.identity(inode: 6, kind: .regular, permissions: 0o600),
            bytes: contractBytes)
        let copies = ProjectFileWriteRecoveryCopiesV1(
            baseline: Self.copy(baseline, leaf: ProjectFileWriteRecoveryRecordCodec.baselineLeaf),
            proposal: Self.copy(proposal, leaf: ProjectFileWriteRecoveryRecordCodec.proposalLeaf),
            sourceContract: Self.copy(
                sourceContract, leaf: ProjectFileWriteRecoveryRecordCodec.sourceContractLeaf))
        anchorValue = ProjectFileWriteAnchorV1(
            schemaVersion: 1, recordKind: "anchor",
            transaction: transaction, slot: slot,
            project: ProjectFileWriteAnchorProjectV1(rootIdentity: projectRootIdentity),
            source: ProjectFileWriteAnchorSourceV1(
                originalIdentity: sourceIdentity, parentIdentity: sourceParentIdentity),
            namespace: ProjectFileWriteAnchorNamespaceV1(
                namespaceVersion: 1, transactionID: Self.transactionID),
            copies: copies,
            projectMutationMayFollowOrHaveOccurred: true)
        let anchorBytes = try ProjectFileWriteRecoveryRecordCodec.encode(anchorValue)
        anchor = ProjectFileWriteRecoveryObject(
            identity: Self.identity(inode: 20, kind: .regular, permissions: 0o600),
            bytes: anchorBytes)

        namespaceValue = ProjectFileWriteNamespaceReadyV1(
            schemaVersion: 1, recordKind: "namespaceReady",
            transaction: transaction, slot: slot,
            recordLinks: ProjectFileWriteNamespaceReadyLinksV1(
                anchor: Self.recordLink(anchor,
                    leaf: ProjectFileWriteRecoveryRecordCodec.anchorLeaf)),
            project: ProjectFileWriteRecoveryProjectV1(
                rootIdentity: projectRootIdentity,
                transactionDirectoryIdentity: transactionDirectoryIdentity),
            namespace: ProjectFileWriteRecoveryProjectNamespaceV1(
                namespaceVersion: 1, transactionID: Self.transactionID,
                transactionDirectoryLeaf: try ProjectFileWriteRecoveryRecordCodec
                    .transactionDirectoryLeaf(transactionID: Self.transactionID),
                namespaceReadyLeaf: ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf,
                stageLeaf: ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf))
        let namespaceBytes = try ProjectFileWriteRecoveryRecordCodec.encode(namespaceValue)
        namespaceReady = ProjectFileWriteRecoveryObject(
            identity: Self.identity(inode: 21, kind: .regular, permissions: 0o600),
            bytes: namespaceBytes)

        let stageValue = TestStageReadyV1(
            schemaVersion: 1, recordKind: "stageReady",
            transaction: transaction, slot: slot,
            recordLinks: TestStageReadyLinksV1(
                anchor: Self.recordLink(anchor,
                    leaf: ProjectFileWriteRecoveryRecordCodec.anchorLeaf),
                namespaceReady: Self.recordLink(namespaceReady,
                    leaf: ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf)),
            project: namespaceValue.project,
            stage: TestStageV1(
                identity: stageIdentity,
                leaf: ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf,
                payload: copies.proposal.payload,
                sourceContract: copies.sourceContract.payload),
            syncEvidence: TestStageReadySyncV1(
                stageFileSynced: true,
                transactionDirectorySynced: true,
                projectRootSynced: true))
        stageReady = ProjectFileWriteRecoveryObject(
            identity: Self.identity(inode: 22, kind: .regular, permissions: 0o600),
            bytes: try canonicalJSON(stageValue))

        let verifiedValue = TestVerifiedV1(
            schemaVersion: 1, recordKind: "verified", cleanupPolicyVersion: 1,
            transaction: transaction, slot: slot, copies: copies,
            recordLinks: TestVerifiedLinksV1(
                anchor: Self.recordLink(anchor,
                    leaf: ProjectFileWriteRecoveryRecordCodec.anchorLeaf),
                namespaceReady: Self.recordLink(namespaceReady,
                    leaf: ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf),
                stageReady: Self.recordLink(stageReady,
                    leaf: ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf)),
            project: namespaceValue.project,
            source: TestVerifiedSourceV1(
                committed: TestVerifiedEndpointV1(
                    identity: stageIdentity, payload: copies.proposal.payload,
                    sourceContract: copies.sourceContract.payload),
                displaced: TestVerifiedEndpointV1(
                    identity: sourceIdentity, payload: copies.baseline.payload,
                    sourceContract: copies.sourceContract.payload),
                parentIdentity: sourceParentIdentity),
            stage: TestStageV1(
                identity: sourceIdentity,
                leaf: ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf,
                payload: copies.baseline.payload,
                sourceContract: copies.sourceContract.payload),
            syncEvidence: TestVerifiedSyncV1(
                sourceFileSynced: true, sourceParentSynced: true,
                stageFileSynced: true, transactionDirectorySynced: true,
                projectRootSynced: true))
        verified = ProjectFileWriteRecoveryObject(
            identity: Self.identity(inode: 23, kind: .regular, permissions: 0o600),
            bytes: try canonicalJSON(verifiedValue))
    }

    func graph(namespace: ProjectFileWriteRecoveryObject?,
               stage: ProjectFileWriteRecoveryObject?,
               verified: ProjectFileWriteRecoveryObject?)
        -> ProjectFileWriteRecoveryGraphObjects {
        ProjectFileWriteRecoveryGraphObjects(
            baseline: baseline, proposal: proposal, sourceContract: sourceContract,
            anchor: anchor, namespaceReady: namespace,
            stageReady: stage, verified: verified)
    }

    func graphWithDirectoryLinkCountTransitions() throws
        -> ProjectFileWriteRecoveryGraphObjects {
        let namespaceSlot = changingDirectoryLinks(slot, by: 1)
        let namespaceProject = ProjectFileWriteRecoveryProjectV1(
            rootIdentity: changingLinks(projectRootIdentity, by: 1),
            transactionDirectoryIdentity: transactionDirectoryIdentity)
        let namespace = ProjectFileWriteNamespaceReadyV1(
            schemaVersion: 1, recordKind: "namespaceReady",
            transaction: transaction, slot: namespaceSlot,
            recordLinks: ProjectFileWriteNamespaceReadyLinksV1(
                anchor: Self.recordLink(
                    anchor, leaf: ProjectFileWriteRecoveryRecordCodec.anchorLeaf)),
            project: namespaceProject, namespace: namespaceValue.namespace)
        let namespaceObject = ProjectFileWriteRecoveryObject(
            identity: namespaceReady.identity, bytes: try canonicalJSON(namespace))

        let stageSlot = changingDirectoryLinks(slot, by: 2)
        let stageProject = ProjectFileWriteRecoveryProjectV1(
            rootIdentity: changingLinks(projectRootIdentity, by: 2),
            transactionDirectoryIdentity: changingLinks(
                transactionDirectoryIdentity, by: 1))
        let stageValue = TestStageReadyV1(
            schemaVersion: 1, recordKind: "stageReady",
            transaction: transaction, slot: stageSlot,
            recordLinks: TestStageReadyLinksV1(
                anchor: Self.recordLink(
                    anchor, leaf: ProjectFileWriteRecoveryRecordCodec.anchorLeaf),
                namespaceReady: Self.recordLink(
                    namespaceObject,
                    leaf: ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf)),
            project: stageProject,
            stage: TestStageV1(
                identity: stageIdentity,
                leaf: ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf,
                payload: anchorValue.copies.proposal.payload,
                sourceContract: anchorValue.copies.sourceContract.payload),
            syncEvidence: TestStageReadySyncV1(
                stageFileSynced: true, transactionDirectorySynced: true,
                projectRootSynced: true))
        let stageObject = ProjectFileWriteRecoveryObject(
            identity: stageReady.identity, bytes: try canonicalJSON(stageValue))

        let existingVerified = try JSONDecoder().decode(
            TestVerifiedV1.self, from: verified.bytes)
        let verifiedValue = TestVerifiedV1(
            schemaVersion: 1, recordKind: "verified", cleanupPolicyVersion: 1,
            transaction: transaction,
            slot: changingDirectoryLinks(slot, by: 3),
            copies: anchorValue.copies,
            recordLinks: TestVerifiedLinksV1(
                anchor: Self.recordLink(
                    anchor, leaf: ProjectFileWriteRecoveryRecordCodec.anchorLeaf),
                namespaceReady: Self.recordLink(
                    namespaceObject,
                    leaf: ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf),
                stageReady: Self.recordLink(
                    stageObject, leaf: ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf)),
            project: ProjectFileWriteRecoveryProjectV1(
                rootIdentity: changingLinks(projectRootIdentity, by: 3),
                transactionDirectoryIdentity: changingLinks(
                    transactionDirectoryIdentity, by: 2)),
            source: TestVerifiedSourceV1(
                committed: existingVerified.source.committed,
                displaced: existingVerified.source.displaced,
                parentIdentity: changingLinks(sourceParentIdentity, by: 1)),
            stage: existingVerified.stage,
            syncEvidence: existingVerified.syncEvidence)
        let verifiedObject = ProjectFileWriteRecoveryObject(
            identity: verified.identity, bytes: try canonicalJSON(verifiedValue))
        return ProjectFileWriteRecoveryGraphObjects(
            baseline: baseline, proposal: proposal, sourceContract: sourceContract,
            anchor: anchor, namespaceReady: namespaceObject,
            stageReady: stageObject, verified: verifiedObject)
    }

    func verifiedGraph(sourceParent: ProjectFileWriteRecoveryIdentityV1) throws
        -> ProjectFileWriteRecoveryGraphObjects {
        let value = try JSONDecoder().decode(TestVerifiedV1.self, from: verified.bytes)
        let changed = TestVerifiedV1(
            schemaVersion: value.schemaVersion, recordKind: value.recordKind,
            cleanupPolicyVersion: value.cleanupPolicyVersion,
            transaction: value.transaction, slot: value.slot, copies: value.copies,
            recordLinks: value.recordLinks, project: value.project,
            source: TestVerifiedSourceV1(
                committed: value.source.committed,
                displaced: value.source.displaced,
                parentIdentity: sourceParent),
            stage: value.stage, syncEvidence: value.syncEvidence)
        return graph(
            namespace: namespaceReady, stage: stageReady,
            verified: ProjectFileWriteRecoveryObject(
                identity: verified.identity, bytes: try canonicalJSON(changed)))
    }

    func identity(
        _ value: ProjectFileWriteRecoveryIdentityV1,
        device: UInt64? = nil,
        inode: UInt64? = nil,
        generation: UInt64? = nil,
        kind: ProjectFileWriteRecoveryObjectKind? = nil,
        linkCount: UInt64? = nil,
        owner: UInt64? = nil,
        group: UInt64? = nil,
        permissions: UInt64? = nil,
        flags: UInt64? = nil
    ) -> ProjectFileWriteRecoveryIdentityV1 {
        ProjectFileWriteRecoveryIdentityV1(
            device: device ?? value.device, inode: inode ?? value.inode,
            generation: generation ?? value.generation,
            kind: kind ?? value.kind,
            linkCount: linkCount ?? value.linkCount,
            owner: owner ?? value.owner, group: group ?? value.group,
            permissions: permissions ?? value.permissions,
            flags: flags ?? value.flags)
    }

    private func changingDirectoryLinks(
        _ value: ProjectFileWriteRecoverySlotV1, by delta: UInt64
    ) -> ProjectFileWriteRecoverySlotV1 {
        ProjectFileWriteRecoverySlotV1(
            recoveryRootIdentity: changingLinks(
                value.recoveryRootIdentity, by: delta),
            lockIdentity: value.lockIdentity,
            activeIdentity: changingLinks(value.activeIdentity, by: delta),
            slotGeneration: value.slotGeneration)
    }

    private func changingLinks(
        _ value: ProjectFileWriteRecoveryIdentityV1, by delta: UInt64
    ) -> ProjectFileWriteRecoveryIdentityV1 {
        ProjectFileWriteRecoveryIdentityV1(
            device: value.device, inode: value.inode,
            generation: value.generation, kind: value.kind,
            linkCount: value.linkCount + delta, owner: value.owner,
            group: value.group, permissions: value.permissions,
            flags: value.flags)
    }

    func graph(
        transactionDirectoryIdentity changedDirectoryIdentity:
            ProjectFileWriteRecoveryIdentityV1? = nil,
        stageIdentity changedStageIdentity: ProjectFileWriteRecoveryIdentityV1? = nil
    ) throws -> ProjectFileWriteRecoveryGraphObjects {
        let project = ProjectFileWriteRecoveryProjectV1(
            rootIdentity: projectRootIdentity,
            transactionDirectoryIdentity:
                changedDirectoryIdentity ?? transactionDirectoryIdentity)
        let namespace = ProjectFileWriteNamespaceReadyV1(
            schemaVersion: 1, recordKind: "namespaceReady",
            transaction: transaction, slot: slot,
            recordLinks: ProjectFileWriteNamespaceReadyLinksV1(
                anchor: Self.recordLink(
                    anchor, leaf: ProjectFileWriteRecoveryRecordCodec.anchorLeaf)),
            project: project, namespace: namespaceValue.namespace)
        let namespaceObject = ProjectFileWriteRecoveryObject(
            identity: namespaceReady.identity,
            bytes: try canonicalJSON(namespace))

        let selectedStageIdentity = changedStageIdentity ?? stageIdentity
        let stage = TestStageReadyV1(
            schemaVersion: 1, recordKind: "stageReady",
            transaction: transaction, slot: slot,
            recordLinks: TestStageReadyLinksV1(
                anchor: Self.recordLink(
                    anchor, leaf: ProjectFileWriteRecoveryRecordCodec.anchorLeaf),
                namespaceReady: Self.recordLink(
                    namespaceObject,
                    leaf: ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf)),
            project: project,
            stage: TestStageV1(
                identity: selectedStageIdentity,
                leaf: ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf,
                payload: anchorValue.copies.proposal.payload,
                sourceContract: anchorValue.copies.sourceContract.payload),
            syncEvidence: TestStageReadySyncV1(
                stageFileSynced: true,
                transactionDirectorySynced: true,
                projectRootSynced: true))
        let stageObject = ProjectFileWriteRecoveryObject(
            identity: stageReady.identity, bytes: try canonicalJSON(stage))

        let verifiedValue = try JSONDecoder().decode(
            TestVerifiedV1.self, from: verified.bytes)
        let verified = TestVerifiedV1(
            schemaVersion: verifiedValue.schemaVersion,
            recordKind: verifiedValue.recordKind,
            cleanupPolicyVersion: verifiedValue.cleanupPolicyVersion,
            transaction: transaction, slot: slot,
            copies: anchorValue.copies,
            recordLinks: TestVerifiedLinksV1(
                anchor: Self.recordLink(
                    anchor, leaf: ProjectFileWriteRecoveryRecordCodec.anchorLeaf),
                namespaceReady: Self.recordLink(
                    namespaceObject,
                    leaf: ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf),
                stageReady: Self.recordLink(
                    stageObject, leaf: ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf)),
            project: project,
            source: TestVerifiedSourceV1(
                committed: TestVerifiedEndpointV1(
                    identity: selectedStageIdentity,
                    payload: anchorValue.copies.proposal.payload,
                    sourceContract: anchorValue.copies.sourceContract.payload),
                displaced: verifiedValue.source.displaced,
                parentIdentity: sourceParentIdentity),
            stage: verifiedValue.stage,
            syncEvidence: verifiedValue.syncEvidence)
        let verifiedObject = ProjectFileWriteRecoveryObject(
            identity: self.verified.identity,
            bytes: try canonicalJSON(verified))
        return ProjectFileWriteRecoveryGraphObjects(
            baseline: baseline, proposal: proposal,
            sourceContract: sourceContract, anchor: anchor,
            namespaceReady: namespaceObject, stageReady: stageObject,
            verified: verifiedObject)
    }

    func namespaceObject(
        transaction changedTransaction: ProjectFileWriteRecoveryTransactionV1
    ) throws -> ProjectFileWriteRecoveryObject {
        let value = ProjectFileWriteNamespaceReadyV1(
            schemaVersion: 1, recordKind: "namespaceReady",
            transaction: changedTransaction, slot: slot,
            recordLinks: namespaceValue.recordLinks,
            project: namespaceValue.project,
            namespace: ProjectFileWriteRecoveryProjectNamespaceV1(
                namespaceVersion: 1,
                transactionID: changedTransaction.transactionID,
                transactionDirectoryLeaf: try ProjectFileWriteRecoveryRecordCodec
                    .transactionDirectoryLeaf(transactionID: changedTransaction.transactionID),
                namespaceReadyLeaf: ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf,
                stageLeaf: ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf))
        return ProjectFileWriteRecoveryObject(
            identity: namespaceReady.identity,
            bytes: try ProjectFileWriteRecoveryRecordCodec.encode(value))
    }

    func namespaceObject(slot changedSlot: ProjectFileWriteRecoverySlotV1) throws
        -> ProjectFileWriteRecoveryObject {
        let value = ProjectFileWriteNamespaceReadyV1(
            schemaVersion: 1, recordKind: "namespaceReady",
            transaction: transaction, slot: changedSlot,
            recordLinks: namespaceValue.recordLinks,
            project: namespaceValue.project,
            namespace: namespaceValue.namespace)
        return ProjectFileWriteRecoveryObject(
            identity: namespaceReady.identity,
            bytes: try ProjectFileWriteRecoveryRecordCodec.encode(value))
    }

    func stageObject(
        project: ProjectFileWriteRecoveryProjectV1? = nil,
        payload: ProjectFileWriteRecoveryPayloadLinkV1? = nil
    ) throws -> ProjectFileWriteRecoveryObject {
        let stage = TestStageReadyV1(
            schemaVersion: 1, recordKind: "stageReady",
            transaction: transaction, slot: slot,
            recordLinks: TestStageReadyLinksV1(
                anchor: Self.recordLink(anchor,
                    leaf: ProjectFileWriteRecoveryRecordCodec.anchorLeaf),
                namespaceReady: Self.recordLink(namespaceReady,
                    leaf: ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf)),
            project: project ?? namespaceValue.project,
            stage: TestStageV1(
                identity: stageIdentity,
                leaf: ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf,
                payload: payload ?? anchorValue.copies.proposal.payload,
                sourceContract: anchorValue.copies.sourceContract.payload),
            syncEvidence: TestStageReadySyncV1(
                stageFileSynced: true, transactionDirectorySynced: true,
                projectRootSynced: true))
        return ProjectFileWriteRecoveryObject(
            identity: stageReady.identity, bytes: try canonicalJSON(stage))
    }

    func verifiedObject(copies: ProjectFileWriteRecoveryCopiesV1)
        throws -> ProjectFileWriteRecoveryObject {
        let value = try JSONDecoder().decode(TestVerifiedV1.self, from: verified.bytes)
        let changedSource = TestVerifiedSourceV1(
            committed: TestVerifiedEndpointV1(
                identity: value.source.committed.identity,
                payload: copies.proposal.payload,
                sourceContract: copies.sourceContract.payload),
            displaced: TestVerifiedEndpointV1(
                identity: copies.baseline.identity,
                payload: copies.baseline.payload,
                sourceContract: copies.sourceContract.payload),
            parentIdentity: value.source.parentIdentity)
        let changedStage = TestStageV1(
            identity: copies.baseline.identity,
            leaf: value.stage.leaf,
            payload: copies.baseline.payload,
            sourceContract: copies.sourceContract.payload)
        let changed = TestVerifiedV1(
            schemaVersion: value.schemaVersion, recordKind: value.recordKind,
            cleanupPolicyVersion: value.cleanupPolicyVersion,
            transaction: value.transaction, slot: value.slot, copies: copies,
            recordLinks: value.recordLinks, project: value.project,
            source: changedSource, stage: changedStage,
            syncEvidence: value.syncEvidence)
        return ProjectFileWriteRecoveryObject(
            identity: verified.identity, bytes: try canonicalJSON(changed))
    }

    func stageBytes(syncFalseAt index: Int) throws -> Data {
        let value = try JSONDecoder().decode(TestStageReadyV1.self, from: stageReady.bytes)
        let flags = [index != 0, index != 1, index != 2]
        return try canonicalJSON(TestStageReadyV1(
            schemaVersion: value.schemaVersion, recordKind: value.recordKind,
            transaction: value.transaction, slot: value.slot,
            recordLinks: value.recordLinks, project: value.project, stage: value.stage,
            syncEvidence: TestStageReadySyncV1(
                stageFileSynced: flags[0], transactionDirectorySynced: flags[1],
                projectRootSynced: flags[2])))
    }

    func verifiedBytes(syncFalseAt index: Int) throws -> Data {
        let value = try JSONDecoder().decode(TestVerifiedV1.self, from: verified.bytes)
        let flags = (0..<5).map { $0 != index }
        return try canonicalJSON(TestVerifiedV1(
            schemaVersion: value.schemaVersion, recordKind: value.recordKind,
            cleanupPolicyVersion: value.cleanupPolicyVersion,
            transaction: value.transaction, slot: value.slot, copies: value.copies,
            recordLinks: value.recordLinks, project: value.project,
            source: value.source, stage: value.stage,
            syncEvidence: TestVerifiedSyncV1(
                sourceFileSynced: flags[0], sourceParentSynced: flags[1],
                stageFileSynced: flags[2], transactionDirectorySynced: flags[3],
                projectRootSynced: flags[4])))
    }

    func changed(_ identity: ProjectFileWriteRecoveryIdentityV1)
        -> ProjectFileWriteRecoveryIdentityV1 {
        ProjectFileWriteRecoveryIdentityV1(
            device: identity.device, inode: identity.inode + 1,
            generation: identity.generation, kind: identity.kind,
            linkCount: identity.linkCount, owner: identity.owner,
            group: identity.group, permissions: identity.permissions,
            flags: identity.flags)
    }

    func replacing(
        _ identity: ProjectFileWriteRecoveryIdentityV1,
        permissions: UInt64? = nil,
        owner: UInt64? = nil,
        group: UInt64? = nil,
        flags: UInt64? = nil
    ) -> ProjectFileWriteRecoveryIdentityV1 {
        ProjectFileWriteRecoveryIdentityV1(
            device: identity.device, inode: identity.inode,
            generation: identity.generation, kind: identity.kind,
            linkCount: identity.linkCount,
            owner: owner ?? identity.owner,
            group: group ?? identity.group,
            permissions: permissions ?? identity.permissions,
            flags: flags ?? identity.flags)
    }

    private static func identity(inode: UInt64,
                                 kind: ProjectFileWriteRecoveryObjectKind,
                                 permissions: UInt64,
                                 links: UInt64 = 1)
        -> ProjectFileWriteRecoveryIdentityV1 {
        ProjectFileWriteRecoveryIdentityV1(
            device: device, inode: inode, generation: 7, kind: kind,
            linkCount: links, owner: 501, group: 20,
            permissions: permissions, flags: 0)
    }

    private static func copy(_ object: ProjectFileWriteRecoveryObject,
                             leaf: String) -> ProjectFileWriteRecoveryCopyV1 {
        ProjectFileWriteRecoveryCopyV1(
            identity: object.identity, leaf: leaf,
            payload: ProjectFileWriteRecoveryPayloadLinkV1(
                byteCount: UInt64(object.bytes.count), sha256: hexSHA256(object.bytes)))
    }

    private static func recordLink(_ object: ProjectFileWriteRecoveryObject,
                                   leaf: String) -> ProjectFileWriteRecoveryRecordLinkV1 {
        ProjectFileWriteRecoveryRecordLinkV1(
            identity: object.identity, leaf: leaf, sha256: hexSHA256(object.bytes))
    }
}

private struct TestStageReadyLinksV1: Codable, Equatable {
    let anchor: ProjectFileWriteRecoveryRecordLinkV1
    let namespaceReady: ProjectFileWriteRecoveryRecordLinkV1
}

private struct TestStageV1: Codable, Equatable {
    let identity: ProjectFileWriteRecoveryIdentityV1
    let leaf: String
    let payload: ProjectFileWriteRecoveryPayloadLinkV1
    let sourceContract: ProjectFileWriteRecoveryPayloadLinkV1
}

private struct TestStageReadySyncV1: Codable, Equatable {
    let stageFileSynced: Bool
    let transactionDirectorySynced: Bool
    let projectRootSynced: Bool
}

private struct TestStageReadyV1: Codable, Equatable {
    let schemaVersion: UInt64
    let recordKind: String
    let transaction: ProjectFileWriteRecoveryTransactionV1
    let slot: ProjectFileWriteRecoverySlotV1
    let recordLinks: TestStageReadyLinksV1
    let project: ProjectFileWriteRecoveryProjectV1
    let stage: TestStageV1
    let syncEvidence: TestStageReadySyncV1
}

private struct TestVerifiedLinksV1: Codable, Equatable {
    let anchor: ProjectFileWriteRecoveryRecordLinkV1
    let namespaceReady: ProjectFileWriteRecoveryRecordLinkV1
    let stageReady: ProjectFileWriteRecoveryRecordLinkV1
}

private struct TestVerifiedEndpointV1: Codable, Equatable {
    let identity: ProjectFileWriteRecoveryIdentityV1
    let payload: ProjectFileWriteRecoveryPayloadLinkV1
    let sourceContract: ProjectFileWriteRecoveryPayloadLinkV1
}

private struct TestVerifiedSourceV1: Codable, Equatable {
    let committed: TestVerifiedEndpointV1
    let displaced: TestVerifiedEndpointV1
    let parentIdentity: ProjectFileWriteRecoveryIdentityV1
}

private struct TestVerifiedSyncV1: Codable, Equatable {
    let sourceFileSynced: Bool
    let sourceParentSynced: Bool
    let stageFileSynced: Bool
    let transactionDirectorySynced: Bool
    let projectRootSynced: Bool
}

private struct TestVerifiedV1: Codable, Equatable {
    let schemaVersion: UInt64
    let recordKind: String
    let cleanupPolicyVersion: UInt64
    let transaction: ProjectFileWriteRecoveryTransactionV1
    let slot: ProjectFileWriteRecoverySlotV1
    let copies: ProjectFileWriteRecoveryCopiesV1
    let recordLinks: TestVerifiedLinksV1
    let project: ProjectFileWriteRecoveryProjectV1
    let source: TestVerifiedSourceV1
    let stage: TestStageV1
    let syncEvidence: TestVerifiedSyncV1
}

private func canonicalJSON<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
}

private func hexSHA256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

extension ProjectFileWriteRecoveryRecordsTests {
    func testT6FinalizationPendingAndCompletedBindExactPredecessorAndVerifiedProof() throws {
        let fixture = try RecoveryRecordFixture()
        let profile = fixture.slot.recoveryRootIdentity
        let pendingBytes = try ProjectFileWriteFinalizationCodec.pending(
            verified: fixture.verified, profileIdentity: profile, predecessor: nil)
        let pending = ProjectFileWriteRecoveryObject(
            identity: fixture.identity(fixture.verified.identity, inode: 90), bytes: pendingBytes)
        let value = try ProjectFileWriteFinalizationCodec.decode(pendingBytes)
        XCTAssertEqual(value.state, .pending)
        XCTAssertEqual(value.generation, 1)
        XCTAssertNil(value.predecessor)
        XCTAssertEqual(value.verified.bytes, fixture.verified.bytes)
        XCTAssertEqual(value.verified.identity, fixture.verified.identity)
        let completeBytes = try ProjectFileWriteFinalizationCodec.completed(pending: pending)
        let complete = try ProjectFileWriteFinalizationCodec.decode(completeBytes)
        XCTAssertEqual(complete.state, .completed)
        XCTAssertEqual(complete.generation, 2)
        XCTAssertEqual(complete.predecessor?.identity, pending.identity)
        XCTAssertEqual(complete.predecessor?.sha256, hexSHA256(pendingBytes))
        XCTAssertEqual(complete.verified, value.verified)
        XCTAssertEqual(complete.profileIdentity, profile)
        XCTAssertNotEqual(complete.publicationID, value.publicationID)
        let completedObject = ProjectFileWriteRecoveryObject(identity: pending.identity, bytes: completeBytes)
        XCTAssertThrowsError(try ProjectFileWriteFinalizationCodec.completed(pending: completedObject))
        XCTAssertThrowsError(try ProjectFileWriteFinalizationCodec.pending(
            verified: fixture.verified, profileIdentity: profile, predecessor: pending))
    }

    func testT6FinalizationCodecRejectsMalformedUnknownAndOversizedState() throws {
        let fixture = try RecoveryRecordFixture()
        let bytes = try ProjectFileWriteFinalizationCodec.pending(
            verified: fixture.verified, profileIdentity: fixture.slot.recoveryRootIdentity, predecessor: nil)
        let text = try XCTUnwrap(String(data: bytes, encoding: .utf8))
        let malformed = [
            " " + text,
            text.replacingOccurrences(of: "{", with: "{\"unknown\":0,", range: text.startIndex..<text.index(after: text.startIndex)),
            text.replacingOccurrences(of: "\"generation\":1", with: "\"generation\":0"),
            text.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":2"),
            text.replacingOccurrences(of: "\"state\":\"pending\"", with: "\"state\":\"unknown\""),
            text.replacingOccurrences(of: "\"generation\":1", with: "\"generation\":1,\"generation\":1"),
        ]
        for changed in malformed {
            XCTAssertNotEqual(changed, text)
            XCTAssertThrowsError(try ProjectFileWriteFinalizationCodec.decode(Data(changed.utf8)))
        }
        XCTAssertThrowsError(try ProjectFileWriteFinalizationCodec.decode(Data(count: 16_385)))
        XCTAssertThrowsError(try ProjectFileWriteFinalizationCodec.decode(Data((String(repeating: "[", count: 100) + "0" + String(repeating: "]", count: 100)).utf8)))
        let oversized = ProjectFileWriteRecoveryObject(identity: fixture.verified.identity, bytes: Data(count: 8_193))
        XCTAssertThrowsError(try ProjectFileWriteFinalizationCodec.pending(
            verified: oversized, profileIdentity: fixture.slot.recoveryRootIdentity, predecessor: nil))
    }

    func testT6FinalizationRejectsForeignProfileAndInvalidOriginalRecordIdentity() throws {
        let fixture = try RecoveryRecordFixture()
        let pendingBytes = try ProjectFileWriteFinalizationCodec.pending(
            verified: fixture.verified, profileIdentity: fixture.slot.recoveryRootIdentity, predecessor: nil)
        let pending = ProjectFileWriteRecoveryObject(identity: fixture.verified.identity, bytes: pendingBytes)
        let complete = ProjectFileWriteRecoveryObject(identity: fixture.verified.identity,
            bytes: try ProjectFileWriteFinalizationCodec.completed(pending: pending))
        XCTAssertThrowsError(try ProjectFileWriteFinalizationCodec.pending(verified: fixture.verified,
            profileIdentity: fixture.identity(fixture.slot.recoveryRootIdentity, inode: 99), predecessor: complete))
        let wrongType = ProjectFileWriteRecoveryObject(identity: fixture.slot.activeIdentity, bytes: fixture.verified.bytes)
        XCTAssertThrowsError(try ProjectFileWriteFinalizationCodec.pending(verified: wrongType,
            profileIdentity: fixture.slot.recoveryRootIdentity, predecessor: nil))
    }
}
extension ProjectFileWriteRecoveryRecordsTests {
    func testT6MaximumWidthEnvelopeFitsLegacyVerifiedAndFrozenArtifactQuota() throws {
        // Deliberately wider than any valid identity: every numeric field gets
        // twenty decimal digits. This is an encoding upper bound, not evidence
        // that synthetic identities or arbitrary Verified bytes are admissible.
        let widest = ProjectFileWriteRecoveryIdentityV1(device: .max, inode: .max,
            generation: .max, kind: .directory, linkCount: .max, owner: .max,
            group: .max, permissions: .max, flags: .max)
        let value = ProjectFileWriteFinalizationRecord(schemaVersion: 1, recordKind: "finalization",
            generation: .max, publicationID: "ffffffff-ffff-ffff-ffff-ffffffffffff", profileIdentity: widest,
            predecessor: .init(identity: widest, leaf: ProjectFileWriteFinalizationCodec.currentLeaf,
                sha256: String(repeating: "f", count: 64)), state: .completed,
            verified: .init(identity: widest, sha256: String(repeating: "f", count: 64),
                bytes: Data(repeating: 0xff, count: 8_192)))
        let encoded = try canonicalJSON(value)
        XCTAssertLessThanOrEqual(encoded.count, ProjectFileWriteFinalizationCodec.maximumRecordByteCount)
        XCTAssertThrowsError(try ProjectFileWriteFinalizationCodec.decode(encoded),
            "Encoding capacity must not imply semantic acceptance")
        // Recognized durable artifacts, not process RSS: two app copies and
        // one stage, maximum legal canonical contract, four legacy records,
        // and both simultaneously present publication records.
        let maximumArtifacts = 3 * 1_048_576 + 291_603 + 4 * 8_192 + 2 * 16_384
        XCTAssertEqual(maximumArtifacts, 3_502_867)
        XCTAssertLessThanOrEqual(maximumArtifacts, 3_571_712)
        // Encoding/decoding a valid finalization retains only bounded metadata;
        // it contains no additional baseline/proposal storage.
        let fixture = try RecoveryRecordFixture()
        let pending = try ProjectFileWriteFinalizationCodec.pending(verified: fixture.verified,
            profileIdentity: fixture.slot.recoveryRootIdentity, predecessor: nil)
        let decoded = try ProjectFileWriteFinalizationCodec.decode(pending)
        XCTAssertEqual(decoded.verified.bytes, fixture.verified.bytes)
        XCTAssertLessThanOrEqual(decoded.verified.bytes.count, 8_192)
    }
}

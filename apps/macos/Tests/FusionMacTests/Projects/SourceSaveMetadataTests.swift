import Darwin
import Foundation
import XCTest

@_silgen_name("mbr_uid_to_uuid")
private func fixtureUIDToUUID(_ uid: uid_t, _ bytes: UnsafeMutablePointer<UInt8>) -> Int32

@_silgen_name("mbr_gid_to_uuid")
private func fixtureGIDToUUID(_ gid: gid_t, _ bytes: UnsafeMutablePointer<UInt8>) -> Int32

/// Test-only observations for preparing an owned staging file. These tests do
/// not select a production writer or claim sandbox, durability, CAS, or Save
/// support.
final class SourceSaveMetadataTests: XCTestCase {
    func testCopiesBoundedXattrsAndOrdinaryModesWithoutChangingSource() throws {
        for mode: mode_t in [0o644, 0o755] {
            let fixture = try MetadataFixture(sourceMode: mode)
            defer { XCTAssertNoThrow(try fixture.cleanup()) }
            try fixture.assertLocalAPFS()

            do {
                try fixture.setXattr(.source, name: MetadataNames.quarantine,
                    value: Data("0081;fixture;Fusion;synthetic".utf8))
                try fixture.setXattr(.source, name: MetadataNames.finderInfo,
                    value: Data("TEXTttxt".utf8) + Data(repeating: 0, count: 24))
                try fixture.setXattr(.source, name: MetadataNames.custom,
                    value: Data([0x00, 0xFF, 0x41]))
                try fixture.setXattr(.stage, name: MetadataNames.stageOnly,
                    value: Data("remove-me".utf8))
            } catch let error as MetadataProbeError where error.isUnsupportedSetup {
                recordMetadataOutcome("S0C_XATTRS=unsupported")
                throw XCTSkip("Local APFS xattr fixture setup was unavailable")
            }

            let sourceBefore = try fixture.observation(.source, allowResourceFork: true)
            let proposal = Data("replacement payload\n".utf8)
            do {
                try MetadataPreparer.prepare(
                    sourceFD: fixture.sourceFD,
                    stageFD: fixture.stageFD,
                    proposedBytes: proposal
                )
            } catch let error as MetadataProbeError where error.isUnsupportedSetup {
                XCTAssertEqual(try fixture.observation(.source, allowResourceFork: true), sourceBefore)
                recordMetadataOutcome("S0C_XATTR_COPY=unsupported")
                throw XCTSkip("This host could not reproduce the bounded xattr fixture")
            }

            XCTAssertEqual(try fixture.observation(.source, allowResourceFork: true), sourceBefore)
            XCTAssertEqual(try readBoundedFile(fixture.stageFD), proposal)
            XCTAssertEqual(try metadataSnapshot(fixture.stageFD, allowResourceFork: true), sourceBefore.metadata)
            XCTAssertNil(try readOneXattr(fixture.stageFD, name: MetadataNames.stageOnly))
        }
        recordMetadataOutcome("S0C_XATTRS=exact-copy")
        recordMetadataOutcome("S0C_MODES=0644,0755")
    }

    func testAbsentACLRemovesPreexistingStageACL() throws {
        let fixture = try MetadataFixture()
        defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()

        XCTAssertEqual(try aclSnapshot(fixture.sourceFD), .absent)
        let absenceRepresentation = try aclAbsenceRepresentation(fixture.sourceFD)
        recordMetadataOutcome("S0C_ACL_ABSENCE=\(absenceRepresentation)")
        let sourceBeforeSetup = try fixture.observation(.source, allowResourceFork: true)
        let stageBeforeSetup = try fixture.observation(.stage, allowResourceFork: true)

        do {
            try installFixtureACL(fixture.stageFD, entryCount: 1, includeGlobalFlag: false)
        } catch let error as MetadataProbeError where error.isUnsupportedSetup {
            recordMetadataOutcome("S0C_ACL_SETUP=\(error.outcomeCode)")
            XCTAssertEqual(try fixture.observation(.source, allowResourceFork: true), sourceBeforeSetup)
            recordMetadataOutcome(
                "S0C_ACL_SETUP_STAGE=\(observationOutcome(try? fixture.observation(.stage, allowResourceFork: true), stageBeforeSetup))"
            )
            throw XCTSkip("Local APFS ACL fixture setup was unavailable")
        }

        guard case .present = try aclSnapshot(fixture.stageFD) else {
            XCTFail("The prepopulated fixture ACL was not observable")
            return
        }
        let sourceBefore = try fixture.observation(.source, allowResourceFork: true)
        let stageBeforeClear = try fixture.observation(.stage, allowResourceFork: true)

        do {
            try MetadataPreparer.prepare(
                sourceFD: fixture.sourceFD,
                stageFD: fixture.stageFD,
                proposedBytes: Data("proposal".utf8)
            )
        } catch let error as MetadataProbeError where error.isUnsupportedSetup {
            XCTAssertEqual(try fixture.observation(.source, allowResourceFork: true), sourceBefore)
            recordMetadataOutcome("S0C_ACL_CLEAR=\(error.outcomeCode)")
            recordMetadataOutcome(
                "S0C_ACL_CLEAR_STAGE=\(observationOutcome(try? fixture.observation(.stage, allowResourceFork: true), stageBeforeClear))"
            )
            throw XCTSkip("This host did not support clearing an extended ACL through an empty ACL")
        }

        XCTAssertEqual(try aclSnapshot(fixture.stageFD), .absent)
        XCTAssertEqual(try fixture.observation(.source, allowResourceFork: true), sourceBefore)
        recordMetadataOutcome("S0C_ACL_ABSENCE=empty-acl-clears")
    }

    func testACLTargetValidatorIsDiagnosticAndDoesNotGateSetGet() throws {
        let fixture = try MetadataFixture()
        defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let sourceBefore = try fixture.observation(.source, allowResourceFork: true)
        let stageBefore = try fixture.observation(.stage, allowResourceFork: true)
        guard let acl = acl_init(0) else { throw MetadataProbeError.system(errno) }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard let validationCopy = acl_dup(acl) else { throw MetadataProbeError.system(errno) }
        defer { acl_free(UnsafeMutableRawPointer(validationCopy)) }
        XCTAssertEqual(acl_valid(validationCopy), 0)

        errno = 0
        let result = acl_valid_fd_np(fixture.stageFD, ACL_TYPE_EXTENDED, acl)
        let code = errno
        if result == 0 {
            recordMetadataOutcome("S0C_ACL_TARGET_VALIDATOR=returned-0")
        } else {
            XCTAssertEqual(result, -1)
            XCTAssertNotEqual(code, 0)
            recordMetadataOutcome("S0C_ACL_TARGET_VALIDATOR=returned--1-errno-\(code)")
        }
        XCTAssertEqual(try fixture.observation(.source, allowResourceFork: true), sourceBefore)
        XCTAssertEqual(try fixture.observation(.stage, allowResourceFork: true), stageBefore)
    }

    func testOrderedExtendedACLRoundTripsThroughNativeExport() throws {
        let fixture = try MetadataFixture()
        defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let sourceBeforeSetup = try fixture.observation(.source, allowResourceFork: true)
        let stageBeforeSetup = try fixture.observation(.stage, allowResourceFork: true)

        let expected: ACLSnapshot
        do {
            expected = try installFixtureACL(
                fixture.sourceFD,
                entryCount: 2,
                includeGlobalFlag: false
            )
        } catch let error as MetadataProbeError where error.isUnsupportedSetup {
            recordMetadataOutcome("S0C_ACL_ORDERED=\(error.outcomeCode)")
            XCTAssertEqual(try fixture.observation(.stage, allowResourceFork: true), stageBeforeSetup)
            recordMetadataOutcome(
                "S0C_ACL_ORDERED_SOURCE=\(observationOutcome(try? fixture.observation(.source, allowResourceFork: true), sourceBeforeSetup))"
            )
            throw XCTSkip("Local APFS ordered ACL fixture setup was unavailable")
        }

        let sourceBefore = try fixture.observation(.source, allowResourceFork: true)
        guard case .present(let external, let entries, let globalFlags) = sourceBefore.metadata.acl else {
            XCTFail("The source fixture ACL was not observable")
            return
        }
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.map(\.tag), [Int32(ACL_EXTENDED_DENY.rawValue), Int32(ACL_EXTENDED_ALLOW.rawValue)])
        XCTAssertEqual(entries.map(\.qualifier.count), [MemoryLayout<uuid_t>.size, MemoryLayout<uuid_t>.size])
        XCTAssertEqual(entries[0].permissions & UInt64(ACL_WRITE_DATA.rawValue), UInt64(ACL_WRITE_DATA.rawValue))
        XCTAssertEqual(entries[1].permissions & UInt64(ACL_READ_DATA.rawValue), UInt64(ACL_READ_DATA.rawValue))
        XCTAssertFalse(external.isEmpty)
        XCTAssertEqual(globalFlags, 0)
        XCTAssertEqual(sourceBefore.metadata.acl.semantics, expected.semantics)
        recordACLExternalOutcome("S0C_ACL_ORDERED_SOURCE_EXPORT", expected, sourceBefore.metadata.acl)

        do {
            try MetadataPreparer.prepare(
                sourceFD: fixture.sourceFD,
                stageFD: fixture.stageFD,
                proposedBytes: Data("proposal".utf8)
            )
        } catch let error as MetadataProbeError where error.isUnsupportedSetup {
            XCTAssertEqual(try fixture.observation(.source, allowResourceFork: true), sourceBefore)
            recordMetadataOutcome("S0C_ACL_COPY=\(error.outcomeCode)")
            throw XCTSkip("This host could not validate and apply the exported fixture ACL")
        }

        let stagedACL = try aclSnapshot(fixture.stageFD)
        XCTAssertEqual(stagedACL.semantics, sourceBefore.metadata.acl.semantics)
        recordACLExternalOutcome("S0C_ACL_ORDERED_STAGE_EXPORT", sourceBefore.metadata.acl, stagedACL)
        XCTAssertEqual(try fixture.observation(.source, allowResourceFork: true), sourceBefore)
        recordMetadataOutcome("S0C_ACL_ORDERED=native-export-roundtrip")
    }

    func testNonemptyEntryAndGlobalFlagsCopyFromSourceToStage() throws {
        let fixture = try MetadataFixture()
        defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let sourceBeforeSetup = try fixture.observation(.source, allowResourceFork: true)
        let stageBeforeSetup = try fixture.observation(.stage, allowResourceFork: true)

        let expected: ACLSnapshot
        do {
            expected = try installFixtureACL(
                fixture.sourceFD,
                entryCount: 2,
                includeGlobalFlag: true,
                includeEntryFlag: true
            )
        } catch let error as MetadataProbeError where error.isUnsupportedSetup {
            XCTAssertEqual(try fixture.observation(.stage, allowResourceFork: true), stageBeforeSetup)
            recordMetadataOutcome("S0C_ACL_FLAGGED_SOURCE=\(error.outcomeCode)")
            recordMetadataOutcome(
                "S0C_ACL_FLAGGED_SOURCE_STATE=\(observationOutcome(try? fixture.observation(.source, allowResourceFork: true), sourceBeforeSetup))"
            )
            throw XCTSkip("This host did not accept the nonempty flagged source ACL")
        }

        let sourceWithFlags = try fixture.observation(.source, allowResourceFork: true)
        guard case .present(_, let entries, let globalFlags) = sourceWithFlags.metadata.acl,
              entries.count == 2 else {
            XCTFail("The nonempty flagged source ACL was not returned")
            return
        }
        XCTAssertNotEqual(entries[0].flags & UInt32(ACL_ENTRY_INHERITED.rawValue), 0)
        XCTAssertNotEqual(globalFlags & UInt32(ACL_FLAG_NO_INHERIT.rawValue), 0)
        XCTAssertEqual(sourceWithFlags.metadata.acl.semantics, expected.semantics)
        recordACLExternalOutcome("S0C_ACL_FLAGGED_SOURCE_EXPORT", expected, sourceWithFlags.metadata.acl)
        let stageBeforeCopy = try fixture.observation(.stage, allowResourceFork: true)

        do {
            try MetadataPreparer.prepare(
                sourceFD: fixture.sourceFD,
                stageFD: fixture.stageFD,
                proposedBytes: Data("flagged proposal".utf8)
            )
        } catch let error as MetadataProbeError where error.isUnsupportedSetup {
            XCTAssertEqual(try fixture.observation(.source, allowResourceFork: true), sourceWithFlags)
            recordMetadataOutcome("S0C_ACL_FLAGGED_COPY=\(error.outcomeCode)")
            recordMetadataOutcome(
                "S0C_ACL_FLAGGED_STAGE=\(observationOutcome(try? fixture.observation(.stage, allowResourceFork: true), stageBeforeCopy))"
            )
            throw XCTSkip("This host did not copy the nonempty flagged ACL")
        }

        let stagedACL = try aclSnapshot(fixture.stageFD)
        XCTAssertEqual(stagedACL.semantics, sourceWithFlags.metadata.acl.semantics)
        recordACLExternalOutcome("S0C_ACL_FLAGGED_STAGE_EXPORT", sourceWithFlags.metadata.acl, stagedACL)
        XCTAssertEqual(try fixture.observation(.source, allowResourceFork: true), sourceWithFlags)
        recordMetadataOutcome("S0C_ACL_FLAGGED_COPY=actual-source-stage-roundtrip")
    }

    func testEntryFlagRoundTripsThroughActualSetAndGet() throws {
        let fixture = try MetadataFixture()
        defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let sourceBefore = try fixture.observation(.source, allowResourceFork: true)
        let stageBefore = try fixture.observation(.stage, allowResourceFork: true)

        let expected: ACLSnapshot
        do {
            expected = try installFixtureACL(
                fixture.stageFD,
                entryCount: 1,
                includeGlobalFlag: false,
                includeEntryFlag: true
            )
        } catch let error as MetadataProbeError where error.isUnsupportedSetup {
            XCTAssertEqual(try fixture.observation(.source, allowResourceFork: true), sourceBefore)
            recordMetadataOutcome("S0C_ACL_ENTRY_FLAG=\(error.outcomeCode)")
            recordMetadataOutcome(
                "S0C_ACL_ENTRY_FLAG_STAGE=\(observationOutcome(try? fixture.observation(.stage, allowResourceFork: true), stageBefore))"
            )
            throw XCTSkip("This host did not accept the fixture entry flag")
        }

        let actual = try aclSnapshot(fixture.stageFD)
        XCTAssertEqual(actual.semantics, expected.semantics)
        guard case .present(_, let entries, _) = actual, let first = entries.first else {
            XCTFail("The entry-flag ACL was not returned")
            return
        }
        XCTAssertNotEqual(first.flags & UInt32(ACL_ENTRY_INHERITED.rawValue), 0)
        recordACLExternalOutcome("S0C_ACL_ENTRY_FLAG_EXPORT", expected, actual)
        XCTAssertEqual(try fixture.observation(.source, allowResourceFork: true), sourceBefore)
        recordMetadataOutcome("S0C_ACL_ENTRY_FLAG=actual-set-get-roundtrip")
    }

    func testZeroEntryGlobalACLFlagIsNotCollapsedIntoAbsenceWhenSupported() throws {
        let fixture = try MetadataFixture()
        defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let sourceBefore = try fixture.observation(.source, allowResourceFork: true)
        let stageBefore = try fixture.observation(.stage, allowResourceFork: true)

        let expected: ACLSnapshot
        do {
            expected = try installFixtureACL(fixture.stageFD, entryCount: 0, includeGlobalFlag: true)
        } catch let error as MetadataProbeError where error.isUnsupportedSetup {
            recordMetadataOutcome("S0C_ZERO_ENTRY_ACL_FLAG=\(error.outcomeCode)")
            XCTAssertEqual(try fixture.observation(.source, allowResourceFork: true), sourceBefore)
            recordMetadataOutcome(
                "S0C_ZERO_ENTRY_ACL_FLAG_STAGE=\(observationOutcome(try? fixture.observation(.stage, allowResourceFork: true), stageBefore))"
            )
            throw XCTSkip("This host did not accept a zero-entry ACL carrying a global flag")
        }
        guard case .present(_, let expectedEntries, let expectedFlags) = expected else {
            XCTFail("The in-memory zero-entry global ACL was not constructed")
            return
        }
        XCTAssertTrue(expectedEntries.isEmpty)
        XCTAssertNotEqual(expectedFlags & UInt32(ACL_FLAG_NO_INHERIT.rawValue), 0)
        let actual = try aclSnapshot(fixture.stageFD)
        if actual == .absent {
            XCTAssertEqual(try fixture.observation(.source, allowResourceFork: true), sourceBefore)
            recordMetadataOutcome("S0C_ZERO_ENTRY_ACL_FLAG=set-accepted-get-absent")
            recordMetadataOutcome(
                "S0C_ZERO_ENTRY_ACL_FLAG_STAGE=\(observationOutcome(try? fixture.observation(.stage, allowResourceFork: true), stageBefore))"
            )
            throw XCTSkip("The kernel accepted but did not retain the zero-entry global-flag ACL")
        }
        guard case .present(_, let entries, let flags) = actual else {
            XCTFail("A zero-entry ACL with a global flag must not be reported as absent")
            return
        }
        XCTAssertTrue(entries.isEmpty)
        XCTAssertNotEqual(flags & UInt32(ACL_FLAG_NO_INHERIT.rawValue), 0)
        XCTAssertEqual(actual.semantics, expected.semantics)
        recordACLExternalOutcome("S0C_ZERO_ENTRY_ACL_FLAG_EXPORT", expected, actual)
        XCTAssertEqual(try fixture.observation(.source, allowResourceFork: true), sourceBefore)
        recordMetadataOutcome("S0C_ZERO_ENTRY_ACL_FLAG=actual-set-get-present")
    }

    func testAliasedSourceAndStageAreRejectedBeforeWriting() throws {
        let fixture = try MetadataFixture()
        defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let sourceBefore = try fixture.observation(.source, allowResourceFork: true)

        XCTAssertThrowsError(try MetadataPreparer.prepare(
            sourceFD: fixture.sourceFD,
            stageFD: fixture.sourceFD,
            proposedBytes: Data("must-not-be-written".utf8)
        )) { error in
            XCTAssertEqual(error as? MetadataProbeError, .sourcePolicy)
        }
        XCTAssertEqual(try fixture.observation(.source, allowResourceFork: true), sourceBefore)
        recordMetadataOutcome("S0C_ALIAS=refused-before-write")
    }

    func testPresentResourceForkIsRejectedBeforeEitherFileChanges() throws {
        let fixture = try MetadataFixture()
        defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()

        do {
            try fixture.setXattr(.source, name: MetadataNames.resourceFork,
                value: Data("synthetic-resource-fork".utf8))
        } catch let error as MetadataProbeError where error.isUnsupportedSetup {
            recordMetadataOutcome("S0C_RESOURCE_FORK=unsupported-setup")
            throw XCTSkip("Local APFS resource-fork fixture setup was unavailable")
        }

        let sourceBefore = try fixture.observation(.source, allowResourceFork: true)
        let stageBefore = try fixture.observation(.stage, allowResourceFork: true)
        XCTAssertThrowsError(try MetadataPreparer.prepare(
            sourceFD: fixture.sourceFD,
            stageFD: fixture.stageFD,
            proposedBytes: Data("must-not-be-written".utf8)
        )) { error in
            XCTAssertEqual(error as? MetadataProbeError, .resourceForkPresent)
        }
        XCTAssertEqual(try fixture.observation(.source, allowResourceFork: true), sourceBefore)
        XCTAssertEqual(try fixture.observation(.stage, allowResourceFork: true), stageBefore)
        recordMetadataOutcome("S0C_RESOURCE_FORK=rejected-before-stage-write")
    }

    func testNonzeroFileFlagIsRejectedAndCleanupTargetsExactFixture() throws {
        let fixture = try MetadataFixture()
        defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()

        do {
            try fixture.setSourceFlags(UInt32(UF_NODUMP))
        } catch let error as MetadataProbeError where error.isUnsupportedSetup {
            recordMetadataOutcome("S0C_FILE_FLAGS=unsupported-setup")
            throw XCTSkip("Local APFS UF_NODUMP fixture setup was unavailable")
        }

        let sourceBefore = try fixture.observation(.source, allowResourceFork: true, allowFlags: true)
        let stageBefore = try fixture.observation(.stage, allowResourceFork: true)
        XCTAssertEqual(sourceBefore.metadata.flags & UInt32(UF_NODUMP), UInt32(UF_NODUMP))
        XCTAssertThrowsError(try MetadataPreparer.prepare(
            sourceFD: fixture.sourceFD,
            stageFD: fixture.stageFD,
            proposedBytes: Data("must-not-be-written".utf8)
        )) { error in
            XCTAssertEqual(error as? MetadataProbeError, .fileFlagsPresent)
        }
        XCTAssertEqual(
            try fixture.observation(.source, allowResourceFork: true, allowFlags: true),
            sourceBefore
        )
        XCTAssertEqual(try fixture.observation(.stage, allowResourceFork: true), stageBefore)
        recordMetadataOutcome("S0C_FILE_FLAGS=uf-nodump-rejected")
    }

    func testInjectedXattrCapsRejectBeforeValueAllocation() throws {
        let oversizedList = InjectedXattrSource(list: Data(repeating: 0x61, count: MetadataLimits.listBytes + 1))
        XCTAssertThrowsError(try readBoundedXattrs(oversizedList.source())) { error in
            XCTAssertEqual(error as? MetadataProbeError, .xattrListLimit)
        }
        XCTAssertEqual(oversizedList.listReads, 0)
        XCTAssertEqual(oversizedList.valueReads, 0)

        let tooManyNames = InjectedXattrSource(
            names: (0...MetadataLimits.nameCount).map { Data("fixture.\($0)".utf8) },
            values: [:]
        )
        XCTAssertThrowsError(try readBoundedXattrs(tooManyNames.source())) { error in
            XCTAssertEqual(error as? MetadataProbeError, .xattrNameCount)
        }
        XCTAssertEqual(tooManyNames.listReads, 1)
        XCTAssertEqual(tooManyNames.valueReads, 0)

        let oversizedName = InjectedXattrSource(
            names: [Data(repeating: 0x61, count: MetadataLimits.nameBytes + 1)],
            values: [:]
        )
        XCTAssertThrowsError(try readBoundedXattrs(oversizedName.source())) { error in
            XCTAssertEqual(error as? MetadataProbeError, .xattrNameInvalid)
        }
        XCTAssertEqual(oversizedName.valueReads, 0)

        let emptyName = InjectedXattrSource(list: Data([0]))
        XCTAssertThrowsError(try readBoundedXattrs(emptyName.source())) { error in
            XCTAssertEqual(error as? MetadataProbeError, .xattrNameInvalid)
        }
        XCTAssertEqual(emptyName.valueReads, 0)

        let duplicateName = InjectedXattrSource(
            names: [Data("fixture.same".utf8), Data("fixture.same".utf8)],
            values: [:]
        )
        XCTAssertThrowsError(try readBoundedXattrs(duplicateName.source())) { error in
            XCTAssertEqual(error as? MetadataProbeError, .xattrNameInvalid)
        }
        XCTAssertEqual(duplicateName.valueReads, 0)

        let unterminated = InjectedXattrSource(list: Data("fixture.unterminated".utf8))
        XCTAssertThrowsError(try readBoundedXattrs(unterminated.source())) { error in
            XCTAssertEqual(error as? MetadataProbeError, .xattrNameInvalid)
        }
        XCTAssertEqual(unterminated.valueReads, 0)

        let oversizedValue = InjectedXattrSource(
            names: [Data("fixture.large".utf8)],
            values: [Data("fixture.large".utf8): Data(repeating: 0x41, count: MetadataLimits.valueBytes + 1)]
        )
        XCTAssertThrowsError(try readBoundedXattrs(oversizedValue.source())) { error in
            XCTAssertEqual(error as? MetadataProbeError, .xattrValueLimit)
        }
        XCTAssertEqual(oversizedValue.valueReads, 0)

        let aggregate = InjectedXattrSource(
            names: (0..<5).map { Data("fixture.\($0)".utf8) },
            values: Dictionary(uniqueKeysWithValues: (0..<5).map {
                (Data("fixture.\($0)".utf8), Data(repeating: UInt8($0), count: 60 * 1024))
            })
        )
        XCTAssertThrowsError(try readBoundedXattrs(aggregate.source())) { error in
            XCTAssertEqual(error as? MetadataProbeError, .xattrAggregateLimit)
        }
        XCTAssertEqual(aggregate.valueReads, 0)

        let compressed = InjectedXattrSource(
            names: [MetadataNames.compressedData],
            values: [MetadataNames.compressedData: Data()]
        )
        XCTAssertThrowsError(try readBoundedXattrs(compressed.source())) { error in
            XCTAssertEqual(error as? MetadataProbeError, .protectedXattrPresent)
        }
        XCTAssertEqual(compressed.valueReads, 0)
        recordMetadataOutcome("S0C_INJECTED_CAPS=list-name-value-aggregate-rejected")
    }

    func testInjectedMetadataChangesAreRejectedWithoutGrowthRetry() throws {
        let listGrowth = InjectedXattrSource(
            names: [Data("fixture.one".utf8)],
            values: [Data("fixture.one".utf8): Data([1])]
        )
        listGrowth.listSizes = [listGrowth.encodedList.count, listGrowth.encodedList.count + 1]
        XCTAssertThrowsError(try readBoundedXattrs(listGrowth.source())) { error in
            XCTAssertEqual(error as? MetadataProbeError, .xattrChanged)
        }
        XCTAssertEqual(listGrowth.listReads, 1)
        XCTAssertEqual(listGrowth.valueReads, 0)

        let valueGrowth = InjectedXattrSource(
            names: [Data("fixture.one".utf8)],
            values: [Data("fixture.one".utf8): Data([1])]
        )
        valueGrowth.valueSizes[Data("fixture.one".utf8)] = [1, 2]
        XCTAssertThrowsError(try readBoundedXattrs(valueGrowth.source())) { error in
            XCTAssertEqual(error as? MetadataProbeError, .xattrChanged)
        }
        XCTAssertEqual(valueGrowth.valueReads, 1)
        XCTAssertEqual(valueGrowth.valueSizeQueries[Data("fixture.one".utf8)], 2)
        recordMetadataOutcome("S0C_INJECTED_GROWTH=rejected-without-retry")
    }
}

private enum MetadataLimits {
    static let fileBytes = 1 * 1024 * 1024
    static let aclBytes = 64 * 1024
    static let aclEntries = Int(ACL_MAX_ENTRIES)
    static let listBytes = 8 * 1024
    static let nameCount = 64
    static let nameBytes = Int(XATTR_MAXNAMELEN)
    static let valueBytes = 64 * 1024
    static let aggregateBytes = 256 * 1024
}

private enum MetadataNames {
    static let quarantine = Data("com.apple.quarantine".utf8)
    static let finderInfo = Data("com.apple.FinderInfo".utf8)
    static let resourceFork = Data("com.apple.ResourceFork".utf8)
    static let compressedData = Data("com.apple.decmpfs".utf8)
    static let custom = Data("com.openai.fusion.fixture".utf8)
    static let stageOnly = Data("com.openai.fusion.stage-only".utf8)
}

private enum MetadataProbeError: Error, Equatable {
    enum Operation: String, Equatable {
        case aclRead
        case aclTargetDiagnostic
        case aclSet
        case principalLookup
    }

    case invalidFixture
    case sourcePolicy
    case fileFlagsPresent
    case resourceForkPresent
    case protectedXattrPresent
    case fileLimit
    case aclLimit
    case aclInvalid
    case xattrListLimit
    case xattrNameInvalid
    case xattrNameCount
    case xattrValueLimit
    case xattrAggregateLimit
    case xattrChanged
    case verificationFailed
    case unsupported(Operation, Int32)
    case system(Int32)

    var isUnsupportedSetup: Bool {
        switch self {
        case .unsupported(_, let code), .system(let code):
            return code == ENOTSUP || code == EOPNOTSUPP || code == EPERM || code == EACCES
        default:
            return false
        }
    }

    var outcomeCode: String {
        switch self {
        case .unsupported(let operation, let code):
            return "\(operation.rawValue)-unsupported-errno-\(code)"
        case .system(let code): return "system-errno-\(code)"
        default: return "policy-refusal"
        }
    }
}

private struct FileIdentity: Equatable {
    let device: UInt64
    let inode: UInt64
}

private struct ACLEntrySemantic: Equatable {
    let tag: Int32
    let qualifier: Data
    let permissions: UInt64
    let flags: UInt32
}

private enum ACLSnapshot: Equatable {
    case absent
    case present(external: Data, entries: [ACLEntrySemantic], globalFlags: UInt32)

    var semantics: ACLSemantics {
        switch self {
        case .absent:
            return .absent
        case .present(_, let entries, let globalFlags):
            return .present(entries: entries, globalFlags: globalFlags)
        }
    }

    var externalBytes: Data? {
        guard case .present(let external, _, _) = self else { return nil }
        return external
    }
}

private enum ACLSemantics: Equatable {
    case absent
    case present(entries: [ACLEntrySemantic], globalFlags: UInt32)
}

private struct MetadataSnapshot: Equatable {
    let mode: mode_t
    let uid: uid_t
    let gid: gid_t
    let flags: UInt32
    let acl: ACLSnapshot
    let xattrs: [Data: Data]
}

private struct FileObservation: Equatable {
    let identity: FileIdentity
    let bytes: Data
    let metadata: MetadataSnapshot
}

private enum MetadataPreparer {
    static func prepare(sourceFD: Int32, stageFD: Int32, proposedBytes: Data) throws {
        guard proposedBytes.count <= MetadataLimits.fileBytes else { throw MetadataProbeError.fileLimit }
        let sourceIdentity = try regularSingleLinkIdentity(sourceFD)
        let stageIdentity = try regularSingleLinkIdentity(stageFD)
        guard sourceIdentity != stageIdentity,
              sourceIdentity.device == stageIdentity.device else {
            throw MetadataProbeError.sourcePolicy
        }
        let source = try metadataSnapshot(sourceFD, allowResourceFork: false)
        guard source.uid == geteuid(), source.flags == 0,
              source.mode & mode_t(S_ISUID | S_ISGID | S_ISVTX) == 0,
              reproducibleGroups().contains(source.gid) else {
            throw MetadataProbeError.sourcePolicy
        }

        try replaceBytes(stageFD, with: proposedBytes)
        guard fchown(stageFD, uid_t.max, source.gid) == 0 else { throw MetadataProbeError.system(errno) }
        guard fchmod(stageFD, source.mode) == 0 else { throw MetadataProbeError.system(errno) }
        try applyACL(source.acl, to: stageFD)

        let stageNames = try readBoundedXattrs(
            realXattrSource(fd: stageFD),
            allowResourceFork: true,
            allowProtectedMetadata: true
        )
        for name in stageNames.keys where source.xattrs[name] == nil {
            guard removeXattr(stageFD, name: name) == 0 else { throw MetadataProbeError.system(errno) }
        }
        for (name, value) in source.xattrs {
            guard writeXattr(stageFD, name: name, value: value) == 0 else {
                throw MetadataProbeError.system(errno)
            }
        }

        let staged = try metadataSnapshot(stageFD, allowResourceFork: true)
        guard try regularSingleLinkIdentity(sourceFD) == sourceIdentity,
              try regularSingleLinkIdentity(stageFD) == stageIdentity,
              try readBoundedFile(stageFD) == proposedBytes,
              staged.mode == source.mode,
              staged.uid == source.uid,
              staged.gid == source.gid,
              staged.flags == source.flags,
              staged.acl.semantics == source.acl.semantics,
              staged.xattrs == source.xattrs else {
            throw MetadataProbeError.verificationFailed
        }
    }
}

private final class MetadataFixture {
    enum File { case source, stage }

    let rootURL: URL
    let sourceFD: Int32
    let stageFD: Int32
    private let rootFD: Int32
    private let sourceIdentity: FileIdentity
    private let stageIdentity: FileIdentity
    private var sourceOriginalFlags: UInt32 = 0
    private var flagsWereChanged = false
    private var cleaned = false

    init(sourceMode: mode_t = 0o644) throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        var template = Array(base.appendingPathComponent("fusion-source-metadata-probe.XXXXXX").path.utf8CString)
        guard let created = Darwin.mkdtemp(&template) else { throw MetadataProbeError.system(errno) }
        rootURL = URL(fileURLWithPath: String(cString: created), isDirectory: true)
        let openedRoot = Darwin.open(rootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard openedRoot >= 0 else {
            let error = errno
            _ = Darwin.rmdir(rootURL.path)
            throw MetadataProbeError.system(error)
        }
        rootFD = openedRoot

        var openedSource: Int32 = -1
        var openedStage: Int32 = -1
        var createdSourceIdentity: FileIdentity?
        var createdStageIdentity: FileIdentity?
        do {
            openedSource = Darwin.openat(rootFD, "source", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard openedSource >= 0 else { throw MetadataProbeError.system(errno) }
            createdSourceIdentity = try regularSingleLinkIdentity(openedSource)
            openedStage = Darwin.openat(rootFD, "stage", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard openedStage >= 0 else { throw MetadataProbeError.system(errno) }
            createdStageIdentity = try regularSingleLinkIdentity(openedStage)
            try replaceBytes(openedSource, with: Data("original payload\n".utf8))
            try replaceBytes(openedStage, with: Data("owned stage\n".utf8))
            guard fchmod(openedSource, sourceMode) == 0 else { throw MetadataProbeError.system(errno) }
            guard fchmod(openedStage, 0o600) == 0 else { throw MetadataProbeError.system(errno) }
            sourceIdentity = try regularSingleLinkIdentity(openedSource)
            stageIdentity = try regularSingleLinkIdentity(openedStage)
            sourceFD = openedSource
            stageFD = openedStage
            var status = stat()
            guard fstat(openedSource, &status) == 0 else { throw MetadataProbeError.system(errno) }
            sourceOriginalFlags = status.st_flags
        } catch {
            if openedSource >= 0 { Darwin.close(openedSource) }
            if openedStage >= 0 { Darwin.close(openedStage) }
            if let createdSourceIdentity,
               (try? identityAt(rootFD, name: "source")) == createdSourceIdentity {
                _ = Darwin.unlinkat(rootFD, "source", 0)
            }
            if let createdStageIdentity,
               (try? identityAt(rootFD, name: "stage")) == createdStageIdentity {
                _ = Darwin.unlinkat(rootFD, "stage", 0)
            }
            Darwin.close(rootFD)
            _ = Darwin.rmdir(rootURL.path)
            throw error
        }
    }

    func assertLocalAPFS() throws {
        let values = try rootURL.resourceValues(forKeys: [.volumeIsLocalKey, .volumeLocalizedFormatDescriptionKey])
        guard values.volumeIsLocal == true,
              values.volumeLocalizedFormatDescription?.localizedCaseInsensitiveContains("apfs") == true else {
            throw XCTSkip("Real metadata evidence requires local APFS")
        }
    }

    func observation(
        _ file: File,
        allowResourceFork: Bool,
        allowFlags: Bool = false
    ) throws -> FileObservation {
        let fd = file == .source ? sourceFD : stageFD
        return FileObservation(
            identity: try regularSingleLinkIdentity(fd),
            bytes: try readBoundedFile(fd),
            metadata: try metadataSnapshot(fd, allowResourceFork: allowResourceFork, allowFlags: allowFlags)
        )
    }

    func setXattr(_ file: File, name: Data, value: Data) throws {
        let fd = file == .source ? sourceFD : stageFD
        guard writeXattr(fd, name: name, value: value) == 0 else {
            throw MetadataProbeError.system(errno)
        }
    }

    func setSourceFlags(_ flags: UInt32) throws {
        guard try regularSingleLinkIdentity(sourceFD) == sourceIdentity else {
            throw MetadataProbeError.invalidFixture
        }
        var status = stat()
        guard fstat(sourceFD, &status) == 0 else { throw MetadataProbeError.system(errno) }
        sourceOriginalFlags = status.st_flags
        guard fchflags(sourceFD, flags) == 0 else { throw MetadataProbeError.system(errno) }
        flagsWereChanged = true
    }

    func cleanup() throws {
        guard !cleaned else { return }
        cleaned = true

        var failure: MetadataProbeError?
        let sourceMatches = (try? regularSingleLinkIdentity(sourceFD)) == sourceIdentity
        let stageMatches = (try? regularSingleLinkIdentity(stageFD)) == stageIdentity
        if !sourceMatches || !stageMatches { failure = .invalidFixture }

        var flagsRestored = !flagsWereChanged
        if flagsWereChanged, sourceMatches {
            if fchflags(sourceFD, sourceOriginalFlags) == 0 {
                flagsRestored = true
            } else if failure == nil {
                failure = .system(errno)
            }
        }

        let namesAreExact: Bool
        do {
            namesAreExact = Set(try FileManager.default.contentsOfDirectory(atPath: rootURL.path))
                == Set(["source", "stage"])
        } catch {
            namesAreExact = false
        }
        let namesMatchIdentity =
            (try? identityAt(rootFD, name: "source")) == sourceIdentity &&
            (try? identityAt(rootFD, name: "stage")) == stageIdentity
        if !namesAreExact || !namesMatchIdentity, failure == nil { failure = .invalidFixture }

        let mayUnlink = sourceMatches && stageMatches && flagsRestored && namesAreExact && namesMatchIdentity
        if Darwin.close(sourceFD) != 0, failure == nil { failure = .system(errno) }
        if Darwin.close(stageFD) != 0, failure == nil { failure = .system(errno) }

        var removedBoth = false
        if mayUnlink,
           (try? identityAt(rootFD, name: "source")) == sourceIdentity,
           (try? identityAt(rootFD, name: "stage")) == stageIdentity {
            if Darwin.unlinkat(rootFD, "source", 0) == 0,
               Darwin.unlinkat(rootFD, "stage", 0) == 0 {
                removedBoth = true
            } else if failure == nil {
                failure = .system(errno)
            }
        }

        if Darwin.close(rootFD) != 0, failure == nil { failure = .system(errno) }
        if removedBoth, Darwin.rmdir(rootURL.path) != 0, failure == nil { failure = .system(errno) }
        if let failure { throw failure }
    }
}

private struct XattrSource {
    let queryListSize: () throws -> Int
    let readList: (Int) throws -> Data
    let queryValueSize: (Data) throws -> Int
    let readValue: (Data, Int) throws -> Data
}

private final class InjectedXattrSource {
    let encodedList: Data
    let values: [Data: Data]
    var listSizes: [Int]
    var valueSizes: [Data: [Int]] = [:]
    private(set) var listReads = 0
    private(set) var valueReads = 0
    private(set) var valueSizeQueries: [Data: Int] = [:]
    private var listSizeQueries = 0

    init(list: Data) {
        encodedList = list
        values = [:]
        listSizes = [list.count, list.count]
    }

    init(names: [Data], values: [Data: Data]) {
        encodedList = names.reduce(into: Data()) { data, name in
            data.append(name)
            data.append(0)
        }
        self.values = values
        listSizes = [encodedList.count, encodedList.count]
    }

    func source() -> XattrSource {
        XattrSource(
            queryListSize: { [self] in
                let index = min(listSizeQueries, listSizes.count - 1)
                listSizeQueries += 1
                return listSizes[index]
            },
            readList: { [self] _ in
                listReads += 1
                return encodedList
            },
            queryValueSize: { [self] name in
                let query = valueSizeQueries[name, default: 0]
                valueSizeQueries[name] = query + 1
                let sizes = valueSizes[name] ?? [values[name]?.count ?? 0, values[name]?.count ?? 0]
                return sizes[min(query, sizes.count - 1)]
            },
            readValue: { [self] name, _ in
                valueReads += 1
                return values[name] ?? Data()
            }
        )
    }
}

private func metadataSnapshot(
    _ fd: Int32,
    allowResourceFork: Bool,
    allowFlags: Bool = false
) throws -> MetadataSnapshot {
    var status = stat()
    guard fstat(fd, &status) == 0 else { throw MetadataProbeError.system(errno) }
    guard (status.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), status.st_nlink == 1 else {
        throw MetadataProbeError.sourcePolicy
    }
    if !allowFlags, status.st_flags != 0 { throw MetadataProbeError.fileFlagsPresent }
    return MetadataSnapshot(
        mode: status.st_mode & 0o7777,
        uid: status.st_uid,
        gid: status.st_gid,
        flags: status.st_flags,
        acl: try aclSnapshot(fd),
        xattrs: try readBoundedXattrs(realXattrSource(fd: fd), allowResourceFork: allowResourceFork)
    )
}

private func aclSnapshot(_ fd: Int32) throws -> ACLSnapshot {
    let identityBefore = try regularSingleLinkIdentity(fd)
    errno = 0
    guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
        let code = errno
        if code == ENOENT,
           try regularSingleLinkIdentity(fd) == identityBefore {
            return .absent
        }
        if code == ENOTSUP || code == EOPNOTSUPP {
            throw MetadataProbeError.unsupported(.aclRead, code)
        }
        throw MetadataProbeError.system(code == 0 ? EIO : code)
    }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    return try aclObjectSnapshot(acl)
}

private func aclObjectSnapshot(_ acl: acl_t) throws -> ACLSnapshot {
    guard let validationCopy = acl_dup(acl) else { throw MetadataProbeError.system(errno) }
    defer { acl_free(UnsafeMutableRawPointer(validationCopy)) }
    guard acl_valid(validationCopy) == 0 else { throw MetadataProbeError.aclInvalid }

    let globalFlags = try aclFlags(
        UnsafeMutableRawPointer(acl),
        candidates: [ACL_FLAG_DEFER_INHERIT, ACL_FLAG_NO_INHERIT]
    )

    var entries: [ACLEntrySemantic] = []
    entries.reserveCapacity(min(8, MetadataLimits.aclEntries))
    var entry: acl_entry_t?
    var selector = Int32(ACL_FIRST_ENTRY.rawValue)
    while true {
        errno = 0
        let result = acl_get_entry(acl, selector, &entry)
        if result == 0 {
            guard entries.count < MetadataLimits.aclEntries, let entry else {
                throw MetadataProbeError.aclLimit
            }
            entries.append(try aclEntrySemantic(entry))
            selector = Int32(ACL_NEXT_ENTRY.rawValue)
            continue
        }
        guard result == -1, errno == EINVAL else { throw MetadataProbeError.system(errno) }
        break
    }
    let exportedSize = acl_size(acl)
    guard exportedSize > 0, exportedSize <= MetadataLimits.aclBytes else {
        throw MetadataProbeError.aclLimit
    }
    var external = Data(count: Int(exportedSize))
    let copied = external.withUnsafeMutableBytes { buffer in
        acl_copy_ext_native(buffer.baseAddress, acl, exportedSize)
    }
    guard copied == exportedSize else { throw MetadataProbeError.aclInvalid }
    return .present(external: external, entries: entries, globalFlags: globalFlags)
}

private func aclAbsenceRepresentation(_ fd: Int32) throws -> String {
    let identityBefore = try regularSingleLinkIdentity(fd)
    errno = 0
    if let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard let validationCopy = acl_dup(acl) else { throw MetadataProbeError.system(errno) }
        defer { acl_free(UnsafeMutableRawPointer(validationCopy)) }
        guard try regularSingleLinkIdentity(fd) == identityBefore,
              acl_valid(validationCopy) == 0,
              try aclEntryCount(acl) == 0,
              try aclFlags(
                  UnsafeMutableRawPointer(acl),
                  candidates: [ACL_FLAG_DEFER_INHERIT, ACL_FLAG_NO_INHERIT]
              ) == 0 else {
            throw MetadataProbeError.aclInvalid
        }
        return "empty-valid-acl"
    }
    guard errno == ENOENT, try regularSingleLinkIdentity(fd) == identityBefore else {
        throw MetadataProbeError.system(errno == 0 ? EIO : errno)
    }
    return "validated-fd-enoent"
}

private func aclEntryCount(_ acl: acl_t) throws -> Int {
    var count = 0
    var entry: acl_entry_t?
    var selector = Int32(ACL_FIRST_ENTRY.rawValue)
    while true {
        errno = 0
        let result = acl_get_entry(acl, selector, &entry)
        if result == 0 {
            guard count < MetadataLimits.aclEntries else { throw MetadataProbeError.aclLimit }
            count += 1
            selector = Int32(ACL_NEXT_ENTRY.rawValue)
            continue
        }
        guard result == -1, errno == EINVAL else { throw MetadataProbeError.system(errno) }
        return count
    }
}

private func aclEntrySemantic(_ entry: acl_entry_t) throws -> ACLEntrySemantic {
    var tag = ACL_UNDEFINED_TAG
    guard acl_get_tag_type(entry, &tag) == 0 else { throw MetadataProbeError.system(errno) }
    guard tag == ACL_EXTENDED_ALLOW || tag == ACL_EXTENDED_DENY,
          let qualifier = acl_get_qualifier(entry) else {
        throw MetadataProbeError.aclInvalid
    }
    defer { acl_free(qualifier) }
    let qualifierData = Data(bytes: qualifier, count: MemoryLayout<uuid_t>.size)

    var permissions: acl_permset_mask_t = 0
    guard acl_get_permset_mask_np(entry, &permissions) == 0 else {
        throw MetadataProbeError.system(errno)
    }
    let flags = try aclFlags(
        UnsafeMutableRawPointer(entry),
        candidates: [
            ACL_ENTRY_INHERITED,
            ACL_ENTRY_FILE_INHERIT,
            ACL_ENTRY_DIRECTORY_INHERIT,
            ACL_ENTRY_LIMIT_INHERIT,
            ACL_ENTRY_ONLY_INHERIT,
        ]
    )
    return ACLEntrySemantic(
        tag: Int32(tag.rawValue),
        qualifier: qualifierData,
        permissions: UInt64(permissions),
        flags: flags
    )
}

private func aclFlags(_ object: UnsafeMutableRawPointer, candidates: [acl_flag_t]) throws -> UInt32 {
    var flagset: acl_flagset_t?
    guard acl_get_flagset_np(object, &flagset) == 0, let flagset else {
        throw MetadataProbeError.system(errno)
    }
    var result: UInt32 = 0
    for flag in candidates {
        let present = acl_get_flag_np(flagset, flag)
        guard present >= 0 else { throw MetadataProbeError.system(errno) }
        if present == 1 { result |= UInt32(flag.rawValue) }
    }
    return result
}

private func applyACL(_ snapshot: ACLSnapshot, to fd: Int32) throws {
    let acl: acl_t
    switch snapshot {
    case .absent:
        if try aclSnapshot(fd) == .absent { return }
        guard let empty = acl_init(0) else { throw MetadataProbeError.system(errno) }
        acl = empty
    case .present(let external, _, _):
        guard let reconstructed = external.withUnsafeBytes({ acl_copy_int_native($0.baseAddress) }) else {
            throw MetadataProbeError.aclInvalid
        }
        acl = reconstructed
    }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    guard let validationCopy = acl_dup(acl) else { throw MetadataProbeError.system(errno) }
    defer { acl_free(UnsafeMutableRawPointer(validationCopy)) }
    guard acl_valid(validationCopy) == 0 else { throw MetadataProbeError.aclInvalid }
    guard acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) == 0 else {
        throw MetadataProbeError.unsupported(.aclSet, errno)
    }
}

@discardableResult
private func installFixtureACL(
    _ fd: Int32,
    entryCount: Int,
    includeGlobalFlag: Bool,
    includeEntryFlag: Bool = false
) throws -> ACLSnapshot {
    guard let initial = acl_init(Int32(entryCount)) else { throw MetadataProbeError.system(errno) }
    var acl: acl_t? = initial
    defer { if let acl { acl_free(UnsafeMutableRawPointer(acl)) } }

    for index in 0..<entryCount {
        var entry: acl_entry_t?
        guard acl_create_entry(&acl, &entry) == 0, let entry else {
            throw MetadataProbeError.system(errno)
        }
        let isUser = index == 0
        guard acl_set_tag_type(entry, isUser ? ACL_EXTENDED_DENY : ACL_EXTENDED_ALLOW) == 0 else {
            throw MetadataProbeError.system(errno)
        }
        var principal = UUID().uuid
        let identifierResult = withUnsafeMutableBytes(of: &principal) { raw -> Int32 in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return EINVAL }
            return isUser
                ? fixtureUIDToUUID(geteuid(), bytes)
                : fixtureGIDToUUID(getegid(), bytes)
        }
        guard identifierResult == 0 else {
            throw MetadataProbeError.unsupported(.principalLookup, identifierResult)
        }
        guard withUnsafeBytes(of: &principal, { acl_set_qualifier(entry, $0.baseAddress) }) == 0 else {
            throw MetadataProbeError.system(errno)
        }
        var permset: acl_permset_t?
        guard acl_get_permset(entry, &permset) == 0, let permset,
              acl_clear_perms(permset) == 0,
              acl_add_perm(permset, isUser ? ACL_WRITE_DATA : ACL_READ_DATA) == 0,
              acl_set_permset(entry, permset) == 0 else {
            throw MetadataProbeError.system(errno)
        }
        if includeEntryFlag, index == 0 {
            var flagset: acl_flagset_t?
            guard acl_get_flagset_np(UnsafeMutableRawPointer(entry), &flagset) == 0,
                  let flagset,
                  acl_add_flag_np(flagset, ACL_ENTRY_INHERITED) == 0,
                  acl_set_flagset_np(UnsafeMutableRawPointer(entry), flagset) == 0 else {
                throw MetadataProbeError.system(errno)
            }
        }
    }

    guard let acl else { throw MetadataProbeError.aclInvalid }
    if includeGlobalFlag {
        var flagset: acl_flagset_t?
        guard acl_get_flagset_np(UnsafeMutableRawPointer(acl), &flagset) == 0, let flagset,
              acl_add_flag_np(flagset, ACL_FLAG_NO_INHERIT) == 0,
              acl_set_flagset_np(UnsafeMutableRawPointer(acl), flagset) == 0 else {
            throw MetadataProbeError.system(errno)
        }
    }
    guard let validationCopy = acl_dup(acl) else { throw MetadataProbeError.system(errno) }
    defer { acl_free(UnsafeMutableRawPointer(validationCopy)) }
    guard acl_valid(validationCopy) == 0 else { throw MetadataProbeError.aclInvalid }
    guard let expectedCopy = acl_dup(acl) else { throw MetadataProbeError.system(errno) }
    defer { acl_free(UnsafeMutableRawPointer(expectedCopy)) }
    let expected = try aclObjectSnapshot(expectedCopy)
    guard acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) == 0 else {
        throw MetadataProbeError.unsupported(.aclSet, errno)
    }
    return expected
}

private func realXattrSource(fd: Int32) -> XattrSource {
    XattrSource(
        queryListSize: {
            let result = flistxattr(fd, nil, 0, 0)
            guard result >= 0 else { throw MetadataProbeError.system(errno) }
            return Int(result)
        },
        readList: { capacity in
            guard capacity > 0 else { return Data() }
            var data = Data(count: capacity)
            let result = data.withUnsafeMutableBytes { buffer in
                flistxattr(fd, buffer.bindMemory(to: CChar.self).baseAddress, capacity, 0)
            }
            guard result >= 0 else {
                if errno == ERANGE { throw MetadataProbeError.xattrChanged }
                throw MetadataProbeError.system(errno)
            }
            guard result == capacity else { throw MetadataProbeError.xattrChanged }
            return data
        },
        queryValueSize: { name in
            try withXattrName(name) { pointer in
                let result = fgetxattr(fd, pointer, nil, 0, 0, 0)
                guard result >= 0 else { throw MetadataProbeError.system(errno) }
                return Int(result)
            }
        },
        readValue: { name, capacity in
            try withXattrName(name) { pointer in
                if capacity == 0 {
                    let result = fgetxattr(fd, pointer, nil, 0, 0, 0)
                    guard result == 0 else { throw MetadataProbeError.xattrChanged }
                    return Data()
                }
                var data = Data(count: capacity)
                let result = data.withUnsafeMutableBytes { buffer in
                    fgetxattr(fd, pointer, buffer.baseAddress, capacity, 0, 0)
                }
                guard result >= 0 else {
                    if errno == ERANGE { throw MetadataProbeError.xattrChanged }
                    throw MetadataProbeError.system(errno)
                }
                guard result == capacity else { throw MetadataProbeError.xattrChanged }
                return data
            }
        }
    )
}

private func readBoundedXattrs(
    _ source: XattrSource,
    allowResourceFork: Bool = false,
    allowProtectedMetadata: Bool = false
) throws -> [Data: Data] {
    let firstListSize = try source.queryListSize()
    guard firstListSize >= 0, firstListSize <= MetadataLimits.listBytes else {
        throw MetadataProbeError.xattrListLimit
    }
    let firstList = try source.readList(firstListSize)
    guard firstList.count == firstListSize else { throw MetadataProbeError.xattrChanged }
    let names = try parseXattrNames(firstList)
    guard names.count <= MetadataLimits.nameCount else { throw MetadataProbeError.xattrNameCount }
    if !allowResourceFork, names.contains(MetadataNames.resourceFork) {
        throw MetadataProbeError.resourceForkPresent
    }
    if !allowProtectedMetadata, names.contains(MetadataNames.compressedData) {
        throw MetadataProbeError.protectedXattrPresent
    }

    let confirmedListSize = try source.queryListSize()
    guard confirmedListSize == firstListSize else { throw MetadataProbeError.xattrChanged }
    let confirmedList = try source.readList(confirmedListSize)
    guard confirmedList == firstList else { throw MetadataProbeError.xattrChanged }

    var sizes: [Data: Int] = [:]
    var aggregate = 0
    for name in names {
        let size = try source.queryValueSize(name)
        guard size >= 0, size <= MetadataLimits.valueBytes else {
            throw MetadataProbeError.xattrValueLimit
        }
        let (next, overflow) = aggregate.addingReportingOverflow(size)
        guard !overflow, next <= MetadataLimits.aggregateBytes else {
            throw MetadataProbeError.xattrAggregateLimit
        }
        aggregate = next
        sizes[name] = size
    }

    var result: [Data: Data] = [:]
    result.reserveCapacity(names.count)
    for name in names {
        let size = sizes[name]!
        let value = try source.readValue(name, size)
        guard value.count == size, try source.queryValueSize(name) == size else {
            throw MetadataProbeError.xattrChanged
        }
        result[name] = value
    }

    let finalListSize = try source.queryListSize()
    guard finalListSize == firstListSize else { throw MetadataProbeError.xattrChanged }
    let finalList = try source.readList(finalListSize)
    guard finalList == firstList else { throw MetadataProbeError.xattrChanged }
    return result
}

private func parseXattrNames(_ data: Data) throws -> [Data] {
    if data.isEmpty { return [] }
    guard data.last == 0 else { throw MetadataProbeError.xattrNameInvalid }
    var names: [Data] = []
    var start = data.startIndex
    for index in data.indices where data[index] == 0 {
        let name = data[start..<index]
        guard !name.isEmpty, name.count <= MetadataLimits.nameBytes else {
            throw MetadataProbeError.xattrNameInvalid
        }
        guard names.count < MetadataLimits.nameCount else {
            throw MetadataProbeError.xattrNameCount
        }
        names.append(Data(name))
        start = data.index(after: index)
    }
    guard start == data.endIndex, Set(names).count == names.count else {
        throw MetadataProbeError.xattrNameInvalid
    }
    return names
}

private func writeXattr(_ fd: Int32, name: Data, value: Data) -> Int32 {
    do {
        return try withXattrName(name) { pointer in
            value.withUnsafeBytes { buffer in
                fsetxattr(fd, pointer, buffer.baseAddress, value.count, 0, 0)
            }
        }
    } catch {
        errno = EINVAL
        return -1
    }
}

private func removeXattr(_ fd: Int32, name: Data) -> Int32 {
    do { return try withXattrName(name) { fremovexattr(fd, $0, 0) } }
    catch { errno = EINVAL; return -1 }
}

private func readOneXattr(_ fd: Int32, name: Data) throws -> Data? {
    do {
        let source = realXattrSource(fd: fd)
        let size = try source.queryValueSize(name)
        guard size >= 0, size <= MetadataLimits.valueBytes else {
            throw MetadataProbeError.xattrValueLimit
        }
        let value = try source.readValue(name, size)
        guard value.count == size, try source.queryValueSize(name) == size else {
            throw MetadataProbeError.xattrChanged
        }
        return value
    } catch MetadataProbeError.system(ENOATTR) {
        return nil
    }
}

private func withXattrName<T>(_ name: Data, _ body: (UnsafePointer<CChar>) throws -> T) throws -> T {
    guard !name.isEmpty, name.count <= MetadataLimits.nameBytes, !name.contains(0) else {
        throw MetadataProbeError.xattrNameInvalid
    }
    var terminated = name
    terminated.append(0)
    return try terminated.withUnsafeBytes { raw in
        guard let pointer = raw.bindMemory(to: CChar.self).baseAddress else {
            throw MetadataProbeError.xattrNameInvalid
        }
        return try body(pointer)
    }
}

private func reproducibleGroups() -> Set<gid_t> {
    var result: Set<gid_t> = [getegid()]
    let count = getgroups(0, nil)
    guard count > 0 else { return result }
    var groups = [gid_t](repeating: 0, count: Int(count))
    let loaded = getgroups(count, &groups)
    if loaded > 0 { result.formUnion(groups.prefix(Int(loaded))) }
    return result
}

private func regularSingleLinkIdentity(_ fd: Int32) throws -> FileIdentity {
    var status = stat()
    guard fstat(fd, &status) == 0 else { throw MetadataProbeError.system(errno) }
    guard (status.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), status.st_nlink == 1 else {
        throw MetadataProbeError.sourcePolicy
    }
    return FileIdentity(device: UInt64(status.st_dev), inode: UInt64(status.st_ino))
}

private func identityAt(_ parentFD: Int32, name: String) throws -> FileIdentity {
    var status = stat()
    guard fstatat(parentFD, name, &status, AT_SYMLINK_NOFOLLOW) == 0,
          (status.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), status.st_nlink == 1 else {
        throw MetadataProbeError.invalidFixture
    }
    return FileIdentity(device: UInt64(status.st_dev), inode: UInt64(status.st_ino))
}

private func replaceBytes(_ fd: Int32, with bytes: Data) throws {
    guard bytes.count <= MetadataLimits.fileBytes else { throw MetadataProbeError.fileLimit }
    guard ftruncate(fd, 0) == 0 else { throw MetadataProbeError.system(errno) }
    var offset = 0
    while offset < bytes.count {
        let written = bytes.withUnsafeBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            return pwrite(fd, base.advanced(by: offset), bytes.count - offset, off_t(offset))
        }
        if written < 0, errno == EINTR { continue }
        guard written > 0 else { throw MetadataProbeError.system(errno == 0 ? EIO : errno) }
        offset += written
    }
}

private func readBoundedFile(_ fd: Int32) throws -> Data {
    var before = stat()
    guard fstat(fd, &before) == 0 else { throw MetadataProbeError.system(errno) }
    guard before.st_size >= 0, before.st_size <= MetadataLimits.fileBytes else {
        throw MetadataProbeError.fileLimit
    }
    let count = Int(before.st_size)
    var data = Data(count: count)
    var offset = 0
    while offset < count {
        let readCount = data.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            return pread(fd, base.advanced(by: offset), count - offset, off_t(offset))
        }
        if readCount < 0, errno == EINTR { continue }
        guard readCount > 0 else { throw MetadataProbeError.system(errno == 0 ? EIO : errno) }
        offset += readCount
    }
    var after = stat()
    guard fstat(fd, &after) == 0,
          before.st_dev == after.st_dev,
          before.st_ino == after.st_ino,
          before.st_size == after.st_size else {
        throw MetadataProbeError.xattrChanged
    }
    return data
}

private func recordMetadataOutcome(_ value: String) {
    print(value)
}

private func observationOutcome(_ after: FileObservation?, _ before: FileObservation) -> String {
    guard let after else { return "unreadable" }
    return after == before ? "unchanged" : "changed"
}

private func recordACLExternalOutcome(_ label: String, _ expected: ACLSnapshot, _ actual: ACLSnapshot) {
    guard let expectedBytes = expected.externalBytes, let actualBytes = actual.externalBytes else {
        recordMetadataOutcome("\(label)=not-comparable")
        return
    }
    recordMetadataOutcome("\(label)=\(expectedBytes == actualBytes ? "stable" : "canonicalized")")
}

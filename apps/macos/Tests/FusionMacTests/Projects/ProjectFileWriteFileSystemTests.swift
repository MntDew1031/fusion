import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class ProjectFileWriteFileSystemTests: XCTestCase {
    func testAcceptedObservationIsBoundedAndCarriesNoLiveAuthority() throws {
        let baseline = Data(repeating: 97, count: 40_000)
        let fs = ObservationFake(bytes: baseline)
        fs.list = Data("com.fusion.accepted\0".utf8)
        fs.values[Data("com.fusion.accepted".utf8)] = Data("value".utf8)
        let observer = ProjectFileWriteSourceObserver(
            fileSystem: fs, userID: 501, groups: [20])

        let observed = try baseline.withUnsafeBytes {
            try observer.observe(descriptor: 41,
                expectedIdentity: fs.stableStatus.identity, baseline: $0)
        }

        XCTAssertEqual(observed.byteCount, baseline.count)
        XCTAssertEqual(observed.metadata.mode, 0o644)
        XCTAssertEqual(observed.metadata.xattrs[Data("com.fusion.accepted".utf8)],
                       Data("value".utf8))
        XCTAssertEqual(fs.maximumReadRequest, 16_384)
        XCTAssertEqual(fs.listReadRequests, [fs.list.count, fs.list.count, fs.list.count])
        XCTAssertEqual(fs.valueReadRequests, [5])
        XCTAssertFalse(String(describing: observed).contains("41"))
    }

    func testSystemProvenanceValueIsNeverReadAndOtherXattrsRemainExact() throws {
        let baseline = Data("source\n".utf8)
        let provenance = NativeAgentFileMetadata.systemProvenanceAttribute
        let retained = Data("com.fusion.accepted".utf8)
        let similar = Data("com.apple.provenance.extra".utf8)
        let fs = ObservationFake(bytes: baseline)
        fs.list = provenance + Data([0]) + retained + Data([0]) + similar + Data([0])
        // A read would fail the value ceiling; provenance must not even be sized.
        fs.reportedValueSizes[provenance] = Int.max
        fs.values[retained] = Data("retained".utf8)
        fs.values[similar] = Data("distinct".utf8)
        let observer = ProjectFileWriteSourceObserver(
            fileSystem: fs, userID: 501, groups: [20])

        let observed = try baseline.withUnsafeBytes {
            try observer.observe(descriptor: 41,
                expectedIdentity: fs.stableStatus.identity, baseline: $0)
        }

        XCTAssertEqual(observed.metadata.xattrs, fs.values)
        XCTAssertNil(fs.valueSizeQueryCounts[provenance])
        XCTAssertEqual(fs.valueSizeQueryCounts[retained], 2)
        XCTAssertEqual(fs.valueSizeQueryCounts[similar], 2)
        XCTAssertEqual(fs.valueReadRequests, [8, 8])
    }

    func testSourcePolicyRefusalsFailBeforePayloadAllocation() throws {
        let baseline = Data("source\n".utf8)
        let cases: [(String, (inout Darwin.stat) -> Void)] = [
            ("hard-link", { $0.st_nlink = 2 }),
            ("foreign-owner", { $0.st_uid = 777 }),
            ("irreproducible-group", { $0.st_gid = 777 }),
            ("set-id", { $0.st_mode |= mode_t(S_ISUID) }),
            ("sticky", { $0.st_mode |= mode_t(S_ISVTX) }),
            ("flags", { $0.st_flags = UInt32(UF_NODUMP) }),
            ("special", { $0.st_mode = mode_t(S_IFIFO) | 0o644 }),
        ]
        for (label, mutate) in cases {
            let fs = ObservationFake(bytes: baseline, mutateStatus: mutate)
            let observer = ProjectFileWriteSourceObserver(
                fileSystem: fs, userID: 501, groups: [20])
            XCTAssertThrowsError(try baseline.withUnsafeBytes {
                try observer.observe(descriptor: 41,
                    expectedIdentity: fs.stableStatus.identity, baseline: $0)
            }, label) {
                XCTAssertEqual($0 as? ProjectFileWriteObservationError,
                               .unsupportedSource, label)
            }
            XCTAssertTrue(fs.readRequests.isEmpty, label)
            XCTAssertEqual(fs.aclCalls, 0, label)
        }
    }

    func testNonLocalVolumeAndInvalidUTF8AreRejectedWithoutRead() throws {
        let invalid = Data([0xC3, 0x28])
        let fs = ObservationFake(bytes: invalid)
        let invalidObserver = ProjectFileWriteSourceObserver(
            fileSystem: fs, userID: 501, groups: [20])
        XCTAssertThrowsError(try invalid.withUnsafeBytes {
            try invalidObserver.observe(descriptor: 41,
                expectedIdentity: fs.stableStatus.identity, baseline: $0)
        }) {
            XCTAssertEqual($0 as? ProjectFileWriteObservationError, .invalidText)
        }
        XCTAssertTrue(fs.readRequests.isEmpty)

        let bytes = Data("source\n".utf8)
        let remote = ObservationFake(bytes: bytes)
        remote.localAPFS = false
        let remoteObserver = ProjectFileWriteSourceObserver(
            fileSystem: remote, userID: 501, groups: [20])
        XCTAssertThrowsError(try bytes.withUnsafeBytes {
            try remoteObserver.observe(descriptor: 41,
                expectedIdentity: remote.stableStatus.identity, baseline: $0)
        }) {
            XCTAssertEqual($0 as? ProjectFileWriteObservationError, .unsupportedSource)
        }
        XCTAssertTrue(remote.readRequests.isEmpty)
    }

    func testPayloadMismatchAndStatusDriftAreRejected() throws {
        let baseline = Data("source\n".utf8)
        let mismatch = ObservationFake(bytes: Data("changed".utf8))
        mismatch.overrideReportedSize = baseline.count
        let mismatchObserver = ProjectFileWriteSourceObserver(
            fileSystem: mismatch, userID: 501, groups: [20])
        XCTAssertThrowsError(try baseline.withUnsafeBytes {
            try mismatchObserver.observe(descriptor: 41,
                expectedIdentity: mismatch.stableStatus.identity, baseline: $0)
        }) {
            XCTAssertEqual($0 as? ProjectFileWriteObservationError, .sourceChanged)
        }

        let drift = ObservationFake(bytes: baseline)
        drift.statusMutationCall = 2
        let driftObserver = ProjectFileWriteSourceObserver(
            fileSystem: drift, userID: 501, groups: [20])
        XCTAssertThrowsError(try baseline.withUnsafeBytes {
            try driftObserver.observe(descriptor: 41,
                expectedIdentity: drift.stableStatus.identity, baseline: $0)
        }) {
            XCTAssertEqual($0 as? ProjectFileWriteObservationError, .sourceChanged)
        }
        XCTAssertEqual(drift.aclCalls, 0)
    }

    func testACLPolicyAndCeilingsRejectBeforeXattrs() throws {
        let baseline = Data("source\n".utf8)
        let validEntry = ProjectFileWriteACLEntry(
            tag: UInt32(ACL_EXTENDED_ALLOW.rawValue),
            qualifier: Data(repeating: 1, count: MemoryLayout<uuid_t>.size),
            permissions: UInt64(ACL_READ_DATA.rawValue), flags: 0)
        let cases: [(String, ProjectFileWriteACLObservation,
                     ProjectFileWriteObservationError)] = [
            ("empty", .present(external: Data([1]), entries: [], globalFlags: 0), .aclLimit),
            ("bytes", .present(external: Data(repeating: 1, count: 65_537),
                               entries: [validEntry], globalFlags: 0), .aclLimit),
            ("entries", .present(external: Data([1]),
                                 entries: Array(repeating: validEntry, count: 129),
                                 globalFlags: 0), .aclLimit),
            ("qualifier", .present(external: Data([1]), entries: [
                ProjectFileWriteACLEntry(tag: UInt32(ACL_EXTENDED_ALLOW.rawValue),
                    qualifier: Data(), permissions: 0, flags: 0),
            ], globalFlags: 0), .aclInvalid),
            ("permission", .present(external: Data([1]), entries: [
                ProjectFileWriteACLEntry(tag: UInt32(ACL_EXTENDED_ALLOW.rawValue),
                    qualifier: validEntry.qualifier, permissions: UInt64.max, flags: 0),
            ], globalFlags: 0), .aclInvalid),
        ]
        for (label, acl, expected) in cases {
            let fs = ObservationFake(bytes: baseline); fs.aclResult = acl
            let observer = ProjectFileWriteSourceObserver(
                fileSystem: fs, userID: 501, groups: [20])
            XCTAssertThrowsError(try baseline.withUnsafeBytes {
                try observer.observe(descriptor: 41,
                    expectedIdentity: fs.stableStatus.identity, baseline: $0)
            }, label) { XCTAssertEqual($0 as? ProjectFileWriteObservationError, expected) }
            XCTAssertEqual(fs.listSizeQueries, 0, label)
        }
    }

    func testXattrListNameValueAndAggregateCeilingsDoNotOverAllocate() throws {
        let baseline = Data("source\n".utf8)
        let scenarios: [(String, (ObservationFake) -> Void,
                         ProjectFileWriteObservationError)] = [
            ("list", { $0.reportedListSize = 8_193 }, .xattrListLimit),
            ("unterminated", { $0.list = Data("name".utf8) }, .xattrNameInvalid),
            ("duplicate", { $0.list = Data("one\0one\0".utf8) }, .xattrNameInvalid),
            ("names", { $0.list = Data((0..<65).flatMap { _ in Array("a\0".utf8) }) },
             .xattrNameCount),
            ("value", {
                $0.list = Data("one\0".utf8)
                $0.reportedValueSizes[Data("one".utf8)] = 65_537
            }, .xattrValueLimit),
            ("aggregate", {
                $0.list = Data("one\0two\0three\0four\0five\0".utf8)
                for name in ["one", "two", "three", "four", "five"] {
                    $0.reportedValueSizes[Data(name.utf8)] = 65_536
                }
            }, .xattrAggregateLimit),
        ]
        for (label, configure, expected) in scenarios {
            let fs = ObservationFake(bytes: baseline); configure(fs)
            let observer = ProjectFileWriteSourceObserver(
                fileSystem: fs, userID: 501, groups: [20])
            XCTAssertThrowsError(try baseline.withUnsafeBytes {
                try observer.observe(descriptor: 41,
                    expectedIdentity: fs.stableStatus.identity, baseline: $0)
            }, label) { XCTAssertEqual($0 as? ProjectFileWriteObservationError, expected) }
            XCTAssertTrue(fs.listReadRequests.allSatisfy { $0 <= 8_192 }, label)
            XCTAssertTrue(fs.valueReadRequests.allSatisfy { $0 <= 65_536 }, label)
        }
    }

    func testProtectedXattrsAndGrowthAreRejectedWithoutRetry() throws {
        let baseline = Data("source\n".utf8)
        for name in ["com.apple.ResourceFork", "com.apple.decmpfs"] {
            let fs = ObservationFake(bytes: baseline)
            fs.list = Data((name + "\0").utf8)
            let observer = ProjectFileWriteSourceObserver(
                fileSystem: fs, userID: 501, groups: [20])
            XCTAssertThrowsError(try baseline.withUnsafeBytes {
                try observer.observe(descriptor: 41,
                    expectedIdentity: fs.stableStatus.identity, baseline: $0)
            }) { XCTAssertEqual($0 as? ProjectFileWriteObservationError, .protectedMetadata) }
            XCTAssertTrue(fs.valueReadRequests.isEmpty)
        }

        let growth = ObservationFake(bytes: baseline)
        growth.list = Data("one\0".utf8)
        growth.listMutationCall = 2
        let observer = ProjectFileWriteSourceObserver(
            fileSystem: growth, userID: 501, groups: [20])
        XCTAssertThrowsError(try baseline.withUnsafeBytes {
            try observer.observe(descriptor: 41,
                expectedIdentity: growth.stableStatus.identity, baseline: $0)
        }) { XCTAssertEqual($0 as? ProjectFileWriteObservationError, .xattrChanged) }
        XCTAssertEqual(growth.listReadRequests.count, 1)
    }

    func testValueGrowthAndEachMetadataStatusDriftAreRejectedWithoutRetry() throws {
        let baseline = Data("source\n".utf8)
        let name = Data("one".utf8)
        let valueGrowth = ObservationFake(bytes: baseline)
        valueGrowth.list = Data("one\0".utf8)
        valueGrowth.values[name] = Data("value".utf8)
        valueGrowth.valueSizeScripts[name] = [5, 6]
        let growthObserver = ProjectFileWriteSourceObserver(
            fileSystem: valueGrowth, userID: 501, groups: [20])
        XCTAssertThrowsError(try baseline.withUnsafeBytes {
            try growthObserver.observe(descriptor: 41,
                expectedIdentity: valueGrowth.stableStatus.identity, baseline: $0)
        }) { XCTAssertEqual($0 as? ProjectFileWriteObservationError, .xattrChanged) }
        XCTAssertEqual(valueGrowth.valueReadRequests, [5])
        XCTAssertEqual(valueGrowth.valueSizeQueryCounts[name], 2)

        for call in [3, 4] {
            let drift = ObservationFake(bytes: baseline)
            drift.statusMutationCall = call
            let observer = ProjectFileWriteSourceObserver(
                fileSystem: drift, userID: 501, groups: [20])
            XCTAssertThrowsError(try baseline.withUnsafeBytes {
                try observer.observe(descriptor: 41,
                    expectedIdentity: drift.stableStatus.identity, baseline: $0)
            }, "status call \(call)") {
                XCTAssertEqual($0 as? ProjectFileWriteObservationError, .sourceChanged)
            }
        }
    }

    func testAdditionalACLAndXattrSemanticRefusalsAreTypedAndBounded() throws {
        let baseline = Data("source\n".utf8)
        let qualifier = Data(repeating: 1, count: MemoryLayout<uuid_t>.size)
        let aclCases: [ProjectFileWriteACLObservation] = [
            .present(external: Data([1]), entries: [
                ProjectFileWriteACLEntry(tag: UInt32.max, qualifier: qualifier,
                                         permissions: 0, flags: 0),
            ], globalFlags: 0),
            .present(external: Data([1]), entries: [
                ProjectFileWriteACLEntry(tag: UInt32(ACL_EXTENDED_ALLOW.rawValue),
                                         qualifier: qualifier, permissions: 0,
                                         flags: UInt32.max),
            ], globalFlags: 0),
            .present(external: Data([1]), entries: [
                ProjectFileWriteACLEntry(tag: UInt32(ACL_EXTENDED_ALLOW.rawValue),
                                         qualifier: qualifier, permissions: 0, flags: 0),
            ], globalFlags: UInt32.max),
        ]
        for acl in aclCases {
            let fs = ObservationFake(bytes: baseline); fs.aclResult = acl
            let observer = ProjectFileWriteSourceObserver(
                fileSystem: fs, userID: 501, groups: [20])
            XCTAssertThrowsError(try baseline.withUnsafeBytes {
                try observer.observe(descriptor: 41,
                    expectedIdentity: fs.stableStatus.identity, baseline: $0)
            }) { error in
                XCTAssertTrue(error as? ProjectFileWriteObservationError == .aclInvalid
                    || error as? ProjectFileWriteObservationError == .aclLimit)
            }
        }

        let longName = ObservationFake(bytes: baseline)
        longName.list = Data(repeating: 97,
            count: ProjectFileWriteSourceObserver.Limits.xattrNameBytes + 1) + Data([0])
        let observer = ProjectFileWriteSourceObserver(
            fileSystem: longName, userID: 501, groups: [20])
        XCTAssertThrowsError(try baseline.withUnsafeBytes {
            try observer.observe(descriptor: 41,
                expectedIdentity: longName.stableStatus.identity, baseline: $0)
        }) { XCTAssertEqual($0 as? ProjectFileWriteObservationError, .xattrNameInvalid) }
        XCTAssertTrue(longName.valueReadRequests.isEmpty)
    }

    func testMaximumBaselineUsesOnlyChunkSizedReadsAndOverflowFailsBeforeRead() throws {
        let maximum = Data(repeating: 0x61, count: EditorTextLimits.maximumFileBytes)
        let accepted = ObservationFake(bytes: maximum)
        let observer = ProjectFileWriteSourceObserver(
            fileSystem: accepted, userID: 501, groups: [20])
        _ = try maximum.withUnsafeBytes {
            try observer.observe(descriptor: 41,
                expectedIdentity: accepted.stableStatus.identity, baseline: $0)
        }
        XCTAssertEqual(accepted.maximumReadRequest, 16_384)
        XCTAssertEqual(accepted.readRequests.count,
                       EditorTextLimits.maximumFileBytes / 16_384)

        let overflow = Data(repeating: 0x61,
                            count: EditorTextLimits.maximumFileBytes + 1)
        let rejected = ObservationFake(bytes: overflow)
        let rejectedObserver = ProjectFileWriteSourceObserver(
            fileSystem: rejected, userID: 501, groups: [20])
        XCTAssertThrowsError(try overflow.withUnsafeBytes {
            try rejectedObserver.observe(descriptor: 41,
                expectedIdentity: rejected.stableStatus.identity, baseline: $0)
        }) { XCTAssertEqual($0 as? ProjectFileWriteObservationError, .byteLimit) }
        XCTAssertTrue(rejected.readRequests.isEmpty)
    }

    func testNativeACLAdapterRejectsBlobWithUnretainedEntryFlag() throws {
        let unknownEntryFlag = acl_flag_t(rawValue: 1 << 16)
        let acl = try makeNativeObservationACL(entryFlags: [unknownEntryFlag])
        defer { Darwin.acl_free(UnsafeMutableRawPointer(acl)) }
        XCTAssertEqual(Darwin.acl_valid(acl), 0,
                       "The native ACL accepts this flag, so semantic decoding must expose or reject it")
        guard let withoutUnknownFlag = Darwin.acl_dup(acl) else {
            return XCTFail("Could not duplicate the native ACL")
        }
        defer { Darwin.acl_free(UnsafeMutableRawPointer(withoutUnknownFlag)) }
        var entry: acl_entry_t?
        var flags: acl_flagset_t?
        XCTAssertEqual(Darwin.acl_get_entry(
            withoutUnknownFlag, Int32(ACL_FIRST_ENTRY.rawValue), &entry), 0)
        let duplicatedEntry = try XCTUnwrap(entry)
        XCTAssertEqual(Darwin.acl_get_flagset_np(
            UnsafeMutableRawPointer(duplicatedEntry), &flags), 0)
        let duplicatedFlags = try XCTUnwrap(flags)
        XCTAssertEqual(Darwin.acl_delete_flag_np(duplicatedFlags, unknownEntryFlag), 0)
        XCTAssertEqual(Darwin.acl_set_flagset_np(
            UnsafeMutableRawPointer(duplicatedEntry), duplicatedFlags), 0)
        XCTAssertNotEqual(try nativeACLExternal(acl),
                          try nativeACLExternal(withoutUnknownFlag),
                          "The unretained native flag must produce real external-blob divergence")

        let adapter = ProjectFileWriteObservationPOSIXFileSystem()
        XCTAssertThrowsError(try adapter.observeACL(
            acl,
            maximumBytes: ProjectFileWriteSourceObserver.Limits.aclBytes,
            maximumEntries: ProjectFileWriteSourceObserver.Limits.aclEntries
        )) {
            XCTAssertEqual($0 as? ProjectFileWriteObservationError, .aclInvalid)
        }
    }

    func testNativeACLAdapterCanonicalReconstructionRetainsKnownFlags() throws {
        let acl = try makeNativeObservationACL(
            entryFlags: [ACL_ENTRY_FILE_INHERIT],
            globalFlags: [ACL_FLAG_NO_INHERIT])
        defer { Darwin.acl_free(UnsafeMutableRawPointer(acl)) }

        let observed = try ProjectFileWriteObservationPOSIXFileSystem().observeACL(
            acl,
            maximumBytes: ProjectFileWriteSourceObserver.Limits.aclBytes,
            maximumEntries: ProjectFileWriteSourceObserver.Limits.aclEntries)
        guard case .present(_, let entries, let globalFlags) = observed else {
            return XCTFail("Expected a present ACL")
        }
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].flags, UInt32(ACL_ENTRY_FILE_INHERIT.rawValue))
        XCTAssertEqual(globalFlags, UInt32(ACL_FLAG_NO_INHERIT.rawValue))
    }
}

private func nativeACLExternal(_ acl: acl_t) throws -> Data {
    let size = Darwin.acl_size(acl)
    guard size > 0 else { throw ProjectFileWriteObservationError.filesystemFailure }
    var bytes = Data(count: Int(size))
    guard bytes.withUnsafeMutableBytes({
        Darwin.acl_copy_ext_native($0.baseAddress, acl, size)
    }) == size else {
        throw ProjectFileWriteObservationError.filesystemFailure
    }
    return bytes
}

private func makeNativeObservationACL(entryFlags: [acl_flag_t],
                                      globalFlags: [acl_flag_t] = []) throws -> acl_t {
    guard let initial = Darwin.acl_init(1) else {
        throw ProjectFileWriteObservationError.filesystemFailure
    }
    var acl: acl_t? = initial
    do {
        var entry: acl_entry_t?
        guard Darwin.acl_create_entry(&acl, &entry) == 0, let entry,
              Darwin.acl_set_tag_type(entry, ACL_EXTENDED_ALLOW) == 0 else {
            throw ProjectFileWriteObservationError.filesystemFailure
        }
        var qualifier = UUID().uuid
        guard withUnsafeBytes(of: &qualifier, {
            Darwin.acl_set_qualifier(entry, $0.baseAddress)
        }) == 0,
        Darwin.acl_set_permset_mask_np(
            entry, acl_permset_mask_t(ACL_READ_DATA.rawValue)) == 0 else {
            throw ProjectFileWriteObservationError.filesystemFailure
        }
        var flagSet: acl_flagset_t?
        guard Darwin.acl_get_flagset_np(UnsafeMutableRawPointer(entry), &flagSet) == 0,
              let flagSet else {
            throw ProjectFileWriteObservationError.filesystemFailure
        }
        for flag in entryFlags {
            guard Darwin.acl_add_flag_np(flagSet, flag) == 0 else {
                throw ProjectFileWriteObservationError.filesystemFailure
            }
        }
        guard Darwin.acl_set_flagset_np(UnsafeMutableRawPointer(entry), flagSet) == 0,
              let acl else {
            throw ProjectFileWriteObservationError.filesystemFailure
        }
        var aclFlagSet: acl_flagset_t?
        guard Darwin.acl_get_flagset_np(UnsafeMutableRawPointer(acl), &aclFlagSet) == 0,
              let aclFlagSet else {
            throw ProjectFileWriteObservationError.filesystemFailure
        }
        for flag in globalFlags {
            guard Darwin.acl_add_flag_np(aclFlagSet, flag) == 0 else {
                throw ProjectFileWriteObservationError.filesystemFailure
            }
        }
        guard Darwin.acl_set_flagset_np(UnsafeMutableRawPointer(acl), aclFlagSet) == 0 else {
            throw ProjectFileWriteObservationError.filesystemFailure
        }
        return acl
    } catch {
        if let acl { Darwin.acl_free(UnsafeMutableRawPointer(acl)) }
        throw error
    }
}

private final class ObservationFake: ProjectFileWriteObservationFileSystem,
    @unchecked Sendable {
    private let lock = NSLock()
    private let bytes: Data
    let stableStatus: ProjectFileWriteObservationStatus
    var localAPFS = true
    var aclResult: ProjectFileWriteACLObservation = .absent
    var list = Data()
    var values = [Data: Data]()
    var reportedListSize: Int?
    var reportedValueSizes = [Data: Int]()
    var valueSizeScripts = [Data: [Int]]()
    private(set) var valueSizeQueryCounts = [Data: Int]()
    var overrideReportedSize: Int?
    var statusMutationCall: Int?
    var listMutationCall: Int?
    private(set) var maximumReadRequest = 0
    private(set) var readRequests = [Int]()
    private(set) var aclCalls = 0
    private(set) var listSizeQueries = 0
    private(set) var listReadRequests = [Int]()
    private(set) var valueReadRequests = [Int]()
    private var statusCalls = 0

    init(bytes: Data, mutateStatus: ((inout Darwin.stat) -> Void)? = nil) {
        self.bytes = bytes
        var status = Darwin.stat()
        status.st_dev = 7; status.st_ino = 9; status.st_gen = 3
        status.st_mode = mode_t(S_IFREG) | 0o644
        status.st_nlink = 1; status.st_uid = 501; status.st_gid = 20
        status.st_size = off_t(bytes.count)
        mutateStatus?(&status)
        stableStatus = try! ProjectFileWriteObservationStatus(status)
    }

    func status(_ descriptor: Int32) throws -> ProjectFileWriteObservationStatus {
        _ = descriptor
        lock.lock(); defer { lock.unlock() }
        statusCalls += 1
        guard statusCalls == statusMutationCall else {
            if let overrideReportedSize {
                var raw = Darwin.stat(); raw.st_dev = 7; raw.st_ino = 9; raw.st_gen = 3
                raw.st_mode = mode_t(S_IFREG) | 0o644; raw.st_nlink = 1
                raw.st_uid = 501; raw.st_gid = 20; raw.st_size = off_t(overrideReportedSize)
                return try ProjectFileWriteObservationStatus(raw)
            }
            return stableStatus
        }
        var raw = Darwin.stat(); raw.st_dev = 7; raw.st_ino = 9; raw.st_gen = 3
        raw.st_mode = mode_t(S_IFREG) | 0o644; raw.st_nlink = 1
        raw.st_uid = 501; raw.st_gid = 20; raw.st_size = off_t(stableStatus.byteCount)
        raw.st_mtimespec.tv_nsec = 1
        return try ProjectFileWriteObservationStatus(raw)
    }

    func isLocalAPFS(_ descriptor: Int32) throws -> Bool { _ = descriptor; return localAPFS }

    func read(_ descriptor: Int32, offset: Int64, maximumByteCount: Int) throws -> Data {
        _ = descriptor
        lock.lock(); readRequests.append(maximumByteCount)
        maximumReadRequest = max(maximumReadRequest, maximumByteCount); lock.unlock()
        let start = Int(offset)
        guard start < bytes.count else { return Data() }
        return bytes.subdata(in: start..<min(bytes.count, start + maximumByteCount))
    }

    func acl(_ descriptor: Int32, maximumBytes: Int,
             maximumEntries: Int) throws -> ProjectFileWriteACLObservation {
        _ = descriptor; _ = maximumBytes; _ = maximumEntries
        lock.lock(); aclCalls += 1; lock.unlock(); return aclResult
    }

    func xattrListSize(_ descriptor: Int32) throws -> Int {
        _ = descriptor
        lock.lock(); defer { lock.unlock() }
        listSizeQueries += 1
        if listSizeQueries == listMutationCall { return list.count + 1 }
        return reportedListSize ?? list.count
    }

    func xattrList(_ descriptor: Int32, byteCount: Int) throws -> Data {
        _ = descriptor
        lock.lock(); listReadRequests.append(byteCount); lock.unlock()
        return list
    }

    func xattrValueSize(_ descriptor: Int32, name: Data) throws -> Int {
        _ = descriptor
        lock.lock(); defer { lock.unlock() }
        let query = valueSizeQueryCounts[name, default: 0]
        valueSizeQueryCounts[name] = query + 1
        if let script = valueSizeScripts[name], !script.isEmpty {
            return script[min(query, script.count - 1)]
        }
        return reportedValueSizes[name] ?? values[name]?.count ?? 0
    }

    func xattrValue(_ descriptor: Int32, name: Data, byteCount: Int) throws -> Data {
        _ = descriptor
        lock.lock(); valueReadRequests.append(byteCount); lock.unlock()
        return values[name] ?? Data(count: byteCount)
    }
}

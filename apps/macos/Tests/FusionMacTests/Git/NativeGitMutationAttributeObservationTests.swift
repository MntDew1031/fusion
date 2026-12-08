import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeGitMutationAttributeObservationTests: XCTestCase {
    func testRealNestedAbsenceWithRawSlicesAndNoLeafOpens() throws {
        let f = try Fixture(); defer { f.close() }
        try f.directory("tab\tline\n/deep")
        let raw = Data([255]) + Data("tab\tline\n/deep/file".utf8)
        let probe = Probe(), observer = f.observer(probe)
        let snapshot = try observer.capture(root: f.fd, expectedRoot: f.identity, selectedPath: raw.dropFirst(), index: nil, check: {})
        try observer.revalidate(snapshot, root: f.fd, index: nil, check: {})
        XCTAssertEqual(probe.fileOpens, 0); XCTAssertEqual(probe.reads, 0)
        XCTAssertGreaterThan(probe.directoryOpens, 0)
        XCTAssertEqual(probe.openDescriptors.count, 0)
        f.assertReleased()
    }

    func testEveryRelevantWorkingLocationRefusesIncludingEmptyFiles() throws {
        for location in [".gitattributes", "a/.gitattributes", "a/b/.gitattributes", ".git/info/attributes"] {
            let f = try Fixture(); defer { f.close() }
            try f.directory("a/b")
            try Data().write(to: f.url(location))
            let probe = Probe()
            assertFailure(.attributesPresent) { try f.capture("a/b/file", probe: probe) }
            XCTAssertEqual(probe.fileOpens, 0); XCTAssertEqual(probe.reads, 0)
            f.assertReleased()
        }
    }

    func testExistingAttributeSymlinkFIFOHardlinkAndDirectoryNeverOpen() throws {
        for kind in ["symlink", "fifo", "hardlink", "directory"] {
            let f = try Fixture(); defer { f.close() }
            let attribute = f.url(".gitattributes")
            switch kind {
            case "symlink": try FileManager.default.createSymbolicLink(atPath: attribute.path, withDestinationPath: "missing-target")
            case "fifo": XCTAssertEqual(mkfifo(attribute.path, 0o600), 0)
            case "hardlink":
                let other = f.url("other")
                try Data("fixture".utf8).write(to: other)
                try FileManager.default.linkItem(at: other, to: attribute)
            default: try FileManager.default.createDirectory(at: attribute, withIntermediateDirectories: false)
            }
            let probe = Probe()
            assertFailure(.attributesPresent) { try f.capture("file", probe: probe) }
            XCTAssertEqual(probe.fileOpens, 0); XCTAssertEqual(probe.reads, 0)
            f.assertReleased()
        }
    }

    func testIndexFallbackRefusesEveryRelevantEntryRegardlessStageOrMode() throws {
        let f = try Fixture(); defer { f.close() }
        try f.directory("a/b")
        for name in [".gitattributes", "a/.gitattributes", "a/b/.gitattributes"] {
            for (mode, stage) in [(UInt32(0o100644), UInt16(0)), (0o100755, 0), (0o120000, 0),
                                   (0o100644, 1), (0o100644, 2), (0o100644, 3)] {
                let index = try projection([(Data(name.utf8), mode, stage)])
                let probe = Probe()
                assertFailure(.indexAttributesPresent) { try f.capture("a/b/file", index: index, probe: probe) }
                XCTAssertEqual(probe.lookups, 0, "Index refusal precedes filesystem traversal")
                f.assertReleased()
            }
        }
        // An empty working attribute cannot make an indexed source admissible.
        try Data().write(to: f.url("a/.gitattributes"))
        assertFailure(.indexAttributesPresent) {
            try f.capture("a/b/file", index: projection([(Data("a/.gitattributes".utf8), 0o100644, 0)]))
        }
    }

    func testUnrelatedIndexAndCaseDistinctSiblingAttributesAreNotRelevant() throws {
        let f = try Fixture(); defer { f.close() }
        try f.directory("a/b"); try f.directory("other")
        try Data("*.txt text".utf8).write(to: f.url("other/.gitattributes"))
        let index = try projection([(Data("A/.gitattributes".utf8), 0o100644, 0),
                                    (Data("a/b/file".utf8), 0o100644, 0),
                                    (Data("other/.gitattributes".utf8), 0o100644, 0)])
        // Case-only index spelling stays distinct; Unicode canonical ambiguity
        // is conservatively refused by the separate cases below.
        _ = try f.capture("a/b/file", index: index)
        let nonUTF8Index = try projection([(Data([255]) + Data("/.gitattributes".utf8), 0o100644, 0)])
        _ = try f.capture("a/b/file", index: nonUTF8Index)
        f.assertReleased()
    }

    func testCanonicallyEquivalentIndexedAttributesRefuseWithoutRewritingRawTargets() throws {
        let f = try Fixture(); defer { f.close() }
        let nfc = "caf\u{e9}", nfd = "cafe\u{301}"
        // No working directory is needed: indexed attributes must be refused
        // even before an absent intermediate filesystem component is walked.
        for (selected, indexed) in [(nfc, nfd), (nfd, nfc), (nfc, nfc), (nfd, nfd),
                                    ("\u{feff}" + nfd, "\u{feff}" + nfc)] {
            let index = try projection([(Data((indexed + "/.gitattributes").utf8), 0o100644, 0)])
            let probe = Probe()
            assertFailure(.indexAttributesPresent) { try f.capture(selected + "/file.txt", index: index, probe: probe) }
            XCTAssertEqual(probe.lookups, 0)
            f.assertReleased()
        }
        let unrelated = try projection([(Data("other/caf\u{e9}/.gitattributes".utf8), 0o100644, 0)])
        _ = try f.capture(nfd + "/file.txt", index: unrelated)
        let invalid = Data([255]) + Data((nfc + "/.gitattributes").utf8)
        _ = try f.capture(nfd + "/file.txt", index: projection([(invalid, 0o100644, 0)]))
        // Canonical spelling changes remain a different snapshot binding even
        // when the filesystem would resolve them to the same absent ancestors.
        let first = try f.capture(nfc + "/file.txt")
        let second = try f.capture(nfd + "/file.txt")
        XCTAssertNotEqual(first, second)
        f.assertReleased()
    }

    func testFilesystemCaseAliasAttributePresenceIsDetectedByActualLookup() throws {
        let f = try Fixture(); defer { f.close() }
        try Data().write(to: f.url(".GiTaTtRiBuTeS"))
        guard try ProjectContentPOSIXFileSystem().metadataIfPresent(at: Data(".gitattributes".utf8), in: f.fd) != nil else {
            throw XCTSkip("Case-sensitive volume: alias fixture is not applicable")
        }
        assertFailure(.attributesPresent) { try f.capture("file") }
        f.assertReleased()
    }

    func testMissingIntermediateIsBoundAndAppearanceCannotRemainAbsent() throws {
        let f = try Fixture(); defer { f.close() }
        let observer = f.observer()
        let snapshot = try f.capture("missing/deep/file")
        try observer.revalidate(snapshot, root: f.fd, index: nil, check: {})
        try f.directory("missing")
        assertFailure(.changed) { try observer.revalidate(snapshot, root: f.fd, index: nil, check: {}) }
        let nested = try f.capture("missing/deep/file")
        try f.directory("missing/deep")
        assertFailure(.changed) { try observer.revalidate(nested, root: f.fd, index: nil, check: {}) }
        let leafAbsent = try f.capture("missing/deep/file")
        try Data().write(to: f.url("missing/deep/.gitattributes"))
        assertFailure(.attributesPresent) { try observer.revalidate(leafAbsent, root: f.fd, index: nil, check: {}) }
        f.assertReleased()
    }

    func testIndexLockChangesDirectoryMetadataWithoutInvalidatingAbsenceIdentity() throws {
        let f = try Fixture(); defer { f.close() }
        let observer = f.observer(), snapshot = try f.capture("file")
        let git = f.url(".git")
        var before = Darwin.stat(); XCTAssertEqual(lstat(git.path, &before), 0)
        try Data("owned lock fixture".utf8).write(to: f.url(".git/index.lock"))
        var after = Darwin.stat(); XCTAssertEqual(lstat(git.path, &after), 0)
        XCTAssertEqual(before.st_ino, after.st_ino)
        try observer.revalidate(snapshot, root: f.fd, index: nil, check: {})
        try Data().write(to: f.url(".git/info/attributes"))
        assertFailure(.attributesPresent) { try observer.revalidate(snapshot, root: f.fd, index: nil, check: {}) }
        f.assertReleased()
    }

    func testDirectoryAndRootReplacementCannotReuseSnapshot() throws {
        let f = try Fixture(), other = try Fixture(); defer { f.close(); other.close() }
        try f.directory("a/b")
        let observer = f.observer(), snapshot = try f.capture("a/b/file")
        try FileManager.default.moveItem(at: f.url("a"), to: f.url("old-a"))
        try f.directory("a/b")
        assertFailure(.changed) { try observer.revalidate(snapshot, root: f.fd, index: nil, check: {}) }
        assertFailure(.changed) { try observer.revalidate(snapshot, root: other.fd, index: nil, check: {}) }
        let current = try f.capture("file")
        try FileManager.default.moveItem(at: f.url(".git/info"), to: f.url(".git/old-info"))
        try f.directory(".git/info")
        assertFailure(.changed) { try observer.revalidate(current, root: f.fd, index: nil, check: {}) }
        f.assertReleased(); other.assertReleased()
    }

    func testIndexRevalidationRescansRelevantEntriesAndBindsAbsentIndex() throws {
        let f = try Fixture(); defer { f.close() }
        let observer = f.observer(), absent = try f.capture("file")
        let empty = try projection([])
        assertFailure(.changed) { try observer.revalidate(absent, root: f.fd, index: empty, check: {}) }
        let present = try f.capture("file", index: empty)
        let attribute = try projection([(Data(".gitattributes".utf8), 0o100644, 0)])
        assertFailure(.indexAttributesPresent) { try observer.revalidate(present, root: f.fd, index: attribute, check: {}) }
        // Unrelated index equality is explicitly not this observer's authority.
        let unrelated = try projection([(Data("other".utf8), 0o100644, 0)])
        try observer.revalidate(present, root: f.fd, index: unrelated, check: {})
        f.assertReleased()
    }

    func testAppearanceBetweenPassesAndReplacementBeforeOpenRefuse() throws {
        let f = try Fixture(); defer { f.close() }
        try f.directory("a")
        var changed = false
        let appearance = Probe(afterLookup: { name, _, value in
            if name == Data("attributes".utf8), value == nil, !changed {
                changed = true
                try Data().write(to: f.url(".git/info/attributes"))
            }
        })
        assertFailure(.changed) { try f.capture("a/file", probe: appearance) }
        try FileManager.default.removeItem(at: f.url(".git/info/attributes"))
        changed = false
        let replacement = Probe(beforeOpen: { name, _ in
            if name == Data("a".utf8), !changed {
                changed = true
                try FileManager.default.moveItem(at: f.url("a"), to: f.url("old-a"))
                try f.directory("a")
            }
        })
        assertFailure(.changed) { try f.capture("a/file", probe: replacement) }
        XCTAssertEqual(appearance.openDescriptors.count, 0)
        XCTAssertEqual(replacement.openDescriptors.count, 0)
        f.assertReleased()
    }

    func testAppearanceAtFinalInfoLookupRechecksStillHeldParent() throws {
        let f = try Fixture(); defer { f.close() }
        var absentLookups = 0
        let probe = Probe(afterLookup: { name, _, metadata in
            if name == Data("attributes".utf8), metadata == nil {
                absentLookups += 1
                if absentLookups == 2 {
                    // This is the last nil lookup of the second/final pass.
                    // Only info's metadata changes, not the repository root.
                    try Data().write(to: f.url(".git/info/attributes"))
                }
            }
        })
        assertFailure(.changed) { try f.capture("file", probe: probe) }
        XCTAssertEqual(absentLookups, 2)
        XCTAssertEqual(probe.openDescriptors.count, 0)
        XCTAssertEqual(probe.fileOpens, 0); XCTAssertEqual(probe.reads, 0)
        f.assertReleased()
    }

    func testUnreadableMissingAndNonDirectoryParentsStayDistinct() throws {
        let f = try Fixture(); defer { f.close() }
        let failing = Probe(failLookup: true)
        XCTAssertThrowsError(try f.capture("file", probe: failing)) {
            XCTAssertEqual($0 as? ProjectFileContentError, .readFailed)
        }
        try Data().write(to: f.url("regular"))
        assertFailure(.unsupportedDirectory) { try f.capture("regular/file") }
        try FileManager.default.createSymbolicLink(atPath: f.url("alias").path, withDestinationPath: f.root.path)
        assertFailure(.unsupportedDirectory) { try f.capture("alias/file") }
        try FileManager.default.removeItem(at: f.url(".git/info"))
        let snapshot = try f.capture("file")
        try f.observer().revalidate(snapshot, root: f.fd, index: nil, check: {})
        try FileManager.default.removeItem(at: f.url(".git"))
        assertFailure(.changed) { try f.observer().revalidate(snapshot, root: f.fd, index: nil, check: {}) }
        _ = try f.capture("file") // Missing .git is an observation, not valid-repo proof.
        f.assertReleased()
    }

    func testCancellationOpenFailureAndBudgetExhaustionReleaseOnlyOwnedFDs() throws {
        let f = try Fixture(); defer { f.close() }
        try f.directory("a/b")
        let probe = Probe()
        enum Cancel: Error { case requested }
        XCTAssertThrowsError(try f.observer(probe).capture(root: f.fd, expectedRoot: f.identity,
            selectedPath: Data("a/b/file".utf8), index: nil, check: {
                if probe.directoryOpens > 0 { throw Cancel.requested }
            })) { XCTAssertTrue($0 is Cancel) }
        XCTAssertEqual(probe.openDescriptors.count, 0)
        let failure = Probe(beforeOpen: { _, _ in throw ProjectFileContentError.readFailed })
        XCTAssertThrowsError(try f.capture("a/b/file", probe: failure))
        f.assertReleased()
        let held = try f.budget.reserve([.init(.fileDescriptor, ProjectLimits.maximumFileDescriptors)])
        XCTAssertThrowsError(try f.capture("a/b/file"))
        XCTAssertEqual(f.budget.snapshot().count(.fileDescriptor), ProjectLimits.maximumFileDescriptors)
        held.release(); f.assertReleased()
    }

    func testFreshVolumeDeviceDatalessChecksAndMidCaptureMetadataChangeRefuse() throws {
        let f = try Fixture(); defer { f.close() }
        try f.directory("a")
        for probe in [Probe(local: false), Probe(dataless: true), Probe(foreignDevice: true)] {
            assertFailure(.unsupportedDirectory) { try f.capture("a/file", probe: probe) }
            f.assertReleased()
        }
        var touched = false
        let probe = Probe(afterLookup: { name, _, _ in
            if name == Data(".gitattributes".utf8), !touched {
                touched = true
                try Data().write(to: f.url("unrelated"))
            }
        })
        assertFailure(.changed) { try f.capture("file", probe: probe) }
        f.assertReleased()
    }

    func testPathFramingDepthAndGeneratedAttributeLengthAreBoundedBeforeSyscalls() throws {
        let f = try Fixture(); defer { f.close() }
        let prefix = Array(repeating: String(repeating: "a", count: 1020), count: 4).joined(separator: "/")
        for path in ["", "/absolute", "a//b", "a/../b", "a/./b", ".git/config", "a/.GiT/file", "a\0b",
                     Array(repeating: "a", count: 65).joined(separator: "/"),
                     String(repeating: "a", count: 4097), prefix + "/x"] {
            let probe = Probe()
            assertFailure(.unsupportedPath) { try f.capture(path, probe: probe) }
            XCTAssertEqual(probe.lookups, 0)
            f.assertReleased()
        }
        let deep = Array(repeating: "a", count: 64).joined(separator: "/")
        _ = try f.capture(deep) // Missing first parent, but every generated path is bounded.
        f.assertReleased()
    }

    private func assertFailure<T>(_ expected: NativeGitMutationAttributeObservation.Failure,
                                  file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> T) {
        XCTAssertThrowsError(try body(), file: file, line: line) {
            XCTAssertEqual($0 as? NativeGitMutationAttributeObservation.Failure, expected, file: file, line: line)
        }
    }

    /// Minimal synthetic index encoding; actual shared parser/checksum validates
    /// every supplied projection. No Git subprocess or unvalidated public value.
    private func projection(_ entries: [(Data, UInt32, UInt16)]) throws -> GitIndexValidation.Projection {
        func u32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        func u16(_ value: UInt16) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        var bytes = Data("DIRC".utf8) + u32(2) + u32(UInt32(entries.count))
        for (path, mode, stage) in entries.sorted(by: { $0.0.lexicographicallyPrecedes($1.0) }) {
            var entry = Data(repeating: 0, count: 24) + u32(mode) + Data(repeating: 0, count: 12)
            entry += Data(repeating: 1, count: 20) + u16(UInt16(path.count) | (stage << 12)) + path + Data([0])
            entry += Data(repeating: 0, count: (8 - entry.count % 8) % 8)
            bytes += entry
        }
        bytes += Data(Insecure.SHA1.hash(data: bytes))
        return try GitIndexValidation.project(bytes)
    }

    private final class Fixture {
        let root: URL, fd: Int32, identity: ProjectFileIdentity
        let budget = ProjectResourceBudget()
        init() throws {
            root = URL(fileURLWithPath: "/private/tmp/FusionGitAttributeObservation-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root.appendingPathComponent(".git/info"), withIntermediateDirectories: true)
            fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
            identity = try ProjectDescriptorIdentity.read(fd).fileIdentity
            guard try ProjectContentPOSIXFileSystem().isLocalAPFS(fd) else {
                Darwin.close(fd); try? FileManager.default.removeItem(at: root)
                throw XCTSkip("Actual local APFS fixture required")
            }
        }
        func url(_ path: String) -> URL { root.appendingPathComponent(path) }
        func directory(_ path: String) throws { try FileManager.default.createDirectory(at: url(path), withIntermediateDirectories: true) }
        func observer(_ probe: Probe? = nil) -> NativeGitMutationAttributeObservation {
            .init(fileSystem: probe ?? Probe(), budget: budget)
        }
        func capture(_ path: String, index: GitIndexValidation.Projection? = nil, probe: Probe? = nil) throws -> NativeGitMutationAttributeObservation.Snapshot {
            try observer(probe).capture(root: fd, expectedRoot: identity, selectedPath: Data(path.utf8), index: index, check: {})
        }
        func assertReleased(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(budget.snapshot().reservations, 0, file: file, line: line)
            XCTAssertGreaterThanOrEqual(fcntl(fd, F_GETFD), 0, file: file, line: line)
        }
        func close() { Darwin.close(fd); try? FileManager.default.removeItem(at: root) }
    }

    /// Internal synchronous test seam only; no observer call mutates the fixture
    /// unless the individual test explicitly installs one of these callbacks.
    private final class Probe: ProjectContentFileSystem, @unchecked Sendable {
        let posix = ProjectContentPOSIXFileSystem()
        let afterLookup: ((Data, Int32, ProjectContentMetadata?) throws -> Void)?
        let beforeOpen: ((Data, Int32) throws -> Void)?
        let failLookup: Bool, local: Bool, dataless: Bool, foreignDevice: Bool
        var lookups = 0, fileOpens = 0, reads = 0, directoryOpens = 0
        var openDescriptors = Set<Int32>()
        init(afterLookup: ((Data, Int32, ProjectContentMetadata?) throws -> Void)? = nil,
             beforeOpen: ((Data, Int32) throws -> Void)? = nil, failLookup: Bool = false,
             local: Bool = true, dataless: Bool = false, foreignDevice: Bool = false) {
            self.afterLookup = afterLookup; self.beforeOpen = beforeOpen; self.failLookup = failLookup
            self.local = local; self.dataless = dataless; self.foreignDevice = foreignDevice
        }
        func metadata(of descriptor: Int32) throws -> ProjectContentMetadata {
            var value = Darwin.stat()
            guard fstat(descriptor, &value) == 0 else { throw ProjectFileContentError.readFailed }
            if dataless { value.st_flags |= UInt32(SF_DATALESS) }
            return try ProjectContentMetadata(value)
        }
        func metadata(at name: Data, in descriptor: Int32) throws -> ProjectContentMetadata {
            guard let result = try metadataIfPresent(at: name, in: descriptor) else { throw ProjectFileContentError.changed }
            return result
        }
        func metadataIfPresent(at name: Data, in descriptor: Int32) throws -> ProjectContentMetadata? {
            lookups += 1
            if failLookup { throw ProjectFileContentError.readFailed }
            let result: ProjectContentMetadata?
            if foreignDevice {
                let terminated = name.map { CChar(bitPattern: $0) } + [0]
                var value = Darwin.stat()
                let status = terminated.withUnsafeBufferPointer { fstatat(descriptor, $0.baseAddress!, &value, AT_SYMLINK_NOFOLLOW) }
                if status == 0 { value.st_dev += 1; result = try ProjectContentMetadata(value) }
                else if errno == ENOENT { result = nil }
                else { throw ProjectFileContentError.readFailed }
            } else { result = try posix.metadataIfPresent(at: name, in: descriptor) }
            try afterLookup?(name, descriptor, result)
            return result
        }
        func isLocalAPFS(_ descriptor: Int32) throws -> Bool { if !local { return false }; return try posix.isLocalAPFS(descriptor) }
        func openDirectory(at name: Data, in descriptor: Int32) throws -> Int32 {
            try beforeOpen?(name, descriptor)
            let fd = try posix.openDirectory(at: name, in: descriptor)
            directoryOpens += 1; openDescriptors.insert(fd)
            return fd
        }
        func openFile(at name: Data, in descriptor: Int32) throws -> Int32 {
            fileOpens += 1; throw ProjectFileContentError.readFailed
        }
        func read(_ descriptor: Int32, offset: Int, count: Int) throws -> Data {
            reads += 1; throw ProjectFileContentError.readFailed
        }
        func close(_ descriptor: Int32) { openDescriptors.remove(descriptor); posix.close(descriptor) }
    }
}

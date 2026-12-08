import Darwin
import Foundation
import XCTest
import FusionCore
@testable import FusionMac

final class LocalDirectoryReaderTests: XCTestCase {
    func testAllTenThousandFlatEntriesReachableWithoutOpeningRegularFiles() async throws {
        let fixture = try ProjectDirectoryFixture()
        let directory = try fixture.flat()
        let budget = ProjectResourceBudget()
        let fs = ReaderObservedFileSystem()
        let lease = try ReaderTestLease(url: directory, budget: budget)
        let binding = try lease.binding()
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs, clock: ReaderFrozenClock())
        let entries = try await allPages(reader, first: reader.start(root: lease, binding: binding))
        XCTAssertEqual(entries.count, 10_000)
        XCTAssertEqual(Set(entries.map(\.id)).count, 10_000)
        XCTAssertTrue(entries.allSatisfy { $0.kind == .regularFile })
        XCTAssertTrue(fs.opens.allSatisfy { $0 == Data([46]) })
        XCTAssertEqual(fs.streams, 1)
        XCTAssertTrue(lease.isClosed)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testNestedTenThousandEntriesStayLazyUntilEachDirectoryIsRequested() async throws {
        let fixture = try ProjectDirectoryFixture()
        let directory = try fixture.nested()
        let budget = ProjectResourceBudget()
        let fs = ReaderObservedFileSystem()
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs, clock: ReaderFrozenClock())
        let root = try ReaderTestLease(url: directory, budget: budget)
        let rootBinding = try root.binding()
        let entries = try await allPages(reader, first: reader.start(root: root, binding: rootBinding))
        XCTAssertEqual(entries.count, 100)
        XCTAssertEqual(fs.streams, 1)
        XCTAssertTrue(fs.opens.allSatisfy { $0 == Data([46]) }, "No child was opened while listing its parent")
        var files = 0
        for entry in entries {
            let lease = try ReaderTestLease(url: directory, budget: budget, windowID: root.windowID,
                                           profileID: root.profileID, grantID: root.grantID)
            let binding = try lease.binding(path: entry.id.relativePath, identity: XCTUnwrap(entry.fileIdentity))
            files += try await allPages(reader, first: reader.start(root: lease, binding: binding)).count
        }
        XCTAssertEqual(files, 10_000)
        XCTAssertEqual(fs.streams, 101)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testHiddenScanBudgetReturnsEmptyPartialPagesAndEventuallyVisibleTail() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let fs = ReaderObservedFileSystem()
        fs.orderedNames = (0..<10_000).map { Data(".hidden-\($0)".utf8) } + [Data("tail".utf8)]
        fs.syntheticEntries = true
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs, clock: ReaderFrozenClock())
        let lease = try ReaderTestLease(url: fixture.root, budget: budget)
        let binding = try lease.binding()
        let first = try await reader.start(root: lease, binding: binding)
        XCTAssertEqual(first.entries, [])
        XCTAssertEqual(first.completeness, .partial)
        XCTAssertEqual(fs.reads, 4096)
        let second = try await reader.next(XCTUnwrap(first.nextCursor), expecting: binding)
        XCTAssertEqual(second.entries, [])
        XCTAssertEqual(second.completeness, .partial)
        XCTAssertEqual(fs.reads, 8192)
        let third = try await reader.next(XCTUnwrap(second.nextCursor), expecting: binding)
        XCTAssertEqual(third.entries.map(\.name.bytes), [Data("tail".utf8)])
        XCTAssertEqual(third.completeness, .complete)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testRawNamesRemainByteExactEvenWhenDisplayTextCollides() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let fs = ReaderObservedFileSystem()
        let names = [Data([0xff]), Data([0xfe]), Data("é".utf8), Data("e\u{301}".utf8)]
        fs.orderedNames = names; fs.syntheticEntries = true
        let lease = try ReaderTestLease(url: fixture.root, budget: budget)
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        let page = try await reader.start(root: lease, binding: lease.binding())
        XCTAssertEqual(page.entries.map(\.name.bytes), names)
        XCTAssertEqual(Set(page.entries.map(\.id)).count, 4)
        XCTAssertEqual(page.entries[0].displayName, page.entries[1].displayName)
        XCTAssertEqual(page.entries[2].displayName, page.entries[3].displayName)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testSiblingLeasesUseIndependentStreamsNotSharedDescriptorOffsets() async throws {
        let fixture = try ProjectDirectoryFixture()
        let directory = try fixture.flat(count: 700)
        let budget = ProjectResourceBudget()
        let original = try ReaderTestLease(url: directory, budget: budget)
        let first = ReaderTestLease(borrowing: original)
        let second = ReaderTestLease(borrowing: original)
        let reader = LocalDirectoryReader(budget: budget, clock: ReaderFrozenClock())
        async let a = allPages(reader, first: reader.start(root: first, binding: first.binding()))
        async let b = allPages(reader, first: reader.start(root: second, binding: second.binding()))
        let (entriesA, entriesB) = try await (a, b)
        XCTAssertEqual(entriesA.count, 700)
        XCTAssertEqual(entriesB.count, 700)
        XCTAssertEqual(Set(entriesA.map(\.name)), Set(entriesB.map(\.name)))
        XCTAssertFalse(original.isClosed)
        await original.close()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testSymlinksSpecialFilesAndExcludedDirectoriesAreOpaque() async throws {
        let fixture = try ProjectDirectoryFixture()
        let excluded = try fixture.makeDirectory("node_modules")
        try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent("link"), withDestinationURL: excluded)
        let fifo = fixture.root.appendingPathComponent("pipe")
        XCTAssertEqual(fifo.path.withCString { Darwin.mkfifo($0, 0o600) }, 0)
        let budget = ProjectResourceBudget()
        let fs = ReaderObservedFileSystem()
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        let lease = try ReaderTestLease(url: fixture.root, budget: budget)
        let page = try await reader.start(root: lease, binding: lease.binding())
        XCTAssertEqual(page.entries.first { $0.displayName == "link" }?.kind, .symbolicLink)
        XCTAssertEqual(page.entries.first { $0.displayName == "pipe" }?.kind, .special)
        let excludedEntry = try XCTUnwrap(page.entries.first { $0.displayName == "node_modules" })
        XCTAssertTrue(excludedEntry.isExcludedDirectory)
        for entry in page.entries {
            let child = try ReaderTestLease(url: fixture.root, budget: budget)
            let binding = try child.binding(path: entry.id.relativePath, identity: XCTUnwrap(entry.fileIdentity))
            await expect(.invalidPath) { try await reader.start(root: child, binding: binding) }
            XCTAssertTrue(child.isClosed)
        }
        XCTAssertTrue(fs.opens.allSatisfy { $0 == Data([46]) })
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testObservedDirectoryMutationInvalidatesContinuationAndClosesResources() async throws {
        let fixture = try ProjectDirectoryFixture()
        let directory = try fixture.flat(count: 700)
        let budget = ProjectResourceBudget()
        let reader = LocalDirectoryReader(budget: budget, clock: ReaderFrozenClock())
        let lease = try ReaderTestLease(url: directory, budget: budget)
        let binding = try lease.binding()
        let page = try await reader.start(root: lease, binding: binding)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("new-directory"), withIntermediateDirectories: false)
        await expect(.directoryChanged) { try await reader.next(XCTUnwrap(page.nextCursor), expecting: binding) }
        XCTAssertTrue(lease.isClosed)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testAncestorRenameBetweenReadAndPostcheckDiscardsPage() async throws {
        let fixture = try ProjectDirectoryFixture()
        let original = try fixture.makeDirectory("parent")
        let nested = original.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let budget = ProjectResourceBudget()
        let fs = ReaderObservedFileSystem()
        let once = ReaderOneShot()
        fs.beforeRead = { try once.run {
            try FileManager.default.moveItem(at: original, to: fixture.root.appendingPathComponent("moved"))
        } }
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        let lease = try ReaderTestLease(url: fixture.root, budget: budget)
        let fd = nested.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        let identity = try ProjectDescriptorIdentity.read(fd).fileIdentity
        Darwin.close(fd)
        let path = try ProjectRelativePath(components: ["parent", "child"].map { try ProjectRawName(bytes: Data($0.utf8)) })
        let binding = try lease.binding(path: path, identity: identity)
        await expect(.directoryChanged) { try await reader.start(root: lease, binding: binding) }
        XCTAssertTrue(lease.isClosed)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testReplacementBetweenMetadataAndOpenCannotRedirectTraversal() async throws {
        let fixture = try ProjectDirectoryFixture()
        let target = try fixture.makeDirectory("target")
        let budget = ProjectResourceBudget()
        let lease = try ReaderTestLease(url: fixture.root, budget: budget)
        let targetMetadata = try ReaderPOSIXFileSystem().metadata(at: Data("target".utf8), in: lease.descriptor)
        let once = ReaderOneShot()
        let fs = ReaderObservedFileSystem()
        fs.beforeOpen = { name in if name == Data("target".utf8) { try once.run {
            try FileManager.default.moveItem(at: target, to: fixture.root.appendingPathComponent("old"))
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        } } }
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        let path = try ProjectRelativePath(components: [ProjectRawName(bytes: Data("target".utf8))])
        let binding = try lease.binding(path: path, identity: targetMetadata.identity.fileIdentity)
        await expect(.directoryChanged) { try await reader.start(root: lease, binding: binding) }
        XCTAssertEqual(fs.streams, 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testForgedMismatchedAndReplayedCursorsCannotAdvanceLiveStream() async throws {
        let fixture = try ProjectDirectoryFixture()
        let directory = try fixture.flat(count: 700)
        let budget = ProjectResourceBudget()
        let lease = try ReaderTestLease(url: directory, budget: budget)
        let binding = try lease.binding()
        let reader = LocalDirectoryReader(budget: budget, clock: ReaderFrozenClock())
        let first = try await reader.start(root: lease, binding: binding)
        let cursor = try XCTUnwrap(first.nextCursor)
        await expect(.invalidCursor) { try await reader.next(DirectoryCursor(binding: binding), expecting: binding) }
        let changed = try lease.binding(paneID: binding.paneID, generation: 2)
        await expect(.invalidCursor) { try await reader.next(cursor, expecting: changed) }
        let second = try await reader.next(cursor, expecting: binding)
        await expect(.invalidCursor) { try await reader.next(cursor, expecting: binding) }
        XCTAssertEqual(Set(first.entries.map(\.id)).intersection(second.entries.map(\.id)).count, 0)
        await reader.close(try XCTUnwrap(second.nextCursor))
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testWrongOwnerAndRevokedLeaseAreConsumedBeforeFilesystemWork() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let fs = ReaderObservedFileSystem()
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        let lease = try ReaderTestLease(url: fixture.root, budget: budget)
        let other = try ReaderTestLease(url: fixture.root, budget: budget)
        let wrong = try other.binding()
        await expect(.wrongOwner) { try await reader.start(root: lease, binding: wrong) }
        XCTAssertTrue(lease.isClosed)
        other.revoke()
        await expect(.permissionLost) { try await reader.start(root: other, binding: other.binding()) }
        XCTAssertEqual(fs.opens, [])
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testCrossVolumeEntryFailsWithoutOpeningIt() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let fs = ReaderObservedFileSystem()
        fs.orderedNames = [Data("mount".utf8)]; fs.syntheticEntries = true; fs.spoofDeviceForEntries = true
        let lease = try ReaderTestLease(url: fixture.root, budget: budget)
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        await expect(.unsupportedVolume) { try await reader.start(root: lease, binding: lease.binding()) }
        XCTAssertTrue(fs.opens.allSatisfy { $0 == Data([46]) })
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    private func allPages(_ reader: LocalDirectoryReader, first: DirectoryPage) async throws -> [ProjectEntry] {
        var page = first
        var entries = page.entries
        var count = 0
        while let cursor = page.nextCursor {
            XCTAssertLessThanOrEqual(page.entries.count, 256)
            count += 1
            guard count < 1000 else { XCTFail("Cursor failed to terminate"); break }
            page = try await reader.next(cursor, expecting: page.binding)
            entries.append(contentsOf: page.entries)
        }
        XCTAssertEqual(page.completeness, .complete)
        return entries
    }

    private func expect(_ expected: ProjectError, _ operation: () async throws -> DirectoryPage,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do { _ = try await operation(); XCTFail("Expected \(expected)", file: file, line: line) }
        catch { XCTAssertEqual(error as? ProjectError, expected, file: file, line: line) }
    }
}

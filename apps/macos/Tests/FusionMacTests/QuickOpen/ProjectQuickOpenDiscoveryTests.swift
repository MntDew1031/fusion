import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class ProjectQuickOpenDiscoveryTests: XCTestCase {
    func testExplorerSearchListsNestedFolderNamesAndFilesWithSpacesWithoutFollowingExcludedFolders() async throws {
        let fixture = try ProjectDirectoryFixture()
        for path in ["My Sources/Nested Folder/hello world.swift", "node_modules/hidden.txt"] {
            let file = fixture.root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("unchanged".utf8).write(to: file)
        }
        let budget = ProjectResourceBudget()
        let root = try ReaderTestLease(url: fixture.root, budget: budget)
        let fs = ReaderObservedFileSystem()
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        let discovery = makeDiscovery(root: root, reader: reader, budget: budget)
        var entries: [ProjectEntry] = []; var status = ProjectQuickOpenDiscovery.Status.searching
        discovery.start(includingDirectories: true) { entries = $0; status = $1 }
        await discovery.waitForScan()
        let names = Set(entries.map { $0.id.relativePath.components.map(\.displayName).joined(separator: "/") })
        XCTAssertTrue(names.isSuperset(of: ["My Sources", "My Sources/Nested Folder", "My Sources/Nested Folder/hello world.swift"]))
        XCTAssertFalse(names.contains("node_modules/hidden.txt"))
        XCTAssertEqual(status, .complete)
        XCTAssertFalse(fs.opens.contains(Data("hello world.swift".utf8)))
        await discovery.retire().value; await root.close(); await reader.shutdown()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testNestedFilesAreFoundWithoutReadingContentsOrExpandingVisibleTree() async throws {
        let fixture = try ProjectDirectoryFixture()
        for path in ["Sources/Config.swift", "Tests/Config.swift", ".github/build.yml", "node_modules/ignored.js"] {
            let file = fixture.root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("unchanged".utf8).write(to: file)
        }
        try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent("linked"),
            withDestinationURL: fixture.root.appendingPathComponent("Sources"))
        let budget = ProjectResourceBudget()
        let root = try ReaderTestLease(url: fixture.root, budget: budget)
        let fs = ReaderObservedFileSystem()
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        let visible = ProjectTreeStore(windowID: root.windowID, paneID: UUID(), reader: reader, budget: budget)
        let discovery = makeDiscovery(root: root, reader: reader, budget: budget)
        var entries: [ProjectEntry] = []; var status = ProjectQuickOpenDiscovery.Status.searching
        discovery.start { entries = $0; status = $1 }
        await discovery.waitForScan()
        XCTAssertEqual(Set(entries.map { $0.id.relativePath.components.map(\.displayName).joined(separator: "/") }),
                       ["Sources/Config.swift", "Tests/Config.swift"])
        XCTAssertEqual(status, .complete)
        XCTAssertTrue(visible.directories.isEmpty)
        XCTAssertTrue(visible.expanded.isEmpty)
        XCTAssertFalse(fs.opens.contains(Data("Config.swift".utf8)))
        XCTAssertFalse(fs.opens.contains(Data("linked".utf8)))
        XCTAssertFalse(fs.opens.contains(Data("node_modules".utf8)))
        XCTAssertGreaterThan(budget.snapshot().count(.loadedNode), 0)
        await discovery.retire().value
        await root.close(); await reader.shutdown()
        XCTAssertTrue(discovery.isSettled)
        XCTAssertEqual(budget.snapshot().reservations, 0)
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("Sources/Config.swift")), Data("unchanged".utf8))
    }

    func testDepthLimitIsPartialAndDoesNotHideSiblingFiles() async throws {
        let fixture = try ProjectDirectoryFixture()
        for path in ["one/two/deep.txt", "sibling/top.txt"] {
            let file = fixture.root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        let budget = ProjectResourceBudget()
        let root = try ReaderTestLease(url: fixture.root, budget: budget)
        let reader = LocalDirectoryReader(budget: budget)
        let discovery = makeDiscovery(root: root, reader: reader, budget: budget,
            limits: .init(directories: 10, pages: 10, files: 100, depth: 1, duration: .seconds(10)))
        var entries: [ProjectEntry] = []; var status = ProjectQuickOpenDiscovery.Status.searching
        discovery.start { entries = $0; status = $1 }
        await discovery.waitForScan()
        XCTAssertEqual(entries.map(\.displayName), ["top.txt"])
        XCTAssertEqual(status, .partial)
        await discovery.retire().value; await root.close(); await reader.shutdown()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testExplorerFolderSearchMarksDepthLimitedResultsPartial() async throws {
        let fixture = try ProjectDirectoryFixture()
        try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent("parent/child"),
            withIntermediateDirectories: true)
        let budget = ProjectResourceBudget()
        let root = try ReaderTestLease(url: fixture.root, budget: budget)
        let reader = LocalDirectoryReader(budget: budget)
        let discovery = makeDiscovery(root: root, reader: reader, budget: budget,
            limits: .init(directories: 10, pages: 10, files: 100, depth: 1, duration: .seconds(10)))
        var entries: [ProjectEntry] = []; var status = ProjectQuickOpenDiscovery.Status.searching
        discovery.start(includingDirectories: true) { entries = $0; status = $1 }
        await discovery.waitForScan()
        XCTAssertTrue(entries.contains { $0.displayName == "parent" && $0.kind == .directory })
        XCTAssertEqual(status, .partial)
        await discovery.retire().value; await root.close(); await reader.shutdown()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testExplorerResultCapKeepsFirstRawPathsAndReportsPartial() async throws {
        let fixture = try ProjectDirectoryFixture()
        for name in ["zeta", "alpha", "middle"] {
            try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent(name),
                withIntermediateDirectories: true)
        }
        let budget = ProjectResourceBudget()
        let root = try ReaderTestLease(url: fixture.root, budget: budget)
        let reader = LocalDirectoryReader(budget: budget)
        let discovery = makeDiscovery(root: root, reader: reader, budget: budget,
            limits: .init(directories: 10, pages: 10, files: 2, depth: 2, duration: .seconds(10)))
        var entries: [ProjectEntry] = []; var status = ProjectQuickOpenDiscovery.Status.searching
        discovery.start(includingDirectories: true) { entries = $0; status = $1 }
        await discovery.waitForScan()
        XCTAssertEqual(entries.map(\.displayName), ["alpha", "middle"])
        XCTAssertEqual(status, .partial)
        await discovery.retire().value; await root.close(); await reader.shutdown()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testReaderFailureIsNotReportedAsComplete() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let root = try ReaderTestLease(url: fixture.root, budget: budget)
        let fs = ReaderObservedFileSystem()
        fs.beforeRead = { throw ProjectError.permissionLost }
        let reader = LocalDirectoryReader(budget: budget, fileSystem: fs)
        let discovery = makeDiscovery(root: root, reader: reader, budget: budget)
        var status = ProjectQuickOpenDiscovery.Status.searching
        discovery.start { _, next in status = next }
        await discovery.waitForScan()
        guard case .unavailable = status else { XCTFail("Reader failure must stay visible"); return }
        await discovery.retire().value; await root.close(); await reader.shutdown()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testRetirementJoinsLateLeaseAndPreventsPublication() async throws {
        let fixture = try ProjectDirectoryFixture()
        let budget = ProjectResourceBudget()
        let root = try ReaderTestLease(url: fixture.root, budget: budget)
        let reader = LocalDirectoryReader(budget: budget)
        let gate = DiscoveryLeaseGate()
        let discovery = makeDiscovery(root: root, reader: reader, budget: budget, beforeLease: { await gate.hold() })
        var publications = 0
        discovery.start { _, _ in publications += 1 }
        await gate.waitForEntry()
        let retirement = discovery.retire()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(discovery.isSettled)
        XCTAssertEqual(publications, 0)
        await gate.release()
        await retirement.value
        XCTAssertTrue(discovery.isSettled)
        XCTAssertEqual(publications, 0)
        await root.close(); await reader.shutdown()
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    private func makeDiscovery(root: ReaderTestLease, reader: LocalDirectoryReader,
                               budget: ProjectResourceBudget,
                               limits: ProjectQuickOpenDiscovery.Limits = .standard,
                               beforeLease: @escaping @Sendable () async -> Void = {}) -> ProjectQuickOpenDiscovery {
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: root.windowID,
            profileID: root.profileID, grantID: root.grantID, grantRevision: root.grantRevision,
            rootIdentity: root.rootIdentity, displayName: "Fixture", persistence: .sessionOnly)
        return ProjectQuickOpenDiscovery(owner: nil, selection: selection, targetPaneID: UUID(),
            tree: ProjectTreeStore(windowID: root.windowID, paneID: UUID(), reader: reader, budget: budget),
            showHidden: false, leaseProvider: {
                await beforeLease()
                return ReaderTestLease(borrowing: root)
            }, limits: limits, ownerIsCurrent: { true })
    }
}

private actor DiscoveryLeaseGate {
    private var entered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var resume: CheckedContinuation<Void, Never>?
    func hold() async {
        entered = true
        entryWaiters.forEach { $0.resume() }; entryWaiters.removeAll()
        await withCheckedContinuation { resume = $0 }
    }
    func waitForEntry() async {
        if entered { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }
    func release() { resume?.resume(); resume = nil }
}

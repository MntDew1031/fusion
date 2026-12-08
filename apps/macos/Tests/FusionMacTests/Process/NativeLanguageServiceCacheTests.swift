import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeLanguageServiceCacheTests: XCTestCase {
    typealias Cache = NativeLanguageServiceCache

    func testPrivateCacheOwnsTwoDescriptorsAndRemovesNestedSourceKitLikeTree() async throws {
        let budget = ProjectResourceBudget()
        let cache = try Cache(budget: budget)
        defer { try? FileManager.default.removeItem(at: cache.root) }
        XCTAssertTrue(cache.root.path.hasPrefix("/private/tmp/FusionLanguageService-"))
        XCTAssertGreaterThanOrEqual(cache.descriptor, 0)
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 2)
        XCTAssertEqual(budget.snapshot().reservations, 1)
        XCTAssertEqual(try mode(of: cache.root) & 0o077, 0)

        let modules = cache.root.appendingPathComponent("sourcekit/modules/arm64", isDirectory: true)
        let records = cache.root.appendingPathComponent("sourcekit/index/records", isDirectory: true)
        try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        try Data("module".utf8).write(to: modules.appendingPathComponent("Main.swiftmodule"))
        try Data("record".utf8).write(to: records.appendingPathComponent("A.record"))

        let disposition = await cache.finishAfterDrain()
        XCTAssertEqual(disposition, .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.root.path))
        XCTAssertEqual(cache.descriptor, -1)
        XCTAssertEqual(cache.cleanupDisposition, .removed)
        assertReleased(budget)
    }

    func testConcurrentCleanupJoinsOneRemovalAndReleasesBudgetExactlyOnce() async throws {
        let budget = ProjectResourceBudget()
        let cache = try Cache(budget: budget)
        try Data("cache".utf8).write(to: cache.root.appendingPathComponent("state"))

        let results = await withTaskGroup(of: NativeLanguageServiceResourceDisposition.self,
                                          returning: [NativeLanguageServiceResourceDisposition].self) { group in
            for _ in 0..<8 { group.addTask { await cache.finishAfterDrain() } }
            var values: [NativeLanguageServiceResourceDisposition] = []
            for await result in group { values.append(result) }
            return values
        }
        XCTAssertTrue(results.allSatisfy { $0 == .removed })
        let repeated = await cache.finishAfterDrain()
        XCTAssertEqual(repeated, .removed)
        XCTAssertEqual(cache.descriptor, -1)
        XCTAssertEqual(cache.cleanupDisposition, .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.root.path))
        assertReleased(budget)
    }

    func testClaimIsSingleUseAndOrdinaryChildEditsKeepCacheValid() async throws {
        let budget = ProjectResourceBudget()
        let cache = try Cache(budget: budget)
        defer { try? FileManager.default.removeItem(at: cache.root) }
        try cache.claim()
        assertFailure(.alreadyClaimed) { try cache.claim() }
        try Data("first".utf8).write(to: cache.root.appendingPathComponent("incremental-state"))
        try FileManager.default.createDirectory(at: cache.root.appendingPathComponent("workspace", isDirectory: true),
                                                withIntermediateDirectories: false)
        try cache.revalidate()

        let disposition = await cache.finishAfterDrain()
        XCTAssertEqual(disposition, .removed)
        XCTAssertEqual(cache.descriptor, -1)
        assertReleased(budget)
    }

    func testReplacementWithRetainedDescriptorFailsAndCleanupRetainsBothNames() async throws {
        let budget = ProjectResourceBudget()
        let cache = try Cache(budget: budget)
        let original = cache.root
        let retained = original.deletingLastPathComponent().appendingPathComponent("retained-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: original)
            try? FileManager.default.removeItem(at: retained)
        }
        try FileManager.default.moveItem(at: original, to: retained)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])

        assertFailure(.changed) { try cache.revalidate() }
        let disposition = await cache.finishAfterDrain()
        XCTAssertEqual(disposition, .retained)
        XCTAssertEqual(cache.descriptor, -1)
        XCTAssertEqual(cache.cleanupDisposition, .retained)
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: retained.path))
        assertReleased(budget)
    }

    func testLinkAndSpecialFileRefusalsRetainCacheWithoutTouchingExternalTargets() async throws {
        let outside = try ExternalFixture(); defer { outside.remove() }
        let externalFile = outside.root.appendingPathComponent("sentinel")
        let externalDirectory = outside.root.appendingPathComponent("directory", isDirectory: true)
        try Data("outside bytes".utf8).write(to: externalFile)
        try FileManager.default.createDirectory(at: externalDirectory, withIntermediateDirectories: false)
        try Data("directory bytes".utf8).write(to: externalDirectory.appendingPathComponent("child"))

        let symlinkBudget = ProjectResourceBudget()
        let symlinkCache = try Cache(budget: symlinkBudget)
        defer { try? FileManager.default.removeItem(at: symlinkCache.root) }
        try FileManager.default.createSymbolicLink(at: symlinkCache.root.appendingPathComponent("file-link"),
                                                   withDestinationURL: externalFile)
        try FileManager.default.createSymbolicLink(at: symlinkCache.root.appendingPathComponent("directory-link", isDirectory: true),
                                                   withDestinationURL: externalDirectory)
        let symlinkDisposition = await symlinkCache.finishAfterDrain()
        XCTAssertEqual(symlinkDisposition, .retained)
        XCTAssertTrue(FileManager.default.fileExists(atPath: symlinkCache.root.path))
        XCTAssertEqual(try Data(contentsOf: externalFile), Data("outside bytes".utf8))
        XCTAssertEqual(try Data(contentsOf: externalDirectory.appendingPathComponent("child")), Data("directory bytes".utf8))
        assertReleased(symlinkBudget)

        let hardLinkBudget = ProjectResourceBudget()
        let hardLinkCache = try Cache(budget: hardLinkBudget)
        defer { try? FileManager.default.removeItem(at: hardLinkCache.root) }
        XCTAssertEqual(Darwin.link(externalFile.path, hardLinkCache.root.appendingPathComponent("hard-link").path), 0)
        let hardLinkDisposition = await hardLinkCache.finishAfterDrain()
        XCTAssertEqual(hardLinkDisposition, .retained)
        XCTAssertTrue(FileManager.default.fileExists(atPath: hardLinkCache.root.path))
        XCTAssertEqual(try Data(contentsOf: externalFile), Data("outside bytes".utf8))
        assertReleased(hardLinkBudget)

        let fifoBudget = ProjectResourceBudget()
        let fifoCache = try Cache(budget: fifoBudget)
        defer { try? FileManager.default.removeItem(at: fifoCache.root) }
        let fifo = fifoCache.root.appendingPathComponent("pipe")
        XCTAssertEqual(Darwin.mkfifo(fifo.path, 0o600), 0)
        let fifoDisposition = await fifoCache.finishAfterDrain()
        XCTAssertEqual(fifoDisposition, .retained)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fifoCache.root.path))
        assertReleased(fifoBudget)
    }

    func testLowerTraversalLimitsRetainAndReleaseDescriptors() async throws {
        let limits: [(Cache.Limits, (URL) throws -> Void)] = [
            (.init(entries: 1), { root in
                try Data("a".utf8).write(to: root.appendingPathComponent("one"))
                try Data("b".utf8).write(to: root.appendingPathComponent("two"))
            }),
            (.init(depth: 0), { root in
                try FileManager.default.createDirectory(at: root.appendingPathComponent("nested", isDirectory: true),
                                                        withIntermediateDirectories: false)
            }),
            (.init(nameBytes: 1), { root in
                try Data("bytes".utf8).write(to: root.appendingPathComponent("long-name"))
            }),
        ]

        for (limit, populate) in limits {
            let budget = ProjectResourceBudget()
            let cache = try Cache(budget: budget, limits: limit)
            defer { try? FileManager.default.removeItem(at: cache.root) }
            try populate(cache.root)
            let disposition = await cache.finishAfterDrain()
            XCTAssertEqual(disposition, .retained)
            XCTAssertEqual(cache.descriptor, -1)
            XCTAssertEqual(cache.cleanupDisposition, .retained)
            XCTAssertTrue(FileManager.default.fileExists(atPath: cache.root.path))
            assertReleased(budget)
        }
    }

    func testRootModeChangeInvalidatesAndRetainsCache() async throws {
        let budget = ProjectResourceBudget()
        let cache = try Cache(budget: budget)
        defer { try? FileManager.default.removeItem(at: cache.root) }
        XCTAssertEqual(Darwin.chmod(cache.root.path, 0o755), 0)

        assertFailure(.changed) { try cache.revalidate() }
        let disposition = await cache.finishAfterDrain()
        XCTAssertEqual(disposition, .retained)
        XCTAssertEqual(cache.descriptor, -1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.root.path))
        assertReleased(budget)
    }

    private func mode(of url: URL) throws -> mode_t {
        var value = stat()
        guard Darwin.lstat(url.path, &value) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return value.st_mode
    }

    private func assertFailure(_ expected: Cache.Failure, _ operation: () throws -> Void,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try operation(), file: file, line: line) {
            XCTAssertEqual($0 as? Cache.Failure, expected, file: file, line: line)
        }
    }

    private func assertReleased(_ budget: ProjectResourceBudget,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0, file: file, line: line)
        XCTAssertEqual(budget.snapshot().reservations, 0, file: file, line: line)
    }
}

private final class ExternalFixture {
    let root: URL

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/fusion-language-service-cache-external-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
    deinit { remove() }
}

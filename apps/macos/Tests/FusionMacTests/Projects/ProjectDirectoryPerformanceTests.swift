import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Opt-in measurements, never a wall-clock CI gate. All files are empty and
/// created beneath the existing unique, test-owned fixture directory.
final class ProjectDirectoryPerformanceTests: XCTestCase {
    func testFiveRunLocalProjectTreeBenchmark() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_PROJECT_BENCHMARK"] == "1" else {
            throw XCTSkip("Set FUSION_PROJECT_BENCHMARK=1 to run the five-run local-project benchmark")
        }
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let flat = try fixture.flat(), nested = try fixture.nested()
        var runs: [BenchmarkRun] = []
        for (shape, url) in [("flat-10000", flat), ("nested-100x100", nested)] {
            for ordinal in 1...5 {
                runs.append(try await measure(shape: shape, url: url, ordinal: ordinal))
            }
        }
        #if DEBUG
        let configuration = "debug"
        #else
        let configuration = "release"
        #endif
        let report = BenchmarkReport(
            hardwareModel: benchmarkSystemString("hw.model"),
            processor: benchmarkSystemString("machdep.cpu.brand_string"),
            os: ProcessInfo.processInfo.operatingSystemVersionString,
            processors: ProcessInfo.processInfo.processorCount,
            activeProcessors: ProcessInfo.processInfo.activeProcessorCount,
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            configuration: configuration,
            cacheState: "Fixtures created once; run 1 is first measured run, runs 2-5 repeat the same fixture. No cache flush or cold-cache claim.",
            runs: runs
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print("FUSION_PROJECT_BENCHMARK_RESULT " + String(decoding: try encoder.encode(report), as: UTF8.self))
    }

    @MainActor
    private func measure(shape: String, url: URL, ordinal: Int) async throws -> BenchmarkRun {
        let budget = ProjectResourceBudget(), observations = BenchmarkObservations()
        let storage = BenchmarkMemoryStorage()
        let bookmarks = BenchmarkBookmarks()
        let service = ProjectAccessService(storage: storage, bookmarks: bookmarks,
            opener: BenchmarkRootOpener(observations: observations), budget: budget,
            profileID: LocalProfileID())
        let reader = LocalDirectoryReader(budget: budget,
            fileSystem: BenchmarkFileSystem(observations: observations))
        let pages = BenchmarkPages(reader: reader, observations: observations)
        let window = UUID()
        let tree = ProjectTreeStore(windowID: window, paneID: UUID(), reader: pages, budget: budget)
        do {
            let prepared = try await service.prepareSelection(pickerURL: url, windowID: window, requestID: UUID())
            let selected = try await service.publishSelection(prepared)
            try await service.acknowledgeSelection(selected)
            await tree.setContext(.init(profileID: selected.profileID, grantID: selected.grantID,
                grantRevision: selected.grantRevision, rootIdentity: selected.rootIdentity), leaseProvider: {
                    try await service.childLease(grantID: selected.grantID, windowID: window)
                })
            let baseline = try benchmarkResidentBytes()
            let began = DispatchTime.now().uptimeNanoseconds
            tree.openRoot()
            await tree.waitForPendingRequests()
            let firstPageMilliseconds = benchmarkMilliseconds(since: began)
            let firstPageEntries = try settledDirectory(tree, path: .root).entries.count
            try await drain(tree, path: .root)
            if shape == "nested-100x100" {
                let groups = try settledDirectory(tree, path: .root).entries
                XCTAssertEqual(groups.count, 100)
                // Sequential user-like expansions keep demand bounded and do not
                // turn this test into a scheduler/concurrency stress benchmark.
                for entry in groups {
                    XCTAssertTrue(tree.expand(entry))
                    await tree.waitForPendingRequests()
                    try await drain(tree, path: entry.id.relativePath)
                }
            }
            let allPagesMilliseconds = benchmarkMilliseconds(since: began)
            let expectedNodes = shape == "flat-10000" ? 10_000 : 10_100
            let contents = validateLoadedTree(tree, expectedNodes: expectedNodes)
            let loaded = try benchmarkResidentBytes()
            let retained = budget.snapshot()
            XCTAssertEqual(retained.count(.loadedNode), expectedNodes)
            XCTAssertEqual(retained.count(.cursor), 0)
            XCTAssertEqual(retained.count(.activeEnumeration), 0)
            let observed = observations.snapshot()
            XCTAssertEqual(observed.streams, shape == "flat-10000" ? 1 : 101)
            XCTAssertLessThanOrEqual(observed.maximumPageEntries, ProjectLimits.maximumPageEntries)
            XCTAssertEqual(observed.mainThreadCalls, 0, "Observed root/reader metadata calls must remain off-main")

            let closeBegan = DispatchTime.now().uptimeNanoseconds
            await tree.close()
            await reader.shutdown()
            try await service.closeWindow(window)
            let closeMilliseconds = benchmarkMilliseconds(since: closeBegan)
            XCTAssertTrue(tree.directories.isEmpty)
            XCTAssertEqual(budget.snapshot().reservations, 0)
            let closed = try benchmarkResidentBytes()
            let bookmarkCounts = bookmarks.snapshot()
            XCTAssertEqual(bookmarkCounts.starts, 1)
            XCTAssertEqual(bookmarkCounts.stops, 1)
            XCTAssertEqual(bookmarkCounts.persistenceCalls, 0)
            let storageWrites = await storage.writeAttempts
            XCTAssertEqual(storageWrites, 0)
            return BenchmarkRun(shape: shape, run: ordinal, firstPageEntries: firstPageEntries,
                firstPageMilliseconds: firstPageMilliseconds, allPagesMilliseconds: allPagesMilliseconds,
                closeMilliseconds: closeMilliseconds, pages: observed.pages, partialPages: observed.partialPages,
                nodes: contents.nodes, uniqueNodes: contents.uniqueNodes, files: contents.files, streams: observed.streams,
                maximumPageEntries: observed.maximumPageEntries, observedAdapterCalls: observed.calls,
                observedMainThreadCalls: observed.mainThreadCalls, residentBaselineBytes: baseline,
                residentLoadedBytes: loaded, residentClosedBytes: closed,
                retainedNameBytes: retained.count(.retainedNameByte), closedReservations: budget.snapshot().reservations)
        } catch {
            await tree.close()
            await reader.shutdown()
            try? await service.closeWindow(window)
            throw error
        }
    }

    @MainActor
    private func settledDirectory(_ tree: ProjectTreeStore, path: ProjectRelativePath) throws -> ProjectTreeStore.Directory {
        let directory = try XCTUnwrap(tree.directories[path])
        guard directory.phase == .partial || directory.phase == .loaded || directory.phase == .empty else {
            XCTFail("Benchmark did not produce a readable directory: \(directory.phase)")
            throw BenchmarkFailure.unexpectedTreeState
        }
        return directory
    }

    @MainActor
    private func drain(_ tree: ProjectTreeStore, path: ProjectRelativePath) async throws {
        // Bounds test failure work as well as successful work; a stuck partial
        // result cannot silently make the optional benchmark drain forever.
        for _ in 0..<1_000 {
            let directory = try settledDirectory(tree, path: path)
            if directory.nextCursor == nil {
                XCTAssertEqual(directory.phase, directory.entries.isEmpty ? .empty : .loaded)
                return
            }
            tree.continueScanning(path)
            await tree.waitForPendingRequests()
        }
        XCTFail("Exceeded bounded continuation count")
        throw BenchmarkFailure.tooManyPages
    }

    @MainActor
    private func validateLoadedTree(_ tree: ProjectTreeStore, expectedNodes: Int) -> (nodes: Int, uniqueNodes: Int, files: Int) {
        let rows = tree.visibleRows
        let uniqueNodes = Set(rows.map(\.id)).count
        let files = rows.filter { $0.entry.kind == .regularFile }.count
        XCTAssertEqual(rows.count, expectedNodes)
        XCTAssertEqual(uniqueNodes, expectedNodes)
        XCTAssertEqual(files, 10_000)
        for directory in tree.directories.values {
            XCTAssertEqual(directory.phase, .loaded)
            XCTAssertNil(directory.nextCursor)
        }
        return (rows.count, uniqueNodes, files)
    }
}

private enum BenchmarkFailure: Error { case unexpectedTreeState, tooManyPages, unexpectedPersistence, residentMemoryUnavailable }

private struct BenchmarkReport: Encodable {
    let hardwareModel: String
    let processor: String
    let os: String
    let processors: Int
    let activeProcessors: Int
    let physicalMemoryBytes: UInt64
    let configuration: String
    let cacheState: String
    let runs: [BenchmarkRun]
}

private struct BenchmarkRun: Encodable {
    let shape: String
    let run: Int
    let firstPageEntries: Int
    let firstPageMilliseconds: Double
    let allPagesMilliseconds: Double
    let closeMilliseconds: Double
    let pages: Int
    let partialPages: Int
    let nodes: Int
    let uniqueNodes: Int
    let files: Int
    let streams: Int
    let maximumPageEntries: Int
    let observedAdapterCalls: Int
    let observedMainThreadCalls: Int
    let residentBaselineBytes: UInt64
    let residentLoadedBytes: UInt64
    let residentClosedBytes: UInt64
    let retainedNameBytes: Int
    let closedReservations: Int
}

private func benchmarkMilliseconds(since start: UInt64) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
}

private func benchmarkResidentBytes() throws -> UInt64 {
    var info = mach_task_basic_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { throw BenchmarkFailure.residentMemoryUnavailable }
    return UInt64(info.resident_size)
}

private func benchmarkSystemString(_ name: String) -> String {
    var count = 0
    guard sysctlbyname(name, nil, &count, nil, 0) == 0, count > 0, count < 4_096 else { return "unavailable" }
    var bytes = [CChar](repeating: 0, count: count)
    guard sysctlbyname(name, &bytes, &count, nil, 0) == 0 else { return "unavailable" }
    return String(cString: bytes)
}

/// Session-only selection must never ask this private, non-filesystem store to
/// persist. Returning nil supplies the same absent-profile state without disk IO.
private actor BenchmarkMemoryStorage: ProjectGrantStoring {
    private(set) var writeAttempts = 0
    func load() -> ProjectGrantDocument? { nil }
    func replace(_ record: ProjectGrantRecord, expecting prior: ProjectGrantRecord?) throws -> Bool {
        writeAttempts += 1; throw BenchmarkFailure.unexpectedPersistence
    }
    func remove(_ prior: ProjectGrantRecord) throws -> Bool {
        writeAttempts += 1; throw BenchmarkFailure.unexpectedPersistence
    }
}

/// No picker or real security-scope entitlement is available in this test host.
/// Only scope start/stop is simulated; root open and every validation are real.
private final class BenchmarkBookmarks: SecurityScopedBookmarking, @unchecked Sendable {
    struct Counts { var starts = 0; var stops = 0; var persistenceCalls = 0 }
    private let lock = NSLock()
    private var counts = Counts()
    func start(_ url: URL) -> Bool { lock.lock(); defer { lock.unlock() }; counts.starts += 1; return true }
    func stop(_ url: URL) { lock.lock(); defer { lock.unlock() }; counts.stops += 1 }
    func createReadWrite(_ url: URL) throws -> Data { try createReadOnly(url) }
    func createReadOnly(_ url: URL) throws -> Data {
        lock.lock(); defer { lock.unlock() }; counts.persistenceCalls += 1; throw BenchmarkFailure.unexpectedPersistence
    }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        lock.lock(); defer { lock.unlock() }; counts.persistenceCalls += 1; throw BenchmarkFailure.unexpectedPersistence
    }
    func snapshot() -> Counts { lock.lock(); defer { lock.unlock() }; return counts }
}

private final class BenchmarkObservations: @unchecked Sendable {
    struct Snapshot {
        var calls = 0; var mainThreadCalls = 0; var streams = 0
        var pages = 0; var partialPages = 0; var maximumPageEntries = 0
    }
    private let lock = NSLock()
    private var value = Snapshot()
    func call(stream: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        value.calls += 1
        if Thread.isMainThread { value.mainThreadCalls += 1 }
        if stream { value.streams += 1 }
    }
    func page(_ page: DirectoryPage) {
        lock.lock(); defer { lock.unlock() }
        value.pages += 1
        if page.completeness == .partial { value.partialPages += 1 }
        value.maximumPageEntries = max(value.maximumPageEntries, page.entries.count)
    }
    func snapshot() -> Snapshot { lock.lock(); defer { lock.unlock() }; return value }
}

private struct BenchmarkRootOpener: ProjectSelectedRootOpening {
    let observations: BenchmarkObservations
    func open(_ pickerURL: URL, budget: ProjectResourceBudget) throws -> ProjectOpenedRoot {
        observations.call()
        return try ProjectSelectedRootOpener().open(pickerURL, budget: budget)
    }
    func validate(_ pickerURL: URL, opened: ProjectOpenedRoot, budget: ProjectResourceBudget) throws {
        observations.call()
        try ProjectSelectedRootOpener().validate(pickerURL, opened: opened, budget: budget)
    }
}

private struct BenchmarkFileSystem: ReaderFileSystem {
    let observations: BenchmarkObservations
    func metadata(of descriptor: Int32) throws -> ReaderMetadata {
        observations.call(); return try ReaderPOSIXFileSystem().metadata(of: descriptor)
    }
    func metadata(at name: Data, in descriptor: Int32) throws -> ReaderMetadata {
        observations.call(); return try ReaderPOSIXFileSystem().metadata(at: name, in: descriptor)
    }
    func openDirectory(at name: Data, in descriptor: Int32) throws -> Int32 {
        observations.call(); return try ReaderPOSIXFileSystem().openDirectory(at: name, in: descriptor)
    }
    func makeStream(owning descriptor: Int32) throws -> any ReaderDirectoryStream {
        observations.call(stream: true)
        return BenchmarkStream(stream: try ReaderPOSIXFileSystem().makeStream(owning: descriptor), observations: observations)
    }
    func close(_ descriptor: Int32) { observations.call(); ReaderPOSIXFileSystem().close(descriptor) }
}

private struct BenchmarkStream: ReaderDirectoryStream {
    let stream: any ReaderDirectoryStream
    let observations: BenchmarkObservations
    var descriptor: Int32 { stream.descriptor }
    func nextName() throws -> Data? { observations.call(); return try stream.nextName() }
    func close() { observations.call(); stream.close() }
}

private struct BenchmarkPages: ProjectDirectoryReading {
    let reader: LocalDirectoryReader
    let observations: BenchmarkObservations
    func start(root: any ProjectReaderRootLease, binding: ProjectCursorBinding) async throws -> DirectoryPage {
        let page = try await reader.start(root: root, binding: binding)
        observations.page(page); return page
    }
    func next(_ cursor: DirectoryCursor, expecting binding: ProjectCursorBinding) async throws -> DirectoryPage {
        let page = try await reader.next(cursor, expecting: binding)
        observations.page(page); return page
    }
    func close(_ cursor: DirectoryCursor) async { await reader.close(cursor) }
    func cancel(windowID: UUID, paneID: UUID) async { await reader.cancel(windowID: windowID, paneID: paneID) }
    func quiesce(windowID: UUID, paneID: UUID) async { await reader.quiesce(windowID: windowID, paneID: paneID) }
    func shutdown() async { await reader.shutdown() }
}

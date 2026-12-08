import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class ProjectRepositorySearchTests: XCTestCase {
    func testNamesAndContentsUseExactScopedRowsAndIgnoreSubtrees() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.write(".gitignore", "/blocked/\n*.tmp\n!keep.tmp\n**/local.cache\n")
        try fixture.write("nested/.gitignore", "/private.txt\n*.skip\n")
        try fixture.write("nested/.ignore", "*.secret\n")
        for path in ["keep.tmp", "ignored.tmp", ".git/config", "node_modules/dep.swift", "blocked/watch.swift",
                     "nested/visible.swift", "nested/private.txt", "nested/partial.skip", "nested/local.cache",
                     "nested/another.secret"] {
            try fixture.write(path, "scopeToken")
        }
        try fixture.write("nested/binary.bin", Data([0, 255]) + Data("scopeToken".utf8))
        try fixture.write("nested/.git", "scopeToken")
        let link = fixture.root.appendingPathComponent("nested/link.txt")
        try FileManager.default.createSymbolicLink(at: link,
            withDestinationURL: fixture.root.appendingPathComponent("keep.tmp"))

        let search = fixture.search(.contents, "scopeToken")
        let root = try await fixture.scan(.root, ["keep.tmp", "ignored.tmp", ".git", "node_modules", "blocked", "nested"], search)
        XCTAssertEqual(root.directories.map(\.displayName), ["nested"])
        XCTAssertEqual(root.matches.map(\.entry.displayName), ["keep.tmp"])
        let nested = try fixture.path("nested")
        let nestedPage = try await fixture.scan(nested, ["visible.swift", "private.txt", "partial.skip", "local.cache",
                                                        "another.secret", "binary.bin", "link.txt", ".git"], search)
        XCTAssertEqual(nestedPage.matches.map(\.entry.displayName), ["visible.swift"])
        let completion = await search.progress(.complete)
        XCTAssertEqual(completion.status, .complete)

        let names = fixture.search(.names, "nested/visible")
        _ = try await fixture.scan(.root, ["nested"], names)
        let nameResult = try await fixture.scan(nested, ["visible.swift", "private.txt"], names)
        XCTAssertEqual(nameResult.matches.map(\.entry.displayName), ["visible.swift"])
        XCTAssertNil(nameResult.matches.first?.line)
    }

    func testResultByteAndFileLimitsAreDistinctAndExplicit() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for i in 1...3 { try fixture.write("file\(i).txt", "visible") }
        let names = ["file1.txt", "file2.txt", "file3.txt"]
        let resultCap = fixture.search(.contents, "visible", limits: .init(results: 2, bytes: 900, fileBytes: 100))
        let resultPage = try await fixture.scan(.root, names, resultCap)
        XCTAssertEqual(resultPage.matches.count, 2)
        XCTAssertEqual(resultPage.stop, .limited(.results))

        let byteCap = fixture.search(.contents, "visible", limits: .init(results: 10, bytes: 8, fileBytes: 100))
        let bytePage = try await fixture.scan(.root, names, byteCap)
        XCTAssertEqual(bytePage.matches.count, 1)
        XCTAssertEqual(bytePage.stop, .limited(.bytes))
        let receipt = await byteCap.progress(.limited(.bytes))
        XCTAssertEqual(receipt.bytesScanned, 7)
        XCTAssertTrue(receipt.message.contains("Scanned byte limit"))

        let fileCap = fixture.search(.contents, "visible", limits: .init(results: 10, bytes: 900, fileBytes: 6))
        let filePage = try await fixture.scan(.root, names, fileCap)
        XCTAssertEqual(filePage.matches, [])
        let fileStatus = await fileCap.progress(.complete)
        XCTAssertEqual(fileStatus.status, .limited(.fileBytes))
    }

    func testCancelledSearchPublishesNoPageAfterItsLeaseReturns() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.write("candidate.swift", "struct Candidate {}")
        let search = fixture.search(.symbols, "Candidate")
        let entries = try fixture.entries(.root, ["candidate.swift"])
        let gate = fixture.lease.validation
        await gate.hold()
        let task = Task { try await search.scan(entries, directory: .root, directoryIdentity: fixture.lease.selection.rootIdentity) }
        await gate.waitForEntry()
        task.cancel()
        await gate.release()
        do {
            _ = try await task.value
            XCTFail("A cancelled scan must not publish a matching page")
        } catch is CancellationError {}
        let receipt = await search.progress(.cancelled)
        XCTAssertEqual(receipt.filesScanned, 0)
        XCTAssertEqual(receipt.bytesScanned, 0)
    }

    func testSymbolsExposeOnlyTheDeclarationNameAndLine() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.write("nested.swift", "// candidate filler\r\npublic struct SelectedCandidate {}\r  func unrelated() {}")
        let search = fixture.search(.symbols, "candidate")
        let page = try await fixture.scan(.root, ["nested.swift"], search)
        XCTAssertEqual(page.matches.map(\.symbol), ["SelectedCandidate"])
        XCTAssertEqual(page.matches.map(\.line), [2])
        let contents = fixture.search(.contents, "unrelated")
        let lastLine = try await fixture.scan(.root, ["nested.swift"], contents)
        XCTAssertEqual(lastLine.matches.map(\.line), [3])
    }

    func testUnreadableIgnoreRuleDoesNotSearchTheAffectedDirectory() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.write("matches.swift", "query")
        let marker = fixture.root.appendingPathComponent(".gitignore")
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: fixture.root.appendingPathComponent("matches.swift"))
        let search = fixture.search(.contents, "query")
        let page = try await fixture.scan(.root, ["matches.swift"], search)
        XCTAssertEqual(page.matches, [])
        XCTAssertEqual(page.stop, .limited(.ignoreRules))
    }

    func testIgnoreRuleChangeInvalidatesLaterPages() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.write("first.txt", "query")
        try fixture.write("second.txt", "query")
        let search = fixture.search(.contents, "query")
        let first = try await fixture.scan(.root, ["first.txt"], search)
        XCTAssertEqual(first.matches.map(\.entry.displayName), ["first.txt"])
        try fixture.write(".gitignore", "*.txt")
        let subsequent = try await fixture.scan(.root, ["second.txt"], search)
        XCTAssertEqual(subsequent.matches, [])
        XCTAssertEqual(subsequent.stop, .limited(.ignoreRules))
    }

    private final class Fixture: @unchecked Sendable {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-repository-search-" + UUID().uuidString, isDirectory: true)
        let lease: Lease

        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let fd = Darwin.open(root.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            let rootIdentity = try ProjectDescriptorIdentity.read(fd).fileIdentity
            lease = Lease(descriptor: fd, selection: ProjectSelectionContext(requestID: UUID(), windowID: UUID(),
                profileID: LocalProfileID(), grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: rootIdentity,
                displayName: "owned search fixture", persistence: .sessionOnly))
        }

        func path(_ path: String) throws -> ProjectRelativePath { try .checkpointPath(path) }

        func write(_ name: String, _ contents: String) throws { try write(name, Data(contents.utf8)) }

        func write(_ name: String, _ contents: Data) throws {
            let url = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url)
        }

        func search(_ mode: ProjectRepositorySearch.Mode, _ query: String,
                    limits: ProjectRepositorySearch.Limits = .standard) -> ProjectRepositorySearch {
            ProjectRepositorySearch(request: .init(query: query, mode: mode), lease: lease,
                                    budget: ProjectResourceBudget(), limits: limits)
        }

        func entries(_ directory: ProjectRelativePath, _ names: [String]) throws -> [ProjectEntry] {
            try names.map { name in
                let path = try directory.appending(ProjectRawName(bytes: Data(name.utf8)))
                var metadata = stat()
                let url = path.components.reduce(root) { $0.appendingPathComponent($1.displayName) }
                guard lstat(url.path, &metadata) == 0 else { throw POSIXError(.ENOENT) }
                let identity = try ProjectDescriptorIdentity(metadata: metadata)
                let kind: ProjectEntryKind = identity.isDirectory ? .directory :
                    (identity.fileType == mode_t(S_IFREG) ? .regularFile : .symbolicLink)
                return try ProjectEntry(id: .init(grantID: lease.selection.grantID, relativePath: path),
                                        kind: kind, fileIdentity: identity.fileIdentity)
            }
        }

        func scan(_ directory: ProjectRelativePath, _ names: [String],
                  _ search: ProjectRepositorySearch) async throws -> ProjectRepositorySearch.Page {
            let identity: ProjectFileIdentity
            if let parent = directory.parent, let name = directory.components.last {
                identity = try XCTUnwrap(entries(parent, [name.displayName]).first?.fileIdentity)
            } else {
                identity = lease.selection.rootIdentity
            }
            return try await search.scan(entries(directory, names), directory: directory, directoryIdentity: identity)
        }

        func remove() {
            Darwin.close(lease.descriptor)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private struct Lease: ProjectRepositoryReadLease {
        let selection: ProjectSelectionContext
        let descriptor: Int32
        let validation = ValidationGate()
        init(descriptor: Int32, selection: ProjectSelectionContext) {
            self.descriptor = descriptor
            self.selection = selection
        }
        func claim() async throws {}
        func validate() async throws { await validation.enter() }
        func closeAfterDrain() async {}
    }

    private actor ValidationGate {
        private var held = false
        private var pending: CheckedContinuation<Void, Never>?
        private var entered: CheckedContinuation<Void, Never>?

        func hold() { held = true }
        func enter() async {
            guard held else { return }
            await withCheckedContinuation {
                pending = $0
                entered?.resume()
                entered = nil
            }
        }
        func waitForEntry() async {
            if pending == nil { await withCheckedContinuation { entered = $0 } }
        }
        func release() {
            held = false
            pending?.resume()
            pending = nil
        }
    }
}

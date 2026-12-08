import Foundation
import XCTest
@testable import FusionCore

final class ProjectDirectoryModelTests: XCTestCase {
    func testCursorBindingEqualityIncludesEveryOwnershipAndRequestDimension() throws {
        let base = try binding()
        let variants = [
            try copy(base, profileID: LocalProfileID()), try copy(base, windowID: UUID()), try copy(base, paneID: UUID()),
            try copy(base, grantID: ProjectGrantID()), try copy(base, grantRevision: 2),
            try copy(base, relativePath: ProjectRelativePath(components: [raw("child")])),
            try copy(base, directoryIdentity: ProjectFileIdentity(bytes: Data([2]))),
            try copy(base, filter: ProjectDirectoryFilter(showHidden: true)),
            try copy(base, filter: ProjectDirectoryFilter(expandExcludedDirectories: true)), try copy(base, generation: 2)
        ]
        XCTAssertEqual(try copy(base), base)
        XCTAssertEqual(Set(variants + [base]).count, 11)
        let cursorID = UUID()
        for changed in variants {
            XCTAssertNotEqual(DirectoryCursor(id: cursorID, binding: base), DirectoryCursor(id: cursorID, binding: changed))
        }
        let composed = try copy(base, relativePath: ProjectRelativePath(components: [raw("é")]))
        let decomposed = try copy(base, relativePath: ProjectRelativePath(components: [raw("e\u{301}")]))
        XCTAssertNotEqual(composed, decomposed)
        XCTAssertThrowsError(try copy(base, grantRevision: 0))
    }

    func testPartialEmptyPageRequiresContinuationAndNeverClaimsEmptyDirectory() throws {
        let request = try binding(), cursor = DirectoryCursor(binding: request)
        let partial = try DirectoryPage(binding: request, entries: [], nextCursor: cursor, completeness: .partial)
        XCTAssertTrue(partial.isEmptyPage)
        XCTAssertEqual(partial.completeness, .partial)
        XCTAssertNotNil(partial.nextCursor)
        let complete = try DirectoryPage(binding: request, entries: [], nextCursor: nil, completeness: .complete)
        XCTAssertTrue(complete.isEmptyPage)
        XCTAssertEqual(complete.completeness, .complete)
        XCTAssertThrowsError(try DirectoryPage(binding: request, entries: [], nextCursor: nil, completeness: .partial))
        XCTAssertThrowsError(try DirectoryPage(binding: request, entries: [], nextCursor: cursor, completeness: .complete))
        let foreign = DirectoryCursor(binding: try copy(request, paneID: UUID()))
        XCTAssertThrowsError(try DirectoryPage(binding: request, entries: [], nextCursor: foreign, completeness: .partial))
    }

    func testEmptyTerminalContinuationDoesNotErasePreviouslyReturnedEntries() throws {
        let request = try binding()
        let first = try DirectoryPage(binding: request, entries: [entry("visible", binding: request)],
            nextCursor: DirectoryCursor(binding: request), completeness: .partial)
        let last = try DirectoryPage(binding: request, entries: [], nextCursor: nil, completeness: .complete)
        XCTAssertFalse(first.isEmptyPage)
        XCTAssertTrue(last.isEmptyPage, "Emptiness describes only the final page, not the whole directory")
        XCTAssertEqual((first.entries + last.entries).count, 1)
        XCTAssertEqual(last.completeness, .complete)
    }

    func testPageRejectsOverflowDuplicateIDsForeignGrantsAndNonChildren() throws {
        let request = try binding()
        let entries = try (0..<257).map { try entry("file-\($0)", binding: request) }
        XCTAssertEqual(try DirectoryPage(binding: request, entries: Array(entries.prefix(256)), nextCursor: nil, completeness: .complete).entries.count, 256)
        XCTAssertThrowsError(try DirectoryPage(binding: request, entries: entries, nextCursor: nil, completeness: .complete)) {
            XCTAssertEqual($0 as? ProjectError, .pageEntryLimit)
        }
        XCTAssertThrowsError(try DirectoryPage(binding: request, entries: [entries[0], entries[0]], nextCursor: nil, completeness: .complete))
        let foreign = try entry("file", binding: copy(request, grantID: ProjectGrantID()))
        XCTAssertThrowsError(try DirectoryPage(binding: request, entries: [foreign], nextCursor: nil, completeness: .complete))
        let nested = try entry("file", binding: copy(request, relativePath: ProjectRelativePath(components: [raw("directory")])))
        XCTAssertThrowsError(try DirectoryPage(binding: request, entries: [nested], nextCursor: nil, completeness: .complete))
        XCTAssertThrowsError(try ProjectEntry(id: ProjectNodeID(grantID: request.grantID, relativePath: .root), kind: .directory))
    }

    func testEntriesKeepByteDistinctNamesAndExposeOnlyMetadata() throws {
        let request = try binding()
        let one = try ProjectEntry(id: ProjectNodeID(grantID: request.grantID,
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data([255]))])), kind: .unknown)
        let two = try ProjectEntry(id: ProjectNodeID(grantID: request.grantID,
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data([254]))])), kind: .unknown)
        XCTAssertEqual(one.displayName, two.displayName)
        XCTAssertEqual(try DirectoryPage(binding: request, entries: [one, two], nextCursor: nil, completeness: .complete).entries.count, 2)
        XCTAssertTrue(try entry("vendor", binding: request, kind: .directory).isExcludedDirectory)
        XCTAssertFalse(try entry("vendor", binding: request, kind: .regularFile).isExcludedDirectory)
        XCTAssertFalse((request.directoryIdentity as Any) is Encodable)
        XCTAssertFalse((DirectoryCursor(binding: request) as Any) is Encodable)
        XCTAssertFalse((ProjectGrantState.remembered as Any) is Encodable)
        _ = try ProjectFileIdentity(bytes: Data(repeating: 1, count: 1024))
        XCTAssertThrowsError(try ProjectFileIdentity(bytes: Data()))
        XCTAssertThrowsError(try ProjectFileIdentity(bytes: Data(repeating: 1, count: 1025))) {
            XCTAssertEqual($0 as? ProjectError, .identityByteLimit)
        }
    }

    func testPageEnforcesItsHiddenNameFilterWithoutHidingExcludedDirectories() throws {
        let request = try binding(), hidden = try entry(".hidden", binding: request)
        XCTAssertThrowsError(try DirectoryPage(binding: request, entries: [hidden], nextCursor: nil, completeness: .complete)) {
            XCTAssertEqual($0 as? ProjectError, .invalidPage)
        }
        let showingHidden = try copy(request, filter: ProjectDirectoryFilter(showHidden: true))
        XCTAssertEqual(try DirectoryPage(binding: showingHidden, entries: [hidden], nextCursor: nil, completeness: .complete).entries, [hidden])
        let excluded = try entry("node_modules", binding: request, kind: .directory)
        XCTAssertEqual(try DirectoryPage(binding: request, entries: [excluded], nextCursor: nil, completeness: .complete).entries, [excluded],
                       "Exclusion blocks expansion by default, not the visible directory row")
    }

    func testTenThousandFlatModelEntriesRemainReachableAcrossBoundedPages() throws {
        let request = try binding()
        let fixture = try ProjectModelFixture.flatFiles(count: 10_000, grantID: request.grantID)
        var visited = Set<ProjectNodeID>()
        for offset in stride(from: 0, to: fixture.count, by: 256) {
            let end = min(offset + 256, fixture.count), done = end == fixture.count
            let page = try DirectoryPage(binding: request, entries: Array(fixture[offset..<end]),
                nextCursor: done ? nil : DirectoryCursor(binding: request), completeness: done ? .complete : .partial)
            XCTAssertLessThanOrEqual(page.entries.count, 256)
            for value in page.entries { XCTAssertTrue(visited.insert(value.id).inserted) }
        }
        XCTAssertEqual(visited.count, 10_000)
    }

    func testTenThousandNestedModelFilesHaveDistinctScopedNodesWithoutFilesystemAccess() throws {
        let request = try binding()
        let fixture = try ProjectModelFixture.nestedFiles(directoryCount: 100, filesPerDirectory: 100, grantID: request.grantID)
        XCTAssertEqual(fixture.count, 100)
        var visited = Set<ProjectNodeID>()
        for (directory, files) in fixture {
            let scope = try copy(request, relativePath: directory)
            let page = try DirectoryPage(binding: scope, entries: files, nextCursor: nil, completeness: .complete)
            XCTAssertEqual(page.entries.count, 100)
            for value in page.entries { XCTAssertTrue(visited.insert(value.id).inserted) }
        }
        XCTAssertEqual(visited.count, 10_000)
    }

    func testTenThousandHiddenModelEntriesProducePartialEmptyPagesBeforeCompletion() throws {
        let request = try binding()
        let fixture = try ProjectModelFixture.flatFiles(count: 10_000, grantID: request.grantID, prefix: ".hidden-")
        var pages: [DirectoryPage] = []
        for offset in stride(from: 0, to: fixture.count, by: ProjectLimits.maximumRawEntriesPerPage) {
            let end = min(offset + ProjectLimits.maximumRawEntriesPerPage, fixture.count), done = end == fixture.count
            let visible = fixture[offset..<end].filter { request.filter.includes($0.name) }
            pages.append(try DirectoryPage(binding: request, entries: visible,
                nextCursor: done ? nil : DirectoryCursor(binding: request), completeness: done ? .complete : .partial))
        }
        XCTAssertEqual(pages.count, 3)
        XCTAssertTrue(pages.allSatisfy(\.isEmptyPage))
        XCTAssertEqual(pages[0].completeness, .partial)
        XCTAssertEqual(pages[1].completeness, .partial)
        XCTAssertEqual(pages[2].completeness, .complete)
    }

    private func binding() throws -> ProjectCursorBinding {
        try ProjectCursorBinding(profileID: LocalProfileID(), windowID: UUID(), paneID: UUID(), grantID: ProjectGrantID(),
            grantRevision: 1, relativePath: .root, directoryIdentity: ProjectFileIdentity(bytes: Data([1])), generation: 1)
    }
    private func copy(_ value: ProjectCursorBinding, profileID: LocalProfileID? = nil, windowID: UUID? = nil, paneID: UUID? = nil,
                      grantID: ProjectGrantID? = nil, grantRevision: UInt64? = nil, relativePath: ProjectRelativePath? = nil,
                      directoryIdentity: ProjectFileIdentity? = nil, filter: ProjectDirectoryFilter? = nil,
                      generation: UInt64? = nil) throws -> ProjectCursorBinding {
        try ProjectCursorBinding(profileID: profileID ?? value.profileID, windowID: windowID ?? value.windowID,
            paneID: paneID ?? value.paneID, grantID: grantID ?? value.grantID, grantRevision: grantRevision ?? value.grantRevision,
            relativePath: relativePath ?? value.relativePath, directoryIdentity: directoryIdentity ?? value.directoryIdentity,
            filter: filter ?? value.filter, generation: generation ?? value.generation)
    }
    private func entry(_ name: String, binding: ProjectCursorBinding, kind: ProjectEntryKind = .regularFile) throws -> ProjectEntry {
        try ProjectEntry(id: ProjectNodeID(grantID: binding.grantID, relativePath: binding.relativePath.appending(raw(name))), kind: kind)
    }
    private func raw(_ name: String) throws -> ProjectRawName { try ProjectRawName(bytes: Data(name.utf8)) }
}

/// Synthetic fixture builder: constructs values only, never folders or file contents.
private enum ProjectModelFixture {
    static func flatFiles(count: Int, grantID: ProjectGrantID, prefix: String = "file-") throws -> [ProjectEntry] {
        try (0..<count).map { index in
            try ProjectEntry(id: ProjectNodeID(grantID: grantID,
                relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("\(prefix)\(index)".utf8))])), kind: .regularFile)
        }
    }
    static func nestedFiles(directoryCount: Int, filesPerDirectory: Int, grantID: ProjectGrantID) throws -> [ProjectRelativePath: [ProjectEntry]] {
        var result: [ProjectRelativePath: [ProjectEntry]] = [:]
        for directoryIndex in 0..<directoryCount {
            let directory = try ProjectRelativePath(components: [ProjectRawName(bytes: Data("directory-\(directoryIndex)".utf8))])
            result[directory] = try (0..<filesPerDirectory).map { fileIndex in
                try ProjectEntry(id: ProjectNodeID(grantID: grantID,
                    relativePath: directory.appending(ProjectRawName(bytes: Data("file-\(fileIndex)".utf8)))), kind: .regularFile)
            }
        }
        return result
    }
}

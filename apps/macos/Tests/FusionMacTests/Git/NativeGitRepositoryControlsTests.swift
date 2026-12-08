import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeGitRepositoryControlsTests: XCTestCase {
    func testConventionalUnbornControlsAreStableAndReleaseEveryDescriptor() throws {
        let fixture = try Fixture()
        let first = try fixture.capture()
        XCTAssertEqual(first, try fixture.capture())
        XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
        XCTAssertEqual(try ProjectDescriptorIdentity.read(fixture.fd).fileIdentity, fixture.identity)
    }

    func testMissingRepositoryAndLinkedWorktreeGitfileAreDistinctFailures() throws {
        let fixture = try Fixture()
        try FileManager.default.removeItem(at: fixture.git)
        assertFailure(.notRepository) { try fixture.capture() }
        try Data("gitdir: /outside-the-project/shared-metadata\n".utf8).write(to: fixture.git)
        assertFailure(.linkedWorktreeGitfile) { try fixture.capture() }
        XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
    }

    func testOtherRegularDotGitFilesRemainGenericUnsupportedLayouts() throws {
        let fixture = try Fixture()
        try FileManager.default.removeItem(at: fixture.git)
        try Data("not a gitfile\n".utf8).write(to: fixture.git)
        assertFailure(.unsupportedLayout) { try fixture.capture() }
        XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
    }

    func testRequiredDirectoriesAndFilesCannotBeMissing() throws {
        for name in ["config", "HEAD", "objects", "refs"] {
            let fixture = try Fixture()
            try FileManager.default.removeItem(at: fixture.git.appendingPathComponent(name))
            assertFailure(.unsupportedLayout) { try fixture.capture() }
            XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
        }
    }

    func testRedirectFilesAndUnsupportedRepositoryFormsAreRefusedEvenWhenEmpty() throws {
        for name in ["commondir", "gitdir", "config.worktree", "shallow", "worktrees", "modules",
                     "info/grafts", "info/sparse-checkout", "objects/info/alternates",
                     "objects/info/http-alternates", "refs/replace"] {
            let fixture = try Fixture()
            try Data().write(to: fixture.git.appendingPathComponent(name))
            assertFailure(.unsupportedLayout) { try fixture.capture() }
            XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
        }
    }

    func testSymlinkMetadataAndIntermediateDirectoriesAreNeverFollowed() throws {
        for name in ["config", "HEAD", "index", "objects/info", "refs", "info"] {
            let fixture = try Fixture()
            let target = fixture.git.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            try FileManager.default.createSymbolicLink(atPath: target.path, withDestinationPath: "/unavailable-fusion-fixture-target")
            assertFailure(.unsupportedLayout) { try fixture.capture() }
        }
        let fixture = try Fixture()
        let original = fixture.root.appendingPathComponent("original-git")
        try FileManager.default.moveItem(at: fixture.git, to: original)
        try FileManager.default.createSymbolicLink(at: fixture.git, withDestinationURL: original)
        assertFailure(.unsupportedLayout) { try fixture.capture() }
    }

    func testFIFOAndHardLinkedControlFilesAreRefusedWithoutReading() throws {
        let fixture = try Fixture()
        let index = fixture.git.appendingPathComponent("index")
        XCTAssertEqual(mkfifo(index.path, 0o600), 0)
        assertFailure(.unsupportedLayout) { try fixture.capture() }
        try FileManager.default.removeItem(at: index)
        XCTAssertEqual(link(fixture.git.appendingPathComponent("HEAD").path, index.path), 0)
        assertFailure(.unsupportedLayout) { try fixture.capture() }
        XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
    }

    func testContentChangesAndOptionalFileAppearanceInvalidateObservation() throws {
        let fixture = try Fixture()
        let original = try fixture.capture()
        try Data("ref: refs/heads/next\n".utf8).write(to: fixture.git.appendingPathComponent("HEAD"))
        let headChanged = try fixture.capture()
        XCTAssertNotEqual(original, headChanged)
        try Data("synthetic-index-controls-only".utf8).write(to: fixture.git.appendingPathComponent("index"))
        let indexAdded = try fixture.capture()
        XCTAssertNotEqual(headChanged, indexAdded)
        // Controls are observations only: this fixture intentionally isn't a
        // valid index. The subsequent index-format validator must refuse it.
        try Data("synthetic-index-controls-else".utf8).write(to: fixture.git.appendingPathComponent("index"))
        XCTAssertNotEqual(indexAdded, try fixture.capture())
    }

    func testConfigLimitIsExactAndOversizeDoesNotLeakDescriptors() throws {
        let fixture = try Fixture()
        let config = fixture.git.appendingPathComponent("config")
        try Data(repeating: 65, count: 1_048_576).write(to: config)
        _ = try fixture.capture()
        try Data(repeating: 65, count: 1_048_577).write(to: config)
        assertFailure(.tooLarge) { try fixture.capture() }
        XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
    }

    func testCancellationDuringReadReleasesOwnedDescriptorsAndKeepsBorrowedRoot() throws {
        let fixture = try Fixture()
        enum Cancelled: Error { case fixture }
        XCTAssertThrowsError(try fixture.capture {
            if fixture.budget.snapshot().count(.fileDescriptor) == 2 { throw Cancelled.fixture }
        }) { XCTAssertTrue($0 is Cancelled) }
        XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
        _ = try fixture.capture()
    }

    func testOriginalRootIdentityAndControlReplacementAreRechecked() throws {
        let fixture = try Fixture()
        let other = try Fixture()
        assertFailure(.changed) {
            try NativeGitRepositoryControls.capture(root: fixture.fd, expectedRoot: other.identity,
                                                    budget: fixture.budget, check: {})
        }
        var replaced = false
        assertFailure(.changed) {
            try fixture.capture {
                if !replaced && fixture.budget.snapshot().count(.fileDescriptor) == 2 {
                    replaced = true
                    let config = fixture.git.appendingPathComponent("config")
                    try FileManager.default.removeItem(at: config)
                    try Data("[core]\nrepositoryformatversion=0\n".utf8).write(to: config)
                }
            }
        }
        XCTAssertTrue(replaced)
        XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
    }

    func testDescriptorBudgetRefusalDoesNotSpendOrCloseBorrowedResources() throws {
        let fixture = try Fixture()
        let held = try fixture.budget.reserve([.init(.fileDescriptor, ProjectLimits.maximumFileDescriptors)])
        XCTAssertThrowsError(try fixture.capture())
        XCTAssertEqual(fixture.budget.snapshot().count(.fileDescriptor), ProjectLimits.maximumFileDescriptors)
        held.release()
        _ = try fixture.capture()
        XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
    }

    func testIndexMutationBaselineAllowsOnlyOwnedDirectoryFootprint() throws {
        let fixture = try Fixture()
        let before = try fixture.capture()
        let baseline = try before.indexMutationBaseline()
        try Data("owned candidate".utf8).write(to: fixture.git.appendingPathComponent("index.lock"))
        try FileManager.default.createDirectory(at: fixture.git.appendingPathComponent("objects/ab"), withIntermediateDirectories: false)
        let after = try fixture.capture()
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(baseline, try after.indexMutationBaseline())
        XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
    }

    func testMutationBaselineKeepsIndexConfigHeadAndRefChangesExact() throws {
        for path in ["index", "config", "HEAD", "packed-refs", "refs/heads/another"] {
            let fixture = try Fixture(), before = try fixture.capture().indexMutationBaseline()
            try Data("external modification".utf8).write(to: fixture.git.appendingPathComponent(path))
            XCTAssertNotEqual(before, try fixture.capture().indexMutationBaseline(), path)
        }
    }

    func testMutationBaselineKeepsDirectoryIdentityAndPermissionsExact() throws {
        for path in [".git", "objects"] {
            let fixture = try Fixture(), before = try fixture.capture().indexMutationBaseline()
            let url = path == ".git" ? fixture.git : fixture.git.appendingPathComponent(path)
            var original = stat(); XCTAssertEqual(lstat(url.path, &original), 0)
            XCTAssertEqual(chmod(url.path, (original.st_mode & 0o777) ^ 0o020), 0)
            XCTAssertNotEqual(before, try fixture.capture().indexMutationBaseline())
        }
        let fixture = try Fixture(), before = try fixture.capture().indexMutationBaseline()
        let objects = fixture.git.appendingPathComponent("objects")
        try FileManager.default.moveItem(at: objects, to: fixture.git.appendingPathComponent("held-objects"))
        try FileManager.default.createDirectory(at: objects.appendingPathComponent("info"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: objects.appendingPathComponent("pack"), withIntermediateDirectories: false)
        XCTAssertNotEqual(before, try fixture.capture().indexMutationBaseline())
    }

    func testMutationBaselineDoesNotRelaxRootOrOtherControlDirectories() throws {
        for path in ["new-working-file", ".git/info/other", ".git/objects/pack/other", ".git/refs/tags/new"] {
            let fixture = try Fixture(), before = try fixture.capture().indexMutationBaseline()
            try Data("external".utf8).write(to: fixture.root.appendingPathComponent(path))
            XCTAssertNotEqual(before, try fixture.capture().indexMutationBaseline(), path)
        }
    }

    private func assertFailure(_ expected: NativeGitRepositoryControls.Failure,
                               file: StaticString = #filePath, line: UInt = #line,
                               _ body: () throws -> NativeGitRepositoryControls) {
        XCTAssertThrowsError(try body(), file: file, line: line) {
            XCTAssertEqual($0 as? NativeGitRepositoryControls.Failure, expected, file: file, line: line)
        }
    }

    private final class Fixture {
        let root: URL
        var git: URL { root.appendingPathComponent(".git") }
        let fd: Int32
        let identity: ProjectFileIdentity
        let budget = ProjectResourceBudget()

        init() throws {
            root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("fusion-git-controls-\(UUID())")
            let git = root.appendingPathComponent(".git")
            for path in ["objects/info", "objects/pack", "refs/heads", "refs/tags", "info"] {
                try FileManager.default.createDirectory(at: git.appendingPathComponent(path), withIntermediateDirectories: true)
            }
            try Data("[core]\nrepositoryformatversion=0\n".utf8).write(to: git.appendingPathComponent("config"))
            try Data("ref: refs/heads/main\n".utf8).write(to: git.appendingPathComponent("HEAD"))
            fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            identity = try ProjectDescriptorIdentity.read(fd).fileIdentity
        }

        func capture(check: () throws -> Void = {}) throws -> NativeGitRepositoryControls {
            try NativeGitRepositoryControls.capture(root: fd, expectedRoot: identity, budget: budget, check: check)
        }

        deinit { close(fd); try? FileManager.default.removeItem(at: root) }
    }
}

import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class ProjectFileWriteRecoveryBootstrapTests: XCTestCase {
    func testAbsentPrivateRootIsCreatedVerifiedAndReusableWithoutMetadataRecords() throws {
        let f = try RecoveryStoreFixture(); defer { f.remove() }
        let budget = ProjectResourceBudget(), root = sourceSaveTestPrivateURL(f.root).appendingPathComponent("first-launch")
        let bootstrap = ProjectFileWriteRecoveryBootstrap(appRoot: root, budget: budget)
        XCTAssertEqual(try bootstrap.prepare(), root)
        XCTAssertEqual(try RecoveryStoreFixture.mode(root), 0o700)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        XCTAssertEqual(try bootstrap.prepare(), root)
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }
    func testSymlinkWrongTypeAndUnsafeModeAreRefusedWithoutRepair() throws {
        for kind in 0..<3 {
            let f = try RecoveryStoreFixture(); defer { f.remove() }
            let root = sourceSaveTestPrivateURL(f.root).appendingPathComponent("unsafe"), budget = ProjectResourceBudget()
            switch kind {
            case 0: try FileManager.default.createSymbolicLink(at: root, withDestinationURL: f.appRoot)
            case 1: try Data("unchanged".utf8).write(to: root)
            default:
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
                XCTAssertEqual(Darwin.chmod(root.path, 0o755), 0)
            }
            XCTAssertThrowsError(try ProjectFileWriteRecoveryBootstrap(appRoot: root, budget: budget).prepare())
            if kind == 1 { XCTAssertEqual(try Data(contentsOf: root), Data("unchanged".utf8)) }
            if kind == 2 { XCTAssertEqual(try RecoveryStoreFixture.mode(root), 0o755) }
            XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
        }
    }
}

/// Foundation normalizes this host's /private/var test directory back to /var.
/// Use the known physical disposable location so ancestor no-follow validation
/// is exercised without allowing a symlink in production bootstrap paths.
func sourceSaveTestPrivateURL(_ url: URL) -> URL {
    url.path.hasPrefix("/var/") ? URL(fileURLWithPath: "/private" + url.path, isDirectory: true) : url
}

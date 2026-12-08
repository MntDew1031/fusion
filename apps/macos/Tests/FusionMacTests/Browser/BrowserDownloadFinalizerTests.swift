import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class BrowserDownloadFinalizerTests: XCTestCase {
    func testRevocationBeforeCoordinatedCommitRetainsStageAndDestination() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let stage = root.appendingPathComponent(".stage")
        let target = root.appendingPathComponent("report.txt")
        try Data("new".utf8).write(to: stage)
        try Data("old".utf8).write(to: target)
        let expected = try XCTUnwrap(BrowserDownloadFinalizer.inspectTarget(target))
        let gate = CommitGate()
        XCTAssertEqual(BrowserDownloadFinalizer.finalize(stage: stage, target: target, replacing: expected,
            authorize: { gate.authorizeFirstOnly() }), .changed)
        XCTAssertEqual(try Data(contentsOf: stage), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
    }

    private final class CommitGate: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func authorizeFirstOnly() -> Bool { lock.withLock { count += 1; return count == 1 } }
    }

    private func directory() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-browser-download-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    func testStageCleanupKeepsPreviousDestinationIfItNowOccupiesTheStagePath() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let stage = try BrowserDownloadFinalizer.prepareStage(in: root)
        let destination = root.appendingPathComponent("report.txt")
        try Data("download".utf8).write(to: stage)
        let staged = try XCTUnwrap(BrowserDownloadFinalizer.inspectTarget(stage))
        try FileManager.default.moveItem(at: stage, to: destination)
        let previous = Data("previous user file".utf8)
        try previous.write(to: stage)
        XCTAssertTrue(BrowserDownloadFinalizer.discardStage(stage, matching: staged))
        XCTAssertEqual(try Data(contentsOf: stage), previous)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "download")
    }

    func testCreateOnlyAndReviewedReplacementRetainOldBytes() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let stage = root.appendingPathComponent(".stage")
        let target = root.appendingPathComponent("report.txt")
        try Data("first".utf8).write(to: stage)
        XCTAssertEqual(BrowserDownloadFinalizer.finalize(stage: stage, target: target, replacing: nil), .saved)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "first")

        try Data("second".utf8).write(to: stage)
        XCTAssertEqual(BrowserDownloadFinalizer.finalize(stage: stage, target: target, replacing: nil), .destinationExists)
        let original = try XCTUnwrap(BrowserDownloadFinalizer.inspectTarget(target))
        let outcome = BrowserDownloadFinalizer.finalize(stage: stage, target: target, replacing: original)
        guard case .replaced(let backup) = outcome else { return XCTFail("Expected reviewed replacement, got \(outcome)") }
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "second")
        XCTAssertEqual(try String(contentsOf: backup, encoding: .utf8), "first")
    }

    func testChangedTargetAndSymlinkAreRefusedWithoutLosingStage() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let stage = root.appendingPathComponent(".stage")
        let target = root.appendingPathComponent("report.txt")
        try Data("download".utf8).write(to: stage)
        try Data("old".utf8).write(to: target)
        let observed = try XCTUnwrap(BrowserDownloadFinalizer.inspectTarget(target))
        try Data("changed".utf8).write(to: target)
        XCTAssertEqual(BrowserDownloadFinalizer.finalize(stage: stage, target: target, replacing: observed), .changed)
        XCTAssertEqual(try String(contentsOf: stage, encoding: .utf8), "download")
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: stage)
        XCTAssertNil(BrowserDownloadFinalizer.inspectTarget(target))
        XCTAssertEqual(BrowserDownloadFinalizer.finalize(stage: stage, target: target, replacing: nil), .changed)
        XCTAssertEqual(try String(contentsOf: stage, encoding: .utf8), "download")
    }

    func testSameLengthInPlaceChangeInvalidatesReviewedReplacement() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let stage = root.appendingPathComponent(".stage")
        let target = root.appendingPathComponent("report.txt")
        try Data("new".utf8).write(to: stage)
        try Data("old".utf8).write(to: target)
        let reviewed = try XCTUnwrap(BrowserDownloadFinalizer.inspectTarget(target))
        usleep(10_000)
        let descriptor = open(target.path, O_WRONLY | O_NOFOLLOW)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { if descriptor >= 0 { _ = close(descriptor) } }
        XCTAssertEqual("rev".withCString { write(descriptor, $0, 3) }, 3)
        XCTAssertEqual(BrowserDownloadFinalizer.finalize(stage: stage, target: target, replacing: reviewed), .changed)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "rev")
        XCTAssertEqual(try String(contentsOf: stage, encoding: .utf8), "new")
    }
}

import AppKit
import Foundation
import WebKit
import XCTest
@testable import FusionMac

@MainActor
final class BrowserDownloadResponsivenessTests: XCTestCase {
    func testSameOriginNavigationCancelsAgentDownloadEvenWhenRunSurvives() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let session = fixture.session
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.navigate(to: fixture.page.absoluteString)
        try await until { !session.webView.isLoading && session.browserAuthority.documentID != nil }
        try session.allowBrowserAgentOnCurrentSite()
        session.onTransferReview = { _ in true }
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        let snapshot = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_snapshot", arguments: .init()))
        let page = try JSONDecoder().decode(NativeBrowserDOMSnapshot.self, from: Data(snapshot.output.utf8))
        let link = try XCTUnwrap(page.controls.first { $0.name == "Download" })
        let probe = SlowOpener()
        defer { probe.release.signal() }
        session.browserDownloadPrepareStage = { try probe.prepare($0) }
        let click = Task { @MainActor in
            try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
                grantID: binding.configuration.grantId, toolName: "browser_click",
                arguments: .init(documentId: page.documentID, ref: link.ref)))
        }
        await fulfillment(of: [probe.entered], timeout: 5)
        let run = try XCTUnwrap(session.browserAuthority.run)
        // Address-bar navigation explicitly revokes the run. Exercise the shared
        // page-navigation invalidation callback that retains same-origin authority.
        session.invalidateBrowserDocument(to: fixture.page.appendingPathComponent("link"))
        XCTAssertEqual(session.browserAuthority.run, run, "Same-origin navigation retains the run")
        XCTAssertEqual(session.downloadRecords.first?.status, "Cancelled",
                       "Every document change invalidates the earlier transfer approval epoch")
        probe.release.signal()
        await fulfillment(of: [probe.completed], timeout: 5)
        _ = await click.result
        XCTAssertEqual(session.downloadRecords.first?.status, "Cancelled")
    }

    func testSlowDirectoryOpenLeavesMainActorAndDestinationWaitingResponsive() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let probe = SlowOpener()
        defer { probe.release.signal() }
        fixture.session.browserDownloadPrepareStage = { try probe.prepare($0) }
        fixture.session.navigate(to: fixture.page.appendingPathComponent("download").absoluteString)
        await fulfillment(of: [probe.entered], timeout: 5)
        XCTAssertFalse(probe.wasMainThread, "A privacy or disk wait must not run on the main thread")
        XCTAssertFalse(probe.finished, "The destination opener must still be held while the main actor is responsive")
        XCTAssertEqual(fixture.session.downloadRecords.first?.status, "Waiting for Downloads access")
        XCTAssertFalse(fixture.session.isTornDown)
    }

    func testDeniedDownloadsAccessHasActionableBlockedState() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let denied = expectation(description: "denied opener")
        fixture.session.browserDownloadPrepareStage = { _ in
            denied.fulfill()
            throw CocoaError(.fileWriteNoPermission)
        }
        fixture.session.navigate(to: fixture.page.appendingPathComponent("download").absoluteString)
        await fulfillment(of: [denied], timeout: 5)
        try await until { fixture.session.downloadRecords.contains { $0.status.hasPrefix("Blocked") } }
        XCTAssertEqual(fixture.session.downloadRecords.first?.status, "Blocked: Fusion can't write to Downloads")
        XCTAssertTrue(fixture.session.downloadNotice?.contains("System Settings, Privacy & Security, Files and Folders") == true)
        XCTAssertFalse(fixture.session.downloadRecords.first?.canCancel ?? true)
    }

    func testCancelOrdinaryDownloadWhileAccessIsPendingCannotPublishLateDestination() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let probe = SlowOpener()
        defer { probe.release.signal() }
        fixture.session.browserDownloadPrepareStage = { try probe.prepare($0) }
        fixture.session.navigate(to: fixture.page.appendingPathComponent("download").absoluteString)
        await fulfillment(of: [probe.entered], timeout: 5)
        let record = try XCTUnwrap(fixture.session.downloadRecords.first)
        XCTAssertTrue(record.canCancel)
        fixture.session.cancelBrowserDownload(record.id)
        XCTAssertEqual(fixture.session.downloadRecords.first?.status, "Cancelled")
        XCTAssertFalse(fixture.session.downloadRecords.first?.canCancel ?? true)
        probe.release.signal()
        await fulfillment(of: [probe.completed], timeout: 5)
        await Task.yield()
        XCTAssertEqual(fixture.session.downloadRecords.first?.status, "Cancelled")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("harmless.txt").path))
    }

    func testCancelOrdinaryDownloadDiscardsPartialStage() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.session.navigate(to: fixture.page.appendingPathComponent("slow-download").absoluteString)
        try await until {
            fixture.session.downloadRecords.first?.status == "Downloading" &&
                ((try? FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).isEmpty) == false)
        }
        let record = try XCTUnwrap(fixture.session.downloadRecords.first)
        fixture.session.cancelBrowserDownload(record.id)
        try await until {
            (try? FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).isEmpty) == true
        }
        XCTAssertEqual(fixture.session.downloadRecords.first?.status, "Cancelled")
    }

    func testOversizedDownloadIsBlockedBeforeItCanStageBytes() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let prepared = XCTestExpectation(description: "oversized download reached staging")
        prepared.isInverted = true
        fixture.session.browserDownloadPrepareStage = {
            prepared.fulfill()
            return try BrowserDownloadFinalizer.prepareStage(in: $0)
        }
        fixture.session.navigate(to: fixture.page.appendingPathComponent("oversized-download").absoluteString)
        try await until { fixture.session.downloadNotice != nil }
        XCTAssertEqual(fixture.session.downloadRecords.first?.status, "Blocked: Download is too large")
        XCTAssertTrue(fixture.session.downloadNotice?.contains("2 GB") == true)
        XCTAssertFalse(fixture.session.downloadRecords.first?.canCancel ?? true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path), [])
        await fulfillment(of: [prepared], timeout: 0.1)
    }

    func testUnknownSizeDownloadCannotOpenStage() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.session.navigate(to: fixture.page.appendingPathComponent("unknown-size-download").absoluteString)
        try await until { fixture.session.downloadNotice != nil }
        XCTAssertEqual(fixture.session.downloadRecords.first?.status, "Blocked: Download size is unknown")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path), [])
    }

    func testStagingReservationIsSharedAcrossTabsAndReleasedOnCancel() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let other = LocalPreviewSession(paneID: UUID())
        defer { other.tearDown() }
        other.browserDownloadDirectoryOverride = fixture.directory
        let probe = SlowOpener()
        defer { probe.release.signal() }
        fixture.session.browserDownloadPrepareStage = { try probe.prepare($0) }
        fixture.session.navigate(to: fixture.page.appendingPathComponent("staging-limit-download").absoluteString)
        await fulfillment(of: [probe.entered], timeout: 5)
        let download = fixture.page.appendingPathComponent("download").absoluteString
        other.navigate(to: download)
        try await until { other.downloadNotice != nil }
        XCTAssertEqual(other.downloadRecords.first?.status, "Blocked: Download staging is full")
        let active = try XCTUnwrap(fixture.session.downloadRecords.first)
        fixture.session.cancelBrowserDownload(active.id)
        probe.release.signal()
        other.navigate(to: download)
        try await until { other.downloadRecords.first?.status == "Needs Save" }
        let retained = try XCTUnwrap(other.downloadRecords.first)
        XCTAssertTrue(retained.canCancel)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).count, 1)
        other.cancelBrowserDownload(retained.id)
        try await until {
            (try? FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).isEmpty) == true
        }
        XCTAssertEqual(other.downloadRecords.first?.status, "Cancelled")
    }

    func testRetainedDownloadStageCountsAgainstQuotaAndIsPreserved() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let retained = fixture.directory.appendingPathComponent(".fusion-browser-download-\(UUID()).tmp")
        try Data().write(to: retained, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: retained)
        try file.truncate(atOffset: 2_000_000_000)
        try file.close()
        let identity = try XCTUnwrap(BrowserDownloadFinalizer.inspectTarget(retained))
        fixture.session.navigate(to: fixture.page.appendingPathComponent("download").absoluteString)
        try await until { fixture.session.downloadNotice != nil }
        XCTAssertEqual(fixture.session.downloadRecords.first?.status, "Blocked: Download staging is full")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path), [retained.lastPathComponent])
        XCTAssertEqual(BrowserDownloadFinalizer.inspectTarget(retained), identity)
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Download state did not settle") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private final class SlowOpener: @unchecked Sendable {
        let entered = XCTestExpectation(description: "slow opener entered")
        let completed = XCTestExpectation(description: "slow opener completed")
        let release = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var main = false
        private var done = false
        var wasMainThread: Bool { lock.withLock { main } }
        var finished: Bool { lock.withLock { done } }
        func prepare(_ directory: URL?) throws -> URL {
            lock.withLock { main = Thread.isMainThread }
            entered.fulfill()
            defer { lock.withLock { done = true }; completed.fulfill() }
            guard !Thread.isMainThread else { throw CocoaError(.fileWriteNoPermission) }
            guard release.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileWriteUnknown) }
            return try BrowserDownloadFinalizer.prepareStage(in: directory)
        }
    }

    @MainActor private final class Fixture {
        let server = Process()
        let directory: URL
        let page: URL
        let session = LocalPreviewSession(paneID: UUID())
        init() throws {
            let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/browser287/server.py")
            server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            server.arguments = [script.path, "--port", "0"]
            let pipe = Pipe(); server.standardOutput = pipe; server.standardError = FileHandle.nullDevice
            try server.run()
            let address = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            page = try XCTUnwrap(URL(string: address))
            directory = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("fusion-download-async-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            session.browserDownloadDirectoryOverride = directory
        }
        func close() {
            session.tearDown()
            server.terminate(); server.waitUntilExit()
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

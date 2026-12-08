import AppKit
import Foundation
import FusionCore
import WebKit
import XCTest
@testable import FusionMac

@MainActor
final class NativeBrowserSessionTests: XCTestCase {
    private let page = URL(string: "http://127.0.0.1:49152/fixture")!
    private let html = """
    <!doctype html><html><head><title>Browser host fixture</title></head><body>
    <h1>Browser host ready</h1><button onclick="document.querySelector('output').textContent='clicked'">Increment</button>
    <output>unchanged</output></body></html>
    """

    private func savedThread(root: URL, owner: LocalProfileID, id: UUID) async throws -> NativeChatThreadRecord {
        let disk = NativeChatFolderStore(rootURL: root, ownerID: owner)
        let head = try await disk.metadata(threadID: id)
        let page = try await disk.page(threadID: id)
        return try NativeChatFolderThreadStorage.project(head, page.records)
    }

    private func load(_ session: LocalPreviewSession) async throws {
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.webView.loadHTMLString(html, baseURL: page)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.webView.isLoading || session.webView.url != page || session.browserAuthority.documentID == nil {
            if ContinuousClock.now >= deadline { XCTFail("Browser fixture did not settle"); throw NativeBrowserAuthority.Failure.unavailable }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testUserPageSnapshotCopyEditDoesNotWriteBackOrGrantAgentAccess() async throws {
        let browser = LocalPreviewSession(paneID: UUID())
        let editor = EditorPaneStore(windowID: UUID(), paneID: UUID())
        defer {
            browser.tearDown()
            editor.retireAfterWindowPreflight()
        }
        try await load(browser)
        let pageText = try await browser.pageSnapshotText()
        XCTAssertTrue(pageText.contains("Browser host ready"))
        let copy = try editor.insertBrowserSnapshot(text: pageText)
        try copy.session.replaceText("Changed in the editor")
        XCTAssertEqual(copy.fileOrigin, .browserImport)
        XCTAssertFalse(editor.isSourceSaveEligible(copy.id))
        XCTAssertNil(browser.browserAuthority.grant)
        let reread = try await browser.pageSnapshotText()
        XCTAssertEqual(reread, pageText)
        XCTAssertEqual(copy.document.bytesForExportedCopy(), Data("Changed in the editor".utf8))
    }

    func testHostSnapshotClickAndFollowupObserveActualDOM() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load(session)
        try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        let first = try await session.browserSnapshot(for: run)
        XCTAssertTrue(first.page.text.contains("Browser host ready"))
        let control = try XCTUnwrap(first.page.controls.first { $0.name == "Increment" })
        try await session.browserClick(ref: control.ref, documentID: first.documentID, for: run)
        let after = try await session.browserSnapshot(for: run)
        XCTAssertTrue(after.page.text.contains("clicked"))
        session.stopBrowserAgentAccess()
        do { _ = try await session.browserSnapshot(for: run); XCTFail("Revoked run inspected page") }
        catch { XCTAssertNil(session.browserAuthority.pending) }
    }

    func testRendererLossAndPageCloseCannotRegrantWithoutNavigation() async throws {
        let recoveryPage = try await startNavigationHTTPFixture().appendingPathComponent("start")
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.navigate(to: recoveryPage.absoluteString)
        try await waitForBrowserSession(session, url: recoveryPage)
        let originalDocument = try XCTUnwrap(session.browserAuthority.documentID)
        try session.allowBrowserAgentOnCurrentSite()
        session.webViewWebContentProcessDidTerminate(session.webView)
        XCTAssertThrowsError(try session.allowBrowserAgentOnCurrentSite())
        XCTAssertThrowsError(try session.beginBrowserAgentRun())
        try await waitForBrowserSession(session, url: recoveryPage)
        XCTAssertNotEqual(session.browserAuthority.documentID, originalDocument)
        try session.allowBrowserAgentOnCurrentSite()
        session.webViewDidClose(session.webView)
        XCTAssertThrowsError(try session.allowBrowserAgentOnCurrentSite())
    }

    func testRendererCrashWritesOneTimelineEventThatReopens() async throws {
        let recoveryPage = try await startNavigationHTTPFixture().appendingPathComponent("start")
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.navigate(to: recoveryPage.absoluteString)
        try await waitForBrowserSession(session, url: recoveryPage)
        try session.allowBrowserAgentOnCurrentSite()
        let history = try ProjectDirectoryFixture()
        defer { try? history.remove() }
        let profileStore = NativeDeviceProfileStore(rootURL: history.root)
        let profile = try await profileStore.bootstrap()
        let storage = NativeChatFolderThreadStorage(rootURL: history.root, owner: profile)
        let library = NativeChatLibraryService(ownerID: profile, profile: profileStore, storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
            selectionGeneration: 1, requestID: "browser-crash-timeline")
        try library.reserveRun(owner)
        _ = try await library.beginExecution(prompt: "Inspect", userMessageID: UUID(),
            assistantMessageID: UUID(), provider: .developerDefault, owner: owner)
        let binding = try NativeBrowserRunBinding(session: session)
            .withChatHistoryBridge(NativeBrowserChatHistoryCapture.bridge(library: library, owner: owner))
        defer { binding.cancel() }

        session.webViewWebContentProcessDidTerminate(session.webView)
        try await waitForBrowserSession(session, url: recoveryPage)
        // No subsequent model request is required to retain the lifecycle observation.
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while library.thread(id: thread.id)?.toolHistory?.records.isEmpty != false, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let durable = try await savedThread(root: history.root, owner: profile, id: thread.id)
        let rows = durable.toolHistory?.records ?? []
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(ChatToolRowPresentation(record: row, executionStatus: .running).toolLabel,
                       "The page stopped unexpectedly.")
        let replay = try ProjectDirectoryFixture()
        defer { try? replay.remove() }
        try FileManager.default.copyItem(at: history.root.appendingPathComponent("chats-v2"),
            to: replay.root.appendingPathComponent("chats-v2"))
        let reopened = NativeChatLibraryService(ownerID: profile, profile: profileStore,
            storage: NativeChatFolderThreadStorage(rootURL: replay.root, owner: profile))
        await reopened.load()
        try await reopened.hydrateFolderThread(thread.id)
        XCTAssertEqual(reopened.thread(id: thread.id)?.toolHistory?.records, rows)
    }

    func testRendererCrashWritesOneTimelineEventThatReopensEvenIfQuitStartsFirst() async throws {
        let recoveryPage = try await startNavigationHTTPFixture().appendingPathComponent("start")
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.navigate(to: recoveryPage.absoluteString)
        try await waitForBrowserSession(session, url: recoveryPage)
        try session.allowBrowserAgentOnCurrentSite()
        let history = try ProjectDirectoryFixture()
        defer { try? history.remove() }
        let profileStore = NativeDeviceProfileStore(rootURL: history.root)
        let profile = try await profileStore.bootstrap()
        let storage = NativeChatFolderThreadStorage(rootURL: history.root, owner: profile)
        let library = NativeChatLibraryService(ownerID: profile, profile: profileStore, storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
            selectionGeneration: 1, requestID: "browser-crash-quit")
        try library.reserveRun(owner)
        _ = try await library.beginExecution(prompt: "Inspect", userMessageID: UUID(),
            assistantMessageID: UUID(), provider: .developerDefault, owner: owner)
        let binding = try NativeBrowserRunBinding(session: session)
            .withChatHistoryBridge(NativeBrowserChatHistoryCapture.bridge(library: library, owner: owner))
        defer { binding.cancel() }

        session.webViewWebContentProcessDidTerminate(session.webView)
        library.beginShutdown()
        let drained = await library.drainShutdown()
        XCTAssertTrue(drained)
        let saved = try await savedThread(root: history.root, owner: profile, id: thread.id)
        let rows = saved.toolHistory?.records ?? []
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first.map { ChatToolRowPresentation(record: $0, executionStatus: .cancelled).toolLabel },
                       "The page stopped unexpectedly.")
        XCTAssertEqual(saved.executions.last?.status, .cancelled)
    }

    func testRendererCrashReportsReloadBeforeAnyFurtherBrowserAction() async throws {
        let recoveryPage = try await startNavigationHTTPFixture().appendingPathComponent("start")
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.navigate(to: recoveryPage.absoluteString)
        try await waitForBrowserSession(session, url: recoveryPage)
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        func snapshotCall() -> NativeBrowserToolCall {
            .init(callID: UUID().uuidString.lowercased(), grantID: binding.configuration.grantId,
                  toolName: "browser_snapshot", arguments: .init())
        }
        let old = try await binding.execute(snapshotCall())
        let oldSnapshot = try JSONDecoder().decode(NativeBrowserDOMSnapshot.self, from: Data(old.output.utf8))
        let oldControl = try XCTUnwrap(oldSnapshot.controls.first)
        session.webViewWebContentProcessDidTerminate(session.webView)
        try await waitForBrowserSession(session, url: recoveryPage)

        let report = try await binding.execute(snapshotCall())
        XCTAssertFalse(report.success)
        XCTAssertTrue(report.output.contains("rendererReloaded"), report.output)
        XCTAssertTrue(report.output.contains("earlier element references are stale"), report.output)
        XCTAssertTrue(report.permit.authorize())

        let refused = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_click",
            arguments: .init(documentId: oldSnapshot.documentID, ref: oldControl.ref)))
        XCTAssertFalse(refused.success)
        XCTAssertTrue(refused.output.contains("Stale page"), refused.output)
        let fresh = try await binding.execute(snapshotCall())
        XCTAssertTrue(fresh.success, fresh.output)
        let current = try JSONDecoder().decode(NativeBrowserDOMSnapshot.self, from: Data(fresh.output.utf8))
        XCTAssertNotEqual(current.documentID, oldSnapshot.documentID)
    }

    func testSecondRendererCrashReportsStopAndDoesNotReloadAgain() async throws {
        let recoveryPage = try await startNavigationHTTPFixture().appendingPathComponent("start")
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.navigate(to: recoveryPage.absoluteString)
        try await waitForBrowserSession(session, url: recoveryPage)
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        func snapshotCall() -> NativeBrowserToolCall {
            .init(callID: UUID().uuidString.lowercased(), grantID: binding.configuration.grantId,
                  toolName: "browser_snapshot", arguments: .init())
        }
        session.webViewWebContentProcessDidTerminate(session.webView)
        try await waitForBrowserSession(session, url: recoveryPage)
        _ = try await binding.execute(snapshotCall())

        session.webViewWebContentProcessDidTerminate(session.webView)
        let result = try await binding.execute(snapshotCall())
        XCTAssertFalse(result.success)
        XCTAssertTrue(result.output.contains("rendererRecoveryStopped"), result.output)
        XCTAssertNil(session.browserAuthority.documentID)
        XCTAssertFalse(session.webView.isLoading)
    }

    func testWaitSettlesOnStopNavigationRendererLossPaneCloseAndTeardown() async throws {
        for mode in 0..<5 {
            let session = LocalPreviewSession(paneID: UUID())
            try await load(session)
            try session.allowBrowserAgentOnCurrentSite()
            let run = try session.beginBrowserAgentRun()
            let snapshot = try await session.browserSnapshot(for: run)
            let pending = Task { @MainActor in
                try await session.browserWaitForText(
                    "NEVER_APPEARS", timeoutMs: 2_000,
                    documentID: snapshot.documentID, for: run
                )
            }
            try await Task.sleep(for: .milliseconds(50))
            let interruptedAt = ContinuousClock.now
            switch mode {
            case 0:
                session.cancelBrowserAgentRun(run)
                pending.cancel()
            case 1:
                session.navigate(to: page.absoluteString + "#human-navigation")
            case 2:
                session.webViewWebContentProcessDidTerminate(session.webView)
            case 3:
                session.webViewDidClose(session.webView)
            default:
                session.tearDown()
            }
            do {
                _ = try await pending.value
                XCTFail("Interrupted wait completed normally for mode \(mode)")
            } catch { }
            XCTAssertLessThan(interruptedAt.duration(to: .now), .seconds(1))
            session.tearDown()
        }
    }

    func testPageCloseAndRendererLossRejectLateFinishOfActualNavigation() async throws {
        for rendererLoss in [false, true] {
            let session = LocalPreviewSession(paneID: UUID())
            defer { session.tearDown() }
            let delegate = DeferredFinishDelegate(session: session)
            session.webView.navigationDelegate = delegate
            session.webView.loadHTMLString(html, baseURL: page)
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while delegate.finishedNavigation == nil || session.webView.isLoading {
                if ContinuousClock.now >= deadline { throw NativeBrowserAuthority.Failure.unavailable }
                try await Task.sleep(for: .milliseconds(20))
            }
            let navigation = try XCTUnwrap(delegate.finishedNavigation)
            if rendererLoss {
                session.webViewWebContentProcessDidTerminate(session.webView)
            } else {
                session.webViewDidClose(session.webView)
            }
            session.webView(session.webView, didStartProvisionalNavigation: navigation)
            session.webView(session.webView, didFinish: navigation)
            XCTAssertNil(session.browserAuthority.documentID)
            XCTAssertThrowsError(try session.allowBrowserAgentOnCurrentSite())
            session.webView.navigationDelegate = session
            try await load(session)
            XCTAssertNoThrow(try session.allowBrowserAgentOnCurrentSite())
        }
    }

    func testNilAndForeignNavigationCallbacksCannotCreateAuthority() {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.webView(session.webView, didStartProvisionalNavigation: nil)
        session.webView(session.webView, didFinish: nil)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
#if DEBUG
        NativeTestWebKitNetwork.configure(configuration)
#endif
        let foreign = WKWebView(frame: .zero, configuration: configuration)
        session.webView(foreign, didFinish: nil)
        XCTAssertNil(session.browserAuthority.documentID)
        XCTAssertThrowsError(try session.allowBrowserAgentOnCurrentSite())
    }

    func testHumanReloadCancelsRunBeforeRendererCallbacks() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load(session)
        try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        session.reload()
        XCTAssertNil(session.browserAuthority.run)
        XCTAssertThrowsError(try session.browserAuthority.begin(.snapshot, for: run, actualURL: page, isLoading: false))
    }

    func testAgentFragmentAndNoopNavigationKeepSameRunUsable() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load(session)
        try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        let first = try await session.browserSnapshot(for: run)
        let oldControl = try XCTUnwrap(first.page.controls.first { $0.name == "Increment" })
        let noop = try await session.browserNavigate(to: page, documentID: first.documentID, for: run)
        XCTAssertTrue(noop.authorize())
        XCTAssertFalse(first.publicationPermit.authorize())
        let afterNoop = try await session.browserSnapshot(for: run)
        XCTAssertNotEqual(afterNoop.documentID, first.documentID)
        do {
            try await session.browserClick(ref: oldControl.ref, documentID: first.documentID, for: run)
            XCTFail("No-op navigation retained the prior document and ref")
        } catch { XCTAssertEqual(error as? NativeBrowserAuthority.Failure, .staleDocument) }
        let destination = URL(string: page.absoluteString + "#details")!
        let permit = try await session.browserNavigate(to: destination, documentID: afterNoop.documentID, for: run)
        XCTAssertTrue(permit.authorize())
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while session.webView.url != destination {
            if ContinuousClock.now >= deadline { throw NativeBrowserAuthority.Failure.unavailable }
            try await Task.sleep(for: .milliseconds(20))
        }
        let after = try await session.browserSnapshot(for: run)
        XCTAssertEqual(after.page.url, destination.absoluteString)
        let control = try XCTUnwrap(after.page.controls.first { $0.name == "Increment" })
        try await session.browserClick(ref: control.ref, documentID: after.documentID, for: run)
        let final = try await session.browserSnapshot(for: run)
        XCTAssertTrue(final.page.text.contains("clicked"))
        let removed = try await session.browserNavigate(to: page, documentID: final.documentID, for: run)
        XCTAssertTrue(removed.authorize())
        let removalDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while session.webView.url?.fragment?.isEmpty == false {
            if ContinuousClock.now >= removalDeadline { throw NativeBrowserAuthority.Failure.unavailable }
            try await Task.sleep(for: .milliseconds(20))
        }
        let withoutFragment = try await session.browserSnapshot(for: run)
        XCTAssertTrue(withoutFragment.page.text.contains("clicked"))
    }

    func testAgentReloadKeepsRunAndReplacesInspectedDocument() async throws {
        let origin = try await startNavigationHTTPFixture()
        let start = origin.appendingPathComponent("start")
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.navigate(to: start.absoluteString)
        try await waitForBrowserSession(session, url: start)
        try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        let before = try await session.browserSnapshot(for: run)
        let oldControl = try XCTUnwrap(before.page.controls.first { $0.name == "Old action" })
        _ = try await session.webView.evaluateJavaScript(
            "document.querySelector('main').textContent = 'DIRTY_CLIENT_STATE'"
        )

        do {
            _ = try await session.browserReload(documentID: before.documentID, for: run)
            XCTFail("Reload must reject a page changed since inspection")
        } catch { XCTAssertEqual(error as? NativeBrowserDOMEngineError, .staleDocument) }
        let dirty = try await session.browserSnapshot(for: run)
        XCTAssertTrue(dirty.page.text.contains("DIRTY_CLIENT_STATE"))
        let permit = try await session.browserReload(documentID: dirty.documentID, for: run)
        XCTAssertTrue(permit.authorize())
        try await waitForBrowserSession(session, url: start)
        XCTAssertEqual(session.browserAuthority.run, run)
        let fresh = try await session.browserSnapshot(for: run)
        XCTAssertNotEqual(fresh.documentID, before.documentID)
        XCTAssertTrue(fresh.page.text.contains("START_PATH_SENTINEL"))
        XCTAssertFalse(fresh.page.text.contains("DIRTY_CLIENT_STATE"))
        do {
            try await session.browserClick(ref: oldControl.ref, documentID: before.documentID, for: run)
            XCTFail("Reload retained a prior document reference")
        } catch {
            XCTAssertEqual(error as? NativeBrowserAuthority.Failure, .staleDocument)
        }
    }

    func testAgentReloadNilDispatchRestoresFreshCurrentDocument() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load(session)
        try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        let before = try await session.browserSnapshot(for: run)
        var requestedURL: URL?
        session.performAgentReload = { url in requestedURL = url; return nil }

        do {
            _ = try await session.browserReload(documentID: before.documentID, for: run)
            XCTFail("A nil WebKit reload dispatch was reported as submitted")
        } catch {
            XCTAssertEqual(error as? NativeBrowserAuthority.Failure, .unavailable)
        }

        XCTAssertEqual(session.webView.url, page)
        XCTAssertEqual(requestedURL, page)
        XCTAssertEqual(session.browserAuthority.run, run)
        XCTAssertNil(session.browserAuthority.pending)
        let restored = try await session.browserSnapshot(for: run)
        XCTAssertNotEqual(restored.documentID, before.documentID)
        XCTAssertTrue(restored.page.text.contains("Browser host ready"))
    }

    func testAgentFullPathNavigationKeepsRunAndRejectsPriorDocumentAndRef() async throws {
        let origin = try await startNavigationHTTPFixture()
        let start = origin.appendingPathComponent("start")
        let destination = origin.appendingPathComponent("destination")
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.navigate(to: start.absoluteString)
        try await waitForBrowserSession(session, url: start)
        try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        let first = try await session.browserSnapshot(for: run)
        XCTAssertTrue(first.page.text.contains("START_PATH_SENTINEL"))
        let oldControl = try XCTUnwrap(first.page.controls.first { $0.name == "Old action" })

        let navigationPermit = try await session.browserNavigate(
            to: destination,
            documentID: first.documentID,
            for: run
        )
        XCTAssertTrue(navigationPermit.authorize())
        try await waitForBrowserSession(session, url: destination)
        XCTAssertEqual(session.browserAuthority.run, run)

        do {
            try await session.browserClick(
                ref: oldControl.ref,
                documentID: first.documentID,
                for: run
            )
            XCTFail("The prior document was accepted after full-path navigation")
        } catch {
            XCTAssertEqual(error as? NativeBrowserAuthority.Failure, .staleDocument)
        }
        XCTAssertNil(session.browserAuthority.pending)

        let fresh = try await session.browserSnapshot(for: run)
        XCTAssertNotEqual(fresh.documentID, first.documentID)
        XCTAssertEqual(fresh.page.url, destination.absoluteString)
        XCTAssertTrue(fresh.page.text.contains("DESTINATION_PATH_SENTINEL"))
        do {
            try await session.browserClick(
                ref: oldControl.ref,
                documentID: fresh.documentID,
                for: run
            )
            XCTFail("The prior renderer ref was accepted in the new document")
        } catch {
            XCTAssertEqual(error as? NativeBrowserDOMEngineError, .staleReference)
        }
        XCTAssertNil(session.browserAuthority.pending)

        let freshControl = try XCTUnwrap(fresh.page.controls.first { $0.name == "Destination action" })
        try await session.browserClick(
            ref: freshControl.ref,
            documentID: fresh.documentID,
            for: run
        )
        let afterClick = try await session.browserSnapshot(for: run)
        XCTAssertTrue(afterClick.page.text.contains("DESTINATION_CLICKED_SENTINEL"))

        let redirect = origin.appendingPathComponent("redirect-cross-origin")
        let redirectPermit = try await session.browserNavigate(
            to: redirect,
            documentID: afterClick.documentID,
            for: run
        )
        var crossOrigin = URLComponents(url: origin, resolvingAgainstBaseURL: false)
        crossOrigin?.host = "localhost"
        crossOrigin?.path = "/cross-origin"
        let crossOriginURL = try XCTUnwrap(crossOrigin?.url)
        try await waitForBrowserSession(session, url: crossOriginURL)
        XCTAssertNil(session.browserAuthority.grant)
        XCTAssertNil(session.browserAuthority.run)
        XCTAssertFalse(redirectPermit.authorize())
    }

    func testAgentNavigationRefusesOtherOriginAndRevokedRunWithoutLoading() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load(session)
        try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        let first = try await session.browserSnapshot(for: run)
        for target in ["https://other.example/", "file:///tmp/test", "javascript:alert(1)"] {
            do { _ = try await session.browserNavigate(to: URL(string: target)!, documentID: first.documentID, for: run); XCTFail("Unexpected navigation") }
            catch { XCTAssertEqual(session.webView.url, page); XCTAssertNil(session.browserAuthority.pending) }
        }
        session.stopBrowserAgentAccess()
        do { _ = try await session.browserNavigate(to: page, documentID: first.documentID, for: run); XCTFail("Revoked run navigated") }
        catch { XCTAssertEqual(session.webView.url, page) }
    }

    func testAgentScrollMovesViewportRequiresCurrentDocumentAndRunAndSupportsFreshSnapshot() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.webView.loadHTMLString("""
        <!doctype html><html><head><title>Scroll host</title></head><body style="margin: 0">
        <main style="height: 9000px">SCROLL_HOST_SENTINEL</main>
        </body></html>
        """, baseURL: page)
        try await waitForBrowserSession(session, url: page)
        try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        let first = try await session.browserSnapshot(for: run)

        let down = try await session.browserScroll(
            deltaX: 0,
            deltaY: 4000,
            documentID: first.documentID,
            for: run
        )
        XCTAssertTrue(down.authorize())
        let downY = try await viewportY(in: session.webView)
        XCTAssertGreaterThanOrEqual(downY, 4000)
        let fresh = try await session.browserSnapshot(for: run)
        XCTAssertNotEqual(fresh.documentID, first.documentID)
        XCTAssertTrue(fresh.page.text.contains("SCROLL_HOST_SENTINEL"))

        _ = try await session.browserScroll(
            deltaX: 0,
            deltaY: -4000,
            documentID: fresh.documentID,
            for: run
        )
        let returnedY = try await viewportY(in: session.webView)
        XCTAssertEqual(returnedY, 0)
        do {
            _ = try await session.browserScroll(
                deltaX: 1,
                deltaY: 0,
                documentID: UUID(),
                for: run
            )
            XCTFail("Scroll accepted an uninspected document")
        } catch {
            XCTAssertEqual(error as? NativeBrowserAuthority.Failure, .staleDocument)
        }
        session.stopBrowserAgentAccess()
        do {
            _ = try await session.browserScroll(
                deltaX: 1,
                deltaY: 0,
                documentID: fresh.documentID,
                for: run
            )
            XCTFail("Scroll accepted a revoked run")
        } catch {
            XCTAssertEqual(error as? NativeBrowserAuthority.Failure, .staleRun)
        }
        XCTAssertNil(session.browserAuthority.pending)
    }

    func testAgentBackWithoutRetainedHistoryIsAConcreteNoActionError() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load(session)
        try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        let snapshot = try await session.browserSnapshot(for: run)

        do {
            _ = try await session.browserNavigateBack(documentID: snapshot.documentID, for: run)
            XCTFail("Back succeeded without a retained history item")
        } catch {
            XCTAssertEqual(error as? NativeBrowserDOMEngineError, .noHistory)
        }
        do {
            _ = try await session.browserNavigateForward(documentID: snapshot.documentID, for: run)
            XCTFail("Forward succeeded without a retained history item")
        } catch {
            XCTAssertEqual(error as? NativeBrowserDOMEngineError, .noHistory)
        }
        XCTAssertEqual(session.webView.url, page)
        XCTAssertEqual(session.browserAuthority.run, run)
        XCTAssertNil(session.browserAuthority.pending)
        _ = try await session.browserSnapshot(for: run)
    }

    func testAgentBackUsesActualSameOriginPreviousEntryAndRejectsDestinationDocument() async throws {
        let origin = try await startNavigationHTTPFixture()
        let start = origin.appendingPathComponent("start")
        let destination = origin.appendingPathComponent("destination")
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.navigate(to: start.absoluteString)
        try await waitForBrowserSession(session, url: start)
        session.navigate(to: destination.absoluteString)
        try await waitForBrowserSession(session, url: destination)
        try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        let destinationSnapshot = try await session.browserSnapshot(for: run)
        XCTAssertTrue(destinationSnapshot.page.text.contains("DESTINATION_PATH_SENTINEL"))

        let permit = try await session.browserNavigateBack(
            documentID: destinationSnapshot.documentID,
            for: run
        )
        XCTAssertTrue(permit.authorize())
        try await waitForBrowserSession(session, url: start)
        XCTAssertEqual(session.browserAuthority.run, run)
        let startSnapshot = try await session.browserSnapshot(for: run)
        XCTAssertTrue(startSnapshot.page.text.contains("START_PATH_SENTINEL"))
        XCTAssertNotEqual(startSnapshot.documentID, destinationSnapshot.documentID)
        do {
            _ = try await session.browserScroll(
                deltaX: 1,
                deltaY: 0,
                documentID: destinationSnapshot.documentID,
                for: run
            )
            XCTFail("Back retained the destination document authority")
        } catch {
            XCTAssertEqual(error as? NativeBrowserAuthority.Failure, .staleDocument)
        }

        let forwardPermit = try await session.browserNavigateForward(
            documentID: startSnapshot.documentID,
            for: run
        )
        XCTAssertTrue(forwardPermit.authorize())
        try await waitForBrowserSession(session, url: destination)
        XCTAssertEqual(session.browserAuthority.run, run)
        let destinationAgain = try await session.browserSnapshot(for: run)
        XCTAssertEqual(destinationAgain.page.url, destination.absoluteString)
        XCTAssertTrue(destinationAgain.page.text.contains("DESTINATION_PATH_SENTINEL"))
        XCTAssertNotEqual(destinationAgain.documentID, startSnapshot.documentID)
    }

    func testAgentForwardNilDispatchRestoresFreshCurrentDocumentAndReportsUnavailable() async throws {
        let origin = try await startNavigationHTTPFixture()
        let start = origin.appendingPathComponent("start")
        let destination = origin.appendingPathComponent("destination")
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.navigate(to: start.absoluteString)
        try await waitForBrowserSession(session, url: start)
        session.navigate(to: destination.absoluteString)
        try await waitForBrowserSession(session, url: destination)
        session.goBack()
        try await waitForBrowserSession(session, url: start)
        try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        let before = try await session.browserSnapshot(for: run)
        session.performHistoryNavigation = { _ in nil }

        do {
            _ = try await session.browserNavigateForward(
                documentID: before.documentID,
                for: run
            )
            XCTFail("A nil WebKit forward dispatch was reported as submitted")
        } catch {
            XCTAssertEqual(error as? NativeBrowserAuthority.Failure, .unavailable)
        }

        XCTAssertEqual(session.webView.url, start)
        XCTAssertEqual(session.browserAuthority.run, run)
        XCTAssertNil(session.browserAuthority.pending)
        let restored = try await session.browserSnapshot(for: run)
        XCTAssertEqual(restored.page.url, start.absoluteString)
        XCTAssertNotEqual(restored.documentID, before.documentID)
    }

    func testAgentBackRefusesForeignOriginHistoryBeforeDispatch() async throws {
        let origin = try await startNavigationHTTPFixture()
        let current = origin.appendingPathComponent("start")
        var foreignComponents = URLComponents(url: origin, resolvingAgainstBaseURL: false)
        foreignComponents?.host = "localhost"
        foreignComponents?.path = "/cross-origin"
        let foreign = try XCTUnwrap(foreignComponents?.url)
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.navigate(to: foreign.absoluteString)
        try await waitForBrowserSession(session, url: foreign)
        session.navigate(to: current.absoluteString)
        try await waitForBrowserSession(session, url: current)
        try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        let snapshot = try await session.browserSnapshot(for: run)

        do {
            _ = try await session.browserNavigateBack(documentID: snapshot.documentID, for: run)
            XCTFail("Back dispatched to a foreign retained origin")
        } catch {
            XCTAssertEqual(error as? NativeBrowserAuthority.Failure, .accessRequired)
        }
        XCTAssertEqual(session.webView.url, current)
        XCTAssertEqual(session.browserAuthority.run, run)
        XCTAssertNil(session.browserAuthority.pending)
        let stillCurrent = try await session.browserSnapshot(for: run)
        XCTAssertTrue(stillCurrent.page.text.contains("START_PATH_SENTINEL"))
    }

    func testCancelledRunDuringBackArmCannotDispatchOrPublishLateProbe() async throws {
        let origin = try await startNavigationHTTPFixture()
        let start = origin.appendingPathComponent("start")
        let destination = origin.appendingPathComponent("destination")
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.navigate(to: start.absoluteString)
        try await waitForBrowserSession(session, url: start)
        session.navigate(to: destination.absoluteString)
        try await waitForBrowserSession(session, url: destination)
        let grant = try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        let snapshot = try await session.browserSnapshot(for: run)
        let traversal = Task { @MainActor in
            try await session.browserNavigateBack(documentID: snapshot.documentID, for: run)
        }
        try await waitForPendingBrowserOperation(session)
        XCTAssertEqual(session.webView.url, destination)
        XCTAssertEqual(session.browserAuthority.documentID, snapshot.documentID)

        session.cancelBrowserAgentRun(run)
        do {
            let permit = try await traversal.value
            XCTAssertFalse(permit.authorize())
            XCTFail("Cancelled run returned a Back publication permit")
        } catch {}

        XCTAssertNil(session.browserAuthority.pending)
        XCTAssertNil(session.browserAuthority.run)
        XCTAssertEqual(session.browserAuthority.grant, grant)
        XCTAssertEqual(session.browserAuthority.documentID, snapshot.documentID)
        XCTAssertEqual(session.webView.url, destination)
    }

    func testHumanBackDuringAgentBackArmOwnsOneTraversalAndLateProbeCannotPublish() async throws {
        let origin = try await startNavigationHTTPFixture()
        let start = origin.appendingPathComponent("start")
        let destination = origin.appendingPathComponent("destination")
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.navigate(to: start.absoluteString)
        try await waitForBrowserSession(session, url: start)
        session.navigate(to: destination.absoluteString)
        try await waitForBrowserSession(session, url: destination)
        let grant = try session.allowBrowserAgentOnCurrentSite()
        let run = try session.beginBrowserAgentRun()
        let snapshot = try await session.browserSnapshot(for: run)
        let traversal = Task { @MainActor in
            try await session.browserNavigateBack(documentID: snapshot.documentID, for: run)
        }
        try await waitForPendingBrowserOperation(session)
        XCTAssertEqual(session.webView.url, destination)
        XCTAssertEqual(session.browserAuthority.documentID, snapshot.documentID)

        session.goBack()
        do {
            let permit = try await traversal.value
            XCTAssertFalse(permit.authorize())
            XCTFail("Agent Back published after human takeover")
        } catch {}
        try await waitForBrowserSession(session, url: start)

        XCTAssertNil(session.browserAuthority.pending)
        XCTAssertNil(session.browserAuthority.run)
        XCTAssertEqual(session.browserAuthority.grant, grant)
        XCTAssertEqual(session.browserAuthority.documentURL, start)
        XCTAssertEqual(session.webView.url, start)
    }

    func testAgentBackSettlesFragmentHistoryForFreshSnapshot() async throws {
        let origin = try await startNavigationHTTPFixture()
        let start = origin.appendingPathComponent("start")
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.navigate(to: start.absoluteString)
        try await waitForBrowserSession(session, url: start)
        try session.allowBrowserAgentOnCurrentSite()
        _ = try await session.webView.evaluateJavaScript("""
        history.replaceState({marker: 'base'}, '', '/start');
        history.pushState({marker: 'first-fragment'}, '', '#first');
        history.pushState({marker: 'fragment'}, '', '#details');
        """)
        _ = try session.captureBrowserAgentTarget()
        let fragment = try XCTUnwrap(URL(string: start.absoluteString + "#details"))
        XCTAssertEqual(session.webView.url, fragment)
        let run = try session.beginBrowserAgentRun()
        let snapshot = try await session.browserSnapshot(for: run)

        _ = try await session.browserNavigateBack(documentID: snapshot.documentID, for: run)
        let firstFragment = try XCTUnwrap(URL(string: start.absoluteString + "#first"))
        try await waitForBrowserSession(session, url: firstFragment)
        let firstBack = try await session.browserSnapshot(for: run)
        XCTAssertEqual(firstBack.page.url, firstFragment.absoluteString)
        XCTAssertTrue(firstBack.page.text.contains("START_PATH_SENTINEL"))
        let firstMarker = try await historyMarker(in: session.webView)
        XCTAssertEqual(firstMarker, "first-fragment")

        _ = try await session.browserNavigateBack(documentID: firstBack.documentID, for: run)
        try await waitForBrowserSession(session, url: start)
        let fresh = try await session.browserSnapshot(for: run)
        XCTAssertEqual(fresh.page.url, start.absoluteString)
        XCTAssertTrue(fresh.page.text.contains("START_PATH_SENTINEL"))
        let marker = try await historyMarker(in: session.webView)
        XCTAssertEqual(marker, "base")
    }

    func testAgentBackSettlesPushStatePathAndQueryHistoryForFreshSnapshot() async throws {
        let origin = try await startNavigationHTTPFixture()
        let start = origin.appendingPathComponent("start")
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.navigate(to: start.absoluteString)
        try await waitForBrowserSession(session, url: start)
        try session.allowBrowserAgentOnCurrentSite()
        _ = try await session.webView.evaluateJavaScript("""
        history.replaceState({marker: 'base'}, '', '/start?view=base');
        history.pushState({marker: 'second'}, '', '/destination?view=second');
        """)
        _ = try session.captureBrowserAgentTarget()
        let base = try XCTUnwrap(URL(string: origin.absoluteString + "/start?view=base"))
        let second = try XCTUnwrap(URL(string: origin.absoluteString + "/destination?view=second"))
        XCTAssertEqual(session.webView.url, second)
        let run = try session.beginBrowserAgentRun()
        let snapshot = try await session.browserSnapshot(for: run)

        _ = try await session.browserNavigateBack(documentID: snapshot.documentID, for: run)
        try await waitForBrowserSession(session, url: base)
        let fresh = try await session.browserSnapshot(for: run)
        XCTAssertEqual(fresh.page.url, base.absoluteString)
        XCTAssertTrue(fresh.page.text.contains("START_PATH_SENTINEL"))
        let marker = try await historyMarker(in: session.webView)
        XCTAssertEqual(marker, "base")
    }

    func testAgentBackSettlesSameURLPushStateHistoryForFreshSnapshot() async throws {
        let origin = try await startNavigationHTTPFixture()
        let start = origin.appendingPathComponent("start")
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.navigate(to: start.absoluteString)
        try await waitForBrowserSession(session, url: start)
        try session.allowBrowserAgentOnCurrentSite()
        _ = try await session.webView.evaluateJavaScript("""
        history.replaceState({marker: 'base'}, '', '/start');
        history.pushState({marker: 'same-url-second'}, '', '/start');
        """)
        let secondMarker = try await historyMarker(in: session.webView)
        XCTAssertEqual(secondMarker, "same-url-second")
        let run = try session.beginBrowserAgentRun()
        let snapshot = try await session.browserSnapshot(for: run)

        _ = try await session.browserNavigateBack(documentID: snapshot.documentID, for: run)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            let marker = try await historyMarker(in: session.webView)
            if marker == "base", session.browserAuthority.documentID != nil { break }
            if ContinuousClock.now >= deadline {
                XCTFail("Same-URL history traversal did not restore browser authority")
                throw NativeBrowserAuthority.Failure.unavailable
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let fresh = try await session.browserSnapshot(for: run)
        XCTAssertEqual(fresh.page.url, start.absoluteString)
        XCTAssertTrue(fresh.page.text.contains("START_PATH_SENTINEL"))
        let restoredMarker = try await historyMarker(in: session.webView)
        XCTAssertEqual(restoredMarker, "base")
    }

    func testWindowCannotTransferAccessAroundClosedDrainingPane() async throws {
        let store = WorkspaceBrowserStore()
        defer { store.retireAll() }
        let a = try XCTUnwrap(store.ensureSession(for: UUID()))
        let b = try XCTUnwrap(store.ensureSession(for: UUID()))
        try await load(a)
        try await load(b)
        try store.allowAgent(on: a.paneID)
        let run = try a.beginBrowserAgentRun()
        // Reserve the actual authority slot as if a renderer callback is pending.
        let ticket = try a.browserAuthority.begin(.click, for: run, actualURL: page, isLoading: false)
        store.retire(paneIDs: [a.paneID])
        XCTAssertThrowsError(try store.allowAgent(on: b.paneID))
        a.browserAuthority.finish(ticket)
        try store.allowAgent(on: b.paneID)
        XCTAssertTrue(store.agentSession === b)
        XCTAssertNil(a.browserAuthority.grant)
    }

    private func startNavigationHTTPFixture() async throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("fusion-browser-navigation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let portFile = root.appendingPathComponent("port")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-u", "-c", #"""
import http.server, pathlib, sys

START = b'''<!doctype html><html><head><title>Start</title></head><body>
<main>START_PATH_SENTINEL</main>
<button aria-label="Old action">Old action</button>
</body></html>'''
DESTINATION = b'''<!doctype html><html><head><title>Destination</title></head><body>
<main>DESTINATION_PATH_SENTINEL</main>
<button aria-label="Destination action"
 onclick="document.querySelector('main').textContent='DESTINATION_CLICKED_SENTINEL'">Destination action</button>
</body></html>'''
CROSS_ORIGIN = b'''<!doctype html><html><head><title>Cross origin</title></head><body>
<main>CROSS_ORIGIN_SENTINEL</main>
</body></html>'''

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.0'
    def log_message(self, *args):
        pass
    def do_GET(self):
        if self.path == '/start':
            body, status = START, 200
        elif self.path == '/destination':
            body, status = DESTINATION, 200
        elif self.path == '/cross-origin':
            body, status = CROSS_ORIGIN, 200
        elif self.path == '/redirect-cross-origin':
            self.send_response(302)
            self.send_header('Location', 'http://localhost:%d/cross-origin' % self.server.server_port)
            self.send_header('Content-Length', '0')
            self.send_header('Connection', 'close')
            self.end_headers()
            return
        else:
            body, status = b'not found', 404
        self.send_response(status)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Connection', 'close')
        self.end_headers()
        self.wfile.write(body)

server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
pathlib.Path(sys.argv[1]).write_text(str(server.server_port), encoding='ascii')
server.serve_forever(poll_interval=0.05)
"""#, portFile.path]
        process.environment = ["PATH": "/usr/bin:/bin", "PYTHONNOUSERSITE": "1"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        _ = try NativeCodexFixtureServer.start(process, test: self)

        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if let raw = try? String(contentsOf: portFile, encoding: .utf8),
               let port = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
               (1...65_535).contains(port),
               let origin = URL(string: "http://127.0.0.1:\(port)") {
                return origin
            }
            if !process.isRunning { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Loopback browser fixture did not publish an ephemeral port")
        throw NativeBrowserAuthority.Failure.unavailable
    }

    private func waitForBrowserSession(_ session: LocalPreviewSession, url: URL) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.webView.isLoading || session.webView.url != url
                || session.browserAuthority.documentID == nil {
            if ContinuousClock.now >= deadline {
                XCTFail("Loopback browser navigation did not settle at \(url.absoluteString); actual=\(session.webView.url?.absoluteString ?? "nil") loading=\(session.webView.isLoading) document=\(String(describing: session.browserAuthority.documentID)) issue=\(session.navigationIssue ?? "none") grant=\(String(describing: session.browserAuthority.grant))")
                throw NativeBrowserAuthority.Failure.unavailable
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitForPendingBrowserOperation(_ session: LocalPreviewSession) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while session.browserAuthority.pending == nil {
            if ContinuousClock.now >= deadline {
                XCTFail("Browser operation did not reach its renderer suspension point")
                throw NativeBrowserAuthority.Failure.unavailable
            }
            await Task.yield()
        }
    }

    private func viewportY(in webView: WKWebView) async throws -> Int {
        let value = try await webView.evaluateJavaScript("Math.round(window.scrollY)")
        return try XCTUnwrap(value as? NSNumber).intValue
    }

    private func historyMarker(in webView: WKWebView) async throws -> String? {
        try await webView.evaluateJavaScript("history.state?.marker ?? null") as? String
    }
}

@MainActor
private final class DeferredFinishDelegate: NSObject, WKNavigationDelegate {
    let session: LocalPreviewSession
    var finishedNavigation: WKNavigation?

    init(session: LocalPreviewSession) { self.session = session }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        session.webView(webView, decidePolicyFor: action, decisionHandler: decisionHandler)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        session.webView(webView, didStartProvisionalNavigation: navigation)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishedNavigation = navigation
    }
}

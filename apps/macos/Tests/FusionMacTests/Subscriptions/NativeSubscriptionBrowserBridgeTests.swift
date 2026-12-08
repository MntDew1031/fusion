import AppKit
import WebKit
import XCTest
@testable import FusionMac

@MainActor
final class NativeSubscriptionBrowserBridgeTests: XCTestCase {
    func testSubscriptionRequestCarriesExactNativeBrowserBinding() async throws {
        let session = try await fixture()
        defer { session.tearDown() }
        try session.allowBrowserAgentOnCurrentSite()
        let browser = try NativeBrowserRunBinding(session: session)
        defer { browser.cancel() }
        for kind in [NativeLocalProviderKind.codex, .claude] {
            let request = try NativeRuntimeGenerateRequest(prompt: "Inspect the fixture", provider: .init(
                kind: kind, providerId: kind.rawValue, modelId: "fixture", baseUrl: ""),
                timeout: .seconds(120), subscriptionConnectionID: UUID().uuidString, browserBinding: browser)
            XCTAssertTrue(request.browserBinding === browser)
        }
    }
    func testCatalogAdvertisesBrowserOnlyWithSeparateNativeBinding() throws {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        let ordinary = try NativeSubscriptionToolCatalog(configuration: configuration)
        XCTAssertEqual(ordinary.names, ["readFile"])
        let browser = try NativeBrowserConfiguration(grantID: UUID().uuidString.lowercased(), origin: "http://localhost")
        let catalog = try NativeSubscriptionToolCatalog(configuration: configuration, browser: browser)
        XCTAssertEqual(catalog.names, ["readFile"] + browser.tools)
        XCTAssertFalse(catalog.names.contains("runCommand"))
        let codex = NativeCodexWorkspaceToolSpecifications.specifications(catalog: catalog)
        let claude = try NativeClaudeWorkspaceToolSpecifications.specifications(catalog: catalog)
        XCTAssertEqual(codex.compactMap { $0["name"] as? String }, catalog.names.map { "fusion_" + $0 })
        XCTAssertEqual(claude.compactMap { $0["name"] as? String }, catalog.names)
        for schema in [codex, claude] {
            let type = try XCTUnwrap(schema.first { ($0["name"] as? String)?.hasSuffix("browser_type") == true })
            let input = try XCTUnwrap(type["inputSchema"] as? [String: Any])
            let properties = try XCTUnwrap(input["properties"] as? [String: Any])
            let mode = try XCTUnwrap(properties["mode"] as? [String: Any])
            XCTAssertEqual(mode["default"] as? String, "replace")
            XCTAssertEqual(mode["enum"] as? [String], ["replace", "append"])
        }
    }

    func testSubscriptionScreenshotRepliesContainOnlyCaptureMetadata() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let page = try await fixture()
            defer { page.tearDown() }
            try page.allowBrowserAgentOnCurrentSite()
            let browser = try NativeBrowserRunBinding(session: page)
            let workspace = try NativeWorkspaceRunBinding(configuration: .init(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])) { _, _ in
                XCTFail("Browser call escaped to workspace handler")
                return .init(success: false, output: "Unexpected")
            }
            let binding = NativeSubscriptionRunBinding(requestID: "screenshot-fixture", subscriptionConnectionID: UUID().uuidString,
                workspace: workspace, browser: browser, isCurrent: { true })
            let catalog = try NativeSubscriptionToolCatalog(configuration: workspace.configuration, browser: browser.configuration)
            let scope: NativeSubscriptionVendorScope = provider == .codex
                ? .codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn")) : .claude(session: UUID())
            let probe = BrowserSubscriptionProbe()
            let native = try NativeSubscriptionToolSession(binding: binding, scope: scope,
                capability: .init(provider: provider, verifiedVersion: provider == .codex ? NativeCodexProtocol.supportedVersion : "2.1.133",
                    transfer: .init(frameBytes: 4_194_304, replyBytesPerTurn: 16_777_216, maximumProjectedTextUTF16Units: 2_097_152)),
                publisher: .init(prepare: { try .encode(identity: $0, projection: $1) },
                    publish: { reply, admission in try admission.perform { probe.record(reply) } }, cancelAndDrain: { true }),
                deadline: .init(remaining: .seconds(30)))
            try await native.submit(callback(provider, scope: scope, catalog: catalog, number: 1, name: "browser_snapshot", arguments: [:]))
            let snapshot = try JSONDecoder().decode(NativeBrowserDOMSnapshot.self, from: XCTUnwrap(probe.replies.last).projection.sourceReceiptUTF8)
            let before = Int64(Date().timeIntervalSince1970 * 1_000)
            try await native.submit(callback(provider, scope: scope, catalog: catalog, number: 2,
                name: "browser_take_screenshot", arguments: ["documentId": snapshot.documentID]))
            let after = Int64(Date().timeIntervalSince1970 * 1_000)
            let reply = try XCTUnwrap(probe.replies.last)
            native.cancelAdmission()
            let settled = await native.cancelAndDrain()
            XCTAssertEqual(settled, .settled)
            XCTAssertTrue(reply.projection.nativeSuccess)
            XCTAssertFalse(String(decoding: reply.bytes, as: UTF8.self).contains("base64"))
            let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.projection.sourceReceiptUTF8) as? [String: Any])
            XCTAssertEqual(Set(receipt.keys), ["mimeType", "documentId", "width", "height", "sha256", "capturedAtMilliseconds"])
            XCTAssertEqual(receipt["documentId"] as? String, snapshot.documentID)
            XCTAssertEqual(receipt["mimeType"] as? String, "image/jpeg")
            XCTAssertGreaterThan(receipt["width"] as? Int ?? 0, 0)
            XCTAssertGreaterThan(receipt["height"] as? Int ?? 0, 0)
            XCTAssertNotNil((receipt["sha256"] as? String)?.range(of: "^[a-f0-9]{64}$", options: .regularExpression))
            if let captured = receipt["capturedAtMilliseconds"] as? Int64 {
                XCTAssertTrue((before...after).contains(captured))
            } else {
                XCTFail("Missing capture time")
            }
        }
    }

    func testBothProviderCallbacksUseNativeBrowserAndRefuseStaleReferences() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let page = try await fixture()
            defer { page.tearDown() }
            try page.allowBrowserAgentOnCurrentSite()
            let browser = try NativeBrowserRunBinding(session: page)
            let workspace = try NativeWorkspaceRunBinding(configuration: .init(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])) { _, _ in
                XCTFail("Browser call escaped to workspace handler")
                return .init(success: false, output: "Unexpected")
            }
            let binding = NativeSubscriptionRunBinding(requestID: "browser-fixture", subscriptionConnectionID: UUID().uuidString,
                workspace: workspace, browser: browser, isCurrent: { true })
            let catalog = try NativeSubscriptionToolCatalog(configuration: workspace.configuration, browser: browser.configuration)
            let scope: NativeSubscriptionVendorScope = provider == .codex
                ? .codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn")) : .claude(session: UUID())
            let probe = BrowserSubscriptionProbe()
            let native = try NativeSubscriptionToolSession(binding: binding, scope: scope,
                capability: .init(provider: provider, verifiedVersion: provider == .codex ? NativeCodexProtocol.supportedVersion : "2.1.133",
                    transfer: .init(frameBytes: 4_194_304, replyBytesPerTurn: 16_777_216, maximumProjectedTextUTF16Units: 2_097_152)),
                publisher: .init(prepare: { try .encode(identity: $0, projection: $1) },
                    publish: { reply, admission in try admission.perform { probe.record(reply) } }, cancelAndDrain: { true }),
                deadline: .init(remaining: .seconds(30)))
            try await native.submit(callback(provider, scope: scope, catalog: catalog, number: 1, name: "browser_snapshot", arguments: [:]))
            let snapshot = try JSONDecoder().decode(NativeBrowserDOMSnapshot.self, from: XCTUnwrap(probe.replies.last).projection.sourceReceiptUTF8)
            let field = try XCTUnwrap(snapshot.controls.first { $0.name == "Query" })
            let args: [String: Any] = ["documentId": snapshot.documentID, "ref": field.ref, "text": "replacement"]
            try await native.submit(callback(provider, scope: scope, catalog: catalog, number: 2, name: "browser_type", arguments: args))
            XCTAssertTrue(try XCTUnwrap(probe.replies.last).projection.nativeSuccess)
            let final = try await page.webView.evaluateJavaScript("document.querySelector('input').value") as? String
            XCTAssertEqual(final, "replacement")
            try await native.submit(callback(provider, scope: scope, catalog: catalog, number: 3, name: "browser_type", arguments: args))
            XCTAssertFalse(try XCTUnwrap(probe.replies.last).projection.nativeSuccess)
            XCTAssertTrue(String(decoding: try XCTUnwrap(probe.replies.last).projection.sourceReceiptUTF8, as: UTF8.self).contains("Stale page"))
            native.cancelAdmission()
            do {
                try await native.submit(callback(provider, scope: scope, catalog: catalog, number: 4, name: "browser_snapshot", arguments: [:]))
                XCTFail("Cancelled browser was dispatched")
            } catch {}
            let settled = await native.cancelAndDrain()
            XCTAssertEqual(settled, .settled)
            XCTAssertEqual(probe.replies.count, 3)
        }
    }

    private func callback(_ provider: NativeSubscriptionReadCapability.Provider, scope: NativeSubscriptionVendorScope,
        catalog: NativeSubscriptionToolCatalog, number: Int, name: String, arguments: [String: Any]) throws -> NativeSubscriptionVendorCall {
        let frame: [String: Any]
        if provider == .codex {
            frame = ["id": number, "method": "item/tool/call", "params": ["threadId": "thread", "turnId": "turn", "callId": "call-\(number)", "tool": "fusion_" + name, "arguments": arguments]]
            return try NativeCodexWorkspaceCall.decode(JSONSerialization.data(withJSONObject: frame), scope: scope, catalog: catalog)
        }
        frame = ["type": "control_request", "request_id": "outer-\(number)", "request": ["subtype": "mcp_message", "server_name": "fusion", "message": ["jsonrpc": "2.0", "id": number, "method": "tools/call", "params": ["name": name, "arguments": arguments, "_meta": ["claudecode/toolUseId": "call-\(number)", "progressToken": number]]]]]
        return try NativeClaudeWorkspaceCall.decode(JSONSerialization.data(withJSONObject: frame), scope: scope,
            messageID: .init("message-\(number)"), toolUseID: .init("call-\(number)"), expectedNativeToolName: name, catalog: catalog)
    }

    func testClaudeBrowserIdentityPreservesTextBytesAndOptionalMode() throws {
        let document = UUID().uuidString.lowercased(), ref = "br_" + UUID().uuidString.lowercased()
        func key(_ text: String, mode: String? = nil) throws -> NativeClaudeWorkspaceArgumentKey {
            var object = ["documentId": document, "ref": ref, "text": text]
            if let mode { object["mode"] = mode }
            return try NativeClaudeWorkspaceToolSpecifications.argumentKey(JSONSerialization.data(withJSONObject: object), tool: "browser_type")
        }
        XCTAssertNotEqual(try key("é"), try key("e\u{301}"))
        XCTAssertNotEqual(try key("text"), try key("text", mode: "replace"))
        XCTAssertThrowsError(try key("text", mode: "other"))
    }

    func testRevokedBrowserPermitAtWriterPreventsPublicationForBothProviders() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let page = try await fixture()
            defer { page.tearDown() }
            try page.allowBrowserAgentOnCurrentSite()
            let browser = try NativeBrowserRunBinding(session: page)
            let workspace = try NativeWorkspaceRunBinding(configuration: .init(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])) { _, _ in
                XCTFail("Browser call escaped its host"); return .init(success: false, output: "Unexpected")
            }
            let binding = NativeSubscriptionRunBinding(requestID: "permit-fixture", subscriptionConnectionID: UUID().uuidString,
                workspace: workspace, browser: browser, isCurrent: { true })
            let catalog = try NativeSubscriptionToolCatalog(configuration: workspace.configuration, browser: browser.configuration)
            let scope: NativeSubscriptionVendorScope = provider == .codex
                ? .codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn")) : .claude(session: UUID())
            let probe = BrowserSubscriptionProbe()
            let native = try NativeSubscriptionToolSession(binding: binding, scope: scope,
                capability: .init(provider: provider, verifiedVersion: provider == .codex ? NativeCodexProtocol.supportedVersion : "2.1.133",
                    transfer: .init(frameBytes: 4_194_304, replyBytesPerTurn: 16_777_216, maximumProjectedTextUTF16Units: 2_097_152)),
                publisher: .init(prepare: { try .encode(identity: $0, projection: $1) }, publish: { reply, admission in
                    browser.cancel()
                    try admission.perform { probe.record(reply) }
                }, cancelAndDrain: { true }), deadline: .init(remaining: .seconds(30)))
            do {
                try await native.submit(callback(provider, scope: scope, catalog: catalog, number: 1, name: "browser_snapshot", arguments: [:]))
                XCTFail("Revoked result reached the provider")
            } catch {}
            XCTAssertTrue(probe.replies.isEmpty)
            let settled = await native.cancelAndDrain()
            XCTAssertEqual(settled, .settled)
        }
    }

    func testBrowserOnlySubscriptionAndSummaryCannotAcquireTools() async throws {
        let page = try await fixture()
        defer { page.tearDown() }
        try page.allowBrowserAgentOnCurrentSite()
        let browser = try NativeBrowserRunBinding(session: page)
        defer { browser.cancel() }
        let provider = NativeLocalModelProvider(kind: .claude, providerId: "claude", modelId: "default", baseUrl: "")
        let request = try NativeRuntimeGenerateRequest(prompt: "fixture", provider: provider,
            subscriptionConnectionID: UUID().uuidString, browserBinding: browser)
        let runtime = NativeClaudeTextRuntime(resolve: { _ in
            XCTFail("Browser-only request reached the account")
            throw NativeRuntimeError.unsafeCapabilities
        })
        XCTAssertThrowsError(try runtime.prepareRun(for: request, toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil))
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "fixture", provider: provider,
            maximumOutputTokens: 1024, subscriptionConnectionID: UUID().uuidString,
            subscriptionPurpose: .summary, browserBinding: browser))
    }

    func testScriptedClaudeProviderUsesNormalWorkspaceRunAndVisibleBrowser() async throws {
        let page = try await fixture()
        defer { page.tearDown() }
        try page.allowBrowserAgentOnCurrentSite()
        let browser = try NativeBrowserRunBinding(session: page)
        defer { browser.cancel() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FusionBrowserSubscription-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try NativeWorkspaceRunBinding(configuration: .init(grantID: UUID().uuidString.lowercased(), tools: NativeSubscriptionToolCatalog.readNames)) { _, _ in
            XCTFail("Scripted browser provider requested workspace access")
            return .init(success: false, output: "Unexpected")
        }
        let connection = UUID().uuidString
        let binding = NativeSubscriptionRunBinding(requestID: "browser-fixture", subscriptionConnectionID: connection,
            workspace: workspace, browser: browser, isCurrent: { true })
        let request = try NativeRuntimeGenerateRequest(requestID: "browser-fixture", prompt: "Use only the scripted fixture browser tools",
            provider: .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""), timeout: .seconds(30),
            subscriptionConnectionID: connection, browserBinding: browser)
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/claude_workspace_run_fixture.py")
        let names = String(decoding: try JSONEncoder().encode(browser.configuration.tools), as: UTF8.self)
        let process = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [script.path, "browser-success", root.path, names], directory: root,
            environment: ["HOME": root.path, "TMPDIR": root.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"])
        let run = try NativeClaudeWorkspaceRun(process: process, request: request, binding: binding, onEvent: { _ in })
        _ = try await run.run()
        let final = try await page.webView.evaluateJavaScript("document.querySelector('input').value") as? String
        XCTAssertEqual(final, "scripted replacement")
        let captured = try String(contentsOf: root.appendingPathComponent("stdin.jsonl"), encoding: .utf8)
        XCTAssertTrue(captured.contains("browser_snapshot"))
        XCTAssertTrue(captured.contains("finalValueLength"))
    }

    func testTakeoverUnwindsHeldReviewWithoutCancellingSubscriptionOrFreshCall() async throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/browser287/server.py")
        let server = Process(), output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [script.path, "--port", "0"]
        server.standardOutput = output; server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let url = try XCTUnwrap(URL(string: String(decoding: output.fileHandleForReading.availableData,
            as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("FusionReviewTakeover-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let page = LocalPreviewSession(paneID: UUID())
        defer { page.tearDown() }
        page.browserDownloadDirectoryOverride = directory
        page.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        page.navigate(to: url.absoluteString)
        try await wait { !page.webView.isLoading && page.browserAuthority.documentID != nil }
        try page.allowBrowserAgentOnCurrentSite()
        let browser = try NativeBrowserRunBinding(session: page)
        defer { browser.cancel() }
        let workspace = try NativeWorkspaceRunBinding(configuration: .init(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])) { _, _ in
            XCTFail("Browser escaped native host"); return .init(success: false, output: "Unexpected")
        }
        let binding = NativeSubscriptionRunBinding(requestID: "takeover-fixture", subscriptionConnectionID: UUID().uuidString,
            workspace: workspace, browser: browser, isCurrent: { true })
        let catalog = try NativeSubscriptionToolCatalog(configuration: workspace.configuration, browser: browser.configuration)
        let scope = NativeSubscriptionVendorScope.codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn"))
        let probe = BrowserSubscriptionProbe()
        let native = try NativeSubscriptionToolSession(binding: binding, scope: scope,
            capability: .init(provider: .codex, verifiedVersion: NativeCodexProtocol.supportedVersion,
                transfer: .init(frameBytes: 4_194_304, replyBytesPerTurn: 16_777_216, maximumProjectedTextUTF16Units: 2_097_152)),
            publisher: .init(prepare: { try .encode(identity: $0, projection: $1) },
                publish: { reply, admission in try admission.perform { probe.record(reply) } }, cancelAndDrain: { true }),
            deadline: .init(remaining: .seconds(30)))
        var releaseReview: CheckedContinuation<Bool, Never>?
        defer { releaseReview?.resume(returning: false) }
        page.onTransferReview = { _ in await withCheckedContinuation { releaseReview = $0 } }
        try await native.submit(callback(.codex, scope: scope, catalog: catalog, number: 1, name: "browser_snapshot", arguments: [:]))
        let snapshot = try JSONDecoder().decode(NativeBrowserDOMSnapshot.self, from: XCTUnwrap(probe.replies.last).projection.sourceReceiptUTF8)
        let download = try XCTUnwrap(snapshot.controls.first { $0.name == "Download" })
        let call = try callback(.codex, scope: scope, catalog: catalog, number: 2, name: "browser_click",
            arguments: ["documentId": snapshot.documentID, "ref": download.ref])
        let pending = Task { try await native.submit(call) }
        do { try await wait { releaseReview != nil } }
        catch {
            XCTFail("Native download did not reach the held review: \(page.downloadRecords.map(\.status))")
            native.cancelAdmission(); pending.cancel()
            _ = await pending.result
            _ = await native.cancelAndDrain()
            return
        }
        page.takeOverBrowser()
        do { try await pending.value }
        catch {
            XCTFail("Takeover incorrectly terminated the subscription instead of returning userHasControl: \(error)")
            releaseReview?.resume(returning: false); releaseReview = nil
            _ = await native.cancelAndDrain()
            return
        }
        XCTAssertTrue(String(decoding: try XCTUnwrap(probe.replies.last).projection.sourceReceiptUTF8, as: UTF8.self).contains("userHasControl"))
        XCTAssertTrue(workspace.publicationFence.authorize(grantID: workspace.configuration.grantId))
        page.handBackBrowser()
        try await wait { !page.webView.isLoading && page.browserAuthority.documentID != nil }
        try await native.submit(callback(.codex, scope: scope, catalog: catalog, number: 3, name: "browser_snapshot", arguments: [:]))
        let fresh = try JSONDecoder().decode(NativeBrowserDOMSnapshot.self, from: XCTUnwrap(probe.replies.last).projection.sourceReceiptUTF8)
        XCTAssertNotEqual(snapshot.documentID, fresh.documentID)
        let waitCall = try callback(.codex, scope: scope, catalog: catalog, number: 4, name: "browser_wait_for",
            arguments: ["documentId": fresh.documentID, "text": "never appears in fixture", "timeoutMs": 250])
        let next = Task { try await native.submit(waitCall) }
        await Task.yield()
        releaseReview?.resume(returning: false); releaseReview = nil
        try await next.value
        XCTAssertTrue(try XCTUnwrap(probe.replies.last).projection.nativeSuccess)
        XCTAssertTrue(workspace.publicationFence.authorize(grantID: workspace.configuration.grantId))
        _ = await native.cancelAndDrain()
    }

    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func fixture() async throws -> LocalPreviewSession {
        let session = LocalPreviewSession(paneID: UUID())
        let page = URL(string: "http://localhost/subscription-fixture")!
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.webView.loadHTMLString("<html><body><label>Query<input value='existing'></label></body></html>", baseURL: page)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.webView.isLoading || session.webView.url != page || session.browserAuthority.documentID == nil {
            guard ContinuousClock.now < deadline else { session.tearDown(); throw NativeBrowserAuthority.Failure.unavailable }
            try await Task.sleep(for: .milliseconds(20))
        }
        return session
    }

}


private final class BrowserSubscriptionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [NativeSubscriptionPreparedReply] = []
    var replies: [NativeSubscriptionPreparedReply] { lock.withLock { values } }
    func record(_ value: NativeSubscriptionPreparedReply) { lock.withLock { values.append(value) } }
}

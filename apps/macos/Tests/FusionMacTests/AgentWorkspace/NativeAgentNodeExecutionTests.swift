import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Real worker execution, deliberately opt-in. Run only after the separate
/// native kernel denial gates pass; never point these tests at a user's project.
@MainActor
final class NativeAgentNodeExecutionTests: XCTestCase {
    #if DEBUG && !FUSION_RELEASE_BUILD && !FUSION_BUNDLED_NODE_QA
    private let nodeCommand = "/opt/homebrew/bin/node check.cjs"
    private let expectedImages = 97
    private let expectedFlags = ["--no-addons", "--no-global-search-paths", "--no-experimental-ffi"]
    #else
    private let nodeCommand = "node check.cjs"
    private let expectedImages = 1
    private let expectedFlags = ["--no-addons", "--no-global-search-paths"]
    #endif
    private struct Receipt: Decodable {
        let status: String
        let output: String
        let exitCode: Int?
        let terminationSignal: Int?
        let launched: Bool
        let cancelled: Bool
        let timedOut: Bool
        let cleanupIncomplete: Bool
        let message: String
    }

    private func permitExecution() throws {
        guard ProcessInfo.processInfo.environment["FUSION_TEST_NODE_EXECUTION"] == "1" else {
            throw XCTSkip("Real pinned Node execution requires prior kernel denial gates and explicit FUSION_TEST_NODE_EXECUTION=1.")
        }
    }
    private func fixture() throws -> URL {
        let url = URL(fileURLWithPath: "/private/tmp/FusionNodeExecution-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
    private func write(_ source: String, to directory: URL, name: String = "check.cjs") throws {
        try Data(source.utf8).write(to: directory.appendingPathComponent(name))
    }
    private func host(_ url: URL, policy: NativeAgentCommandTimeoutPolicy = .reviewedProjectCommand) throws -> NativeAgentCommandHost {
        try .init(rootURL: url, grantID: UUID().uuidString.lowercased(), timeoutPolicy: policy)
    }
    private func decode(_ result: NativeWorkspaceToolResult) throws -> Receipt {
        try JSONDecoder().decode(Receipt.self, from: Data(result.output.utf8))
    }
    private func execute(_ host: NativeAgentCommandHost, timeout: Int = 10) async throws -> NativeAgentCommandExecutionOutcome {
        let review = try await host.prepare(command: nodeCommand, timeoutSeconds: timeout)
        XCTAssertEqual(review.nodeRuntime?.imagePaths.count, expectedImages)
        #if DEBUG && !FUSION_RELEASE_BUILD && !FUSION_BUNDLED_NODE_QA
        XCTAssertTrue(review.nodeRuntime?.summary.contains(NativeAgentNodeManifest.sourceDigest) == true)
        #else
        XCTAssertTrue(review.nodeRuntime?.summary.contains("sealed signed bundled Node 24.22.3") == true)
        XCTAssertEqual(review.nodeRuntime?.imagePaths, [try BundledNativeHelperLocator.locateRuntimeNode().path])
        #endif
        return await host.executeWithSettlement(reviewID: review.id, authorization: try .init(grantID: host.grantID))
    }
    private func assertSettled(_ outcome: NativeAgentCommandExecutionOutcome,
                               file: StaticString = #filePath, line: UInt = #line) async {
        let settled = await outcome.settlement.waitForSettlement()
        XCTAssertTrue(settled, file: file, line: line)
        XCTAssertEqual(outcome.settlement.state, .confirmed, file: file, line: line)
    }
    private func waitForFile(_ url: URL) async -> Bool {
        // Includes the bounded preflight before the script can publish readiness.
        for _ in 0..<800 {
            if FileManager.default.fileExists(atPath: url.path) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    func testImportsAndWorkspaceWriteSucceedWhileFailedAssertionRemainsFailed() async throws {
        try permitExecution()
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        try write("module.exports = 21;", to: url, name: "app.js")
        try write("""
            const assert = require('node:assert/strict');
            const fs = require('node:fs');
            assert.equal(require('./app.js'), 21);
            fs.writeFileSync('marker.txt', '21');
            console.log('PASS: disposable import and write');
            """, to: url)
        let commands = try host(url)
        let passed = try await execute(commands)
        await assertSettled(passed)
        let receipt = try decode(passed.result)
        XCTAssertTrue(passed.result.success, passed.result.output)
        XCTAssertEqual(receipt.status, "completed")
        XCTAssertEqual(receipt.exitCode, 0)
        XCTAssertNil(receipt.terminationSignal)
        XCTAssertTrue(receipt.launched)
        XCTAssertFalse(receipt.cleanupIncomplete)
        XCTAssertEqual(receipt.output, "PASS: disposable import and write\n")
        XCTAssertEqual(try String(contentsOf: url.appendingPathComponent("marker.txt"), encoding: .utf8), "21")
        #if DEBUG && !FUSION_RELEASE_BUILD && !FUSION_BUNDLED_NODE_QA
        XCTAssertTrue(receipt.message.contains("manifest SHA256 " + NativeAgentNodeManifest.sourceDigest))
        #else
        XCTAssertTrue(receipt.message.contains("manifest SHA256 "))
        #endif
        XCTAssertTrue(receipt.message.contains("not immutable execution attestation"))
        let entryHash = SHA256.hash(data: try Data(contentsOf: url.appendingPathComponent("check.cjs")))
            .map { String(format: "%02x", $0) }.joined()
        XCTAssertTrue(receipt.message.contains("entry SHA256 " + entryHash))
        #if DEBUG && !FUSION_RELEASE_BUILD && !FUSION_BUNDLED_NODE_QA
        let executable = URL(fileURLWithPath: NativeAgentNodeManifest.executable)
        #else
        let executable = try BundledNativeHelperLocator.locateRuntimeNode()
        #endif
        let executableHash = SHA256.hash(data: try Data(contentsOf: executable))
            .map { String(format: "%02x", $0) }.joined()
        XCTAssertTrue(receipt.message.contains("executable SHA256 " + executableHash))
        XCTAssertEqual(SHA256.hash(data: Data(receipt.output.utf8)),
                       SHA256.hash(data: Data("PASS: disposable import and write\n".utf8)))

        try write("console.log('ASSERTION START'); require('node:assert/strict').equal(1, 2, 'disposable assertion');", to: url)
        let failed = try await execute(commands)
        await assertSettled(failed)
        let failure = try decode(failed.result)
        XCTAssertFalse(failed.result.success)
        XCTAssertEqual(failure.status, "completed", "A real nonzero assertion exit is distinct from unverified supervision")
        XCTAssertEqual(failure.exitCode, 1)
        XCTAssertTrue(failure.output.contains("ASSERTION START"))
        XCTAssertTrue(failure.output.contains("AssertionError"))
        XCTAssertFalse(failure.cleanupIncomplete)
        await commands.revoke()
    }

    func testConstructedEnvironmentAndAddonFFIFlagsStayRestricted() async throws {
        try permitExecution()
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let values = ["NODE_OPTIONS": "--require=/nonexistent/fusion-node-fixture.cjs",
                      "NODE_PATH": "/nonexistent/fusion-node-fixture",
                      "DYLD_LIBRARY_PATH": "/nonexistent/fusion-node-fixture",
                      "DYLD_INSERT_LIBRARIES": "/nonexistent/fusion-node-fixture.dylib",
                      "OPENSSL_CONF": "/nonexistent/fusion-node-fixture.cnf",
                      "FUSION_NODE_TEST_SENTINEL": "must-not-be-inherited"]
        let prior = values.keys.map { ($0, getenv($0).map { String(cString: $0) }) }
        defer {
            for (key, value) in prior {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        for (key, value) in values { XCTAssertEqual(setenv(key, value, 1), 0) }
        try write("not a native image", to: url, name: "addon.node")
        try write("""
            const assert = require('node:assert/strict');
            assert.equal(Object.keys(process.env).some(k => k.startsWith('NODE_') || k.startsWith('DYLD_')), false);
            assert.equal(process.env.FUSION_NODE_TEST_SENTINEL, undefined);
            assert.equal(process.env.OPENSSL_CONF, '');
            for (const flag of \(expectedFlags)) {
              assert.ok(process.execArgv.includes(flag), flag);
            }
            assert.throws(() => process.dlopen({ exports: {} }, __dirname + '/addon.node'), { code: 'ERR_DLOPEN_DISABLED' });
            assert.throws(() => require('node:ffi'), { code: 'ERR_UNKNOWN_BUILTIN_MODULE' });
            console.log('PASS: environment, addons and FFI');
            """, to: url)
        let commands = try host(url)
        let outcome = try await execute(commands)
        await assertSettled(outcome)
        let receipt = try decode(outcome.result)
        XCTAssertTrue(outcome.result.success, outcome.result.output)
        XCTAssertEqual(receipt.exitCode, 0)
        XCTAssertEqual(receipt.output, "PASS: environment, addons and FFI\n")
        await commands.revoke()
    }

    func testCancelledShortRunSettlesAndDoesNotClaimVerifiedSuccess() async throws {
        try permitExecution()
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        try write("""
            require('node:fs').writeFileSync('ready.pid', String(process.pid));
            console.log('READY TO CANCEL');
            const timer = setInterval(() => {}, 10);
            setTimeout(() => { clearInterval(timer); process.exit(91); }, 1500);
            """, to: url)
        let commands = try host(url)
        let review = try await commands.prepare(command: nodeCommand, timeoutSeconds: 10)
        let fence = try NativeWorkspacePublicationFence(grantID: commands.grantID)
        let task = Task { await commands.executeWithSettlement(reviewID: review.id, authorization: fence) }
        let ready = await waitForFile(url.appendingPathComponent("ready.pid"))
        task.cancel()
        let outcome = await task.value
        await assertSettled(outcome)
        XCTAssertTrue(ready, "Node must really enter the bounded fixture before cancellation")
        let receipt = try decode(outcome.result)
        XCTAssertFalse(outcome.result.success)
        XCTAssertTrue(receipt.launched)
        XCTAssertTrue(receipt.cancelled)
        XCTAssertFalse(receipt.cleanupIncomplete)
        XCTAssertEqual(receipt.status, "supervisionFailed", "Cancellation also prevents the final identity check certifying the outcome")
        XCTAssertTrue(receipt.message.contains("unverified"))
        XCTAssertEqual(NativeAgentWorkspaceAccessStore.commandOutputStatus(resultJSON: outcome.result.output, success: outcome.result.success), .resultUnverified)
        if ready {
            let text = try String(contentsOf: url.appendingPathComponent("ready.pid"), encoding: .utf8)
            let pid = try XCTUnwrap(Int32(text))
            XCTAssertEqual(kill(pid, 0), -1)
            XCTAssertEqual(errno, ESRCH)
        }
        await commands.revoke()
    }

    func testEntrySelfMutationPreservesExitAndOutputButReturnsUnverified() async throws {
        try permitExecution()
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        try write("""
            require('node:fs').writeSync(1, 'EFFECT BEFORE UNVERIFIED\\n');
            require('node:fs').appendFileSync(__filename, '\\n// deliberate fixture mutation\\n');
            process.exit(0);
            """, to: url)
        let commands = try host(url)
        let outcome = try await execute(commands)
        await assertSettled(outcome)
        let receipt = try decode(outcome.result)
        XCTAssertFalse(outcome.result.success)
        XCTAssertTrue(receipt.launched)
        XCTAssertFalse(receipt.cleanupIncomplete)
        XCTAssertEqual(receipt.status, "supervisionFailed")
        if let signal = receipt.terminationSignal {
            XCTAssertTrue([Int(SIGTERM), Int(SIGKILL)].contains(signal), "Polling may observe the mutation just before the immediate exit")
            XCTAssertNil(receipt.exitCode)
        } else {
            XCTAssertEqual(receipt.exitCode, 0, "Retain a factual clean exit even though the script identity changed")
        }
        XCTAssertEqual(receipt.output, "EFFECT BEFORE UNVERIFIED\n")
        XCTAssertTrue(receipt.message.contains("Effects may have occurred"))
        XCTAssertEqual(NativeAgentWorkspaceAccessStore.commandOutputStatus(resultJSON: outcome.result.output, success: false), .resultUnverified)
        await commands.revoke()
    }

    func testChangedEntryWrongFenceStaleReviewAndSingleUseNeverReplay() async throws {
        try permitExecution()
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let source = "require('node:fs').appendFileSync('executions.txt', 'once\\n');"
        let commands = try host(url)
        for mode in ["changed", "wrongFence", "cancelledReview", "singleUse"] {
            try write(source, to: url)
            let review = try await commands.prepare(command: nodeCommand, timeoutSeconds: 10)
            if mode == "changed" { try write(source + "\n// changed after review", to: url) }
            if mode == "cancelledReview" { await commands.cancelPending(reviewID: review.id) }
            let fence = try NativeWorkspacePublicationFence(grantID: mode == "wrongFence" ? UUID().uuidString.lowercased() : commands.grantID)
            let outcome = await commands.executeWithSettlement(reviewID: review.id, authorization: fence)
            await assertSettled(outcome)
            let receipt = try decode(outcome.result)
            XCTAssertEqual(receipt.launched, mode == "singleUse", outcome.result.output)
            XCTAssertEqual(outcome.result.success, mode == "singleUse", outcome.result.output)
            let replay = await commands.executeWithSettlement(reviewID: review.id, authorization: try .init(grantID: commands.grantID))
            await assertSettled(replay)
            XCTAssertFalse(try decode(replay.result).launched)
            if mode != "singleUse" {
                XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("executions.txt").path))
            }
        }
        XCTAssertEqual(try String(contentsOf: url.appendingPathComponent("executions.txt"), encoding: .utf8), "once\n")
        await commands.revoke()
    }

    func testFullAccessStillReviewsNodeAndDenyDisconnectRebindCannotDispatch() async throws {
        try permitExecution()
        for action in ["deny", "disconnect", "rebind"] {
            let url = try fixture()
            defer { try? FileManager.default.removeItem(at: url) }
            try write("require('node:fs').writeFileSync('forbidden.txt', 'must not run');", to: url)
            let workspace = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: true)
            let commands = try NativeAgentCommandHost(rootURL: url, grantID: workspace.grantID)
            let selected = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
                grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: workspace.rootIdentity,
                displayName: workspace.displayName, persistence: .sessionOnly)
            let settings = NativeAgentApprovalSettings()
            settings.setMode(.fullAccess)
            let store = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
            store.selectChatApprovalMode(.fullAccess)
            store.acquireCommandLease = { _ in XCTFail("Unapproved Node review acquired a lease"); return NativeAgentEditorMutationLease {} }
            await store.replaceHost(workspace, selection: selected, commands: commands)
            let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
            let task = Task {
                await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: workspace.grantID,
                    toolName: "runCommand", arguments: .init(path: ".", command: nodeCommand)), .unmanaged)
            }
            var pending: NativeAgentCommandReview?
            for _ in 0..<700 {
                if let review = store.pendingCommandReview { pending = review; break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard let review = pending else {
                task.cancel(); store.disconnect(); _ = await task.value
                XCTFail("Full Access must publish the real exact-runtime Node review")
                continue
            }
            XCTAssertEqual(review.nodeRuntime?.imagePaths.count, expectedImages)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("forbidden.txt").path))
            if action == "deny" { store.resolveReview(id: review.id, approved: false) }
            else if action == "disconnect" { store.disconnect() }
            else {
                let replacement = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: true)
                let replacementCommands = try NativeAgentCommandHost(rootURL: url, grantID: replacement.grantID)
                await store.replaceHost(replacement, selection: selected, commands: replacementCommands)
            }
            // A late approval for the invalidated review must not restore it.
            store.resolveReview(id: review.id, approved: true)
            let result = await task.value
            XCTAssertFalse(result.success)
            XCTAssertNil(store.pendingCommandReview)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("forbidden.txt").path))
            store.disconnect()
            await commands.revoke()
        }
    }

    func testNodeTimeoutReservesPostcheckWithoutChangingShellOrLocalWorkerLimits() async throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let commands = try host(url)
        // Refusal precedes runtime inspection: this test is portable and opt-out safe.
        do {
            _ = try await commands.prepare(command: nodeCommand, timeoutSeconds: 116)
            XCTFail("Node accepted a timeout that cannot reserve its final verification budget")
        } catch NativeAgentCommandFailure.nodeTimeout { }
        let shell = try await commands.prepare(command: "printf ordinary", timeoutSeconds: 120)
        XCTAssertNil(shell.nodeRuntime)
        XCTAssertEqual(shell.timeoutSeconds, 120)
        await commands.cancelPending(reviewID: shell.id)
        let worker = try host(url, policy: .declaredLocalWorkerCommand)
        let local = try await worker.prepare(command: nodeCommand, timeoutSeconds: 600)
        XCTAssertNil(local.nodeRuntime)
        XCTAssertEqual(local.timeoutSeconds, 600)
        await worker.cancelPending(reviewID: local.id)
        await worker.revoke(); await commands.revoke()
    }
}

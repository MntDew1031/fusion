import Foundation
import XCTest
@testable import FusionMac

/// Opt-in compatibility evidence for the unchanged pinned Claude 2.1.133 CLI.
/// Every model response is scripted by a disposable localhost server. The test
/// never reads an existing Claude state directory, account, token, or keychain.
final class NativeClaudePinnedCompatibilityTests: XCTestCase {
    private let fixtureText = "needle in the pinned compatibility fixture\nsecond line\n"

    func testPinnedVendorCompletesAllTwentyFourCallsThroughProductionRun() async throws {
        try requireOptIn()
        let harness = try await PinnedClaudeCompatibilityHarness.make(mode: "full-budget")
        defer { harness.stop() }

        let outcome = try await harness.run.run()
        XCTAssertEqual(outcome.candidate.text, "Twenty-four native reads completed.")
        let results = harness.calls.values
        XCTAssertEqual(results.count, 24)
        XCTAssertEqual(
            results.map(\.toolName),
            (0..<24).map { NativeSubscriptionToolCatalog.readNames[$0 % 4] }
        )
        try assertRealResultContent(results)
        XCTAssertEqual(harness.events.acceptedCount, 1)
        XCTAssertEqual(harness.events.deltas, ["Twenty-four native reads completed."])
        XCTAssertEqual(try harness.modelRequestCount(), 25)
        XCTAssertEqual(try harness.advertisedCatalog(), NativeSubscriptionToolCatalog.readNames)
    }

    func testPinnedTextThenToolMessageCompletesOneNativeCallAndReturnsOnlyFinalText() async throws {
        try requireOptIn()
        let harness = try await PinnedClaudeCompatibilityHarness.make(mode: "mixed")
        defer { harness.stop() }

        let outcome = try await harness.run.run()
        XCTAssertEqual(outcome.candidate.text, "Mixed block continuation completed.")
        XCTAssertEqual(harness.calls.values.map(\.toolName), ["listDirectory"])
        try assertRealResultContent(harness.calls.values)
        XCTAssertEqual(harness.events.acceptedCount, 1)
        XCTAssertEqual(harness.events.deltas, [
            "I will inspect the fixture. ",
            "Mixed block continuation completed."
        ])
        XCTAssertEqual(try harness.modelRequestCount(), 2)
        XCTAssertEqual(try harness.advertisedCatalog(), NativeSubscriptionToolCatalog.readNames)
    }

    func testPinnedToolThenTextMessageCompletesOneNativeCallAndReturnsOnlyFinalText() async throws {
        try requireOptIn()
        let harness = try await PinnedClaudeCompatibilityHarness.make(mode: "tool-text")
        defer { harness.stop() }

        let outcome = try await harness.run.run()
        XCTAssertEqual(outcome.candidate.text, "Mixed block continuation completed.")
        XCTAssertEqual(harness.calls.values.map(\.toolName), ["listDirectory"])
        try assertRealResultContent(harness.calls.values)
        XCTAssertEqual(harness.events.acceptedCount, 1)
        XCTAssertEqual(harness.events.deltas, [
            "The fixture tool call is ready. ",
            "Mixed block continuation completed."
        ])
        XCTAssertEqual(try harness.modelRequestCount(), 2)
        XCTAssertEqual(try harness.advertisedCatalog(), NativeSubscriptionToolCatalog.readNames)
    }

    func testPinnedThinkingThenTextReturnsTextWithoutReasoningOrSignatureDelta() async throws {
        try requireOptIn()
        let harness = try await PinnedClaudeCompatibilityHarness.make(mode: "thinking")
        defer { harness.stop() }

        let outcome = try await harness.run.run()
        XCTAssertEqual(outcome.candidate.text, "Thinking block completed.")
        XCTAssertTrue(harness.calls.values.isEmpty)
        XCTAssertEqual(harness.events.acceptedCount, 1)
        XCTAssertEqual(harness.events.deltas, ["Thinking block completed."])
        XCTAssertEqual(try harness.modelRequestCount(), 1)
        XCTAssertEqual(try harness.advertisedCatalog(), NativeSubscriptionToolCatalog.readNames)
    }

    func testPinnedRedactedThinkingThenTextReturnsOnlyFinalTextDelta() async throws {
        try requireOptIn()
        let harness = try await PinnedClaudeCompatibilityHarness.make(mode: "redacted-thinking")
        defer { harness.stop() }

        let outcome = try await harness.run.run()
        XCTAssertEqual(outcome.candidate.text, "Redacted thinking block completed.")
        XCTAssertTrue(harness.calls.values.isEmpty)
        XCTAssertEqual(harness.events.acceptedCount, 1)
        XCTAssertEqual(harness.events.deltas, ["Redacted thinking block completed."])
        XCTAssertEqual(try harness.modelRequestCount(), 1)
        XCTAssertEqual(try harness.advertisedCatalog(), NativeSubscriptionToolCatalog.readNames)
    }

    private func assertRealResultContent(_ results: [PinnedClaudeCallProbe.Record]) throws {
        XCTAssertTrue(results.allSatisfy(\.success))
        for result in results {
            let object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any]
            )
            switch result.toolName {
            case "listDirectory":
                XCTAssertEqual(object["path"] as? String, ".")
                XCTAssertEqual(object["totalEntries"] as? Int, 1)
                XCTAssertEqual(object["hasMore"] as? Bool, false)
                let entries = try XCTUnwrap(object["entries"] as? [[String: Any]])
                XCTAssertEqual(entries.compactMap { $0["path"] as? String }, ["sample.txt"])
            case "readFile":
                XCTAssertEqual(object["path"] as? String, "sample.txt")
                XCTAssertEqual(object["text"] as? String, fixtureText)
                XCTAssertEqual(object["byteCount"] as? Int, fixtureText.utf8.count)
                XCTAssertEqual((object["sha256"] as? String)?.count, 64)
            case "readFileRange":
                XCTAssertEqual(object["path"] as? String, "sample.txt")
                XCTAssertEqual(object["text"] as? String, "needle in the pinned compatibility fixture\n")
                XCTAssertEqual(object["startLine"] as? Int, 1)
                XCTAssertEqual(object["endLine"] as? Int, 1)
            case "searchFiles":
                let entries = try XCTUnwrap(object["entries"] as? [[String: Any]])
                XCTAssertEqual(entries.compactMap { $0["path"] as? String }, ["sample.txt"])
                XCTAssertEqual(object["hasMore"] as? Bool, false)
                XCTAssertEqual(object["scanLimitReached"] as? Bool, false)
            default:
                XCTFail("Unexpected native tool result: \(result.toolName)")
            }
        }
    }

    private func requireOptIn() throws {
        guard ProcessInfo.processInfo.environment["FUSION_CLAUDE_PINNED_COMPATIBILITY"] == "1" else {
            throw XCTSkip("Set FUSION_CLAUDE_PINNED_COMPATIBILITY=1 for pinned 2.1.133 / synthetic loopback compatibility checks")
        }
    }
}

private final class PinnedClaudeCompatibilityHarness: @unchecked Sendable {
    let root: URL
    let server: Process
    let serverError: FileHandle
    let child: NativeClaudeAccountProcess
    let host: NativeAgentWorkspaceHost
    let run: NativeClaudeWorkspaceRun
    let calls: PinnedClaudeCallProbe
    let events: PinnedClaudeEventProbe

    private init(
        root: URL,
        server: Process,
        serverError: FileHandle,
        child: NativeClaudeAccountProcess,
        host: NativeAgentWorkspaceHost,
        run: NativeClaudeWorkspaceRun,
        calls: PinnedClaudeCallProbe,
        events: PinnedClaudeEventProbe
    ) {
        self.root = root
        self.server = server
        self.serverError = serverError
        self.child = child
        self.host = host
        self.run = run
        self.calls = calls
        self.events = events
    }

    static func make(mode: String) async throws -> PinnedClaudeCompatibilityHarness {
        let fileManager = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/FusionClaudePinnedCompatibility-" + UUID().uuidString)
        print("CLAUDE_PINNED_COMPATIBILITY_ARTIFACT=\(root.path) mode=\(mode)")
        let state = root.appendingPathComponent("runtime")
        let workspace = root.appendingPathComponent("workspace")
        try fileManager.createDirectory(at: root, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        try fileManager.createDirectory(at: workspace, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        try Data("needle in the pinned compatibility fixture\nsecond line\n".utf8)
            .write(to: workspace.appendingPathComponent("sample.txt"))

        let launch = try NativeClaudeLegacyPinnedFixture.prepare(stateRoot: state)
        let profile = NativeClaudeAccountLaunch.profile.replacingOccurrences(
            of: "(allow network-outbound (remote ip \"*:*\"))",
            with: "(allow network-outbound (remote ip \"localhost:*\"))"
        )
        guard profile != NativeClaudeAccountLaunch.profile else {
            throw PinnedClaudeCompatibilityError.failed("local-profile")
        }
        let profileURL = state.appendingPathComponent("fixture.sb")
        try Data(profile.utf8).write(to: profileURL)
        let settings = state.appendingPathComponent("settings.json")
        try Data(#"{"disableAllHooks":true,"autoMemoryEnabled":false}"#.utf8).write(to: settings)

        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let script = tests.appendingPathComponent("Fixtures/claude_pinned_compatibility_server.py")
        guard fileManager.fileExists(atPath: script.path) else {
            throw PinnedClaudeCompatibilityError.failed("missing-server")
        }
        let serverErrorURL = root.appendingPathComponent("server-stderr.txt")
        try Data().write(to: serverErrorURL)
        let serverError = try FileHandle(forWritingTo: serverErrorURL)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [script.path, root.path, mode]
        server.currentDirectoryURL = root
        server.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path,
                              "TMPDIR": root.path, "LANG": "en_US.UTF-8"]
        server.standardOutput = FileHandle.nullDevice
        server.standardError = serverError
        try server.run()

        do {
            let portURL = root.appendingPathComponent("port")
            let startup = ContinuousClock.now.advanced(by: .seconds(5))
            while !fileManager.fileExists(atPath: portURL.path) {
                guard server.isRunning, ContinuousClock.now < startup else {
                    throw PinnedClaudeCompatibilityError.failed("server-start")
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let port = try String(contentsOf: portURL, encoding: .utf8)
            guard let portNumber = Int(port), (1...65535).contains(portNumber) else {
                throw PinnedClaudeCompatibilityError.failed("server-port")
            }

            let vendor = NativeClaudeLegacyPinnedFixture.executable
            var arguments = [
                "ANTHROPIC_API_KEY=fixture-not-a-real-key",
                "ANTHROPIC_BASE_URL=http://127.0.0.1:\(portNumber)",
                "/usr/bin/sandbox-exec", "-D", "RUNTIME=" + state.path,
                "-D", "EXECUTABLE=" + vendor.path, "-f", profileURL.path, vendor.path,
                "--print", "--input-format", "stream-json", "--output-format", "stream-json",
                "--verbose", "--include-partial-messages", "--no-session-persistence",
                "--tools", "", "--allowedTools"
            ]
            arguments += NativeSubscriptionToolCatalog.readNames.map { "mcp__fusion__" + $0 }
            arguments += [
                "--disable-slash-commands", "--permission-mode", "dontAsk", "--strict-mcp-config",
                "--mcp-config", #"{"mcpServers":{}}"#, "--setting-sources", "", "--settings", settings.path,
                "--model", "default", "--system-prompt",
                "Use only the four supplied Fusion read tools. Follow the scripted fixture response."
            ]
            var environment = launch.environment
            environment["CLAUDE_CODE_TMPDIR"] = launch.environment["TMPDIR"]
            environment["CLAUDE_CODE_ENTRYPOINT"] = "sdk-ts"
            environment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
            environment["CLAUDE_CODE_MAX_OUTPUT_TOKENS"] = "128"
            let child = try NativeClaudeAccountProcess(
                executable: URL(fileURLWithPath: "/usr/bin/env"), arguments: arguments,
                directory: launch.directory, environment: environment, lifetime: launch.lease
            )

            let host = try NativeAgentWorkspaceHost(rootURL: workspace)
            let configuration = try NativeWorkspaceConfiguration(
                grantID: host.grantID, tools: NativeSubscriptionToolCatalog.readNames
            )
            let calls = PinnedClaudeCallProbe()
            let bindingWorkspace = try NativeWorkspaceRunBinding(configuration: configuration) { call, _ in
                let result = await host.execute(call)
                calls.append(toolName: call.toolName, result: result)
                return result
            }
            let requestID = UUID().uuidString.lowercased()
            let connectionID = UUID().uuidString.lowercased()
            let binding = NativeSubscriptionRunBinding(
                requestID: requestID, subscriptionConnectionID: connectionID,
                workspace: bindingWorkspace, isCurrent: {
                    bindingWorkspace.publicationFence.authorize(grantID: configuration.grantId)
                }
            )
            let request = try NativeRuntimeGenerateRequest(
                requestID: requestID,
                prompt: mode == "full-budget" ? "Complete all twenty-four scripted reads." : "Run the compatibility fixture.",
                provider: .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""),
                timeout: .seconds(120), maximumOutputTokens: 128,
                subscriptionConnectionID: connectionID
            )
            let events = PinnedClaudeEventProbe()
            let run = try NativeClaudeWorkspaceRun(process: child, request: request, binding: binding) {
                events.append($0)
            }
            return .init(root: root, server: server, serverError: serverError,
                         child: child, host: host, run: run, calls: calls, events: events)
        } catch {
            try? Data().write(to: root.appendingPathComponent("stop-server"))
            if server.isRunning { server.terminate() }
            try? serverError.close()
            throw error
        }
    }

    func modelRequestCount() throws -> Int {
        let data = try Data(contentsOf: root.appendingPathComponent("requests.json"))
        let records = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        return try XCTUnwrap(records).filter {
            !(($0["path"] as? String) ?? "").contains("count_tokens")
        }.count
    }

    func advertisedCatalog() throws -> [String] {
        let data = try Data(contentsOf: root.appendingPathComponent("requests.json"))
        let records = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        let record = try XCTUnwrap(records.first { !(($0["path"] as? String) ?? "").contains("count_tokens") })
        let file = try XCTUnwrap(record["file"] as? String)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: root.appendingPathComponent(file))) as? [String: Any]
        )
        let tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
        return tools.compactMap { ($0["name"] as? String)?.replacingOccurrences(of: "mcp__fusion__", with: "") }
    }

    func stop() {
        child.stop()
        try? Data().write(to: root.appendingPathComponent("stop-server"))
        if server.isRunning { server.terminate() }
        try? serverError.close()
    }
}

private final class PinnedClaudeCallProbe: @unchecked Sendable {
    struct Record: Equatable, Sendable {
        let toolName: String
        let success: Bool
        let output: String
    }

    private let lock = NSLock()
    private var stored: [Record] = []

    func append(toolName: String, result: NativeWorkspaceToolResult) {
        lock.withLock {
            stored.append(.init(toolName: toolName, success: result.success, output: result.output))
        }
    }

    var values: [Record] {
        lock.withLock { stored }
    }
}

private final class PinnedClaudeEventProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storedDeltas: [String] = []
    private var storedAcceptedCount = 0

    func append(_ event: NativeRuntimeEvent) {
        lock.withLock {
            switch event {
            case .accepted:
                storedAcceptedCount += 1
            case .delta(let text):
                storedDeltas.append(text)
            default:
                break
            }
        }
    }

    var deltas: [String] {
        lock.withLock { storedDeltas }
    }

    var acceptedCount: Int {
        lock.withLock { storedAcceptedCount }
    }
}

private enum PinnedClaudeCompatibilityError: Error {
    case failed(String)
}

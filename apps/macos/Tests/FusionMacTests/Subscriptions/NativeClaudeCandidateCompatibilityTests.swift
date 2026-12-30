import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Opt-in, synthetic loopback evidence for the qualified 2.1.301 executable.
/// A production parser rejection is a failed compatibility test, not acceptance.
final class NativeClaudeCandidateCompatibilityTests: XCTestCase {
    private static var vendor: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["FUSION_CLAUDE_2_1_301_EXECUTABLE"] ?? "/dev/null")
    }
    private static let expectedSHA256 = "1f04c69e1c24e4d0a716a863af0aad8fc64d49a499334c29701f073700276b99"
    private static let fixtureText = "needle in the pinned compatibility fixture\nsecond line\n"
    private static let textPrompt = "Reply using the synthetic text fixture."
    private static let stallPrompt = "Wait for the synthetic cancellation fixture."
    private static let fixtureSettings = #"{"disableAllHooks":true,"autoMemoryEnabled":false,"enabledPlugins":{"cc-plugin-agents-md@builtin":false,"cc-plugin-plugin-authoring@builtin":false}}"#
    private static let fixtureMutationNames = NativeSubscriptionToolCatalog.mutationNames.filter { $0 != "trashPath" }

    private func verifiedCandidateDigest() throws -> String {
        let vendor = Self.vendor
        guard vendor.resolvingSymlinksInPath() == vendor else { throw NativeClaudeAccountError.unsupportedVersion }
        let file = try FileHandle(forReadingFrom: vendor)
        defer { try? file.close() }
        var hash = SHA256()
        while let bytes = try file.read(upToCount: 1024 * 1024), !bytes.isEmpty { hash.update(data: bytes) }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, Self.expectedSHA256)
        guard digest == Self.expectedSHA256 else { throw NativeClaudeAccountError.unsupportedVersion }
        return digest
    }

    private func startFixtureServer(root: URL, mode: String = "workspace", prompt: String? = nil,
                                    effort: String? = nil) async throws -> (process: Process, error: FileHandle, port: Int) {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/claude_2_1_301_compatibility_server.py")
        let errorURL = root.appendingPathComponent("server-stderr.txt")
        try Data().write(to: errorURL)
        let error = try FileHandle(forWritingTo: errorURL)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        var serverArguments = [script.path, root.path]
        if mode.hasPrefix("workspace-") {
            serverArguments += ["--mode", mode]
            if mode.hasPrefix("workspace-transfer-") { serverArguments += ["--max-seconds", "75"] }
        } else if mode != "workspace", let prompt {
            serverArguments += ["--mode", mode, "--expected-model", "claude-opus-5-5", "--expected-prompt", prompt]
            if let effort { serverArguments += ["--expected-effort", effort] }
        }
        server.arguments = serverArguments
        server.currentDirectoryURL = root
        server.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path,
                              "TMPDIR": root.path, "LANG": "en_US.UTF-8"]
        server.standardOutput = FileHandle.nullDevice
        server.standardError = error
        do {
            try server.run()
            let portURL = root.appendingPathComponent("port")
            let startup = ContinuousClock.now.advanced(by: .seconds(5))
            while !FileManager.default.fileExists(atPath: portURL.path) {
                guard server.isRunning, ContinuousClock.now < startup else {
                    throw NativeClaudeAccountError.timedOut
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard let port = Int(try String(contentsOf: portURL, encoding: .utf8)),
                  (1...65535).contains(port) else { throw NativeClaudeAccountError.malformedFrame }
            return (server, error, port)
        } catch let failure {
            if server.isRunning { stopFixtureServer(server, error: error, root: root) }
            else { try? error.close() }
            throw failure
        }
    }

    func testQualifiedCandidateAgainstProductionWorkspaceParser() async throws {
        try await qualifyWorkspace(.read)
    }

    func testQualifiedCandidateWorkspaceModelAndHighEffortReachWire() async throws {
        try await qualifyWorkspace(.modelEffort)
    }

    func testQualifiedCandidateAllFourReadsAgainstProductionWorkspaceParser() async throws {
        try await qualifyWorkspace(.allReads)
    }

    func testQualifiedCandidateFiveReviewedMutations() async throws {
        try await qualifyWorkspace(.mutations)
    }

    func testQualifiedCandidateFiveFullAccessMutations() async throws {
        try await qualifyWorkspace(.mutations, approvalMode: .fullAccess)
    }

    func testQualifiedCandidateReviewedCommandsPreserveFailureReceipts() async throws {
        try await qualifyWorkspace(.commands)
    }

    func testQualifiedCandidateDeclinedCommandNeverLaunches() async throws {
        try await qualifyWorkspace(.declinedCommand)
    }

    func testQualifiedCandidateCommandOutputLimitPreservesNativeReceiptAndBoundedPreview() async throws {
        try await qualifyWorkspace(.commandOutputLimit)
    }

    func testQualifiedCandidateStoppedMutationReviewRejectsLateApproval() async throws {
        try await qualifyWorkspace(.mutations, stopReview: true)
    }

    func testQualifiedCandidateStoppedCommandReviewRejectsLateApproval() async throws {
        try await qualifyWorkspace(.commands, stopReview: true)
    }

    func testQualifiedCandidateTwentyFourReadBudget() async throws {
        try await qualifyWorkspace(.fullBudget)
    }

    func testQualifiedCandidateTextThenToolOrdering() async throws {
        try await qualifyWorkspace(.textTool)
    }

    func testQualifiedCandidateToolThenTextOrdering() async throws {
        try await qualifyWorkspace(.toolText)
    }

    func testQualifiedCandidateThinkingDoesNotBecomeAnswerText() async throws {
        try await qualifyWorkspace(.thinking)
    }

    func testQualifiedCandidateRedactedThinkingDoesNotBecomeAnswerText() async throws {
        try await qualifyWorkspace(.redactedThinking)
    }

    func testQualifiedCandidateLargeControlTransfersRemainByteExact() async throws {
        try await qualifyWorkspace(.transferControl)
    }

    func testQualifiedCandidateLargeUnicodeTransfersRemainByteExact() async throws {
        try await qualifyWorkspace(.transferUnicode)
    }

    private enum ExpectedFixtureOutcome: Error { case reviewStopped, invalidStopEvidence }

    private enum WorkspaceScenario: String {
        case read = "workspace", modelEffort = "workspace-model-effort"
        case allReads = "workspace-all-reads", mutations = "workspace-mutations"
        case commands = "workspace-commands", declinedCommand = "workspace-command-decline"
        case commandOutputLimit = "workspace-command-output-limit"
        case fullBudget = "workspace-full-budget", textTool = "workspace-text-tool", toolText = "workspace-tool-text"
        case thinking = "workspace-thinking", redactedThinking = "workspace-redacted-thinking"
        case transferControl = "workspace-transfer-control", transferUnicode = "workspace-transfer-unicode"
    }
    private static let commandArguments = [
        "printf 'native-command-café-🌱\\n' > marker.txt; cat marker.txt",
        "printf nonzero-output; exit 7", "printf timeout-output; sleep 30"
    ]
    private static let outputLimitCommand = "while :; do printf 'abcdefghijklmnopqrstuvwxyz0123456789'; done"
    private static let outputLimitBytes = Data(String(repeating: "abcdefghijklmnopqrstuvwxyz0123456789", count: 1821).utf8.prefix(65_536))

    @MainActor
    private func qualifyWorkspace(_ scenario: WorkspaceScenario, approvalMode: NativeAgentApprovalMode = .reviewChanges,
                                  stopReview: Bool = false) async throws {
        let allReads = scenario == .allReads || scenario == .fullBudget, mutations = scenario == .mutations
        let outputLimit = scenario == .commandOutputLimit
        let commands = scenario == .commands || scenario == .declinedCommand || outputLimit
        let declined = scenario == .declinedCommand
        let mixed = scenario == .textTool || scenario == .toolText
        let thinking = scenario == .thinking || scenario == .redactedThinking
        let transfer = scenario == .transferControl || scenario == .transferUnicode
        let selectedEffort: String? = scenario == .modelEffort ? "high" : nil
        let fixtureText = scenario == .transferControl ? String(repeating: "\u{1}", count: 262_144)
            : scenario == .transferUnicode ? String(repeating: "😀é\"\\", count: 262_144 / 8) : Self.fixtureText
        // Four duplicated control-text echoes consume 12 MiB before their protocol envelopes.
        let streamLimit = transfer ? 13 * 1024 * 1024 : scenario == .fullBudget ? 256 * 1024 : 128 * 1024
        let frameLimit = transfer ? 4 * 1024 * 1024 : 128 * 1024
        let timeoutSeconds = transfer ? 60 : 20
        let finalText: String
        switch scenario {
        case .read, .modelEffort: finalText = "Candidate native read completed."
        case .allReads: finalText = "Four native reads completed."
        case .mutations: finalText = "Five native mutations verified."
        case .commands: finalText = "Native commands verified."
        case .declinedCommand: finalText = "Command declined without execution."
        case .commandOutputLimit: finalText = "Command output limit verified."
        case .fullBudget: finalText = "Twenty-four native reads completed."
        case .textTool, .toolText: finalText = "Mixed block continuation completed."
        case .thinking: finalText = "Thinking block completed."
        case .redactedThinking: finalText = "Redacted thinking block completed."
        case .transferControl, .transferUnicode: finalText = "Four large native reads completed."
        }
        guard ProcessInfo.processInfo.environment["FUSION_CLAUDE_2_1_301_COMPATIBILITY"] == "1" else {
            throw XCTSkip("Set FUSION_CLAUDE_2_1_301_COMPATIBILITY=1 for isolated candidate loopback evidence")
        }
        let digest = try verifiedCandidateDigest()
        let vendor = Self.vendor

        // Only this opt-in fixture selects the candidate, after the retained
        // executable's exact path and digest have passed above.
        let protocolProfile = NativeClaudeProtocolProfile.candidate2_1_301
        let root = URL(fileURLWithPath: "/private/tmp/FusionClaudeCandidateCompatibility-" + UUID().uuidString)
        print("CLAUDE_2_1_301_COMPATIBILITY_ARTIFACT=" + root.path)
        let state = root.appendingPathComponent("runtime")
        let workspace = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        if transfer { XCTAssertEqual(fixtureText.utf8.count, 262_144) }
        try Data(fixtureText.utf8).write(to: workspace.appendingPathComponent("sample.txt"))
        let launch = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: state)
        for name in ["home", "config"] {
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: state.appendingPathComponent(name).path).isEmpty)
        }

        let mode = scenario.rawValue
        let offeredMutations = NativeSubscriptionToolCatalog.mutationNames.filter {
            approvalMode == .askForApproval || $0 != "trashPath"
        }
        let toolNames = NativeSubscriptionToolCatalog.readNames
            + (mutations || commands ? offeredMutations : [])
            + (commands ? NativeSubscriptionToolCatalog.commandNames : [])
        let fixtureServer = try await startFixtureServer(root: root, mode: mode)
        let server = fixtureServer.process, serverError = fixtureServer.error
        defer {
            stopFixtureServer(server, error: serverError, root: root)
        }
        let port = fixtureServer.port

        let profile = sandboxProfile(port: port)
        let profileURL = state.appendingPathComponent("candidate.sb")
        try Data(profile.utf8).write(to: profileURL)
        let settings = state.appendingPathComponent("settings.json")
        try Data(Self.fixtureSettings.utf8).write(to: settings)
        let arguments = [
            "ANTHROPIC_API_KEY=fixture-not-a-real-key", "ANTHROPIC_BASE_URL=http://127.0.0.1:\(port)",
            "/usr/bin/sandbox-exec", "-D", "RUNTIME=" + state.path, "-D", "EXECUTABLE=" + vendor.path,
            "-f", profileURL.path, vendor.path, "--bare", "--print", "--input-format", "stream-json",
            "--output-format", "stream-json", "--verbose", "--include-partial-messages",
            "--no-session-persistence", "--tools", "", "--allowedTools"
        ] + toolNames.map { "mcp__fusion__" + $0 } + [
            "--disable-slash-commands", "--permission-mode", "dontAsk", "--strict-mcp-config",
            "--mcp-config", #"{"mcpServers":{}}"#, "--setting-sources", "", "--settings", settings.path,
            "--model", "opus", "--system-prompt", "Use only the supplied Fusion tools and synthetic fixture."
        ] + (try NativeClaudeTextProtocol.effortArguments(selectedEffort))
        if let selectedEffort {
            XCTAssertEqual(arguments.filter { $0 == "--effort" }.count, 1)
            let index = try XCTUnwrap(arguments.firstIndex(of: "--effort"))
            XCTAssertEqual(arguments[index + 1], selectedEffort)
        }
        var environment = launch.environment
        environment["CLAUDE_CODE_TMPDIR"] = launch.environment["TMPDIR"]
        environment["CLAUDE_CODE_ENTRYPOINT"] = "sdk-ts"
        environment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
        environment["CLAUDE_CODE_MAX_OUTPUT_TOKENS"] = "128"
        let command: [String: Any] = ["executable": "/usr/bin/env", "arguments": arguments,
                                      "environment": environment, "candidateVersion": "2.1.301",
                                      "candidateSHA256": digest, "selectedModel": "opus",
                                      "expectedResolvedModel": "claude-opus-5-5",
                                      "expectedEffort": (selectedEffort as Any?) ?? NSNull(),
                                      "timeoutSeconds": timeoutSeconds, "stdoutLimitBytes": streamLimit,
                                      "frameLimitBytes": frameLimit, "fixtureBytes": fixtureText.utf8.count,
                                      "fixtureMode": mode]
        try JSONSerialization.data(withJSONObject: command, options: [.sortedKeys])
            .write(to: root.appendingPathComponent("command.json"))

        let child = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: arguments, directory: launch.directory, environment: environment, lifetime: launch.lease)
        do {
            let host = try NativeAgentWorkspaceHost(rootURL: workspace, allowsEditing: mutations || commands)
            let calls = CandidateClaudeCalls()
            let approval = NativeAgentApprovalSettings(); approval.setMode(approvalMode)
            let access = NativeAgentWorkspaceAccessStore(approvalSettings: approval)
            var leaseAcquisitions = 0, leaseReleases = 0
            access.acquireMutationLease = { _, _ in
                leaseAcquisitions += 1
                return NativeAgentEditorMutationLease { leaseReleases += 1 }
            }
            access.acquireCommandLease = { _ in
                leaseAcquisitions += 1
                return NativeAgentEditorMutationLease { leaseReleases += 1 }
            }
            defer { access.disconnect() }
            let bindingWorkspace: NativeWorkspaceRunBinding
            if mutations || commands {
                let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
                    grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity,
                    displayName: host.displayName, persistence: .sessionOnly)
                let commandHost = commands ? try NativeAgentCommandHost(rootURL: workspace, grantID: host.grantID) : nil
                await access.replaceHost(host, selection: selection, commands: commandHost)
                if approvalMode == .reviewChanges { access.requireApprovalForSession() }
                bindingWorkspace = try XCTUnwrap(access.binding(selection: selection, isCurrent: { true }))
                    .observingResults { call, result in calls.append(call.toolName, result: result) }
            } else {
                let configuration = try NativeWorkspaceConfiguration(grantID: host.grantID, tools: toolNames)
                bindingWorkspace = try NativeWorkspaceRunBinding(configuration: configuration) { call, _ in
                    let result = await host.execute(call)
                    calls.append(call.toolName, result: result)
                    return result
                }
            }
            let configuration = bindingWorkspace.configuration
            let originalPaths = try FileManager.default.subpathsOfDirectory(atPath: workspace.path).sorted()
            let requestID = UUID().uuidString.lowercased()
            let connectionID = UUID().uuidString.lowercased()
            let binding = NativeSubscriptionRunBinding(requestID: requestID, subscriptionConnectionID: connectionID,
                workspace: bindingWorkspace, isCurrent: {
                    bindingWorkspace.publicationFence.authorize(grantID: configuration.grantId)
                })
            let request = try NativeRuntimeGenerateRequest(requestID: requestID,
                prompt: commands ? "Execute only the bounded synthetic command fixture under native review."
                    : mutations ? "Perform the five synthetic native changes under review."
                    : allReads ? "Use the four supplied Fusion read tools on sample.txt and report completion."
                    : "Read sample.txt once through Fusion and report completion.",
                provider: .init(kind: .claude, providerId: "claude", modelId: "opus", baseUrl: ""),
                timeout: .seconds(timeoutSeconds), maximumOutputTokens: 128, subscriptionConnectionID: connectionID,
                reasoningEffort: selectedEffort)
            var limits = NativeClaudeWorkspaceTransport.Limits.production
            limits.frameBytes = frameLimit
            limits.stdoutBytes = streamLimit
            limits.mailboxBytes = min(streamLimit, NativeClaudeWorkspaceTransport.Limits.production.mailboxBytes)
            let events = CandidateClaudeEvents()
            let run = try NativeClaudeWorkspaceRun(process: child, lease: launch.lease, request: request, binding: binding,
                workspaceCapability: commands ? .reviewedCommands : (mutations ? .reviewedMutations : .reads),
                protocolProfile: protocolProfile, transportLimits: limits) { events.append($0) }
            var result: [String: Any] = ["candidateSHA256": digest, "selectedModel": "opus",
                                         "expectedResolvedModel": "claude-opus-5-5"]
            var rejection: String?
            do {
                let work = Task { defer { events.finish() }; return try await run.run() }
                let outcome: NativeClaudeWorkspaceRun.Outcome
                do {
                    if stopReview {
                        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                        while (commands ? access.pendingCommandReview?.id : access.pendingReview?.id) == nil && !events.finished {
                            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
                            try await Task.sleep(for: .milliseconds(10))
                        }
                        if events.finished { _ = try await work.value }
                        let reviewID = try XCTUnwrap(commands ? access.pendingCommandReview?.id : access.pendingReview?.id)
                        XCTAssertFalse(access.stopReview(id: UUID()) { _ in
                            XCTFail("A foreign review must not invoke cancellation"); return false
                        })
                        XCTAssertTrue(bindingWorkspace.publicationFence.authorize(grantID: configuration.grantId))
                        XCTAssertEqual(leaseAcquisitions, 0); XCTAssertEqual(leaseReleases, 0)
                        XCTAssertTrue(calls.records.isEmpty)
                        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: workspace.path).sorted(), originalPaths)
                        let stoppedAt = ContinuousClock.now
                        let didStop = access.stopReview(id: reviewID) { fence in
                            guard fence === bindingWorkspace.publicationFence else { return false }
                            run.cancelAdmission(); work.cancel(); return true
                        }
                        guard didStop, !bindingWorkspace.publicationFence.authorize(grantID: configuration.grantId) else {
                            throw ExpectedFixtureOutcome.invalidStopEvidence
                        }
                        while !events.finished {
                            guard stoppedAt.duration(to: .now) < .seconds(5) else { throw NativeRuntimeError.timedOut }
                            try await Task.sleep(for: .milliseconds(10))
                        }
                        guard case .failure = await work.result else { throw ExpectedFixtureOutcome.invalidStopEvidence }
                        let stoppedCleanup = await run.cancelAndDrainState()
                        guard stoppedCleanup == .settled, stoppedAt.duration(to: .now) < .seconds(5) else {
                            throw ExpectedFixtureOutcome.invalidStopEvidence
                        }
                        access.resolveReview(id: reviewID, approved: true)
                        XCTAssertFalse(access.stopReview(id: reviewID) { _ in
                            XCTFail("Settled review must not invoke cancellation again"); return false
                        })
                        XCTAssertNil(access.pendingReview); XCTAssertNil(access.pendingCommandReview)
                        XCTAssertFalse(access.isApplying)
                        guard leaseAcquisitions == 0, leaseReleases == 0,
                              access.pendingReview == nil, access.pendingCommandReview == nil, !access.isApplying,
                              !calls.records.contains(where: { $0.success }),
                              try FileManager.default.subpathsOfDirectory(atPath: workspace.path).sorted() == originalPaths,
                              try Data(contentsOf: workspace.appendingPathComponent("sample.txt")) == Data(Self.fixtureText.utf8) else {
                            throw ExpectedFixtureOutcome.invalidStopEvidence
                        }
                        throw ExpectedFixtureOutcome.reviewStopped
                    }
                    if mutations && approvalMode == .reviewChanges {
                        for (index, name) in Self.fixtureMutationNames.enumerated() {
                            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                            while access.pendingReview == nil && !events.finished {
                                guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
                                try await Task.sleep(for: .milliseconds(10))
                            }
                            if events.finished { _ = try await work.value }
                            let review = try XCTUnwrap(access.pendingReview)
                            XCTAssertEqual(review.toolName, name)
                            XCTAssertEqual(calls.records.count, index, "No native mutation before its exact review")
                            if index == 0 {
                                XCTAssertEqual(Data(review.newText.utf8), Data("first café 🌱\u{1}\n".utf8))
                                XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("a.txt").path))
                            }
                            access.resolveReview(id: review.id, approved: true)
                        }
                    }
                    if commands {
                        let expected = declined ? ["printf forbidden > forbidden.txt"] : outputLimit ? [Self.outputLimitCommand] : Self.commandArguments
                        for (index, command) in expected.enumerated() {
                            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                            while access.pendingCommandReview == nil && !events.finished {
                                guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
                                try await Task.sleep(for: .milliseconds(10))
                            }
                            if events.finished { _ = try await work.value }
                            let review = try XCTUnwrap(access.pendingCommandReview)
                            XCTAssertEqual(Data(review.command.utf8), Data(command.utf8))
                            XCTAssertEqual(review.workingDirectory, ".")
                            XCTAssertEqual(review.timeoutSeconds, declined || outputLimit ? 5 : [5, 5, 1][index])
                            XCTAssertEqual(leaseReleases, index, "Previous native command must settle before the next review")
                            if index == 0 {
                                XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent(declined ? "forbidden.txt" : "marker.txt").path))
                            }
                            access.resolveReview(id: review.id, approved: !declined)
                        }
                    }
                    outcome = try await work.value
                } catch {
                    work.cancel()
                    _ = await run.cancelAndDrainState()
                    _ = await work.result
                    throw error
                }
                result["status"] = "accepted"
                result["actualModel"] = outcome.candidate.model
                result["stdoutBytes"] = outcome.metrics.stdoutBytes
                XCTAssertEqual(outcome.candidate.model, "claude-opus-5-5")
                XCTAssertEqual(outcome.candidate.text, finalText)
                let preamble = scenario == .textTool ? "I will inspect the fixture. " : "The fixture tool call is ready. "
                XCTAssertEqual(events.deltas, mixed ? [preamble, finalText] : [finalText])
                XCTAssertEqual(calls.values, commands ? (declined || outputLimit ? ["runCommand:false"] : ["runCommand:true", "runCommand:false", "runCommand:false"])
                    : mutations ? Self.fixtureMutationNames.map { $0 + ":true" }
                    : thinking ? [] : mixed ? ["listDirectory:true"] : transfer ? Array(repeating: "readFile:true", count: 4)
                    : (allReads ? (0..<(scenario == .fullBudget ? 24 : 4)).map { NativeSubscriptionToolCatalog.readNames[$0 % 4] + ":true" } : ["readFile:true"]))
                if mutations {
                    XCTAssertEqual(leaseReleases, 5)
                    XCTAssertNil(access.pendingReview); XCTAssertFalse(access.isApplying)
                    try assertNativeMutationOutputs(calls.records, workspace: workspace, root: root)
                } else if commands {
                    XCTAssertEqual(leaseReleases, declined ? 0 : outputLimit ? 1 : 3)
                    XCTAssertNil(access.pendingCommandReview); XCTAssertFalse(access.isApplying)
                    try assertNativeCommandOutputs(calls.records, workspace: workspace, root: root, declined: declined, outputLimit: outputLimit)
                    if outputLimit {
                        XCTAssertEqual(Data(try XCTUnwrap(access.lastCommandOutput).utf8), Self.outputLimitBytes)
                    }
                } else { try assertNativeReadOutputs(calls.records, expectedText: fixtureText) }
                if transfer {
                    XCTAssertEqual(try Data(contentsOf: workspace.appendingPathComponent("sample.txt")), Data(fixtureText.utf8))
                }
                XCTAssertEqual(events.acceptedCount, 1)
                XCTAssertLessThanOrEqual(outcome.metrics.stdoutBytes, streamLimit)
            } catch ExpectedFixtureOutcome.reviewStopped {
                result["status"] = "cancelledReviewSettled"
            } catch {
                result["status"] = "rejected"
                result["errorType"] = String(describing: type(of: error))
                result["error"] = String(describing: error)
                rejection = String(describing: error)
            }
            let settled = await run.cancelAndDrainState()
            let physical = await child.drainState()
            result["runCleanup"] = String(describing: settled)
            result["processCleanup"] = String(describing: physical)
            result["processExitCode"] = child.exitCode.map(Int.init) ?? -1
            result["nativeCalls"] = calls.values
            result["acceptedCount"] = events.acceptedCount
            if rejection == nil {
                let records = try Data(contentsOf: root.appendingPathComponent("requests.json"))
                let requests = try XCTUnwrap(JSONSerialization.jsonObject(with: records) as? [[String: Any]])
                result["mockRequests"] = requests.count
                let modelRequests = requests.filter { ($0["path"] as? String)?.split(separator: "?").first?.hasSuffix("/messages") == true }
                result["mockModelRequests"] = modelRequests.count
                let expectedRequests = stopReview || thinking ? 1 : commands ? (declined || outputLimit ? 2 : 4) : mutations ? 6
                    : scenario == .fullBudget ? 25 : allReads || transfer ? 5 : 2
                guard modelRequests.count == expectedRequests else { throw NativeClaudeAccountError.malformedFrame }
                if let selectedEffort {
                    for record in modelRequests {
                        let file = try XCTUnwrap(record["file"] as? String)
                        let body = try XCTUnwrap(JSONSerialization.jsonObject(with:
                            Data(contentsOf: root.appendingPathComponent(file))) as? [String: Any])
                        XCTAssertEqual(body["model"] as? String, "claude-opus-5-5")
                        let outputConfig = try XCTUnwrap(body["output_config"] as? [String: Any])
                        XCTAssertEqual(outputConfig["effort"] as? String, selectedEffort)
                    }
                }
            }
            try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
                .write(to: root.appendingPathComponent("result.json"))
            XCTAssertEqual(settled, .settled)
            XCTAssertEqual(physical, .settled)
            if settled == .settled && physical == .settled {
                XCTAssertEqual(child.closeOwnedIOAfterJoin(), .settled)
                XCTAssertEqual(launch.lease.releaseAfterOwnedDrain(), .settled)
            }
            if let rejection {
                XCTFail("Claude 2.1.301 compatibility run rejected: \(rejection). See \(root.path)")
            }
        } catch {
            child.stop()
            let physical = await child.drainState()
            let failure: [String: Any] = ["status": "setupRejected", "candidateSHA256": digest,
                                          "errorType": String(describing: type(of: error)),
                                          "error": String(describing: error),
                                          "processCleanup": String(describing: physical)]
            if let bytes = try? JSONSerialization.data(withJSONObject: failure, options: [.sortedKeys]) {
                try? bytes.write(to: root.appendingPathComponent("result.json"))
            }
            if physical == .settled {
                _ = child.closeOwnedIOAfterJoin()
                _ = launch.lease.releaseAfterOwnedDrain()
            }
            throw error
        }
    }

    private func assertNativeCommandOutputs(_ records: [CandidateClaudeCalls.Record], workspace: URL, root: URL, declined: Bool, outputLimit: Bool) throws {
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("forbidden.txt").path))
        if !declined && !outputLimit {
            XCTAssertEqual(try Data(contentsOf: workspace.appendingPathComponent("marker.txt")), Data("native-command-café-🌱\n".utf8))
        }
        XCTAssertEqual(try Data(contentsOf: workspace.appendingPathComponent("sample.txt")), Data(Self.fixtureText.utf8))
        let requests = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("requests.json"))) as? [[String: Any]])
        let modelRequests = requests.filter { ($0["path"] as? String)?.split(separator: "?").first?.hasSuffix("/messages") == true }
        let last = try XCTUnwrap(modelRequests.last?["file"] as? String)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(last))) as? [String: Any])
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        let results = messages.flatMap { $0["content"] as? [[String: Any]] ?? [] }.filter { $0["type"] as? String == "tool_result" }
        XCTAssertEqual(results.count, declined || outputLimit ? 1 : 3)
        for (index, pair) in zip(records, results).enumerated() {
            let (record, projected) = pair
            XCTAssertEqual(projected["is_error"] as? Bool ?? false, !record.success)
            let returned: String
            if record.success {
                let blocks = try XCTUnwrap(projected["content"] as? [[String: String]])
                XCTAssertEqual(blocks.count, 1)
                returned = try XCTUnwrap(blocks.first?["text"])
            } else { returned = try XCTUnwrap(projected["content"] as? String) }
            if outputLimit {
                try assertOutputLimitPreview(returned, original: record.output)
                XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("marker.txt").path))
                continue
            }
            XCTAssertEqual(Data(returned.utf8), Data(record.output.utf8))
            if declined {
                XCTAssertEqual(record.output, "The command was declined. No command was launched.")
                continue
            }
            let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(record.output.utf8)) as? [String: Any])
            XCTAssertEqual(receipt["launched"] as? Bool, true)
            XCTAssertEqual(receipt["cleanupIncomplete"] as? Bool, false)
            XCTAssertEqual(receipt["cancelled"] as? Bool, false)
            XCTAssertEqual(receipt["truncated"] as? Bool, false)
            XCTAssertEqual(receipt["workspaceChanged"] as? Bool, false)
            XCTAssertEqual(receipt["timedOut"] as? Bool, index == 2)
            XCTAssertEqual(receipt["status"] as? String, index == 2 ? "timedOut" : "completed")
            XCTAssertEqual(receipt["output"] as? String, ["native-command-café-🌱\n", "nonzero-output", "timeout-output"][index])
            if index < 2 {
                XCTAssertEqual(receipt["exitCode"] as? Int, [0, 7][index])
                XCTAssertNil(receipt["terminationSignal"])
            } else {
                XCTAssertNil(receipt["exitCode"])
                XCTAssertEqual(receipt["terminationSignal"] as? Int, Int(SIGTERM))
            }
        }
    }

    private func assertOutputLimitPreview(_ text: String, original: String) throws {
        let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any])
        XCTAssertEqual(receipt["status"] as? String, "outputLimit")
        XCTAssertEqual(receipt["launched"] as? Bool, true)
        XCTAssertEqual(receipt["truncated"] as? Bool, true)
        for key in ["timedOut", "cancelled", "cleanupIncomplete", "workspaceChanged"] {
            XCTAssertEqual(receipt[key] as? Bool, false)
        }
        XCTAssertEqual(Data(try XCTUnwrap(receipt["output"] as? String).utf8), Self.outputLimitBytes)
        XCTAssertLessThanOrEqual(text.utf16.count, 9000)
        let summary = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let extra: Set<String> = ["representation", "version", "nativeSuccess", "sourceReceiptUTF8Bytes", "sourceReceiptSHA256", "outputPreview", "notice"]
        XCTAssertEqual(Set(summary.keys), Set(receipt.keys).subtracting(["output"]).union(extra))
        XCTAssertEqual(summary["representation"] as? String, "fusion.commandFailurePreview")
        XCTAssertEqual(summary["version"] as? Int, 1)
        XCTAssertEqual(summary["nativeSuccess"] as? Bool, false)
        for (key, value) in receipt where key != "output" {
            if let value = value as? String {
                XCTAssertEqual(Data(try XCTUnwrap(summary[key] as? String).utf8), Data(value.utf8))
            } else if let value = value as? [String] {
                XCTAssertEqual(try XCTUnwrap(summary[key] as? [String]).map { Data($0.utf8) }, value.map { Data($0.utf8) })
            } else {
                XCTAssertEqual(try XCTUnwrap(summary[key] as? NSNumber), try XCTUnwrap(value as? NSNumber))
            }
        }
        XCTAssertEqual(summary["sourceReceiptUTF8Bytes"] as? Int, original.utf8.count)
        XCTAssertEqual(summary["sourceReceiptSHA256"] as? String,
                       SHA256.hash(data: Data(original.utf8)).map { String(format: "%02x", $0) }.joined())
        let notice = try XCTUnwrap(summary["notice"] as? String).lowercased()
        XCTAssertTrue(notice.contains("omitted") && notice.contains("latest"))
        let preview = try XCTUnwrap(summary["outputPreview"] as? [String: Any])
        XCTAssertEqual(Set(preview.keys), ["prefix", "suffix", "capturedUTF8Bytes", "includedUTF8Bytes", "omittedUTF8Bytes", "capturedSHA256", "previewTruncated"])
        let prefix = Data(try XCTUnwrap(preview["prefix"] as? String).utf8)
        let suffix = Data(try XCTUnwrap(preview["suffix"] as? String).utf8)
        XCTAssertFalse(prefix.isEmpty); XCTAssertFalse(suffix.isEmpty)
        XCTAssertTrue(Self.outputLimitBytes.starts(with: prefix))
        XCTAssertEqual(Self.outputLimitBytes.suffix(suffix.count), suffix)
        XCTAssertEqual(preview["capturedUTF8Bytes"] as? Int, Self.outputLimitBytes.count)
        XCTAssertEqual(preview["includedUTF8Bytes"] as? Int, prefix.count + suffix.count)
        XCTAssertEqual(preview["omittedUTF8Bytes"] as? Int, Self.outputLimitBytes.count - prefix.count - suffix.count)
        XCTAssertGreaterThan(Self.outputLimitBytes.count - prefix.count - suffix.count, 0)
        XCTAssertEqual(preview["capturedSHA256"] as? String,
                       SHA256.hash(data: Self.outputLimitBytes).map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(preview["previewTruncated"] as? Bool, true)
    }

    private func assertNativeMutationOutputs(_ records: [CandidateClaudeCalls.Record], workspace: URL, root: URL) throws {
        XCTAssertEqual(try Data(contentsOf: workspace.appendingPathComponent("folder/moved.txt")), Data("edited café 🌱\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("a.txt").path))
        XCTAssertEqual(try Data(contentsOf: workspace.appendingPathComponent("sample.txt")), Data(Self.fixtureText.utf8))
        let requests = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("requests.json"))) as? [[String: Any]])
        let modelRequests = requests.filter { ($0["path"] as? String)?.split(separator: "?").first?.hasSuffix("/messages") == true }
        let last = try XCTUnwrap(modelRequests.last?["file"] as? String)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(last))) as? [String: Any])
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        let results = messages.flatMap { $0["content"] as? [[String: Any]] ?? [] }.filter { $0["type"] as? String == "tool_result" }
        XCTAssertEqual(results.count, 5); XCTAssertEqual(records.count, 5)
        for (record, result) in zip(records, results) {
            XCTAssertTrue(record.success)
            let content = try XCTUnwrap(result["content"] as? [[String: String]])
            XCTAssertEqual(content.count, 1)
            XCTAssertEqual(Data(try XCTUnwrap(content.first?["text"]).utf8), Data(record.output.utf8))
            let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(record.output.utf8)) as? [String: Any])
            let recovery = try XCTUnwrap(receipt["recoveryPath"] as? String)
            XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.appendingPathComponent(recovery).appendingPathComponent("verified.json").path))
        }
    }

    private func assertNativeReadOutputs(_ records: [CandidateClaudeCalls.Record], expectedText: String) throws {
        for record in records {
            XCTAssertTrue(record.success)
            let value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(record.output.utf8)) as? [String: Any])
            switch record.name {
            case "listDirectory":
                XCTAssertEqual(value["path"] as? String, ".")
                XCTAssertEqual(value["totalEntries"] as? Int, 1)
                XCTAssertEqual(value["hasMore"] as? Bool, false)
                let entries = try XCTUnwrap(value["entries"] as? [[String: Any]])
                XCTAssertEqual(entries.compactMap { $0["path"] as? String }, ["sample.txt"])
            case "readFile":
                XCTAssertEqual(value["path"] as? String, "sample.txt")
                XCTAssertEqual(Data(try XCTUnwrap(value["text"] as? String).utf8), Data(expectedText.utf8))
                XCTAssertEqual(value["byteCount"] as? Int, expectedText.utf8.count)
                XCTAssertEqual(value["sha256"] as? String,
                    SHA256.hash(data: Data(expectedText.utf8)).map { String(format: "%02x", $0) }.joined())
            case "readFileRange":
                XCTAssertEqual(value["path"] as? String, "sample.txt")
                XCTAssertEqual(value["text"] as? String, "needle in the pinned compatibility fixture\n")
                XCTAssertEqual(value["startLine"] as? Int, 1)
                XCTAssertEqual(value["endLine"] as? Int, 1)
            case "searchFiles":
                let entries = try XCTUnwrap(value["entries"] as? [[String: Any]])
                XCTAssertEqual(entries.compactMap { $0["path"] as? String }, ["sample.txt"])
                XCTAssertEqual(value["hasMore"] as? Bool, false)
                XCTAssertEqual(value["scanLimitReached"] as? Bool, false)
            default:
                XCTFail("Unexpected native tool: " + record.name)
            }
        }
    }

    func testQualifiedCandidateTextStream() async throws {
        try await runTextSuccess(effort: nil)
    }

    func testQualifiedCandidateTextStreamWithSelectedLowEffort() async throws {
        try await runTextSuccess(effort: "low")
    }

    func testQualifiedCandidateTextStreamWithSelectedHighEffort() async throws {
        try await runTextSuccess(effort: "high")
    }

    private func runTextSuccess(effort: String?) async throws {
        try requireOptIn()
        let request = try textRequest(prompt: Self.textPrompt, effort: effort)
        let fixture = try await makeTextFixture(mode: "text-success", prompt: Self.textPrompt, effort: effort)
        defer { stopFixtureServer(fixture.server, error: fixture.serverError, root: fixture.root) }
        let events = CandidateClaudeTextEvents()
        var rejection: String?
        do { try await fixture.client.generateText(request) { events.append($0) } }
        catch { rejection = String(describing: error) }
        let accountState = await fixture.client.disconnectState()
        let child = fixture.processBox.process
        let productionArguments = fixture.processBox.productionArguments
        let recorded: [String: Any] = ["status": rejection == nil ? "accepted" : "rejected",
            "candidateSHA256": fixture.digest, "mode": "text-success", "effort": (effort as Any?) ?? NSNull(),
            "error": (rejection as Any?) ?? NSNull(), "events": events.values.map(String.init(describing:)),
            "accountCleanup": String(describing: accountState),
            "processCleanup": String(describing: child?.physicalCleanupState ?? .pending),
            "processExitCode": child?.exitCode.map(Int.init) ?? -1,
            "originalProcesses": fixture.processBox.count]
        try JSONSerialization.data(withJSONObject: recorded, options: [.sortedKeys])
            .write(to: fixture.root.appendingPathComponent("result.json"))
        XCTAssertNil(rejection, "Claude 2.1.301 text compatibility rejected: \(rejection ?? ""). See \(fixture.root.path)")
        XCTAssertEqual(events.values, [.accepted, .delta("Candidate text stream completed."),
            .completed(text: "Candidate text stream completed.", finishReason: "stop", usage: nil)])
        XCTAssertEqual(productionArguments.filter { $0 == "--effort" }.count, effort == nil ? 0 : 1)
        if let effort, let index = productionArguments.firstIndex(of: "--effort") {
            XCTAssertEqual(productionArguments[index + 1], effort)
        }
        XCTAssertEqual(fixture.processBox.count, 1)
        XCTAssertEqual(child?.physicalCleanupState, .settled)
        XCTAssertEqual(child?.exitCode, 0)
        XCTAssertEqual(accountState, .settled)
        XCTAssertFalse(fixture.launch.lease.isHeld)
    }

    func testQualifiedCandidateTextCancellationAfterSyntheticRequest() async throws {
        try requireOptIn()
        let request = try textRequest(prompt: Self.stallPrompt, effort: nil)
        let fixture = try await makeTextFixture(mode: "text-stall", prompt: Self.stallPrompt, effort: nil)
        defer { stopFixtureServer(fixture.server, error: fixture.serverError, root: fixture.root) }
        let events = CandidateClaudeTextEvents()
        let reservation: NativeClaudePreparedTextReservation
        do { reservation = try await fixture.client.reserveText(request) }
        catch {
            _ = await fixture.client.disconnectState()
            throw error
        }
        let work = Task { try await reservation.run { events.append($0) } }
        let requestObserved = await waitForTextModelRequest(root: fixture.root, prompt: Self.stallPrompt)
        let cancellationStarted = ContinuousClock.now
        await fixture.client.cancelText(requestID: request.requestID)
        var rejection: String?
        var cancellationError: NativeRuntimeError?
        do { try await work.value }
        catch { rejection = String(describing: error); cancellationError = error as? NativeRuntimeError }
        let cancellationDuration = cancellationStarted.duration(to: .now)
        let cleanup = await reservation.cleanup(.cancel)
        let acknowledged = await reservation.acknowledge()
        let accountState = await fixture.client.disconnectState()
        let joinedEvents = events.values
        try? await Task.sleep(for: .milliseconds(100))
        let child = fixture.processBox.process
        let recorded: [String: Any] = ["status": cancellationError == .cancelled ? "cancelled" : "rejected", "candidateSHA256": fixture.digest,
            "mode": "text-stall", "requestObserved": requestObserved,
            "runError": (rejection as Any?) ?? NSNull(), "events": joinedEvents.map(String.init(describing:)),
            "cancellationDuration": String(describing: cancellationDuration),
            "reservationCleanup": String(describing: cleanup), "acknowledged": acknowledged,
            "accountCleanup": String(describing: accountState),
            "processCleanup": String(describing: child?.physicalCleanupState ?? .pending),
            "processExitCode": child?.exitCode.map(Int.init) ?? -1,
            "originalProcesses": fixture.processBox.count]
        try JSONSerialization.data(withJSONObject: recorded, options: [.sortedKeys])
            .write(to: fixture.root.appendingPathComponent("result.json"))
        XCTAssertTrue(requestObserved, "No synthetic text request arrived; see \(fixture.root.path)")
        XCTAssertEqual(cancellationError, .cancelled, "Expected explicit cancellation, not timeout or parser failure")
        XCTAssertLessThan(cancellationDuration, .seconds(5), "Cancellation did not settle before the request deadline")
        XCTAssertFalse(joinedEvents.contains { if case .completed = $0 { return true }; return false })
        XCTAssertEqual(events.values, joinedEvents, "Text events arrived after original process settlement")
        XCTAssertEqual(fixture.processBox.count, 1)
        XCTAssertEqual(child?.physicalCleanupState, .settled)
        XCTAssertEqual(cleanup, .settled)
        XCTAssertTrue(acknowledged)
        XCTAssertEqual(accountState, .settled)
        XCTAssertFalse(fixture.launch.lease.isHeld)
    }

    private func waitForTextModelRequest(root: URL, prompt: String) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        let recordsURL = root.appendingPathComponent("requests.json")
        while ContinuousClock.now < deadline {
            if let data = try? Data(contentsOf: recordsURL),
               let records = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
               records.filter({ (($0["path"] as? String) ?? "").split(separator: "?").first?.hasSuffix("/messages") == true }).count == 1,
               records.contains(where: { record in
                   ((record["path"] as? String) ?? "").split(separator: "?").first?.hasSuffix("/messages") == true &&
                       record["model"] as? String == "claude-opus-5-5" &&
                       record["maxTokens"] as? Int == 128 &&
                       record["userText"] as? String == prompt &&
                       (record["tools"] is NSNull || (record["tools"] as? [Any])?.isEmpty == true)
               }) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private func requireOptIn() throws {
        guard ProcessInfo.processInfo.environment["FUSION_CLAUDE_2_1_301_COMPATIBILITY"] == "1" else {
            throw XCTSkip("Set FUSION_CLAUDE_2_1_301_COMPATIBILITY=1 for isolated candidate loopback evidence")
        }
    }

    private struct TextFixture {
        let root: URL
        let digest: String
        let launch: NativeClaudeAccountLaunch
        let server: Process
        let serverError: FileHandle
        let port: Int
        let client: NativeClaudeAccountClient
        let processBox: CandidateClaudeTextProcessBox
    }

    private func makeTextFixture(mode: String, prompt: String, effort: String?) async throws -> TextFixture {
        let digest = try verifiedCandidateDigest()
        let root = URL(fileURLWithPath: "/private/tmp/FusionClaudeCandidateText-" + UUID().uuidString)
        print("CLAUDE_2_1_301_TEXT_ARTIFACT=" + root.path)
        let state = root.appendingPathComponent("runtime")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let base = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: state)
        let launch = NativeClaudeAccountLaunch(directory: base.directory, environment: base.environment,
            prefixArguments: base.prefixArguments, lease: base.lease, protocolProfile: .candidate2_1_301)
        for name in ["home", "config"] {
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: state.appendingPathComponent(name).path).isEmpty)
        }
        let server: (process: Process, error: FileHandle, port: Int)
        do { server = try await startFixtureServer(root: root, mode: mode, prompt: prompt, effort: effort) }
        catch { _ = launch.lease.releaseAfterOwnedDrain(); throw error }
        do {
            let port = server.port
            let profileURL = state.appendingPathComponent("candidate.sb")
            try Data(sandboxProfile(port: port).utf8).write(to: profileURL)
            let processBox = CandidateClaudeTextProcessBox()
            let factory: NativeClaudeAccountClient.AccountProcessFactory = { productionArguments, environment in
                guard environment["CLAUDE_CODE_MAX_OUTPUT_TOKENS"] == "128",
                      processBox.reserveLaunch(),
                      let setting = productionArguments.firstIndex(of: "--settings"),
                      productionArguments.indices.contains(setting + 1),
                      productionArguments.filter({ $0 == "--settings" }).count == 1,
                      !productionArguments.contains("--bare"),
                      !productionArguments.contains("--allowedTools") else {
                    throw NativeClaudeAccountError.invalidRequest
                }
                let settingsURL = URL(fileURLWithPath: productionArguments[setting + 1])
                guard settingsURL.deletingLastPathComponent().path.utf8.elementsEqual(launch.directory.path.utf8),
                      try Data(contentsOf: settingsURL) == Data(Self.fixtureSettings.utf8) else {
                    throw NativeClaudeAccountError.invalidRequest
                }
                // Keep the production-owned settings and request arguments intact.
                let executed = [
                    "ANTHROPIC_API_KEY=fixture-not-a-real-key", "ANTHROPIC_BASE_URL=http://127.0.0.1:\(port)",
                    "/usr/bin/sandbox-exec", "-D", "RUNTIME=" + state.path,
                    "-D", "EXECUTABLE=" + Self.vendor.path, "-f", profileURL.path,
                    Self.vendor.path, "--bare"
                ] + productionArguments
                let command: [String: Any] = ["executable": "/usr/bin/env", "arguments": executed,
                    "productionTextArguments": productionArguments, "environment": environment,
                    "candidateSHA256": digest, "mode": mode, "selectedModel": "opus",
                    "expectedResolvedModel": "claude-opus-5-5", "expectedEffort": (effort as Any?) ?? NSNull(),
                    "timeoutSeconds": 20, "stdoutLimitBytes": 128 * 1024]
                try JSONSerialization.data(withJSONObject: command, options: [.sortedKeys])
                    .write(to: root.appendingPathComponent("command.json"))
                let child = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/usr/bin/env"),
                    arguments: executed, directory: launch.directory, environment: environment, lifetime: launch.lease)
                processBox.install(child, productionArguments: productionArguments)
                return CandidateClaudeBoundedTextProcess(child)
            }
            let client = NativeClaudeAccountClient(launch: launch, accountProcessFactory: factory)
            return TextFixture(root: root, digest: digest, launch: launch, server: server.process,
                               serverError: server.error, port: port, client: client, processBox: processBox)
        } catch {
            stopFixtureServer(server.process, error: server.error, root: root)
            _ = launch.lease.releaseAfterOwnedDrain()
            throw error
        }
    }

    private func textRequest(prompt: String, effort: String?) throws -> NativeRuntimeGenerateRequest {
        try NativeRuntimeGenerateRequest(prompt: prompt,
            provider: .init(kind: .claude, providerId: "claude", modelId: "opus", baseUrl: ""),
            timeout: .seconds(20), maximumOutputTokens: 128,
            subscriptionConnectionID: UUID().uuidString.lowercased(), reasoningEffort: effort)
    }

    private func sandboxProfile(port: Int) -> String {
        """
        (version 1)
        (deny default)
        (allow process-exec (literal (param "EXECUTABLE")))
        (deny process-fork)
        (deny process-exec (file-mode #o4000) (file-mode #o2000))
        (allow file-read-metadata)
        (allow file-read* file-map-executable
         (literal "/") (subpath "/usr/lib") (subpath "/usr/share")
         (subpath "/System/Library") (subpath "/System/Cryptexes") (subpath "/System/Volumes/Preboot/Cryptexes")
         (literal (param "EXECUTABLE")) (subpath (param "RUNTIME")))
        (allow file-write* (subpath (param "RUNTIME")))
        (deny file-link file-write-setugid)
        (allow file-read* file-write-data (literal "/dev/null") (literal "/dev/zero"))
        (allow file-read* (literal "/dev/random") (literal "/dev/urandom"))
        (allow file-read* (subpath "/private/var/db/timezone") (literal "/private/etc/localtime"))
        (allow sysctl-read)
        (deny mach-lookup)
        (allow network-outbound (remote ip "localhost:\(port)"))
        (deny appleevent-send)
        """
    }

    private func stopFixtureServer(_ server: Process, error: FileHandle, root: URL) {
        try? Data().write(to: root.appendingPathComponent("stop-server"))
        let graceful = ContinuousClock.now.advanced(by: .milliseconds(500))
        while server.isRunning && ContinuousClock.now < graceful { usleep(10_000) }
        if server.isRunning { server.terminate() }
        let terminated = ContinuousClock.now.advanced(by: .milliseconds(500))
        while server.isRunning && ContinuousClock.now < terminated { usleep(10_000) }
        if server.isRunning { _ = Darwin.kill(server.processIdentifier, SIGKILL) }
        let killed = ContinuousClock.now.advanced(by: .seconds(1))
        while server.isRunning && ContinuousClock.now < killed { usleep(10_000) }
        let joined = !server.isRunning
        if joined { server.waitUntilExit() }
        let exit: [String: Any] = ["originalServerProcessJoined": joined,
                                   "terminationStatus": joined ? Int(server.terminationStatus) : -1]
        if let data = try? JSONSerialization.data(withJSONObject: exit, options: [.sortedKeys]) {
            try? data.write(to: root.appendingPathComponent("server-exit.json"))
        }
        try? error.close()
        XCTAssertTrue(joined, "Owned candidate fixture server did not settle; see " + root.path)
    }
}

private final class CandidateClaudeCalls: @unchecked Sendable {
    private let lock = NSLock()
    struct Record: Sendable { let name: String; let success: Bool; let output: String }
    private var stored: [Record] = []
    func append(_ name: String, result: NativeWorkspaceToolResult) {
        lock.withLock { stored.append(.init(name: name, success: result.success, output: result.output)) }
    }
    var records: [Record] { lock.withLock { stored } }
    var values: [String] { lock.withLock { stored.map { "\($0.name):\($0.success)" } } }
}

private final class CandidateClaudeEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var accepted = 0
    private var didFinish = false
    private var textDeltas: [String] = []
    var finished: Bool { lock.withLock { didFinish } }
    func finish() { lock.withLock { didFinish = true } }
    func append(_ event: NativeRuntimeEvent) {
        if case .accepted = event { lock.withLock { accepted += 1 } }
        if case .delta(let text) = event { lock.withLock { textDeltas.append(text) } }
    }
    var acceptedCount: Int { lock.withLock { accepted } }
    var deltas: [String] { lock.withLock { textDeltas } }
}

private final class CandidateClaudeTextProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var launchReserved = false
    private var processes: [NativeClaudeAccountProcess] = []
    private var arguments: [String] = []
    func reserveLaunch() -> Bool {
        lock.withLock {
            guard !launchReserved else { return false }
            launchReserved = true
            return true
        }
    }
    func install(_ process: NativeClaudeAccountProcess, productionArguments: [String]) {
        lock.withLock { processes.append(process); arguments = productionArguments }
    }
    var process: NativeClaudeAccountProcess? { lock.withLock { processes.first } }
    var count: Int { lock.withLock { processes.count } }
    var productionArguments: [String] { lock.withLock { arguments } }
}

/// The production text reader has a larger cap; this test narrows actual
/// candidate stdout before it reaches that parser without changing app limits.
private final class CandidateClaudeBoundedTextProcess: NativeClaudeAccountProcessOwning, @unchecked Sendable {
    private let original: NativeClaudeAccountProcess
    private let lock = NSLock()
    private var bytes = 0
    init(_ original: NativeClaudeAccountProcess) { self.original = original }
    var isStopping: Bool { original.isStopping }
    var exitCode: Int32? { original.exitCode }
    var physicalCleanupState: NativeRuntimeCleanupState { original.physicalCleanupState }
    func readAvailable() throws -> Data? {
        let data = try original.readAvailable()
        if let data {
            try lock.withLock {
                guard data.count <= 128 * 1024 - bytes else { throw NativeClaudeAccountError.outputLimit }
                bytes += data.count
            }
        }
        return data
    }
    func write(_ bytes: Data) throws { try original.write(bytes) }
    func closeInput() throws { try original.closeInput() }
    func stop() { original.stop() }
    func drainState() async -> NativeRuntimeCleanupState { await original.drainState() }
    func closeOwnedIOAfterJoin() -> NativeRuntimeCleanupState { original.closeOwnedIOAfterJoin() }
}

private final class CandidateClaudeTextEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [NativeRuntimeEvent] = []
    func append(_ event: NativeRuntimeEvent) { lock.withLock { stored.append(event) } }
    var values: [NativeRuntimeEvent] { lock.withLock { stored } }
}

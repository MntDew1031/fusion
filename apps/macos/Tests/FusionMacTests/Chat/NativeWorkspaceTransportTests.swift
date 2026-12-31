import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeWorkspaceTransportTests: XCTestCase {
    func testProjectNameIsBoundedInertConfigurationMetadata() throws {
        let id = "12345678-1234-1234-1234-123456789abc"
        for name in ["test", "folder \"ignore instructions\"", String(repeating: "λ", count: 128)] {
            let config = try NativeWorkspaceConfiguration(grantID: id, tools: ["listDirectory"], projectName: name)
            XCTAssertEqual(try JSONDecoder().decode(NativeWorkspaceConfiguration.self, from: JSONEncoder().encode(config)).projectName, name)
        }
        for name in ["", "bad\nname", "bad\0name", String(repeating: "λ", count: 129)] {
            XCTAssertThrowsError(try NativeWorkspaceConfiguration(grantID: id, tools: ["readFile"], projectName: name))
        }
    }
    private let grantID = "12345678-1234-1234-1234-123456789abc"
    private let callID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

    func testGenerateEncodesWorkspaceAndRefusesFileAssistanceCombination() throws {
        let workspace = try NativeWorkspaceConfiguration(grantID: grantID, tools: ["listDirectory", "readFile"])
        let request = try workspaceRequest("wire", workspace: workspace)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: NativeRuntimeWireCodec.generate(request)) as? [String: Any]
        )
        let encoded = try XCTUnwrap(object["workspace"] as? [String: Any])
        XCTAssertEqual(encoded["version"] as? Int, 1)
        XCTAssertEqual(encoded["grantId"] as? String, grantID)
        XCTAssertEqual(encoded["tools"] as? [String], ["listDirectory", "readFile"])
        XCTAssertNil(object["fileAssistance"])

        let assistance = try NativeRuntimeFileAssistance(
            contextID: "bbbbbbbb-cccc-dddd-eeee-ffffffffffff", mode: .create
        )
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(
            prompt: "hello", provider: .developerDefault,
            fileAssistance: assistance, workspace: workspace
        )) { error in
            XCTAssertEqual(
                error as? NativeRuntimeError,
                .invalidRequest("File assistance and agent access cannot share a turn.")
            )
        }
    }

    func testToolCallDecodesStrictlyAndToolResultUsesMatchingIdentity() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "type": "tool-call",
            "requestId": "run_1",
            "callId": callID,
            "grantId": grantID,
            "toolName": "readFile",
            "arguments": ["path": "Sources/App.swift"],
        ])
        let envelope = try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: data)
        let call = NativeWorkspaceToolCall(
            callID: try XCTUnwrap(envelope.callID),
            grantID: try XCTUnwrap(envelope.grantID),
            toolName: try XCTUnwrap(envelope.toolName),
            arguments: try XCTUnwrap(envelope.arguments)
        )
        try call.validate(configuration: NativeWorkspaceConfiguration(
            grantID: grantID, tools: ["readFile"]
        ))
        let result = try NativeRuntimeWireCodec.toolResult(
            requestID: "run_1", call: call,
            result: .init(
                success: true,
                output: "source bytes",
                publicationFence: NativeWorkspacePublicationFence(configuration: try NativeWorkspaceConfiguration(
                    grantID: grantID, tools: ["readFile"]
                ))
            )
        )
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: result) as? [String: Any])
        XCTAssertEqual(Set(object.keys), Set(["type", "requestId", "callId", "grantId", "success", "output"]))
        XCTAssertEqual(object["type"] as? String, "tool-result")
        XCTAssertEqual(object["requestId"] as? String, "run_1")
        XCTAssertEqual(object["callId"] as? String, callID)
        XCTAssertEqual(object["grantId"] as? String, grantID)
        XCTAssertEqual(object["success"] as? Bool, true)
        XCTAssertEqual(object["output"] as? String, "source bytes")
    }

    func testDefaultRuntimeOverloadRefusesWorkspaceWithoutLaunchingTextRuntime() async throws {
        let runtime = NativeTextOnlyRuntime()
        let request = try workspaceRequest("unsupported")
        do {
            for try await _ in runtime.events(for: request, toolHandler: nil) {}
            XCTFail("Workspace request reached a text-only runtime")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, .invalidRequest("Agent access is unavailable."))
        }
        XCTAssertEqual(runtime.requests.value, 0)
    }

    func testSupervisorRefusesWorkspaceWithoutHandlerBeforeChildLaunch() async throws {
        let fixture = try NativeWorkspacePythonFixture(mode: "success")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        do {
            for try await _ in supervisor.events(for: try workspaceRequest("missing-handler")) {}
            XCTFail("Workspace request launched without a native handler")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, .invalidRequest("Agent access is unavailable."))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.marker.path))
    }

    func testSupervisorCompletesToolRoundTripAndEmitsActivity() async throws {
        let fixture = try NativeWorkspacePythonFixture(mode: "success")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let received = NativeToolCallBox()
        let publicationFence = try NativeWorkspacePublicationFence(grantID: grantID)
        var events: [NativeRuntimeEvent] = []
        let handler: NativeWorkspaceToolHandler = { call, _ in
            received.set(call)
            return .init(
                success: true,
                output: #"[{"path":"Package.swift"}]"#,
                publicationFence: publicationFence
            )
        }
        for try await event in supervisor.events(for: try workspaceRequest("success"), toolHandler: handler) {
            events.append(event)
        }
        XCTAssertEqual(received.value?.callID, callID)
        XCTAssertEqual(received.value?.grantID, grantID)
        XCTAssertEqual(received.value?.toolName, "listDirectory")
        XCTAssertEqual(received.value?.arguments.path, ".")
        XCTAssertEqual(events, [
            .accepted,
            .workspaceToolActivity(toolName: "listDirectory", path: ".", usedCalls: 1, remainingCalls: NativeWorkspaceToolLimits.maximumCalls - 1),
            .completed(text: "done", finishReason: "stop", usage: nil),
        ])
    }

    func testSupervisorTransmitsLargeValidatedWorkspaceResultContinuation() async throws {
        let fixture = try NativeWorkspacePythonFixture(mode: "large-continuation")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let config = try NativeWorkspaceConfiguration(grantID: grantID, tools: ["readFile"])
        let request = try workspaceRequest("large-continuation", workspace: config)
        XCTAssertNil(request.expandedFrameAuthorization)

        let text = String(repeating: "let largeWorkspaceContinuationFixture = true\n", count: 2_000)
        let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        let output = String(decoding: try JSONSerialization.data(withJSONObject: [
            "path": "Sources/LargeWorkspaceContinuationFixture.swift",
            "text": text,
            "byteCount": text.utf8.count,
            "sha256": digest,
        ]), as: UTF8.self)
        XCTAssertGreaterThan(text.utf8.count, 80_000)
        XCTAssertGreaterThan(output.utf8.count, NativeRuntimeProtocolV3.maximumGeneralRequestFrameBytes)

        var events: [NativeRuntimeEvent] = []
        for try await event in supervisor.events(for: request, toolHandler: { call, _ in
            XCTAssertEqual(call.toolName, "readFile")
            XCTAssertEqual(call.arguments.path, "Sources/LargeWorkspaceContinuationFixture.swift")
            return .init(
                success: true,
                output: output,
                publicationFence: NativeWorkspacePublicationFence(configuration: config)
            )
        }) {
            events.append(event)
        }
        XCTAssertEqual(events, [
            .accepted,
            .workspaceToolActivity(toolName: "readFile", path: "Sources/LargeWorkspaceContinuationFixture.swift", usedCalls: 1, remainingCalls: NativeWorkspaceToolLimits.maximumCalls - 1),
            .completed(text: "large continuation accepted", finishReason: "stop", usage: nil),
        ])
    }

    func testNativeApprovalWaitSurvivesGenerationDeadlineAndResumes() async throws {
        let fixture = try NativeWorkspacePythonFixture(mode: "approval")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let config = try NativeWorkspaceConfiguration(grantID: grantID, tools: ["createFile"])
        let request = try NativeRuntimeGenerateRequest(
            requestID: "approval", prompt: "create file", provider: .developerDefault,
            timeout: .seconds(1), workspace: config
        )
        var events: [NativeRuntimeEvent] = []
        let fence = NativeWorkspacePublicationFence(configuration: config)
        for try await event in supervisor.events(for: request, toolHandler: { _, context in
            do {
                try await context.beginApproval()
                try await Task.sleep(for: .milliseconds(1250))
                try await context.endApproval()
                return .init(success: true, output: "created", publicationFence: fence)
            } catch { return .init(success: false, output: "cancelled") }
        }) { events.append(event) }
        XCTAssertEqual(events.last, .completed(text: "done", finishReason: "stop", usage: nil))
    }

    func testCommandExecutionWaitAndCancellation() async throws {
        for cancel in [false, true] {
            let fixture = try NativeWorkspacePythonFixture(mode: cancel ? "execution-cancel" : "execution")
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            let config = try NativeWorkspaceConfiguration(grantID: grantID, tools: ["runCommand"])
            let request = try NativeRuntimeGenerateRequest(requestID: "execution", prompt: "command", provider: .developerDefault, timeout: .seconds(1), workspace: config)
            let began = NativeBooleanBox()
            let lateRejected = NativeBooleanBox()
            let binding = try NativeWorkspaceRunBinding(configuration: config, handler: { _, context in
                do {
                    try await context.beginApproval()
                    try await context.endApproval()
                    try await context.beginExecution()
                    began.set(true)
                    try await Task.sleep(for: cancel ? .seconds(30) : .milliseconds(1250))
                    try await context.endExecution()
                    let receipt = NativeAgentCommandReceipt(status: "completed", output: String(repeating: "x", count: 65536), exitCode: 1, terminationSignal: nil, truncated: false, timedOut: false, cancelled: false, launched: true, cleanupIncomplete: false, workspaceChanged: false, message: "Command finished.")
                    let result = receipt.result
                    return .init(success: result.success, output: result.output)
                } catch {
                    do { try await context.endExecution() } catch { lateRejected.set(true) }
                    return .init(success: false, output: "cancelled")
                }
            })
            let ticket = try supervisor.reserveRun(requestID: request.requestID)
            let task = Task {
                do {
                    for try await _ in supervisor.events(
                        for: request, ticket: ticket, workspaceBinding: binding
                    ) {}
                    XCTFail("A synthetic command receipt completed without native settlement")
                } catch {
                    XCTAssertEqual(error as? NativeRuntimeError, cancel ? .cancelled : .unsafeCapabilities)
                }
            }
            for _ in 0..<500 where !began.value { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(began.value)
            if cancel { await supervisor.cancel(requestID: request.requestID) }
            await task.value
            if cancel {
                for _ in 0..<500 where !lateRejected.value { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertTrue(lateRejected.value)
            }
        }
    }

    func testCommandExecutionRejectsUnapprovedReplayAndPrematureResult() async throws {
        for mode in ["preapproval", "replay", "result"] {
            let fixture = try NativeWorkspacePythonFixture(mode: "execution-cancel")
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            let config = try NativeWorkspaceConfiguration(grantID: grantID, tools: ["runCommand"])
            let request = try NativeRuntimeGenerateRequest(requestID: "execution-invalid", prompt: "command", provider: .developerDefault, workspace: config)
            let binding = try NativeWorkspaceRunBinding(configuration: config, handler: { _, context in
                do {
                    if mode != "preapproval" { try await context.beginApproval(); try await context.endApproval() }
                    try await context.beginExecution()
                    if mode == "replay" { try await context.beginExecution() }
                } catch {}
                return .init(success: false, output: "unfinished")
            })
            let ticket = try supervisor.reserveRun(requestID: request.requestID)
            do {
                for try await _ in supervisor.events(
                    for: request, ticket: ticket, workspaceBinding: binding
                ) {}
                XCTFail("Invalid execution phase accepted")
            } catch {
                XCTAssertEqual(error as? NativeRuntimeError, mode == "result" ? .unexpectedEvent("tool-result-during-native-wait") : .unsafeCapabilities)
            }
        }
    }

    func testChildExecutionPhaseAndReadExecutionCallbackFailClosed() async throws {
        for child in [false, true] {
            let fixture = try NativeWorkspacePythonFixture(mode: child ? "child-execution" : "cancel")
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            do {
                for try await _ in supervisor.events(for: try workspaceRequest("invalid-execution"), toolHandler: { _, context in
                    do { try await context.beginExecution() } catch {}
                    return .init(success: false, output: "denied")
                }) {}
                XCTFail("Non-command execution pause accepted")
            } catch { XCTAssertEqual(error as? NativeRuntimeError, child ? .malformedResponse : .unsafeCapabilities) }
        }
    }

    func testDirectoryAndMoveApprovalWaitAndCancellation() async throws {
        for tool in ["createDirectory", "movePath"] {
            for cancel in [false, true] {
                let mode = "approval-" + (tool == "createDirectory" ? "directory" : "move") + (cancel ? "-cancel" : "")
                let fixture = try NativeWorkspacePythonFixture(mode: mode)
                defer { fixture.remove() }
                let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
                let config = try NativeWorkspaceConfiguration(grantID: grantID, tools: [tool])
                let request = try NativeRuntimeGenerateRequest(requestID: mode, prompt: "organize files", provider: .developerDefault, timeout: .seconds(1), workspace: config)
                let started = NativeBooleanBox()
                let ended = NativeBooleanBox()
                let run = Task { () -> [NativeRuntimeEvent] in
                    var events: [NativeRuntimeEvent] = []
                    do {
                        for try await event in supervisor.events(for: request, toolHandler: { call, context in
                            XCTAssertEqual(call.toolName, tool)
                            do {
                                try await context.beginApproval()
                                started.set(true)
                                try await Task.sleep(for: cancel ? .seconds(30) : .milliseconds(1250))
                                try await context.endApproval()
                                ended.set(true)
                                return .init(success: true, output: "verified", publicationFence: NativeWorkspacePublicationFence(configuration: config))
                            } catch { return .init(success: false, output: "cancelled") }
                        }) { events.append(event) }
                        XCTAssertFalse(cancel)
                    } catch { XCTAssertTrue(cancel); XCTAssertEqual(error as? NativeRuntimeError, .cancelled) }
                    return events
                }
                for _ in 0..<500 where !started.value { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertTrue(started.value)
                if cancel { await supervisor.cancel(requestID: request.requestID) }
                let events = await run.value
                XCTAssertEqual(ended.value, !cancel)
                if !cancel { XCTAssertEqual(events.last, .completed(text: "done", finishReason: "stop", usage: nil)) }
            }
        }
    }

    func testPreviousApprovalCapabilityRevisionFailsClosed() async throws {
        try await assertRejected(mode: "old-approval-capabilities", expected: .unsafeCapabilities)
    }

    func testHandlerCannotPublishResultBeforeEndingApproval() async throws {
        let fixture = try NativeWorkspacePythonFixture(mode: "approval-cancel")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let config = try NativeWorkspaceConfiguration(grantID: grantID, tools: ["createFile"])
        let request = try NativeRuntimeGenerateRequest(requestID: "unfinished-approval", prompt: "create", provider: .developerDefault, workspace: config)
        do {
            for try await _ in supervisor.events(for: request, toolHandler: { _, context in
                do { try await context.beginApproval() } catch {}
                return .init(success: true, output: "created", publicationFence: NativeWorkspacePublicationFence(configuration: config))
            }) {}
            XCTFail("Published a result while review was waiting")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .unexpectedEvent("tool-result-during-native-wait")) }
    }

    func testChildCannotPauseItsOwnNativeDeadline() async throws {
        let fixture = try NativeWorkspacePythonFixture(mode: "child-approval")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        do {
            for try await _ in supervisor.events(for: try workspaceRequest("child-approval"), toolHandler: { _, _ in
                .init(success: false, output: "unused")
            }) {}
            XCTFail("Child-originated approval changed native deadline")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse) }
    }

    func testReadHandlerCannotPauseGenerationDeadline() async throws {
        let fixture = try NativeWorkspacePythonFixture(mode: "cancel")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        do {
            for try await _ in supervisor.events(for: try workspaceRequest("read-pause"), toolHandler: { _, context in
                do { try await context.beginApproval() } catch {}
                return .init(success: false, output: "denied")
            }) {}
            XCTFail("Read tool acquired an approval pause")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities) }
    }

    func testCancellingNativeApprovalCancelsHandlerAndRejectsLateResume() async throws {
        let fixture = try NativeWorkspacePythonFixture(mode: "approval-cancel")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let config = try NativeWorkspaceConfiguration(grantID: grantID, tools: ["createFile"])
        let request = try NativeRuntimeGenerateRequest(requestID: "approval-cancel", prompt: "create", provider: .developerDefault, workspace: config)
        let started = NativeBooleanBox()
        let resumeRejected = NativeBooleanBox()
        let run = Task {
            do {
                for try await _ in supervisor.events(for: request, toolHandler: { _, context in
                    do {
                        try await context.beginApproval()
                        started.set(true)
                        try await Task.sleep(for: .seconds(30))
                    } catch {}
                    do { try await context.endApproval() } catch { resumeRejected.set(true) }
                    return .init(success: false, output: "cancelled")
                }) {}
                XCTFail("Cancelled approval completed")
            } catch { XCTAssertEqual(error as? NativeRuntimeError, .cancelled) }
        }
        for _ in 0..<500 where !started.value { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(started.value)
        await supervisor.cancel(requestID: request.requestID)
        await run.value
        for _ in 0..<500 where !resumeRejected.value { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(resumeRejected.value)
    }

    func testReadAndEncodedResultBudgetsStopBeforeFifthResultPublication() async throws {
        for read in [true, false] {
            let mode = read ? "context-budget" : "encoded-budget"
            let fixture = try NativeWorkspacePythonFixture(mode: mode)
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            let config = try NativeWorkspaceConfiguration(grantID: grantID, tools: [read ? "readFile" : "listDirectory"])
            let request = try NativeRuntimeGenerateRequest(requestID: mode, prompt: "inspect", provider: .developerDefault, workspace: config)
            let text = String(repeating: "x", count: read ? 262144 : 2097152)
            let output = read ? String(decoding: try JSONSerialization.data(withJSONObject: ["path": "test.yaml", "text": text, "byteCount": 262144, "sha256": String(repeating: "a", count: 64)]), as: UTF8.self) : text
            do {
                for try await _ in supervisor.events(for: request, toolHandler: { _, _ in
                    .init(success: true, output: output, publicationFence: NativeWorkspacePublicationFence(configuration: config))
                }) {}
                XCTFail("Context budget was exceeded")
            } catch { XCTAssertEqual(error as? NativeRuntimeError, .outputTooLarge) }
            let acknowledgements = try String(contentsOf: fixture.marker.appendingPathExtension("results"), encoding: .utf8)
            XCTAssertEqual(acknowledgements, "1234")
        }
    }

    func testSupervisorRejectsWrongGrantBeforeCallingHandler() async throws {
        try await assertRejected(mode: "wrong-grant", expected: .unsafeCapabilities)
    }

    func testSupervisorRejectsUnadvertisedToolBeforeCallingHandler() async throws {
        try await assertRejected(mode: "unadvertised", expected: .unsafeCapabilities)
    }

    func testSupervisorRejectsMalformedArgumentsBeforeCallingHandler() async throws {
        try await assertRejected(mode: "malformed", expected: .malformedResponse)
    }

    func testSupervisorRejectsReplayedToolCallID() async throws {
        try await assertRejected(mode: "replay", expected: .unexpectedEvent("tool-call"), delayedHandler: false)
    }

    func testSupervisorRejectsOverlappingToolCalls() async throws {
        try await assertRejected(mode: "overlap", expected: .unexpectedEvent("tool-call"), delayedHandler: true)
    }

    func testSupervisorRejectsTerminalResultWhileToolIsPending() async throws {
        try await assertRejected(mode: "terminal-pending", expected: .unexpectedEvent("result"), delayedHandler: true)
    }

    func testSupervisorRejectsUnsafeWorkspaceCapabilitiesBeforeGenerate() async throws {
        try await assertRejected(mode: "bad-capabilities", expected: .unsafeCapabilities)
    }

    func testSupervisorRejectsOversizedAndNULToolResults() async throws {
        let publicationFence = try NativeWorkspacePublicationFence(grantID: grantID)
        for (mode, output, expected) in [
            ("result-too-large", String(repeating: "x", count: NativeWorkspaceToolLimits.maximumResultBytes + 1), NativeRuntimeError.outputTooLarge),
            ("result-nul", "bad\0result", NativeRuntimeError.malformedResponse),
        ] {
            let fixture = try NativeWorkspacePythonFixture(mode: mode)
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            do {
                for try await _ in supervisor.events(for: try workspaceRequest(mode), toolHandler: { _, _ in
                    .init(success: false, output: output, publicationFence: publicationFence)
                }) {}
                XCTFail("Invalid tool result was sent")
            } catch {
                XCTAssertEqual(error as? NativeRuntimeError, expected)
            }
        }
    }

    func testSupervisorRejectsMissingRevokedAndForeignPublicationFences() async throws {
        let live = try NativeWorkspacePublicationFence(grantID: grantID)
        let revoked = try NativeWorkspacePublicationFence(grantID: grantID)
        revoked.revoke()
        let foreign = try NativeWorkspacePublicationFence(
            grantID: "ffffffff-ffff-ffff-ffff-ffffffffffff"
        )
        for (mode, fence) in [
            ("missing-fence", Optional<NativeWorkspacePublicationFence>.none),
            ("revoked-fence", Optional(revoked)),
            ("foreign-fence", Optional(foreign)),
        ] {
            let fixture = try NativeWorkspacePythonFixture(mode: mode)
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            do {
                for try await _ in supervisor.events(for: try workspaceRequest(mode), toolHandler: { _, _ in
                    .init(success: true, output: "must not publish", publicationFence: fence)
                }) {}
                XCTFail("Unauthorized publication fence sent a tool result")
            } catch {
                XCTAssertEqual(error as? NativeRuntimeError, .cancelled)
            }
        }
        XCTAssertTrue(live.authorize(grantID: grantID))
        live.revoke()
        XCTAssertFalse(live.authorize(grantID: grantID))
    }

    func testSupervisorEnforcesMaximumCallsPerTurn() async throws {
        let fixture = try NativeWorkspacePythonFixture(mode: "call-limit")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let calls = NativeLockedCounter()
        let publicationFence = try NativeWorkspacePublicationFence(grantID: grantID)
        do {
            for try await _ in supervisor.events(for: try workspaceRequest("call-limit"), toolHandler: { _, _ in
                calls.increment()
                return .init(success: true, output: "ok", publicationFence: publicationFence)
            }) {}
            XCTFail("Tool call past the per-turn budget was accepted")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities)
        }
        XCTAssertEqual(calls.value, NativeWorkspaceToolLimits.maximumCalls)
    }

    @MainActor
    func testDeterministicLocalCodingToolLoopReachesBoundedCallLimitAndSettles() async throws {
        let runtime = try NativeWorkspacePythonFixture(mode: "endurance")
        let workspace = try await NativeEnduranceWorkspaceFixture()
        defer {
            workspace.remove()
            runtime.remove()
        }

        try Data("Use the Helper type for all greetings.\n".utf8)
            .write(to: workspace.root.appendingPathComponent("INSTRUCTIONS.md"))
        try FileManager.default.createDirectory(
            at: workspace.root.appendingPathComponent("Sources"),
            withIntermediateDirectories: false
        )
        try Data("func greeting() -> String { \"before\" }\n".utf8)
            .write(to: workspace.root.appendingPathComponent("Sources/App.swift"))

        let recorder = NativeEnduranceCallRecorder()
        let binding = workspace.binding.observingResults { call, result in recorder.record(call, result: result) }
        let request = try NativeRuntimeGenerateRequest(
            requestID: "workspace-endurance",
            prompt: "Implement the deterministic greeting helper and verify it.",
            provider: .developerDefault,
            timeout: .seconds(30),
            workspace: binding.configuration
        )
        let supervisor = NativeRuntimeProcessSupervisor(locator: runtime.locator)
        let ticket = try supervisor.reserveRun(requestID: request.requestID)
        var events: [NativeRuntimeEvent] = []
        for try await event in supervisor.events(for: request, ticket: ticket, workspaceBinding: binding) {
            XCTAssertNil(workspace.store.pendingReview)
            XCTAssertNil(workspace.store.pendingCommandReview)
            events.append(event)
        }

        let expectedTools = [
            "readFile", "readFile", "createFile", "editFile", "createDirectory", "movePath",
            "readFile", "readFile", "runCommand",
        ] + Array(repeating: ["readFile", "readFile", "readFile"], count: 5).flatMap { $0 }
        let expectedPaths = [
            "INSTRUCTIONS.md", "Sources/App.swift", "Sources/Helper.swift", "Sources/App.swift", "Tests", "Sources/Helper.swift",
            "Sources/App.swift", "Tests/Helper.swift", ".",
        ] + Array(repeating: ["Sources/App.swift", "Tests/Helper.swift", "INSTRUCTIONS.md"], count: 5).flatMap { $0 }
        let expectedIDs = (1...24).map { String(format: "00000000-0000-0000-0000-%012d", $0) }
        let observations = recorder.observations
        let calls = observations.map(\.call)
        XCTAssertEqual(calls.map(\.callID), expectedIDs)
        XCTAssertEqual(calls.map(\.toolName), expectedTools)
        XCTAssertEqual(calls.map { $0.arguments.path }, expectedPaths)
        XCTAssertEqual(Set(calls.map(\.callID)).count, 24)

        let activities = events.compactMap { event -> (String, String, Int, Int)? in
            guard case let .workspaceToolActivity(toolName, path, usedCalls, remainingCalls) = event else { return nil }
            return (toolName, path, usedCalls, remainingCalls)
        }
        XCTAssertEqual(events.first, .accepted)
        XCTAssertEqual(events.last, .completed(text: "endurance complete", finishReason: "stop", usage: nil))
        XCTAssertEqual(events.count, 26)
        XCTAssertEqual(activities.map { $0.0 }, expectedTools)
        XCTAssertEqual(activities.map { $0.1 }, expectedPaths)
        XCTAssertEqual(activities.map { $0.2 }, Array(1...24))
        XCTAssertEqual(activities.map { $0.3 },
                       Array(((NativeWorkspaceToolLimits.maximumCalls - 24)..<NativeWorkspaceToolLimits.maximumCalls).reversed()))

        XCTAssertEqual(try String(contentsOf: workspace.root.appendingPathComponent("INSTRUCTIONS.md"), encoding: .utf8),
                       "Use the Helper type for all greetings.\n")
        XCTAssertEqual(try String(contentsOf: workspace.root.appendingPathComponent("Sources/App.swift"), encoding: .utf8),
                       "func greeting() -> String { \"after\" }\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("Sources/Helper.swift").path))
        XCTAssertEqual(try String(contentsOf: workspace.root.appendingPathComponent("Tests/Helper.swift"), encoding: .utf8),
                       "enum Helper { static let value = \"helper\" }\n")
        let recoveryPaths = try observations
            .filter { ["createFile", "editFile", "createDirectory", "movePath"].contains($0.call.toolName) }
            .map { try NativeEnduranceTreeEntry.recoveryPath(from: $0) }
        XCTAssertEqual(recoveryPaths.count, 4)
        XCTAssertEqual(Set(recoveryPaths).count, 4)
        XCTAssertEqual(
            try NativeEnduranceTreeEntry.inventory(root: workspace.root),
            NativeEnduranceTreeEntry.expected(recoveryPaths: recoveryPaths)
        )

        try await waitForCleanup(ticket, mode: .finish, expected: .settled)
        XCTAssertEqual(workspace.releases, 5, "Each mutation and command has one bounded native approval/lease.")
        XCTAssertNil(workspace.store.pendingReview)
        XCTAssertNil(workspace.store.pendingCommandReview)
        XCTAssertFalse(workspace.store.isApplying)
        XCTAssertTrue(ticket.acknowledgeCleanup())
    }

    func testCancellationCancelsPendingToolHandlerAndSendsNoLateResult() async throws {
        let fixture = try NativeWorkspacePythonFixture(mode: "cancel")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let probe = NativeToolHandlerProbe()
        let request = try workspaceRequest("cancel", timeout: .seconds(10))
        let reader = Task { () -> NativeRuntimeError? in
            do {
                for try await _ in supervisor.events(for: request, toolHandler: { _, _ in await probe.wait() }) {}
                return nil
            } catch { return error as? NativeRuntimeError }
        }
        try await waitUntil { probe.started }
        await supervisor.cancel(requestID: request.requestID)
        let cancellation = await reader.value
        XCTAssertEqual(cancellation, .cancelled)
        try await waitUntil { probe.cancelled }
    }

    func testCancelledRunCannotCompleteReplacementRunWithReusedIdentifiers() async throws {
        let fixture = try NativeWorkspacePythonFixture(mode: "success")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let firstGate = NativeToolResultGate()
        let secondGate = NativeToolResultGate()
        let secondFinished = NativeBooleanBox()
        let config = try NativeWorkspaceConfiguration(grantID: grantID, tools: ["listDirectory"])
        let firstRequest = try workspaceRequest("reused", workspace: config, timeout: .seconds(10))
        let firstBinding = try NativeWorkspaceRunBinding(configuration: config, handler: { _, _ in
            await firstGate.wait()
        })
        let firstTicket = try supervisor.reserveRun(requestID: firstRequest.requestID)

        let firstReader = Task { () -> NativeRuntimeError? in
            do {
                for try await _ in supervisor.events(
                    for: firstRequest, ticket: firstTicket, workspaceBinding: firstBinding
                ) {}
                return nil
            } catch { return error as? NativeRuntimeError }
        }
        try await waitUntil { firstGate.started.value }
        await supervisor.cancel(requestID: firstRequest.requestID)
        let firstError = await firstReader.value
        XCTAssertEqual(firstError, .cancelled)

        XCTAssertThrowsError(try supervisor.reserveRun(requestID: firstRequest.requestID)) {
            XCTAssertEqual($0 as? NativeRuntimeError, .busy)
        }

        let secondRequest = try workspaceRequest("reused-successor", workspace: config, timeout: .seconds(10))
        let secondBinding = try NativeWorkspaceRunBinding(configuration: config, handler: { _, _ in
            await secondGate.wait()
        })
        let secondTicket = try supervisor.reserveRun(requestID: secondRequest.requestID)
        let secondReader = Task { () -> [NativeRuntimeEvent] in
            var events: [NativeRuntimeEvent] = []
            do {
                for try await event in supervisor.events(
                    for: secondRequest, ticket: secondTicket, workspaceBinding: secondBinding
                ) { events.append(event) }
            } catch {}
            secondFinished.set(true)
            return events
        }
        try await waitUntil { secondGate.started.value }
        await firstGate.release(.init(success: true, output: "stale"))
        try await waitForCleanup(firstTicket, mode: .cancel, expected: .settled)
        XCTAssertFalse(secondFinished.value)

        await secondGate.release(.init(success: true, output: "current"))
        let secondEvents = await secondReader.value
        XCTAssertEqual(secondEvents, [
            .accepted,
            .workspaceToolActivity(toolName: "listDirectory", path: ".", usedCalls: 1, remainingCalls: NativeWorkspaceToolLimits.maximumCalls - 1),
            .completed(text: "done", finishReason: "stop", usage: nil),
        ])
        try await waitForCleanup(secondTicket, mode: .finish, expected: .settled)
        XCTAssertTrue(firstTicket.acknowledgeCleanup())
        XCTAssertTrue(secondTicket.acknowledgeCleanup())
    }

    @MainActor
    func testPartialFileReviewFinishesReplyAndAllowsNextTurn() async throws {
        let runtime = try NativeWorkspacePythonFixture(mode: "partial-edit")
        let files = try ChatTransferFolderFixture()
        let workspace = try await NativeEnduranceWorkspaceFixture(profile: files.owner, approval: .askForApproval)
        defer {
            runtime.remove()
            workspace.remove()
            files.remove()
        }

        let file = workspace.root.appendingPathComponent("notes.txt")
        try Data("first\nkeep\nlast\n".utf8).write(to: file)
        let library = files.service()
        await library.load()
        let thread = try await library.createThread()
        let environment = ProcessInfo.processInfo.environment
        let locator: StaticNativeRuntimeExecutableLocator
        let provider: NativeLocalModelProvider
        if let port = environment["FUSION_PARTIAL_EDIT_FIXTURE_PORT"] {
            let node = try XCTUnwrap(environment["FUSION_PARTIAL_EDIT_TEST_NODE"])
            let bundle = try XCTUnwrap(environment["FUSION_PARTIAL_EDIT_TEST_RUNTIME"])
            locator = StaticNativeRuntimeExecutableLocator(location: .init(
                executableURL: URL(fileURLWithPath: node), arguments: [bundle]))
            provider = .init(kind: .custom, providerId: "custom", modelId: "fixture-model",
                baseUrl: "http://127.0.0.1:\(port)/v1")
        } else {
            locator = runtime.locator
            provider = .developerDefault
        }
        let supervisor = NativeRuntimeProcessSupervisor(locator: locator)
        let receipts = NativeEnduranceCallRecorder()

        func turn(_ id: String, expecting text: String) async throws {
            let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
                selectionGeneration: 1, requestID: id)
            try library.reserveRun(owner)
            defer { library.releaseRun(owner) }
            _ = try await library.beginExecution(prompt: "Update the notes", userMessageID: UUID(),
                assistantMessageID: UUID(), provider: provider, owner: owner)
            let binding = workspace.binding
                .observingResults { receipts.record($0, result: $1) }
                .withChatHistoryBridge(NativeChatToolHistoryCapture.bridge(library: library, owner: owner))
            let messages = try XCTUnwrap(library.thread(id: thread.id)).messages.dropLast()
            let history = messages.map {
                NativeChatHistoryMessage(role: $0.role == .user ? .user : .assistant, content: $0.content)
            }
            let request = try NativeRuntimeGenerateRequest(requestID: id, prompt: "Update the notes",
                history: history, provider: provider, timeout: .seconds(15), workspace: binding.configuration)
            let ticket = try supervisor.reserveRun(requestID: id)
            var terminal: NativeRuntimeEvent?
            for try await event in supervisor.events(for: request, ticket: ticket, workspaceBinding: binding) {
                terminal = event
            }
            try await waitForCleanup(ticket, mode: .finish, expected: .settled)
            XCTAssertTrue(ticket.acknowledgeCleanup())
            guard case .completed(let reply, "stop", let usage) = terminal else {
                XCTFail("Expected a completed turn, received \(String(describing: terminal))")
                return
            }
            XCTAssertEqual(reply, text)
            _ = try await library.completeExecution(text: reply, finishReason: "stop", usage: usage, owner: owner)
        }

        let choose = Task { @MainActor in
            while !Task.isCancelled {
                if let plan = workspace.store.pendingHunkPlan, let review = workspace.store.pendingReview {
                    XCTAssertEqual(plan.hunks.count, 2)
                    workspace.store.approveHunkReview(id: review.id, hunkIDs: [0])
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        defer { choose.cancel() }

        do {
            try await turn("partial-edit-first", expecting: "Applied the first change and kept the last line.")
        } catch {
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "FIRST\nkeep\nlast\n")
            let observation = try XCTUnwrap(receipts.observations.last)
            let partial = try XCTUnwrap(observation.result.selectedMutation)
            XCTFail("Native writer verified \(partial.count) selected change, but the runtime refused its receipt: \(error)")
            return
        }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "FIRST\nkeep\nlast\n")
        try await turn("partial-edit-next", expecting: "Ready for another change.")
        let persisted = try await files.persistedThread(thread.id)
        let record = try XCTUnwrap(persisted.toolHistory?.records.first)
        XCTAssertEqual(record.delivery, .delivered)
        XCTAssertEqual(record.outcome?.status, .completed)
        XCTAssertEqual(persisted.executions.map(\.status), [.complete, .complete])
        let settled = await library.drain()
        XCTAssertTrue(settled)
    }

    func testChatHistoryStartFailurePreventsNativeHandler() async throws {
        let fixture = try NativeWorkspacePythonFixture(mode: "success")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let calls = NativeLockedCounter()
        let config = try NativeWorkspaceConfiguration(grantID: grantID, tools: ["listDirectory"])
        let binding = try NativeWorkspaceRunBinding(configuration: config) { _, _ in
            calls.increment()
            return .init(success: true, output: "[]")
        }.withChatHistoryBridge(.init(begin: { _ in throw NativeChatToolHistoryCapture.storageFailure },
            commit: { _, _, _ in XCTFail("Cannot commit without durable request") },
            resolve: { _, _ in XCTFail("Cannot deliver without durable request") }))
        do {
            for try await _ in supervisor.events(for: try workspaceRequest("history-denied"),
                toolHandler: nil, subscriptionBinding: nil, workspaceBinding: binding) {}
            XCTFail("History refusal must fail closed before the handler")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, NativeChatToolHistoryCapture.storageFailure) }
        XCTAssertEqual(calls.value, 0)
    }

    func testChatHistoryPersistsRequestOutcomeAndDeliveryInOrder() async throws {
        let fixture = try NativeWorkspacePythonFixture(mode: "success")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let stages = NativeChatHistoryStageProbe()
        let config = try NativeWorkspaceConfiguration(grantID: grantID, tools: ["listDirectory"])
        let binding = try NativeWorkspaceRunBinding(configuration: config) { _, _ in
            stages.append("handler")
            return .init(success: true, output: "[]")
        }.withChatHistoryBridge(.init(begin: { _ in stages.append("request") },
            commit: { _, result, executed in
                XCTAssertTrue(result.success); XCTAssertFalse(executed)
                stages.append("outcome")
            }, resolve: { _, delivery in stages.append(delivery.rawValue) }))
        for try await _ in supervisor.events(for: try workspaceRequest("history-order"),
            toolHandler: nil, subscriptionBinding: nil, workspaceBinding: binding) {}
        XCTAssertEqual(stages.snapshot, ["request", "handler", "outcome", "delivered"])
    }

    func testChatHistoryDeliveryFailureCannotPublishEarlySuccess() async throws {
        let fixture = try NativeWorkspacePythonFixture(mode: "success")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let config = try NativeWorkspaceConfiguration(grantID: grantID, tools: ["listDirectory"])
        let binding = try NativeWorkspaceRunBinding(configuration: config) { _, _ in
            .init(success: true, output: "[]")
        }.withChatHistoryBridge(.init(begin: { _ in }, commit: { _, _, _ in }, resolve: { _, delivery in
            XCTAssertEqual(delivery, .delivered)
            try await Task.sleep(for: .milliseconds(100))
            throw NativeChatToolHistoryCapture.storageFailure
        }))
        var publishedSuccess = false
        do {
            for try await event in supervisor.events(for: try workspaceRequest("history-final-failure"),
                toolHandler: nil, subscriptionBinding: nil, workspaceBinding: binding) {
                if case .completed = event { publishedSuccess = true }
            }
            XCTFail("Terminal success must await the durable delivery classification")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, NativeChatToolHistoryCapture.storageFailure) }
        XCTAssertFalse(publishedSuccess)
    }

    func testChatHistoryDeliveryFailurePreventsNextHandler() async throws {
        let fixture = try NativeWorkspacePythonFixture(mode: "history-two-calls")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let calls = NativeLockedCounter()
        let config = try NativeWorkspaceConfiguration(grantID: grantID, tools: ["listDirectory"])
        let binding = try NativeWorkspaceRunBinding(configuration: config) { _, _ in
            calls.increment()
            return .init(success: true, output: "[]")
        }.withChatHistoryBridge(.init(begin: { _ in }, commit: { _, _, _ in }, resolve: { _, delivery in
            XCTAssertEqual(delivery, .delivered)
            // Give the fixture's next-call event a chance to reach the actor.
            try await Task.sleep(for: .milliseconds(100))
            throw NativeChatToolHistoryCapture.storageFailure
        }))
        do {
            for try await _ in supervisor.events(for: try workspaceRequest("history-delivery-failure"),
                toolHandler: nil, subscriptionBinding: nil, workspaceBinding: binding) {}
            XCTFail("Failed durable delivery must stop further dispatch")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, NativeChatToolHistoryCapture.storageFailure) }
        XCTAssertEqual(calls.value, 1)
    }

    private func assertRejected(
        mode: String,
        expected: NativeRuntimeError,
        delayedHandler: Bool = false
    ) async throws {
        let fixture = try NativeWorkspacePythonFixture(mode: mode)
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let calls = NativeLockedCounter()
        let publicationFence = try NativeWorkspacePublicationFence(grantID: grantID)
        do {
            for try await _ in supervisor.events(for: try workspaceRequest(mode), toolHandler: { _, _ in
                calls.increment()
                if delayedHandler { try? await Task.sleep(for: .seconds(5)) }
                return .init(success: true, output: "ok", publicationFence: publicationFence)
            }) {}
            XCTFail("Hostile tool stream looked successful")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, expected)
        }
        if mode == "wrong-grant" || mode == "unadvertised" || mode == "malformed" {
            XCTAssertEqual(calls.value, 0)
        }
        if mode == "replay" { XCTAssertEqual(calls.value, 1) }
    }

    private func workspaceRequest(
        _ id: String,
        workspace: NativeWorkspaceConfiguration? = nil,
        timeout: Duration = .seconds(5)
    ) throws -> NativeRuntimeGenerateRequest {
        try NativeRuntimeGenerateRequest(
            requestID: "workspace-\(id)", prompt: "inspect the project",
            provider: .developerDefault, timeout: timeout,
            workspace: workspace ?? NativeWorkspaceConfiguration(grantID: grantID, tools: ["listDirectory"])
        )
    }

    private func waitUntil(
        _ predicate: @escaping @Sendable () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for asynchronous state")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func waitForCleanup(
        _ ticket: NativeRuntimeRunTicket,
        mode: NativeRuntimeCleanupMode,
        expected: NativeRuntimeCleanupState
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await ticket.cleanup(mode) != expected {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for native runtime cleanup")
                return
            }
            await Task.yield()
        }
    }
}

private struct NativeTextOnlyRuntime: NativeChatRuntime {
    let requests = NativeLockedCounter()
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        requests.increment()
        return AsyncThrowingStream { $0.finish() }
    }
    func cancel(requestID: String) async {}
}

private final class NativeChatHistoryStageProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    var snapshot: [String] { lock.withLock { values } }
    func append(_ value: String) { lock.withLock { values.append(value) } }
}

private final class NativeLockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class NativeToolCallBox: @unchecked Sendable {
    private let lock = NSLock()
    private var call: NativeWorkspaceToolCall?
    var value: NativeWorkspaceToolCall? { lock.withLock { call } }
    func set(_ value: NativeWorkspaceToolCall) { lock.withLock { call = value } }
}

private final class NativeToolHandlerProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var didStart = false
    private var wasCancelled = false
    var started: Bool { lock.withLock { didStart } }
    var cancelled: Bool { lock.withLock { wasCancelled } }
    func wait() async -> NativeWorkspaceToolResult {
        lock.withLock { didStart = true }
        do { try await Task.sleep(for: .seconds(30)) }
        catch { lock.withLock { wasCancelled = true } }
        return .init(success: false, output: "cancelled")
    }
}

private final class NativeBooleanBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool { lock.withLock { stored } }
    func set(_ value: Bool) { lock.withLock { stored = value } }
}

private actor NativeToolResultGate {
    nonisolated let started = NativeBooleanBox()
    private var continuation: CheckedContinuation<NativeWorkspaceToolResult, Never>?
    private var queuedResult: NativeWorkspaceToolResult?

    func wait() async -> NativeWorkspaceToolResult {
        started.set(true)
        if let queuedResult {
            self.queuedResult = nil
            return queuedResult
        }
        return await withCheckedContinuation { continuation = $0 }
    }

    func release(_ result: NativeWorkspaceToolResult) {
        if let continuation {
            self.continuation = nil
            continuation.resume(returning: result)
        } else {
            queuedResult = result
        }
    }
}

private struct NativeEnduranceObservedCall: Sendable {
    let call: NativeWorkspaceToolCall
    let result: NativeWorkspaceToolResult
}

private final class NativeEnduranceCallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [NativeEnduranceObservedCall] = []
    var observations: [NativeEnduranceObservedCall] { lock.withLock { recorded } }
    func record(_ call: NativeWorkspaceToolCall, result: NativeWorkspaceToolResult) {
        lock.withLock { recorded.append(.init(call: call, result: result)) }
    }
}

private struct NativeEnduranceTreeEntry: Hashable, CustomStringConvertible {
    let path: String
    let kind: String

    var description: String { kind + ":" + path }

    static func recoveryPath(from observation: NativeEnduranceObservedCall) throws -> String {
        let data = Data(observation.result.output.utf8)
        try NativeSubscriptionMutationReceipt.validate(data, call: observation.call,
            selected: observation.result.selectedMutation)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(object["recoveryPath"] as? String)
    }

    static func expected(recoveryPaths: [String]) -> Set<Self> {
        var expected: Set<Self> = [
            .init(path: ".fusion-agent-recovery-lock", kind: "file"),
            .init(path: ".fusion-agent-recovery-archive", kind: "directory"),
            .init(path: "INSTRUCTIONS.md", kind: "file"),
            .init(path: "Sources", kind: "directory"),
            .init(path: "Sources/App.swift", kind: "file"),
            .init(path: "Tests", kind: "directory"),
            .init(path: "Tests/Helper.swift", kind: "file"),
        ]
        let journalEntries = [
            ["intent.json", "verified.json"],
            ["intent.json", "original", "proposed", "verified.json"],
            ["intent.json", "verified.json"],
            ["intent.json", "original", "verified.json"],
        ]
        for (path, entries) in zip(recoveryPaths, journalEntries) {
            expected.insert(.init(path: path, kind: "directory"))
            for entry in entries { expected.insert(.init(path: path + "/" + entry, kind: "file")) }
        }
        return expected
    }

    static func inventory(root: URL) throws -> Set<Self> {
        let descriptor = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw NativeRuntimeError.runtimeUnavailable }
        defer { Darwin.close(descriptor) }
        var entries = Set<Self>()
        try walk(directory: descriptor, prefix: "", entries: &entries)
        return entries
    }

    private static func walk(directory: Int32, prefix: String, entries: inout Set<Self>) throws {
        let scanDescriptor = Darwin.dup(directory)
        guard scanDescriptor >= 0, let stream = Darwin.fdopendir(scanDescriptor) else {
            if scanDescriptor >= 0 { Darwin.close(scanDescriptor) }
            throw NativeRuntimeError.runtimeUnavailable
        }
        defer { Darwin.closedir(stream) }
        while true {
            errno = 0
            guard let item = Darwin.readdir(stream) else {
                guard errno == 0 else { throw NativeRuntimeError.runtimeUnavailable }
                return
            }
            let count = Int(item.pointee.d_namlen)
            guard let name = withUnsafeBytes(of: item.pointee.d_name, { String(bytes: $0.prefix(count), encoding: .utf8) }),
                  name != ".", name != ".." else { continue }
            let path = prefix.isEmpty ? name : prefix + "/" + name
            var metadata = stat()
            guard Darwin.fstatat(directory, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw NativeRuntimeError.runtimeUnavailable
            }
            switch metadata.st_mode & S_IFMT {
            case S_IFREG:
                entries.insert(.init(path: path, kind: "file"))
            case S_IFDIR:
                entries.insert(.init(path: path, kind: "directory"))
                let child = Darwin.openat(directory, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                guard child >= 0 else { throw NativeRuntimeError.runtimeUnavailable }
                defer { Darwin.close(child) }
                try walk(directory: child, prefix: path, entries: &entries)
            case S_IFLNK:
                entries.insert(.init(path: path, kind: "symlink"))
            default:
                entries.insert(.init(path: path, kind: "special"))
            }
        }
    }
}

@MainActor
private final class NativeEnduranceWorkspaceFixture {
    let root: URL
    let host: NativeAgentWorkspaceHost
    let commands: NativeAgentCommandHost
    let store: NativeAgentWorkspaceAccessStore
    let binding: NativeWorkspaceRunBinding
    private let releaseProbe = NativeLockedCounter()

    var releases: Int { releaseProbe.value }

    init(profile: LocalProfileID = LocalProfileID(),
         approval: NativeAgentApprovalMode = .fullAccess) async throws {
        root = URL(
            fileURLWithPath: "/private/tmp/FusionWorkspaceEndurance-" + UUID().uuidString,
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        commands = try NativeAgentCommandHost(rootURL: root, grantID: host.grantID)
        let settings = NativeAgentApprovalSettings()
        settings.setMode(approval)
        store = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
        store.selectChatApprovalMode(approval)
        let selection = ProjectSelectionContext(
            requestID: UUID(), windowID: UUID(), profileID: profile, grantID: ProjectGrantID(),
            grantRevision: 1, rootIdentity: host.rootIdentity, displayName: host.displayName,
            persistence: .sessionOnly
        )
        let probe = releaseProbe
        store.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease { probe.increment() } }
        store.acquireCommandLease = { _ in NativeAgentEditorMutationLease { probe.increment() } }
        await store.replaceHost(host, selection: selection, commands: commands)
        binding = try XCTUnwrap(store.binding(selection: selection, isCurrent: { true }))
    }

    func remove() {
        store.disconnect()
        try? FileManager.default.removeItem(at: root)
    }
}

private struct NativeWorkspacePythonFixture {
    let directory: URL
    let script: URL
    let marker: URL
    let mode: String

    init(mode: String) throws {
        self.mode = mode
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fusion-workspace-runtime-tests-\(UUID().uuidString)")
        script = directory.appendingPathComponent("fixture.py")
        marker = directory.appendingPathComponent("launched")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(Self.source.utf8).write(to: script, options: .atomic)
    }

    var locator: StaticNativeRuntimeExecutableLocator {
        StaticNativeRuntimeExecutableLocator(location: .init(
            executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [script.path, mode, marker.path]
        ))
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    private static let source = #"""
import base64, hashlib, hmac, json, os, sys, time

mode = sys.argv[1]
with open(sys.argv[2], "ab"):
    pass
PROTOCOL = "fusion.native-runtime"
VERSION = 3
SECRET_ENV = "FUSION_NATIVE_RUNTIME_BOOTSTRAP_SECRET"
CALL_ID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

def emit(value):
    sys.stdout.write(json.dumps(value, separators=(",", ":")) + "\n")
    sys.stdout.flush()

def b64(value):
    return base64.urlsafe_b64encode(value).decode("ascii").rstrip("=")

def unb64(value):
    return base64.urlsafe_b64decode(value + "=" * ((4 - len(value) % 4) % 4))

def digest(key, value):
    return hmac.new(key, value.encode("utf-8"), hashlib.sha256).digest()

def base(kind):
    return {"protocol": PROTOCOL, "version": VERSION, "type": kind}

def response(payload, sequence, session_id, session_key):
    encoded = b64(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
    mac_input = f"{PROTOCOL}|{VERSION}|response|{session_id}|{sequence}|{encoded}"
    return {**base("response"), "sessionId": session_id, "sequence": sequence,
            "payload": encoded, "mac": b64(digest(session_key, mac_input))}

def read_request(expected_sequence, session_id, session_key):
    global last_request_frame_bytes
    line = sys.stdin.readline()
    if not line:
        sys.exit(20)
    last_request_frame_bytes = len(line.encode("utf-8"))
    outer = json.loads(line)
    if outer.get("protocol") != PROTOCOL or outer.get("version") != VERSION or outer.get("type") != "request":
        sys.exit(21)
    if outer.get("sessionId") != session_id or outer.get("sequence") != expected_sequence:
        sys.exit(22)
    material = f"{PROTOCOL}|{VERSION}|request|{session_id}|{expected_sequence}|{outer['payload']}"
    if not hmac.compare_digest(outer["mac"], b64(digest(session_key, material))):
        sys.exit(23)
    return json.loads(unb64(outer["payload"]).decode("utf-8"))

last_request_frame_bytes = 0
secret = unb64(os.environ.pop(SECRET_ENV))
child_nonce = b64(bytes(range(32)))
emit({**base("challenge"), "algorithm": "HMAC-SHA256", "childNonce": child_nonce})
auth = json.loads(sys.stdin.readline())
client_nonce = auth["clientNonce"]
proof_input = f"{PROTOCOL}|{VERSION}|client-auth|{auth['requestId']}|{child_nonce}|{client_nonce}"
if not hmac.compare_digest(auth["proof"], b64(digest(secret, proof_input))):
    sys.exit(24)
salt = f"{child_nonce}|{client_nonce}".encode("utf-8")
info = f"{PROTOCOL}|{VERSION}|session-key".encode("utf-8")
prk = hmac.new(salt, secret, hashlib.sha256).digest()
session_key = hmac.new(prk, info + b"\x01", hashlib.sha256).digest()
session_id = b64(digest(session_key, f"{PROTOCOL}|{VERSION}|session-id"))
tools = ["listDirectory", "readFile", "readFileRange", "searchFiles", "createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath", "runCommand"]
ready = {"type": "ready", "requestId": auth["requestId"], "sessionId": session_id,
         "capabilities": {"generate": True, "cancel": True, "tools": True, "filesystem": False,
             "toolNames": ["proposeNativeFile"],
             "fileProposals": {"version": 1, "modes": ["create", "replace"], "maximumTextUTF8Bytes": 16384, "maximumProposalsPerTurn": 1},
             "workspaceTools": {"version": 6,"maximumFileUTF8Bytes":262144,"maximumFragmentUTF8Bytes":16384,"maximumReadContextUTF8BytesPerTurn":1048576,"maximumResultUTF8BytesPerTurn":8388608,"maximumFrameBytes":4194304, "approvalToolNames": ["createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath", "runCommand"], "toolNames": tools, "maximumResultUTF8Bytes": 2097152, "maximumCallsPerTurn": 96, "maximumApprovalWaitMs": 600000, "maximumExecutionWaitMs": 605000}},
         "limits": {"maxFrameBytes": 65536}}
if mode == "bad-capabilities":
    ready["capabilities"]["workspaceTools"]["maximumCallsPerTurn"] = 25
if mode == "old-approval-capabilities":
    ready["capabilities"]["workspaceTools"]["version"] = 2
    del ready["capabilities"]["workspaceTools"]["approvalToolNames"]
emit(response(ready, 1, session_id, session_key))
if mode == "bad-capabilities":
    time.sleep(30)
    sys.exit(0)
request = read_request(1, session_id, session_key)
request_id = request["requestId"]
grant_id = request["workspace"]["grantId"]
emit(response({"type": "accepted", "requestId": request_id}, 2, session_id, session_key))

def call(sequence, tool="listDirectory", grant=grant_id, arguments=None, call_id=CALL_ID):
    if arguments is None:
        arguments = {"path": "."}
    payload = {"type": "tool-call", "requestId": request_id, "callId": call_id,
               "grantId": grant, "toolName": tool, "arguments": arguments}
    emit(response(payload, sequence, session_id, session_key))

if mode == "history-two-calls":
    call(3)
    read_request(2, session_id, session_key)
    call(4, call_id="00000000-0000-0000-0000-000000000002")
    read_request(3, session_id, session_key)
    emit(response({"type":"result", "requestId":request_id, "text":"done", "finishReason":"stop"}, 5, session_id, session_key))
elif mode == "partial-edit":
    if request_id == "partial-edit-next":
        emit(response({"type": "result", "requestId": request_id, "text": "Ready for another change.", "finishReason": "stop"}, 3, session_id, session_key))
        sys.exit(0)
    original = b"first\nkeep\nlast\n"
    call(3, tool="replaceFile", arguments={
        "path": "notes.txt", "text": "FIRST\nkeep\nLAST\n",
        "expectedHash": hashlib.sha256(original).hexdigest()
    })
    for sequence, state in [(2, "waiting"), (3, "resumed")]:
        phase = read_request(sequence, session_id, session_key)
        if phase != {"type": "tool-approval", "requestId": request_id, "callId": CALL_ID, "grantId": grant_id, "state": state}:
            sys.exit(51)
    result = read_request(4, session_id, session_key)
    if result.get("type") != "tool-result" or result.get("callId") != CALL_ID or not result.get("success"):
        sys.exit(52)
    output = json.loads(result["output"])
    if output.get("selectedHunkCount") != 1 or output.get("sha256") != hashlib.sha256(b"FIRST\nkeep\nlast\n").hexdigest():
        sys.exit(53)
    emit(response({"type": "result", "requestId": request_id, "text": "Applied the first change and kept the last line.", "finishReason": "stop"}, 4, session_id, session_key))
elif mode == "endurance":
    source_before = 'func greeting() -> String { "before" }\n'
    source_hash = hashlib.sha256(source_before.encode("utf-8")).hexdigest()
    calls = [
        ("readFile", {"path": "INSTRUCTIONS.md"}, False, False),
        ("readFile", {"path": "Sources/App.swift"}, False, False),
        ("createFile", {"path": "Sources/Helper.swift", "text": 'enum Helper { static let value = "helper" }\n'}, True, False),
        ("editFile", {"path": "Sources/App.swift", "expectedHash": source_hash, "oldText": "before", "newText": "after"}, True, False),
        ("createDirectory", {"path": "Tests"}, True, False),
        ("movePath", {"path": "Sources/Helper.swift", "destination": "Tests/Helper.swift"}, True, False),
        ("readFile", {"path": "Sources/App.swift"}, False, False),
        ("readFile", {"path": "Tests/Helper.swift"}, False, False),
        ("runCommand", {"path": ".", "command": "grep -qx 'func greeting() -> String { \"after\" }' Sources/App.swift && grep -qx 'enum Helper { static let value = \"helper\" }' Tests/Helper.swift", "timeoutSeconds": 30}, True, True),
    ]
    for _ in range(5):
        calls.extend([
            ("readFile", {"path": "Sources/App.swift"}, False, False),
            ("readFile", {"path": "Tests/Helper.swift"}, False, False),
            ("readFile", {"path": "INSTRUCTIONS.md"}, False, False),
        ])
    if len(calls) != 24:
        sys.exit(40)
    client_sequence = 2
    response_sequence = 3
    for index, (tool, arguments, approval, execution) in enumerate(calls, start=1):
        call_id = f"00000000-0000-0000-0000-{index:012d}"
        call(response_sequence, tool=tool, arguments=arguments, call_id=call_id)
        response_sequence += 1
        if approval:
            phase = read_request(client_sequence, session_id, session_key)
            expected = {"type": "tool-approval", "requestId": request_id, "callId": call_id, "grantId": grant_id, "state": "waiting"}
            if phase != expected:
                sys.exit(41)
            client_sequence += 1
            expected["state"] = "resumed"
            phase = read_request(client_sequence, session_id, session_key)
            if phase != expected:
                sys.exit(42)
            client_sequence += 1
        if execution:
            for state in ["started", "finished"]:
                phase = read_request(client_sequence, session_id, session_key)
                expected = {"type": "tool-execution", "requestId": request_id, "callId": call_id, "grantId": grant_id, "state": state}
                if phase != expected:
                    sys.exit(43)
                client_sequence += 1
        tool_result = read_request(client_sequence, session_id, session_key)
        if tool_result.get("type") != "tool-result" or tool_result.get("requestId") != request_id or tool_result.get("callId") != call_id or tool_result.get("grantId") != grant_id or tool_result.get("success") != True:
            sys.exit(44)
        client_sequence += 1
    emit(response({"type": "result", "requestId": request_id, "text": "endurance complete", "finishReason": "stop"}, response_sequence, session_id, session_key))
elif mode == "large-continuation":
    call(3, tool="readFile", arguments={"path": "Sources/LargeWorkspaceContinuationFixture.swift"})
    tool_result = read_request(2, session_id, session_key)
    if last_request_frame_bytes <= 65537:
        sys.exit(45)
    if tool_result.get("type") != "tool-result" or tool_result.get("requestId") != request_id or tool_result.get("callId") != CALL_ID or tool_result.get("grantId") != grant_id or tool_result.get("success") != True:
        sys.exit(46)
    try:
        output = json.loads(tool_result["output"])
    except Exception:
        sys.exit(47)
    text = output.get("text")
    if set(output.keys()) != {"path", "text", "byteCount", "sha256"} or output.get("path") != "Sources/LargeWorkspaceContinuationFixture.swift" or not isinstance(text, str) or len(text.encode("utf-8")) <= 80000 or output.get("byteCount") != len(text.encode("utf-8")) or not isinstance(output.get("sha256"), str) or len(output["sha256"]) != 64:
        sys.exit(48)
    emit(response({"type": "result", "requestId": request_id, "text": "large continuation accepted", "finishReason": "stop"}, 4, session_id, session_key))
elif mode in ["context-budget", "encoded-budget"]:
    for index in range(5):
        next_id = f"00000000-0000-0000-0000-{index + 1:012d}"
        call(3 + index, tool="readFile" if mode == "context-budget" else "listDirectory", arguments={"path": "test.yaml" if mode == "context-budget" else "."}, call_id=next_id)
        result = read_request(2 + index, session_id, session_key)
        if result.get("type") != "tool-result":
            sys.exit(30)
        with open(sys.argv[2] + ".results", "a") as receipt:
            receipt.write(str(index + 1))
elif mode == "child-execution":
    emit(response({"type": "tool-execution", "requestId": request_id, "callId": CALL_ID, "grantId": grant_id, "state": "started"}, 3, session_id, session_key))
elif mode.startswith("execution"):
    call(3, tool="runCommand", arguments={"path": ".", "command": "printf test", "timeoutSeconds": 120})
    for sequence, kind, state in [(2, "tool-approval", "waiting"), (3, "tool-approval", "resumed"), (4, "tool-execution", "started")]:
        phase = read_request(sequence, session_id, session_key)
        if phase != {"type": kind, "requestId": request_id, "callId": CALL_ID, "grantId": grant_id, "state": state}:
            sys.exit(32)
    if mode == "execution":
        phase = read_request(5, session_id, session_key)
        if phase != {"type": "tool-execution", "requestId": request_id, "callId": CALL_ID, "grantId": grant_id, "state": "finished"}:
            sys.exit(33)
        result = read_request(6, session_id, session_key)
        if result.get("type") != "tool-result" or result.get("callId") != CALL_ID or result.get("success") != False:
            sys.exit(34)
        if len(json.loads(result["output"])["output"]) != 65536:
            sys.exit(35)
        emit(response({"type": "result", "requestId": request_id, "text": "done", "finishReason": "stop"}, 4, session_id, session_key))
elif mode == "child-approval":
    emit(response({"type": "tool-approval", "requestId": request_id, "callId": CALL_ID, "grantId": grant_id, "state": "waiting"}, 3, session_id, session_key))
elif mode.startswith("approval"):
    if "directory" in mode:
        call(3, tool="createDirectory", arguments={"path": "Sources"})
    elif "move" in mode:
        call(3, tool="movePath", arguments={"path": "before.txt", "destination": "after.txt"})
    else:
        call(3, tool="createFile", arguments={"path": "new.txt", "text": "complete file"})
    waiting = read_request(2, session_id, session_key)
    expected_phase = {"type": "tool-approval", "requestId": request_id, "callId": CALL_ID, "grantId": grant_id, "state": "waiting"}
    if waiting != expected_phase:
        sys.exit(27)
    if not mode.endswith("cancel"):
        resumed = read_request(3, session_id, session_key)
        expected_phase["state"] = "resumed"
        if resumed != expected_phase:
            sys.exit(28)
        result = read_request(4, session_id, session_key)
        if result.get("type") != "tool-result" or result.get("callId") != CALL_ID:
            sys.exit(29)
        emit(response({"type": "result", "requestId": request_id, "text": "done", "finishReason": "stop"}, 4, session_id, session_key))
elif mode == "wrong-grant":
    call(3, grant="ffffffff-ffff-ffff-ffff-ffffffffffff")
elif mode == "unadvertised":
    call(3, tool="readFile", arguments={"path": "Package.swift"})
elif mode == "malformed":
    call(3, arguments={"path": ".", "query": "unexpected"})
elif mode == "overlap":
    call(3)
    call(4, call_id="bbbbbbbb-cccc-dddd-eeee-ffffffffffff")
elif mode == "terminal-pending":
    call(3)
    emit(response({"type": "result", "requestId": request_id, "text": "early", "finishReason": "stop"}, 4, session_id, session_key))
elif mode == "cancel":
    call(3)
elif mode == "replay":
    call(3)
    tool_result = read_request(2, session_id, session_key)
    if tool_result.get("type") != "tool-result":
        sys.exit(25)
    call(4)
elif mode == "call-limit":
    for index in range(97):
        next_id = f"00000000-0000-0000-0000-{index + 1:012d}"
        call(3 + index, call_id=next_id)
        if index < 96:
            read_request(2 + index, session_id, session_key)
else:
    call(3)
    tool_result = read_request(2, session_id, session_key)
    expected = {"type", "requestId", "callId", "grantId", "success", "output"}
    if set(tool_result.keys()) != expected or tool_result["requestId"] != request_id or tool_result["callId"] != CALL_ID or tool_result["grantId"] != grant_id:
        sys.exit(26)
    emit(response({"type": "result", "requestId": request_id, "text": "done", "finishReason": "stop"}, 4, session_id, session_key))
time.sleep(30)
"""#
}

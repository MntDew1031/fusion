import Darwin
import Foundation
import Network
import XCTest
@testable import FusionMac

final class BundledNativeRuntimeLocatorTests: XCTestCase {
    func testvLLMPresetKeepsCustomConnectionUntilExplicitSave() {
        let saved = NativeModelConnection(kind: .custom,
            baseURL: "http://127.0.0.1:41001/v1", modelID: "saved-model")
        var draft = NativeModelSettingsDraft()
        draft.load(kind: .custom, connections: [saved])
        draft.apiKey = "test"
        draft.changePreset(.vllm, connections: [saved])

        XCTAssertEqual(NativeModelSettingsConnectionPreset.pickerCases.filter { $0 == .vllm }.count, 1)
        XCTAssertTrue(NativeModelSettingsConnectionPreset.vllmToolHelp.contains("--enable-auto-tool-choice"))
        XCTAssertTrue(NativeModelSettingsConnectionPreset.vllmToolHelp.contains("--tool-call-parser <parser>"))
        XCTAssertEqual(draft.preset, .vllm)
        XCTAssertEqual(draft.kind, .custom)
        XCTAssertEqual(draft.baseURL, "http://localhost:8000/v1")
        XCTAssertTrue(draft.modelID.isEmpty)
        XCTAssertTrue(draft.apiKey.isEmpty)
        XCTAssertEqual(saved.baseURL, "http://127.0.0.1:41001/v1")
        XCTAssertFalse(NativeModelSettingsSaveDecision.allowsSave(draft: draft, savedConnection: saved))

        draft.changePreset(.provider(.custom), connections: [saved])
        XCTAssertEqual(draft.baseURL, saved.baseURL)
        XCTAssertEqual(draft.modelID, saved.modelID)
        XCTAssertEqual(draft.preset, .provider(.custom))
        draft.kind = .litellm
        XCTAssertEqual(draft.preset, .provider(.litellm))
    }

    func testvLLMCatalogUsesExistingCustomModelsEndpointOnLoopback() async throws {
        let server = try await RuntimeLocatorLoopbackServer()
        defer { server.stop() }
        let models = try await NativeModelCatalogClient().discoveredModels(
            kind: NativeModelSettingsConnectionPreset.vllm.kind,
            baseURL: "http://127.0.0.1:\(server.port)/v1", apiKey: nil)
        XCTAssertEqual(models.map(\.id), ["fusion-vllm-fixture"])
        XCTAssertEqual(server.requestMethods, ["GET"])
        XCTAssertEqual(server.requestPaths, ["/v1/models"])
    }

    func testvLLMUsesTheSameLoopbackCatalogAndBundledChatEndpoints() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let nodePath = environment["FUSION_73G_TEST_NODE"],
              let runtimePath = environment["FUSION_73G_TEST_RUNTIME"] else {
            throw XCTSkip("Set FUSION_73G_TEST_NODE and FUSION_73G_TEST_RUNTIME to reviewed disposable artifacts.")
        }
        let fixture = try RuntimeLocatorFixture(
            bundledNodeSource: URL(fileURLWithPath: nodePath),
            runtimeSource: URL(fileURLWithPath: runtimePath)
        )
        defer { fixture.remove() }
        let server = try await RuntimeLocatorLoopbackServer()
        defer { server.stop() }
        let endpoint = "http://127.0.0.1:\(server.port)/v1"
        let models = try await NativeModelCatalogClient().discoveredModels(
            kind: NativeModelSettingsConnectionPreset.vllm.kind, baseURL: endpoint, apiKey: nil)
        XCTAssertEqual(models.map(\.id), ["fusion-vllm-fixture"])

        let provider = NativeLocalModelProvider(kind: .custom, providerId: "custom",
            modelId: "fusion-vllm-fixture", baseUrl: endpoint)
        let request = try NativeRuntimeGenerateRequest(
            requestID: "vllm-\(UUID().uuidString.lowercased())", prompt: "Reply with fixture text.",
            provider: provider, timeout: .seconds(10))
        let supervisor = NativeRuntimeProcessSupervisor(locator: BundledNativeRuntimeExecutableLocator(
            resourcesURL: fixture.resources, nodeCandidates: []))
        let prepared = try supervisor.prepareRun(
            for: request, toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        var events: [NativeRuntimeEvent] = []
        for try await event in prepared.events() { events.append(event) }
        XCTAssertTrue(events.contains(.accepted))
        XCTAssertTrue(events.contains(.delta(RuntimeLocatorLoopbackServer.reply)))
        XCTAssertEqual(server.requestMethods, ["GET", "POST"])
        XCTAssertEqual(server.requestPaths, ["/v1/models", "/v1/chat/completions"])
        var cleanup = await prepared.cleanup(.finish)
        for _ in 0..<100 where cleanup == .pending {
            try await Task.sleep(for: .milliseconds(20))
            cleanup = await prepared.cleanup(.finish)
        }
        XCTAssertEqual(cleanup, .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testBundledNodeRunsLocalChatWithDeveloperCandidatesHidden() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let nodePath = environment["FUSION_73G_TEST_NODE"],
              let runtimePath = environment["FUSION_73G_TEST_RUNTIME"] else {
            throw XCTSkip("Set FUSION_73G_TEST_NODE and FUSION_73G_TEST_RUNTIME to reviewed disposable artifacts.")
        }
        let fixture = try RuntimeLocatorFixture(
            bundledNodeSource: URL(fileURLWithPath: nodePath),
            runtimeSource: URL(fileURLWithPath: runtimePath)
        )
        defer { fixture.remove() }
        let server = try await RuntimeLocatorLoopbackServer()
        defer { server.stop() }
        let locator = BundledNativeRuntimeExecutableLocator(
            resourcesURL: fixture.resources,
            nodeCandidates: []
        )

        // This exact test fails on the pre-73G locator: it has no developer
        // candidate and cannot select Resources/Updater/fusion-node.
        let location = try locator.locate()
        XCTAssertEqual(location.executableURL, fixture.bundledNode)
        XCTAssertEqual(location.arguments, [fixture.helper.standardizedFileURL.path])

        let provider = NativeLocalModelProvider(
            kind: .custom, providerId: "custom", modelId: "fusion-73g-fixture",
            baseUrl: "http://127.0.0.1:\(server.port)/v1"
        )
        let requestID = "bundled-node-\(UUID().uuidString.lowercased())"
        let request = try NativeRuntimeGenerateRequest(
            requestID: requestID, prompt: "Reply with the fixture text.",
            provider: provider, timeout: .seconds(10)
        )
        let supervisor = NativeRuntimeProcessSupervisor(locator: locator)
        let prepared = try supervisor.prepareRun(
            for: request, toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil
        )
        var events: [NativeRuntimeEvent] = []
        for try await event in prepared.events() { events.append(event) }
        XCTAssertTrue(events.contains(.accepted))
        XCTAssertTrue(events.contains(.delta(RuntimeLocatorLoopbackServer.reply)))
        guard case .some(.completed(let text, let finishReason, _)) = events.last else {
            return XCTFail("The real bundled runtime did not complete the local chat turn: \(events)")
        }
        XCTAssertEqual(text, RuntimeLocatorLoopbackServer.reply)
        XCTAssertEqual(finishReason, "stop")
        XCTAssertEqual(server.requestCount, 1)
        XCTAssertEqual(server.lastPath, "/v1/chat/completions")
        var cleanup = await prepared.cleanup(.finish)
        for _ in 0..<100 where cleanup == .pending {
            try await Task.sleep(for: .milliseconds(20))
            cleanup = await prepared.cleanup(.finish)
        }
        XCTAssertEqual(cleanup, .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testLocatesOnlyPackagedHelperWithExactExecutable() throws {
        let fixture = try RuntimeLocatorFixture()
        defer { fixture.remove() }

        let location = try BundledNativeRuntimeExecutableLocator(
            resourcesURL: fixture.resources,
            nodeCandidates: [fixture.node]
        ).locate()

        XCTAssertEqual(location.executableURL, fixture.node)
        XCTAssertEqual(location.arguments, [fixture.helper.standardizedFileURL.path])
        XCTAssertEqual(location.currentDirectoryURL, fixture.resources.standardizedFileURL)
    }

    func testRefusesSymbolicHelperAndMissingExecutable() throws {
        let fixture = try RuntimeLocatorFixture()
        defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.helper)
        let displaced = fixture.root.appendingPathComponent("displaced.cjs")
        try Data("console.log('wrong')".utf8).write(to: displaced)
        try FileManager.default.createSymbolicLink(at: fixture.helper, withDestinationURL: displaced)

        XCTAssertThrowsError(try BundledNativeRuntimeExecutableLocator(
            resourcesURL: fixture.resources,
            nodeCandidates: [fixture.node]
        ).locate()) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .runtimeUnavailable)
        }

        try FileManager.default.removeItem(at: fixture.helper)
        try Data("console.log('ok')".utf8).write(to: fixture.helper)
        XCTAssertThrowsError(try BundledNativeRuntimeExecutableLocator(
            resourcesURL: fixture.resources,
            nodeCandidates: [fixture.root.appendingPathComponent("missing-node")]
        ).locate())
    }
}

private final class RuntimeLocatorFixture {
    let root: URL
    let bundle: URL
    let resources: URL
    let helper: URL
    let node: URL
    let bundledNode: URL

    init(bundledNodeSource: URL? = nil, runtimeSource: URL? = nil) throws {
        let temporary = try XCTUnwrap(realpath(NSTemporaryDirectory(), nil))
        defer { free(temporary) }
        root = URL(fileURLWithPath: String(cString: temporary), isDirectory: true)
            .appendingPathComponent("FusionRuntimeLocator-\(UUID().uuidString)", isDirectory: true)
        bundle = root.appendingPathComponent("Fusion.app", isDirectory: true)
        resources = bundle.appendingPathComponent("Contents/Resources", isDirectory: true)
        helper = resources.appendingPathComponent("fusion-native-runtime.cjs")
        node = root.appendingPathComponent("node")
        bundledNode = resources.appendingPathComponent("Updater/fusion-node")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let macOS = bundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let appExecutable = macOS.appendingPathComponent("FusionMac")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: appExecutable)
        let plist: [String: String] = [
            "CFBundleIdentifier": "com.obsidian-raven.fusion.mac.app",
            "CFBundleExecutable": "FusionMac",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "0.1.387",
            "CFBundleVersion": "419"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        if let runtimeSource {
            try FileManager.default.copyItem(at: runtimeSource, to: helper)
        } else {
            try Data("console.log('ok')".utf8).write(to: helper)
        }
        try Data("#!/bin/sh\n".utf8).write(to: node)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: node.path)
        if let bundledNodeSource {
            try FileManager.default.createDirectory(at: bundledNode.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: bundledNodeSource, to: bundledNode)
            try Self.sign(bundledNode, identifier: "com.obsidian-raven.fusion.mac.app.runtime-node")
        }
        try Self.sign(bundle, identifier: "com.obsidian-raven.fusion.mac.app")
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    private static func sign(_ url: URL, identifier: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--force", "--sign", "-", "--identifier", identifier, url.path]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw NativeRuntimeError.runtimeUnavailable }
    }
}

/// One bounded OpenAI-compatible SSE turn. It binds only an ephemeral loopback
/// port and records request metadata, never the prompt or response body.
private final class RuntimeLocatorLoopbackServer: @unchecked Sendable {
    static let reply = "73G bundled Node reply"
    private let listener: NWListener
    private let lock = NSLock()
    private var requests = 0
    private var methods: [String] = []
    private var paths: [String] = []
    private(set) var port: UInt16 = 0

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        let ready = RuntimeLocatorServerReady()
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.finish(true) }
            if case .failed = state { ready.finish(false) }
        }
        listener.start(queue: DispatchQueue(label: "fusion.tests.runtime-locator-listener"))
        guard await ready.wait(), let port = listener.port?.rawValue else {
            listener.cancel()
            throw NativeRuntimeError.runtimeUnavailable
        }
        self.port = port
    }

    func stop() { listener.cancel() }
    var requestCount: Int { lock.withLock { requests } }
    var lastPath: String { lock.withLock { paths.last ?? "" } }
    var requestMethods: [String] { lock.withLock { methods } }
    var requestPaths: [String] { lock.withLock { paths } }

    private func accept(_ connection: NWConnection) {
        lock.withLock { requests += 1 }
        connection.start(queue: DispatchQueue(label: "fusion.tests.runtime-locator-connection"))
        read(connection, accumulated: Data())
    }

    private func read(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var bytes = accumulated
            if let chunk { bytes.append(chunk) }
            if complete || error != nil { connection.cancel(); return }
            guard let end = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                self.read(connection, accumulated: bytes); return
            }
            let head = String(decoding: bytes[..<end.lowerBound], as: UTF8.self)
            let contentLength = head.components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            guard bytes.count - end.upperBound >= contentLength else {
                self.read(connection, accumulated: bytes); return
            }
            let requestLine = head.components(separatedBy: "\r\n").first ?? ""
            let parts = requestLine.split(separator: " ")
            let path = parts.count > 1 ? String(parts[1]) : ""
            self.lock.withLock {
                self.methods.append(parts.first.map { String($0) } ?? "")
                self.paths.append(path)
            }
            if path == "/v1/models" {
                let body = #"{"data":[{"id":"fusion-vllm-fixture"}]}"#
                let reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
                connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            let chunk = { (delta: [String: String], finish: String?) -> String in
                let body: [String: Any] = [
                    "id": "73g", "object": "chat.completion.chunk", "created": 1,
                    "model": "fusion-73g-fixture",
                    "choices": [["index": 0, "delta": delta, "finish_reason": finish as Any? ?? NSNull()]]
                ]
                let data = try! JSONSerialization.data(withJSONObject: body)
                return "data: \(String(decoding: data, as: UTF8.self))\n\n"
            }
            let body = chunk(["role": "assistant", "content": Self.reply], nil)
                + chunk([:], "stop") + "data: [DONE]\n\n"
            let reply = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
            connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

private final class RuntimeLocatorServerReady: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Bool?
    private var waiter: CheckedContinuation<Bool, Never>?

    func finish(_ value: Bool) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = value
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: value)
    }

    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let result { lock.unlock(); continuation.resume(returning: result); return }
            waiter = continuation
            lock.unlock()
        }
    }
}

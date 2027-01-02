import Foundation
import FusionCore
import XCTest
@testable import FusionMac

private final class M83CatalogURLProtocol: URLProtocol, @unchecked Sendable {
    final class Router: @unchecked Sendable {
        let lock = NSLock()
        var handlers: [String: (Int, Data)] = [:]

        func reset(_ handlers: [String: (Int, Data)]) {
            lock.lock()
            defer { lock.unlock() }
            self.handlers = handlers
        }

        func lookup(_ url: URL) -> (Int, Data) {
            lock.lock()
            defer { lock.unlock() }
            if let exact = handlers[url.absoluteString] { return exact }
            return (404, Data("{}".utf8))
        }
    }

    static let router = Router()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url ?? URL(string: "http://127.0.0.1/")!
        let (status, body) = Self.router.lookup(url)
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private actor M83NamedPersistence: NativeNamedModelPersisting {
    var document: NativeNamedModelDocument?
    init(_ document: NativeNamedModelDocument?) { self.document = document }
    func load() -> NativeNamedModelDocument? { document }
    func replace(_ replacement: NativeNamedModelDocument, expecting prior: NativeNamedModelDocument?) -> Bool {
        guard document == prior else { return false }
        document = replacement
        return true
    }
}

private actor M83NamedVault: NativeNamedModelCredentialVault {
    var values: [NativeNamedModelKeyScope: String] = [:]
    func load(_ scope: NativeNamedModelKeyScope) -> String? { values[scope] }
    func save(_ value: String?, for scope: NativeNamedModelKeyScope) { values[scope] = value }
}

@MainActor private final class M83MemoryPreferences: NativeModelPreferences {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}

@MainActor final class NativeModelLimitInheritanceTests: XCTestCase {
    private func makeCatalogClient() -> NativeModelCatalogClient {
        NativeModelCatalogClient(configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [M83CatalogURLProtocol.self]
            return config
        })
    }

    func testNewChatCopiesModelButNeverOpenChatLimits() async throws {
        let suite = "FusionM83NewChat-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let profile = try await PerChatSelectionFixture.make(recovery: true)
        defer { profile.remove() }

        let base = "http://127.0.0.1:11434"
        let option = NativeNamedModelOption(
            id: "local-test-9b",
            name: "local-test-9b",
            limits: .init(context: 65_536, reply: 4_096)
        )
        let record = NativeNamedModelConnection(
            id: UUID(),
            name: "Local Ollama",
            type: .ollama,
            baseURL: base,
            models: [option],
            selectedModelID: option.id
        )
        let named = NativeNamedModelConnectionStore(
            persistence: M83NamedPersistence(.init(records: [record], defaultConnectionID: record.id, defaultModelID: option.id)),
            vault: M83NamedVault()
        )
        let local = NativeModelConnectionStore(
            preferences: M83MemoryPreferences(),
            catalog: makeCatalogClient(),
            initialConnections: [],
            named: named
        )
        await local.load()

        let selection = NativeChatModelSelectionStore(defaults: defaults, synchronize: { true })
        selection.load(local: local)
        try selection.initializeLibrary(profile.library)

        let keyA = profile.key(profile.a)
        try selection.selectNamedModel(connectionID: record.id, modelID: option.id, local: local, chat: keyA)
        try selection.setContextLimit("8192", for: keyA)
        try selection.setOutputAllowance("1024", for: keyA)

        let initNewChat = try selection.prepareNewChat(ownerID: profile.library.ownerID, copying: keyA)
        let threadB = try await profile.library.createThread(initializeSelection: initNewChat)
        let keyB = profile.key(threadB.id)

        let choiceB = try XCTUnwrap(selection.choice(for: keyB))
        XCTAssertEqual(choiceB.connectionID, record.id)
        XCTAssertEqual(choiceB.modelID, "local-test-9b")
        XCTAssertNil(choiceB.manualContextLimit, "New Chat must not copy the open chat's context limit override")
        XCTAssertNil(choiceB.maximumTurnOutputTokens, "New Chat must not copy the open chat's reply reserve override")

        let configB = try selection.configuration(local: local, chat: keyB, refreshNetwork: false)
        XCTAssertEqual(configB.contextCapacity?.limit, 65_536, "New Chat must take the model's context limit")
        XCTAssertEqual(configB.maximumTurnOutputTokens, 4_096, "New Chat must take the model's reply reserve")
    }

    func testLimitResolutionOrderChatThenModelThenServerThenGeneralDefaultThenGuess() async throws {
        let suite = "FusionM83Order-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let profile = try await PerChatSelectionFixture.make(recovery: true)
        defer { profile.remove() }

        let base = "http://127.0.0.1:11434"
        M83CatalogURLProtocol.router.reset([
            base + "/api/tags": (200, Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b"},{"name":"local-test-unloaded","model":"local-test-unloaded"}]}"#.utf8)),
            base + "/api/ps": (200, Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b","context_length":32768}]}"#.utf8)),
        ])

        let loadedOption = NativeNamedModelOption(
            id: "local-test-9b",
            name: "local-test-9b",
            limits: .init(context: 65_536, reply: 4_096)
        )
        let unloadedOption = NativeNamedModelOption(
            id: "local-test-unloaded",
            name: "local-test-unloaded",
            limits: nil
        )
        let record = NativeNamedModelConnection(
            id: UUID(),
            name: "Local Ollama",
            type: .ollama,
            baseURL: base,
            models: [loadedOption, unloadedOption],
            selectedModelID: loadedOption.id
        )
        let named = NativeNamedModelConnectionStore(
            persistence: M83NamedPersistence(.init(records: [record], defaultConnectionID: record.id, defaultModelID: loadedOption.id)),
            vault: M83NamedVault()
        )
        let local = NativeModelConnectionStore(
            preferences: M83MemoryPreferences(),
            catalog: makeCatalogClient(),
            initialConnections: [],
            named: named
        )
        await local.load()
        _ = try await local.discoverNamedModels(id: record.id, type: .ollama, baseURL: base, keyUpdate: .unchanged)

        let selection = NativeChatModelSelectionStore(defaults: defaults, synchronize: { true })
        selection.load(local: local)
        try selection.initializeLibrary(profile.library)

        // General default = 24,576
        try selection.setContextLimit("24576", for: nil)

        let keyA = profile.key(profile.a)
        try selection.selectNamedModel(connectionID: record.id, modelID: loadedOption.id, local: local, chat: keyA)

        // 1. Chat's own limit (48,000) beats model (65,536), server (32,768), general default (24,576), guess (16,384)
        try selection.setContextLimit("48000", for: keyA)
        let c1 = try selection.configuration(local: local, chat: keyA, refreshNetwork: false)
        XCTAssertEqual(c1.contextCapacity?.limit, 48_000, "1. Chat's own limit must win")

        // 2. Model's limit (65,536) beats server (32,768), general default (24,576), guess (16,384)
        try selection.setContextLimit("", for: keyA)
        let c2 = try selection.configuration(local: local, chat: keyA, refreshNetwork: false)
        XCTAssertEqual(c2.contextCapacity?.limit, 65_536, "2. Model's own limit must win over server and default")

        // 3. Server-reported limit (32,768) beats general default (24,576) and guess (16,384)
        let loadedNoManual = NativeNamedModelOption(id: "local-test-9b", name: "local-test-9b", limits: nil)
        try await named.edit(id: record.id, name: record.name, type: record.type, baseURL: record.baseURL,
                             models: [loadedNoManual, unloadedOption])
        _ = try await local.discoverNamedModels(id: record.id, type: .ollama, baseURL: base, keyUpdate: .unchanged)
        let c3 = try selection.configuration(local: local, chat: keyA, refreshNetwork: false)
        XCTAssertEqual(c3.contextCapacity?.limit, 32_768, "3. Server-reported limit must win over general default")
        XCTAssertEqual(c3.contextCapacity?.provenance, .advertised)

        // 4. General default (24,576) beats guess (16,384) when chat, model, and server have no limit
        try selection.selectNamedModel(connectionID: record.id, modelID: unloadedOption.id, local: local, chat: keyA)
        let c4 = try selection.configuration(local: local, chat: keyA, refreshNetwork: false)
        XCTAssertEqual(c4.contextCapacity?.limit, 24_576, "4. General default must win over guess")

        // 5. Guess (16,384) when nothing is set
        try selection.setContextLimit("", for: nil)
        let c5 = try selection.configuration(local: local, chat: keyA, refreshNetwork: false)
        XCTAssertEqual(c5.contextCapacity?.limit, 16_384, "5. Fallback guess must be used when nothing is set")
        XCTAssertEqual(c5.contextCapacity?.provenance, .fallback)
    }

    func testChangingGeneralDefaultOrModelLimitAppliesAtOnceToExistingChatsWithoutOwnLimit() async throws {
        let suite = "FusionM83LiveChange-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let profile = try await PerChatSelectionFixture.make(recovery: true)
        defer { profile.remove() }

        let base = "http://127.0.0.1:11434"
        let option = NativeNamedModelOption(id: "local-test-unloaded", name: "local-test-unloaded", limits: nil)
        let record = NativeNamedModelConnection(
            id: UUID(),
            name: "Local Ollama",
            type: .ollama,
            baseURL: base,
            models: [option],
            selectedModelID: option.id
        )
        let named = NativeNamedModelConnectionStore(
            persistence: M83NamedPersistence(.init(records: [record], defaultConnectionID: record.id, defaultModelID: option.id)),
            vault: M83NamedVault()
        )
        let local = NativeModelConnectionStore(
            preferences: M83MemoryPreferences(),
            catalog: makeCatalogClient(),
            initialConnections: [],
            named: named
        )
        await local.load()

        let selection = NativeChatModelSelectionStore(defaults: defaults, synchronize: { true })
        selection.load(local: local)
        try selection.initializeLibrary(profile.library)

        let keyA = profile.key(profile.a)
        let keyB = profile.key(profile.b)
        try selection.selectNamedModel(connectionID: record.id, modelID: option.id, local: local, chat: keyA)
        try selection.selectNamedModel(connectionID: record.id, modelID: option.id, local: local, chat: keyB)
        try selection.setContextLimit("40960", for: keyB)

        // Changing general default applies at once to existing chat A (no own limit), not chat B (own limit)
        try selection.setContextLimit("24576", for: nil)
        let cfgA1 = try selection.configuration(local: local, chat: keyA, refreshNetwork: false)
        let cfgB1 = try selection.configuration(local: local, chat: keyB, refreshNetwork: false)
        XCTAssertEqual(cfgA1.contextCapacity?.limit, 24_576, "General default change must apply at once to existing chat without its own limit")
        XCTAssertEqual(cfgB1.contextCapacity?.limit, 40_960, "Existing chat with its own limit must keep its own limit")

        // Setting model limit applies at once to chat A (beating general default), not chat B
        let withModelLimit = NativeNamedModelOption(
            id: "local-test-unloaded",
            name: "local-test-unloaded",
            limits: .init(context: 65_536, reply: 4_096)
        )
        try await named.edit(id: record.id, name: record.name, type: record.type, baseURL: record.baseURL,
                             models: [withModelLimit])
        let cfgA2 = try selection.configuration(local: local, chat: keyA, refreshNetwork: false)
        let cfgB2 = try selection.configuration(local: local, chat: keyB, refreshNetwork: false)
        XCTAssertEqual(cfgA2.contextCapacity?.limit, 65_536, "Model limit change must apply at once to existing chat without its own limit")
        XCTAssertEqual(cfgA2.maximumTurnOutputTokens, 4_096)
        XCTAssertEqual(cfgB2.contextCapacity?.limit, 40_960)

        // Saved general default stays saved as the general default across reload
        let reopened = NativeChatModelSelectionStore(defaults: defaults, synchronize: { true })
        reopened.load(local: local)
        XCTAssertEqual(reopened.choice(for: nil)?.manualContextLimit, 24_576,
                       "Saved general default must stay saved as the general default across reload")
    }

    func testGeneralDefaultLimitDoesNotLeakFromAnotherProviderToLocalModel() async throws {
        let suite = "FusionM83CrossProvider-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let profile = try await PerChatSelectionFixture.make(recovery: true)
        defer { profile.remove() }

        let ollamaBase = "http://127.0.0.1:11434"
        let option = NativeNamedModelOption(id: "local-test-unloaded", name: "local-test-unloaded", limits: nil)
        let ollamaRecord = NativeNamedModelConnection(
            id: UUID(),
            name: "Local Ollama",
            type: .ollama,
            baseURL: ollamaBase,
            models: [option],
            selectedModelID: option.id
        )
        let otherBase = "http://127.0.0.1:18081/v1"
        let otherOption = NativeNamedModelOption(id: "other-model", name: "other-model", limits: nil)
        let otherRecord = NativeNamedModelConnection(
            id: UUID(),
            name: "Other API",
            type: .openAICompatible,
            baseURL: otherBase,
            models: [otherOption],
            selectedModelID: otherOption.id
        )
        let named = NativeNamedModelConnectionStore(
            persistence: M83NamedPersistence(.init(records: [ollamaRecord, otherRecord],
                                                   defaultConnectionID: otherRecord.id,
                                                   defaultModelID: otherOption.id)),
            vault: M83NamedVault()
        )
        let local = NativeModelConnectionStore(
            preferences: M83MemoryPreferences(),
            catalog: makeCatalogClient(),
            initialConnections: [],
            named: named
        )
        await local.load()

        let selection = NativeChatModelSelectionStore(defaults: defaults, synchronize: { true })
        selection.load(local: local)
        try selection.initializeLibrary(profile.library)

        // Set a default context limit on the OpenAI-compatible (.custom) default route only.
        try selection.selectNamedModel(connectionID: otherRecord.id, modelID: otherOption.id, local: local, chat: nil)
        try selection.setContextLimit("96000", for: nil)

        // Chat A uses Ollama (.ollama) with no chat limit, no model limit, and no Ollama default.
        let keyA = profile.key(profile.a)
        try selection.selectNamedModel(connectionID: ollamaRecord.id, modelID: option.id, local: local, chat: keyA)
        let cfgA = try selection.configuration(local: local, chat: keyA, refreshNetwork: false)
        XCTAssertEqual(cfgA.contextCapacity?.limit, 16_384,
                       "A limit saved on another provider's default route must not leak into an Ollama chat")
        XCTAssertEqual(cfgA.contextCapacity?.provenance, .fallback)
    }

    func testNewChatDoesNotRestoreSourceChatLimitsFromRememberedConnection() async throws {
        let suite = "FusionM83RememberedLimits-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = try await PerChatSelectionFixture.make(recovery: true)
        defer { profile.remove() }

        let optionA = NativeNamedModelOption(
            id: "local-test-a", name: "Local test A",
            limits: .init(context: 65_536, reply: 4_096)
        )
        let optionB = NativeNamedModelOption(
            id: "local-test-b", name: "Local test B",
            limits: .init(context: 32_768, reply: 2_048)
        )
        let recordA = NativeNamedModelConnection(
            id: UUID(), name: "Connection A", type: .ollama,
            baseURL: "http://127.0.0.1:11434", models: [optionA], selectedModelID: optionA.id
        )
        let recordB = NativeNamedModelConnection(
            id: UUID(), name: "Connection B", type: .ollama,
            baseURL: "http://127.0.0.1:11435", models: [optionB], selectedModelID: optionB.id
        )
        let named = NativeNamedModelConnectionStore(
            persistence: M83NamedPersistence(.init(
                records: [recordA, recordB], defaultConnectionID: recordA.id, defaultModelID: optionA.id
            )),
            vault: M83NamedVault()
        )
        let local = NativeModelConnectionStore(
            preferences: M83MemoryPreferences(), catalog: makeCatalogClient(),
            initialConnections: [], named: named
        )
        await local.load()
        let selection = NativeChatModelSelectionStore(defaults: defaults, synchronize: { true })
        selection.load(local: local)
        try selection.initializeLibrary(profile.library)

        let source = profile.key(profile.a)
        try selection.selectNamedModel(connectionID: recordA.id, modelID: optionA.id, local: local, chat: source)
        try selection.setContextLimit("8192", for: source)
        try selection.setOutputAllowance("1024", for: source)
        // Both connections share the .ollama choice slot. Switching stores A in lastNamedChoices.
        try selection.selectNamedModel(connectionID: recordB.id, modelID: optionB.id, local: local, chat: source)

        let initialize = try selection.prepareNewChat(ownerID: profile.library.ownerID, copying: source)
        let newThread = try await profile.library.createThread(initializeSelection: initialize)
        let destination = profile.key(newThread.id)
        XCTAssertEqual(selection.choice(for: destination)?.connectionID, recordB.id)

        // Connection selection restores the remembered model, but must not restore source-chat limits.
        try selection.selectNamedConnection(recordA.id, local: local, chat: destination)
        let destinationChoice = try XCTUnwrap(selection.choice(for: destination))
        XCTAssertEqual(destinationChoice.connectionID, recordA.id)
        XCTAssertEqual(destinationChoice.modelID, optionA.id)
        XCTAssertNil(destinationChoice.manualContextLimit, "New Chat must strip limits from remembered connections too")
        XCTAssertNil(destinationChoice.maximumTurnOutputTokens, "New Chat must strip remembered reply overrides too")
        let resolved = try selection.configuration(local: local, chat: destination, refreshNetwork: false)
        XCTAssertEqual(resolved.contextCapacity?.limit, 65_536, "The new chat must inherit A's model limit")
        XCTAssertEqual(resolved.maximumTurnOutputTokens, 4_096, "The new chat must inherit A's model reply reserve")

        // Clearing copied overrides must not mutate the original chat's remembered settings.
        try selection.selectNamedConnection(recordA.id, local: local, chat: source)
        XCTAssertEqual(selection.choice(for: source)?.manualContextLimit, 8_192)
        XCTAssertEqual(selection.choice(for: source)?.maximumTurnOutputTokens, 1_024)
    }
}

import Foundation
import Observation
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatMemoryConfigurationObservationTests: XCTestCase {
    func testConfigurationObservationInvalidatesBeforeKeyOnlySaveSuspends() async throws {
        let events = ConfigurationObservationCounter()
        let vaultEntry = expectation(description: "save reaches suspended vault load")
        let vault = ConfigurationObservationVault(observationCounter: events) {
            vaultEntry.fulfill()
        }
        let store = NativeModelConnectionStore(
            preferences: ConfigurationObservationPreferences(), vault: vault
        )
        let endpoint = "http://127.0.0.1:31031/v1"
        await store.load()
        try await store.save(
            kind: .litellm, baseURL: endpoint, modelID: "fixture-model",
            apiKeyUpdate: .replace("synthetic-old-key")
        )
        let before = try store.configuration()

        var invalidations = 0
        withObservationTracking {
            _ = try? store.configuration()
        } onChange: {
            MainActor.assumeIsolated {
                invalidations += 1
                events.increment()
            }
        }

        await vault.suspendNextLoad()
        let save: Task<Void, Error> = Task { @MainActor in
            try await store.save(
                kind: .litellm, baseURL: endpoint, modelID: "fixture-model",
                apiKeyUpdate: .replace("synthetic-new-key")
            )
        }
        defer {
            Task { @MainActor in
                await vault.resumeLoad()
                _ = try? await save.value
            }
        }
        await fulfillment(of: [vaultEntry], timeout: 3)

        let invalidationsAtSuspension = await vault.invalidationsWhenSuspended
        XCTAssertEqual(invalidations, 1,
                       "Configuration readers must invalidate before save awaits credential I/O")
        XCTAssertEqual(invalidationsAtSuspension, 1,
                       "The observation callback must already have fired when the vault operation begins")
        XCTAssertThrowsError(try store.configuration()) {
            XCTAssertEqual($0 as? NativeModelConnectionError, .busy)
        }
        await vault.resumeLoad()
        try await save.value

        let after = try store.configuration()
        XCTAssertEqual(after.provider, before.provider,
                       "The save changes only the key, not the selected endpoint or model")
        XCTAssertEqual(after.apiKey, "synthetic-new-key")
    }

    func testConfigurationObservationInvalidatesForUnicodeEquivalentModelWireBytes() async throws {
        let store = NativeModelConnectionStore(
            preferences: ConfigurationObservationPreferences(), vault: ConfigurationObservationVault()
        )
        let nfcBytes: [UInt8] = [0x43, 0x61, 0x66, 0xC3, 0xA9]
        let nfdBytes: [UInt8] = [0x43, 0x61, 0x66, 0x65, 0xCC, 0x81]
        let nfc = String(decoding: nfcBytes, as: UTF8.self)
        let nfd = String(decoding: nfdBytes, as: UTF8.self)
        XCTAssertEqual(nfc, nfd)
        XCTAssertEqual(Array(nfc.utf8), nfcBytes)
        XCTAssertEqual(Array(nfd.utf8), nfdBytes)

        await store.load()
        try await store.selectModel(nfc, for: .ollama)
        let before = try store.configuration(for: .ollama)

        var invalidations = 0
        withObservationTracking {
            _ = try? store.configuration(for: .ollama)
        } onChange: {
            MainActor.assumeIsolated { invalidations += 1 }
        }

        try await store.selectModel(nfd, for: .ollama)

        XCTAssertEqual(invalidations, 1,
                       "Equal Swift strings with changed wire bytes must still invalidate configuration readers")
        let after = try store.configuration(for: .ollama)
        XCTAssertEqual(before.provider.modelId, after.provider.modelId)
        XCTAssertEqual(Array(before.provider.modelId.utf8), nfcBytes)
        XCTAssertEqual(Array(after.provider.modelId.utf8), nfcBytes,
                       "A canonically equal selection keeps the existing stored model bytes")
    }

    func testWorkspaceConfigurationObservationInvalidatesWhenEqualConnectionIsRebound() async throws {
        let first = NativeModelConnectionStore(
            preferences: ConfigurationObservationPreferences(), vault: ConfigurationObservationVault()
        )
        let replacement = NativeModelConnectionStore(
            preferences: ConfigurationObservationPreferences(), vault: ConfigurationObservationVault()
        )
        await first.load()
        await replacement.load()
        let workspace = WorkspaceStore()
        workspace.bindModelConnections(first)
        let before = try workspace.currentChatConfiguration()

        var invalidations = 0
        withObservationTracking {
            _ = try? workspace.currentChatConfiguration()
        } onChange: {
            MainActor.assumeIsolated { invalidations += 1 }
        }

        workspace.bindModelConnections(replacement)

        XCTAssertEqual(invalidations, 1,
                       "Replacing the configuration closure must invalidate current chat configuration readers")
        let after = try workspace.currentChatConfiguration()
        XCTAssertEqual(after.provider, before.provider)
        XCTAssertEqual(after.apiKey, before.apiKey,
                       "Both stores intentionally resolve the same configuration; binding identity still changed")
    }
}

@MainActor
private final class ConfigurationObservationPreferences: NativeModelPreferences {
    private var value: Data?

    func read() throws -> Data? { value }
    func write(_ value: Data) throws { self.value = value }
}

private actor ConfigurationObservationVault: NativeModelCredentialVault {
    private let observationCounter: ConfigurationObservationCounter?
    private let onLoadSuspended: @MainActor @Sendable () -> Void
    private var values: [String: String?] = [:]
    private var suspendNext = false
    private var didSuspend = false
    private(set) var invalidationsWhenSuspended: Int?
    private var resumeContinuation: CheckedContinuation<Void, Never>?

    init(observationCounter: ConfigurationObservationCounter? = nil,
         onLoadSuspended: @escaping @MainActor @Sendable () -> Void = {}) {
        self.observationCounter = observationCounter
        self.onLoadSuspended = onLoadSuspended
    }

    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? {
        if suspendNext {
            suspendNext = false
            await withCheckedContinuation { continuation in
                resumeContinuation = continuation
                didSuspend = true
                invalidationsWhenSuspended = observationCounter?.value
                let onLoadSuspended = self.onLoadSuspended
                Task { @MainActor in onLoadSuspended() }
            }
        }
        return values[key(kind: kind, endpoint: endpoint)] ?? nil
    }

    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {
        values[key(kind: kind, endpoint: endpoint)] = value
    }

    func suspendNextLoad() {
        precondition(!suspendNext && !didSuspend && resumeContinuation == nil)
        suspendNext = true
    }

    func resumeLoad() {
        resumeContinuation?.resume()
        resumeContinuation = nil
        didSuspend = false
    }

    private func key(kind: NativeLocalProviderKind, endpoint: String) -> String {
        kind.rawValue + "\u{0}" + endpoint
    }
}

private final class ConfigurationObservationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func increment() {
        lock.lock()
        storage += 1
        lock.unlock()
    }
}

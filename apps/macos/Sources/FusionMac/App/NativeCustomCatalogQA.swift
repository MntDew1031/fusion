#if FUSION_CUSTOM_CATALOG_QA_PROFILE
import Foundation

/// This composition exercises the production catalog and preflight without a provider runtime.
@MainActor enum NativeCustomCatalogQA {
    nonisolated static func validEndpoint(_ endpoint: String) -> Bool {
        guard let components = URLComponents(string: endpoint),
              let port = components.port, (1...65_535).contains(port) else { return false }
        return endpoint == "http://127.0.0.1:\(port)/v1"
    }

    nonisolated static func admit(kind: NativeLocalProviderKind, endpoint: String, pinned: String) throws {
        guard kind == .custom, validEndpoint(pinned), endpoint == pinned else { throw NativeModelConnectionError.customCatalogQAOnly }
    }

    static func modelStore(endpoint: String, defaults: UserDefaults,
                           catalog: any NativeModelCatalog = NativeModelCatalogClient()) -> NativeModelConnectionStore {
        NativeModelConnectionStore(preferences: Preferences(defaults: defaults, endpoint: endpoint),
            vault: MemoryCredentials(endpoint: endpoint), catalog: catalog,
            contextProbe: NativeModelContextProbe(transport: NativeQAProfile.DeniedHTTP()),
            initialConnections: [],
            admitConnection: { kind, requested in try admit(kind: kind, endpoint: requested, pinned: endpoint) })
    }

    struct Preferences: NativeModelPreferences {
        let defaults: UserDefaults
        let endpoint: String
        private struct Saved: Codable {
            let version: Int
            let selectedKind: NativeLocalProviderKind
            let connections: [NativeModelConnection]
        }
        func read() throws -> Data? {
            let value = try UserDefaultsNativeModelPreferences(defaults: defaults).read()
            if let value { try validate(value) }
            return value
        }
        func write(_ value: Data) throws {
            try validate(value)
            UserDefaultsNativeModelPreferences(defaults: defaults).write(value)
        }
        private func validate(_ value: Data) throws {
            guard value.count <= 16_384 else { throw NativeModelConnectionError.customCatalogQAOnly }
            let saved = try JSONDecoder().decode(Saved.self, from: value)
            guard saved.version == 1, saved.selectedKind == .custom, saved.connections.count == 1,
                  let connection = saved.connections.first,
                  NativeModelEndpoint.validModelID(connection.modelID) else { throw NativeModelConnectionError.customCatalogQAOnly }
            try admit(kind: connection.kind, endpoint: connection.baseURL, pinned: endpoint)
        }
    }

    actor MemoryCredentials: NativeModelCredentialVault {
        let endpoint: String
        private var value: String?
        init(endpoint: String) { self.endpoint = endpoint }
        func load(kind: NativeLocalProviderKind, endpoint: String) throws -> String? {
            try admit(kind: kind, endpoint: endpoint, pinned: self.endpoint)
            return value
        }
        func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) throws {
            try admit(kind: kind, endpoint: endpoint, pinned: self.endpoint)
            if let value, !NativeModelEndpoint.validAPIKey(value) { throw NativeModelConnectionError.invalidKey }
            self.value = value
        }
    }

    struct DeniedRuntime: NativeChatRuntime {
        func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
            AsyncThrowingStream { $0.finish(throwing: NativeModelConnectionError.customCatalogQAOnly) }
        }
        func cancel(requestID: String) async { }
        func cleanup(requestID: String, mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState { .settled }
    }

    static func installSandbox() {
        _ = NativeQAProfile.configuration
        guard let url = Bundle.main.url(forResource: "CustomCatalog", withExtension: "sb"),
              let policy = try? String(contentsOf: url, encoding: .utf8) else {
            fatalError("Custom catalog QA requires its signed isolation policy.")
        }
        var error: UnsafeMutablePointer<CChar>?
        let result = policy.withCString { fusionCustomCatalogSandboxInit($0, 0, &error) }
        if let error { fusionCustomCatalogSandboxFree(error) }
        guard result == 0 else { fatalError("Custom catalog QA could not apply its isolation policy.") }
    }
}

@_silgen_name("sandbox_init")
private func fusionCustomCatalogSandboxInit(_ profile: UnsafePointer<CChar>, _ flags: UInt64,
    _ error: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32
@_silgen_name("sandbox_free_error")
private func fusionCustomCatalogSandboxFree(_ error: UnsafeMutablePointer<CChar>)
#endif

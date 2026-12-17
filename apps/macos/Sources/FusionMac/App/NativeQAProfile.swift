#if FUSION_RENDER328_QA_PROFILE && !FUSION_FAKE_MODEL_QA_PROFILE
#error("Render328 requires the private fake-model QA composition.")
#endif
#if FUSION_CHATSTORE_69E_QA_PROFILE && (!FUSION_FAKE_MODEL_QA_PROFILE || FUSION_RENDER328_QA_PROFILE)
#error("Chatstore69E requires its separate private fake-model QA composition.")
#endif
#if FUSION_SSH_RECONNECT_QA_PROFILE && !FUSION_CHATSTORE_69E_QA_PROFILE
#error("SSH reconnect QA requires the private chatstore QA composition.")
#endif
#if FUSION_OFFLINE_QA_PROFILE && (!FUSION_QA_PROFILE || FUSION_VISUAL_QA_PROFILE)
#error("Offline workflow QA requires a private nonvisual QA composition.")
#endif
#if FUSION_FAKE_MODEL_QA_PROFILE && (!FUSION_QA_PROFILE || FUSION_OFFLINE_QA_PROFILE || FUSION_VISUAL_QA_PROFILE || FUSION_CHATGPT_CATALOG_QA)
#error("Fake model QA requires the ordinary private QA composition.")
#endif
#if FUSION_CUSTOM_CATALOG_QA_PROFILE && (!FUSION_QA_PROFILE || FUSION_OFFLINE_QA_PROFILE || FUSION_VISUAL_QA_PROFILE || FUSION_CHATGPT_CATALOG_QA || FUSION_FAKE_MODEL_QA_PROFILE)
#error("Custom catalog QA requires the ordinary private QA composition.")
#endif
#if FUSION_QA_DEVICE_LINK && (!FUSION_QA_PROFILE || !DEBUG || FUSION_RELEASE_BUILD || FUSION_VISUAL_QA_PROFILE || FUSION_OFFLINE_QA_PROFILE || FUSION_FAKE_MODEL_QA_PROFILE || FUSION_CUSTOM_CATALOG_QA_PROFILE || FUSION_CHATGPT_CATALOG_QA)
#error("Device-link QA requires its dedicated private QA composition.")
#endif
#if FUSION_QA_PROFILE
import Darwin
import Foundation
import FusionCore

/// A compile-only chat acceptance composition. Broader workspace features are
/// outside this harness; this is not a whole-app sandbox.
@MainActor enum NativeQAProfile {
#if FUSION_QA_DEVICE_LINK
    nonisolated static let modelID = "fusion-xd1r-device-link-model"
#elseif FUSION_OFFLINE_QA_PROFILE
    nonisolated static let modelID = "fusion-offline-fixture"
#elseif FUSION_RENDER328_QA_PROFILE
    nonisolated static let modelID = "fusion-render328-fixture"
#elseif FUSION_FAKE_MODEL_QA_PROFILE
    nonisolated static let modelID = "fusion-browser308-fixture"
#elseif FUSION_VISUAL_QA_PROFILE
    nonisolated static let modelID = ProcessInfo.processInfo.environment["FUSION_QA_78A_SCREEN"] == nil
        ? "SP-qwen3.8:27b" : "local-example"
#else
    nonisolated static let modelID = "SP-qwen3.8:27b"
#endif
    nonisolated static let providerKind: NativeLocalProviderKind = .custom
    struct Disabled: LocalizedError {
        var errorDescription: String? { "This connection is disabled in Fusion Chat QA." }
    }
    enum InvalidLayout: Error { case metadata, identity, directory, endpoint }

    struct Configuration: Sendable {
        let candidateID: String
        let root: URL
        let endpoint: String
#if FUSION_SSH_RECONNECT_QA_PROFILE
        let sshFixturePort: Int
#endif

        static func validated(bundleURL: URL, bundleIdentifier: String, metadataURL: URL) throws -> Self {
            guard metadataURL.path == bundleURL.appendingPathComponent("Contents/Resources/QAProfile.plist").path,
                  try physicalPath(metadataURL.path) == metadataURL.path else { throw InvalidLayout.metadata }
            let descriptor = open(metadataURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard descriptor >= 0 else { throw InvalidLayout.metadata }
            defer { close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o022 == 0,
                  info.st_size > 0, info.st_size <= 8_192 else { throw InvalidLayout.metadata }
            var bytes = [UInt8](repeating: 0, count: 8_193)
            var count = 0
            while count < bytes.count {
                let remaining = bytes.count - count
                let amount = bytes.withUnsafeMutableBytes {
                    Darwin.read(descriptor, $0.baseAddress!.advanced(by: count), remaining)
                }
                if amount < 0, errno == EINTR { continue }
                guard amount >= 0 else { throw InvalidLayout.metadata }
                if amount == 0 { break }
                count += amount
            }
            var keys = Set(["candidateID", "appRootPath", "endpoint"])
#if FUSION_SSH_RECONNECT_QA_PROFILE
            keys.insert("sshFixturePort")
#endif
            guard count > 0, count <= 8_192,
                  let values = try PropertyListSerialization.propertyList(from: Data(bytes.prefix(count)), format: nil) as? [String: String],
                  Set(values.keys) == keys,
                  let id = values["candidateID"], UUID(uuidString: id)?.uuidString == id,
                  bundleIdentifier == "com.obsidian-raven.fusion.mac.qa." + id.lowercased(),
                  let path = values["appRootPath"], let endpoint = values["endpoint"] else { throw InvalidLayout.identity }
            let parent = bundleURL.deletingLastPathComponent()
            let root = URL(fileURLWithPath: path, isDirectory: true)
            guard bundleURL.lastPathComponent == "Fusion Chat QA.app",
                  parent.lastPathComponent == "FusionQAProfile-" + id,
                  path == parent.appendingPathComponent("data", isDirectory: true).path else { throw InvalidLayout.directory }
            try validateDirectory(bundleURL, privateMode: false)
            try validateDirectory(parent, privateMode: true)
            try validateDirectory(root, privateMode: true)
            guard try NativeModelEndpoint.canonicalBaseURL(endpoint, kind: .custom) == endpoint else { throw InvalidLayout.endpoint }
#if FUSION_CUSTOM_CATALOG_QA_PROFILE
            guard NativeCustomCatalogQA.validEndpoint(endpoint) else { throw InvalidLayout.endpoint }
#endif
#if FUSION_SSH_RECONNECT_QA_PROFILE
            guard let text = values["sshFixturePort"], let port = Int(text),
                  (1024...65535).contains(port), String(port) == text else { throw InvalidLayout.endpoint }
            return Self(candidateID: id, root: root, endpoint: endpoint, sshFixturePort: port)
#else
            return Self(candidateID: id, root: root, endpoint: endpoint)
#endif
        }

        private static func physicalPath(_ path: String) throws -> String {
            guard let physical = realpath(path, nil) else { throw InvalidLayout.directory }
            defer { free(physical) }
            return String(cString: physical)
        }
        private static func validateDirectory(_ url: URL, privateMode: Bool) throws {
            var info = stat()
            guard try physicalPath(url.path) == url.path,
                  lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == getuid(), info.st_mode & 0o022 == 0,
                  !privateMode || info.st_mode & 0o7777 == 0o700 else { throw InvalidLayout.directory }
        }
    }

    nonisolated static let configuration: Configuration = {
        let bundle = Bundle.main
        guard let identifier = bundle.bundleIdentifier,
              let metadata = bundle.url(forResource: "QAProfile", withExtension: "plist"),
              let configuration = try? Configuration.validated(bundleURL: bundle.bundleURL,
                  bundleIdentifier: identifier, metadataURL: metadata) else {
            preconditionFailure("Fusion Chat QA requires its own signed bundle and private profile layout.")
        }
#if FUSION_QA_DEVICE_LINK
        let environment = ProcessInfo.processInfo.environment
        guard configuration.endpoint == "http://127.0.0.1:1/v1",
              environment["HOME"] == configuration.root.path,
              environment["CFFIXED_USER_HOME"] == configuration.root.path else {
            preconditionFailure("Device-link QA requires its inert model endpoint and private process home.")
        }
#elseif FUSION_OFFLINE_QA_PROFILE
        guard configuration.endpoint == "http://127.0.0.1:1/v1" else {
            preconditionFailure("Offline QA requires its inert fixture route.")
        }
#elseif FUSION_RENDER328_QA_PROFILE
        guard configuration.endpoint == "http://127.0.0.1:1/v1" else {
            preconditionFailure("Render328 QA requires its inert loopback endpoint.")
        }
#elseif FUSION_FAKE_MODEL_QA_PROFILE
        guard let url = URLComponents(string: configuration.endpoint), url.scheme == "http",
              url.host == "127.0.0.1", url.port != nil else {
            preconditionFailure("Fake model QA requires an explicit loopback fixture port.")
        }
#if FUSION_CHATSTORE_69E_QA_PROFILE
        guard configuration.endpoint == "http://127.0.0.1:1/v1" else {
            preconditionFailure("Chatstore69E QA requires its inert endpoint.")
        }
#endif
#endif
        return configuration
    }()

#if FUSION_CHATSTORE_69E_QA_PROFILE
    static let chatstoreInterruption: NativeChatStore69EQA.Interruption? = {
        guard let value = ProcessInfo.processInfo.environment["FUSION_CHATSTORE_QA_CUT"] else { return nil }
        guard let stage = NativeChatStore69EQA.Interruption.Stage(rawValue: value) else {
            preconditionFailure("Unknown Chatstore69E interruption stage.")
        }
        return .init(candidateID: configuration.candidateID, stage: stage)
    }()

    static func isChatstoreFixtureProject(_ selection: ProjectSelectionContext?) -> Bool {
        guard let selection else { return false }
        let directory = configuration.root.appendingPathComponent(NativeChatStore69EQA.projectDirectory)
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700,
              let fixture = try? ProjectDescriptorIdentity(metadata: info) else { return false }
        return selection.rootIdentity == fixture.fileIdentity
    }

    static func chatstoreTerminal() -> WorkspaceTerminalStore {
        let root = configuration.root
        let project = root.appendingPathComponent(NativeChatStore69EQA.projectDirectory, isDirectory: true)
        let homes = root.appendingPathComponent("terminal-homes", isDirectory: true)
        return WorkspaceTerminalStore(resolveHelper: { try BundledNativeHelperLocator.locateChatstoreQATerminal() },
            launcher: { helper, directory, identity, expectedRootIdentity in
                guard directory.resolvingSymlinksInPath().path == project.resolvingSymlinksInPath().path else {
                    throw Disabled()
                }
                return try await NativeTerminalSession.launch(helper: helper,
                                                              directory: expectedRootIdentity == nil ? project : directory,
                                                              identity: identity,
                                                              homeRoot: homes, expectedRootIdentity: expectedRootIdentity)
            })
    }
#endif

#if FUSION_VISUAL_QA_PROFILE
    /// Development preview only. Fail before any stores exist if confinement fails.
    static func installVisualSandbox() {
        _ = configuration // Validate this bundle's private profile first.
        guard let url = Bundle.main.url(forResource: "VisualPreview", withExtension: "sb"),
              let policy = try? String(contentsOf: url, encoding: .utf8) else {
            fatalError("Visual QA requires its signed isolation policy.")
        }
        var error: UnsafeMutablePointer<CChar>?
        let result = policy.withCString { fusionVisualSandboxInit($0, 0, &error) }
        if let error { fusionVisualSandboxFree(error) }
        guard result == 0 else { fatalError("Visual QA could not apply its isolation policy.") }
    }
#endif

    static func device() -> NativeDeviceServices {
        let root = configuration.root
        let grants = ProjectGrantStorage(rootURL: root.appendingPathComponent("projects"), budget: ProjectResourceBudget())
        let profile = NativeDeviceProfileStore(rootURL: root, projectStorage: grants)
#if FUSION_CHATSTORE_69E_QA_PROFILE
        let cut = chatstoreInterruption
        let factory: NativeDeviceServices.ChatServiceFactory = { owner in
            let service = NativeChatLibraryService(ownerID: owner, profile: profile,
                storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner, appendCheckpoint: { phase, transaction in
                    try cut?.observeAppend(phase, transaction)
                }))
            service.bindLocalCitationStore(appRoot: root)
            return service
        }
#if FUSION_SSH_RECONNECT_QA_PROFILE
        return NativeDeviceServices(rootURL: root, projectStorage: grants, profileStore: profile,
            chatServiceFactory: factory, sshPTYRecords: .live)
#else
        return NativeDeviceServices(rootURL: root, projectStorage: grants, profileStore: profile,
            chatServiceFactory: factory)
#endif
#else
        return NativeDeviceServices(rootURL: root, projectStorage: grants, profileStore: profile)
#endif
    }

    static func connection() -> NativeConnectionStore {
#if FUSION_QA_DEVICE_LINK
        return NativeConnectionStore(client: URLSessionNativeAuthClient(transport: DeniedHTTP()),
            handshakeClient: URLSessionNativeHostedHandshakeClient(transport: DeniedHTTP()),
            vault: KeychainNativeCredentialVault(backend: EmptyKeys()),
            metadata: NativeAccountMetadataStore(rootURL: configuration.root.appendingPathComponent("accounts")),
            browser: DeniedBrowser(), diagnosticLog: { _ in })
#else
        if let fixture = NativeChatSyncLoopbackQA.connection() { return fixture }
        return NativeConnectionStore(client: URLSessionNativeAuthClient(transport: DeniedHTTP()),
            vault: KeychainNativeCredentialVault(backend: EmptyKeys()),
            metadata: NativeAccountMetadataStore(rootURL: configuration.root.appendingPathComponent("accounts")),
            browser: DeniedBrowser())
#endif
    }
    static func models() -> NativeModelConnectionStore {
#if FUSION_CUSTOM_CATALOG_QA_PROFILE
        return NativeCustomCatalogQA.modelStore(endpoint: configuration.endpoint, defaults: .standard)
#else
        modelStore(endpoint: configuration.endpoint, defaults: .standard)
#endif
    }
    static func modelStore(endpoint: String, defaults: UserDefaults) -> NativeModelConnectionStore {
        NativeModelConnectionStore(preferences: Preferences(defaults: defaults, endpoint: endpoint),
            vault: KeychainNativeModelCredentialVault(backend: EmptyKeys()), catalog: FixedCatalog(endpoint: endpoint),
            contextProbe: NativeModelContextProbe(transport: DeniedHTTP()))
    }

    /// Seed before readiness, preserving malformed existing bytes for diagnosis.
    /// The QA connection cannot be repointed to another provider/model in Settings.
    struct Preferences: NativeModelPreferences {
        let defaults: UserDefaults
        let endpoint: String
        private struct Saved: Codable {
            let version: Int
            let selectedKind: NativeLocalProviderKind
            let connections: [NativeModelConnection]
        }
        private var expected: NativeModelConnection { .init(kind: providerKind, baseURL: endpoint, modelID: modelID) }
        func read() throws -> Data? {
            let storage = UserDefaultsNativeModelPreferences(defaults: defaults)
            if let existing = try storage.read() {
                try validate(existing)
                return existing
            }
            let seed = try JSONEncoder().encode(Saved(version: 1, selectedKind: providerKind, connections: [expected]))
            try write(seed)
            return seed
        }
        func write(_ value: Data) throws {
            try validate(value)
            UserDefaultsNativeModelPreferences(defaults: defaults).write(value)
        }
        private func validate(_ data: Data) throws {
            guard data.count <= 16_384 else { throw Disabled() }
            let saved = try JSONDecoder().decode(Saved.self, from: data)
            guard saved.version == 1, saved.selectedKind == providerKind, saved.connections == [expected] else { throw Disabled() }
        }
    }
    struct EmptyKeys: NativeKeychainBackend {
        func read(account: String) throws -> Data? { nil }
        func write(_ data: Data, account: String) throws { throw Disabled() }
        func remove(account: String) throws { throw Disabled() }
    }
    struct DeniedHTTP: NativeHTTPTransport {
        func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult { throw Disabled() }
    }
    final class DeniedBrowser: NativeBrowserAuthenticating {
        func authenticate(at url: URL, callbackScheme: String) async throws -> URL { throw Disabled() }
        func cancel() { }
    }
    struct FixedCatalog: NativeModelCatalog {
        let endpoint: String
        func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] {
            guard kind == providerKind, baseURL == endpoint, apiKey == nil else {
                throw Disabled()
            }
#if FUSION_OFFLINE_QA_PROFILE
            // UI metadata only: the offline runtime still rejects this alternate.
            return [modelID, "fusion-offline-ui-only-alternate"]
#else
            return [modelID]
#endif
        }
    }
}
#endif

#if FUSION_VISUAL_QA_PROFILE
@_silgen_name("sandbox_init")
private func fusionVisualSandboxInit(_ profile: UnsafePointer<CChar>, _ flags: UInt64,
                                    _ error: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32
@_silgen_name("sandbox_free_error")
private func fusionVisualSandboxFree(_ error: UnsafeMutablePointer<CChar>)
#endif

#if FUSION_CHATGPT_CATALOG_QA && (!FUSION_QA_PROFILE || FUSION_VISUAL_QA_PROFILE || FUSION_OFFLINE_QA_PROFILE)
#error("ChatGPT catalog QA requires its own private QA composition.")
#endif
#if FUSION_CHATGPT_CATALOG_QA
import AppKit
import SwiftUI

/// Uses the existing private-profile validator before constructing any account owner.
@MainActor struct NativeChatGPTCatalogQAProfile {
    let rootURL: URL
    let keychain: SystemNativeChatGPTKeychainBackend

    init(bundleURL: URL, bundleIdentifier: String, metadataURL: URL) throws {
        let configuration = try NativeQAProfile.Configuration.validated(bundleURL: bundleURL,
            bundleIdentifier: bundleIdentifier, metadataURL: metadataURL)
        guard configuration.endpoint == "http://127.0.0.1:1/v1" else {
            throw NativeQAProfile.InvalidLayout.metadata
        }
        rootURL = configuration.root.appendingPathComponent("Subscriptions/ChatGPT", isDirectory: true)
        keychain = try SystemNativeChatGPTKeychainBackend(catalogQACandidateID: configuration.candidateID)
    }

    static func backend(_ services: NativeChatGPTConnectionServices) -> NativeChatGPTConnectionStore.Backend {
        .init(snapshot: { try await services.snapshot() }, create: { try await services.createRegistration() },
            account: { host, id, permit in
                NativeChatGPTCatalogQAAccount(try await services.makeAccount(expectedHostID: host,
                    registrationID: id, allowNew: permit))
            }, signOut: { try await services.signOut(expectedHostID: $0, registrationID: $1) },
            retryPermit: { try services.retryAuthorizationPermit(expectedHostID: $0, registrationID: $1, after: $2) })
    }
}

@MainActor struct NativeChatGPTCatalogQAApp: App {
    @NSApplicationDelegateAdaptor(NativeApplicationDelegate.self) private var applicationDelegate
    @State private var connections: NativeChatGPTConnectionStore

    init() {
        let bundle = Bundle.main
        guard let identifier = bundle.bundleIdentifier,
              let metadata = bundle.url(forResource: "QAProfile", withExtension: "plist"),
              let profile = try? NativeChatGPTCatalogQAProfile(bundleURL: bundle.bundleURL,
                  bundleIdentifier: identifier, metadataURL: metadata) else {
            preconditionFailure("ChatGPT catalog QA requires its signed private profile.")
        }
        let services = NativeChatGPTConnectionServices(rootURL: profile.rootURL,
            transport: CookieFreeNativeHTTPTransport(), vault: NativeChatGPTCredentialVault(backend: profile.keychain))
        _connections = State(initialValue: NativeChatGPTConnectionStore(
            backend: NativeChatGPTCatalogQAProfile.backend(services), openBrowser: { NSWorkspace.shared.open($0) }))
    }

    var body: some Scene {
        Window("Fusion ChatGPT Catalog QA", id: "chatgpt-catalog") {
            Form { NativeChatGPTSettingsSection(connections: connections) }
                .formStyle(.grouped)
                .frame(minWidth: 480, minHeight: 400)
                .task {
                    applicationDelegate.bindChatGPTConnections(connections)
                    connections.restoreOnce()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    connections.subscription?.refreshModelsIfStale()
                }
        }
        .defaultSize(width: 560, height: 500)
    }
}

/// Protocol defaults refuse every text/workspace entry point before an inference owner can be created.
struct NativeChatGPTCatalogQAAccount: NativeCodexAccountConnecting {
    private let account: any NativeCodexAccountConnecting
    init(_ account: any NativeCodexAccountConnecting) { self.account = account }
    func prepare() async throws { try await account.prepare() }
    func events() async -> AsyncStream<NativeCodexAccountEvent> { await account.events() }
    func readAccount() async throws -> NativeCodexAccountSummary? { try await account.readAccount() }
    func login() async throws -> NativeCodexLoginChallenge { try await account.login() }
    func cancelLogin(id: String) async { await account.cancelLogin(id: id) }
    func markLoginTimedOut(id: String) async { await account.markLoginTimedOut(id: id) }
    func models() async throws -> [NativeCodexModel] { try await account.models() }
    func disconnect() async -> Bool { await account.disconnectState() == .settled }
    var cleanupState: NativeRuntimeCleanupState { get async { await account.cleanupState } }
    func disconnectState() async -> NativeRuntimeCleanupState { await account.disconnectState() }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { await account.observeDisconnectCleanup() }
}
#endif

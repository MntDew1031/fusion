import Darwin
import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeSubscriptionMutationCapabilityTests: XCTestCase {
    func testStoreIntersectsConnectedReadMutationAndCommandCapabilitiesAndRevokesOnQuit() async throws {
        for (reads, mutations, commands) in [
            (false, false, false), (true, false, false), (false, true, false), (true, true, false),
            (false, false, true), (true, false, true), (false, true, true), (true, true, true)
        ] {
            let client = CapabilityAccount(reads: reads, mutations: mutations, commands: commands)
            let store = NativeCodexSubscriptionStore(factory: { client }, openBrowser: { _ in
                XCTFail("Saved account restoration must not open authentication"); return false
            })
            XCTAssertFalse(store.workspaceMutationsAvailable)
            XCTAssertFalse(store.workspaceCommandsAvailable)
            store.reconnectSavedAccount()
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !store.isConnected && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(store.isConnected)
            XCTAssertEqual(store.workspaceReadsAvailable, reads)
            XCTAssertEqual(store.workspaceMutationsAvailable, reads && mutations)
            XCTAssertEqual(store.workspaceCommandsAvailable, reads && mutations && commands)
            let quit = try XCTUnwrap(store.prepareForNativeQuit())
            XCTAssertTrue(quit.freeze())
            XCTAssertFalse(store.workspaceReadsAvailable)
            XCTAssertFalse(store.workspaceMutationsAvailable)
            XCTAssertFalse(store.workspaceCommandsAvailable)
            let drained = await quit.drain()
            XCTAssertTrue(drained)
            XCTAssertFalse(store.workspaceMutationsAvailable)
            XCTAssertFalse(store.workspaceCommandsAvailable)
            quit.cancel()
            await store.disconnect()
        }
    }

    func testCapturedMutationAndCommandCapabilitiesRequireProviderAndPrerequisites() {
        for kind in [NativeLocalProviderKind.codex, .claude, .litellm] {
            for reads in [false, true] {
                for mutations in [false, true] {
                    let provider = NativeLocalModelProvider(kind: kind, providerId: kind.rawValue,
                        modelId: "fixture", baseUrl: "")
                    let configuration = NativeModelConfiguration(provider: provider,
                        supportsSubscriptionWorkspaceReads: reads,
                        supportsSubscriptionWorkspaceMutations: mutations,
                        supportsSubscriptionWorkspaceCommands: true)
                    XCTAssertEqual(configuration.supportsSubscriptionWorkspaceReads,
                        (kind == .codex || kind == .claude) && reads)
                    XCTAssertEqual(configuration.supportsSubscriptionWorkspaceMutations,
                        (kind == .codex || kind == .claude) && reads && mutations)
                    XCTAssertEqual(configuration.supportsSubscriptionWorkspaceCommands,
                        (kind == .codex || kind == .claude) && reads && mutations)
                }
            }
        }
    }

    func testProtocolDefaultsAndCodexClientSnapshotNeverInferCommands() {
        let unsupported: any NativeCodexAccountConnecting = DefaultCapabilityAccount()
        XCTAssertFalse(unsupported.supportsWorkspaceReads)
        XCTAssertFalse(unsupported.supportsWorkspaceMutations)
        XCTAssertFalse(unsupported.supportsWorkspaceCommands)

        for (capability, mutations, commands) in [
            (NativeSubscriptionWorkspaceCapability.reads, false, false),
            (.reviewedMutations, true, false),
            (.reviewedCommands, true, true)
        ] {
            let descriptor = Darwin.open("/dev/null", O_RDONLY)
            XCTAssertGreaterThanOrEqual(descriptor, 0)
            let launch = NativeCodexAccountLaunch(arguments: [], directory: URL(fileURLWithPath: "/private/tmp"),
                environment: [:], lease: NativeCodexStateLease(descriptor))
            let client = NativeCodexAccountClient(launch: launch, workspaceCapability: capability)
            XCTAssertTrue(client.supportsWorkspaceReads)
            XCTAssertEqual(client.supportsWorkspaceMutations, mutations)
            XCTAssertEqual(client.supportsWorkspaceCommands, commands)
            launch.lease.releaseAfterOwnedDrain()
        }
    }
}

private actor CapabilityAccount: NativeCodexAccountConnecting {
    nonisolated let supportsWorkspaceReads: Bool
    nonisolated let supportsWorkspaceMutations: Bool
    nonisolated let supportsWorkspaceCommands: Bool
    private let pair = AsyncStream<NativeCodexAccountEvent>.makeStream()
    private var cleanup: NativeRuntimeCleanupState = .pending
    init(reads: Bool, mutations: Bool, commands: Bool) {
        supportsWorkspaceReads = reads; supportsWorkspaceMutations = mutations
        supportsWorkspaceCommands = commands
    }
    func prepare() {}
    func events() -> AsyncStream<NativeCodexAccountEvent> { pair.stream }
    func readAccount() -> NativeCodexAccountSummary? { .init(plan: "fixture") }
    func login() throws -> NativeCodexLoginChallenge { throw NativeCodexTransportError.invalidRequest }
    func cancelLogin(id: String) {}
    func models() -> [NativeCodexModel] { [] }
    func disconnect() -> Bool { pair.continuation.finish(); cleanup = .settled; return true }
    var cleanupState: NativeRuntimeCleanupState { cleanup }
    func disconnectState() -> NativeRuntimeCleanupState {
        _ = disconnect()
        return cleanup
    }
    func observeDisconnectCleanup() -> NativeRuntimeCleanupState {
        _ = disconnect()
        return cleanup
    }
}

private actor DefaultCapabilityAccount: NativeCodexAccountConnecting {
    private let pair = AsyncStream<NativeCodexAccountEvent>.makeStream()
    private var cleanup: NativeRuntimeCleanupState = .pending
    func prepare() {}
    func events() -> AsyncStream<NativeCodexAccountEvent> { pair.stream }
    func readAccount() -> NativeCodexAccountSummary? { nil }
    func login() throws -> NativeCodexLoginChallenge { throw NativeCodexTransportError.invalidRequest }
    func cancelLogin(id: String) {}
    func models() -> [NativeCodexModel] { [] }
    func disconnect() -> Bool { pair.continuation.finish(); cleanup = .settled; return true }
    var cleanupState: NativeRuntimeCleanupState { cleanup }
    func disconnectState() -> NativeRuntimeCleanupState {
        _ = disconnect()
        return cleanup
    }
    func observeDisconnectCleanup() -> NativeRuntimeCleanupState {
        _ = disconnect()
        return cleanup
    }
}

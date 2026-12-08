import Darwin
import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeClaudeMutationCapabilityTests: XCTestCase {
    func testStoreRequiresConnectedReadMutationAndCommandCapabilitiesAndRevokesOnQuit() async throws {
        for reads in [false, true] { for mutations in [false, true] { for commands in [false, true] {
            let client = ClaudeMutationCapabilityFixture(reads: reads, mutations: mutations, commands: commands)
            let store = NativeClaudeSubscriptionStore(factory: { client }, openBrowser: { _ in
                XCTFail("No sign-in during synthetic account restoration"); return false
            })
            XCTAssertFalse(store.workspaceReadsAvailable)
            XCTAssertFalse(store.workspaceMutationsAvailable)
            XCTAssertFalse(store.workspaceCommandsAvailable)
            store.reconnectSavedAccount()
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !store.isConnected {
                guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(store.workspaceReadsAvailable, reads)
            XCTAssertEqual(store.workspaceMutationsAvailable, reads && mutations)
            XCTAssertEqual(store.workspaceCommandsAvailable, reads && mutations && commands)
            let ticket = try XCTUnwrap(store.chatAdmissionID)
            let quit = try XCTUnwrap(store.prepareForNativeQuit())
            XCTAssertTrue(quit.freeze())
            XCTAssertFalse(store.workspaceReadsAvailable)
            XCTAssertFalse(store.workspaceMutationsAvailable)
            XCTAssertFalse(store.workspaceCommandsAvailable)
            XCTAssertNil(store.chatAdmissionID)
            let drained = await quit.drain()
            XCTAssertTrue(drained)
            quit.cancel()
            XCTAssertNotEqual(store.chatAdmissionID, ticket)
            await store.disconnect()
            XCTAssertFalse(store.workspaceMutationsAvailable)
            XCTAssertFalse(store.workspaceCommandsAvailable)
        } } }
    }

    func testConcreteClientRequiresExplicitCommandCapabilityAndPreservesMutations() throws {
        for capability in [NativeSubscriptionWorkspaceCapability.reads, .reviewedMutations, .reviewedCommands] {
            let descriptor = Darwin.open("/dev/null", O_RDONLY)
            guard descriptor >= 0 else { throw NativeClaudeAccountError.invalidRequest }
            let launch = NativeClaudeAccountLaunch(directory: URL(fileURLWithPath: "/private/tmp"), environment: [:],
                prefixArguments: [], lease: NativeClaudeStateLease(descriptor))
            let client = NativeClaudeAccountClient(launch: launch, workspaceCapability: capability)
            XCTAssertTrue(client.supportsWorkspaceReads)
            XCTAssertEqual(client.supportsWorkspaceMutations, capability != .reads)
            XCTAssertEqual(client.supportsWorkspaceCommands, capability == .reviewedCommands)
        }
    }

    func testProtocolMutationCapabilityDefaultsClosed() {
        let client: any NativeClaudeAccountConnecting = ClaudeReadCapabilityFixture()
        XCTAssertTrue(client.supportsWorkspaceReads)
        XCTAssertFalse(client.supportsWorkspaceMutations)
        XCTAssertFalse(client.supportsWorkspaceCommands)
    }
}

private actor ClaudeMutationCapabilityFixture: NativeClaudeAccountConnecting {
    nonisolated let supportsWorkspaceReads: Bool
    nonisolated let supportsWorkspaceMutations: Bool
    nonisolated let supportsWorkspaceCommands: Bool
    private var cleanup: NativeRuntimeCleanupState = .pending
    init(reads: Bool, mutations: Bool, commands: Bool) {
        supportsWorkspaceReads = reads; supportsWorkspaceMutations = mutations; supportsWorkspaceCommands = commands
    }
    func readAccount() -> NativeClaudeAccountSummary? { .init(authMethod: "claude.ai", subscriptionType: "fixture") }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) throws {
        throw NativeClaudeAccountError.invalidRequest
    }
    func disconnect() -> Bool { cleanup = .settled; return true }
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
private actor ClaudeReadCapabilityFixture: NativeClaudeAccountConnecting {
    nonisolated let supportsWorkspaceReads = true
    private var cleanup: NativeRuntimeCleanupState = .pending
    func readAccount() -> NativeClaudeAccountSummary? { nil }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) throws {
        throw NativeClaudeAccountError.invalidRequest
    }
    func disconnect() -> Bool { cleanup = .settled; return true }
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

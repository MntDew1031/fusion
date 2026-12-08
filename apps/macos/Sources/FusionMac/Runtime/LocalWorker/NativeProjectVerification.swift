import Foundation
import FusionCore

extension NativeAgentProtectedPaths {
    static var projectVerification: Self {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return .init(protectedRoots: [
            home.appendingPathComponent(".codex", isDirectory: true),
            home.appendingPathComponent(".claude", isDirectory: true),
            home.appendingPathComponent("Library/Application Support/Fusion", isDirectory: true),
            NativeProjectCheckpointStore.defaultRootURL,
            home.appendingPathComponent("Library/Keychains", isDirectory: true),
            URL(fileURLWithPath: "/Library/Keychains", isDirectory: true),
            URL(fileURLWithPath: "/System/Library/Keychains", isDirectory: true),
        ])
    }
}

struct NativeProjectVerificationResult: Sendable {
    let status: String
    let output: String
    let exitCode: Int?
    let terminationSignal: Int?
    let launched: Bool
    let truncated: Bool
    let timedOut: Bool
    let cancelled: Bool
    let cleanupIncomplete: Bool
    let workspaceChanged: Bool
    let settlementConfirmed: Bool
    let message: String

    var passed: Bool {
        status == "completed" && exitCode == 0 && settlementConfirmed && !workspaceChanged
    }

    var displayStatus: String {
        if !settlementConfirmed { return "Verification cleanup is incomplete." }
        if cancelled { return "Verification stopped." }
        if passed { return "Verification passed (exit 0)." }
        if status == "completed", let exitCode { return "Verification failed (exit \(exitCode))." }
        return message
    }

    private struct Receipt: Decodable {
        let status: String
        let output: String
        let exitCode: Int?
        let terminationSignal: Int?
        let launched: Bool
        let truncated: Bool
        let timedOut: Bool
        let cancelled: Bool
        let cleanupIncomplete: Bool
        let workspaceChanged: Bool
        let message: String
    }

    init(result: NativeWorkspaceToolResult, settlement: NativeAgentCommandProcessSettlement) throws {
        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: Data(result.output.utf8)) else {
            throw NativeAgentCommandFailure.unavailable
        }
        status = receipt.status
        output = receipt.output
        exitCode = receipt.exitCode
        terminationSignal = receipt.terminationSignal
        launched = receipt.launched
        truncated = receipt.truncated
        timedOut = receipt.timedOut
        cancelled = receipt.cancelled
        cleanupIncomplete = receipt.cleanupIncomplete
        workspaceChanged = receipt.workspaceChanged
        settlementConfirmed = settlement.state == .confirmed
        message = receipt.message
    }
}

/// UI-owned verification authority for one selected local project. Callers
/// admit only the user's per-project command after an explicit Run action.
actor NativeProjectVerification {
    private struct Active {
        let id: UUID
        let host: NativeAgentCommandHost
        let fence: NativeWorkspacePublicationFence
    }

    private let rootURL: URL
    private let expectedRootIdentity: ProjectFileIdentity
    private let protectedPaths: NativeAgentProtectedPaths
    private var active: Active?
    private var runInProgress = false
    private var runWaiters: [CheckedContinuation<Void, Never>] = []

    init(rootURL: URL, expectedRootIdentity: ProjectFileIdentity,
         protectedPaths: NativeAgentProtectedPaths = .projectVerification) {
        self.rootURL = rootURL
        self.expectedRootIdentity = expectedRootIdentity
        self.protectedPaths = protectedPaths
    }

    func run(command: String, timeoutSeconds: Int = 120,
             onOutput: @escaping @Sendable (String) -> Void = { _ in }) async throws -> NativeProjectVerificationResult {
        guard active == nil else { throw NativeAgentCommandFailure.pending }
        let grantID = UUID().uuidString.lowercased()
        let host = try NativeAgentCommandHost(rootURL: rootURL, grantID: grantID,
                                              protectedPaths: protectedPaths, timeoutPolicy: .projectVerification,
                                              expectedRootIdentity: expectedRootIdentity)
        let fence = try NativeWorkspacePublicationFence(grantID: grantID)
        let operation = Active(id: UUID(), host: host, fence: fence)
        active = operation
        runInProgress = true
        defer {
            runInProgress = false
            let waiters = runWaiters
            runWaiters = []
            waiters.forEach { $0.resume() }
        }
        let review: NativeAgentCommandReview
        do {
            review = try await host.prepare(command: command, timeoutSeconds: timeoutSeconds)
        } catch {
            if active?.id == operation.id { active = nil }
            throw error
        }
        let outcome = await host.executeWithSettlement(reviewID: review.id, authorization: fence, onOutput: onOutput)
        do {
            let result = try NativeProjectVerificationResult(result: outcome.result, settlement: outcome.settlement)
            if outcome.settlement.state == .confirmed, active?.id == operation.id { active = nil }
            return result
        } catch {
            if outcome.settlement.state == .confirmed, active?.id == operation.id { active = nil }
            throw error
        }
    }

    func stop() async {
        guard let active else { return }
        active.fence.revoke()
        await active.host.revoke()
    }

    func waitForSettlement() async -> Bool {
        if runInProgress {
            await withCheckedContinuation { continuation in runWaiters.append(continuation) }
        }
        guard let operation = active else { return true }
        let confirmed = await operation.host.waitForSettlement()
        if confirmed, active?.id == operation.id { active = nil }
        return confirmed
    }
}

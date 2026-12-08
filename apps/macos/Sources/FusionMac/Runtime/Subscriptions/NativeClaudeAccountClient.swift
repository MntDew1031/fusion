import CoreFoundation
import Foundation

enum NativeClaudeAccountError: Error, Equatable {
    case missingCLI, unsupportedVersion, privateState, busy, invalidRequest, launchFailed
    case cancelled, writeFailed, childExited, malformedFrame, outputLimit, timedOut, loginFailed, cleanupIncomplete
    case invalidAuthorizationCode, staleLogin, manualCodeAlreadySubmitted
}

struct NativeClaudeAccountSummary: Equatable, Sendable {
    let authMethod: String
    let subscriptionType: String?
    var displayLabel: String {
        if authMethod == "claude.ai" {
            switch subscriptionType {
            case "pro": return "Claude Pro"
            case "max": return "Claude Max"
            case "team": return "Claude Team"
            case "enterprise": return "Claude Enterprise"
            default: return "Claude account"
            }
        }
        return authMethod == "api_key" ? "Anthropic Console" : "Claude Code account"
    }
    static func parse(_ data: Data, exitCode: Int32) throws -> Self? {
        guard data.count <= 16_384 else { throw NativeClaudeAccountError.malformedFrame }
        do { try NativeCodexJSONStructure.validate(data) } catch { throw NativeClaudeAccountError.malformedFrame }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let loggedIn = object["loggedIn"] as? NSNumber, CFGetTypeID(loggedIn) == CFBooleanGetTypeID(),
              let method = object["authMethod"] as? String,
              object["apiProvider"] as? String == "firstParty" else { throw NativeClaudeAccountError.malformedFrame }
        if !loggedIn.boolValue {
            guard exitCode == 1, method == "none" else { throw NativeClaudeAccountError.malformedFrame }
            return nil
        }
        guard exitCode == 0, ["claude.ai", "api_key", "oauth_token"].contains(method) else {
            throw NativeClaudeAccountError.malformedFrame
        }
        let subscription = object["subscriptionType"]
        guard subscription == nil || subscription is NSNull || subscription is String else { throw NativeClaudeAccountError.malformedFrame }
        let plan = subscription as? String
        guard plan == nil || (plan!.utf8.count <= 64 && !plan!.isEmpty && plan!.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-" })) else {
            throw NativeClaudeAccountError.malformedFrame
        }
        // Discard account email, organization IDs, and all other metadata.
        return Self(authMethod: method, subscriptionType: plan)
    }
}

struct NativeClaudeLoginChallenge: Sendable, Equatable {
    let id: UUID
    let url: URL
    init(url: URL, id: UUID = UUID()) { self.url = url; self.id = id }
    static func validatedURL(_ value: String) -> URL? {
        guard value.utf8.count <= 8192, !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let c = URLComponents(string: value), c.scheme == "https", c.user == nil, c.password == nil,
              c.port == nil || c.port == 443, c.fragment == nil,
              ["claude.com": "/cai/oauth/authorize", "platform.claude.com": "/oauth/authorize"][c.host ?? ""] == c.path,
              let url = c.url else { return nil }
        return url
    }
}

/// The vendor accepts `code#state` on stdin. Keep it out of URLs, argv,
/// environment, logs, and durable stores; verify state locally before transmission.
enum NativeClaudeManualAuthorizationCode {
    static let maximumBytes = 4096
    static func payload(_ value: String, challenge: NativeClaudeLoginChallenge) throws -> Data {
        guard value.utf8.count <= maximumBytes else { throw NativeClaudeAccountError.invalidAuthorizationCode }
        let parts = value.split(separator: "#", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy(isCodeByte) }),
              let query = URLComponents(url: challenge.url, resolvingAgainstBaseURL: false)?.queryItems else {
            throw NativeClaudeAccountError.invalidAuthorizationCode
        }
        let states = query.filter { $0.name == "state" }
        guard states.count == 1, let state = states[0].value, !state.isEmpty, state.utf8.count <= 1024,
              parts[1].utf8.elementsEqual(state.utf8) else { throw NativeClaudeAccountError.staleLogin }
        return Data((value + "\n").utf8)
    }
    private static func isCodeByte(_ value: UInt8) -> Bool {
        (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value)
            || [43, 45, 46, 47, 61, 95, 126].contains(value)
    }
}

/// Parses only the pinned vendor's documented browser fallback line. No raw
/// stdout, URL queries, authorization codes, or credentials enter UI/logs.
struct NativeClaudeLoginOutput {
    private var pending = Data()
    private var received = 0
    private(set) var challenge: NativeClaudeLoginChallenge?
    mutating func append(_ data: Data) throws -> NativeClaudeLoginChallenge? {
        received += data.count
        guard received <= 65_536 else { throw NativeClaudeAccountError.outputLimit }
        pending.append(data)
        var emitted: NativeClaudeLoginChallenge?
        while let newline = pending.firstIndex(of: 10) {
            let line = pending.prefix(upTo: newline)
            pending.removeSubrange(...newline)
            guard let text = String(data: line, encoding: .utf8) else { throw NativeClaudeAccountError.malformedFrame }
            let prefix = "If the browser didn't open, visit: "
            if text.hasPrefix(prefix) {
                guard challenge == nil, let url = NativeClaudeLoginChallenge.validatedURL(String(text.dropFirst(prefix.count))) else {
                    throw NativeClaudeAccountError.malformedFrame
                }
                let result = NativeClaudeLoginChallenge(url: url); challenge = result
                emitted = result
            }
        }
        guard pending.count <= 16_384 else { throw NativeClaudeAccountError.outputLimit }
        return emitted
    }
}

protocol NativeClaudeAccountConnecting: Sendable {
    var supportsSideChat: Bool { get }
    var supportsWorkspaceReads: Bool { get }
    var supportsWorkspaceMutations: Bool { get }
    var supportsWorkspaceCommands: Bool { get }
    func generateWorkspace(_ request: NativeRuntimeGenerateRequest, binding: NativeSubscriptionRunBinding,
                           onEvent: @escaping @Sendable (NativeRuntimeEvent) throws -> Void) async throws
    func cancelWorkspace(requestID: String) async
    func reserveWorkspace(_ request: NativeRuntimeGenerateRequest,
                          binding: NativeSubscriptionRunBinding) async throws -> NativeClaudeWorkspaceReservation
    func readAccount() async throws -> NativeClaudeAccountSummary?
    func models() async throws -> [NativeClaudeModel]
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws
    func submitAuthorizationCode(_ value: String, loginID: UUID) async throws
    func generateText(_ request: NativeRuntimeGenerateRequest, onEvent: @escaping @Sendable (NativeRuntimeEvent) async throws -> Void) async throws
    func cancelText(requestID: String) async
    func reserveText(_ request: NativeRuntimeGenerateRequest) async throws -> NativeClaudePreparedTextReservation
    func reserveText(_ request: NativeRuntimeGenerateRequest,
                     dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> NativeClaudePreparedTextReservation
    func reserveSideChat(_ request: NativeRuntimeGenerateRequest,
                         dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> NativeClaudePreparedTextReservation
    func reserveWorkspace(_ request: NativeRuntimeGenerateRequest, binding: NativeSubscriptionRunBinding,
                          dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> NativeClaudeWorkspaceReservation
    @discardableResult func disconnect() async -> Bool
    var cleanupState: NativeRuntimeCleanupState { get async }
    func disconnectState() async -> NativeRuntimeCleanupState
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState
}

extension NativeClaudeAccountConnecting {
    var supportsSideChat: Bool { false }
    func reserveSideChat(_ request: NativeRuntimeGenerateRequest, dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> NativeClaudePreparedTextReservation {
        throw NativeRuntimeError.unsafeCapabilities
    }
    func reserveText(_ request: NativeRuntimeGenerateRequest,
                     dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> NativeClaudePreparedTextReservation {
        try await reserveText(request)
    }
    func reserveWorkspace(_ request: NativeRuntimeGenerateRequest, binding: NativeSubscriptionRunBinding,
                          dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> NativeClaudeWorkspaceReservation {
        try await reserveWorkspace(request, binding: binding)
    }
    func models() async throws -> [NativeClaudeModel] { throw NativeClaudeAccountError.unsupportedVersion }
    var cleanupState: NativeRuntimeCleanupState { get async { .ownershipUnknown } }
    func disconnectState() async -> NativeRuntimeCleanupState {
        _ = await disconnect(); return .ownershipUnknown
    }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { .ownershipUnknown }

    var supportsWorkspaceReads: Bool { false }
    var supportsWorkspaceMutations: Bool { false }
    var supportsWorkspaceCommands: Bool { false }
    func generateWorkspace(_ request: NativeRuntimeGenerateRequest, binding: NativeSubscriptionRunBinding,
                           onEvent: @escaping @Sendable (NativeRuntimeEvent) throws -> Void) async throws {
        throw NativeRuntimeError.unsafeCapabilities
    }
    func cancelWorkspace(requestID: String) async {}
    func reserveWorkspace(_ request: NativeRuntimeGenerateRequest,
                          binding: NativeSubscriptionRunBinding) async throws -> NativeClaudeWorkspaceReservation {
        // A legacy Void/Boolean method cannot certify an exact typed receipt.
        throw NativeRuntimeError.unsafeCapabilities
    }
    func generateText(_ request: NativeRuntimeGenerateRequest, onEvent: @escaping @Sendable (NativeRuntimeEvent) async throws -> Void) async throws { throw NativeRuntimeError.unsafeCapabilities }
    func cancelText(requestID: String) async {}
    func reserveText(_ request: NativeRuntimeGenerateRequest) async throws -> NativeClaudePreparedTextReservation {
        throw NativeRuntimeError.unsafeCapabilities
    }
    func submitAuthorizationCode(_ value: String, loginID: UUID) async throws { throw NativeClaudeAccountError.staleLogin }
}

enum NativeClaudeAccountTaskRole: Sendable { case control, text, workspace }

/// Injection is restricted to account control/text I/O. Workspace production
/// continues to use its concrete process and reviewed transport topology.
protocol NativeClaudeAccountProcessOwning: AnyObject, Sendable {
    var isStopping: Bool { get }
    var exitCode: Int32? { get }
    var physicalCleanupState: NativeRuntimeCleanupState { get }
    func readAvailable() throws -> Data?
    func ensureRunningVendor() throws
    func write(_ bytes: Data) throws
    func closeInput() throws
    func stop()
    func drainState() async -> NativeRuntimeCleanupState
    func closeOwnedIOAfterJoin() -> NativeRuntimeCleanupState
}
extension NativeClaudeAccountProcessOwning {
    // Fixture peers have no pinned vendor image.
    func ensureRunningVendor() throws {}
}
extension NativeClaudeAccountProcess: NativeClaudeAccountProcessOwning {}

final class NativeClaudeAccountCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var process: (any NativeClaudeAccountProcessOwning)?
    private var cancelled = false
    func install(_ process: any NativeClaudeAccountProcessOwning) {
        lock.withLock { self.process = process; if cancelled { process.stop() } }
    }
    func cancel() { lock.withLock { cancelled = true; process?.stop() } }
}

/// Actor-confined original callback/body root and its exact lower resources.
final class NativeClaudeAccountOperation {
    enum Output { case control(Data, Int32), models([NativeClaudeModel]), text }
    let role: NativeClaudeAccountTaskRole
    let cancellation = NativeClaudeAccountCancellation()
    let requestID: String?
    var process: (any NativeClaudeAccountProcessOwning)?
    var settings: NativeClaudeWorkspaceSettingsOwner?
    var sideChatDirectory: NativeSubscriptionRunDirectory?
    var task: Task<Void, Never>?
    var result: Result<Output, Error>?
    var joined = false
    var cancelled = false
    var acknowledged = false
    var lower: (id: UUID, task: Task<NativeRuntimeCleanupState, Never>)?
    var state: NativeRuntimeCleanupState = .pending
    init(role: NativeClaudeAccountTaskRole, requestID: String? = nil) {
        self.role = role; self.requestID = requestID
    }
}

actor NativeClaudeAccountClient: NativeClaudeAccountConnecting {
    nonisolated let supportsSideChat: Bool
    nonisolated var supportsWorkspaceReads: Bool { true }
    nonisolated var supportsWorkspaceMutations: Bool { workspaceCapability.allowsReviewedMutations }
    nonisolated var supportsWorkspaceCommands: Bool { workspaceCapability.allowsReviewedCommands }
    nonisolated let workspaceCapability: NativeSubscriptionWorkspaceCapability
    var launch: NativeClaudeAccountLaunch
    var active: NativeClaudeAccountProcess?
    var closed = false
    private var activeLoginChallenge: NativeClaudeLoginChallenge?
    private var manualCodeSubmitted = false
    var activeTextRequestID: String?
    // Reserved before workspace preflight suspends, and retained after unknown
    // cleanup. A missing/exited child alone cannot release account ownership.
    var workspaceOperation: NativeClaudeWorkspaceOperation?
    var accountOperation: NativeClaudeAccountOperation?
    private(set) var cleanupState: NativeRuntimeCleanupState = .pending
    private var quarantine: NativeClaudeAccountClient?
    private struct DisconnectAttempt { let id = UUID(); let task: Task<NativeRuntimeCleanupState, Never> }
    private var disconnectAttempt: DisconnectAttempt?
    private var disconnectObserver: Task<Void, Never>?
    typealias AccountProcessFactory = @Sendable ([String], [String: String]) throws -> any NativeClaudeAccountProcessOwning
    private let accountProcessFactory: AccountProcessFactory?
    let accountTaskDidReturnBody: @Sendable (NativeClaudeAccountTaskRole) async -> Void
    let plainDiagnostic: NativeClaudePlainFailure.Sink

    // Production call sites retain read-only admission until mutation acceptance.
    init(launch: NativeClaudeAccountLaunch,
         workspaceCapability: NativeSubscriptionWorkspaceCapability = .reads,
         accountProcessFactory: AccountProcessFactory? = nil,
         plainDiagnostic: @escaping NativeClaudePlainFailure.Sink = { NativeClaudePlainFailure.record($0) },
         accountTaskDidReturnBody: @escaping @Sendable (NativeClaudeAccountTaskRole) async -> Void = { _ in }) {
        self.launch = launch
        self.supportsSideChat = launch.protocolProfile.supportsSideChat
        self.workspaceCapability = workspaceCapability
        self.accountTaskDidReturnBody = accountTaskDidReturnBody
        self.accountProcessFactory = accountProcessFactory
        self.plainDiagnostic = plainDiagnostic
    }

    func makeAccountProcess(_ arguments: [String], _ environment: [String: String],
                            using suppliedLaunch: NativeClaudeAccountLaunch? = nil,
                            sideChatDirectory: NativeSubscriptionRunDirectory? = nil) throws -> any NativeClaudeAccountProcessOwning {
        let launch = suppliedLaunch ?? self.launch
        try launch.requireCurrent()
        if let accountProcessFactory { return try accountProcessFactory(arguments, environment) }
        return try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/usr/bin/sandbox-exec"),
            arguments: launch.prefixArguments + arguments, directory: launch.directory,
            environment: environment, lifetime: launch.lease, vendorProgram: launch.selectedProgram,
            sideChatDirectory: sideChatDirectory)
    }

    func readAccount() async throws -> NativeClaudeAccountSummary? {
        let result = try await execute(arguments: ["auth", "status", "--json"], timeout: 20)
        return try NativeClaudeAccountSummary.parse(result.data, exitCode: result.exitCode)
    }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws {
        let result = try await execute(arguments: ["auth", "login", subscription ? "--claudeai" : "--console"], timeout: 180, onChallenge: onChallenge)
        guard result.exitCode == 0 else { throw NativeClaudeAccountError.loginFailed }
    }
    func submitAuthorizationCode(_ value: String, loginID: UUID) async throws {
        guard !closed, let child = accountOperation?.process, !child.isStopping, let challenge = activeLoginChallenge,
              challenge.id == loginID else { throw NativeClaudeAccountError.staleLogin }
        guard !manualCodeSubmitted else { throw NativeClaudeAccountError.manualCodeAlreadySubmitted }
        var payload = try NativeClaudeManualAuthorizationCode.payload(value, challenge: challenge)
        defer { payload.resetBytes(in: payload.startIndex..<payload.endIndex) }
        // Consume before writing: a partial pipe write cannot safely be replayed.
        manualCodeSubmitted = true
        try child.write(payload)
    }
    private func execute(arguments: [String], timeout: Int,
                         onChallenge: (@Sendable (NativeClaudeLoginChallenge) async -> Void)? = nil) async throws -> (data: Data, exitCode: Int32) {
        let output = try await runAccountOperation(role: .control) { operation in
            try self.checkAccountOperation(operation)
            let child = try self.makeAccountProcess(arguments, self.launch.environment)
            operation.process = child
            operation.cancellation.install(child)
            self.active = child as? NativeClaudeAccountProcess
            self.activeLoginChallenge = nil; self.manualCodeSubmitted = false
            let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
            var output = Data(), parser = NativeClaudeLoginOutput()
            while true {
                try self.checkAccountOperation(operation)
                guard ContinuousClock.now < deadline else { throw NativeClaudeAccountError.timedOut }
                if let bytes = try child.readAvailable() {
                    if let onChallenge {
                        if let challenge = try parser.append(bytes) {
                            self.activeLoginChallenge = challenge
                            await onChallenge(challenge)
                        }
                    } else {
                        guard output.count + bytes.count <= 16_384 else { throw NativeClaudeAccountError.outputLimit }
                        output.append(bytes)
                    }
                } else if let exit = child.exitCode { return .control(output, exit) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        guard case .control(let data, let exit) = output else { throw NativeClaudeAccountError.invalidRequest }
        return (data, exit)
    }

    func checkAccountOperation(_ operation: NativeClaudeAccountOperation) throws {
        try Task.checkCancellation()
        guard !closed, !operation.cancelled, accountOperation === operation else { throw NativeClaudeAccountError.cancelled }
    }
    func runAccountOperation(role: NativeClaudeAccountTaskRole, requestID: String? = nil,
        reservation: NativeClaudeAccountOperation? = nil, releaseOnReturn: Bool = true,
        body: @escaping (NativeClaudeAccountOperation) async throws -> NativeClaudeAccountOperation.Output) async throws -> NativeClaudeAccountOperation.Output {
        try Task.checkCancellation()
        let operation: NativeClaudeAccountOperation
        if let reservation {
            guard !closed, accountOperation === reservation, !reservation.cancelled, !reservation.joined, !reservation.acknowledged, reservation.task == nil else {
                throw NativeClaudeAccountError.cancelled
            }
            operation = reservation
        } else {
            guard !closed, active == nil, accountOperation == nil, workspaceOperation == nil else { throw NativeClaudeAccountError.busy }
            launch = try launch.refreshed()
            operation = NativeClaudeAccountOperation(role: role, requestID: requestID)
            accountOperation = operation
            retainAccountOwnership()
        }
        let hook = accountTaskDidReturnBody
        let task = Task {
            do { operation.result = .success(try await body(operation)) }
            catch {
                operation.result = .failure(error)
                self.startAccountOperationDrain(operation, cancelled: false)
            }
            await hook(role)
        }
        operation.task = task
        let cancellation = operation.cancellation
        await withTaskCancellationHandler { await task.value } onCancel: { cancellation.cancel(); task.cancel() }
        operation.joined = true
        let state = await settleAccountOperation(operation)
        guard state == .settled else { throw NativeClaudeAccountError.cleanupIncomplete }
        if releaseOnReturn, accountOperation === operation {
            operation.acknowledged = true
            accountOperation = nil; active = nil; activeTextRequestID = nil; activeLoginChallenge = nil
            releaseAccountOwnershipIfIdle()
        }
        guard let result = operation.result else { throw NativeClaudeAccountError.invalidRequest }
        guard !closed, !operation.cancelled else { throw NativeClaudeAccountError.cancelled }
        try Task.checkCancellation()
        return try result.get()
    }
    /// Initiation only; safe from the included body/error callback. Retain the
    /// physical attempt before cancellation can force the body to return.
    func startAccountOperationDrain(_ operation: NativeClaudeAccountOperation, cancelled: Bool = true) {
        operation.cancelled = operation.cancelled || cancelled
        operation.cancellation.cancel()
        if operation.lower == nil, let process = operation.process {
            process.stop()
            operation.lower = (UUID(), Task { await process.drainState() })
        }
        operation.task?.cancel()
    }
    func settleAccountOperation(_ operation: NativeClaudeAccountOperation) async -> NativeRuntimeCleanupState {
        guard operation.joined else { return .pending }
        let physical: NativeRuntimeCleanupState
        if let attempt = operation.lower {
            physical = await attempt.task.value
            if physical == .pending, operation.lower?.id == attempt.id { operation.lower = nil }
        } else { physical = operation.process?.physicalCleanupState ?? .settled }
        var state = physical
        if physical == .settled {
            let io = operation.process?.closeOwnedIOAfterJoin() ?? .settled
            let settings = operation.settings?.cleanup() ?? .settled
            state = io == .ownershipUnknown || settings == .ownershipUnknown ? .ownershipUnknown :
                (io == .settled && settings == .settled ? .settled : .pending)
            if state == .settled { state = operation.sideChatDirectory?.removeAfterOwnedDrain() ?? .settled }
        }
        if state == .ownershipUnknown || operation.state == .ownershipUnknown {
            operation.state = .ownershipUnknown
            recordAccountUnknown()
        } else if operation.state != .settled { operation.state = state }
        return operation.state
    }
    func retainAccountOwnership() { quarantine = self }
    func releaseAccountOwnershipIfIdle() {
        if !closed, accountOperation == nil, workspaceOperation == nil, cleanupState != .ownershipUnknown { quarantine = nil }
    }
    func recordAccountUnknown() { cleanupState = .ownershipUnknown; quarantine = self }

    @discardableResult func disconnect() async -> Bool { await disconnectState() == .settled }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState {
        _ = beginDisconnect()
        return cleanupState
    }
    func disconnectState() async -> NativeRuntimeCleanupState {
        let attempt = beginDisconnect()
        return finishDisconnect(attempt, state: await attempt.task.value)
    }
    private func beginDisconnect() -> DisconnectAttempt {
        if let attempt = disconnectAttempt { return attempt }
        closed = true; activeLoginChallenge = nil
        retainAccountOwnership()
        let account = accountOperation, workspace = workspaceOperation
        if let account { startAccountOperationDrain(account) }
        workspace?.cancel()
        let workspaceDrain = workspace.map { operation in Task { await self.cleanupWorkspaceForAccount(operation) } }
        let attempt = DisconnectAttempt(task: Task {
            var accountState: NativeRuntimeCleanupState = .settled
            if let account {
                await account.task?.value
                account.joined = true
                accountState = await self.settleAccountOperation(account)
            }
            let workspaceState = await workspaceDrain?.value ?? .settled
            if self.cleanupState == .ownershipUnknown || accountState == .ownershipUnknown || workspaceState == .ownershipUnknown {
                return NativeRuntimeCleanupState.ownershipUnknown
            }
            guard accountState == .settled, workspaceState == .settled else { return .pending }
            // The exact account's lease is the final physical resource. A normal
            // workspace acknowledgment never enters this whole-account release.
            return self.launch.lease.releaseAfterOwnedDrain()
        })
        disconnectAttempt = attempt
        disconnectObserver = Task {
            let state = await attempt.task.value
            _ = self.finishDisconnect(attempt, state: state)
        }
        return attempt
    }
    private func finishDisconnect(_ attempt: DisconnectAttempt, state: NativeRuntimeCleanupState) -> NativeRuntimeCleanupState {
        if state == .ownershipUnknown { recordAccountUnknown() }
        guard disconnectAttempt?.id == attempt.id else { return cleanupState }
        if cleanupState != .ownershipUnknown { cleanupState = state }
        if cleanupState == .settled {
            accountOperation?.acknowledged = true
            accountOperation = nil; active = nil; activeTextRequestID = nil
            if let operation = workspaceOperation { operation.acknowledged = true; workspaceOperation = nil }
            quarantine = nil
        } else if cleanupState == .pending {
            disconnectAttempt = nil
        }
        return cleanupState
    }
}

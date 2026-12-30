import Foundation

/// Provider admission, distinct from the original native project grant.
enum NativeSubscriptionWorkspaceCapability: Sendable, Equatable {
    case reads, reviewedMutations, reviewedCommands
    var allowsReviewedMutations: Bool { self != .reads }
    var allowsReviewedCommands: Bool { self == .reviewedCommands }
}

/// Pinned transfer capability used by provider adapters after handshake and
/// transfer verification. This value alone grants no project authority.
struct NativeSubscriptionReadCapability: Sendable {
    enum Provider: Sendable { case codex, claude }
    let provider: Provider
    let version: String
    let transfer: NativeSubscriptionTransferLimits
    let workspaceCapability: NativeSubscriptionWorkspaceCapability
    init(claudeProfile: NativeClaudeProtocolProfile, transfer: NativeSubscriptionTransferLimits,
         workspaceCapability: NativeSubscriptionWorkspaceCapability = .reads) {
        provider = .claude; version = claudeProfile.rawValue; self.transfer = transfer
        self.workspaceCapability = workspaceCapability
    }

    init(codexProgram: NativeVendorProgram, transfer: NativeSubscriptionTransferLimits,
         workspaceCapability: NativeSubscriptionWorkspaceCapability) {
        provider = .codex; version = codexProgram.version; self.transfer = transfer
        self.workspaceCapability = workspaceCapability
    }

    init(provider: Provider, verifiedVersion: String, transfer: NativeSubscriptionTransferLimits,
         workspaceCapability: NativeSubscriptionWorkspaceCapability = .reads) throws {
        let admitted: Bool
        switch provider {
        case .codex: admitted = NativeVendorCompatibility.codex.containsTestedVersion(verifiedVersion)
        case .claude: admitted = verifiedVersion == "2.1.133" || (try? NativeClaudeProtocolProfile.verified(version: verifiedVersion)) != nil
        }
        guard admitted else { throw NativeSubscriptionToolError.unsupported }
        self.provider = provider; version = verifiedVersion; self.transfer = transfer
        self.workspaceCapability = workspaceCapability
    }
}

struct NativeSubscriptionToolCatalog: Sendable {
    static let readNames = ["listDirectory", "readFile", "readFileRange", "searchFiles"]
    static let mutationNames = ["createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath"]
    static let commandNames = ["runCommand"]
    let names: [String]
    let capability: NativeSubscriptionWorkspaceCapability
    let browserNames: [String]
    let allowsOutsidePaths: Bool
    let allowsOutsideEdits: Bool
    let dockerApprovalMode: NativeAgentApprovalMode?
    init(configuration: NativeWorkspaceConfiguration, capability: NativeSubscriptionWorkspaceCapability = .reads, browser: NativeBrowserConfiguration? = nil) throws {
        guard configuration.version == 1 else { throw NativeSubscriptionToolError.unsupported }
        _ = try NativeWorkspaceConfiguration(grantID: configuration.grantId, tools: configuration.tools,
                                             projectName: configuration.projectName, allowsOutsidePaths: configuration.allowsOutsidePaths,
                                             allowsOutsideEdits: configuration.allowsOutsideEdits,
                                             dockerApprovalMode: configuration.dockerApprovalMode)
        self.capability = capability
        self.allowsOutsidePaths = configuration.allowsOutsidePaths == true
        self.allowsOutsideEdits = configuration.allowsOutsideEdits == true
        self.dockerApprovalMode = configuration.dockerApprovalMode
        let admitted = Self.readNames + (capability.allowsReviewedMutations ? Self.mutationNames : [])
            + (capability.allowsReviewedCommands ? Self.commandNames : [])
        browserNames = browser?.tools ?? []
        names = admitted.filter(configuration.tools.contains) + browserNames
        guard !names.isEmpty else { throw NativeSubscriptionToolError.unsupported }
    }
    /// Transport admission permits a proposal only; the native binding authorizes it.
    func allowsAbsolutePaths(for name: String) -> Bool {
        name != "runCommand" && name != "trashPath" && (allowsOutsidePaths ||
            (allowsOutsideEdits && Self.mutationNames.contains(name)))
    }

    func validate(_ name: String) throws {
        guard names.contains(name) else { throw NativeSubscriptionToolError.unsupported }
    }
}

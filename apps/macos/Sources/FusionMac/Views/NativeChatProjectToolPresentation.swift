/// Presentation follows the selected adapter's effective capability. A broader
/// existing project grant does not imply subscription mutation or command support.
enum NativeChatProjectToolPresentation: Equatable {
    case local, codexReadOnly, codexReviewed, codexReviewedCommands, claudeReadOnly, claudeReviewed, claudeReviewedCommands, textOnly

    init(provider: NativeLocalProviderKind, codexWorkspaceReadsAvailable: Bool,
         claudeWorkspaceReadsAvailable: Bool = false,
         claudeWorkspaceMutationsAvailable: Bool = false,
         claudeWorkspaceCommandsAvailable: Bool = false,
         codexWorkspaceMutationsAvailable: Bool = false,
         codexWorkspaceCommandsAvailable: Bool = false) {
        if !provider.isSubscription { self = .local }
        else if provider == .codex && codexWorkspaceReadsAvailable {
            if codexWorkspaceMutationsAvailable && codexWorkspaceCommandsAvailable {
                self = .codexReviewedCommands
            } else {
                self = codexWorkspaceMutationsAvailable ? .codexReviewed : .codexReadOnly
            }
        }
        else if provider == .claude && claudeWorkspaceReadsAvailable {
            if claudeWorkspaceMutationsAvailable && claudeWorkspaceCommandsAvailable {
                self = .claudeReviewedCommands
            } else {
                self = claudeWorkspaceMutationsAvailable ? .claudeReviewed : .claudeReadOnly
            }
        }
        else { self = .textOnly }
    }
    var showsAgentAccess: Bool { self != .textOnly }
    var offersMutationPermissions: Bool {
        self == .local || self == .codexReviewed || self == .codexReviewedCommands || self == .claudeReviewed || self == .claudeReviewedCommands
    }
    var offersCommandPermissions: Bool { self == .local || self == .codexReviewedCommands || self == .claudeReviewedCommands }
    /// Capability copy used outside a workspace grant. It deliberately does not
    /// claim a review mode because the saved preference and current grant decide it.
    var summary: String {
        switch self {
        case .local: "Project tools use your selected permissions."
        case .codexReadOnly: "Codex can list, read, and search project files. Edits, commands, and browser tools are not available yet."
        case .codexReviewed: "Codex can read project files and supports file edits, new files, folders, and file moves when you grant editing. Commands and browser tools are not available yet."
        case .codexReviewedCommands: "Codex can read project files and supports file changes and strict offline commands when you grant them. Browser tools and full terminal access are not available."
        case .claudeReadOnly: "Claude can list, read, and search project files. Edits, commands, and browser tools are not available."
        case .claudeReviewed: "Claude can read project files and supports file edits, new files, folders, and file moves when you grant editing. Commands and browser tools are not available."
        case .claudeReviewedCommands: "Claude can read project files and supports file changes and strict offline commands when you grant them. Browser tools and full terminal access are not available."
        case .textOnly: "Project tools are unavailable for this connection."
        }
    }

    func summary(approvalMode: NativeAgentApprovalMode, allowsEditing: Bool, allowsCommands: Bool) -> String {
        guard offersMutationPermissions, allowsEditing else { return summary }
        switch self {
        case .codexReviewed, .claudeReviewed:
            let providerName = self == .claudeReviewed ? "Claude" : "Codex"
            let behavior: String
            switch approvalMode {
            case .askForApproval:
                behavior = "Fusion shows a review before each file change, including moving files or folders to Trash. Nothing moves until you apply it."
            case .approveForMe, .fullAccess:
                behavior = "Granted file changes run without per-action prompts."
            }
            return "\(providerName) can read project files and use granted editing for file edits, new files, folders, and file moves. \(behavior) Commands and browser tools are not available yet."
        case .codexReviewedCommands, .claudeReviewedCommands:
            let providerName = self == .claudeReviewedCommands ? "Claude" : "Codex"
            if offersCommandPermissions, allowsCommands {
                let behavior: String
                switch approvalMode {
                case .askForApproval:
                    behavior = "Fusion reviews file changes, including moving files or folders to Trash. Offline commands first run with the project read-only. Reading commands need no question; a project write attempt stops and asks before that exact command runs with write access."
                case .approveForMe:
                    behavior = "Ordinary project edits and offline commands can run without a prompt. Fusion asks before sensitive edits and other commands."
                case .fullAccess:
                    behavior = "Commands and file changes run without per-action prompts directly as your Mac account, with account and network access. Fusion recovery and checkpoint records remain protected."
                    return "\(providerName) can use full access tools and direct commands. \(behavior) Browser tools and full terminal access are not available."
                }
                return "\(providerName) can read project files and use granted editing and strict offline commands. \(behavior) Browser tools and full terminal access are not available."
            }
            let behavior = approvalMode == .askForApproval
                ? "Fusion shows a review before each file change, including moving files or folders to Trash."
                : "Granted file changes run without per-action prompts."
            return "\(providerName) can read project files and use granted editing. \(behavior) Offline commands are supported but are not granted. Browser tools and full terminal access are not available."
        case .local, .codexReadOnly, .claudeReadOnly, .textOnly:
            return summary
        }
    }

    func warnsAboutAutomaticEdits(
        enabled: Bool, allowsEditing: Bool, approvalMode: NativeAgentApprovalMode
    ) -> Bool {
        enabled && offersMutationPermissions && allowsEditing && approvalMode != .askForApproval
    }

    func accessLabel(
        allowsEditing: Bool,
        allowsCommands: Bool,
        approvalMode: NativeAgentApprovalMode = .askForApproval
    ) -> String {
        guard showsAgentAccess else { return "Project tools unavailable" }
        guard offersMutationPermissions else { return "Project tools limited" }
        guard allowsEditing else { return "Project editing unavailable" }
        let tools = offersCommandPermissions && allowsCommands ? "edits and commands" : "edits"
        switch approvalMode {
        case .askForApproval:
            return "Ask · \(tools)"
        case .approveForMe:
            return "Approve for me · \(tools)"
        case .fullAccess:
            return "Full Access · \(tools)"
        }
    }
}

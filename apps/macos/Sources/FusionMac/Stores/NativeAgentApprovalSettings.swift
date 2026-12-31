import Foundation
import Observation

/// One approval preference for every privileged project action Fusion supports.
/// It controls whether a prepared action is shown for review; it never expands
/// the current folder grant, provider capability, or native tool policy.
enum NativeAgentApprovalMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case askForApproval
    case approveForMe
    // Keep the historical spelling for existing tool review records.
    case fullAccess = "fullAccessV2"

    /// Source compatibility for older focused tests and call sites. It is not
    /// persisted and does not appear as a user-visible choice.
    static var reviewChanges: Self { .askForApproval }

    var id: String { rawValue }
    var title: String {
        switch self {
        case .askForApproval: "Ask for approval"
        case .approveForMe: "Approve for me"
        case .fullAccess: "Full access"
        }
    }

    var dockerToolGuidance: String {
        let permissions: String
        switch self {
        case .askForApproval:
            permissions = "Ask for approval reviews the exact arguments before each supported Docker command."
        case .approveForMe:
            permissions = "Approve for me can run ps, images, logs, inspect, stats, and port, plus stop, start, restart, rm, or kill for this project's Fusion containers. Safe project Compose up, down, ps, and logs, frozen builds, and loopback runs can proceed. Other supported actions require approval."
        case .fullAccess:
            permissions = "Full access runs supported Docker and Docker Compose commands directly on the local Docker Desktop daemon."
        }
        return permissions + " Use a standalone Docker command. Fusion supports container queries, lifecycle changes, frozen builds, detached runs, and image-only Compose up, down, ps, and logs. Pull a missing image before starting it. Push, exec, and prune follow the current review mode. Mounts, privileged or host-PID containers, and Docker credentials are unavailable. Stop cancels the client. Existing containers keep running."
    }

    var summary: String {
        switch self {
        case .askForApproval:
            "Review file changes and project-writing commands; read-only commands run without a question"
        case .approveForMe:
            "Project files can change or be deleted without asking. Undo a saved deletion from the chat. Fusion asks when it can’t save an undo copy."
        case .fullAccess:
            "Full computer access (elevated risk)"
        }
    }

    enum Action: Sendable {
        case fileMutation, fileContentMutation(path: String), command, externalDocker
    }

    func requiresApproval(for action: Action) -> Bool {
        if case .fileContentMutation(let path) = action {
            switch self {
            case .askForApproval:
                return true
            case .approveForMe:
                // Used for existing review records. Ordinary project edits
                // follow the verified workspace boundary.
                return Self.isSensitiveEditPath(path)
            case .fullAccess:
                return false
            }
        }
        return switch self {
        case .askForApproval:
            true
        case .approveForMe:
            if case .fileMutation = action { false } else { true }
        case .fullAccess:
            false
        }
    }

    static func requiresScopedMutationReview(paths: [String]) -> Bool {
        paths.contains(where: Self.isSensitiveEditPath)
    }

    private static func isSensitiveEditPath(_ path: String) -> Bool {
        path.split(separator: "/").contains { component in
            let name = component.lowercased()
            let compactName = name.filter { $0.isLetter || $0.isNumber }
            return name.hasPrefix(".")
                || ["credential", "secret", "password", "passphrase", "keychain",
                    "apikey", "privatekey", "accesstoken", "refreshtoken"].contains { compactName.contains($0) }
                || name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { word in
                    ["token", "tokens", "passwd", "htpasswd"].contains(word)
                }
                || ["authorized_keys", "known_hosts", "id_rsa", "id_ed25519"].contains(name)
                || [".key", ".pem", ".p12", ".pfx", ".kdbx"].contains { name.hasSuffix($0) }
        }
    }
}

/// Review preference only. Folder grants and provider capabilities remain separate.
/// Production windows share one instance; tests default to isolated in-memory state.
@MainActor @Observable
final class NativeAgentApprovalSettings {
    static let storageKey = "fusion.native.agentApprovalMode"
    private static let explicitProjectFullAccess = "projectFullAccess"
    static let shared = NativeAgentApprovalSettings(defaults: .standard)
    private(set) var mode: NativeAgentApprovalMode
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var observers: [Observer] = []

    private struct Observer {
        weak var owner: AnyObject?
        let changed: @MainActor () -> Void
    }

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        mode = Self.mode(from: defaults?.string(forKey: Self.storageKey))
    }

    private static func mode(from stored: String?) -> NativeAgentApprovalMode {
        switch stored {
        case NativeAgentApprovalMode.askForApproval.rawValue, "reviewChanges":
            .askForApproval
        case NativeAgentApprovalMode.approveForMe.rawValue, "fullAccess":
            .approveForMe
        case NativeAgentApprovalMode.fullAccess.rawValue, explicitProjectFullAccess:
            .fullAccess
        default:
            .askForApproval
        }
    }

    func setMode(_ next: NativeAgentApprovalMode) {
        guard next != mode else { return }
        mode = next
        defaults?.set(next == .fullAccess ? Self.explicitProjectFullAccess : next.rawValue, forKey: Self.storageKey)
        observers.removeAll { $0.owner == nil }
        // Same MainActor turn: every old binding loses admission before a new
        // mode can be used by an asynchronous native operation.
        for observer in observers where observer.owner != nil { observer.changed() }
    }

    func observe(owner: AnyObject, onChange: @escaping @MainActor () -> Void) {
        observers.removeAll { $0.owner == nil || $0.owner === owner }
        observers.append(.init(owner: owner, changed: onChange))
    }
}

import Foundation
import FusionCore
import Observation

/// Durable consent evidence is separate from the chat's review preference.
/// A command host also edits files, so commands without editing is invalid.
struct NativeChatProjectGrantCapabilities: Codable, Equatable, Sendable {
    let reading: Bool
    let editing: Bool
    let commands: Bool

    static let readOnly = Self(reading: true, editing: false, commands: false)
    static let readWriteCommands = Self(reading: true, editing: true, commands: true)
    var isValid: Bool { reading && (!commands || editing) }
}

struct NativeChatProjectGrant: Codable, Equatable, Sendable {
    let version: Int
    let owner: String
    let thread: String
    let mode: NativeAgentApprovalMode
    let capabilities: NativeChatProjectGrantCapabilities
    let projectKey: String
    let binding: String
}

/// A chat's review preference. An absent selection leaves the default in place.
@MainActor @Observable
final class NativeChatApprovalPreferences {
    static let shared = NativeChatApprovalPreferences(defaults: .standard)

    private static let projectGrantPrefix = "fusion.native.chatProjectGrant.v1"
    private static let selectionPrefix = "fusion.native.chatApprovalMode.v1"
    private static let fullAccessConfirmedPrefix = "fusion.native.chatFullAccessConfirmed.v1"
    private static let fullAccessProjectPrefix = "fusion.native.chatFullAccessProject.v1"
    private static let projectDisconnectedPrefix = "fusion.native.chatProjectDisconnected.v1"
    private static let branchNoticeDismissedPrefix = "fusion.native.branchNoticeDismissed.v1"
    private static let branchFullAccessPrefix = "fusion.native.branchFullAccessSuggestion.v1"
    private var selections: [NativeChatModelSelectionKey: NativeAgentApprovalMode] = [:]
    private var confirmedFullAccessKeys: Set<NativeChatModelSelectionKey> = []
    private var disconnectedProjectKeys: Set<NativeChatModelSelectionKey> = []
    private var dismissedBranchNoticeKeys: Set<NativeChatModelSelectionKey> = []
    private var branchFullAccessKeys: Set<NativeChatModelSelectionKey> = []
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var observers: [Observer] = []

    private struct Observer {
        weak var owner: AnyObject?
        let changed: @MainActor (NativeChatModelSelectionKey, NativeAgentApprovalMode) -> Void
    }

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
    }

    func isBranchNoticeDismissed(for key: NativeChatModelSelectionKey) -> Bool {
        if dismissedBranchNoticeKeys.contains(key) { return true }
        guard !key.isVolatile else { return false }
        return defaults?.bool(forKey: Self.storageKey(Self.branchNoticeDismissedPrefix, for: key)) == true
    }

    @discardableResult
    func dismissBranchNotice(for key: NativeChatModelSelectionKey) -> Bool {
        guard !key.isVolatile, let defaults else { return false }
        if isBranchNoticeDismissed(for: key) { return true }
        let storageKey = Self.storageKey(Self.branchNoticeDismissedPrefix, for: key)
        defaults.set(true, forKey: storageKey)
        guard defaults.synchronize(), defaults.bool(forKey: storageKey) else {
            defaults.removeObject(forKey: storageKey)
            return false
        }
        dismissedBranchNoticeKeys.insert(key)
        return true
    }

    func hasConfirmedFullAccess(for key: NativeChatModelSelectionKey) -> Bool {
        if confirmedFullAccessKeys.contains(key) { return true }
        guard !key.isVolatile else { return false }
        return defaults?.bool(forKey: Self.storageKey(Self.fullAccessConfirmedPrefix, for: key)) == true
    }

    func inheritBranchMode(_ mode: NativeAgentApprovalMode, for key: NativeChatModelSelectionKey) {
        if mode == .fullAccess {
            branchFullAccessKeys.insert(key)
            if !key.isVolatile { defaults?.set(true, forKey: Self.storageKey(Self.branchFullAccessPrefix, for: key)) }
        }
        select(mode == .fullAccess ? .approveForMe : mode, for: key)
    }

    func branchedFromFullAccess(for key: NativeChatModelSelectionKey) -> Bool {
        branchFullAccessKeys.contains(key) || (!key.isVolatile &&
            defaults?.bool(forKey: Self.storageKey(Self.branchFullAccessPrefix, for: key)) == true)
    }

    func confirmFullAccess(for key: NativeChatModelSelectionKey) {
        confirmedFullAccessKeys.insert(key)
        if !key.isVolatile {
            if defaults?.bool(forKey: Self.storageKey(Self.fullAccessConfirmedPrefix, for: key)) != true {
                requireFullAccessFolderIfUnbound(for: key)
            }
            defaults?.set(true, forKey: Self.storageKey(Self.fullAccessConfirmedPrefix, for: key))
        }
        select(.fullAccess, for: key)
    }

    func hasSavedFullAccess(for key: NativeChatModelSelectionKey) -> Bool {
        !key.isVolatile && storedSelection(for: key) == .fullAccess &&
            defaults?.bool(forKey: Self.storageKey(Self.fullAccessConfirmedPrefix, for: key)) == true
    }

    func hasGrantedFullAccess(for key: NativeChatModelSelectionKey, project: NativeChatProjectReference) -> Bool {
        savedProjectGrant(for: key, project: project, mode: .fullAccess)?.capabilities == .readWriteCommands
    }

    /// Presence is recovery evidence only, never authority. Malformed or stale
    /// records must not silently turn a project chat into a chat-only send.
    func hasStoredProjectGrant(for key: NativeChatModelSelectionKey) -> Bool {
        guard !key.isVolatile else { return false }
        return defaults?.object(forKey: Self.storageKey(Self.projectGrantPrefix, for: key)) != nil ||
            !(defaults?.string(forKey: Self.storageKey(Self.fullAccessProjectPrefix, for: key)) ?? "").isEmpty
    }

    func savedProjectGrant(for key: NativeChatModelSelectionKey, project: NativeChatProjectReference,
                           mode: NativeAgentApprovalMode) -> NativeChatProjectGrant? {
        savedProjectGrant(for: key, projectKey: project.key, mode: mode)
    }

    private func savedProjectGrant(for key: NativeChatModelSelectionKey, projectKey: String,
                                   mode: NativeAgentApprovalMode) -> NativeChatProjectGrant? {
        guard !key.isVolatile, storedSelection(for: key) == mode,
              mode != .fullAccess || hasSavedFullAccess(for: key), let defaults else { return nil }
        let storageKey = Self.storageKey(Self.projectGrantPrefix, for: key)
        if defaults.object(forKey: storageKey) != nil {
            guard let data = defaults.data(forKey: storageKey),
                  let grant = try? JSONDecoder().decode(NativeChatProjectGrant.self, from: data),
                  grant.version == 1, grant.owner == key.owner, grant.thread == key.thread,
                  grant.mode == mode, grant.projectKey == projectKey,
                  grant.capabilities.isValid, !grant.binding.isEmpty,
                  grant.binding.hasSuffix(":" + projectKey) else { return nil }
            return grant
        }
        // Only canonical legacy Full consent carries evidence of these three
        // capabilities. A menu preference or warning acknowledgement does not.
        guard mode == .fullAccess, hasSavedFullAccess(for: key),
              let binding = defaults.string(forKey: Self.storageKey(Self.fullAccessProjectPrefix, for: key)),
              binding.hasSuffix(":" + projectKey) else { return nil }
        return .init(version: 1, owner: key.owner, thread: key.thread, mode: mode,
            capabilities: .readWriteCommands, projectKey: projectKey, binding: binding)
    }

    func restoredProjectGrant(_ project: RememberedAgentProject, for key: NativeChatModelSelectionKey,
                              mode: NativeAgentApprovalMode) -> NativeChatProjectGrantCapabilities? {
        // The service sealed this key with the bookmark and native identity.
        // Re-reading a bookmark URL's path here can track a moved directory and
        // reject the proof before the native host reports/revokes the changed root.
        guard project.isCurrent,
              let grant = savedProjectGrant(for: key, projectKey: project.projectKey, mode: mode),
              grant.binding == project.binding else { return nil }
        return grant.capabilities
    }

    @discardableResult
    func rememberProjectGrant(_ project: RememberedAgentProject, for key: NativeChatModelSelectionKey,
                              mode: NativeAgentApprovalMode,
                              capabilities: NativeChatProjectGrantCapabilities) -> Bool {
        guard !key.isVolatile, project.isCurrent, capabilities.isValid,
              storedSelection(for: key) == mode,
              mode != .fullAccess || hasSavedFullAccess(for: key), let defaults else { return false }
        let grant = NativeChatProjectGrant(version: 1, owner: key.owner, thread: key.thread,
            mode: mode, capabilities: capabilities, projectKey: project.projectKey, binding: project.binding)
        guard let data = try? JSONEncoder().encode(grant) else { return false }
        let storageKey = Self.storageKey(Self.projectGrantPrefix, for: key)
        let legacyKey = Self.storageKey(Self.fullAccessProjectPrefix, for: key)
        let prior = defaults.object(forKey: storageKey)
        let priorLegacy = defaults.object(forKey: legacyKey)
        defaults.set(data, forKey: storageKey)
        // The modern receipt supersedes legacy broad proof. In particular a
        // later read-only grant can never revive a historical Full capability.
        defaults.removeObject(forKey: legacyKey)
        guard defaults.synchronize(), defaults.data(forKey: storageKey) == data,
              defaults.object(forKey: legacyKey) == nil, project.isCurrent else {
            if let prior { defaults.set(prior, forKey: storageKey) }
            else { defaults.removeObject(forKey: storageKey) }
            if let priorLegacy { defaults.set(priorLegacy, forKey: legacyKey) }
            else { defaults.removeObject(forKey: legacyKey) }
            _ = defaults.synchronize()
            return false
        }
        return true
    }

    func forgetProjectGrant(for key: NativeChatModelSelectionKey) {
        guard !key.isVolatile else { return }
        defaults?.removeObject(forKey: Self.storageKey(Self.projectGrantPrefix, for: key))
        defaults?.removeObject(forKey: Self.storageKey(Self.fullAccessProjectPrefix, for: key))
        _ = defaults?.synchronize()
    }

    func isProjectDisconnected(for key: NativeChatModelSelectionKey) -> Bool {
        disconnectedProjectKeys.contains(key) || (!key.isVolatile &&
            defaults?.bool(forKey: Self.storageKey(Self.projectDisconnectedPrefix, for: key)) == true)
    }

    func setProjectDisconnected(_ disconnected: Bool, for key: NativeChatModelSelectionKey) {
        if disconnected { disconnectedProjectKeys.insert(key) }
        else { disconnectedProjectKeys.remove(key) }
        guard !key.isVolatile else { return }
        let storageKey = Self.storageKey(Self.projectDisconnectedPrefix, for: key)
        if disconnected { defaults?.set(true, forKey: storageKey) }
        else { defaults?.removeObject(forKey: storageKey) }
    }

    func forgetFullAccessProject(for key: NativeChatModelSelectionKey) {
        forgetProjectGrant(for: key)
    }

    func restoreFullAccessProject(_ project: RememberedAgentProject, for key: NativeChatModelSelectionKey) -> Bool {
        restoredProjectGrant(project, for: key, mode: .fullAccess) == .readWriteCommands
    }

    @discardableResult
    func rememberFullAccessProject(_ project: RememberedAgentProject, for key: NativeChatModelSelectionKey) -> Bool {
        guard hasSavedFullAccess(for: key), project.isCurrent, let defaults else { return false }
        let storageKey = Self.storageKey(Self.fullAccessProjectPrefix, for: key)
        let prior = defaults.object(forKey: storageKey)
        defaults.set(project.binding, forKey: storageKey)
        guard defaults.synchronize(), defaults.string(forKey: storageKey) == project.binding else {
            defaults.set(prior ?? "", forKey: storageKey)
            return false
        }
        return true
    }

    private func requireFullAccessFolderIfUnbound(for key: NativeChatModelSelectionKey) {
        let storageKey = Self.storageKey(Self.fullAccessProjectPrefix, for: key)
        if defaults?.object(forKey: storageKey) == nil { defaults?.set("", forKey: storageKey) }
    }

    func selection(for key: NativeChatModelSelectionKey) -> NativeAgentApprovalMode? {
        let mode = selections[key] ?? storedSelection(for: key)
        if mode == .fullAccess, !hasConfirmedFullAccess(for: key) { return nil }
        return mode
    }

    func select(_ mode: NativeAgentApprovalMode, for key: NativeChatModelSelectionKey) {
        if mode == .fullAccess, !hasConfirmedFullAccess(for: key) { return }
        guard selection(for: key) != mode else { return }
        selections[key] = mode
        if !key.isVolatile {
            if mode == .fullAccess { requireFullAccessFolderIfUnbound(for: key) }
            defaults?.set(mode.rawValue, forKey: Self.storageKey(Self.selectionPrefix, for: key))
        }
        observers.removeAll { $0.owner == nil }
        for observer in observers where observer.owner != nil { observer.changed(key, mode) }
    }

    func observe(owner: AnyObject,
                 onChange: @escaping @MainActor (NativeChatModelSelectionKey, NativeAgentApprovalMode) -> Void) {
        observers.removeAll { $0.owner == nil || $0.owner === owner }
        observers.append(.init(owner: owner, changed: onChange))
    }

    private func storedSelection(for key: NativeChatModelSelectionKey) -> NativeAgentApprovalMode? {
        guard !key.isVolatile else { return nil }
        let stored = defaults?.string(forKey: Self.storageKey(Self.selectionPrefix, for: key))
        // Only the legacy mode requires a new explicit Full access choice.
        if stored == "fullAccess" { return .approveForMe }
        return stored.flatMap(NativeAgentApprovalMode.init(rawValue:))
    }

    private static func storageKey(_ prefix: String, for key: NativeChatModelSelectionKey) -> String {
        "\(prefix).\(key.owner).\(key.thread)"
    }
}

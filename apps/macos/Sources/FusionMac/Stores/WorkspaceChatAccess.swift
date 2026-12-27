import Foundation
import FusionCore
import Observation

/// Session capabilities belong to a conversation, never its model choice.
/// Fresh project-open read consent is shared. Each editing and command host is
/// owned by its exact conversation, including hosts restored from Folder Access.
@MainActor @Observable
final class WorkspaceChatAccess {
    let projectReads: NativeAgentWorkspaceAccessStore
    private var sessions: [NativeChatModelSelectionKey: NativeAgentWorkspaceAccessStore] = [:]
    private var order: [NativeChatModelSelectionKey] = []
    private var disconnected: Set<NativeChatModelSelectionKey> = []
    @ObservationIgnored var configure: (NativeAgentWorkspaceAccessStore) -> Void = { _ in }

    init(approvalSettings: NativeAgentApprovalSettings?, approvalPreferences: NativeChatApprovalPreferences? = nil) {
        projectReads = NativeAgentWorkspaceAccessStore(approvalSettings: approvalSettings)
        approvalPreferences?.observe(owner: self) { [weak self] key, mode in
            self?.sessions[key]?.selectChatApprovalMode(mode)
        }
    }

    var all: [NativeAgentWorkspaceAccessStore] { [projectReads] + order.compactMap { sessions[$0] } }
    var reviewOwner: NativeAgentWorkspaceAccessStore? {
        all.first { $0.pendingReview != nil || $0.pendingCommandReview != nil || $0.pendingExternalActionReview != nil }
    }
    /// Chats with a question that a person has to answer.
    var chatsAwaitingReview: Set<UUID> {
        Set(sessions.filter { $0.value.pendingReview != nil || $0.value.pendingCommandReview != nil ||
            $0.value.pendingExternalActionReview != nil }.map(\.key.threadID))
    }
    var isBusy: Bool {
        all.contains { $0.pendingReview != nil || $0.pendingCommandReview != nil || $0.pendingExternalActionReview != nil || $0.isApplying }
    }
    var isChoosing: Bool { all.contains { $0.isChoosing } }

    func access(for key: NativeChatModelSelectionKey?, fallback: NativeAgentWorkspaceAccessStore? = nil) -> NativeAgentWorkspaceAccessStore {
        let reader = fallback ?? projectReads
        guard let key, let store = sessions[key] else { return reader }
        // Cancelling a first upgrade must preserve the already-authorized read
        // capability. Explicit disconnect is the only empty override.
        return store.displayName != nil || store.isPreparingProjectAccess || disconnected.contains(key) ? store : reader
    }

    func choiceError(for key: NativeChatModelSelectionKey?) -> String? {
        key.flatMap { sessions[$0]?.errorMessage } ?? projectReads.errorMessage
    }

    func disconnect(_ key: NativeChatModelSelectionKey) {
        disconnected.insert(key)
        session(for: key).disconnect()
    }

    func reconnect(_ key: NativeChatModelSelectionKey) -> NativeAgentWorkspaceAccessStore {
        disconnected.remove(key)
        return session(for: key)
    }

    func restorationSession(for key: NativeChatModelSelectionKey) -> NativeAgentWorkspaceAccessStore? {
        guard !key.isVolatile, !disconnected.contains(key) else { return nil }
        return session(for: key)
    }

    func session(for key: NativeChatModelSelectionKey) -> NativeAgentWorkspaceAccessStore {
        if let existing = sessions[key] { return existing }
        let store = NativeAgentWorkspaceAccessStore(approvalSettings: projectReads.approvalSettings)
        configure(store)
        sessions[key] = store
        order.append(key)
        return store
    }

    func disconnect(windowID: UUID) {
        for store in all where store.belongs(to: windowID) { store.disconnect() }
    }

    func disconnectAll() {
        for store in all { store.disconnect() }
        sessions.removeAll()
        order.removeAll()
        disconnected.removeAll()
    }
}

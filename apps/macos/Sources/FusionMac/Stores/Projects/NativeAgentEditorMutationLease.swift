import Foundation
import FusionCore

enum NativeAgentCommandEditorScope: Equatable, Sendable {
    case readOnly
    case project(rootPath: String)
    case fullAccess
}

struct NativeAgentCommandTabBlocker: Equatable, Sendable {
    let windowID: UUID
    let paneID: UUID
    let bufferID: UUID
    let sourceGeneration: UUID
    let revision: UInt64
}

@MainActor
struct NativeAgentCommandEditorControls {
    let blockers: @MainActor (ProjectSelectionContext, NativeAgentCommandEditorScope) throws -> [NativeAgentCommandTabBlocker]
    let closeTabs: @MainActor (ProjectSelectionContext, NativeAgentCommandEditorScope, [NativeAgentCommandTabBlocker],
                              @escaping @MainActor () -> Bool) async throws -> Void
    let acquire: @MainActor (ProjectSelectionContext, NativeAgentCommandEditorScope) throws -> NativeAgentEditorMutationLease
}

@MainActor
final class NativeAgentEditorMutationLease {
    private var finish: (() -> Void)?
    private var isSettling = false
    private var releaseRequested = false
    private var settlement: ((NativeAgentMutationDisposition) -> Void)?
    init(settlement: ((NativeAgentMutationDisposition) -> Void)? = nil, finish: @escaping () -> Void) {
        self.settlement = settlement; self.finish = finish
    }
    func settle(_ disposition: NativeAgentMutationDisposition) {
        guard finish != nil, !isSettling else { return }
        let action = settlement; settlement = nil
        isSettling = true
        action?(disposition)
        isSettling = false
        if releaseRequested { releaseRequested = false; release() }
    }
    func release() {
        guard !isSettling else { releaseRequested = true; return }
        // A caller dropping an unsettled write must never leave stale save authority.
        settle(.mayHaveChanged)
        let action = finish; finish = nil; action?()
    }
}

enum NativeAgentEditorMutationError: LocalizedError {
    case busy, openFile, openCommandFiles, dirtyCommandTabs, commandTabsChanged, commandDraftsUnavailable
    var errorDescription: String? {
        switch self {
        case .busy: "Finish the current project or editor operation, then ask the agent to retry."
        case .openCommandFiles: "No command was launched. Close source file tabs—even saved ones—in all Fusion windows, preserving unsaved work with Save or Export Edited Copy. Then ask the agent to retry only the command."
        case .openFile: "This file is open in an editor. Close its editor tab, preserving any unsaved work, then ask the agent to retry."
        case .dirtyCommandTabs: "An editor has unsaved changes to a file this command could change. No command was launched."
        case .commandTabsChanged: "The source tabs changed after they were reviewed. No command was launched."
        case .commandDraftsUnavailable: "Fusion could not keep the edited drafts. No command was launched."
        }
    }
}

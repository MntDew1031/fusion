import FusionCore
import Foundation

@MainActor
extension WorkspaceStore {
    func importBrowserSnapshot(from session: LocalPreviewSession, paneID: UUID) async {
        guard admitsBrowserInteraction(paneID: paneID, session: session), canCreateNewFile,
              let owner = projects else { return }
        let selection = owner.selection
        let text: String
        do {
            text = try await session.pageSnapshotText()
        } catch {
            if !Task.isCancelled, admitsBrowserInteraction(paneID: paneID, session: session) {
                session.navigationIssue = "The current page could not be imported as a text snapshot."
            }
            return
        }
        guard !Task.isCancelled, admitsBrowserInteraction(paneID: paneID, session: session),
              canCreateNewFile, projects === owner, owner.selection == selection else { return }
        if let code = layout.panes.first(where: { $0.kind == .code }) { focus(code.id) }
        else { add(.code) }
        let target = layout.focusedPaneID
        guard projects === owner, owner.selection == selection, canChangeCodeCanvas(paneID: target),
              let editor = owner.editors.pane(paneID: target) else { return }
        do {
            _ = try editor.insertBrowserSnapshot(text: text)
            requestCodeEditorReveal(paneID: target)
        } catch { errorMessage = error.localizedDescription }
    }

    func openDiskVersion(of buffer: EditorBufferStore, paneID: UUID) {
        guard let owner = projects, let selection = owner.selection,
              let pane = owner.editors.pane(paneID: paneID), pane.selectedBuffer === buffer,
              let saves = owner.sourceSaves, saves.state == .conflict, saves.bufferID == buffer.id,
              let source = buffer.document.source,
              canChangeCodeCanvas(paneID: paneID),
              owner.isSourceSaveEligible(bufferID: buffer.id, paneID: paneID) else { return }
        guard let discovery = owner.makeQuickOpenDiscovery(paneID: paneID) else {
            errorMessage = "The file search is busy. Try opening the disk version again."
            return
        }
        let generation = buffer.sourceGeneration
        let originIsCurrent = { [weak self, weak owner, weak pane, weak buffer, weak saves] in
            guard let self, let owner, let pane, let buffer, let saves else { return false }
            return self.projects === owner && owner.selection == selection &&
                owner.editors.pane(paneID: paneID) === pane && pane.buffers.contains { $0 === buffer } &&
                buffer.sourceGeneration == generation && saves.state == .conflict &&
                saves.bufferID == buffer.id && self.canChangeCodeCanvas(paneID: paneID)
        }
        discovery.start { [weak self, weak discovery] entries, status in
            guard let self, let discovery else { return }
            guard originIsCurrent() else { discovery.retire(); return }
            if let entry = entries.first(where: { $0.id.relativePath == source.relativePath }),
               self.openProjectFile(entry, paneID: paneID, discovery: discovery, isOriginCurrent: originIsCurrent) {
                discovery.retire()
            } else if status != .searching {
                discovery.retire()
                self.errorMessage = "Couldn’t open the disk version. Your draft is still open."
            }
        }
    }

    /// The Explorer / Quick Open activation is the exact native file intent. Completion
    /// transfers only the verified bounded snapshot through the source registry.
    @discardableResult
    func openProjectFile(_ entry: ProjectEntry, paneID: UUID,
                         discovery: ProjectQuickOpenDiscovery? = nil,
                         isOriginCurrent: @escaping () -> Bool = { true },
                         reuseExistingSource: Bool = false, sourceLine: Int? = nil) -> Bool {
        guard sourceLine.map({ $0 > 0 }) ?? true, isOriginCurrent(), canAdmitOpenFile(paneID: paneID, entry: entry, discovery: discovery) else { return false }
        guard let owner = projects, let selection = owner.selection,
              let pane = owner.editors.pane(paneID: paneID) else { return false }
        if reuseExistingSource,
           let existing = pane.buffers.first(where: { buffer in
               guard let source = buffer.document.source else { return false }
               return owner.isSourceSaveEligible(bufferID: buffer.id, paneID: paneID) &&
                   source.relativePath == entry.id.relativePath &&
                   source.fileIdentity == entry.fileIdentity
           }) {
            do { try pane.select(existing.id, isOriginCurrent: isOriginCurrent) } catch { return false }
            guard isOriginCurrent(), projects === owner, owner.selection == selection,
                  pane.selectedBuffer === existing, owner.isSourceSaveEligible(bufferID: existing.id, paneID: paneID) else { return false }
            if let sourceLine {
                _ = revealSourceLine(sourceLine, buffer: existing, paneID: paneID, isOriginCurrent: isOriginCurrent)
            }
            guard isOriginCurrent(), projects === owner, owner.selection == selection,
                  pane.selectedBuffer === existing else { return false }
            destination = .code
            recordKeyboardFocus(paneID)
            focus(paneID)
            requestCodeEditorReveal(paneID: paneID)
            return true
        }
        let ready: (UUID, UUID) -> Void = { [weak self, weak owner, weak pane] previewID, documentID in
            guard let self, let owner, let pane, isOriginCurrent(),
                  !self.isClosed, !self.isInputFrozen, self.nativeCloseIsProtected(),
                  self.projects === owner, owner.selection == selection,
                  owner.editors.pane(paneID: paneID) === pane, !pane.isRetired else { return }
            self.openPreviewInEditor(paneID: paneID, previewID: previewID, documentID: documentID,
                                     isOriginCurrent: isOriginCurrent, sourceLine: sourceLine)
        }
        let accepted: Bool
        if let discovery, discovery.owner === owner, discovery.targetPaneID == paneID,
           discovery.selection == owner.selection, discovery.contains(entry) {
            accepted = owner.requestDiscoveredFileInEditor(entry, discovery: discovery, onReadReady: ready)
        } else {
            accepted = owner.requestFileInEditor(entry, paneID: paneID, onReadReady: ready)
        }
        if accepted {
            destination = .code
            recordKeyboardFocus(paneID)
            focus(paneID)
            // An admitted read can fail; reveal its progress and explicit Close too.
            requestCodeEditorReveal(paneID: paneID)
        }
        return accepted
    }

    /// Navigation uses the retained current document, including unsaved edits.
    /// The output's line number is a hint, never a historical content snapshot.
    @discardableResult
    func revealSourceLine(_ line: Int, buffer: EditorBufferStore, paneID: UUID,
                          isOriginCurrent: @escaping () -> Bool) -> Bool {
        guard let owner = projects, let selection = owner.selection,
              let pane = owner.editors.pane(paneID: paneID) else { return false }
        let session = buffer.session
        let revision = buffer.document.revision
        let sourceGeneration = buffer.sourceGeneration
        let current = { [weak self, weak owner, weak pane, weak buffer, weak session] in
            guard let self, let owner, let pane, let buffer, let session else { return false }
            return isOriginCurrent() && !self.isClosed && !self.isInputFrozen && !self.hasConfirmationBlockingProjectRead &&
                self.nativeCloseIsProtected() && self.nativeCompositionIsClear() && self.isPaneVisible(paneID) &&
                self.layout.panes.contains(where: { $0.id == paneID && $0.kind == .code }) &&
                self.projects === owner && owner.phase == .idle && owner.selection == selection &&
                owner.editors.pane(paneID: paneID) === pane && !pane.isRetired &&
                !pane.isEditingSuspended && !pane.hasActiveCloseTransaction && pane.pendingClose == nil &&
                pane.selectedBuffer === buffer && buffer.session === session &&
                buffer.document.revision == revision && buffer.sourceGeneration == sourceGeneration &&
                owner.isSourceSaveEligible(bufferID: buffer.id, paneID: paneID)
        }
        guard current() else { return false }
        let revealed = session.revealSourceLine(line, isCurrent: current)
        if !revealed, current() {
            errorMessage = "The file is open, but line \(line) could not be selected in the current editor text."
        }
        return revealed
    }

    /// Centralized admission predicate for opening a project file in an editor pane.
    func canAdmitOpenFile(paneID: UUID, entry: ProjectEntry,
                         discovery: ProjectQuickOpenDiscovery? = nil) -> Bool {
        guard !isClosed, !isInputFrozen, !hasConfirmationBlockingProjectRead,
              nativeCloseIsProtected(), nativeCompositionIsClear(),
              isPaneVisible(paneID),
              layout.panes.contains(where: { $0.id == paneID && $0.kind == .code }),
              let owner = projects,
              let selection = owner.selection,
              owner.phase == .idle,
              owner.canRequestFilePreview,
              let tree = owner.trees[paneID],
              tree.context == ProjectTreeStore.Context(profileID: selection.profileID,
                  grantID: selection.grantID, grantRevision: selection.grantRevision,
                  rootIdentity: selection.rootIdentity),
              !tree.isResetting,
              tree.containsCurrent(entry) || (discovery?.owner === owner &&
                  discovery?.selection == selection && discovery?.targetPaneID == paneID &&
                  discovery?.contains(entry) == true),
              let pane = owner.editors.pane(paneID: paneID),
              !pane.isRetired, !pane.isEditingSuspended else {
            return false
        }
        return true
    }
}

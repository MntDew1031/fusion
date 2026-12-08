import Foundation
import FusionCore
import Observation

@MainActor
@Observable
final class WorkspaceQuickOpenStore {
    private(set) var presentationID: UUID?
    var isPresented = false
    var query = "" {
        didSet {
            if !query.utf8.elementsEqual(oldValue.utf8) {
                fileReference = nil
                sourceLine = nil
                filterItems(resetSelection: true)
            }
        }
    }
    private(set) var fileReference: ChatFileReference?
    private(set) var sourceLine: Int?
    @ObservationIgnored private var referenceIsCurrent: (() -> Bool)?

    /// The reference names a root-relative path, never a fuzzy basename intent.
    func bindFileReference(_ reference: ChatFileReference, sourceLine: Int? = nil,
                           isCurrent: @escaping () -> Bool) {
        query = reference.relativeComponents.joined(separator: "/")
        fileReference = reference
        self.sourceLine = sourceLine
        referenceIsCurrent = isCurrent
        filterItems(resetSelection: true)
    }

    private(set) var targetPaneID: UUID?
    private(set) weak var capturedOwner: ProjectWindowStore?
    private(set) weak var capturedTree: ProjectTreeStore?
    private(set) var capturedSelection: ProjectSelectionContext?
    private(set) var discoveryStatus: ProjectQuickOpenDiscovery.Status = .searching
    @ObservationIgnored private(set) var discovery: ProjectQuickOpenDiscovery?
    @ObservationIgnored private var discoveryRetirement: Task<Void, Never>?
    @ObservationIgnored private var discoveryStartPump: Task<Void, Never>?

    private(set) var indexedFiles: [QuickOpenFileItem] = []
    private(set) var filteredItems: [QuickOpenFileItem] = []
    var selectedIndex = 0

    var selectedItem: QuickOpenFileItem? {
        guard filteredItems.indices.contains(selectedIndex) else { return nil }
        return filteredItems[selectedIndex]
    }

    func present(targetPaneID: UUID, owner: ProjectWindowStore, tree: ProjectTreeStore, selection: ProjectSelectionContext, workspace: WorkspaceStore) {
        // Enforce the exact production-ready tuple before presenting
        guard !workspace.isClosed, !workspace.isInputFrozen, !workspace.hasPendingConfirmation,
              workspace.nativeCompositionIsClear(), !workspace.terminals.hasMarkedText,
              workspace.nativeCloseIsProtected(),
              workspace.projects === owner,
              owner.phase == .idle,
              owner.canRequestFilePreview,
              owner.selection == selection,
              owner.trees[targetPaneID] === tree,
              tree.context == ProjectTreeStore.Context(profileID: selection.profileID,
                  grantID: selection.grantID, grantRevision: selection.grantRevision,
                  rootIdentity: selection.rootIdentity),
              !tree.isResetting,
              let pane = owner.editors.pane(paneID: targetPaneID),
              !pane.isRetired, !pane.isEditingSuspended else { return }

        retireDiscovery()
        fileReference = nil
        sourceLine = nil
        referenceIsCurrent = nil
        self.targetPaneID = targetPaneID
        self.capturedOwner = owner
        self.capturedTree = tree
        self.capturedSelection = selection

        presentationID = UUID()
        isPresented = true
        query = ""
        selectedIndex = 0

        // Re-evaluate immediately before indexing
        guard !workspace.isClosed, !workspace.isInputFrozen, !workspace.hasPendingConfirmation,
              workspace.nativeCloseIsProtected(),
              workspace.projects === owner,
              owner.phase == .idle,
              owner.canRequestFilePreview,
              owner.selection == selection,
              owner.trees[targetPaneID] === tree,
              tree.context == ProjectTreeStore.Context(profileID: selection.profileID,
                  grantID: selection.grantID, grantRevision: selection.grantRevision,
                  rootIdentity: selection.rootIdentity),
              !tree.isResetting else {
            reset()
            return
        }

        // Seed exclusively from the validated tree's loaded files
        let items = tree.loadedRegularFiles.map { QuickOpenFileItem(entry: $0, selection: selection) }
        setIndexedFiles(items)
        discoveryStatus = .searching
        scheduleDiscovery(workspace: workspace)
    }

    /// Evaluates whether the currently presented state is still valid for the active workspace.
    func isCurrent(workspace: WorkspaceStore) -> Bool {
        guard isPresented, referenceIsCurrent?() != false,
              let targetPaneID,
              let capturedOwner,
              let capturedTree,
              let capturedSelection,
              !workspace.isClosed,
              !workspace.isInputFrozen,
              !workspace.hasPendingConfirmation,
              workspace.nativeCloseIsProtected(),
              workspace.projects === capturedOwner,
              capturedOwner.phase == .idle,
              capturedOwner.canRequestFilePreview,
              capturedOwner.selection == capturedSelection,
              capturedOwner.trees[targetPaneID] === capturedTree,
              capturedTree.context == ProjectTreeStore.Context(profileID: capturedSelection.profileID,
                  grantID: capturedSelection.grantID, grantRevision: capturedSelection.grantRevision,
                  rootIdentity: capturedSelection.rootIdentity),
              !capturedTree.isResetting,
              let pane = capturedOwner.editors.pane(paneID: targetPaneID),
              !pane.isRetired, !pane.isEditingSuspended else {
            return false
        }
        return true
    }

    func dismiss() {
        fileReference = nil
        sourceLine = nil
        referenceIsCurrent = nil
        retireDiscovery()
        presentationID = nil
        isPresented = false
        query = ""
        indexedFiles = []
        filteredItems = []
        targetPaneID = nil
        capturedOwner = nil
        capturedTree = nil
        capturedSelection = nil
    }

    func dismissIfStale(workspace: WorkspaceStore, presentationID expected: UUID?) {
        guard let expected, presentationID == expected, !isCurrent(workspace: workspace) else { return }
        dismiss()
    }

    func reset() {
        fileReference = nil
        sourceLine = nil
        referenceIsCurrent = nil
        retireDiscovery()
        presentationID = nil
        isPresented = false
        query = ""
        indexedFiles = []
        filteredItems = []
        selectedIndex = 0
        targetPaneID = nil
        capturedOwner = nil
        capturedTree = nil
        capturedSelection = nil
    }

    private func retireDiscovery() {
        if let discovery { discoveryRetirement = discovery.retire() }
        discovery = nil
    }

    /// One coalescing waiter prevents repeated Cmd+P/Escape from accumulating
    /// scans blocked on a lease. Only the latest live presentation starts after
    /// the previous original scan and tree cleanup have actually settled.
    private func scheduleDiscovery(workspace: WorkspaceStore) {
        guard discoveryStartPump == nil else { return }
        let priorRetirement = discoveryRetirement
        discoveryStartPump = Task { [weak self, weak workspace] in
            await priorRetirement?.value
            guard let self else { return }
            defer { self.discoveryStartPump = nil }
            guard let workspace else { return }
            self.dismissIfStale(workspace: workspace, presentationID: self.presentationID)
            guard self.isCurrent(workspace: workspace),
                  let owner = self.capturedOwner, let paneID = self.targetPaneID,
                  let selection = self.capturedSelection,
                  let presentationID = self.presentationID,
                  let discovery = owner.makeQuickOpenDiscovery(paneID: paneID) else { return }
            self.discovery = discovery
            discovery.start { [weak self, weak workspace, weak discovery] entries, status in
                guard let self, let workspace, let discovery,
                      self.discovery === discovery, self.presentationID == presentationID else { return }
                self.dismissIfStale(workspace: workspace, presentationID: presentationID)
                guard self.isCurrent(workspace: workspace), discovery.isCurrent else { return }
                // Prefer newly read exact metadata when the visible Explorer
                // still holds an earlier observation of the same path.
                let seen = Set(entries.map(\.id))
                let seeds = self.capturedTree?.loadedRegularFiles.filter { !seen.contains($0.id) } ?? []
                self.setIndexedFiles((entries + seeds).map { QuickOpenFileItem(entry: $0, selection: selection) })
                self.discoveryStatus = status
                self.openExactReferenceIfAvailable(workspace: workspace)
            }
        }
    }

    func captureOriginValidator() -> () -> Bool { referenceIsCurrent ?? { true } }

    private func openExactReferenceIfAvailable(workspace: WorkspaceStore) {
        guard fileReference != nil, isCurrent(workspace: workspace),
              filteredItems.count == 1, let item = filteredItems.first,
              let targetPaneID else { return }
        // Admission transfers the original discovery membership into the existing
        // native preview intent before retiring discovery, exactly as Return does.
        guard workspace.openProjectFile(item.entry, paneID: targetPaneID, discovery: discovery,
                                        isOriginCurrent: captureOriginValidator(), reuseExistingSource: true,
                                        sourceLine: sourceLine) else { return }
        dismiss()
        workspace.focus(targetPaneID)
    }

    func drainDiscovery() async {
        reset()
        let pump = discoveryStartPump
        let retirement = discoveryRetirement
        await pump?.value
        await retirement?.value
    }

    func waitForDiscoveryScan() async {
        await discoveryStartPump?.value
        await discovery?.waitForScan()
    }

    func selectNext() {
        guard !filteredItems.isEmpty else { return }
        selectedIndex = min(selectedIndex + 1, filteredItems.count - 1)
    }

    func selectPrevious() {
        guard !filteredItems.isEmpty else { return }
        selectedIndex = max(selectedIndex - 1, 0)
    }

    func setIndexedFiles(_ items: [QuickOpenFileItem]) {
        var seen = Set<ProjectNodeID>()
        var unique: [QuickOpenFileItem] = []
        for item in items {
            if seen.insert(item.id).inserted {
                unique.append(item)
            }
        }
        // Deterministic total sort order shared with equal-score query ranking
        unique.sort(by: Self.compareItems)
        indexedFiles = unique
        filterItems()
    }

    func filterItems(resetSelection: Bool = false) {
        let preservedID = resetSelection ? nil : selectedItem?.id
        let fallbackIndex = resetSelection ? 0 : selectedIndex

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let fileReference {
            let bytes = fileReference.relativeComponents.map { Data($0.utf8) }
            filteredItems = indexedFiles.filter { item in
                item.entry.id.relativePath.components.map(\.bytes) == bytes
            }
        } else if trimmed.isEmpty {
            // Empty query takes first 50 deterministically sorted items
            filteredItems = Array(indexedFiles.prefix(50))
        } else {
            let scored = indexedFiles.compactMap { item -> (QuickOpenFileItem, Int)? in
                guard let score = Self.matchScore(query: trimmed, item: item) else { return nil }
                return (item, score)
            }
            let sorted = scored.sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return Self.compareItems(lhs.0, rhs.0)
            }
            filteredItems = Array(sorted.prefix(50).map(\.0))
        }

        if filteredItems.isEmpty {
            selectedIndex = 0
        } else if let preservedID,
                  let matchIndex = filteredItems.firstIndex(where: { $0.id == preservedID }) {
            selectedIndex = matchIndex
        } else {
            selectedIndex = min(max(0, fallbackIndex), filteredItems.count - 1)
        }
    }

    static func matchScore(query: String, item: QuickOpenFileItem) -> Int? {
        let q = query.lowercased()
        let name = item.displayName.lowercased()
        let path = item.relativePathString.lowercased()

        if name == q { return 1000 }
        if name.hasPrefix(q) { return 600 }
        if name.contains(q) { return 400 }
        if path.contains(q) { return 250 }

        if isSubsequence(q, in: name) { return 150 }
        if isSubsequence(q, in: path) { return 80 }

        return nil
    }

    private static func isSubsequence(_ pattern: String, in target: String) -> Bool {
        var pIdx = pattern.startIndex
        var tIdx = target.startIndex
        while pIdx < pattern.endIndex && tIdx < target.endIndex {
            if pattern[pIdx] == target[tIdx] {
                pIdx = pattern.index(after: pIdx)
            }
            tIdx = target.index(after: tIdx)
        }
        return pIdx == pattern.endIndex
    }


    // MARK: - Deterministic Total Comparator

    /// Total comparator shared by empty-query and equal-score sorting:
    /// 1. Localized display-name compare (`localizedStandardCompare`)
    /// 2. On `orderedSame`, localized relative-path compare (`localizedStandardCompare`)
    /// 3. On `orderedSame`, raw relative-path component bytes (preserving case and Unicode identity)
    /// 4. On `orderedSame`, project grant ID (guaranteeing strict total order across grants)
    static func compareItems(_ lhs: QuickOpenFileItem, _ rhs: QuickOpenFileItem) -> Bool {
        let nameResult = lhs.displayName.localizedStandardCompare(rhs.displayName)
        if nameResult != .orderedSame {
            return nameResult == .orderedAscending
        }

        let pathResult = lhs.relativePathString.localizedStandardCompare(rhs.relativePathString)
        if pathResult != .orderedSame {
            return pathResult == .orderedAscending
        }

        let bytesResult = compareRawPathComponents(
            lhs.entry.id.relativePath.components,
            rhs.entry.id.relativePath.components
        )
        if bytesResult != .orderedSame {
            return bytesResult == .orderedAscending
        }

        let grantL = lhs.entry.id.grantID.rawValue.uuidString
        let grantR = rhs.entry.id.grantID.rawValue.uuidString
        if grantL != grantR {
            return grantL < grantR
        }

        return false
    }

    /// Compares sequences of path components by their raw byte content without normalization.
    static func compareRawPathComponents(_ lhs: [ProjectRawName], _ rhs: [ProjectRawName]) -> ComparisonResult {
        for (lComp, rComp) in zip(lhs, rhs) {
            let byteResult = compareDataBytes(lComp.bytes, rComp.bytes)
            if byteResult != .orderedSame {
                return byteResult
            }
        }
        if lhs.count < rhs.count { return .orderedAscending }
        if lhs.count > rhs.count { return .orderedDescending }
        return .orderedSame
    }

    /// Compares two `Data` buffers byte-by-byte unsigned, falling through to length.
    static func compareDataBytes(_ lhs: Data, _ rhs: Data) -> ComparisonResult {
        for (lByte, rByte) in zip(lhs, rhs) {
            if lByte < rByte { return .orderedAscending }
            if lByte > rByte { return .orderedDescending }
        }
        if lhs.count < rhs.count { return .orderedAscending }
        if lhs.count > rhs.count { return .orderedDescending }
        return .orderedSame
    }
}

import FusionCore
import SwiftUI

@MainActor
@Observable
final class NativeProjectMention {
    struct Input: Equatable {
        let draft: String
        let selection: ProjectSelectionContext?
        let target: WorkspaceStore.ProjectChatContextTarget?
        let owner: ObjectIdentifier?
        let showsHidden: Bool
    }

    private struct Query {
        let start: String.Index
        let text: String

        init?(_ draft: String) {
            guard let start = draft.lastIndex(of: "@"),
                  start == draft.startIndex || draft[draft.index(before: start)].isWhitespace else { return nil }
            let suffix = draft[draft.index(after: start)...]
            guard !suffix.isEmpty, suffix.utf8.count <= 128,
                  !suffix.contains(where: \.isWhitespace) else { return nil }
            self.start = start
            text = String(suffix)
        }
    }

    private(set) var rows: [QuickOpenFileItem] = []
    private(set) var highlighted: ProjectNodeID?
    private(set) var isSearching = false
    private(set) var refusal: String?
    private var input: Input?
    private var dismissed: Input?
    @ObservationIgnored private var discovery: ProjectQuickOpenDiscovery?
    @ObservationIgnored private var indexedFiles: [QuickOpenFileItem] = []

    var isOpen: Bool { input != nil }

    static func input(workspace: WorkspaceStore, chat: NativeChatPaneStore) -> Input {
        let owner = workspace.projects
        let archived = chat.selectedThreadID.map { workspace.chatLibrary?.archivedChatIDs.contains($0) == true } ?? false
        let target = workspace.layout.focusedPaneID == chat.paneID && !archived
            ? workspace.projectChatContextTarget(for: chat) : nil
        let selection = target != nil && !workspace.isInputFrozen && !workspace.quickOpen.isPresented &&
            owner?.canChooseFolder == true && workspace.chatProjectMatchesSelection(paneID: chat.paneID)
            ? owner?.selection : nil
        return .init(draft: chat.draft, selection: selection, target: target,
                     owner: owner.map(ObjectIdentifier.init), showsHidden: owner?.showHidden == true)
    }

    func update(_ next: Input, workspace: WorkspaceStore) {
        guard let selection = next.selection, let target = next.target, let owner = workspace.projects,
              Query(next.draft) != nil else {
            dismissed = nil
            close()
            return
        }
        guard next != dismissed else { return }
        dismissed = nil
        if discovery?.isCurrent != true || input?.target != target || input?.selection != selection ||
            input?.showsHidden != next.showsHidden || input?.owner != next.owner {
            close()
            guard let scan = owner.makeQuickOpenDiscovery(paneID: target.paneID, purpose: .composerReference) else { return }
            discovery = scan
            input = next
            isSearching = true
            scan.start { [weak self, weak scan] entries, status in
                guard let self, let scan, discovery === scan, scan.isCurrent else { return }
                indexedFiles = entries.map { QuickOpenFileItem(entry: $0, selection: nil) }
                isSearching = status == .searching
                filterRows()
            }
        } else {
            if input?.draft != next.draft { highlighted = nil; refusal = nil }
            input = next
            filterRows()
        }
    }

    func close() {
        discovery?.retire()
        discovery = nil
        input = nil
        indexedFiles = []
        rows = []
        highlighted = nil
        isSearching = false
        refusal = nil
    }

    private func filterRows() {
        guard let draft = input?.draft, let query = Query(draft) else { return }
        let ranked = indexedFiles.compactMap { item -> (item: QuickOpenFileItem, score: Int)? in
            guard let score = WorkspaceQuickOpenStore.matchScore(query: query.text, item: item) else { return nil }
            return (item, score)
        }
        let sorted = ranked.sorted { lhs, rhs in
            lhs.score == rhs.score ? WorkspaceQuickOpenStore.compareItems(lhs.item, rhs.item) : lhs.score > rhs.score
        }
        rows = sorted.prefix(6).map { $0.item }
        if !rows.contains(where: { $0.id == highlighted }) { highlighted = nil }
    }

    @discardableResult
    func pick(_ item: QuickOpenFileItem, workspace: WorkspaceStore, chat: NativeChatPaneStore) -> Bool {
        guard let input, input == Self.input(workspace: workspace, chat: chat), let target = input.target,
              let discovery, let query = Query(chat.draft), rows.contains(item) else { return false }
        if let error = workspace.addMentionToChat(item.entry, discovery: discovery, target: target) {
            refusal = error
            return false
        }
        chat.draft = String(chat.draft[..<query.start])
        close()
        return true
    }

    func handle(_ key: NativeSkillSlashList.Key, workspace: WorkspaceStore,
                chat: NativeChatPaneStore, focus: () -> Void) -> Bool {
        guard isOpen else { return false }
        switch key {
        case .escape: dismissed = input; close(); return true
        case .up, .down:
            guard !rows.isEmpty else { return false }
            let step: Int = if case .up = key { -1 } else { 1 }
            if let index = rows.firstIndex(where: { $0.id == highlighted }) {
                highlighted = rows[(index + step + rows.count) % rows.count].id
            } else {
                highlighted = (step < 0 ? rows.last : rows.first)?.id
            }
            return true
        case .return:
            guard let item = rows.first(where: { $0.id == highlighted }) else { return false }
            if pick(item, workspace: workspace, chat: chat) { focus() }
            return true
        }
    }
}

struct NativeProjectMentionList: View {
    let list: NativeProjectMention
    let pick: (QuickOpenFileItem) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            if let refusal = list.refusal {
                Text(refusal).font(.caption).foregroundStyle(Spectrum.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if list.rows.isEmpty {
                Text(list.isSearching ? "Finding project files…" : "No matching files in this project.")
                    .font(.callout).foregroundStyle(Spectrum.secondary)
            }
            ForEach(list.rows) { item in
                Button {
                    pick(item)
                } label: {
                    Label(item.relativePathString, systemImage: "doc")
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Spectrum.Space.sm)
                        .padding(.vertical, Spectrum.Space.xs)
                        .background(list.highlighted == item.id ? Spectrum.raised : .clear,
                                    in: RoundedRectangle(cornerRadius: Spectrum.Radius.sm))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chat.composer.projectMention.proposal." + item.relativePathString)
            }
        }
        .padding(Spectrum.Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Spectrum.menu, in: RoundedRectangle(cornerRadius: Spectrum.Radius.xxl))
        .overlay {
            RoundedRectangle(cornerRadius: Spectrum.Radius.xxl)
                .strokeBorder(Spectrum.separator, lineWidth: 1).allowsHitTesting(false)
        }
        .shadow(color: Spectrum.shadow, radius: 12, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Project files")
    }
}

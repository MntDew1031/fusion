import FusionCore
import SwiftUI

/// Flat native rows with per-directory progress. A regular-file row is an
/// explicit native IDE open intent; it never grants agent access.
struct ProjectTreeView: View {
    let tree: ProjectTreeStore
    let title: String
    let rootPath: String?
    let makeDiscovery: () -> ProjectQuickOpenDiscovery?
    let onChooseFolder: () -> Void
    let onShowHidden: (Bool) async -> Void
    let onFocus: () -> Void
    var canReadFile = false
    var onReadFile: (ProjectEntry) -> Void = { _ in }
    var onReadDiscoveredFile: (ProjectRepositorySearch.Hit, ProjectQuickOpenDiscovery) -> Void = { _, _ in }
    var onAddFileContext: ((ProjectEntry) -> String?)? = nil
    var onAddSearchContext: ((ProjectRepositorySearch.Hit, ProjectQuickOpenDiscovery) -> String?)? = nil
    var readActionTitle = "Open File"
    var canRunFileActions = false
    var onFileAction: (NativeProjectFileActionsSheet.Action) -> Void = { _ in }
    var deckSearchRequest: WorkspaceStore.DeckProjectRequest? = nil
    var onDeckSearchRevealed: (WorkspaceStore.DeckProjectRequest) -> Void = { _ in }
    @FocusState private var hasKeyboardFocus: Bool
    @FocusState private var searchHasFocus: Bool
    @State private var excludedToExpand: ProjectEntry?
    @State private var isConfirmingExcluded = false
    @State private var treeWidth: CGFloat = 280
    @State private var search = ""
    @State private var searchMode = ProjectRepositorySearch.Mode.names
    @State private var searchResults: [ProjectRepositorySearch.Hit] = []
    @State private var searchProgress: ProjectRepositorySearch.Progress?
    @State private var discovery: ProjectQuickOpenDiscovery?
    @State private var discoveryRequest: SearchRequest?
    @State private var retirement: Task<Void, Never>?
    @State private var searchStart: Task<Void, Never>?
    @State private var searchGeneration = UUID()
    @State private var searchUnavailable = false
    @State private var searchCancelled = false
    @State private var searchVisible = false
    @State private var contextRefusal: String?

    private struct SearchRequest: Equatable {
        let query: String
        let mode: ProjectRepositorySearch.Mode
    }

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var searchRequest: SearchRequest { .init(query: query, mode: searchMode) }
    private var isSearching: Bool {
        !searchUnavailable && !searchCancelled && (searchProgress?.status == nil || searchProgress?.status == .searching)
    }

    private var selection: Binding<ProjectNodeID?> {
        Binding(get: { tree.selection }, set: { id in
            tree.select(tree.visibleRows.first { $0.id == id }?.entry)
            onFocus()
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Label(title, systemImage: "folder")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .help(title)
                Spacer(minLength: 4)
                Menu {
                    Group {
                        Button("New File…") { onFileAction(.create(directory: false)) }
                        Button("New Folder…") { onFileAction(.create(directory: true)) }
                        Button("Import Copy…") { onFileAction(.importCopy) }
                    }.disabled(!canRunFileActions)
                    if let entry = selectedEntry, canActOn(entry) {
                        Divider()
                        fileActions(for: entry)
                    }
                    Divider()
                    Button(readActionTitle) {
                        if let entry = selectedFile { onReadFile(entry) }
                    }
                    .disabled(!canReadFile || selectedFile == nil)
                    if let entry = selectedFile { addFileContextButton(entry) }
                    Divider()
                    Toggle("Show Hidden Files", isOn: Binding(get: { tree.showHidden }, set: { visible in
                        stopSearch()
                        Task { await onShowHidden(visible); startSearch() }
                    }))
                    Button("Refresh Folder", systemImage: "arrow.clockwise") {
                        stopSearch()
                        Task { await tree.refresh(.root); startSearch() }
                    }
                    .disabled(tree.isResetting || !tree.expanded.contains(.root))
                    Divider()
                    Button("Choose Another Folder…", action: onChooseFolder)
                } label: {
                    Label("Project options", systemImage: "ellipsis")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .labelStyle(.iconOnly)
                .fixedSize()
                .help("Project options")
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            Text(rootPath ?? "Folder path unavailable")
                .font(.system(size: 11)).foregroundStyle(Spectrum.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12).padding(.bottom, 4)
            ProjectFileOriginLabel(.thisMac)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.bottom, 6)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(Spectrum.secondary)
                TextField("Search project…", text: $search)
                    .focused($searchHasFocus)
                    .textFieldStyle(.plain)
                    .focusEffectDisabled()
                    .accessibilityLabel("Search project")
                    .accessibilityIdentifier("project.repositorySearch.query")
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).focusEffectDisabled().accessibilityLabel("Clear project search")
                }
            }
            .font(.system(size: 12))
            .padding(.horizontal, Spectrum.Space.sm).frame(minHeight: Spectrum.Metric.control)
            .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.sm, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Spectrum.Radius.sm, style: .continuous)
                    .strokeBorder(Spectrum.subtleSeparator, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .fusionKeyboardFocusRing(isFocused: searchHasFocus, cornerRadius: Spectrum.Radius.sm)
            .padding(.horizontal, 10).padding(.bottom, 5)
            Picker("Search mode", selection: $searchMode) {
                ForEach(ProjectRepositorySearch.Mode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Repository search mode")
            .accessibilityIdentifier("project.repositorySearch.mode")
            .padding(.horizontal, 10).padding(.bottom, 7)
            if let contextRefusal {
                Text(contextRefusal)
                    .font(.caption).foregroundStyle(Spectrum.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.bottom, 7)
                    .accessibilityIdentifier("project.chatContext.refusal")
            }
            Divider()

            if query.isEmpty { treeList }
            else {
                VSplitView {
                    searchList.frame(minHeight: 90, idealHeight: 180)
                    treeList.frame(minHeight: 70)
                }
            }
        }
        .onAppear { tree.openRoot(); searchVisible = true; startSearch() }
        .onChange(of: deckSearchRequest, initial: true) { _, request in
            guard let request else { return }
            searchMode = request.action == .searchSymbols ? .symbols : .contents
            searchHasFocus = true
            onDeckSearchRevealed(request)
        }
        .onDisappear { searchVisible = false; stopSearch() }
        .onChange(of: query) { _, _ in restartSearch() }
        .onChange(of: searchMode) { _, _ in restartSearch() }
        .onChange(of: tree.context) { _, _ in search = ""; contextRefusal = nil; stopSearch() }
        .onChange(of: tree.isResetting) { _, resetting in
            if resetting { stopSearch() } else { startSearch() }
        }
        .onChange(of: canReadFile) { _, available in
            if discovery?.isCurrent == false { stopSearch() }
            if available { startSearch() }
        }
        .confirmationDialog("Expand excluded folder?", isPresented: $isConfirmingExcluded, titleVisibility: .visible) {
            if let entry = excludedToExpand {
                Button("Expand \(entry.displayName)") {
                    tree.expand(entry, includingExcluded: true)
                    excludedToExpand = nil
                }
            }
            Button("Cancel", role: .cancel) { excludedToExpand = nil }
        } message: {
            Text("Only names and file types will be listed. No files are read or sent to an agent.")
        }
    }

    private var treeList: some View {
        let loadingDescription = tree.firstRootRowMilliseconds.map {
            "First tree row in \($0) ms · \(tree.directories[.root]?.entries.count ?? 0) root rows · \(tree.directories.count) loaded folders"
        } ?? ""
        return List(selection: selection) {
            ForEach(items) { item in
                switch item {
                case .entry(let entry, let depth):
                    entryRow(entry, depth: depth).tag(entry.id)
                        .onAppear { if depth == 0 { tree.recordFirstVisibleRootRow(entry) } }
                case .status(let path, let phase, let depth):
                    ProjectTreeStatusView(phase: phase, hasRows: !(tree.directories[path]?.entries.isEmpty ?? true),
                        load: { tree.openRoot() }, more: { tree.continueScanning(path) },
                        retry: { Task { await tree.refresh(path) } })
                        .padding(.leading, indentation(depth) + 24)
                        .listRowSeparator(.hidden)
                }
            }
        }
        .listStyle(.plain)
        .background(GeometryReader { geometry in
            Color.clear.onAppear { treeWidth = geometry.size.width }
                .onChange(of: geometry.size.width) { _, width in treeWidth = width }
        })
        .scrollContentBackground(.hidden)
        .focused($hasKeyboardFocus)
        .accessibilityLabel("\(title) project files")
        .accessibilityValue(Text(verbatim: loadingDescription))
        .onChange(of: hasKeyboardFocus) { _, focused in if focused { onFocus() } }
        .onKeyPress(.rightArrow) { moveRight() }
        .onKeyPress(.leftArrow) { moveLeft() }
        .onKeyPress(.return) {
            guard canReadFile, let entry = selectedFile else { return .ignored }
            onReadFile(entry)
            return .handled
        }
        .onKeyPress(.escape) { tree.cancelKeyboardLoading() ? .handled : .ignored }
    }

    private var searchList: some View {
        let results = discoveryRequest == searchRequest ? searchResults : []
        return VStack(spacing: 0) {
            if results.isEmpty {
                Text(isSearching ? "Searching…" : "No results")
                    .font(.caption).foregroundStyle(Spectrum.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // A macOS List folds both controls into the row's primary action.
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(results) { hit in
                            searchRow(hit, origin: discovery, request: searchRequest)
                                .accessibilityElement(children: .contain)
                                .accessibilityIdentifier(hit.id == results.first?.id
                                    ? "project.repositorySearch.firstResult" : "project.repositorySearch.result")
                        }
                    }
                    .padding(.horizontal, 10)
                }
                    .accessibilityLabel("Repository search results")
                    .accessibilityIdentifier("project.repositorySearch.results")
            }
            HStack(spacing: 8) {
                Text(searchStatusText)
                    .font(.system(size: 11)).foregroundStyle(Spectrum.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("project.repositorySearch.status")
                if isSearching {
                    Button("Cancel", action: cancelSearch)
                        .accessibilityLabel("Cancel repository search")
                        .accessibilityIdentifier("project.repositorySearch.cancel")
                } else if searchUnavailable || searchCancelled || searchProgress?.status == .cancelled ||
                            searchProgress?.status == .unavailable {
                    Button("Retry", action: restartSearch)
                        .accessibilityLabel("Retry repository search")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
        }
    }

    private func searchRow(_ hit: ProjectRepositorySearch.Hit, origin: ProjectQuickOpenDiscovery?,
                           request: SearchRequest) -> some View {
        let directory = hit.entry.kind == .directory
        let item = QuickOpenFileItem(entry: hit.entry, selection: nil)
        let resultTitle = hit.symbol ?? item.displayName
        let resultPath = hit.line.map { "\(item.relativePathString):\($0)" } ?? item.relativePathString
        return HStack(spacing: 8) {
            Button {
                guard let origin, searchRequest == request, discovery === origin,
                      origin.contains(hit) else { return }
                if directory { search = item.relativePathString + "/" }
                else if canReadFile {
                    onReadDiscoveredFile(hit, origin)
                    onFocus()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: directory ? "folder" : hit.symbol == nil ? "doc" : "curlybraces")
                        .foregroundStyle(directory ? Spectrum.accent : Spectrum.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(resultTitle).lineLimit(1)
                        Text(resultPath).font(.caption).foregroundStyle(Spectrum.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(directory ? "Search in \(resultTitle)" : "Open \(resultTitle)")
            .accessibilityValue(resultPath)
            .disabled(hit.entry.isExcludedDirectory || (!directory && !canReadFile))
            .help(resultPath)
            if hit.entry.kind == .regularFile, let onAddSearchContext {
                Button("Add to Chat") {
                    guard let origin, searchRequest == request, discovery === origin else {
                        contextRefusal = "This search result has changed. Run the search again to add it."
                        return
                    }
                    contextRefusal = onAddSearchContext(hit, origin)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Add \(resultTitle) to Chat context")
                .accessibilityLabel("Add \(resultTitle) to Chat context")
                .accessibilityIdentifier("project.repositorySearch.addToChat")
            }
        }
    }

    private var searchStatusText: String {
        if searchUnavailable { return "Search is unavailable. Retry when project access is ready." }
        if searchCancelled { return "Search cancelled." }
        return searchProgress?.message ?? "Preparing repository search…"
    }

    private func startSearch() {
        let request = searchRequest
        guard searchVisible, !searchCancelled, discovery == nil, searchStart == nil, tree.context != nil,
              !request.query.isEmpty else { return }
        let previous = retirement
        let expected = tree.context
        let generation = searchGeneration
        searchStart = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            await previous?.value
            guard generation == searchGeneration else { return }
            searchStart = nil
            guard !Task.isCancelled, searchRequest == request, tree.context == expected else { return }
            guard let created = makeDiscovery() else { searchUnavailable = true; return }
            guard expected == ProjectTreeStore.Context(profileID: created.selection.profileID,
                grantID: created.selection.grantID, grantRevision: created.selection.grantRevision,
                rootIdentity: created.selection.rootIdentity) else {
                retirement = created.retire()
                return
            }
            discovery = created
            discoveryRequest = request
            searchUnavailable = false
            created.startRepositorySearch(query: request.query, mode: request.mode) { results, progress in
                guard discovery === created, created.isCurrent, tree.context == expected,
                      searchRequest == request else { return }
                searchResults = results
                searchProgress = progress
            }
        }
    }

    private func restartSearch() {
        stopSearch()
        startSearch()
    }

    private func cancelSearch() {
        guard isSearching else { return }
        if let discovery { discovery.cancelRepositorySearch() }
        else {
            stopSearch()
            searchCancelled = true
        }
    }

    private func stopSearch() {
        searchGeneration = UUID()
        searchStart?.cancel()
        searchStart = nil
        if let discovery { retirement = discovery.retire() }
        discovery = nil
        discoveryRequest = nil
        searchResults = []
        searchProgress = nil
        searchUnavailable = false
        searchCancelled = false
    }

    private func entryRow(_ entry: ProjectEntry, depth: Int) -> some View {
        let isExpanded = tree.expanded.contains(entry.id.relativePath)
        return HStack(spacing: 6) {
            if entry.kind == .directory {
                Button {
                    toggle(entry)
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .medium))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: "\(isExpanded ? "Collapse" : "Expand") \(entry.displayName)"))
            } else {
                Color.clear.frame(width: 24, height: 1).accessibilityHidden(true)
            }
            Image(systemName: symbol(entry.kind))
                .foregroundStyle(entry.kind == .directory ? Spectrum.accent : Spectrum.secondary)
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(entry.displayName).lineLimit(1)
            if entry.isExcludedDirectory {
                Text("excluded").font(.caption).foregroundStyle(Spectrum.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, indentation(depth))
        .font(.system(size: 12))
        .frame(minHeight: 24)
        .contentShape(Rectangle())
        .listRowSeparator(.hidden)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(entry.displayName), \(entry.kind == .directory ? "folder" : "file"), level \(depth + 1)")
        .accessibilityValue(accessibilityLocation(entry))
        .help("\(entry.displayName) — \(help(entry))")
        .onTapGesture {
            guard canReadFile, entry.kind == .regularFile else { return }
            onFocus()
            tree.select(entry)
            onReadFile(entry)
        }
        .contextMenu {
            if entry.kind == .directory {
                if tree.expanded.contains(entry.id.relativePath) {
                    Button("Collapse Folder") { Task { await tree.collapse(entry.id.relativePath) } }
                } else {
                    Button(entry.isExcludedDirectory ? "Expand Excluded Folder" : "Expand Folder") {
                        tree.expand(entry, includingExcluded: entry.isExcludedDirectory)
                    }
                }
                Button("Refresh Folder") { Task { await tree.refresh(entry.id.relativePath) } }
                    .disabled(!tree.expanded.contains(entry.id.relativePath))
            } else if entry.kind == .regularFile {
                Button(readActionTitle) { onReadFile(entry) }
                    .disabled(!canReadFile || entry.fileIdentity == nil)
                addFileContextButton(entry)
            } else {
                Text("This file type cannot be previewed")
            }
            if canActOn(entry) {
                Divider()
                fileActions(for: entry)
            }
        }
    }

    @ViewBuilder private func addFileContextButton(_ entry: ProjectEntry) -> some View {
        if entry.fileIdentity != nil, let onAddFileContext {
            Button("Add to Chat Context", systemImage: "plus.bubble") {
                contextRefusal = onAddFileContext(entry)
            }
            .accessibilityIdentifier("project.explorer.addToChat")
        }
    }

    @ViewBuilder private func fileActions(for entry: ProjectEntry) -> some View {
        Group {
            Button("Rename…") { run(.rename(entry), for: entry) }
            Button("Move to Trash…", role: .destructive) { run(.trash(entry), for: entry) }
            Button("Export Copy…") { run(.exportCopy(entry), for: entry) }
        }.disabled(!canRunFileActions)
    }

    private func canActOn(_ entry: ProjectEntry) -> Bool {
        (entry.kind == .regularFile || entry.kind == .directory) && entry.fileIdentity != nil
    }

    private func run(_ action: NativeProjectFileActionsSheet.Action, for entry: ProjectEntry) {
        guard canRunFileActions, canActOn(entry), tree.visibleRows.contains(where: { $0.entry == entry }) else { return }
        tree.select(entry)
        onFileAction(action)
    }

    private func toggle(_ entry: ProjectEntry) {
        onFocus()
        tree.select(entry)
        if tree.expanded.contains(entry.id.relativePath) {
            Task { await tree.collapse(entry.id.relativePath) }
        } else if entry.isExcludedDirectory {
            excludedToExpand = entry; isConfirmingExcluded = true
        } else { tree.expand(entry) }
    }

    private func moveRight() -> KeyPress.Result {
        guard let selected = tree.selection, let entry = tree.visibleRows.first(where: { $0.id == selected })?.entry,
              entry.kind == .directory else { return .ignored }
        if tree.expanded.contains(entry.id.relativePath) {
            // An empty or still-loading expanded folder is not a collapse action.
            if let first = tree.directories[entry.id.relativePath]?.entries.first { tree.select(first) }
        } else { toggle(entry) }
        return .handled
    }

    private func moveLeft() -> KeyPress.Result {
        guard let selected = tree.selection else { return .ignored }
        if tree.expanded.contains(selected.relativePath) {
            Task { await tree.collapse(selected.relativePath) }
        } else if let parent = selected.relativePath.parent,
                  let entry = tree.visibleRows.first(where: { $0.entry.id.relativePath == parent })?.entry {
            tree.select(entry)
        }
        return .handled
    }

    private func symbol(_ kind: ProjectEntryKind) -> String {
        switch kind {
        case .directory: "folder"
        case .regularFile: "doc"
        case .symbolicLink, .finderAlias: "link"
        case .special: "questionmark.square.dashed"
        case .unknown: "questionmark.square"
        }
    }

    private func indentation(_ depth: Int) -> CGFloat {
        min(CGFloat(depth) * 14, max(0, treeWidth * 0.3 - 24))
    }

    private func accessibilityLocation(_ entry: ProjectEntry) -> String {
        let parent = entry.id.relativePath.parent?.components.last?.displayName ?? title
        let state = entry.kind == .directory ? (tree.expanded.contains(entry.id.relativePath) ? "Expanded. " : "Collapsed. ") : ""
        return "\(state)In \(parent). \(entry.isExcludedDirectory ? "Excluded by default." : "")"
    }

    private func help(_ entry: ProjectEntry) -> String {
        switch entry.kind {
        case .directory:
            entry.isExcludedDirectory ? "Excluded by default. Use the menu to explicitly expand this folder's metadata." : "Expand to list this folder."
        case .symbolicLink, .finderAlias: "Link shown as metadata only. This build does not follow links."
        case .special: "Special file shown as metadata only. It is never opened."
        case .regularFile: "Click once to open this file in the editor."
        default: "Metadata only. This file type cannot be previewed."
        }
    }

    private var selectedEntry: ProjectEntry? {
        guard let id = tree.selection else { return nil }
        return tree.visibleRows.first { $0.id == id }?.entry
    }

    private var selectedFile: ProjectEntry? {
        guard let entry = selectedEntry, entry.kind == .regularFile, entry.fileIdentity != nil else { return nil }
        return entry
    }

    private var items: [Item] {
        var result: [Item] = []
        func append(_ path: ProjectRelativePath, depth: Int) {
            let directory = tree.directories[path] ?? ProjectTreeStore.Directory()
            for entry in directory.entries {
                result.append(.entry(entry, depth))
                if tree.expanded.contains(entry.id.relativePath) { append(entry.id.relativePath, depth: depth + 1) }
            }
            if directory.phase != .loaded { result.append(.status(path, directory.phase, depth)) }
        }
        append(.root, depth: 0)
        return result
    }

    private enum Item: Identifiable {
        enum ID: Hashable { case entry(ProjectNodeID), status(ProjectRelativePath) }
        case entry(ProjectEntry, Int)
        case status(ProjectRelativePath, ProjectTreeStore.Phase, Int)
        var id: ID {
            switch self {
            case .entry(let entry, _): .entry(entry.id)
            case .status(let path, _, _): .status(path)
            }
        }
    }
}

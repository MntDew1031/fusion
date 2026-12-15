import SwiftUI

struct NativeMemoryGalaxyView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let store: NativeMemoryGalaxyStore
    let chooseVault: () -> Void
    let refresh: () -> Void
    let clear: () -> Void
    var cancel: () -> Void = {}
    var openNote: (String) -> Void = { _ in }
    var revealNote: (String) -> Void = { _ in }
    var createFirstNote: (() -> Void)?
    var opensNotesInVault = false
    var needsEditingPermission = false
    var canForget = false
    var isOpeningNote = false
    var isActive = true

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 850
            let narrow = geometry.size.width < 520
            VStack(spacing: 0) {
                header(compact: compact)
                Divider()
                if store.hasSelection || store.result != nil { controls(compact: compact) }
                if let error = store.actionError { banner(error, warning: true) }
                if let result = store.result {
                    if case .failed(let error) = store.phase { banner(error.message, warning: true) }
                    if result.skipped.total > 0 { banner(skippedDescription(result.skipped), warning: false) }
                    if store.vaultChangedDuringScan {
                        HStack(spacing: 4) {
                            Text("Vault changed —")
                                .foregroundStyle(Spectrum.secondary)
                            Button("Refresh", action: refresh).buttonStyle(.link)
                        }
                        .font(.caption)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .accessibilityIdentifier("fusion.memory.galaxy.changed")
                    } else if store.previousSnapshot {
                        banner("Previous snapshot — the vault may have changed. Refresh to try again.", warning: true)
                    }
                    if result.status == .partial { partialBanner(result) }
                    if result.noteCount == 0 {
                        ContentUnavailableView {
                            Label("No notes yet", systemImage: "doc.text.magnifyingglass")
                        } description: {
                            Text("The selected vault has no supported notes.")
                        } actions: {
                            if let createFirstNote {
                                Button("Create first note", action: createFirstNote)
                            }
                        }
                    } else {
                        content(compact: compact, narrow: narrow)
                    }
                } else {
                    stateContent
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Spectrum.canvas)
        }
        .accessibilityIdentifier("fusion.memory.galaxy")
    }

    private func header(compact: Bool) -> some View {
        VStack(spacing: 5) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Memory Galaxy", systemImage: "circle.hexagongrid").font(.headline)
                    Text("Map of links between notes").font(.caption).foregroundStyle(Spectrum.secondary)
                }
                Spacer()
                if store.phase == .loading { ProgressView().controlSize(.small) }
                if !compact { headerActions }
            }
            if compact { HStack { Spacer(); headerActions } }
            if let name = store.vaultName, let path = store.vaultDisplayPath {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "\(name) — \(path)")
                        .font(.callout.weight(.medium)).textSelection(.enabled)
                        .lineLimit(2).truncationMode(.middle)
                        .accessibilityIdentifier("fusion.memory.vaultLocation")
                    if let result = store.result {
                        Text("\(result.noteCount) notes · \(result.folderCount) folders · \(store.referenceLinkCount) links · \(result.unresolvedLinks) unresolved")
                            .font(.caption).foregroundStyle(Spectrum.secondary)
                    }
                    if let date = store.lastLoadedAt {
                        HStack(spacing: 3) { Text("Last loaded"); Text(date, style: .time) }
                            .font(.caption2).foregroundStyle(Spectrum.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private var headerActions: some View {
        NativeMemoryHeaderActionsLayout(spacing: 8) {
            Button(needsEditingPermission ? "Allow editing" : "Choose vault…", action: chooseVault)
                .disabled(store.phase == .loading)
                .help(needsEditingPermission ? "Choose the saved folder again to allow editing" : "Choose a Memory vault folder")
                .accessibilityLabel(needsEditingPermission ? "Allow editing" : "Choose vault")
                .accessibilityIdentifier("fusion.memory.galaxy.choose")
                .fixedSize()
            Button("Refresh", systemImage: "arrow.clockwise", action: refresh)
                .disabled(!store.hasSelection || store.phase == .loading)
                .help("Refresh Memory Galaxy").accessibilityLabel("Refresh")
                .accessibilityIdentifier("fusion.memory.galaxy.refresh")
                .fixedSize()
            if store.phase == .loading { Button("Cancel", action: cancel).fixedSize() }
            Button("Forget vault", action: clear)
                .disabled(!canForget && !store.hasSelection)
                .help("Forget the saved Memory vault folder").accessibilityLabel("Forget vault")
                .accessibilityIdentifier("fusion.memory.galaxy.forget")
                .fixedSize()
        }
    }

    private func controlRows<First: View, Second: View>(_ first: First, _ second: Second,
                                                       alignment: HorizontalAlignment = .leading) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { first; second }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: alignment, spacing: 6) { first; second }
        }
    }

    private func controls(compact: Bool) -> some View {
        let noReferences = Toggle("No observed references", isOn: Binding(
            get: { store.onlyNoObservedReferences }, set: { store.onlyNoObservedReferences = $0 }))
            .toggleStyle(.checkbox)
        return VStack(alignment: .leading, spacing: 8) {
            if compact {
                searchField
                filterPickers
                noReferences
                displayControls(compact: true)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        searchField.frame(minWidth: 180)
                        filterPickers
                        noReferences
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 6) {
                        searchField
                        filterPickers
                        noReferences
                    }
                }
                displayControls(compact: false)
            }
        }
        .padding(10)
    }

    private var searchField: some View {
        TextField("Search titles and relative paths", text: Binding(get: { store.search }, set: { store.search = $0 }))
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel("Search titles and relative paths")
    }

    private var filterPickers: some View {
        Group {
            if store.result?.layout == .fusion {
                let scope = Picker("Scope", selection: Binding(get: { store.scopeFilter }, set: { store.scopeFilter = $0; store.workspaceFilter = nil })) {
                    Text("All scopes").tag(MemoryGalaxyResultV2.Scope?.none)
                    Text("Shared").tag(MemoryGalaxyResultV2.Scope?.some(.shared))
                    Text("Workspaces").tag(MemoryGalaxyResultV2.Scope?.some(.workspace))
                    Text("Handoffs").tag(MemoryGalaxyResultV2.Scope?.some(.handoffs))
                }.frame(width: 150)
                let workspace = Picker("Workspace", selection: Binding(get: { store.workspaceFilter }, set: {
                    store.workspaceFilter = $0
                    if $0 != nil { store.scopeFilter = .workspace }
                })) {
                    Text("All workspaces").tag(String?.none)
                    ForEach(workspaceKeys, id: \.self) { key in Text(key).tag(String?.some(key)) }
                }
                .frame(width: 180)
                .disabled(workspaceKeys.isEmpty)
                controlRows(scope, workspace)
            }
        }
    }

    private func displayControls(compact: Bool) -> some View {
        let is3D = store.effectiveDisplayMode(reduceMotion: reduceMotion) == .graph3D
        let display = Picker("Display", selection: Binding(get: { store.displayMode }, set: { store.displayMode = $0 })) {
            ForEach(NativeMemoryGalaxyStore.DisplayMode.allCases, id: \.self) { mode in
                Text(mode.rawValue).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .fixedSize(horizontal: true, vertical: false)
        let visibility = HStack(spacing: 10) {
            if is3D {
                Toggle("Folders", isOn: Binding(get: { store.showFolders }, set: { store.showFolders = $0 })).toggleStyle(.checkbox)
            }
            Toggle("Labels", isOn: Binding(get: { store.showLabels }, set: { store.showLabels = $0 })).toggleStyle(.checkbox)
                .help(is3D ? "Hover a note to show its title. 3D never labels every note at once." : "Dense graphs show group and selected-note labels. Zoom in for all labels.")
        }
        let hierarchy = Toggle("Hierarchy links", isOn: Binding(get: { store.showHierarchy }, set: { store.showHierarchy = $0 }))
            .toggleStyle(.checkbox)
        let references = Toggle("Reference links", isOn: Binding(get: { store.showReferences }, set: { store.showReferences = $0 }))
            .toggleStyle(.checkbox)
        let links = controlRows(hierarchy, references)
        return VStack(alignment: .leading, spacing: 4) {
            if compact {
                controlRows(display, visibility)
                links
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        display
                        visibility
                        links
                        Spacer(minLength: 0)
                        countLabel
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 6) {
                        controlRows(display, visibility)
                        links
                        countLabel
                    }
                }
            }
            if is3D {
                let color = Picker("Color by", selection: Binding(get: { store.colorMode }, set: { store.colorMode = $0 })) {
                    ForEach(NativeMemoryGalaxyStore.ColorMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented).fixedSize(horizontal: true, vertical: false)
                .accessibilityIdentifier("fusion.memory.galaxy3d.colorMode")
                if store.colorMode == .folder {
                    let depth = Stepper("Depth \(store.folderColorDepth)", value: Binding(
                        get: { store.folderColorDepth }, set: { store.folderColorDepth = $0 }), in: 1...3)
                        .fixedSize(horizontal: true, vertical: false)
                        .accessibilityIdentifier("fusion.memory.galaxy3d.folderDepth")
                    controlRows(color, depth)
                } else {
                    color
                }
                Picker("Graph spacing", selection: Binding(get: { store.forceSpacing }, set: { store.forceSpacing = $0 })) {
                    Text("Compact").tag(NativeMemoryGalaxy3DLayout.ForceSpacing.compact)
                    Text("Balanced").tag(NativeMemoryGalaxy3DLayout.ForceSpacing.balanced)
                    Text("Spread").tag(NativeMemoryGalaxy3DLayout.ForceSpacing.spread)
                }
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityIdentifier("fusion.memory.galaxy3d.forceSpacing")
            }
            if compact { countLabel }
        }
    }

    @ViewBuilder private var countLabel: some View {
        if let result = store.result {
            let notes = store.visibleNodes.filter { $0.kind == .note }.count
            let folders = store.visibleNodes.count - notes
            Text("\(notes)/\(result.noteCount) notes · \(folders)/\(result.folderCount) folders")
                .font(.caption).foregroundStyle(Spectrum.secondary)
        }
    }

    private var workspaceKeys: [String] {
        Array(Set(store.result?.nodes.compactMap(\.workspaceKey) ?? []))
            .sorted(by: NativeMemoryGalaxyLayout.lessUTF8)
    }

    @ViewBuilder private var stateContent: some View {
        switch store.phase {
        case .choose:
            VStack(spacing: 12) {
                ContentUnavailableView(store.vaultName == nil ? "No vault chosen" : "Vault access released",
                    systemImage: "folder.badge.questionmark",
                    description: Text("Choose a local folder to browse Markdown notes in Galaxy and edit supported notes in Vault."))
                Button("Choose vault…", action: chooseVault).buttonStyle(.borderedProminent)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                Text(progressDescription)
                Button("Cancel", action: cancel)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready:
            EmptyView()
        case .failed(let error):
            VStack(spacing: 12) {
                ContentUnavailableView("Memory Galaxy unavailable", systemImage: "exclamationmark.triangle",
                    description: Text(error.message))
                Button("Choose vault…", action: chooseVault).buttonStyle(.borderedProminent)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var progressDescription: String {
        guard let progress = store.progress else { return "Inventorying local Markdown notes and folders…" }
        switch progress.stage {
        case .inventory: return "Inventorying local vault… \(progress.completed) entries"
        case .reading: return "Reading \(progress.completed) of \(progress.total ?? 0) notes…"
        case .building: return "Building links for \(progress.total ?? 0) notes…"
        }
    }

    private func skippedDescription(_ skipped: MemoryGalaxyResultV2.Skipped) -> String {
        "Skipped: \(skipped.hiddenEntries) hidden entries · \(skipped.nodeModules) node_modules · \(skipped.symlinks) symlinks · \(skipped.hardLinkedMarkdown) hard-linked Markdown · \(skipped.nonMarkdownFiles) non-Markdown files · \(skipped.unsupportedEntries) unsupported entries"
    }

    private func banner(_ message: String, warning: Bool) -> some View {
        NativeDismissibleNoticeStrip(identity: "memoryGalaxy:\(warning):\(message)") {
        Label(message, systemImage: warning ? "exclamationmark.triangle" : "info.circle")
            .font(.callout).foregroundStyle(warning ? Spectrum.warning : Spectrum.info)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8).background(Spectrum.raised)
        }
    }

    private func partialBanner(_ result: MemoryGalaxyResultV2) -> some View {
        NativeDismissibleNoticeStrip(identity: "memoryGalaxyPartial:\(result.noteCount):\(result.parse.parsedDocuments):\(result.parse.omitted)") {
        VStack(alignment: .leading, spacing: 3) {
            Text("All \(result.noteCount) notes and \(result.folderCount) folders shown; links parsed from \(result.parse.parsedDocuments) of \(result.noteCount) notes (\(result.parse.parsedUTF8Bytes) bytes). Links and backlinks may be incomplete.")
            Text("Omitted: \(result.parse.omitted.documentLimit) document limit · \(result.parse.omitted.byteLimit) byte limit · \(result.parse.omitted.fileTooLarge) file too large · \(result.parse.omitted.invalidUTF8) invalid UTF-8")
                .font(.caption)
        }
        .foregroundStyle(Spectrum.warning)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8).background(Spectrum.raised)
        .accessibilityElement(children: .combine)
        }
    }

    private func content(compact: Bool, narrow: Bool) -> some View {
        VStack(spacing: 0) {
            HSplitView {
                if store.displayMode != .list {
                    if !narrow {
                        NativeMemoryGalaxyListView(store: store)
                            .frame(minWidth: 180, idealWidth: 230, maxWidth: 320)
                    }
                    if store.effectiveDisplayMode(reduceMotion: reduceMotion) == .graph3D {
                        NativeMemoryGalaxy3DView(store: store, isActive: isActive, onSelectNode: graphSelect)
                            .frame(minWidth: narrow ? 220 : 300, maxWidth: .infinity)
                    } else {
                        NativeMemoryGalaxyCanvasView(store: store, onSelectNode: graphSelect)
                            .frame(minWidth: narrow ? 220 : 300, maxWidth: .infinity)
                    }
                } else {
                    NativeMemoryGalaxyListView(store: store)
                        .frame(minWidth: 300, maxWidth: .infinity)
                }
                if !compact && store.selectedNode != nil {
                    NativeMemoryGalaxyInspectorView(store: store, openNote: openNote, revealNote: revealNote, isOpening: isOpeningNote)
                        .frame(minWidth: 220, idealWidth: 270, maxWidth: 340)
                }
            }
            .overlay(alignment: .trailing) {
                if compact && store.selectedNode != nil {
                    NativeMemoryGalaxyInspectorView(store: store, openNote: openNote, revealNote: revealNote, isOpening: isOpeningNote)
                        .frame(width: narrow ? 300 : 350)
                        .frame(maxHeight: .infinity)
                        .background(Spectrum.contextPanel)
                        .overlay(alignment: .leading) { Divider() }
                }
            }
            HStack(spacing: 4) {
                Button("Previous node") { store.selectAdjacent(-1) }
                    .keyboardShortcut(WorkspaceShortcut.galaxyPrevious.binding)
                Button("Next node") { store.selectAdjacent(1) }
                    .keyboardShortcut(WorkspaceShortcut.galaxyNext.binding)
                if store.selectedNode != nil {
                    Button("Close inspector") { store.select(nil) }
                        .keyboardShortcut(WorkspaceShortcut.galaxyClose.binding)
                }
            }
            .controlSize(.small).padding(8)
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .trailing)
            .background(Spectrum.contextPanel)
            .overlay(alignment: .top) { Divider() }
        }
    }

    func graphSelect(_ id: String) {
        store.select(id)
        guard opensNotesInVault, store.phase == .ready,
              let node = store.selectedNode, node.kind == .note,
              NativeMemoryGalaxySelection.supportsVaultNote(node.path) else { return }
        openNote(node.path)
    }
}

private struct NativeMemoryGalaxyListView: View {
    let store: NativeMemoryGalaxyStore

    var body: some View {
        List(store.visibleNodes, id: \.byteID) { node in
            let isSelected = store.isSelected(node.id)
            let accessibilityLabel = store.accessibilityLabel(for: node)
            Button {
                store.select(node.id)
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: node.kind == .note ? "doc.text" : "folder")
                        .foregroundStyle(node.kind == .note ? Spectrum.info : Spectrum.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: node.label).lineLimit(1)
                        Text(verbatim: node.path).font(.caption2).foregroundStyle(Spectrum.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if isSelected { Image(systemName: "checkmark").accessibilityHidden(true) }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: accessibilityLabel))
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .listStyle(.inset)
        .accessibilityLabel("Memory notes and folders")
    }
}

private struct NativeMemoryGalaxyInspectorView: View {
    let store: NativeMemoryGalaxyStore
    let openNote: (String) -> Void
    let revealNote: (String) -> Void
    let isOpening: Bool

    var body: some View {
        ScrollView {
            if let node = store.selectedNode {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(verbatim: node.label).font(.title3.weight(.semibold))
                        Spacer()
                        Button("Close", systemImage: "xmark") { store.select(nil) }.labelStyle(.iconOnly)
                    }
                    Text(verbatim: node.path).textSelection(.enabled).font(.callout.monospaced())
                    if node.kind == .note {
                        HStack {
                            Button("Open", systemImage: "arrow.up.forward.app") { openNote(node.path) }
                            Button("Reveal in Finder", systemImage: "folder") { revealNote(node.path) }
                        }.disabled(store.phase != .ready || !store.hasSelection || isOpening)
                    }
                    Text("\(node.kind.rawValue.capitalized) · \(node.scope.rawValue.capitalized)")
                        .foregroundStyle(Spectrum.secondary)
                    if let size = node.size, let updatedAt = node.updatedAt {
                        Text("\(size) bytes · Updated \(Date(timeIntervalSince1970: Double(updatedAt) / 1000).formatted())")
                            .font(.caption).foregroundStyle(Spectrum.secondary)
                    }
                    if let state = node.parseState {
                        Text(state == .parsed ? "Links parsed" : "Links omitted: \(state.rawValue)")
                            .foregroundStyle(state == .parsed ? Spectrum.success : Spectrum.warning)
                    }
                    if node.kind == .note { Text(store.referenceStatus(for: node.id)).font(.callout) }
                    neighbors("Outgoing links", store.neighbors(for: node.id, incoming: false))
                    neighbors("Incoming backlinks", store.neighbors(for: node.id, incoming: true))
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Spectrum.contextPanel)
        .accessibilityLabel("Memory note inspector")
    }

    private func neighbors(_ title: String, _ nodes: [MemoryGalaxyResultV2.Node]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            if nodes.isEmpty { Text("None observed").foregroundStyle(Spectrum.secondary) }
            ForEach(nodes, id: \.byteID) { node in
                Button { store.select(node.id) } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: node.label)
                        Text(verbatim: node.path).font(.caption2).foregroundStyle(Spectrum.secondary)
                    }
                }.buttonStyle(.plain).accessibilityLabel("Select \(node.label), \(node.path)")
            }
        }
    }
}

import SwiftUI

struct ChatModelChooserPanel: View {
    enum ConnectionRow: Equatable, Identifiable {
        case named(NativeNamedModelConnection)
        case provider(NativeLocalProviderKind)

        var id: String {
            switch self {
            case .named(let record): record.id.uuidString.lowercased()
            case .provider(let provider): provider.rawValue
            }
        }
    }

    static func connectionRows(_ namedRecords: [NativeNamedModelConnection]?) -> [ConnectionRow] {
        let named = namedRecords?.filter(\.isEnabled).map(ConnectionRow.named) ?? []
        let legacy = NativeLocalProviderKind.allCases.filter {
            $0 != .codex && (namedRecords == nil || $0.isSubscription)
        }
        return named + [.provider(.codex)] + legacy.map(ConnectionRow.provider)
    }

    @Binding var provider: NativeLocalProviderKind
    let destinations: [NativeLocalProviderKind: String]
    let chosen: String
    let models: [NativeChatModelOption]
    let catalogIDs: Set<Data>
    let presentation: ChatModelChooserPresentation
    let canChoose: Bool
    let canRefresh: Bool
    let choose: (String) -> Void
    let refresh: () -> Void
    let settings: () -> Void
    var checkForCatalogUpdates: () -> Void = {}
    var codexConnection: NativeCodexConnectionReference = .managedCodex
    var chatGPTRegistrationID: UUID? = nil
    var unifiedChatGPT = false
    var selectCodexConnection: ((NativeCodexConnectionReference) -> Void)? = nil
    var scopeLabel = "For the next message · running responses stay unchanged"
    var contextLimit: Binding<String>? = nil
    var applyContext: (() -> Void)? = nil
    var effectiveOutputAllowance: String? = nil
    var outputAllowance: Binding<String>? = nil
    var applyOutputAllowance: (() -> Void)? = nil
    var reasoningEffort: String? = nil
    var reasoningOptions: [NativeModelReasoningEffort]? = nil
    var reportedDefaultReasoningEffort: String? = nil
    var canChooseReasoning = false
    var chooseReasoning: ((String?) -> Void)? = nil
    var manualSelection = false
    var unavailableSelection = false
    var manualState: ((String) -> NativeChatModelSelectionStore.CustomModelState?)? = nil
    var chooseManual: ((String) -> Void)? = nil
    var namedRecords: [NativeNamedModelConnection]? = nil
    var selectedNamedID: UUID? = nil
    var canChooseNamed = false
    var chooseNamed: ((UUID, String) -> Void)? = nil
    var selectNamedConnection: ((UUID) -> Void)? = nil
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var query = ""
    @State private var manualID = ""
    @State private var highlighted: Data?
    @State private var hoveredModel: Data?
    @State private var hoveredConnection: String?
    @State private var showsConnections = false
    @FocusState private var searchFocused: Bool

    private var filtered: [NativeChatModelOption] { ChatModelChooserPresentation.filtered(models, query: query) }

    private var namedSearchMatches: [NativeNamedModelConnection] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !search.isEmpty, let namedRecords, chooseNamed != nil else { return [] }
        return namedRecords.filter { !NativeNamedModelPickerGroups.matchingModels($0, query: search).isEmpty }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            HStack {
                Text("Choose a model").font(.system(size: Spectrum.TypeSize.control, weight: .medium))
                Spacer()
            }
            #if FUSION_CUSTOM_CATALOG_QA_PROFILE
            Label(connectionTitle, systemImage: "server.rack")
            #else
            Button {
                withAnimation(FusionMotion.animation(entering: !showsConnections, reduceMotion: reduceMotion)) {
                    showsConnections.toggle()
                }
            } label: {
                HStack(spacing: Spectrum.Space.sm) {
                    Label(connectionTitle, systemImage: provider.isSubscription ? "person.crop.circle" : "server.rack")
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.caption)
                        .rotationEffect(.degrees(showsConnections ? 180 : 0))
                        .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: showsConnections)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).fontWeight(.medium)
            .focusEffectDisabled()
            .accessibilityLabel("Connection for the next message")
            .accessibilityValue("\(connectionTitle), \(presentation.destination)")
            .accessibilityIdentifier("chat.connectionSelector")
            .help("Changing connections restores the last model used here if it is still available. Running responses keep their original connection.")
            if showsConnections { connectionList }
            #endif
            if let records = namedRecords, !provider.isSubscription, let chooseNamed {
                NativeNamedModelPickerGroups(records: records, selectionID: selectedNamedID,
                    selectedModel: chosen, disabled: !canChooseNamed, focusesSelectedConnection: true,
                    settings: settings, choose: chooseNamed)
                .id(selectedNamedID)
            } else {
            HStack(spacing: Spectrum.Space.sm) {
                Image(systemName: "magnifyingglass").foregroundStyle(Spectrum.secondary)
                TextField("Find a model…", text: $query).textFieldStyle(.plain)
                    .focused($searchFocused)
                    .focusEffectDisabled()
                    .accessibilityLabel(provider == .claude ? "Find a model by name, exact ID, or reported resolved ID" : "Find a model by name or exact ID")
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onSubmit { if canChoose, let highlighted, let model = filtered.first(where: { $0.wireID == highlighted }) { choose(model.id) } }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).focusEffectDisabled().accessibilityLabel("Clear model search")
                }
            }.padding(.horizontal, Spectrum.Space.md).frame(minHeight: 32)
                .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
                        .strokeBorder(Spectrum.subtleSeparator, lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .fusionKeyboardFocusRing(isFocused: searchFocused, cornerRadius: Spectrum.Radius.md)
            HStack(spacing: Spectrum.Space.sm) {
                Text(presentation.status).font(.caption)
                    .foregroundStyle(presentation.needsAttention ? Spectrum.warning : Spectrum.secondary)
                Spacer()
                Button(action: refresh) { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).disabled(!canRefresh)
                    .accessibilityLabel("Refresh model catalog").help("Check this connection’s catalog; no inference request")
            }
            let otherConnections = namedSearchMatches
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                        if filtered.isEmpty && otherConnections.isEmpty {
                            Text(query.isEmpty ? "No model choices available" : "No matching models")
                                .foregroundStyle(Spectrum.secondary).frame(maxWidth: .infinity, minHeight: 72)
                        }
                        ForEach(filtered, id: \.wireID) { model in
                            modelRow(model)
                        }
                        if let records = namedRecords, !otherConnections.isEmpty, let chooseNamed {
                            NativeNamedModelPickerGroups(records: records, selectionID: selectedNamedID,
                                selectedModel: chosen, disabled: !canChooseNamed, embeddedSearch: query,
                                settings: settings, choose: chooseNamed)
                        }
                    }
                }.frame(height: otherConnections.isEmpty ? min(208, max(72, CGFloat(filtered.count) * 44)) : 208)
                .onChange(of: highlighted) { _, id in if let id { proxy.scrollTo(id) } }
            }
            if provider == .custom, let manualState, let chooseManual {
                let state = manualState(manualID)
                HStack {
                    TextField("Exact model ID", text: $manualID)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("chat.manualModelID")
                    Button("Use model") { chooseManual(manualID) }
                        .disabled(!canChoose || state != .manual)
                }
                if state == .unavailable {
                    Text("Unavailable. This model is no longer listed by this server.")
                        .font(.caption).foregroundStyle(Spectrum.warning)
                        .accessibilityIdentifier("chat.manualModelUnavailable")
                } else if state == .listed {
                    Text("Select this model from the list.")
                        .font(.caption).foregroundStyle(Spectrum.secondary)
                }
            }
            }
            if presentation.needsAttention {
                Text(presentation.detail).font(.caption).foregroundStyle(Spectrum.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if provider.isSubscription, let chooseReasoning {
                VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                    Menu {
                        Button("Provider default") { chooseReasoning(nil) }
                        if let reasoningOptions {
                            ForEach(reasoningOptions, id: \.wireID) { option in
                                Button(option.effort) {
                                    chooseReasoning(option.effort)
                                }
                                .help(option.description)
                                .accessibilityHint(option.description)
                            }
                        }
                    } label: {
                        Text("Reasoning: \(reasoningEffort ?? "Provider default")")
                    }
                    .disabled(!canChooseReasoning)
                    .accessibilityLabel("Reasoning level for the next message")
                    .accessibilityValue(reasoningEffort ?? "Provider default")
                    .accessibilityIdentifier("chat.modelReasoning")
                    if let reportedDefaultReasoningEffort {
                        Text("Default: \(reportedDefaultReasoningEffort)")
                            .foregroundStyle(Spectrum.secondary)
                    }
                    if let reasoningEffort,
                       reasoningOptions?.contains(where: { $0.effort.utf8.elementsEqual(reasoningEffort.utf8) }) != true {
                        Text("Saved level unavailable for this model. Choose a listed level or Provider default before sending.")
                            .foregroundStyle(Spectrum.warning)
                    }
                }
                .font(.caption)
            }
            Divider()
            Button("Manage connections", action: settings)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("chat.manageConnections")
            Text(scopeLabel)
                .font(.caption2).foregroundStyle(Spectrum.secondary)
        }
        .padding(Spectrum.Space.md).frame(width: 312)
        .onAppear {
            searchFocused = provider.isSubscription || namedRecords == nil
            highlighted = filtered.first(where: { $0.id.utf8.elementsEqual(chosen.utf8) })?.wireID ?? filtered.first?.wireID
            checkForCatalogUpdates()
        }
        .onChange(of: query) { _, _ in highlighted = filtered.first?.wireID }
        .onChange(of: provider) { _, _ in query = ""; manualID = ""; highlighted = nil; checkForCatalogUpdates() }
        .onChange(of: codexConnection) { _, _ in query = ""; highlighted = nil; checkForCatalogUpdates() }
        .onChange(of: models) { _, _ in
            if !filtered.contains(where: { $0.wireID == highlighted }) { highlighted = filtered.first?.wireID }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.modelChooserPanel")
    }

    private var connectionList: some View {
        let rows = Self.connectionRows(namedRecords)
        return ScrollView {
            VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                ForEach(rows) { row in
                    switch row {
                    case .named(let record):
                        let suffix = NativeNamedModelPickerGroups.duplicateSuffix(record, among: namedRecords ?? [])
                        let title = suffix.map { record.name + " · " + $0 } ?? record.name
                        connectionRow(title, identifier: "chat.connection.named.\(record.id.uuidString.lowercased())",
                            selected: !provider.isSubscription && selectedNamedID == record.id,
                            enabled: canChooseNamed && selectNamedConnection != nil) {
                            selectNamedConnection?(record.id)
                        }
                    case .provider(.codex):
                        if unifiedChatGPT {
                            connectionRow("ChatGPT · \(destinations[.codex] ?? "Not connected")",
                                identifier: "chat.connection.chatGPT", selected: provider == .codex) {
                                if let chatGPTRegistrationID {
                                    selectCodexConnection?(.chatGPTRegistration(chatGPTRegistrationID))
                                } else { settings() }
                            }
                        } else {
                            connectionRow("Codex · \(destinations[.codex] ?? "Not connected")",
                                identifier: "chat.connection.codex", selected: provider == .codex) {
                                if let selectCodexConnection { selectCodexConnection(.managedCodex) }
                                else { provider = .codex }
                            }
                        }
                    case .provider(let kind):
                        connectionRow("\(kind.connectionPickerName) · \(destinations[kind] ?? "Not configured")",
                            identifier: "chat.connection.\(kind.rawValue)", selected: provider == kind) {
                            provider = kind
                        }
                    }
                }
            }.padding(Spectrum.Space.xs)
        }
        .frame(height: namedRecords == nil ? nil : min(176,
            CGFloat(rows.count) * 34 + 8))
        .frame(maxHeight: namedRecords == nil ? 164 : 176)
        .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.menuItem, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Spectrum.Radius.menuItem, style: .continuous)
                .strokeBorder(Spectrum.subtleSeparator, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .transition(FusionMotion.menuGrow(anchor: .top, reduceMotion: reduceMotion))
        .accessibilityIdentifier("chat.connectionChoices")
    }

    private func connectionRow(_ title: String, identifier: String, selected: Bool,
                               enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button {
            action()
            showsConnections = false
        } label: {
            HStack(spacing: Spectrum.Space.sm) {
                Text(title).lineLimit(2).truncationMode(.middle)
                Spacer(minLength: 4)
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .frame(maxWidth: .infinity, minHeight: namedRecords == nil ? Spectrum.Metric.menuRow : 30, alignment: .leading)
            .padding(.horizontal, Spectrum.Space.sm)
            .background(
                selected ? Spectrum.selection : (hoveredConnection == identifier ? Spectrum.interactive : Color.clear),
                in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
            )
            .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: hoveredConnection == identifier)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering in
            if hovering { hoveredConnection = identifier }
            else if hoveredConnection == identifier { hoveredConnection = nil }
        }
        .disabled(!enabled)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }

    private func modelRow(_ model: NativeChatModelOption) -> some View {
        let resolvedLabel = provider == .claude && catalogIDs.contains(model.wireID) ? model.reportedResolvedLabel : nil
        let selected = model.id.utf8.elementsEqual(chosen.utf8)
        let unavailable = selected && unavailableSelection
        let title = unavailable ? "Unavailable" : NativeProviderAutomaticModel.title(
            provider: provider, modelID: model.id, fallback: model.displayName)
        return Button { choose(model.id) } label: {
            HStack(spacing: Spectrum.Space.sm) {
                VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                    Text(title).lineLimit(2).truncationMode(.middle)
                    if title != model.id {
                        Text(model.id).font(.caption).foregroundStyle(Spectrum.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    if let resolvedLabel {
                        Text(resolvedLabel).font(.caption2).foregroundStyle(Spectrum.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    if !model.capabilityBadges.isEmpty {
                        Text(model.capabilityBadges.joined(separator: " · ")).font(.caption2).foregroundStyle(Spectrum.secondary)
                    }
                    if selected && manualSelection {
                        Text("Manual").font(.caption2).foregroundStyle(Spectrum.secondary)
                    } else if !unavailable && !catalogIDs.contains(model.wireID) {
                        Text("Saved ID · not catalog-confirmed").font(.caption2).foregroundStyle(Spectrum.secondary)
                    } else if model.isHidden {
                        Text("Additional model reported by this account").font(.caption2).foregroundStyle(Spectrum.secondary)
                    }
                }
                Spacer(minLength: 4)
                if model.id.utf8.elementsEqual(chosen.utf8) { Image(systemName: "checkmark").font(.caption).accessibilityHidden(true) }
            }
            .padding(.horizontal, Spectrum.Space.md).padding(.vertical, Spectrum.Space.sm)
            .frame(maxWidth: .infinity, minHeight: Spectrum.Metric.menuRow, alignment: .leading)
            .background(model.id.utf8.elementsEqual(chosen.utf8) ? Spectrum.selection :
                        (highlighted == model.wireID || hoveredModel == model.wireID) ? Spectrum.interactive : .clear,
                        in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
            .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: hoveredModel == model.wireID)
            .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: highlighted == model.wireID)
            .contentShape(Rectangle())
        }
        .id(model.wireID).buttonStyle(.plain).focusEffectDisabled().disabled(!canChoose || unavailable)
        .onHover { hovering in
            if hovering { hoveredModel = model.wireID }
            else if hoveredModel == model.wireID { hoveredModel = nil }
        }
        .help("\(model.id) · \(connectionTitle) · \(presentation.destination)\(resolvedLabel.map { " · " + $0 } ?? "")")
        .accessibilityLabel("\(title)\(unavailable ? ", " + model.id : ""), \(connectionTitle), \(presentation.destination)\(resolvedLabel.map { ", " + $0 } ?? "")\(selected && manualSelection ? ", Manual" : "")\(selected ? ", selected" : "")")
    }

    private var connectionTitle: String {
        if provider == .codex, unifiedChatGPT { return "ChatGPT" }
        if provider == .codex, case .chatGPTRegistration = codexConnection { return "ChatGPT in Fusion" }
        if !provider.isSubscription, let records = namedRecords {
            guard let selected = records.first(where: { $0.id == selectedNamedID }) else { return "Choose a connection" }
            let suffix = NativeNamedModelPickerGroups.duplicateSuffix(selected, among: records)
            return suffix.map { selected.name + " · " + $0 } ?? selected.name
        }
        return provider.displayName
    }

    private func move(_ offset: Int) {
        guard !filtered.isEmpty else { highlighted = nil; return }
        let index = highlighted.flatMap { id in filtered.firstIndex { $0.wireID == id } } ?? (offset > 0 ? -1 : filtered.count)
        highlighted = filtered[min(max(index + offset, 0), filtered.count - 1)].wireID
    }
}

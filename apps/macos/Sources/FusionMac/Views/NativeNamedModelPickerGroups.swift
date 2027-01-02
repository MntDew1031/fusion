import SwiftUI

struct NativeNamedModelPickerGroups: View {
    let records: [NativeNamedModelConnection]
    let selectionID: UUID?
    let selectedModel: String?
    let disabled: Bool
    var focusesSelectedConnection = false
    var embeddedSearch: String? = nil
    var settings: (() -> Void)? = nil
    let choose: (UUID, String) -> Void

    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var query = ""
    @State private var hovered: String?
    @FocusState private var searchFocused: Bool

    var body: some View {
        if let embeddedSearch {
            rows(matching: embeddedSearch)
        } else {
            searchAndModels
        }
    }

    private var searchAndModels: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            TextField("Find a connection or model", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .focusEffectDisabled()
                .fusionKeyboardFocusRing(isFocused: searchFocused, cornerRadius: Spectrum.Radius.md)
                .accessibilityIdentifier("chat.named.search")
            if records.isEmpty {
                Text("Add a connection in Models settings.")
                    .font(.caption)
                    .foregroundStyle(Spectrum.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Spectrum.Space.md) {
                        rows(matching: query)
                    }
                    .padding(.vertical, Spectrum.Space.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: focusesSelectedConnection ? 208 : nil)
                .frame(maxHeight: 220)
                .accessibilityIdentifier("chat.named.models")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.named.groups")
        .onAppear { searchFocused = true }
    }

    @ViewBuilder private func rows(matching search: String) -> some View {
        let search = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let scoped = search.isEmpty && focusesSelectedConnection && selectionID != nil
            ? records.filter { $0.id == selectionID } : records
        ForEach(scoped) { connection in
            let matches = Self.matchingModels(connection, query: search)
            if search.isEmpty || !matches.isEmpty {
                group(connection, rows: matches)
            }
        }
        if !search.isEmpty && scoped.allSatisfy({ Self.matchingModels($0, query: search).isEmpty }) {
            Text("No matching models")
                .font(.caption)
                .foregroundStyle(Spectrum.secondary)
        }
    }

    static func matchingModels(_ connection: NativeNamedModelConnection, query: String) -> [NativeNamedModelOption] {
        connection.models.filter {
            $0.isVisible && (query.isEmpty || connection.name.localizedCaseInsensitiveContains(query) ||
                $0.name.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query))
        }
    }

    static func duplicateSuffix(_ connection: NativeNamedModelConnection,
                                among records: [NativeNamedModelConnection]) -> String? {
        let siblings = records.filter { $0.id != connection.id && $0.name == connection.name }
        guard !siblings.isEmpty else { return nil }
        let identifier = connection.id.uuidString.lowercased()
        let similar = siblings.map { $0.id.uuidString.lowercased() }
        for length in 6...identifier.count {
            let prefix = identifier.prefix(length)
            if !similar.contains(where: { $0.hasPrefix(prefix) }) { return String(prefix) }
        }
        return identifier
    }

    private func group(_ connection: NativeNamedModelConnection, rows: [NativeNamedModelOption]) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            HStack {
                Text(connection.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Spectrum.secondary)
                    .accessibilityAddTraits(.isHeader)
                if let suffix = Self.duplicateSuffix(connection, among: records) {
                    Text(suffix)
                        .font(.caption2)
                        .foregroundStyle(Spectrum.secondary)
                }
                Spacer()
                if !connection.isEnabled {
                    Text("Off").font(.caption2).foregroundStyle(Spectrum.secondary)
                }
            }
            .padding(.horizontal, Spectrum.Space.sm)
            if rows.isEmpty {
                VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                    Text("No models are visible for this connection.")
                        .foregroundStyle(Spectrum.secondary)
                    if let settings {
                        Button("Open Models settings", action: settings)
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("chat.named.emptySettings")
                    }
                }
                .font(.caption)
                .padding(.horizontal, Spectrum.Space.sm)
            }
            ForEach(rows, id: \.wireID) { model in
                row(model, connection: connection)
            }
        }
    }

    private func row(_ model: NativeNamedModelOption, connection: NativeNamedModelConnection) -> some View {
        let selected = selectionID == connection.id && selectedModel?.utf8.elementsEqual(model.id.utf8) == true
        let identifier = "chat.named.model.\(connection.id.uuidString.lowercased()).\(model.id)"
        let title = Self.duplicateSuffix(connection, among: records).map { connection.name + " · " + $0 } ?? connection.name
        return Button {
            choose(connection.id, model.id)
        } label: {
            HStack(spacing: Spectrum.Space.sm) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.name).lineLimit(2)
                    if model.name != model.id {
                        Text(model.id).font(.caption2).foregroundStyle(Spectrum.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if selected {
                    Image(systemName: "checkmark").font(.caption).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, Spectrum.Space.sm)
            .frame(maxWidth: .infinity, minHeight: Spectrum.Metric.menuRow, alignment: .leading)
            .background(selected ? Spectrum.selection : hovered == identifier ? Spectrum.interactive : Color.clear,
                        in: RoundedRectangle(cornerRadius: Spectrum.Radius.md))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled || !connection.isEnabled)
        .onHover { inside in hovered = inside ? identifier : hovered == identifier ? nil : hovered }
        .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: hovered)
        .accessibilityLabel("\(model.name), \(title)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }
}

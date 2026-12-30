import SwiftUI

struct NativeNamedModelPickerGroups: View {
    let records: [NativeNamedModelConnection]
    let selectionID: UUID?
    let selectedModel: String?
    let disabled: Bool
    let choose: (UUID, String) -> Void

    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var query = ""
    @State private var hovered: String?
    @FocusState private var searchFocused: Bool

    var body: some View {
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
                        ForEach(records) { connection in
                            let rows = matchingModels(connection)
                            if query.isEmpty || !rows.isEmpty {
                                group(connection, rows: rows)
                            }
                        }
                        if !query.isEmpty && records.allSatisfy({ matchingModels($0).isEmpty }) {
                            Text("No matching models")
                                .font(.caption)
                                .foregroundStyle(Spectrum.secondary)
                        }
                    }
                    .padding(.vertical, Spectrum.Space.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.named.groups")
        .onAppear { searchFocused = true }
    }

    private func matchingModels(_ connection: NativeNamedModelConnection) -> [NativeNamedModelOption] {
        connection.models.filter {
            $0.isVisible && (query.isEmpty || connection.name.localizedCaseInsensitiveContains(query) ||
                $0.name.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query))
        }
    }

    private func group(_ connection: NativeNamedModelConnection, rows: [NativeNamedModelOption]) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            HStack {
                Text(connection.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Spectrum.secondary)
                    .accessibilityAddTraits(.isHeader)
                if records.contains(where: { $0.id != connection.id && $0.name == connection.name }) {
                    Text(connection.id.uuidString.lowercased().prefix(6))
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
                Text("Choose which models to show in Settings.")
                    .font(.caption2)
                    .foregroundStyle(Spectrum.secondary)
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
        .accessibilityLabel("\(model.name), \(connection.name)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }
}

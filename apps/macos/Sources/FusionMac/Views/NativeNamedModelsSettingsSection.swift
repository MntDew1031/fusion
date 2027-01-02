import SwiftUI

@MainActor
struct NativeNamedModelsSettingsSection: View {
    let local: NativeModelConnectionStore
    let named: NativeNamedModelConnectionStore
    var selection: NativeChatModelSelectionStore? = nil
    var modelUsage: NativeModelUsageStore? = nil

    @State private var presentation: Presentation?
    @State private var removal: NativeNamedModelConnection?
    @State private var notice: NamedModelNotice?
    @State private var operation: Task<Void, Never>?

    private enum Presentation: Identifiable {
        case add
        case edit(NativeNamedModelConnection)
        case away(NativeNamedModelConnection)

        var id: String {
            switch self {
            case .add: "add"
            case .edit(let item): "edit-\(item.id)"
            case .away(let item): "away-\(item.id)"
            }
        }
    }

    private var canChange: Bool { named.isLoaded && !named.isChanging && operation == nil }

    var body: some View {
        Section {
            ForEach(named.records) { record in
                row(record)
            }
            if named.records.isEmpty {
                Text(named.isLoaded ? "Connections you add appear here." : "Saved connections are unavailable.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let notice {
                NamedModelNoticeRow(notice: notice) { self.notice = nil }
            }
            Button {
                presentation = .add
            } label: {
                Label("Add connection", systemImage: "plus")
            }
            .buttonStyle(.borderless)
            .disabled(!canChange)
            .accessibilityIdentifier("models.named.add")
            .settingsAnchor(.provider)
            .sheet(item: $presentation) { entry in
                switch entry {
                case .add:
                    NamedModelEditor(local: local, named: named, selection: selection,
                        testSaveFailed: { notice = .testSaveFailed })
                case .edit(let record):
                    NamedModelEditor(local: local, named: named, selection: selection, record: record,
                        testSaveFailed: { notice = .testSaveFailed })
                case .away(let record): NamedModelAwayEditor(named: named, record: record)
                }
            }
        } header: {
            Text("Model connections").settingsAnchor(.modelLimits)
        }
        .alert("Remove connection?", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
               presenting: removal) { record in
            Button("Remove", role: .destructive) { run { try await named.remove(record.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { record in
            Text("\(record.name) will be removed from this Mac. Chats using it will ask you to choose a connection.")
        }
        .onDisappear { operation?.cancel() }
    }

    private func row(_ record: NativeNamedModelConnection) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(record.name)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Toggle("Enabled", isOn: Binding(get: { record.isEnabled }, set: { enabled in
                    guard enabled != record.isEnabled else { return }
                    run { try await named.setEnabled(enabled, for: record.id) }
                }))
                .labelsHidden()
                .accessibilityLabel("\(record.name) enabled")
                .accessibilityIdentifier("models.named.enabled")
                Button("Edit") { presentation = .edit(record) }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("models.named.edit")
                    .accessibilityLabel("Edit \(record.name)")
                Menu {
                    Button("Test connection") { test(record) }
                        .disabled(!record.isEnabled)
                    Button("Duplicate") { run { _ = try await named.duplicate(record.id) } }
                    if NativeAwayRouting.isHomeAddress(record.baseURL) {
                        Button("Away settings") { presentation = .away(record) }
                    }
                    Divider()
                    Button("Remove", role: .destructive) { removal = record }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .frame(minWidth: 21, minHeight: 21)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Actions for \(record.name)")
            }
            .disabled(!canChange)
            Text(record.type.label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(record.baseURL)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(2)
            Text(resultLabel(record))
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("models.named.testStatus")
        }
        .padding(.vertical, 2)
    }

    private func resultLabel(_ record: NativeNamedModelConnection) -> String {
        if named.testResult(for: record.id) == .testing { return "Testing…" }
        if let completedAt = modelUsage?.lastSuccessfulReply(for: record),
           record.lastTest.map({ $0.completedAt <= completedAt || $0.outcome == .passed }) ?? true {
            return "Working · last used \(completedAt.formatted(.dateTime.year().month(.abbreviated).day().hour().minute()))"
        }
        guard let test = record.lastTest else { return "Not tested" }
        let result: String
        switch test.outcome {
        case .passed: result = "Last test passed"
        case .modelListUnavailable: result = "Model list unavailable"
        case .failed: result = "Last test failed"
        }
        let date = test.completedAt.formatted(.dateTime.year().month(.abbreviated).day().hour().minute())
        return "\(result) · \(date)"
    }

    private func test(_ record: NativeNamedModelConnection) {
        run {
            let attempt = try named.beginTest(for: record.id)
            defer { named.cancelTest(for: record.id, attempt: attempt) }
            let models: [NativeNamedModelOption]
            do {
                models = try await local.discoverNamedModels(id: record.id, type: record.type,
                    baseURL: record.baseURL, keyUpdate: .unchanged)
            } catch {
                if Task.isCancelled || error is CancellationError { return }
                let modelError = (error as? NativeModelConnectionError) ?? .unreachable
                try await named.finishTest(for: record.id, attempt: attempt, error: modelError)
                throw error
            }
            try await named.finishTest(for: record.id, attempt: attempt,
                error: models.isEmpty ? .unsupportedDiscovery : nil)
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard canChange else { return }
        notice = nil
        operation = Task {
            defer { operation = nil }
            do { try await action() }
            catch {
                if !Task.isCancelled { notice = .failure(error) }
            }
        }
    }
}

private enum NamedModelKeyChoice: String, CaseIterable, Identifiable {
    case choose
    case none
    case key

    var id: String { rawValue }
    var label: String {
        switch self {
        case .choose: "Choose…"
        case .none: "None"
        case .key: "Use a key"
        }
    }
}

private struct NamedModelKeyFields: View {
    let title: String
    let keepSaved: Bool
    let prefix: String
    @Binding var choice: NamedModelKeyChoice
    @Binding var value: String

    var body: some View {
        Picker(title, selection: $choice) {
            ForEach(NamedModelKeyChoice.allCases) { option in
                Text(option.label).tag(option)
            }
        }
        .accessibilityIdentifier(prefix + ".keyMode")
        if choice == .key {
            SecureField(title, text: $value,
                        prompt: Text(keepSaved ? "Leave blank to keep saved key" : "Enter key")
                            .foregroundColor(Spectrum.subtleText))
                .accessibilityIdentifier(prefix + ".key")
        }
    }
}

private struct NamedModelNotice {
    let text: String
    let symbol: String
    let color: Color

    static func failure(_ error: Error) -> Self {
        let message: String
        switch error {
        case let known as NativeModelConnectionError:
            message = known == .invalidEndpoint
                ? "Enter a valid HTTP or HTTPS address. Leave credentials, queries and fragments out of the URL."
                : known.localizedDescription
        case let known as NativeNamedModelEditError: message = known.localizedDescription
        case let known as NativeNamedModelRouteError: message = known.localizedDescription
        case let known as NativeAwayAddressError: message = known.localizedDescription
        case let known as NativeAwayStateError: message = known.localizedDescription
        default: message = "This action could not be completed. Try again."
        }
        return .init(text: message, symbol: "exclamationmark.circle", color: Spectrum.warning)
    }

    static let plainHTTP = Self(text: "HTTP sends requests and any API key unencrypted on your network.",
                                symbol: "lock.open", color: Spectrum.warning)
    static let testSaveFailed = Self(text: "Connection saved. Its last test result could not be saved.",
                                     symbol: "exclamationmark.circle", color: Spectrum.warning)
}

private struct NamedModelNoticeRow: View {
    let notice: NamedModelNotice
    var identifier = "models.named.notice.dismiss"
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Label(notice.text, systemImage: notice.symbol)
                .font(.callout)
                .foregroundStyle(notice.color)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .frame(width: 23, height: 23)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Dismiss notice")
            .accessibilityIdentifier(identifier)
            .help("Dismiss")
        }
    }
}

private struct NamedModelPreset {
    let name: String
    let type: NativeNamedModelConnectionType
    let address: String

    static let all: [Self] = [
        .init(name: "LM Studio", type: .openAICompatible, address: "http://localhost:1234/v1"),
        .init(name: "vLLM", type: .openAICompatible, address: "http://localhost:8000/v1"),
        .init(name: "llama.cpp", type: .openAICompatible, address: "http://localhost:8080/v1"),
        .init(name: "LiteLLM", type: .openAICompatible, address: "http://localhost:4000/v1"),
        .init(name: "Ollama", type: .ollama, address: "http://localhost:11434"),
        .init(name: "OpenAI", type: .openAICompatible, address: "https://api.openai.com/v1"),
        .init(name: "OpenRouter", type: .openAICompatible, address: "https://openrouter.ai/api/v1"),
        .init(name: "Anthropic", type: .anthropicCompatible, address: "https://api.anthropic.com/v1"),
    ]
}

@MainActor
struct NamedModelEditor: View {
    private struct Draft {
        var name: String
        var type: NativeNamedModelConnectionType
        var address: String
        var models: [NativeNamedModelOption]
        var keyChoice: NamedModelKeyChoice
        var keepsSavedKey: Bool
        var key = ""
        var manual = ""

        init(_ record: NativeNamedModelConnection?) {
            name = record?.name ?? ""
            type = record?.type ?? .openAICompatible
            address = record?.baseURL ?? ""
            models = record?.models ?? []
            keepsSavedKey = record?.credentialRevision != nil
            keyChoice = keepsSavedKey ? .key : .none
        }

        var endpoint: String? { try? NativeNamedModelEndpoint.canonical(address, type: type) }
        var keyUpdate: NativeModelAPIKeyUpdate? {
            switch keyChoice {
            case .choose: nil
            case .none: .remove
            case .key:
                if key.isEmpty && keepsSavedKey { .unchanged }
                else if NativeModelEndpoint.validAPIKey(key) { .replace(key) }
                else { nil }
            }
        }
    }

    private struct ModelRow: Identifiable {
        let model: NativeNamedModelOption
        var id: Data { Data(model.id.utf8) }
    }

    private struct LimitDraft {
        var context: String
        var reply: String

        init(_ limits: NativeNamedModelLimits?) {
            context = limits?.context.map(String.init) ?? ""
            reply = limits?.reply.map(String.init) ?? ""
        }
        init(context: String, reply: String) {
            self.context = context
            self.reply = reply
        }

        var values: NativeNamedModelLimits? {
            guard case .success(let context) = NativeModelEndpoint.parseUserContextLimit(context) else { return nil }
            let replyText = reply.trimmingCharacters(in: .whitespacesAndNewlines)
            let reply = Int(replyText)
            guard replyText.isEmpty || (replyText.utf8.allSatisfy { (48...57).contains($0) } &&
                reply.map { (64...32_768).contains($0) } == true) else { return nil }
            return .init(context: context, reply: reply)
        }
    }

    private enum Work { case loading, saving }

    let local: NativeModelConnectionStore
    let named: NativeNamedModelConnectionStore
    let selection: NativeChatModelSelectionStore?
    let record: NativeNamedModelConnection?
    let testSaveFailed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Draft
    @State private var notice: NamedModelNotice?
    @State private var dismissedHTTPAddress: String?
    @State private var work: Work?
    @State private var task: Task<Void, Never>?
    @State private var testOutcome: NativeNamedModelTestResult = .untested
    @State private var testCompletedAt: Date?
    @State private var limitDrafts: [Data: LimitDraft] = [:]
    @State private var expandedLimitModels: Set<Data> = []

    init(local: NativeModelConnectionStore, named: NativeNamedModelConnectionStore,
         selection: NativeChatModelSelectionStore?, record: NativeNamedModelConnection? = nil,
         testSaveFailed: @escaping () -> Void,
         previewExpandedModelIDs: [String] = [],
         previewLimitDrafts: [String: (context: String, reply: String)] = [:]) {
        self.local = local
        self.named = named
        self.selection = selection
        self.record = record
        self.testSaveFailed = testSaveFailed
        _draft = State(initialValue: Draft(record))
        // Picture rendering only: opens a model's Limits and pre-fills its fields.
        _expandedLimitModels = State(initialValue: Set(previewExpandedModelIDs.map { Data($0.utf8) }))
        _limitDrafts = State(initialValue: Dictionary(uniqueKeysWithValues: previewLimitDrafts.map {
            (Data($0.key.utf8), LimitDraft(context: $0.value.context, reply: $0.value.reply))
        }))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(record == nil ? "Add connection" : "Edit connection").font(.title3.weight(.semibold))
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            Divider()
            Form {
                connectionFields
                modelFields
            }
            .formStyle(.grouped)
            .disabled(work != nil)
            Divider()
            HStack {
                if work != nil {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(work == .loading ? "Loading models" : "Saving connection")
                }
                Spacer()
                Button("Cancel") {
                    task?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(work == .saving)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("models.named.save")
                    .disabled(work != nil || draft.endpoint == nil || draft.keyUpdate == nil ||
                              !validLimits ||
                              draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 498, idealWidth: 560, minHeight: 456, idealHeight: 528)
        .interactiveDismissDisabled(work == .saving)
        .onDisappear { task?.cancel(); draft.key = "" }
    }

    private var connectionFields: some View {
        Section {
            TextField("Name", text: $draft.name,
                      prompt: Text("Name this connection").foregroundColor(Spectrum.subtleText))
                .multilineTextAlignment(.trailing)
                .accessibilityIdentifier("models.named.name")
            Picker("Type", selection: Binding(get: { draft.type }, set: setType)) {
                ForEach(NativeNamedModelConnectionType.allCases) { type in
                    Text(type.label).tag(type)
                }
            }
            TextField("Address", text: Binding(get: { draft.address }, set: setAddress),
                      prompt: Text(verbatim: "http://localhost:1234/v1").foregroundColor(Spectrum.subtleText))
                .multilineTextAlignment(.trailing)
                .textContentType(.URL)
                .autocorrectionDisabled()
                .accessibilityIdentifier("models.named.address")
            NamedModelKeyFields(title: "API key", keepSaved: draft.keepsSavedKey, prefix: "models.named",
                choice: Binding(get: { draft.keyChoice }, set: setKeyChoice),
                value: Binding(get: { draft.key }, set: setKey))
                .settingsAnchor(.apiKey)
            if let endpoint = draft.endpoint, endpoint.hasPrefix("http://"), dismissedHTTPAddress != endpoint {
                NamedModelNoticeRow(notice: .plainHTTP, identifier: "models.named.http.dismiss") {
                    dismissedHTTPAddress = endpoint
                }
            }
        } header: {
            HStack {
                Text("Connection")
                Spacer()
                Menu("Quick starts") {
                    ForEach(NamedModelPreset.all, id: \.name) { preset in
                        Button(preset.name) {
                            setType(preset.type)
                            setAddress(preset.address)
                            draft.name = preset.name
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityIdentifier("models.named.presets")
            }
        }
    }

    private var validLimits: Bool {
        draft.models.allSatisfy { model in limitDrafts[model.wireID].map { $0.values != nil } ?? true }
    }

    private func limitField(_ model: NativeNamedModelOption,
                            _ field: WritableKeyPath<LimitDraft, String>) -> Binding<String> {
        let inherited = record.flatMap { original in
            draft.type == original.type && draft.endpoint == original.baseURL
                ? selection?.namedModelLimits(for: original, modelID: model.id) : nil
        }
        let initial = LimitDraft(model.limits ?? inherited)
        return Binding(get: { (limitDrafts[model.wireID] ?? initial)[keyPath: field] }, set: { value in
            limitDrafts[model.wireID, default: initial][keyPath: field] = value
        })
    }

    private var modelFields: some View {
        Section("Models") {
            Button("Load models", action: loadModels)
                .accessibilityIdentifier("models.named.load")
                .disabled(draft.endpoint == nil || draft.keyUpdate == nil)
            if let notice {
                NamedModelNoticeRow(notice: notice) { self.notice = nil }
            }
            ForEach(draft.models.map { ModelRow(model: $0) }) { row in
                let reported = record.flatMap { local.namedReportedLimit(connectionID: $0.id, modelID: row.model.id) }
                let draftContextText = limitField(row.model, \.context).wrappedValue
                let draftReplyText = limitField(row.model, \.reply).wrappedValue
                let parsedUserContext: Int? = {
                    if case .success(let val) = NativeModelEndpoint.parseUserContextLimit(draftContextText) { return val }
                    return row.model.limits?.context
                }()
                let isExpanded = expandedLimitModels.contains(row.id)
                let serverLabel = draft.type == .ollama ? "Ollama" : "server"
                let generalDefault = selection?.choices(for: nil)?.choices[draft.type.legacyKind.rawValue]?.manualContextLimit
                let automaticContext = NativeModelLimitCopy.automaticContext(generalDefault: generalDefault).value
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 8) {
                        Toggle(isOn: visibility(for: row.id)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.model.name)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if !row.model.name.utf8.elementsEqual(row.model.id.utf8) {
                                    Text(row.model.id)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Text(NativeModelLimitCopy.rowSummary(
                                    userContext: parsedUserContext,
                                    reportedContext: reported,
                                    serverLabel: serverLabel,
                                    generalDefault: generalDefault,
                                    ollama: serverLabel == "Ollama"
                                ))
                                .font(.caption)
                                .foregroundStyle(Spectrum.secondary)
                                .lineLimit(2)
                            }
                        }
                        .accessibilityIdentifier("models.named.model.visible")
                        .help("Show this model in the picker")
                        Spacer(minLength: 8)
                        Button(isExpanded ? "Hide limits" : "Limits") {
                            if isExpanded { expandedLimitModels.remove(row.id) }
                            else { expandedLimitModels.insert(row.id) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier("models.named.model.limitsButton")
                    }
                    if isExpanded {
                        VStack(alignment: .leading, spacing: 10) {
                            NativeTokenLimitFieldRow(
                                label: NativeModelLimitCopy.contextLabel,
                                text: limitField(row.model, \.context),
                                placeholder: (reported ?? automaticContext).formatted(),
                                explanation: NativeModelLimitCopy.contextExplanation,
                                errorMessage: NativeModelLimitCopy.contextError(draftContextText),
                                accessibilityID: "models.named.model.contextLimit"
                            )
                            NativeTokenLimitFieldRow(
                                label: NativeModelLimitCopy.replyLabel,
                                text: limitField(row.model, \.reply),
                                placeholder: "8,192",
                                explanation: NativeModelLimitCopy.replyExplanation,
                                errorMessage: NativeModelLimitCopy.replyError(draftReplyText),
                                accessibilityID: "models.named.model.replyLimit"
                            )
                        }
                        .padding(10)
                        .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.sm, style: .continuous))
                    }
                }
                .padding(.vertical, 4)
            }
            HStack {
                TextField("Manual model ID", text: $draft.manual,
                          prompt: Text("Exact model ID").foregroundColor(Spectrum.subtleText))
                    .multilineTextAlignment(.trailing)
                    .autocorrectionDisabled()
                    .onSubmit(addManual)
                    .accessibilityIdentifier("models.named.manual")
                    .settingsAnchor(.modelID)
                Button("Add", action: addManual)
                    .buttonStyle(.borderless)
                    .disabled(draft.manual.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("models.named.manual.add")
            }
        }
    }

    private func visibility(for key: Data) -> Binding<Bool> {
        Binding(get: { draft.models.first { Data($0.id.utf8) == key }?.isVisible == true }, set: { visible in
            if let index = draft.models.firstIndex(where: { Data($0.id.utf8) == key }) {
                draft.models[index].isVisible = visible
            }
        })
    }

    private func setType(_ type: NativeNamedModelConnectionType) {
        guard draft.type != type else { return }
        draft.type = type
        resetRoute()
    }

    private func setAddress(_ value: String) {
        let previous = draft.endpoint
        draft.address = value
        if previous != draft.endpoint { resetRoute() }
    }

    private func resetRoute() {
        task?.cancel()
        draft.key = ""
        draft.keepsSavedKey = false
        if record != nil { draft.keyChoice = .choose }
        draft.models.removeAll()
        limitDrafts.removeAll()
        testOutcome = .untested
        testCompletedAt = nil
        notice = nil
        dismissedHTTPAddress = nil
    }

    private func setKeyChoice(_ choice: NamedModelKeyChoice) {
        guard choice != draft.keyChoice else { return }
        draft.keyChoice = choice
        draft.key = ""
        testOutcome = .untested
        testCompletedAt = nil
        notice = nil
    }

    private func setKey(_ value: String) {
        draft.key = value
        testOutcome = .untested
        testCompletedAt = nil
        notice = nil
    }

    private func requireUnchangedRecord() throws {
        if let record, named.connection(record.id) != record { throw NativeModelConnectionError.cancelled }
    }

    private func addManual() {
        let model = draft.manual.trimmingCharacters(in: .whitespacesAndNewlines)
        guard NativeModelEndpoint.validModelID(model) else {
            if !model.isEmpty { notice = .failure(NativeModelConnectionError.invalidModel) }
            return
        }
        if let index = draft.models.firstIndex(where: { $0.id.utf8.elementsEqual(model.utf8) }) {
            draft.models[index].isVisible = true
        } else {
            draft.models.append(.init(id: model, name: model, isManual: true))
        }
        draft.manual = ""
        notice = nil
    }

    private func loadModels() {
        guard work == nil, let endpoint = draft.endpoint, let update = draft.keyUpdate else { return }
        let type = draft.type
        notice = nil
        work = .loading
        task = Task {
            defer { work = nil; task = nil }
            do {
                try requireUnchangedRecord()
                let discovered = try await local.discoverNamedModels(id: record?.id, type: type,
                    baseURL: endpoint, keyUpdate: update)
                try Task.checkCancellation()
                let choices = Dictionary(uniqueKeysWithValues: draft.models.map { (Data($0.id.utf8), $0) })
                let discoveredIDs = Set(discovered.map { Data($0.id.utf8) })
                let manual = draft.models.filter { $0.isManual && !discoveredIDs.contains(Data($0.id.utf8)) }
                var seen = Set<Data>()
                draft.models = discovered.compactMap { row in
                    let key = Data(row.id.utf8)
                    guard seen.insert(key).inserted else { return nil }
                    let former = choices[key]
                    return .init(id: row.id, name: row.name, isManual: former?.isManual ?? false,
                                 isVisible: former?.isVisible ?? true, limits: former?.limits)
                } + manual
                testCompletedAt = Date()
                if discovered.isEmpty {
                    testOutcome = .failed(.unsupportedDiscovery)
                    notice = .failure(NativeModelConnectionError.unsupportedDiscovery)
                } else {
                    testOutcome = .succeeded
                }
            } catch {
                let modelError = error as? NativeModelConnectionError
                guard !Task.isCancelled, !(error is CancellationError), modelError != .cancelled else { return }
                testCompletedAt = Date()
                testOutcome = .failed(modelError ?? .unreachable)
                notice = .failure(error)
            }
        }
    }

    private func save() {
        guard work == nil, validLimits, let endpoint = draft.endpoint, let update = draft.keyUpdate else { return }
        notice = nil
        work = .saving
        let captured = draft
        let models = captured.models.map { option in
            var model = option
            if let values = limitDrafts[model.wireID]?.values { model.limits = values }
            return model
        }
        let outcome = testOutcome
        let completedAt = testCompletedAt
        task = Task {
            defer { work = nil; task = nil }
            do {
                try requireUnchangedRecord()
                let id: UUID
                if let record {
                    id = record.id
                    try await named.edit(id: id, name: captured.name, type: captured.type,
                        baseURL: endpoint, models: models, keyUpdate: update)
                } else {
                    id = try await named.add(name: captured.name, type: captured.type,
                        baseURL: endpoint, models: models, keyUpdate: update)
                }
                if let completedAt {
                    do {
                        let ticket = try named.beginTest(for: id)
                        let error: NativeModelConnectionError?
                        if case .failed(let failure) = outcome { error = failure } else { error = nil }
                        try await named.finishTest(for: id, attempt: ticket, error: error, completedAt: completedAt)
                    } catch {
                        testSaveFailed()
                    }
                }
                draft.key = ""
                dismiss()
            } catch {
                if !Task.isCancelled { notice = .failure(error) }
            }
        }
    }
}

@MainActor
private struct NamedModelAwayEditor: View {
    let named: NativeNamedModelConnectionStore
    @Environment(\.dismiss) private var dismiss
    let record: NativeNamedModelConnection
    @State private var address: String
    @State private var mode: NativeAwayMode
    @State private var keyChoice: NamedModelKeyChoice
    @State private var keepsSavedKey: Bool
    @State private var key = ""
    @State private var notice: NamedModelNotice?
    @State private var dismissedHTTPAddress: String?
    @State private var saving = false

    init(named: NativeNamedModelConnectionStore, record: NativeNamedModelConnection) {
        self.named = named
        self.record = record
        _address = State(initialValue: record.awaySettings?.tailscaleAddress ?? "")
        _mode = State(initialValue: record.awaySettings?.mode ?? .ask)
        let hasKey = record.alternateCredential?.revision != nil
        _keepsSavedKey = State(initialValue: hasKey)
        _keyChoice = State(initialValue: hasKey ? .key : record.alternateCredential == nil ? .choose : .none)
    }

    private var modeNeedsAddress: Bool { mode != .off && !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var canonicalAddress: String? {
        let adapter = record.type == .ollama ? NativeLocalProviderKind.ollama : .custom
        return try? NativeAwayRouting.canonicalTailscaleAddress(address, homeAddress: record.baseURL, kind: adapter)
    }

    private var canSave: Bool {
        let empty = address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard !saving, empty || canonicalAddress != nil else { return false }
        guard modeNeedsAddress else { return true }
        switch keyChoice {
        case .choose: return false
        case .none: return true
        case .key: return keepsSavedKey && key.isEmpty || NativeModelEndpoint.validAPIKey(key)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Away settings").font(.title3.weight(.semibold))
                    Text(record.name).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            Divider()
            Form {
                Section("Tailscale") {
                    Picker("When away", selection: $mode) {
                        Text("Off").tag(NativeAwayMode.off)
                        Text("Ask first").tag(NativeAwayMode.ask)
                        Text("Use Tailscale automatically").tag(NativeAwayMode.automatic)
                    }
                    TextField("Away address", text: Binding(get: { address }, set: setAddress),
                              prompt: Text("Tailscale IP or .ts.net address"))
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("models.named.away.address")
                        .settingsAnchor(.homeNetwork)
                    if modeNeedsAddress {
                        NamedModelKeyFields(title: "Away API key", keepSaved: keepsSavedKey, prefix: "models.named.away",
                            choice: Binding(get: { keyChoice }, set: { choice in
                                guard keyChoice != choice else { return }
                                keyChoice = choice
                                key = ""
                                notice = nil
                            }), value: $key)
                    }
                    if let canonicalAddress, canonicalAddress.hasPrefix("http://"),
                       dismissedHTTPAddress != canonicalAddress {
                        NamedModelNoticeRow(notice: .plainHTTP, identifier: "models.named.away.http.dismiss") {
                            dismissedHTTPAddress = canonicalAddress
                        }
                    }
                    if let notice { NamedModelNoticeRow(notice: notice) { self.notice = nil } }
                }
            }
            .formStyle(.grouped)
            .disabled(saving)
            Divider()
            HStack {
                if saving { ProgressView().controlSize(.small).accessibilityLabel("Saving away settings") }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("models.named.away.save")
                    .disabled(!canSave)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 498, idealWidth: 540, minHeight: 308, idealHeight: 410)
        .interactiveDismissDisabled(saving)
        .onDisappear { key = "" }
    }

    private func setAddress(_ value: String) {
        let previous = canonicalAddress
        address = value
        if previous != canonicalAddress {
            key = ""
            keepsSavedKey = false
            keyChoice = .choose
            notice = nil
            dismissedHTTPAddress = nil
        }
    }

    private func save() {
        guard canSave else { return }
        guard named.connection(record.id) == record else {
            notice = .init(text: "This connection changed. Reopen its away settings.", symbol: "exclamationmark.circle",
                           color: Spectrum.warning)
            return
        }
        let newEndpoint = canonicalAddress
        let newMode = mode
        let keyUpdate: NativeModelAPIKeyUpdate
        if !modeNeedsAddress || (keyChoice == .key && keepsSavedKey && key.isEmpty) {
            keyUpdate = .unchanged
        } else if keyChoice == .none {
            keyUpdate = .remove
        } else {
            keyUpdate = .replace(key)
        }
        saving = true
        notice = nil
        Task {
            defer { saving = false }
            do {
                try await named.setAwaySettings(.init(tailscaleAddress: newEndpoint, mode: newMode),
                                                for: record.id, keyUpdate: keyUpdate)
                key = ""
                dismiss()
            } catch {
                notice = .failure(error)
            }
        }
    }
}

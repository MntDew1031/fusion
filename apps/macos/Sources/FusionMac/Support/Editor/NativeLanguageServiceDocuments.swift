import Foundation
import FusionCore
import FusionLanguageServiceProtocol

/// Coordinates supplied native editor buffers for one already-authorized helper.
/// No filesystem reads, saves or model calls occur here. Explicit completion
/// acceptance uses the supplied editor's native mutation path. Production
/// workspace ownership/quit and editor presentation remain integration work.
@MainActor
final class NativeLanguageServiceDocuments {
    enum Failure: Error, Equatable { case unavailable, documentLimit, invalidPath, wrongProject, duplicatePath, invalidResponse, resultLimit }
    enum State: Equatable { case pending, ready, suspended, unavailable(Failure) }
    struct CompletionReport {
        let id: UUID
        let items: [NativeLanguageServicePresentation.Completion]
        let truncated: Bool
    }
    struct DiagnosticReport {
        let id = UUID()
        let items: [NativeLanguageServicePresentation.Diagnostic]
        let truncated: Bool
    }
    private static let maximumDocuments = 8
    private static let maximumHelperTextBytes = 8 * 1024 * 1024
    private static let maximumReportBytes = 256 * 1024 // Per report/document; eight documents maximum.

    private let session: any NativeLanguageServiceSession
    private let isCurrentSession: @MainActor () -> Bool
    private var entries: [UUID: Entry] = [:]
    private var order: [UUID] = []
    private var nextIndex = 0
    private var closed = false
    private var task: Task<Void, Never>?
    var isSettled: Bool { task == nil }

    /// The callback must bind the exact retained registry admission, not merely
    /// a provider name, project path or a session that happens to be ready.
    init(session: any NativeLanguageServiceSession, isCurrent: @escaping @MainActor () -> Bool) {
        self.session = session; isCurrentSession = isCurrent
    }
    convenience init?(registry: NativeLanguageServiceRegistry) {
        guard let session = registry.currentSession, let admissionID = registry.snapshot.admissionID else { return nil }
        self.init(session: session) { [weak registry] in
            registry?.snapshot.admissionID == admissionID && (registry?.currentSession as AnyObject?) === session
        }
    }

    /// A source-backed editor supplies its exact native path. For an unsaved
    /// draft this is a native project-relative Swift filename, not file access.
    @discardableResult
    func attach(_ editor: NativeEditorSession, relativePath: ProjectRelativePath) throws -> UUID {
        guard current else { throw Failure.unavailable }
        let path = try Self.swiftPath(relativePath)
        if let existing = entries.values.first(where: { $0.editor === editor && !$0.detached }) { return existing.id }
        guard entries.count < Self.maximumDocuments else { throw Failure.documentLimit }
        let entry = Entry(editor: editor, path: path)
        let snapshot = try capture(entry)
        guard !entries.values.contains(where: {
            (!$0.detached && ((try? token($0).path) ?? $0.path) == snapshot.token.path)
                || $0.wire?.token.path == snapshot.token.path
        }) else {
            throw Failure.duplicatePath
        }
        entries[entry.id] = entry; order.append(entry.id)
        if task == nil { task = Task { [self] in await run() } }
        return entry.id
    }
    func detach(_ id: UUID) {
        guard let entry = entries[id] else { return }
        entry.detached = true; entry.completionIntent = nil; entry.completion = nil; entry.diagnostics = nil
    }
    func close() {
        closed = true
        for id in order { detach(id) }
    }
    @discardableResult
    func requestCompletion(_ id: UUID) -> Bool {
        guard current, let entry = entries[id], !entry.detached,
              let snapshot = try? capture(entry), snapshot.token.range.length == 0 else { return false }
        entry.completionIntent = Intent(id: UUID(), token: snapshot.token)
        entry.completion = nil
        return true
    }
    func completions(_ id: UUID) -> CompletionReport? {
        guard current, let entry = entries[id], !entry.detached, let value = entry.completion,
              matches(value.token, entry, includingSelection: true) else { return nil }
        return value.report
    }
    func isAttached(_ id: UUID, to editor: NativeEditorSession) -> Bool {
        guard current, let entry = entries[id], !entry.detached else { return false }
        return entry.editor === editor
    }
    /// The UI returns an identity and item index, never replacement text/ranges.
    /// Consume before entering AppKit: a reentrant or repeated accept cannot
    /// apply the same report twice. No await separates currentness from editing.
    @discardableResult
    func applyCompletion(_ id: UUID, reportID: UUID, itemIndex: Int) -> Bool {
        guard current, let entry = entries[id], !entry.detached,
              let value = entry.completion, value.report.id == reportID,
              value.report.items.indices.contains(itemIndex),
              matches(value.token, entry, includingSelection: true),
              let editor = entry.editor else { return false }
        entry.completion = nil
        entry.completionIntent = nil
        return editor.insertLanguageServiceCompletion(value.report.items[itemIndex],
            expectedRevision: value.token.revision, expectedGeneration: value.token.generation,
            expectedSelection: value.token.range)
    }
    func diagnostics(_ id: UUID) -> DiagnosticReport? {
        guard current, let entry = entries[id], !entry.detached, let value = entry.diagnostics,
              matches(value.token, entry, includingSelection: false) else { return nil }
        return value.report
    }
    /// A Problems row returns its immutable report identity and item index;
    /// ranges and text are recovered from the current native report only.
    @discardableResult
    func selectDiagnostic(_ id: UUID, reportID: UUID, itemIndex: Int) -> Bool {
        guard current, let entry = entries[id], !entry.detached,
              let value = entry.diagnostics, value.report.id == reportID,
              value.report.items.indices.contains(itemIndex),
              matches(value.token, entry, includingSelection: false), let editor = entry.editor else { return false }
        return editor.revealLanguageServiceDiagnostic(value.report.items[itemIndex].range) {
            self.current && self.entries[id] === entry && !entry.detached &&
                entry.diagnostics?.report.id == reportID &&
                self.matches(value.token, entry, includingSelection: false)
        }
    }
    func state(_ id: UUID) -> State {
        guard current, let entry = entries[id], !entry.detached, let editor = entry.editor, !editor.isClosed else {
            return .unavailable(.unavailable)
        }
        guard editor.permitsLanguageServiceRequests else { return .suspended }
        if let failure = entry.failure { return .unavailable(failure) }
        return diagnostics(id) == nil ? .pending : .ready
    }
    private var current: Bool { !closed && session.state == .ready && isCurrentSession() }

    private struct Token {
        let documentID: UUID
        let revision: UInt64
        let source: EditorSourceBinding?
        let path: String
        let generation: UInt64
        let range: NSRange
        func sameContent(_ other: Token) -> Bool {
            documentID == other.documentID && revision == other.revision && source == other.source
                && path.utf8.elementsEqual(other.path.utf8)
        }
        func sameBinding(_ other: Token) -> Bool {
            documentID == other.documentID && source == other.source && path.utf8.elementsEqual(other.path.utf8)
        }
        func sameRequest(_ other: Token) -> Bool {
            sameContent(other) && generation == other.generation && range == other.range
        }
    }
    private struct Snapshot { let token: Token; let text: String; let bytes: Int }
    private struct Wire { let id: UUID; let token: Token; let bytes: Int }
    private struct Intent { let id: UUID; let token: Token }
    private struct CompletionValue { let token: Token; let report: CompletionReport }
    private struct DiagnosticValue { let token: Token; let report: DiagnosticReport }
    private final class Entry {
        let id = UUID()
        weak var editor: NativeEditorSession?
        let path: String
        var detached = false
        var wire: Wire?
        var completionIntent: Intent?
        var completion: CompletionValue?
        var diagnostics: DiagnosticValue?
        var failure: Failure?
        init(editor: NativeEditorSession, path: String) { self.editor = editor; self.path = path }
    }
    private static func swiftPath(_ value: ProjectRelativePath) throws -> String {
        let parts = try value.components.map { part -> String in
            guard let string = String(data: part.bytes, encoding: .utf8), !string.contains("\\") else { throw Failure.invalidPath }
            return string
        }
        let path = parts.joined(separator: "/")
        guard !path.isEmpty, path.hasSuffix(".swift"), path.utf8.count <= 4096 else { throw Failure.invalidPath }
        return path
    }
    private func token(_ entry: Entry) throws -> Token {
        guard let editor = entry.editor, !editor.isClosed, editor.permitsLanguageServiceRequests else { throw Failure.unavailable }
        let document = editor.document
        var path = entry.path
        if let source = document.source {
            let selection = session.selection
            guard source.profileID == selection.profileID, source.windowID == selection.windowID,
                  source.grantID == selection.grantID, source.grantRevision == selection.grantRevision,
                  source.rootIdentity == selection.rootIdentity else { throw Failure.wrongProject }
            path = try Self.swiftPath(source.relativePath)
        }
        return Token(documentID: document.id, revision: document.revision, source: document.source, path: path,
                     generation: editor.languageServiceGeneration, range: editor.selectedRange)
    }
    private func capture(_ entry: Entry) throws -> Snapshot {
        let token = try token(entry)
        guard let editor = entry.editor else { throw Failure.unavailable }
        let text = editor.document.text, bytes = text.utf8.count
        guard bytes <= NativeSourceTextCoordinates.maximumUTF8Bytes, !text.contains("\0") else { throw Failure.documentLimit }
        return Snapshot(token: token, text: text, bytes: bytes)
    }
    private func matches(_ expected: Token, _ entry: Entry, includingSelection: Bool) -> Bool {
        guard let observed = try? token(entry) else { return false }
        return includingSelection ? expected.sameRequest(observed) : expected.sameContent(observed)
    }

    /// One retained pump, one admitted request at a time across all documents.
    /// Native changes replace intent metadata, never enqueue per-keystroke tasks
    /// or text copies. A stale query is consumed and discarded, not wire-retired:
    /// this preserves its completion receipt and prevents request-slot leaks.
    private func run() async {
        defer {
            entries.removeAll(); order.removeAll(); nextIndex = 0; task = nil
        }
        while !order.isEmpty {
            guard session.state == .ready, isCurrentSession() else { session.cancel(); break }
            if nextIndex >= order.count { nextIndex = 0 }
            let id = order[nextIndex]; nextIndex = (nextIndex + 1) % order.count
            guard let entry = entries[id] else { continue }
            do {
                if entry.detached || entry.editor == nil || entry.editor?.isClosed == true {
                    if let wire = entry.wire { try await closeWire(entry, wire) }
                    entries.removeValue(forKey: id); order.removeAll { $0 == id }
                    continue
                }
                guard entry.editor?.permitsLanguageServiceRequests == true else {
                    entry.completionIntent = nil; entry.completion = nil
                    try await Task.sleep(for: .milliseconds(20)); continue
                }
                let snapshot: Snapshot
                do { snapshot = try capture(entry) }
                catch let failure as Failure {
                    entry.failure = failure; entry.completion = nil; entry.diagnostics = nil
                    if let wire = entry.wire { try await closeWire(entry, wire) }
                    try await Task.sleep(for: .milliseconds(20)); continue
                }
                if let completion = entry.completion, !completion.token.sameRequest(snapshot.token) { entry.completion = nil }
                if let diagnostics = entry.diagnostics, !diagnostics.token.sameContent(snapshot.token) { entry.diagnostics = nil }
                if let intent = entry.completionIntent, !intent.token.sameRequest(snapshot.token) { entry.completionIntent = nil }
                if let wire = entry.wire, !wire.token.sameBinding(snapshot.token) {
                    try await closeWire(entry, wire); continue
                }
                if entries.values.contains(where: { $0 !== entry && $0.wire?.token.path == snapshot.token.path }) {
                    entry.failure = .duplicatePath
                    try await Task.sleep(for: .milliseconds(20)); continue
                }
                if entry.wire == nil || entry.wire?.token.sameContent(snapshot.token) == false {
                    let retained = entries.values.reduce(0) { $0 + ($1.wire?.bytes ?? 0) } - (entry.wire?.bytes ?? 0)
                    guard retained + snapshot.bytes <= Self.maximumHelperTextBytes else {
                        entry.failure = .documentLimit; try await Task.sleep(for: .milliseconds(20)); continue
                    }
                    let wireID = entry.wire?.id ?? UUID()
                    let method: FusionLanguageServiceRequest.Method = entry.wire == nil ? .open : .change
                    let reply = try await exchange(.init(method: method, documentID: wireID, revision: snapshot.token.revision,
                                                        relativePath: method == .open ? snapshot.token.path : nil, text: snapshot.text))
                    try requireOK(reply)
                    entry.wire = Wire(id: wireID, token: snapshot.token, bytes: snapshot.bytes)
                    entry.failure = nil
                    continue
                }
                guard let wire = entry.wire else { continue }
                if let intent = entry.completionIntent {
                    guard let coordinates = NativeSourceTextCoordinates(snapshot.text),
                          let offset = coordinates.utf8Offset(forUTF16Offset: snapshot.token.range.location) else {
                        entry.completionIntent = nil; entry.failure = .invalidResponse; continue
                    }
                    let reply = try await exchange(.init(method: .completion, documentID: wire.id, revision: wire.token.revision, offset: offset))
                    guard current, !entry.detached, entry.completionIntent?.id == intent.id,
                          matches(snapshot.token, entry, includingSelection: true) else { continue }
                    entry.completionIntent = nil
                    guard let items = NativeLanguageServicePresentation.completions(reply, source: snapshot.text) else { throw Failure.invalidResponse }
                    guard items.reduce(0, { $0 + $1.label.utf8.count + $1.insertText.utf8.count + 64 + $1.placeholders.count * 16 }) <= Self.maximumReportBytes else {
                        entry.failure = .resultLimit; continue
                    }
                    entry.completion = CompletionValue(token: snapshot.token,
                        report: CompletionReport(id: intent.id, items: items, truncated: reply.truncated == true))
                    entry.failure = nil
                    continue
                }
                if entry.diagnostics == nil && entry.failure != .resultLimit {
                    let reply = try await exchange(.init(method: .diagnostics, documentID: wire.id, revision: wire.token.revision))
                    guard current, !entry.detached, matches(snapshot.token, entry, includingSelection: true) else { continue }
                    guard let items = NativeLanguageServicePresentation.diagnostics(reply, source: snapshot.text) else { throw Failure.invalidResponse }
                    guard items.reduce(0, { $0 + $1.message.utf8.count + 64 }) <= Self.maximumReportBytes else {
                        entry.failure = .resultLimit; continue
                    }
                    entry.diagnostics = DiagnosticValue(token: snapshot.token,
                        report: DiagnosticReport(items: items, truncated: reply.truncated == true))
                    entry.failure = nil
                    continue
                }
                try await Task.sleep(for: .milliseconds(20))
            } catch {
                // An acknowledgement/protocol/transport failure makes the
                // helper's buffer state uncertain. The registry joins shutdown;
                // never manufacture a clean diagnostics report or reopen here.
                entry.failure = (error as? Failure) ?? .unavailable
                entry.completion = nil; entry.diagnostics = nil
                session.cancel(); break
            }
        }
    }
    private func closeWire(_ entry: Entry, _ wire: Wire) async throws {
        let reply = try await exchange(.init(method: .close, documentID: wire.id, revision: wire.token.revision))
        try requireOK(reply); entry.wire = nil
    }
    private func requireOK(_ reply: FusionLanguageServiceResponse) throws {
        guard reply.status == .ok else { throw Failure.invalidResponse }
    }
    private func exchange(_ command: NativeLanguageServiceConnection.Command) async throws -> FusionLanguageServiceResponse {
        guard session.state == .ready, isCurrentSession() else { throw Failure.unavailable }
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        let id = try await session.submit(command)
        while session.state == .ready, isCurrentSession(), ContinuousClock.now < deadline {
            if let outcome = try await session.takeResult(id) {
                guard session.state == .ready, isCurrentSession(), ContinuousClock.now < deadline else { throw Failure.unavailable }
                guard case .reply(let reply) = outcome, reply.id == id,
                      reply.documentID == command.documentID, reply.revision == command.revision else { throw Failure.invalidResponse }
                return reply
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure.unavailable
    }
}

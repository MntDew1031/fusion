import Foundation
import Observation

/// Retains one window's helper and document pumps through physical settlement.
/// The native workspace supplies lifecycle events; views cannot grant access.
@MainActor @Observable
final class ProjectLanguageServiceCoordinator {
    enum Phase: Equatable { case disabled, starting, ready, stopping, unavailable, closed }
    struct Receipt: Equatable {
        let ownerID: UUID
        let authorityEpoch: UUID
        let bindingEpoch: UUID
    }

    let windowID: UUID
    private(set) var phase: Phase = .disabled
    private var problemSnapshots: [UUID: NativeEditorProblemsSnapshot] = [:]
    @ObservationIgnored private let id = UUID()
    // Native menus capture receipts. Observe changes so a tab switch or
    // revocation refreshes the next action without requiring a phase change.
    private var authorityEpoch = UUID()
    private var bindingEpoch = UUID()
    @ObservationIgnored private let registry: NativeLanguageServiceRegistry
    @ObservationIgnored private let prepare: NativeLanguageServiceRegistry.Prepare
    @ObservationIgnored private weak var projects: ProjectWindowStore?
    @ObservationIgnored private var documents: NativeLanguageServiceDocuments?
    @ObservationIgnored private var retiredDocuments: [NativeLanguageServiceDocuments] = []
    @ObservationIgnored private var bindings: [UUID: Binding] = [:]
    @ObservationIgnored private var supervisor: Task<Void, Never>?
    @ObservationIgnored private var held = false
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var reconciling = false
    @ObservationIgnored private var invalidating = false
    @ObservationIgnored private var finishing = false
    @ObservationIgnored private var drainDeadline: ContinuousClock.Instant?

    init(windowID: UUID, prepare: @escaping NativeLanguageServiceRegistry.Prepare,
         limits: NativeLanguageServiceRegistry.Limits = .init()) {
        self.windowID = windowID; self.prepare = prepare
        registry = NativeLanguageServiceRegistry(windowID: windowID, limits: limits)
    }

    func bind(to projects: ProjectWindowStore) {
        precondition(self.projects == nil && projects.windowID == windowID)
        self.projects = projects
    }

    var receipt: Receipt { .init(ownerID: id, authorityEpoch: authorityEpoch, bindingEpoch: bindingEpoch) }
    var isSettled: Bool {
        registry.snapshot.isSettled && documents == nil && retiredDocuments.allSatisfy(\.isSettled)
            && supervisor == nil
    }
    var canEnable: Bool {
        !closed && !held && !invalidating && !finishing && isSettled && projects?.selection != nil && projects?.phase == .idle
    }
    var boundDocumentCount: Int { bindings.count }

    func problems(for buffer: EditorBufferStore) -> NativeEditorProblemsSnapshot {
        _ = problemSnapshots[buffer.id]
        if buffer.document.source == nil {
            return .init(state: buffer.sourceStatus == .detachedSnapshot ? .detached : .draft)
        }
        guard let projects, let source = buffer.document.source,
              projects.editors.panes[source.paneID]?.selectedBuffer === buffer,
              projects.editors.panes[source.paneID]?.isAdmittedSourceEditor(buffer.id) == true else {
            return .init(state: .detached)
        }
        guard source.relativePath.components.last.flatMap({ String(data: $0.bytes, encoding: .utf8) })?.hasSuffix(".swift") == true else {
            return .init(state: .unsupported)
        }
        switch phase {
        case .disabled, .closed: return .init(state: .disabled)
        case .starting: return .init(state: .starting)
        case .stopping: return .init(state: .stopping)
        case .unavailable: return .init(state: .unavailable)
        case .ready: break
        }
        guard !closed, !held, !invalidating, let documents else { return .init(state: .checking) }
        guard let binding = bindings[buffer.id] else {
            return problemSnapshots[buffer.id] ?? .init(state: .checking)
        }
        guard binding.editor === buffer.session,
              binding.sourceGeneration == buffer.sourceGeneration else { return .init(state: .checking) }
        switch documents.state(binding.documentID) {
        case .pending: return .init(state: .checking)
        case .suspended: return .init(state: .paused)
        case .unavailable: return .init(state: .unavailable)
        case .ready:
            // Accessors validate the exact current text immediately, so a
            // cached row disappears on edit without waiting for the next poll.
            guard let report = documents.diagnostics(binding.documentID),
                  let cached = problemSnapshots[buffer.id], cached.reportID == report.id else {
                return .init(state: .checking)
            }
            return cached
        }
    }

    @discardableResult
    func selectDiagnostic(bufferID: UUID, reportID: UUID, itemIndex: Int) -> Bool {
        guard !closed, !held, !invalidating, let projects, projects.phase == .idle,
              let binding = bindings[bufferID], let editor = binding.editor,
              let pane = projects.editors.panes[binding.paneID],
              pane.selectedBuffer?.id == bufferID, pane.selectedBuffer?.session === editor,
              pane.isAdmittedSourceEditor(bufferID), let documents else { return false }
        return documents.selectDiagnostic(binding.documentID, reportID: reportID, itemIndex: itemIndex)
    }

    func invalidateBindings(paneID: UUID) {
        for (id, binding) in bindings where binding.paneID == paneID {
            unbind(id, documents: documents)
        }
    }

    /// Only a deliberate native project action invokes enable. There is no
    /// restored-path, view-appearance or model-tool fallback that invokes it.
    @discardableResult
    func enable() -> Bool {
        guard canEnable, let projects,
              let scope = ProjectLanguageServiceReadScope.request(in: projects) else { return false }
        guard registry.request(scope: scope, prepare: prepare) else { scope.revoke(); return false }
        authorityEpoch = UUID(); drainDeadline = nil
        // Install retained ownership before publishing observable state.
        supervisor = Task { [self] in await supervise() }
        phase = .starting
        return true
    }

    /// Revocation removes all editor bindings synchronously. Cancellation is
    /// only a request: supervisor retains every pump until its actual return.
    func invalidate() {
        guard !invalidating else { return }
        invalidating = true
        defer { invalidating = false }
        authorityEpoch = UUID()
        retireDocuments()
        registry.cancel()
        if drainDeadline == nil { drainDeadline = .now.advanced(by: .seconds(5)) }
        phase = closed ? .closed : (isSettled ? .disabled : .stopping)
    }
    func freeze() {
        held = true
        invalidate()
    }
    func thaw() {
        guard !closed, held else { return }
        held = false; authorityEpoch = UUID()
        // Never revive the revoked scope or its previous document bindings.
    }
    func close() {
        guard !closed else { return }
        closed = true; held = true
        invalidate()
        registry.close()
    }

    /// False preserves all ownership. Repeated observations cannot extend the
    /// original deadline or authorize a replacement while cleanup remains live.
    func drain() async -> Bool {
        if drainDeadline == nil { invalidate() }
        let deadline = drainDeadline!
        while !isSettled, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(20)) }
            catch { return false }
        }
        return isSettled
    }

    /// Called synchronously by retained editor owners after membership/source
    /// changes. The supervisor retries transient document-close backpressure.
    func reconcileBindings() {
        guard !reconciling else { return }
        reconciling = true
        defer { reconciling = false }
        guard !closed, !held, !invalidating, let projects, projects.phase == .idle,
              let session = registry.currentSession, projects.selection == session.selection,
              let documents else { unbindAll(); return }
        var candidates: [UUID: EditorBufferStore] = [:]
        for pane in projects.editors.panes.values where !pane.isRetired {
            guard let buffer = pane.selectedBuffer, pane.isAdmittedSourceEditor(buffer.id),
                  let source = buffer.document.source, !buffer.session.isClosed,
                  source.relativePath.components.last.flatMap({ String(data: $0.bytes, encoding: .utf8) })?.hasSuffix(".swift") == true else { continue }
            candidates[buffer.id] = buffer
        }
        for id in Array(problemSnapshots.keys) where candidates[id] == nil {
            problemSnapshots.removeValue(forKey: id)
        }
        for (id, binding) in bindings {
            guard let buffer = candidates[id], binding.editor === buffer.session,
                  binding.sourceGeneration == buffer.sourceGeneration,
                  documents.isAttached(binding.documentID, to: buffer.session) else {
                unbind(id, documents: documents); continue
            }
        }
        for id in candidates.keys.sorted(by: { $0.uuidString < $1.uuidString }) where bindings[id] == nil {
            guard let buffer = candidates[id], let source = buffer.document.source else { continue }
            let documentID: UUID
            do { documentID = try documents.attach(buffer.session, relativePath: source.relativePath) }
            catch {
                // An unavailable candidate is not an in-flight check. Keep the
                // existing retries: another pane's wire may still be closing.
                let failed = NativeEditorProblemsSnapshot(state: .unavailable)
                if problemSnapshots[id] != failed { problemSnapshots[id] = failed }
                continue
            }
            let binding = Binding(editor: buffer.session, paneID: source.paneID,
                                  documentID: documentID, sourceGeneration: buffer.sourceGeneration)
            bindings[id] = binding
            bindingEpoch = UUID()
            // Publish ownership before entering AppKit, whose presentation
            // callbacks can synchronously change the selected tab or project.
            guard buffer.session.bindLanguageService(documents, documentID: documentID),
                  bindings[id] === binding, !closed, !held,
                  buffer.sourceGeneration == binding.sourceGeneration, buffer.document.source == source,
                  documents.isAttached(documentID, to: buffer.session),
                  projects.editors.panes[source.paneID]?.selectedBuffer === buffer,
                  projects.editors.panes[source.paneID]?.isAdmittedSourceEditor(id) == true else {
                unbind(id, documents: documents)
                documents.detach(documentID)
                continue
            }
        }
    }

    private func unbind(_ id: UUID, documents: NativeLanguageServiceDocuments?) {
        guard let binding = bindings.removeValue(forKey: id) else { return }
        bindingEpoch = UUID()
        problemSnapshots.removeValue(forKey: id)
        binding.editor?.bindLanguageService(nil, documentID: nil)
        documents?.detach(binding.documentID)
    }
    private func unbindAll() {
        for id in Array(bindings.keys) { unbind(id, documents: documents) }
        if !problemSnapshots.isEmpty { problemSnapshots.removeAll() }
    }
    private func retireDocuments() {
        unbindAll()
        if let documents {
            self.documents = nil
            documents.close()
            retiredDocuments.append(documents)
        }
    }
    private func supervise() async {
        while true {
            retiredDocuments.removeAll { $0.isSettled }
            if !closed, !held, registry.currentSession != nil {
                if documents == nil { documents = NativeLanguageServiceDocuments(registry: registry) }
                reconcileBindings()
                if !closed, !held, registry.currentSession != nil {
                    refreshProblemSnapshots()
                    if phase != .ready { phase = .ready }
                }
            } else {
                retireDocuments()
                if registry.snapshot.isSettled, retiredDocuments.allSatisfy(\.isSettled) { break }
                let registryPhase = registry.snapshot.phase
                let next: Phase = closed ? .closed : (registryPhase == .preparing || registryPhase == .starting ? .starting : .stopping)
                if phase != next { phase = next }
            }
            // Never cancel this task: it retains retirement after observation
            // timeouts or removal of the owning window from its visible layout.
            try? await Task.sleep(for: .milliseconds(20))
        }
        retiredDocuments.removeAll()
        finishing = true
        supervisor = nil
        if closed { phase = .closed }
        else {
            switch registry.snapshot.failure {
            case .preparationFailed, .invalidSession, .readyTimedOut, .sessionStopped: phase = .unavailable
            default: phase = .disabled
            }
        }
        finishing = false
    }

    private func refreshProblemSnapshots() {
        guard let documents else { return }
        for (id, binding) in bindings {
            guard let editor = binding.editor else { continue }
            guard let report = documents.diagnostics(binding.documentID) else {
                let state: NativeEditorProblemsSnapshot.State
                switch documents.state(binding.documentID) {
                case .suspended: state = .paused
                case .unavailable: state = .unavailable
                default: state = .checking
                }
                let next = NativeEditorProblemsSnapshot(state: state)
                if problemSnapshots[id] != next { problemSnapshots[id] = next }
                continue
            }
            guard problemSnapshots[id]?.reportID != report.id else { continue }
            problemSnapshots[id] = .init(report: report, source: editor.document.text)
        }
    }
    private final class Binding {
        weak var editor: NativeEditorSession?
        let paneID: UUID
        let documentID: UUID
        let sourceGeneration: UUID
        init(editor: NativeEditorSession, paneID: UUID, documentID: UUID, sourceGeneration: UUID) {
            self.editor = editor; self.paneID = paneID
            self.documentID = documentID; self.sourceGeneration = sourceGeneration
        }
    }
}

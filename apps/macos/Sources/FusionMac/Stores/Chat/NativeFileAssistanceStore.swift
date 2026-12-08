import CryptoKit
import Foundation
import FusionCore
import Observation

/// Retained native intent only. No value here grants filesystem authority.
@MainActor @Observable
final class NativeFileAssistanceStore {
    // Covers retained before/proposed text, explicit-format validation bytes,
    // and worst-case escaped conversation/context JSON, base64, authenticated
    // JSON and line copies coexisting during preflight (including rejected frames).
    // The ordinary chat allocation policy is unchanged.
    static let reservationBytes = 4 * 1_048_576

    struct Scope: Equatable {
        let windowID: UUID
        let paneID: UUID
        let threadID: UUID?
        let selectionGeneration: UInt64
    }
    enum Failure: String, Error, LocalizedError {
        case unavailable, busy, capacity, fileTooLarge, invalidFileName, stale, retryAfterEditing, invalidProposal
        var errorDescription: String? {
            switch self {
            case .unavailable: "File assistance is not available in this pane."
            case .busy: "Finish the current file request before selecting another file."
            case .capacity: "Discard another file proposal or wait for its request to finish, then try again."
            case .fileTooLarge: "This file is too large for file assistance (16 KB limit)."
            case .invalidFileName: "This file name is too long to include in file assistance."
            case .stale: "File changed — regenerate using current text."
            case .retryAfterEditing: "Finish text composition or closing before applying this proposal."
            case .invalidProposal: "The model did not return a complete proposal for this file."
            }
        }
    }
    struct ContextPresentation: Equatable {
        let mode: NativeRuntimeFileMode
        let displayName: String
        let textByteCount: Int
    }
    struct ReviewPresentation: Identifiable {
        let id: UUID
        let messageID: UUID
        let mode: NativeRuntimeFileMode
        let displayName: String
        let beforeText: String?
        let proposedText: String
        let suggestedName: String?
        fileprivate let retention: RunLease
    }
    struct ApplicationPresentation {
        let messageID: UUID
        let text: String
    }
    private(set) var lastApplication: ApplicationPresentation?

    /// Synchronous application input; never returned as a reusable apply ticket.
    struct Application {
        let editorWindow: EditorWindowStore
        let editorPane: EditorPaneStore
        let buffer: EditorBufferStore?
        let text: String
        let format: EditorTextFormat
        let suggestedName: String?
    }

    @MainActor final class RunLease {
        let requestID: String
        let context: NativeRuntimeFileAssistance
        fileprivate let capture: Capture
        fileprivate var proposal: NativeRuntimeFileProposal?
        fileprivate var ended = false
        fileprivate init(requestID: String, context: NativeRuntimeFileAssistance, capture: Capture) {
            self.requestID = requestID; self.context = context; self.capture = capture
        }
    }
    @MainActor fileprivate final class Capture {
        let scope: Scope
        weak var editorWindow: EditorWindowStore?
        weak var editorPane: EditorPaneStore?
        weak var buffer: EditorBufferStore?
        let editorPaneID: UUID
        let paneOwnerID: UUID
        let paneGeneration: UUID
        let bufferID: UUID?
        let sourceGeneration: UUID?
        let revision: UInt64?
        let source: EditorSourceBinding?
        let baselineByteCount: Int?
        let baselineDigest: Data?
        let format: EditorTextFormat
        let text: String?
        let displayName: String
        let mode: NativeRuntimeFileMode
        let ownerIsCurrent: @MainActor () -> Bool
        let reservation: ProjectResourceBudget.Reservation

        init(scope: Scope, window: EditorWindowStore, pane: EditorPaneStore, buffer: EditorBufferStore?,
             mode: NativeRuntimeFileMode, displayName: String,
             reservation: ProjectResourceBudget.Reservation, ownerIsCurrent: @escaping @MainActor () -> Bool) {
            self.scope = scope; editorWindow = window; editorPane = pane; self.buffer = buffer
            editorPaneID = pane.paneID; paneOwnerID = pane.ownerID; paneGeneration = pane.sourceGeneration
            bufferID = buffer?.id; sourceGeneration = buffer?.sourceGeneration
            revision = buffer?.document.revision; source = buffer?.document.source
            baselineByteCount = buffer?.document.baseline.bytes.count
            baselineDigest = buffer.map { Data(SHA256.hash(data: $0.document.baseline.bytes)) }
            format = buffer?.document.baseline.format ?? .utf8
            text = buffer?.document.text; self.displayName = displayName; self.mode = mode
            self.reservation = reservation; self.ownerIsCurrent = ownerIsCurrent
        }
        func matches() -> Bool {
            guard ownerIsCurrent(), let window = editorWindow, let pane = editorPane,
                  window.windowID == scope.windowID, window.pane(paneID: editorPaneID) === pane,
                  pane.ownerID == paneOwnerID, pane.sourceGeneration == paneGeneration, !pane.isRetired else { return false }
            if mode == .create { return true }
            guard let buffer, pane.selectedBuffer === buffer, buffer.id == bufferID,
                  !buffer.session.isClosed, buffer.sourceGeneration == sourceGeneration,
                  buffer.document.revision == revision, buffer.document.source == source,
                  buffer.document.baseline.format == format,
                  buffer.document.baseline.bytes.count == baselineByteCount,
                  Data(SHA256.hash(data: buffer.document.baseline.bytes)) == baselineDigest else { return false }
            return true
        }
        var isTemporarilyUnavailable: Bool {
            editorWindow?.isEditingSuspended != false || editorPane?.isEditingSuspended != false ||
                editorPane?.pendingClose != nil || editorPane?.hasActiveCloseTransaction != false ||
                buffer?.session.isEditingSuspended == true || buffer?.session.isComposing == true
        }
    }
    private struct Review {
        let id = UUID()
        let messageID: UUID
        let lease: RunLease
        let proposal: NativeRuntimeFileProposal
    }
    let windowID: UUID
    let paneID: UUID
    @ObservationIgnored private let budget: ProjectResourceBudget
    @ObservationIgnored private var pending: Capture?
    @ObservationIgnored private var active: RunLease?
    @ObservationIgnored private var review: Review?
    private var presentationRevision = UUID()
    var contextPresentation: ContextPresentation? {
        _ = presentationRevision
        guard let capture = pending ?? active?.capture else { return nil }
        return .init(mode: capture.mode, displayName: capture.displayName, textByteCount: capture.text?.utf8.count ?? 0)
    }
    var reviewPresentation: ReviewPresentation? {
        _ = presentationRevision
        guard let review else { return nil }
        return .init(id: review.id, messageID: review.messageID, mode: review.proposal.mode,
            displayName: review.lease.capture.displayName, beforeText: review.lease.capture.text,
            proposedText: review.proposal.text, suggestedName: review.proposal.suggestedName, retention: review.lease)
    }
    private(set) var errorMessage: String?
    @ObservationIgnored private var isApplying = false
    @ObservationIgnored private var isCapturing = false
    @ObservationIgnored private var lifetime = UUID()
    private func notifyPresentation() { presentationRevision = UUID() }

    /// Read-only preparation identity. It neither begins a lease nor retains
    /// source text or an application ticket.
    struct PreparationIntent {
        fileprivate let lifetime: UUID
        fileprivate let scope: Scope
        fileprivate let captureID: ObjectIdentifier?
    }

    func capturePreparationIntent(scope: Scope) throws -> PreparationIntent {
        guard active == nil, !isApplying, !isCapturing else { throw Failure.busy }
        let intent = PreparationIntent(lifetime: lifetime, scope: scope,
                                       captureID: pending.map(ObjectIdentifier.init))
        guard matchesPreparationIntent(intent) else { throw Failure.stale }
        return intent
    }

    func matchesPreparationIntent(_ intent: PreparationIntent) -> Bool {
        guard lifetime == intent.lifetime, active == nil, !isApplying, !isCapturing,
              pending.map(ObjectIdentifier.init) == intent.captureID else { return false }
        guard let pending else { return true }
        return pending.scope == intent.scope && pending.matches() && !pending.isTemporarilyUnavailable
    }

    init(windowID: UUID, paneID: UUID, budget: ProjectResourceBudget) {
        self.windowID = windowID; self.paneID = paneID; self.budget = budget
    }

    /// The outer owner closure must compare the captured workspace/layout lifetime,
    /// not merely whether equal IDs have become visible again.
    func capture(scope: Scope, editorWindow: EditorWindowStore, editorPaneID: UUID,
                 mode: NativeRuntimeFileMode, ownerIsCurrent: @escaping @MainActor () -> Bool) throws {
        guard active == nil, !isApplying, !isCapturing else { throw Failure.busy }
        isCapturing = true
        let expectedLifetime = lifetime
        defer { isCapturing = false }
        guard scope.windowID == windowID, scope.paneID == paneID, editorWindow.windowID == windowID,
              let pane = editorWindow.pane(paneID: editorPaneID), !pane.isRetired, ownerIsCurrent() else { throw Failure.stale }
        let buffer = mode == .replace ? pane.selectedBuffer : nil
        guard mode == .create || buffer != nil else { throw Failure.unavailable }
        let name = (buffer?.displayName ?? "New File").unicodeScalars.map { scalar in
            if scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format {
                return "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            }
            return String(scalar)
        }.joined()
        guard (buffer?.document.text.utf8.count ?? 0) <= NativeRuntimeProtocolV2.maximumFileTextBytes else { throw Failure.fileTooLarge }
        guard name.utf8.count <= 1024 else { throw Failure.invalidFileName }
        let reservation: ProjectResourceBudget.Reservation
        do { reservation = try budget.reserve([.init(.retainedFileAssistanceByte, Self.reservationBytes)], windowID: windowID) }
        catch { throw Failure.capacity }
        // Reserve before materializing any context or explicit-format encoding.
        _ = try NativeRuntimeFileAssistance(contextID: UUID().uuidString.lowercased(), mode: mode,
            displayName: mode == .replace ? name : nil, text: buffer?.document.text)
        let captured = Capture(scope: scope, window: editorWindow, pane: pane, buffer: buffer, mode: mode,
            displayName: name, reservation: reservation, ownerIsCurrent: ownerIsCurrent)
        guard captured.matches(), lifetime == expectedLifetime else { throw Failure.stale }
        guard !captured.isTemporarilyUnavailable else { throw Failure.retryAfterEditing }
        lifetime = UUID()
        pending = captured; review = nil
        lastApplication = nil
        errorMessage = nil
        notifyPresentation()
    }

    func begin(scope: Scope, requestID: String) throws -> RunLease? {
        guard active == nil, !isApplying, !isCapturing else { throw Failure.busy }
        guard let captured = pending else { return nil }
        guard captured.scope == scope, captured.matches(), pending === captured, active == nil else { invalidate(); throw Failure.stale }
        guard !captured.isTemporarilyUnavailable else { throw Failure.retryAfterEditing }
        let context = try NativeRuntimeFileAssistance(contextID: UUID().uuidString.lowercased(), mode: captured.mode,
            displayName: captured.mode == .replace ? captured.displayName : nil, text: captured.text)
        let lease = RunLease(requestID: requestID, context: context, capture: captured)
        pending = nil; active = lease
        errorMessage = nil
        notifyPresentation()
        guard active === lease, !lease.ended else { throw Failure.stale }
        return lease
    }

    func stage(_ proposal: NativeRuntimeFileProposal, lease: RunLease, requestID: String) throws {
        guard active === lease, !lease.ended, lease.requestID == requestID, lease.proposal == nil,
              proposal.matches(lease.context) else { throw Failure.invalidProposal }
        // Use the retained explicit format, including its format BOM.
        _ = try EditorTextCodec.encode(proposal.text, format: lease.capture.format)
        lease.proposal = proposal
    }

    /// Called only after the exact assistant completion is durable (or committed
    /// to the ephemeral transcript), and the pane still owns a non-cancelling run.
    @discardableResult
    func publish(lease: RunLease, scope: Scope, messageID: UUID) -> Bool {
        guard active === lease, !lease.ended, lease.capture.scope == scope,
              let proposal = lease.proposal else { return false }
        guard lease.capture.matches(), active === lease, !lease.ended else {
            invalidate(); errorMessage = Failure.stale.errorDescription; return false
        }
        lease.ended = true; active = nil
        let accepted = Review(messageID: messageID, lease: lease, proposal: proposal)
        review = accepted
        notifyPresentation()
        return review?.id == accepted.id
    }

    /// A run task retains its lease until it drains even after invalidation.
    func finish(lease: RunLease?, restoreContext: Bool) {
        guard let lease, active === lease else { return }
        lease.ended = true; lease.proposal = nil; active = nil
        let expectedLifetime = lifetime
        if restoreContext, lease.capture.matches(), lifetime == expectedLifetime {
            pending = lease.capture
        }
        notifyPresentation()
    }

    func invalidate() {
        lifetime = UUID()
        active?.ended = true; active?.proposal = nil
        active = nil; pending = nil; review = nil
        lastApplication = nil
        notifyPresentation()
    }

    func consumeReview(id: UUID, scope: Scope, perform: (Application) throws -> Void) throws {
        guard !isApplying, let accepted = review, accepted.id == id,
              accepted.lease.capture.scope == scope else { throw Failure.stale }
        let capture = accepted.lease.capture
        guard capture.matches(), review?.id == accepted.id, !isApplying else { invalidate(); throw Failure.stale }
        guard !capture.isTemporarilyUnavailable else { throw Failure.retryAfterEditing }
        guard let window = capture.editorWindow, let pane = capture.editorPane else { invalidate(); throw Failure.stale }
        if capture.mode == .create, pane.buffers.count >= EditorPaneStore.maximumBufferCount { throw EditorPaneError.bufferLimit }
        let isNoOp = capture.buffer?.document.text.utf8.elementsEqual(accepted.proposal.text.utf8) == true
        // Claim before entering observable callbacks. An apply error is consumed,
        // since an arbitrary callback may already have made an editor change.
        isApplying = true; review = nil
        let expectedLifetime = lifetime
        defer { isApplying = false }
        notifyPresentation()
        guard capture.matches(), lifetime == expectedLifetime else { throw Failure.stale }
        guard !capture.isTemporarilyUnavailable else { throw Failure.retryAfterEditing }
        try perform(.init(editorWindow: window, editorPane: pane, buffer: capture.buffer,
            text: accepted.proposal.text, format: capture.format, suggestedName: accepted.proposal.suggestedName))
        guard lifetime == expectedLifetime else { return }
        lastApplication = .init(messageID: accepted.messageID,
            text: capture.mode == .create ? "Draft opened in Editor. Choose Create File to save it."
                : isNoOp ? "The editor already has this text. No changes were needed."
                : "Applied to Editor. Use Save to write the changes.")
    }
}

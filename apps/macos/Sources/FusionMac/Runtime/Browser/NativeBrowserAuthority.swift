import Foundation
import Observation

/// Independent of project grants. A browser tab can navigate while its refs and in-flight reads stay bound to one document.
@MainActor @Observable
final class NativeBrowserAuthority {
    struct Grant: Equatable, Sendable {
        let id: UUID
        let sessionID: UUID
        let origin: String
        let tabScoped: Bool

        func allows(_ url: URL) -> Bool {
            guard let destination = NativeBrowserAuthority.origin(of: url) else { return false }
            return tabScoped || destination == origin
        }
    }
    struct Run: Equatable, Sendable {
        let id: UUID
        let grant: Grant
        let transferApprovalOwner: TransferApprovalOwner?

        init(id: UUID, grant: Grant, transferApprovalOwner: TransferApprovalOwner? = nil) {
            self.id = id
            self.grant = grant
            self.transferApprovalOwner = transferApprovalOwner
        }
    }
    struct TransferApprovalOwner: Equatable, Sendable {
        let paneID: UUID
        let mode: NativeAgentApprovalMode
    }
    enum Kind: Equatable, Sendable { case snapshot, click, upload, fill, selectOption, navigate, reload, scroll, wait }
    struct Operation: Equatable, Sendable {
        let id: UUID
        let run: Run
        let documentID: UUID
        let url: URL
        let kind: Kind
        fileprivate let effectEpoch: UUID
    }
    enum Failure: Error, Equatable {
        case unavailable, busy, accessRequired, staleRun, staleDocument, userHasControl
    }

    let sessionID = UUID()
    private(set) var grant: Grant?
    private(set) var run: Run?
    private(set) var documentID: UUID?
    private(set) var documentURL: URL?
    private(set) var pending: Operation?
    private(set) var hasStartedUsingBrowser = false
    private(set) var isClosed = false
    private(set) var isUserInControl = false
    @ObservationIgnored private var effectEpoch = UUID()
    @ObservationIgnored private var publicationFence: NativeBrowserPublicationFence?

    func requireAgentControl() throws {
        guard !isUserInControl else { throw Failure.userHasControl }
    }

    func takeOver() {
        guard !isClosed, grant != nil, !isUserInControl else { return }
        isUserInControl = true
        invalidateEffects()
        rotateDocument()
    }

    func handBack() {
        guard !isClosed, grant != nil, isUserInControl else { return }
        rotateDocument()
        isUserInControl = false
        invalidateEffects()
    }

    /// Keep the turn alive for refusal receipts, but permanently retire its old effects.
    func invalidateEffects() {
        effectEpoch = UUID()
        publicationFence?.setEffectEpoch(effectEpoch, enabled: !isUserInControl)
    }

    private func rotateDocument() {
        guard documentID != nil else { return }
        documentID = UUID()
        publicationFence?.setDocument(documentID)
    }

    nonisolated static func origin(of url: URL) -> String? {
        guard case .success = LocalPreviewURLPolicy.validate(url),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased() else { return nil }
        let port = url.port
        let suffix = port == nil || (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
            ? "" : ":\(port!)"
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(scheme)://\(formattedHost)\(suffix)"
    }

    /// Call before admitting a navigation, not after a delayed KVO update.
    func navigationStarted(to url: URL?) {
        guard !isClosed else { return }
        documentID = nil
        documentURL = nil
        publicationFence?.setDocument(nil)
        if let grant, let url, !grant.allows(url) { revoke() }
        else if let grant, url == nil, !grant.tabScoped { revoke() }
    }

    /// Only the retained session's current navigation may settle a document.
    func documentSettled(at url: URL) {
        guard !isClosed, Self.origin(of: url) != nil else { return }
        if let grant, !grant.allows(url) { revoke() }
        documentID = UUID()
        documentURL = url
        publicationFence?.setDocument(documentID)
    }

    @discardableResult func allowCurrentSite(tabScoped: Bool = false) throws -> Grant {
        try requireAgentControl()
        guard !isClosed, documentID != nil, let url = documentURL,
              let origin = Self.origin(of: url) else { throw Failure.unavailable }
        guard pending == nil else { throw Failure.busy }
        let value = Grant(id: UUID(), sessionID: sessionID, origin: origin, tabScoped: tabScoped)
        publicationFence?.revoke()
        publicationFence = nil
        grant = value
        run = nil
        return value
    }

    func beginRun(transferApprovalOwner: TransferApprovalOwner? = nil,
                  prerequisite: NativeBrowserPublicationPermit? = nil) throws -> Run {
        try requireAgentControl()
        guard !isClosed else { throw Failure.unavailable }
        guard pending == nil else { throw Failure.busy }
        if let run, publicationFence?.authorize(runID: run.id, documentID: nil) == true {
            throw Failure.busy
        }
        guard let grant else { throw Failure.accessRequired }
        guard documentID != nil else { throw Failure.staleDocument }
        let value = Run(id: UUID(), grant: grant, transferApprovalOwner: transferApprovalOwner)
        publicationFence?.revoke()
        publicationFence = NativeBrowserPublicationFence(runID: value.id, documentID: documentID,
            effectEpoch: effectEpoch, prerequisite: prerequisite)
        run = value
        hasStartedUsingBrowser = false
        return value
    }

    func begin(_ kind: Kind, for requestedRun: Run, document expectedDocument: UUID? = nil,
               actualURL: URL?, isLoading: Bool) throws -> Operation {
        try requireAgentControl()
        guard !isClosed else { throw Failure.unavailable }
        guard grant == requestedRun.grant, run == requestedRun,
              publicationFence?.authorize(runID: requestedRun.id, documentID: nil) == true else { throw Failure.staleRun }
        guard pending == nil else { throw Failure.busy }
        guard !isLoading, let documentID, let documentURL,
              actualURL == documentURL, requestedRun.grant.allows(documentURL),
              expectedDocument == nil || expectedDocument == documentID else { throw Failure.staleDocument }
        let operation = Operation(id: UUID(), run: requestedRun, documentID: documentID, url: documentURL,
                                  kind: kind, effectEpoch: effectEpoch)
        pending = operation
        hasStartedUsingBrowser = true
        return operation
    }

    /// Must be checked before publication, then finish the exact ticket. A click
    /// acknowledges invocation, never a completed navigation or side effect.
    func mayPublish(_ operation: Operation, actualURL: URL?, isLoading: Bool) -> Bool {
        guard !isClosed, !isUserInControl, operation.effectEpoch == effectEpoch,
              pending == operation, run == operation.run,
              grant == operation.run.grant,
              publicationFence?.authorize(runID: operation.run.id, documentID: nil, effectEpoch: effectEpoch) == true,
              let actualURL, operation.run.grant.allows(actualURL) else { return false }
        switch operation.kind {
        case .click, .fill, .selectOption, .navigate, .reload, .scroll: return true
        case .snapshot, .wait, .upload:
            return !isLoading && documentID == operation.documentID && documentURL == operation.url && actualURL == operation.url
        }
    }

    func finish(_ operation: Operation) {
        guard pending == operation else { return }
        pending = nil
    }

    /// The wire must authorize this permit immediately before synchronous output
    /// admission. Returning from the MainActor alone is not publication proof.
    func publicationPermit(for operation: Operation) throws -> NativeBrowserPublicationPermit {
        try requireAgentControl()
        guard operation.effectEpoch == effectEpoch, pending == operation,
              run == operation.run, grant == operation.run.grant,
              let publicationFence else { throw Failure.staleRun }
        return NativeBrowserPublicationPermit(fence: publicationFence, runID: operation.run.id,
            documentID: [.snapshot, .wait, .upload].contains(operation.kind) ? operation.documentID : nil,
            effectEpoch: effectEpoch)
    }

    func runPublicationPermit(for requestedRun: Run) throws -> NativeBrowserPublicationPermit {
        try requireAgentControl()
        guard run == requestedRun, grant == requestedRun.grant, let publicationFence else { throw Failure.staleRun }
        return NativeBrowserPublicationPermit(fence: publicationFence, runID: requestedRun.id, documentID: nil,
                                               effectEpoch: effectEpoch)
    }

    func runLifetimePermit(for requestedRun: Run) throws -> NativeBrowserPublicationPermit {
        guard run == requestedRun, grant == requestedRun.grant, let publicationFence else { throw Failure.staleRun }
        return NativeBrowserPublicationPermit(fence: publicationFence, runID: requestedRun.id, documentID: nil,
                                               effectEpoch: nil)
    }

    func cancel(_ requestedRun: Run) {
        guard run == requestedRun else { return }
        publicationFence?.revoke()
        run = nil
        hasStartedUsingBrowser = false
    }

    /// Pending remains occupied until callback unwind. Revocation is not proof
    /// that JavaScript which was already dispatched has stopped executing.
    func revoke() {
        publicationFence?.revoke()
        grant = nil
        run = nil
        hasStartedUsingBrowser = false
        isUserInControl = false
    }

    func close() {
        revoke()
        isClosed = true
        documentID = nil
        documentURL = nil
    }
}

/// Native-only, thread-safe result fence. Independent of workspace authority.
/// Authorize after serializing the result and immediately before wire admission;
/// never hold this lock through pipe I/O or renderer work.
final class NativeBrowserPublicationFence: @unchecked Sendable {
    private let lock = NSLock()
    private let runID: UUID
    private let prerequisite: NativeBrowserPublicationPermit?
    private var documentID: UUID?
    private var effectEpoch: UUID
    private var effectsEnabled = true
    private var active = true

    init(runID: UUID, documentID: UUID?, effectEpoch: UUID, prerequisite: NativeBrowserPublicationPermit? = nil) {
        self.runID = runID
        self.prerequisite = prerequisite
        self.documentID = documentID
        self.effectEpoch = effectEpoch
    }
    func setDocument(_ value: UUID?) { lock.withLock { documentID = value } }
    func setEffectEpoch(_ value: UUID, enabled: Bool) {
        lock.withLock {
            effectEpoch = value
            effectsEnabled = enabled
        }
    }
    func revoke() { lock.withLock { active = false } }
    func authorize(runID: UUID, documentID: UUID?, effectEpoch: UUID? = nil) -> Bool {
        guard prerequisite?.authorize() != false else { return false }
        return lock.withLock {
            active && self.runID == runID &&
                (documentID == nil || self.documentID == documentID) &&
                (effectEpoch == nil || (effectsEnabled && self.effectEpoch == effectEpoch))
        }
    }
}

struct NativeBrowserPublicationPermit: Sendable {
    fileprivate let fence: NativeBrowserPublicationFence
    fileprivate let runID: UUID
    fileprivate let documentID: UUID?
    fileprivate let effectEpoch: UUID?
    static func opening() -> Self {
        let run = UUID()
        return .init(fence: .init(runID: run, documentID: nil, effectEpoch: UUID()),
                     runID: run, documentID: nil, effectEpoch: nil)
    }

    func authorize() -> Bool { fence.authorize(runID: runID, documentID: documentID, effectEpoch: effectEpoch) }
    func revoke() { fence.revoke() }
}

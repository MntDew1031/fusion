import AppKit
import Observation
import FusionCore
import FusionTerminalRenderer

/// One retained renderer consumes native sessions serially from sequence zero. The
/// workspace registry owns process lifetime; visibility and SwiftUI rebuilding
/// never launch, stop or replace a session. No model-facing API is exposed.
@MainActor @Observable
final class NativeTerminalRendererBinding {
    private(set) var session: NativeTerminalSession
    var identity: TerminalSessionIdentity { session.identity }
    var sshHostID: UUID? { session.sshHostID }
    var isRemote: Bool { sshHostID != nil }
    var canReconnect: Bool {
        isRemote && state == .exited && drained && !isDisposed && !hasMarkedText && nextRenderedSequence < UInt64.max
    }
    private var drained = false
    @ObservationIgnored private var rendererSequenceBase: UInt64 = 0
    @ObservationIgnored private var nextRenderedSequence: UInt64 = 0
    @ObservationIgnored private(set) var renderer: RetainedTerminalRenderer!
    private(set) var state: NativeTerminalSession.State = .starting
    private(set) var homeDisposition: NativeTerminalHome.Disposition = .inUse
    private(set) var issue: String?
    private(set) var terminalOutcome: String?
    private(set) var remoteStatus: NativeSSHPTYLink.Presentation?
    private(set) var remoteCanReconnect = false
    private var sawRemoteGap = false
    private(set) var isDisposed = false
    private(set) var pendingInputBytes = 0
    private(set) var renderedBytes: UInt64 = 0
    @ObservationIgnored private var pendingInput = Data()
    @ObservationIgnored private var pendingSize: (Int, Int)?
    @ObservationIgnored private var workspaceAllowsInput = true
    @ObservationIgnored private var outputFailed = false
    @ObservationIgnored private var pump: Task<Void, Never>?
    @ObservationIgnored private var wake: (any NSObjectProtocol)?
    @ObservationIgnored private weak var mountedHost: NSView?
    @ObservationIgnored private var attachmentID: UUID?
    @ObservationIgnored private var hostHighWater: UInt64?

    func claimHost(_ host: NSView, attachmentID: UUID, creationOrder: UInt64) -> Bool {
        guard !isDisposed else { return false }
        if self.attachmentID == attachmentID { return mountedHost === host }
        guard hostHighWater == nil || creationOrder > hostHighWater! else { return false }
        if hasMarkedText { return false }
        mountedHost = host; self.attachmentID = attachmentID; hostHighWater = creationOrder
        return true
    }
    func ownsHost(attachmentID: UUID) -> Bool {
        !isDisposed && self.attachmentID == attachmentID && mountedHost != nil
    }
    @discardableResult func releaseHost(attachmentID: UUID) -> Bool {
        guard self.attachmentID == attachmentID else { return false }
        mountedHost = nil; self.attachmentID = nil
        // Preserve high-water: a stale dismantled view cannot reclaim ownership.
        return true
    }
    private static let inputCapacity = 256 * 1024

    init(session: NativeTerminalSession) {
        self.session = session
        renderer = RetainedTerminalRenderer(
            identity: .init(session: identity.session, generation: identity.generation),
            input: { [weak self] source, bytes in self?.enqueue(bytes, from: source) },
            size: { [weak self] source, columns, rows in
                guard let self, self.matches(source), !self.isDisposed,
                      (1...1000).contains(columns), (1...1000).contains(rows) else { return }
                self.pendingSize = (columns, rows) // Coalesce resize; no task per event.
            }, pasteRejected: { [weak self] message in self?.issue = message })
        pendingSize = (renderer.columns, renderer.rows)
        if isRemote {
            wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                object: nil, queue: nil) { [weak session] _ in Task { await session?.reconnect(immediate: true) } }
        }
        // One bounded consumer, including while hidden. No strong owner across
        // the timer wait and no per-input/per-output Task closures holding bytes.
        pump = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard await self?.tick() == true else { return }
                do { try await Task.sleep(nanoseconds: 16_000_000) }
                catch { return }
            }
        }
    }

    deinit {
        pump?.cancel()
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
    }

    var hostView: NSView { renderer.hostView }
    var hasMarkedText: Bool { renderer.hasMarkedText }
    @discardableResult func setVisible(_ visible: Bool) -> Bool { renderer.setVisible(visible) }
    @discardableResult func setInputEnabled(_ enabled: Bool) -> Bool {
        guard renderer.setInputEnabled(enabled && (remoteStatus == nil || remoteStatus == .attached)) else { return false }
        workspaceAllowsInput = enabled
        return true
    }
    func layout(width: Double, height: Double) { renderer.layout(width: width, height: height) }
    func dismissIssue() { issue = nil }

    var canShowFind: Bool {
        guard !isDisposed, !hasMarkedText, let host = mountedHost, let window = host.window,
              hostView.superview === host, hostView.window === window,
              !host.isHiddenOrHasHiddenAncestor, !hostView.isHiddenOrHasHiddenAncestor,
              renderer.isVisible else { return false }
        if let input = window.firstResponder as? any NSTextInputClient, input.hasMarkedText() { return false }
        return true
    }
    @discardableResult func showFind() -> Bool {
        guard canShowFind else { return false }
        let item = NSMenuItem(title: "Find", action: nil, keyEquivalent: "")
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        hostView.performTextFinderAction(item)
        return true
    }

    /// Only final settled removal may dispose the view. Quarantined/incomplete
    /// owners retain their output and renderer; disposal is never a Stop action.
    @discardableResult func disposeIfExited() async -> Bool {
        guard !isDisposed else { return true }
        guard await session.snapshot().state == .exited, renderer.dispose() else { return false }
        isDisposed = true; pump?.cancel(); pump = nil
        pendingInput.removeAll(keepingCapacity: false); pendingInputBytes = 0
        return true
    }

    func reconnect(to owner: NativeTerminalSession, inputEnabled: Bool) {
        guard canReconnect, owner.sshHostID == sshHostID, owner.identity != identity else { return }
        session = owner
        state = .starting
        drained = false
        issue = nil
        terminalOutcome = nil
        homeDisposition = .inUse
        // Cancel an incomplete escape, return to normal scrollback, and soft-reset modes between transports.
        let switchedFromAlternate = renderer.isAlternateBuffer
        let normalBuffer = switchedFromAlternate ? "\u{1b}[?1047l" : ""
        let appendAfterScreen = switchedFromAlternate ? "\u{1b}[\(renderer.rows);1H" : ""
        let boundary = Data(("\u{18}" + normalBuffer + "\u{1b}[!p" + appendAfterScreen + "\r\n").utf8)
        do {
            try renderer.feed(boundary, identity: renderer.identity, sequence: nextRenderedSequence)
            nextRenderedSequence += 1
        } catch {
            outputFailed = true
            issue = "Terminal output paused because its stream could not be verified."
        }
        rendererSequenceBase = nextRenderedSequence
        pendingSize = (renderer.columns, renderer.rows)
        _ = setInputEnabled(inputEnabled)
    }

    private func matches(_ source: RetainedTerminalRenderer.Identity) -> Bool {
        source == renderer.identity
    }

    private func enqueue(_ bytes: Data, from source: RetainedTerminalRenderer.Identity) {
        guard !isDisposed, matches(source), !bytes.isEmpty else { return }
        guard state == .starting || state == .running else { return }
        guard bytes.count <= 65_536, bytes.count <= Self.inputCapacity - pendingInput.count else {
            issue = "Terminal input is full or this paste is too large. The new input was not sent."
            return
        }
        pendingInput.append(bytes); pendingInputBytes = pendingInput.count
    }

    private func tick() async -> Bool {
        guard !isDisposed else { return false }
        let owner = session
        let identity = owner.identity
        let snapshot = await owner.snapshot()
        guard !isDisposed else { return false }
        guard session === owner else { return true }
        remoteCanReconnect = snapshot.remoteCanReconnect
        if remoteStatus != snapshot.remoteStatus {
            if snapshot.remoteStatus != nil && snapshot.remoteStatus != .attached {
                pendingInput.removeAll(keepingCapacity: false); pendingInputBytes = 0
            }
            remoteStatus = snapshot.remoteStatus
            _ = renderer.setInputEnabled(workspaceAllowsInput && !snapshot.inputFrozen &&
                (remoteStatus == nil || remoteStatus == .attached))
        }
        if snapshot.remoteGap && !sawRemoteGap {
            issue = "Some earlier terminal output is no longer available on the host."
            sawRemoteGap = true
        }
        state = snapshot.state
        homeDisposition = snapshot.homeDisposition
        let outcome = NativeTerminalExitPresentation.outcome(state: snapshot.state, rawWaitStatus: snapshot.exitStatus)
        if isRemote, snapshot.state == .exited {
            if let failure = snapshot.failure {
                terminalOutcome = "Disconnected. \(failure)"
            } else if snapshot.stoppedByUser {
                terminalOutcome = "Stopped"
            } else if outcome == "exit 255" {
                terminalOutcome = "Disconnected. SSH reported a connection failure. See the terminal output for details."
            } else {
                terminalOutcome = "Disconnected. Remote terminal ended\(outcome.map { " (\($0))" } ?? "")."
            }
        } else {
            terminalOutcome = outcome
        }
        if snapshot.state == .exited, snapshot.pendingOutputBytes == 0, !outputFailed { drained = true }
        if snapshot.inputFrozen {
            pendingInput.removeAll(keepingCapacity: false); pendingInputBytes = 0
            _ = renderer.setInputEnabled(false)
        }
        if let size = pendingSize, state == .running {
            pendingSize = nil
            do { try await owner.resize(columns: UInt32(size.0), rows: UInt32(size.1), identity: identity) }
            catch { issue = "Terminal size could not be updated." }
        }
        if state == .running, !snapshot.inputFrozen, snapshot.inputHoldAttemptID == nil,
           remoteStatus == nil || remoteStatus == .attached {
            // Keep bytes here until the actual actor queue admits them. A hold
            // acquired between snapshot and write refuses without consuming.
            for _ in 0..<4 where !pendingInput.isEmpty && !isDisposed {
                let bytes = Data(pendingInput.prefix(remoteStatus == nil ? 65_536 : 16_384))
                do {
                    try await owner.write(bytes, identity: identity)
                    guard !isDisposed else { return false }
                    pendingInput.removeFirst(bytes.count); pendingInputBytes = pendingInput.count
                } catch NativeTerminalSession.Failure.inputHeld { break }
                  catch TerminalByteFlow.Rejection.inputCapacity { break }
                  catch NativeTerminalSession.Failure.inputClosed { break }
                  catch TerminalByteFlow.Rejection.inputFrozen { break }
                  catch { issue = "Terminal input could not be delivered."; break }
            }
        }
        if !outputFailed {
            // Feed serially, then acknowledge that exact batch. At most four
            // 64KiB batches and 2ms of rendering per tick; remainder stays native.
            let deadline = ProcessInfo.processInfo.systemUptime + 0.002
            for _ in 0..<4 {
                do {
                    guard let batch = try await owner.peekOutput(identity: identity) else { break }
                    guard !isDisposed else { return false }
                    guard session === owner else { return true }
                    let (sequence, overflow) = rendererSequenceBase.addingReportingOverflow(batch.sequence)
                    guard !overflow else { throw RetainedTerminalRenderer.AdmissionError.sequence }
                    try renderer.feed(batch.bytes, identity: renderer.identity, sequence: sequence)
                    nextRenderedSequence = sequence + 1
                    try await owner.acknowledgeOutput(identity: identity, sequence: batch.sequence)
                    renderedBytes += UInt64(batch.bytes.count)
                } catch {
                    // Do not feed again after an uncertain ack or discard a
                    // rejected batch. Surface failure and retain process owner.
                    outputFailed = true; issue = "Terminal output paused because its stream could not be verified."
                    break
                }
                if ProcessInfo.processInfo.systemUptime >= deadline { break }
            }
        }
        return !isDisposed
    }
}

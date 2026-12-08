import AppKit
import Observation

@MainActor @Observable
final class FixtureController {
    private static let isolationWarning = "INVALID ISOLATION: unexpected picker callback. Stop testing, close access, quit, and restart with a fresh synthetic fixture; no later probe can pass in this session."
    let input: FixtureInput?
    private let session: any FixtureSessionServing
    private(set) var snapshot = FixtureSnapshot()
    private(set) var busy = false
    private(set) var picking = false
    private(set) var closing = false
    private(set) var closed = false
    private(set) var invalidIsolation = false
    private var panel: NSOpenPanel?
    private var panelValidator: FixturePickerValidator?
    private var pendingAction: Task<FixtureSnapshot, Never>?
    private var closeTask: Task<Bool, Never>?
    var canAct: Bool { !busy && !picking && !closing && !closed && !invalidIsolation }

    init(input: FixtureInput?, session: (any FixtureSessionServing)? = nil) {
        self.input = input; self.session = session ?? FixtureSession(input: input)
    }

    func pick(in window: NSWindow?) {
        guard canAct, let input, let window else { return }
        let panel = NSOpenPanel()
        panel.title = "Synthetic test folders only"
        panel.message = "Select only the minted ‘selected’ folder. Never select its parent, ‘unselected’, or a real project."
        panel.prompt = "Select synthetic folder"
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false; panel.resolvesAliases = false
        panel.canCreateDirectories = false; panel.directoryURL = input.selectedURL
        let validator = FixturePickerValidator(input: input)
        panel.delegate = validator; panelValidator = validator
        picking = true; self.panel = panel
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.picking = false; self.panel = nil; self.panelValidator = nil
            guard !self.closing, !self.closed else { return }
            guard response == .OK, let url = panel.url else {
                self.snapshot.events.append("Picker cancelled: no new scope or record; previous useful selection retained.")
                return
            }
            guard self.acceptPickerCallback(url) else { return }
            Task { await self.perform(.select(url)) }
        }
    }

    /// Defense in depth after the panel's pre-close validator. An unexpected
    /// accepted URL might already have contaminated OS grants, so no later
    /// experiment in this process may be presented as valid isolation evidence.
    func acceptPickerCallback(_ url: URL) -> Bool {
        guard !closing, !closed, !invalidIsolation else { return false }
        do {
            guard let input else { throw FixtureFailure.invalidSetup }
            try input.validateSelection(url); return true
        } catch {
            invalidIsolation = true
            snapshot.events.append(Self.isolationWarning)
            return false
        }
    }

    func perform(_ action: FixtureAction) async {
        let isAccessClose: Bool
        if case .close = action { isAccessClose = true } else { isAccessClose = false }
        guard !busy, !picking, !closing, !closed, !invalidIsolation || isAccessClose else { return }
        busy = true
        let operation = Task { await session.perform(action) }
        pendingAction = operation
        let result = await operation.value
        pendingAction = nil
        // A late action result must not overwrite the close barrier's snapshot.
        if !closing && !closed { publish(result) }
        busy = false
    }

    /// Synchronous MainActor claim, before any task is scheduled or awaited.
    /// The captured operation must settle before the unconditional session close
    /// barrier, even if its worker dispatch has not started yet.
    func beginClosing() -> Task<Bool, Never> {
        if let closeTask { return closeTask }
        closing = true
        panel?.cancel(nil)
        let operation = pendingAction
        let task = Task { @MainActor in
            if let operation { _ = await operation.value }
            publish(await session.perform(.close))
            busy = false; picking = false
            closed = snapshot.counters.active == 0
            if !closed {
                snapshot.events.append("Close barrier did not balance scope counters. Keep this failed evidence; termination was not approved.")
                // Keep actions and their late snapshots quarantined. Only a
                // fresh explicit close request may retry this failed barrier.
                closeTask = nil
            }
            return closed
        }
        closeTask = task
        return task
    }

    private func publish(_ result: FixtureSnapshot) {
        snapshot = result
        if invalidIsolation { snapshot.events.append(Self.isolationWarning) }
    }
}

/// NSOpenPanel asks this validator at Open time, before it closes. Do not use
/// shouldEnableURL: navigation through parent directories must remain possible.
@MainActor
final class FixturePickerValidator: NSObject, NSOpenSavePanelDelegate {
    private let input: FixtureInput
    init(input: FixtureInput) { self.input = input }
    func panel(_ sender: Any, validate url: URL) throws {
        do { try input.validateSelection(url) }
        catch {
            throw NSError(domain: "FusionProjectAccessFixture.Picker", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Select only the exact minted selected folder. Its parent, unselected sibling, and other folders are not permitted."])
        }
    }
}

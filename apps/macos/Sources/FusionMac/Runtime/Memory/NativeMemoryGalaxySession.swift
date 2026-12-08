import Foundation
import FusionCore

/// MainActor admission/identity; filesystem and service work live in one retained worker.
@MainActor
final class NativeMemoryGalaxySession: NativeMemoryGalaxyLoading {
    let profileID: LocalProfileID
    let windowID: UUID
    private let reader: NativeMemoryGalaxySnapshotReader
    private let runtime: any NativeMemoryGalaxyBuilding
    private let budget: ProjectResourceBudget
    private let rootOpener: any ProjectSelectedRootOpening
    private(set) var isRetired = false
    private var selection: NativeMemoryGalaxySelection?
    private var selectionEpoch = UUID()
    private var publicationEpoch = UUID()
    private var opening = 0
    private var activeTask: Task<MemoryGalaxyResultV2, Error>?
    private var operation: NativeMemoryGalaxyOperation?
    private var quitID: UUID?
    var progressHandler: (@MainActor (UInt64, NativeMemoryGalaxyProgress) -> Void)?

    init(profileID: LocalProfileID, windowID: UUID,
         reader: NativeMemoryGalaxySnapshotReader = .init(),
         runtime: any NativeMemoryGalaxyBuilding = NativeMemoryGalaxyRuntime(),
         budget: ProjectResourceBudget = ProjectResourceBudget(),
         rootOpener: any ProjectSelectedRootOpening = ProjectSelectedRootOpener()) {
        self.profileID = profileID; self.windowID = windowID; self.reader = reader
        self.runtime = runtime; self.budget = budget; self.rootOpener = rootOpener
    }

    var isBusy: Bool { opening != 0 || activeTask != nil || operation.map { !$0.physicallySettled } == true }
    var quitRefusalReason: String? { isBusy ? "Memory Galaxy is waiting for its local reader or runtime to settle." : nil }

    func select(_ url: URL, vaultTypes: Bool = false) async throws {
        guard !isRetired, quitID == nil else { throw NativeMemoryGalaxyError.unavailable }
        await clearSelection()
        guard !isRetired, !isBusy, quitID == nil else { throw NativeMemoryGalaxyError.unavailable }
        let epoch = UUID(); selectionEpoch = epoch; opening += 1
        defer { opening -= 1 }
        let profileID = profileID, windowID = windowID, budget = budget, rootOpener = rootOpener
        let selected = try await Task.detached(priority: .utility) {
            try NativeMemoryGalaxySelection.open(url, profileID: profileID, windowID: windowID, budget: budget, opener: rootOpener, vaultTypes: vaultTypes)
        }.value
        guard !isRetired, quitID == nil, selectionEpoch == epoch, !Task.isCancelled else {
            selected.revoke(); throw NativeMemoryGalaxyError.cancelled
        }
        selection = selected
    }

    func load(selectionGeneration: UInt64) async throws -> MemoryGalaxyResultV2 {
        guard !isRetired, quitID == nil, !isBusy else { throw NativeMemoryGalaxyError.unavailable }
        guard let selection, selection.profileID == profileID, selection.windowID == windowID else { throw NativeMemoryGalaxyError.notSelected }
        let epoch = UUID(), selectedEpoch = selectionEpoch
        publicationEpoch = epoch
        let operation = NativeMemoryGalaxyOperation(); self.operation = operation
        let reader = reader, runtime = runtime
        let progress: @Sendable (NativeMemoryGalaxyProgress) -> Void = { [weak self] value in
            Task { @MainActor [weak self] in
                guard let self, !self.isRetired, self.quitID == nil,
                      self.publicationEpoch == epoch, self.selectionEpoch == selectedEpoch,
                      self.selection === selection else { return }
                self.progressHandler?(selectionGeneration, value)
            }
        }
        let task = Task.detached(priority: .utility) {
            let capture = try reader.capture(selection, operation: operation, progress: progress)
            progress(.init(stage: .building, completed: capture.input.inventory.count, total: capture.input.inventory.count))
            let bytes = try await runtime.build(capture.input, operation: operation)
            let result = try MemoryGalaxyResultV2.decode(bytes)
            try Self.validateResult(result, against: capture.input)
            try reader.validate(capture, selection: selection, operation: operation)
            return result
        }
        activeTask = task
        defer { activeTask = nil }
        do {
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { operation.cancel(); task.cancel() }
            guard !isRetired, quitID == nil, publicationEpoch == epoch, selectionEpoch == selectedEpoch,
                  self.selection === selection, !Task.isCancelled else { throw NativeMemoryGalaxyError.cancelled }
            // The caller's generation is captured by this invocation; the independent
            // publication epoch rejects every superseded load, even repeated UI numbers.
            _ = selectionGeneration
            return result
        } catch {
            operation.cancel()
            if let typed = error as? NativeMemoryGalaxyError { throw typed }
            if error is CancellationError { throw NativeMemoryGalaxyError.cancelled }
            throw NativeMemoryGalaxyError.unavailable
        }
    }

    func validateSelection() async throws {
        guard !isRetired, quitID == nil, let selection else { throw NativeMemoryGalaxyError.notSelected }
        let epoch = selectionEpoch
        opening += 1
        defer { opening -= 1 }
        try await Task.detached(priority: .utility) { try selection.validate() }.value
        guard !isRetired, quitID == nil, selectionEpoch == epoch, self.selection === selection else {
            throw NativeMemoryGalaxyError.cancelled
        }
    }

    func noteURL(relativePath: String) async throws -> URL {
        guard !isRetired, quitID == nil, let selection else { throw NativeMemoryGalaxyError.notSelected }
        let epoch = selectionEpoch
        opening += 1
        defer { opening -= 1 }
        let url = try await Task.detached(priority: .utility) { try selection.validatedNoteURL(relativePath: relativePath) }.value
        guard !isRetired, quitID == nil, selectionEpoch == epoch, self.selection === selection else {
            throw NativeMemoryGalaxyError.cancelled
        }
        return url
    }

    /// Called synchronously when this exact view/window loses its authority.
    /// Actual readers retain their lease until return; new work is closed now.
    func retire() {
        guard !isRetired else { return }
        isRetired = true
        selectionEpoch = UUID(); publicationEpoch = UUID()
        selection?.revoke(); selection = nil
        operation?.cancel(); activeTask?.cancel()
    }

    func cancel() async {
        publicationEpoch = UUID(); operation?.cancel(); activeTask?.cancel()
        _ = await cleanup()
    }

    func invalidateSelection() {
        selectionEpoch = UUID(); publicationEpoch = UUID()
        selection?.revoke(); selection = nil
        operation?.cancel(); activeTask?.cancel()
    }

    func clearSelection() async {
        invalidateSelection()
        await cancel()
    }

    /// False is retained ownership, never an admission waiver or a success timeout.
    func cleanup() async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while isBusy && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
        }
        if !isBusy { operation = nil; return true }
        return false
    }

    func makeQuitPreparation(onWillDrain: @escaping @MainActor () -> Void = {}) -> NativeQuitPreparation? {
        // Retired owners retained by the existing Quit registry must be able to
        // prove later settlement. This never reopens select/load admission.
        guard quitID == nil, !isBusy else { return nil }
        let token = UUID(), capturedSelection = selectionEpoch
        let attempt = QuitAttempt()
        return NativeQuitPreparation(hasUnsavedChanges: false,
            isCurrent: { [weak self] in
                guard let self, !attempt.cancelled else { return false }
                return attempt.frozen ? self.quitID == token : self.quitID == nil && self.selectionEpoch == capturedSelection && !self.isBusy
            }, freeze: { [weak self] in
                guard let self, !attempt.cancelled, !attempt.frozen, self.quitID == nil,
                      !self.isBusy, self.selectionEpoch == capturedSelection else { return false }
                attempt.frozen = true; self.quitID = token; return true
            }, cancel: { [weak self] in
                attempt.cancelled = true
                if self?.quitID == token { self?.quitID = nil }
            }, drain: { [weak self] in
                guard let self, attempt.frozen, !attempt.cancelled, self.quitID == token else { return false }
                onWillDrain()
                await self.clearSelection()
                let settled = await self.cleanup()
                return settled && self.quitID == token && !attempt.cancelled
            })
    }

    nonisolated private static func validateResult(_ result: MemoryGalaxyResultV2, against input: MemoryGalaxySnapshotV2) throws {
        guard result.snapshotId == input.snapshotId, result.generatedAt == input.generatedAt,
              result.noteCount == input.inventory.count, result.folderCount == input.directories.count,
              result.layout == input.layout, result.skipped == input.skipped else { throw NativeMemoryGalaxyError.invalidSnapshot }
        let summaries = Dictionary(uniqueKeysWithValues: input.inventory.map { (Data($0.path.utf8), $0) })
        let omissions = Dictionary(uniqueKeysWithValues: input.parseOmissions.map { (Data($0.path.utf8), $0.reason) })
        let folders = Set(input.directories.map { Data($0.utf8) })
        for node in result.nodes {
            if node.kind == .note {
                guard let summary = summaries[Data(node.path.utf8)], node.size == summary.size,
                      node.updatedAt == summary.updatedAt,
                      node.parseState?.rawValue == (omissions[Data(node.path.utf8)] ?? "parsed") else { throw NativeMemoryGalaxyError.invalidSnapshot }
            } else if !folders.contains(Data(node.path.utf8)) { throw NativeMemoryGalaxyError.invalidSnapshot }
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard try encoder.encode(result.parse) == encoder.encode(input.parse) else { throw NativeMemoryGalaxyError.invalidSnapshot }
    }

    private final class QuitAttempt { var frozen = false; var cancelled = false }
}

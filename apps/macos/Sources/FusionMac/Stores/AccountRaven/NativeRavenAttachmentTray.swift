import CoreGraphics
import Foundation
import Observation

/// Files waiting beside the Raven draft. It belongs to the controller, so switching windows, chats or
/// apps leaves an upload running. Bytes stay in memory.
@MainActor
@Observable
final class NativeRavenAttachmentTray {
    struct Item: Identifiable, Equatable {
        enum State: Equatable {
            case preparing, waiting, uploading(Double), checking
            case ready(NativeAccountRavenAttachment)
            case failed(NativeRavenAttachmentProblem)
        }
        let id = UUID()
        var name: String
        var isPicture: Bool
        var byteCount = 0
        var state: State = .preparing
        fileprivate(set) var thumbnail: CGImage?
        fileprivate var uploadID = UUID().uuidString.lowercased()
        fileprivate var data: Data?

        var attachment: NativeAccountRavenAttachment? { if case .ready(let value) = state { value } else { nil } }
        var problem: NativeRavenAttachmentProblem? { if case .failed(let value) = state { value } else { nil } }
    }

    struct Choice: Sendable {
        let name: String
        let isPicture: Bool
        let load: @Sendable () async throws -> NativeRavenAttachmentPreparation.Source
    }

    typealias Upload = @MainActor (_ id: String, _ name: String, _ data: Data,
                                   _ progress: @escaping @Sendable (Double) -> Void) async throws -> NativeAccountRavenAttachment

    private(set) var items: [Item] = []
    private(set) var notice: String?
    @ObservationIgnored var upload: Upload?
    @ObservationIgnored var discard: (@MainActor (NativeAccountRavenAttachment) -> Void)?
    @ObservationIgnored var allowsPictures: @MainActor () -> Bool = { false }
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var queue: Task<Void, Never>?
    @ObservationIgnored private var lastPreparation: Task<Void, Never>?

    var isEmpty: Bool { items.isEmpty }
    var room: Int { max(0, NativeAccountRavenAttachment.maximumCount - items.count) }
    var hasPictures: Bool { items.contains(where: \.isPicture) }
    var ready: [NativeAccountRavenAttachment] { items.compactMap(\.attachment) }
    var isReady: Bool { items.allSatisfy { $0.attachment != nil } }

    /// Adds choices in order. Reading and redrawing run away from the main thread.
    func add(_ choices: [Choice]) {
        guard !choices.isEmpty else { return }
        notice = choices.count > room ? NativeRavenAttachmentProblem.limits : nil
        for choice in choices.prefix(room) {
            let item = Item(name: choice.name, isPicture: choice.isPicture)
            items.append(item)
            let previous = lastPreparation
            let task = Task { [weak self] in
                // One large picture is decoded at a time.
                await previous?.value
                guard !Task.isCancelled else { return }
                do {
                    let source = try await choice.load()
                    try Task.checkCancellation()
                    let prepared = try await Task.detached(priority: .userInitiated) {
                        try NativeRavenAttachmentPreparation.prepare(source)
                    }.value
                    try Task.checkCancellation()
                    try self?.accept(prepared, for: item.id)
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.update(item.id) { $0.state = .failed(error as? NativeRavenAttachmentProblem ?? .unreadable) }
                    self?.tasks[item.id] = nil
                }
            }
            tasks[item.id] = task
            lastPreparation = task
        }
    }

    private func accept(_ prepared: NativeRavenAttachmentPreparation.Prepared, for id: UUID) throws {
        guard items.contains(where: { $0.id == id }) else { return }
        tasks[id] = nil
        let used = items.filter { $0.id != id }.reduce(0) { $0 + $1.byteCount }
        guard used + prepared.data.count <= NativeAccountRavenAttachment.maximumTurnBytes else {
            items.removeAll { $0.id == id }
            notice = NativeRavenAttachmentProblem.limits
            return
        }
        update(id) { $0.isPicture = prepared.isPicture; $0.thumbnail = prepared.thumbnail }
        if prepared.isPicture && !allowsPictures() {
            throw NativeRavenAttachmentProblem(message: NativeRavenAttachmentProblem.vision)
        }
        update(id) {
            $0.name = prepared.name
            $0.byteCount = prepared.data.count
            $0.data = prepared.data
            $0.state = .waiting
        }
        startQueue()
    }

    /// One upload at a time gives each file the whole connection, because Cloud limits how long it waits for one.
    private func startQueue() {
        guard queue == nil else { return }
        queue = Task { [weak self] in
            while !Task.isCancelled, let next = self?.items.first(where: { $0.state == .waiting }) {
                await self?.send(next)
            }
            if !Task.isCancelled { self?.queue = nil }
        }
    }

    private func send(_ item: Item) async {
        guard let upload, let data = item.data else { return update(item.id) { $0.state = .failed(.unreadable) } }
        let id = item.id, uploadID = item.uploadID
        update(id) { $0.state = .uploading(0) }
        let task = Task { [weak self] in
            do {
                let attachment = try await upload(uploadID, item.name, data) { fraction in
                    Task { @MainActor in
                        self?.update(id) {
                            // A late report must not undo a finished, failed or restarted upload.
                            guard case .uploading(let shown) = $0.state, fraction > shown else { return }
                            $0.state = fraction >= 1 ? .checking : .uploading(fraction)
                        }
                    }
                }
                guard let self else { return }
                guard !Task.isCancelled, self.items.contains(where: { $0.id == id }) else {
                    self.discard?(attachment)
                    return
                }
                self.update(id) { $0.data = nil; $0.state = .ready(attachment) }
            } catch {
                guard !Task.isCancelled, let self else { return }
                let problem = NativeRavenAttachmentProblem.upload(error)
                self.update(id) { if !problem.canRetry { $0.data = nil }; $0.state = .failed(problem) }
            }
        }
        tasks[id] = task
        await task.value
        if tasks[id] == task { tasks[id] = nil }
    }

    /// Sends the same bytes under the same upload ID, so Cloud never keeps two copies.
    func retry(_ id: UUID) {
        update(id) { if $0.data != nil, $0.problem?.canRetry == true { $0.state = .waiting } }
        startQueue()
    }

    func remove(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        tasks.removeValue(forKey: id)?.cancel()
        items.removeAll { $0.id == id }
        notice = nil
        if let attachment = item.attachment { discard?(attachment) }
    }

    /// Says why files could not be added.
    func explain(_ message: String) { notice = message }

    /// Hands the ready files to a message being sent.
    func take() -> [Item] {
        guard isReady else { return [] }
        defer { items = []; notice = nil }
        return items
    }

    /// Puts back files from a message that Cloud refused before accepting it. Newer files keep their place.
    func restore(_ previous: [Item]) {
        let returning = Array(previous.prefix(room))
        items = returning + items
        if returning.count < previous.count { notice = NativeRavenAttachmentProblem.limits }
    }

    /// The conversation was replaced elsewhere, so no file here can be sent to the new one.
    func conversationChanged() {
        stopTransfers()
        for item in items { update(item.id) { $0.data = nil; $0.state = .failed(.conversationChanged) } }
    }

    func filesUnavailable() {
        for item in items where item.attachment != nil { update(item.id) { $0.state = .failed(.noLongerAvailable) } }
    }

    func removeAll() {
        stopTransfers()
        items = []
        notice = nil
    }

    private func stopTransfers() {
        queue?.cancel()
        queue = nil
        tasks.values.forEach { $0.cancel() }
        tasks = [:]
        lastPreparation = nil
    }

    private func update(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }
}

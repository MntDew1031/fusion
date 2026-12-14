import Foundation
import Observation

@MainActor protocol NativeMemoryGalaxyLoading: AnyObject {
    var vaultChangedDuringScan: Bool { get }
    func load(selectionGeneration: UInt64) async throws -> MemoryGalaxyResultV2
    func cancel() async
}

extension NativeMemoryGalaxyLoading {
    var vaultChangedDuringScan: Bool { false }
}

@MainActor @Observable final class NativeMemoryGalaxyStore {
    enum Phase: Equatable { case choose, loading, ready, failed(NativeMemoryGalaxyError) }
    enum DisplayMode: String, CaseIterable { case graph3D = "3D", graph = "2D", list = "List" }
    enum ColorMode: String, CaseIterable { case cluster = "Cluster", folder = "Folder", none = "None" }
    private let loader: any NativeMemoryGalaxyLoading
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var cleanup: Task<Void, Never>?
    @ObservationIgnored private var needsReloadAfterWrite = false
    private(set) var selectionGeneration: UInt64 = 0
    private(set) var phase: Phase = .choose
    private(set) var hasSelection = false
    private(set) var result: MemoryGalaxyResultV2?
    private(set) var layout = NativeMemoryGalaxyLayout([MemoryGalaxyResultV2.Node]())
    @ObservationIgnored private var byID = [Data: MemoryGalaxyResultV2.Node]()
    @ObservationIgnored private var incomingIDs = [Data: [String]]()
    @ObservationIgnored private var outgoingIDs = [Data: [String]]()
    private(set) var previousSnapshot = false
    private(set) var vaultChangedDuringScan = false
    var search = ""
    var scopeFilter: MemoryGalaxyResultV2.Scope?
    var workspaceFilter: String?
    var onlyNoObservedReferences = false
    var displayMode: DisplayMode = .graph3D
    func effectiveDisplayMode(reduceMotion: Bool) -> DisplayMode {
        displayMode
    }
    var colorMode: ColorMode = .cluster
    var folderColorDepth = 1
    var showLabels = true
    var showHierarchy = false
    var showFolders = false
    var forceSpacing: NativeMemoryGalaxy3DLayout.ForceSpacing = .balanced {
        didSet { if forceSpacing != oldValue { layout3DCache = nil } }
    }
    @ObservationIgnored var layout3DCache: (snapshotID: String, layout: NativeMemoryGalaxy3DLayout)?
    @ObservationIgnored var camera3D: (snapshotID: String, pose: NativeMemoryGalaxy3DCameraPose)?
    var showReferences = true
    var camera = NativeMemoryGalaxyCamera()
    private var selectedBytes: Data?
    var selectedWireID: Data? { selectedBytes }
    var selectedID: String? {
        get { selectedBytes.map { String(decoding: $0, as: UTF8.self) } }
        set { selectedBytes = newValue.map { Data($0.utf8) } }
    }
    @ObservationIgnored private var searchTerms = [Data: String]()
    @ObservationIgnored private var visibleCache: (snapshot: String, query: String, scope: MemoryGalaxyResultV2.Scope?, workspace: String?, only: Bool, nodes: [MemoryGalaxyResultV2.Node])?
    private var orderedNodes: [MemoryGalaxyResultV2.Node] = []
    private(set) var progress: NativeMemoryGalaxyProgress?
    private(set) var vaultPath: String?
    private(set) var lastLoadedAt: Date?
    private(set) var referenceLinkCount = 0
    var actionError: String?
    var vaultName: String? { vaultPath.map { URL(fileURLWithPath: $0).lastPathComponent } }
    var vaultDisplayPath: String? { vaultPath.map { ($0 as NSString).abbreviatingWithTildeInPath } }
    func setVaultPath(_ path: String?) { vaultPath = path; if path == nil { lastLoadedAt = nil } }
    func updateProgress(_ value: NativeMemoryGalaxyProgress, generation: UInt64) {
        guard phase == .loading, selectionGeneration == generation else { return }
        progress = value
    }
    func cancelLoading() {
        guard phase == .loading else { return }
        selectionGeneration &+= 1
        needsReloadAfterWrite = false
        scheduleCancellation(); progress = nil
        previousSnapshot = result != nil
        vaultChangedDuringScan = false
        phase = .failed(.cancelled)
    }
    func isSelected(_ id: String) -> Bool { selectedID.map { Data($0.utf8) == Data(id.utf8) } ?? false }


    init(loader: any NativeMemoryGalaxyLoading) { self.loader = loader }

    @discardableResult func beginSelection() -> UInt64 {
        selectionGeneration &+= 1
        needsReloadAfterWrite = false
        scheduleCancellation()
        hasSelection = true
        result = nil
        layout3DCache = nil
        camera3D = nil
        layout = NativeMemoryGalaxyLayout([MemoryGalaxyResultV2.Node]())
        byID = [:]; incomingIDs = [:]; outgoingIDs = [:]; orderedNodes = []; searchTerms = [:]; visibleCache = nil; referenceLinkCount = 0
        selectedID = nil
        camera = .init()
        search = ""
        scopeFilter = nil
        workspaceFilter = nil
        onlyNoObservedReferences = false
        previousSnapshot = false
        vaultChangedDuringScan = false
        progress = nil
        phase = .loading
        startLoad(selectionGeneration)
        return selectionGeneration
    }

    func refresh(afterWrite: Bool = false) {
        guard hasSelection else { return }
        if phase == .loading {
            if afterWrite { needsReloadAfterWrite = true }
            return
        }
        selectionGeneration &+= 1
        scheduleCancellation()
        previousSnapshot = result != nil
        vaultChangedDuringScan = false
        progress = nil
        phase = .loading
        startLoad(selectionGeneration)
    }

    func clearSelection() {
        selectionGeneration &+= 1
        needsReloadAfterWrite = false
        scheduleCancellation()
        hasSelection = false
        result = nil
        layout3DCache = nil
        camera3D = nil
        layout = NativeMemoryGalaxyLayout([MemoryGalaxyResultV2.Node]())
        byID = [:]; incomingIDs = [:]; outgoingIDs = [:]; orderedNodes = []; searchTerms = [:]; visibleCache = nil; referenceLinkCount = 0
        selectedID = nil
        previousSnapshot = false
        vaultChangedDuringScan = false
        progress = nil
        phase = .choose
    }

    func setUnavailable(_ error: NativeMemoryGalaxyError) {
        clearSelection()
        phase = .failed(error)
    }

    private func scheduleCancellation() {
        work?.cancel()
        let preceding = cleanup
        cleanup = Task { [loader] in
            await preceding?.value
            await loader.cancel()
        }
    }

    private func startLoad(_ generation: UInt64) {
        let pendingCleanup = cleanup
        work = Task { [loader] in
            await pendingCleanup?.value
            guard !Task.isCancelled, generation == selectionGeneration else { return }
            defer { finishLoad(generation) }
            do {
                let response = try await loader.load(selectionGeneration: generation)
                guard !Task.isCancelled, generation == selectionGeneration else { return }
                let vaultChanged = loader.vaultChangedDuringScan
                let indexing = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    try response.validate()
                    var incoming = [Data: [String]](), outgoing = [Data: [String]]()
                    for edge in response.edges where edge.kind == .reference {
                        try Task.checkCancellation()
                        outgoing[Data(edge.source.utf8), default: []].append(edge.target)
                        incoming[Data(edge.target.utf8), default: []].append(edge.source)
                    }
                    return (NativeMemoryGalaxyLayout(response.nodes),
                            Dictionary(uniqueKeysWithValues: response.nodes.map { (Data($0.id.utf8), $0) }), incoming, outgoing,
                            response.nodes.sorted { NativeMemoryGalaxyLayout.lessUTF8($0.path, $1.path) },
                            Dictionary(uniqueKeysWithValues: response.nodes.map { (Data($0.id.utf8), Self.fold($0.label + "\n" + $0.path)) }))
                }
                let indexed = try await withTaskCancellationHandler { try await indexing.value } onCancel: { indexing.cancel() }
                guard !Task.isCancelled, generation == selectionGeneration else { return }
                if layout3DCache?.snapshotID != response.snapshotId { layout3DCache = nil }
                if camera3D?.snapshotID != response.snapshotId { camera3D = nil }
                result = response
                layout = indexed.0
                byID = indexed.1
                incomingIDs = indexed.2
                outgoingIDs = indexed.3
                orderedNodes = indexed.4
                searchTerms = indexed.5; visibleCache = nil
                referenceLinkCount = response.edges.filter { $0.kind == .reference }.count
                lastLoadedAt = Date(); progress = nil
                if let selectedBytes, byID[selectedBytes] == nil { selectedID = nil }
                previousSnapshot = false
                vaultChangedDuringScan = vaultChanged
                phase = .ready
            } catch {
                guard !Task.isCancelled, generation == selectionGeneration else { return }
                let failure = error as? NativeMemoryGalaxyError ?? .unavailable
                if failure != .stale {
                    result = nil
                    layout3DCache = nil
                    camera3D = nil
                    layout = NativeMemoryGalaxyLayout([MemoryGalaxyResultV2.Node]())
                    byID = [:]; incomingIDs = [:]; outgoingIDs = [:]; orderedNodes = []; searchTerms = [:]; visibleCache = nil; referenceLinkCount = 0
                    previousSnapshot = false
                } else {
                    previousSnapshot = result != nil
                }
                phase = .failed(failure)
            }
        }
    }

    private func finishLoad(_ generation: UInt64) {
        guard !Task.isCancelled, generation == selectionGeneration else { return }
        work = nil
        if needsReloadAfterWrite {
            needsReloadAfterWrite = false
            refresh()
        }
    }

    var visibleNodes: [MemoryGalaxyResultV2.Node] {
        guard let result else { return [] }
        let query = Self.fold(search)
        if let cache = visibleCache, cache.snapshot == result.snapshotId, cache.query == query,
           cache.scope == scopeFilter, cache.workspace == workspaceFilter, cache.only == onlyNoObservedReferences {
            return cache.nodes
        }
        let nodes = orderedNodes.filter { node in
            if let scopeFilter, node.scope != scopeFilter { return false }
            if let workspaceFilter, node.workspaceKey != workspaceFilter { return false }
            if onlyNoObservedReferences && node.kind == .note && node.referenceCount != 0 { return false }
            if !query.isEmpty && !(searchTerms[node.byteID]?.contains(query) ?? false) { return false }
            return true
        }
        visibleCache = (result.snapshotId, query, scopeFilter, workspaceFilter, onlyNoObservedReferences, nodes)
        return nodes
    }

    var visibleEdges: [MemoryGalaxyResultV2.Edge] {
        guard let result else { return [] }
        let visible = Set(visibleNodes.map { Data($0.id.utf8) })
        return result.edges.filter { visible.contains(Data($0.source.utf8)) && visible.contains(Data($0.target.utf8)) }
    }

    var selectedNode: MemoryGalaxyResultV2.Node? {
        guard let selectedID else { return nil }
        return byID[Data(selectedID.utf8)]
    }

    func neighbors(for id: String, incoming: Bool) -> [MemoryGalaxyResultV2.Node] {
        guard result != nil else { return [] }
        let ids = incoming ? incomingIDs[Data(id.utf8)] ?? [] : outgoingIDs[Data(id.utf8)] ?? []
        return ids.compactMap { byID[Data($0.utf8)] }
            .sorted { NativeMemoryGalaxyLayout.lessUTF8($0.path, $1.path) }
    }

    func referenceStatus(for id: String) -> String {
        guard let result, let node = byID[Data(id.utf8)], node.kind == .note else { return "" }
        if node.referenceCount > 0 { return "\(node.referenceCount) observed links" }
        return result.status == .complete ? "Orphan — no observed links" : "No observed links — unverified"
    }

    func select(_ id: String?) {
        if let id {
            guard let node = byID[Data(id.utf8)], node.id.utf8.elementsEqual(id.utf8) else { return }
            if !visibleNodes.contains(where: { $0.id.utf8.elementsEqual(id.utf8) }) {
                search = ""
                scopeFilter = nil
                workspaceFilter = nil
                onlyNoObservedReferences = false
            }
        }
        selectedID = id
    }

    func selectAdjacent(_ direction: Int) {
        let nodes = visibleNodes
        guard !nodes.isEmpty else { return }
        let current = nodes.firstIndex { isSelected($0.id) } ?? (direction > 0 ? -1 : nodes.count)
        select(nodes[(current + direction + nodes.count) % nodes.count].id)
    }

    func accessibilityLabel(for node: MemoryGalaxyResultV2.Node) -> String {
        let outgoing = outgoingIDs[Data(node.id.utf8)]?.count ?? 0
        let incoming = incomingIDs[Data(node.id.utf8)]?.count ?? 0
        let incomplete = result?.status == .partial ? ", links may be incomplete" : ""
        return "\(node.label), \(node.path), \(node.kind.rawValue), \(incoming) incoming, \(outgoing) outgoing\(incomplete)"
    }

    nonisolated private static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}

extension MemoryGalaxyResultV2.Node { var byteID: Data { Data(id.utf8) } }

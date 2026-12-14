import AppKit
import Foundation
import SceneKit
import SwiftUI
import simd

struct NativeMemoryGalaxy3DCameraPose: Equatable {
    var yaw: Float = 0
    var pitch: Float = 0
    var distance: Float = 440
    var target: SIMD3<Float> = .zero
}

@MainActor struct NativeMemoryGalaxy3DView: View {
    private enum ArrangementPhase { case idle, arranging, ready, cancelled, failed }
    let store: NativeMemoryGalaxyStore
    var reduceMotionOverride: Bool? = nil
    var isActive = true
    var onSelectNode: ((String) -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var effectiveReduceMotion: Bool { reduceMotionOverride ?? reduceMotion }
    @State private var generation = NativeMemoryGalaxy3DLayoutGeneration()
    @State private var progress = 0.0
    @State private var fps = 0.0
    @State private var sampler = NativeMemoryGalaxy3DFrameSampler()
    @State private var resetGeneration = 0
    @State private var arrangeGeneration = 0
    @State private var activeRunToken: UInt64 = 0
    @State private var arrangementPhase: ArrangementPhase = .idle
    @State private var workerTask: Task<NativeMemoryGalaxy3DLayout, Error>?

    var body: some View {
        GeometryReader { pane in
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button("Reset view", systemImage: "arrow.counterclockwise") { resetGeneration &+= 1 }
                if store.result != nil && arrangementPhase == .arranging {
                    ProgressView(value: progress).frame(width: 120)
                    Text("Arranging notes… \(Int(progress * 100))%")
                    Button("Cancel layout") {
                        activeRunToken &+= 1
                        workerTask?.cancel()
                        workerTask = nil
                        generation.cancel()
                        arrangementPhase = .cancelled
                    }
                } else if generation.identity == store.result?.snapshotId, generation.layout != nil {
                    Text("\(Int(fps.rounded())) fps").accessibilityIdentifier("fusion.memory.galaxy3d.fps")
                } else if store.result != nil && arrangementPhase == .cancelled {
                    Text("Layout cancelled")
                    Button("Arrange again") { arrangeGeneration &+= 1 }
                } else if store.result != nil && arrangementPhase == .failed {
                    Text("3D layout unavailable")
                    Button("Arrange again") { arrangeGeneration &+= 1 }
                }
                Spacer()
                Text("Drag to orbit · Right-drag to pan · Scroll to zoom")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1)
            }
            .controlSize(.small).padding(8)
            if let result = store.result, let layout = generation.layout, generation.identity == result.snapshotId {
                NativeMemoryGalaxy3DSceneView(nodes: store.visibleNodes, edges: store.visibleEdges,
                    layout: layout, selectedID: store.selectedID, focusID: searchTarget,
                    showFolders: store.showFolders, showHierarchy: store.showHierarchy,
                    showReferences: store.showReferences, showLabels: store.showLabels,
                    colorMode: store.colorMode, folderDepth: store.folderColorDepth,
                    resetGeneration: resetGeneration,
                    reduceMotion: effectiveReduceMotion, isActive: isActive, sampler: sampler,
                    cameraPose: store.camera3D?.snapshotID == result.snapshotId ? store.camera3D?.pose : nil,
                    onCameraChange: { pose in
                        guard store.result?.snapshotId == result.snapshotId else { return }
                        store.camera3D = (result.snapshotId, pose)
                    },
                    onSelect: { id in
                        if let onSelectNode { onSelectNode(id) } else { store.select(id) }
                    })
                    .id(result.snapshotId)
                    .background(Color(red: 0.012, green: 0.018, blue: 0.035))
                    .accessibilityLabel("3D Memory Galaxy graph; use the adjacent list to navigate notes")
                    .accessibilityAddTraits(.isImage)
                if store.colorMode != .none {
                    NativeMemoryGalaxy3DLegend(layout: layout, nodes: store.visibleNodes, mode: store.colorMode,
                        depth: store.folderColorDepth, pane: pane.size,
                        key: .init(snapshotID: result.snapshotId, selectionGeneration: store.selectionGeneration,
                            search: store.search, scope: store.scopeFilter, workspace: store.workspaceFilter,
                            onlyNoReferences: store.onlyNoObservedReferences, mode: store.colorMode,
                            depth: store.folderColorDepth))
                }
            } else {
                Spacer()
                Text(store.result == nil ? "Choose a vault to see its galaxy" :
                    arrangementPhase == .cancelled ? "Layout cancelled" :
                    arrangementPhase == .failed ? "3D layout unavailable" : "Arranging the galaxy…")
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .task(id: "\(store.selectionGeneration):\(store.phase == .ready):\(store.result?.snapshotId ?? ""):\(arrangeGeneration):\(effectiveReduceMotion):\(store.forceSpacing.rawValue)") { await arrange() }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            if isActive { fps = sampler.fps }
        }
        }
    }

    private var searchTarget: String? {
        guard !store.search.isEmpty else { return nil }
        return store.visibleNodes.first(where: { $0.kind == .note })?.id
    }

    private func arrange() async {
        activeRunToken &+= 1
        workerTask?.cancel(); workerTask = nil
        let spacing = store.forceSpacing
        if let result = store.result, let cached = store.layout3DCache,
           cached.snapshotID == result.snapshotId, cached.layout.spacing == spacing {
            if generation.identity != result.snapshotId { generation.begin(result.snapshotId) }
            generation.publish(cached.layout, for: result.snapshotId)
            progress = 1
            arrangementPhase = .ready
            return
        }
        generation.cancel(); progress = 0; fps = 0
        arrangementPhase = store.result == nil || store.phase != .ready ? .idle : .arranging
        sampler = NativeMemoryGalaxy3DFrameSampler()
        guard store.phase == .ready, let result = store.result else { return }
        let identity = result.snapshotId
        let selection = store.selectionGeneration
        let attempt = activeRunToken
        let wantsReducedMotion = effectiveReduceMotion
        generation.begin(identity)
        let mailbox = NativeMemoryGalaxy3DPreviewMailbox()
        let worker = Task.detached(priority: .userInitiated) {
            try NativeMemoryGalaxy3DLayout.compute(nodes: result.nodes, edges: result.edges, spacing: spacing,
                progress: { value in
                    if wantsReducedMotion {
                        Task { @MainActor in
                            guard store.selectionGeneration == selection, store.result?.snapshotId == identity,
                                  store.forceSpacing == spacing, attempt == activeRunToken, arrangementPhase == .arranging else { return }
                            progress = value
                        }
                    }
                }, includePreviews: !wantsReducedMotion, preview: { layout, value in
                    if mailbox.offer(layout, progress: value) {
                        Task { @MainActor in
                            guard let pending = mailbox.take() else { return }
                            guard store.selectionGeneration == selection, store.result?.snapshotId == identity,
                                  store.forceSpacing == spacing, attempt == activeRunToken, arrangementPhase == .arranging else { return }
                            if generation.publish(pending.layout, for: identity) { progress = pending.progress }
                        }
                    }
                })
        }
        workerTask = worker
        do {
            let settled = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, selection == store.selectionGeneration,
                  store.forceSpacing == spacing, attempt == activeRunToken, arrangementPhase == .arranging,
                  store.result?.snapshotId == identity else { return }
            guard generation.publish(settled, for: identity) else { return }
            store.layout3DCache = (snapshotID: identity, layout: settled)
            workerTask = nil; arrangementPhase = .ready
        } catch {
            guard !Task.isCancelled, selection == store.selectionGeneration,
                  store.forceSpacing == spacing, attempt == activeRunToken, store.result?.snapshotId == identity else { return }
            workerTask = nil
            arrangementPhase = error is CancellationError ? .cancelled : .failed
            progress = 0
        }
    }
}

@MainActor private struct NativeMemoryGalaxy3DLegend: View {
    struct Key: Hashable {
        let snapshotID: String
        let selectionGeneration: UInt64
        let search: String
        let scope: MemoryGalaxyResultV2.Scope?
        let workspace: String?
        let onlyNoReferences: Bool
        let mode: NativeMemoryGalaxyStore.ColorMode
        let depth: Int
    }

    let layout: NativeMemoryGalaxy3DLayout
    let nodes: [MemoryGalaxyResultV2.Node]
    let mode: NativeMemoryGalaxyStore.ColorMode
    let depth: Int
    let pane: CGSize
    let key: Key
    @State private var loadedKey: Key?
    @State private var items: [NativeMemoryGalaxy3DGeometry.LegendItem] = []
    @State private var expanded = false

    var body: some View {
        let current = loadedKey == key ? items : []
        let visible = current.prefix(expanded ? current.count : mode == .cluster ? 12 : 16)
        let width = max(0, pane.width)
        let innerWidth = max(1, width - 20)
        VStack(alignment: .leading, spacing: 0) {
            if !current.isEmpty {
                ScrollView(.vertical) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: min(160, innerWidth)), spacing: 8)],
                        alignment: .leading, spacing: 6) {
                        ForEach(visible, id: \.id) { item in
                            HStack(alignment: .top, spacing: 4) {
                                Circle().fill(Color(red: Double(item.color.x), green: Double(item.color.y),
                                    blue: Double(item.color.z)))
                                    .frame(width: 7, height: 7).padding(.top, 3)
                                    .accessibilityHidden(true)
                                Text(verbatim: item.key)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(item.key)
                            .accessibilityIdentifier("fusion.memory.galaxy3d.group.\(item.id.base64EncodedString())")
                        }
                    }
                    .frame(width: innerWidth)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                }
                .frame(width: width, height: min(expanded ? 240 : 120, max(0, pane.height * 0.4)))
                .accessibilityIdentifier("fusion.memory.galaxy3d.legend")
                if current.count > (mode == .cluster ? 12 : 16) {
                    Button(expanded ? "Show fewer groups" : "Show all \(current.count) groups") {
                        expanded.toggle()
                    }
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                    .accessibilityIdentifier("fusion.memory.galaxy3d.groups.toggle")
                    .padding(.horizontal, 10).padding(.bottom, 5)
                }
            }
        }
        .font(.caption2)
        .frame(width: width, alignment: .leading)
        .background(current.isEmpty ? Color.clear : Color(red: 0.02, green: 0.025, blue: 0.045))
        .task(id: key) {
            expanded = false
            items = NativeMemoryGalaxy3DGeometry.legend(layout: layout, nodes: nodes, mode: mode, depth: depth, all: true)
            loadedKey = key
        }
    }
}

final class NativeMemoryGalaxy3DPreviewMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: (layout: NativeMemoryGalaxy3DLayout, progress: Double)?
    private var scheduled = false

    func offer(_ layout: NativeMemoryGalaxy3DLayout, progress: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        pending = (layout, progress)
        if scheduled { return false }
        scheduled = true
        return true
    }

    func take() -> (layout: NativeMemoryGalaxy3DLayout, progress: Double)? {
        lock.lock(); defer { lock.unlock() }
        let latest = pending
        pending = nil
        scheduled = false
        return latest
    }
}

enum NativeMemoryGalaxy3DGeometry {
    struct LegendItem { let id: Data; let key: String; let color: SIMD4<Float> }
    struct Meshes { let points: SCNGeometry; let lines: SCNGeometry; let renderedIDs: [String] }
    private static let palette: [SIMD4<Float>] = [
        SIMD4(0.37, 0.87, 1, 1), SIMD4(1, 0.56, 0.79, 1), SIMD4(0.74, 0.72, 1, 1),
        SIMD4(1, 0.77, 0.41, 1), SIMD4(0.43, 1, 0.71, 1), SIMD4(0.92, 0.62, 1, 1),
        SIMD4(0.49, 0.75, 1, 1), SIMD4(1, 0.67, 0.55, 1),
        SIMD4(0.73, 1, 0.44, 1), SIMD4(1, 0.48, 0.49, 1),
        SIMD4(0.42, 0.95, 0.92, 1), SIMD4(0.91, 0.79, 0.47, 1)
    ]
    private static let muted = SIMD4<Float>(0.45, 0.49, 0.56, 1)

    static func degreeBin(_ degree: Int) -> Int {
        switch degree { case ...0: 0; case 1...2: 1; case 3...7: 2; default: 3 }
    }

    static func folderKey(_ node: MemoryGalaxyResultV2.Node) -> String {
        String(decoding: folderKeyBytes(node, depth: 1), as: UTF8.self)
    }

    private static func folderKeyBytes(_ node: MemoryGalaxyResultV2.Node, depth: Int) -> Data {
        let bytes = Array(node.path.utf8)
        let end = node.kind == .note ? bytes.lastIndex(of: 47) : bytes.endIndex
        guard let end, end > 0 else { return Data("(Root)".utf8) }
        var level = 1
        for offset in 0..<end where bytes[offset] == 47 {
            if level == depth { return Data(bytes[..<offset]) }
            level += 1
        }
        return Data(bytes[..<end])
    }

    static func color(for node: MemoryGalaxyResultV2.Node, layout: NativeMemoryGalaxy3DLayout,
        mode: NativeMemoryGalaxyStore.ColorMode, depth: Int) -> SIMD4<Float> {
        switch mode {
        case .cluster:
            guard let community = layout.communities.membership[Data(node.id.utf8)],
                  let rank = layout.communities.colorRank[community] else { return muted }
            return palette[rank]
        case .folder:
            let hash = folderKeyBytes(node, depth: depth).reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
            return palette[Int(hash) % palette.count]
        case .none:
            return node.kind == .note ? SIMD4<Float>(0.86, 0.88, 0.91, 1) : muted
        }
    }

    static func legend(layout: NativeMemoryGalaxy3DLayout?, nodes: [MemoryGalaxyResultV2.Node],
        mode: NativeMemoryGalaxyStore.ColorMode, depth: Int, all: Bool = false) -> [LegendItem] {
        switch mode {
        case .cluster:
            guard let layout else { return [] }
            return layout.communities.groups.prefix(all ? layout.communities.groups.count : 12).map { group in
                let color = layout.communities.colorRank[group.id].map { palette[$0] } ?? muted
                return LegendItem(id: group.id, key: "\(group.name) (\(group.count))", color: color)
            }
        case .folder:
            var firstByKey = [Data: MemoryGalaxyResultV2.Node]()
            for node in nodes where node.kind == .note {
                let key = folderKeyBytes(node, depth: depth)
                if firstByKey[key] == nil { firstByKey[key] = node }
            }
            let keys = firstByKey.keys.sorted { $0.lexicographicallyPrecedes($1) }
            return keys.prefix(all ? keys.count : 16).map { key in
                let node = firstByKey[key]!
                return LegendItem(id: key, key: String(decoding: key, as: UTF8.self),
                    color: layout.map { color(for: node, layout: $0, mode: mode, depth: depth) } ?? muted)
            }
        case .none: return []
        }
    }

    static func legendOverflow(layout: NativeMemoryGalaxy3DLayout?, nodes: [MemoryGalaxyResultV2.Node],
        mode: NativeMemoryGalaxyStore.ColorMode, depth: Int) -> Int {
        switch mode {
        case .cluster: return max(0, (layout?.communities.groups.count ?? 0) - 12)
        case .folder: return max(0, Set(nodes.filter { $0.kind == .note }.map { folderKeyBytes($0, depth: depth) }).count - 16)
        case .none: return 0
        }
    }

    static func labels(nodes: [MemoryGalaxyResultV2.Node]) -> [Data: String] {
        Dictionary(uniqueKeysWithValues: nodes.map { (Data($0.id.utf8), $0.label) })
    }

    static func make(layout: NativeMemoryGalaxy3DLayout, nodes: [MemoryGalaxyResultV2.Node],
        edges: [MemoryGalaxyResultV2.Edge], selectedID: String?, showFolders: Bool,
        showHierarchy: Bool, showReferences: Bool,
        colorMode: NativeMemoryGalaxyStore.ColorMode = .cluster, folderDepth: Int = 1) -> Meshes {
        let ordered = nodes.filter { $0.kind == .note || showFolders }
            .sorted { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) }
        let index = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { (Data($1.id.utf8), UInt32($0)) })
        let neighbors: Set<Data> = {
            guard let selectedID else { return [] }
            let selected = Data(selectedID.utf8)
            return Set(edges.filter { $0.kind == .reference && (Data($0.source.utf8) == selected || Data($0.target.utf8) == selected) }
                .flatMap { [Data($0.source.utf8), Data($0.target.utf8)] }).union([selected])
        }()
        var vertices = Data(), colors = Data()
        var bins = [Data](repeating: Data(), count: 4)
        var counts = [Int](repeating: 0, count: 4)
        for (vertexIndex, node) in ordered.enumerated() {
            let id = Data(node.id.utf8)
            let position = layout.positions[id] ?? .zero
            append(position.x, to: &vertices); append(position.y, to: &vertices); append(position.z, to: &vertices)
            var tint = color(for: node, layout: layout, mode: colorMode, depth: folderDepth)
            if selectedID != nil && !neighbors.contains(id) { tint *= 0.12 }
            for component in [tint.x, tint.y, tint.z, tint.w] { append(component, to: &colors) }
            let bin = degreeBin(layout.degrees[id] ?? 0)
            append(UInt32(vertexIndex), to: &bins[bin]); counts[bin] += 1
        }
        let vertexSource = SCNGeometrySource(data: vertices, semantic: .vertex, vectorCount: ordered.count,
            usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
        let colorSource = SCNGeometrySource(data: colors, semantic: .color, vectorCount: ordered.count,
            usesFloatComponents: true, componentsPerVector: 4, bytesPerComponent: 4, dataOffset: 0, dataStride: 16)
        let pointElements = (0..<4).map { bin -> SCNGeometryElement in
            let element = SCNGeometryElement(data: bins[bin], primitiveType: .point,
                primitiveCount: counts[bin], bytesPerIndex: 4)
            element.pointSize = CGFloat([2.0, 2.6, 3.3, 4.2][bin])
            element.minimumPointScreenSpaceRadius = CGFloat([1.0, 1.2, 1.5, 1.8][bin])
            element.maximumPointScreenSpaceRadius = CGFloat([3.5, 4.2, 5.2, 6.4][bin])
            return element
        }
        let pointMaterial = SCNMaterial()
        pointMaterial.lightingModel = .constant
        pointMaterial.diffuse.contents = NSColor.white
        pointMaterial.emission.contents = NSColor.black
        pointMaterial.blendMode = .add
        pointMaterial.writesToDepthBuffer = false
        pointMaterial.isDoubleSided = true
        let points = SCNGeometry(sources: [vertexSource, colorSource], elements: pointElements)
        points.materials = Array(repeating: pointMaterial, count: 4)
        var lineIndices = Data(), lineCount = 0
        for edge in edges where (edge.kind == .reference && showReferences) || (edge.kind == .hierarchy && showHierarchy) {
            guard let a = index[Data(edge.source.utf8)], let b = index[Data(edge.target.utf8)] else { continue }
            append(a, to: &lineIndices); append(b, to: &lineIndices); lineCount += 1
        }
        let lineElement = SCNGeometryElement(data: lineIndices, primitiveType: .line,
            primitiveCount: lineCount, bytesPerIndex: 4)
        let lines = SCNGeometry(sources: [vertexSource], elements: [lineElement])
        let lineMaterial = SCNMaterial()
        lineMaterial.lightingModel = .constant
        lineMaterial.diffuse.contents = NSColor(calibratedRed: 0.21, green: 0.34, blue: 0.46, alpha: 0.22)
        lineMaterial.blendMode = .alpha
        lineMaterial.writesToDepthBuffer = false
        lines.materials = [lineMaterial]
        return Meshes(points: points, lines: lines, renderedIDs: ordered.map(\.id))
    }

    private static func append(_ value: Float, to data: inout Data) {
        var value = value.bitPattern.littleEndian
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }

    private static func append(_ value: UInt32, to data: inout Data) {
        var value = value.littleEndian
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }
}

final class NativeMemoryGalaxy3DFrameSampler: NSObject, SCNSceneRendererDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var times = [TimeInterval]()
    private var captureTimes: [TimeInterval]?
    private var captureOverflow = false
    func renderer(_ renderer: any SCNSceneRenderer, didRenderScene scene: SCNScene, atTime time: TimeInterval) {
        lock.lock()
        times.append(time)
        if let count = captureTimes?.count {
            // 2,048 samples cover over 17 seconds at 120 fps; fail the hosted proof if exceeded.
            if count < 2_048 { captureTimes?.append(time) } else { captureOverflow = true }
        }
        if times.count > 120 { times.removeFirst(times.count - 120) }
        lock.unlock()
    }
    func reset() { lock.lock(); times.removeAll(keepingCapacity: true); lock.unlock() }
    func beginCapture() { lock.withLock { captureTimes = []; captureOverflow = false } }
    func endCapture() -> (times: [TimeInterval], overflowed: Bool) {
        lock.withLock {
            let result = (times: captureTimes ?? [], overflowed: captureOverflow)
            captureTimes = nil; captureOverflow = false
            return result
        }
    }
    var frameCount: Int { lock.withLock { times.count } }
    var fps: Double {
        lock.lock(); defer { lock.unlock() }
        guard times.count >= 2, let first = times.first, let last = times.last, last > first else { return 0 }
        return Double(times.count - 1) / (last - first)
    }
}

private struct NativeMemoryGalaxy3DSceneView: NSViewRepresentable {
    let nodes: [MemoryGalaxyResultV2.Node]
    let edges: [MemoryGalaxyResultV2.Edge]
    let layout: NativeMemoryGalaxy3DLayout
    let selectedID: String?
    let focusID: String?
    let showFolders: Bool
    let showHierarchy: Bool
    let showReferences: Bool
    let showLabels: Bool
    let colorMode: NativeMemoryGalaxyStore.ColorMode
    let folderDepth: Int
    let resetGeneration: Int
    let reduceMotion: Bool
    let isActive: Bool
    let sampler: NativeMemoryGalaxy3DFrameSampler
    let cameraPose: NativeMemoryGalaxy3DCameraPose?
    let onCameraChange: (NativeMemoryGalaxy3DCameraPose) -> Void
    let onSelect: (String) -> Void

    func makeNSView(context: Context) -> NativeMemoryGalaxy3DSceneKitView {
        let view = NativeMemoryGalaxy3DSceneKitView()
        view.scene = SCNScene()
        view.backgroundColor = NSColor(calibratedRed: 0.012, green: 0.018, blue: 0.035, alpha: 1)
        view.antialiasingMode = .multisampling2X
        view.autoenablesDefaultLighting = false
        view.isPlaying = isActive
        view.rendersContinuously = isActive
        view.delegate = sampler
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.zNear = 0.1
        camera.camera?.zFar = 5000
        camera.camera?.fieldOfView = 55
        camera.camera?.wantsHDR = true
        camera.camera?.bloomIntensity = 0.35
        camera.camera?.bloomThreshold = 0.6
        camera.camera?.bloomBlurRadius = 3
        view.scene?.rootNode.addChildNode(camera)
        view.pointOfView = camera
        let pointNode = SCNNode(), lineNode = SCNNode()
        view.scene?.rootNode.addChildNode(lineNode)
        view.scene?.rootNode.addChildNode(pointNode)
        view.pointNode = pointNode; view.lineNode = lineNode
        view.onSelect = onSelect
        view.resetCamera()
        return view
    }

    func updateNSView(_ view: NativeMemoryGalaxy3DSceneKitView, context: Context) {
        view.onSelect = onSelect
        view.onCameraChange = onCameraChange
        if view.isPlaying != isActive { view.isPlaying = isActive }
        if view.rendersContinuously != isActive { view.rendersContinuously = isActive }
        let ids = nodes.map { Data($0.id.utf8) }
        let edgeIDs = edges.map { Data($0.id.utf8) }
        let selectedBytes = selectedID.map { Data($0.utf8) }
        let focusBytes = focusID.map { Data($0.utf8) }
        view.delegate = sampler
        if view.renderedIDs != ids || view.renderedEdgeIDs != edgeIDs || view.selectedBytes != selectedBytes ||
            view.layoutTick != layout.tick || view.colorMode != colorMode || view.folderDepth != folderDepth ||
            view.showFolders != showFolders || view.showHierarchy != showHierarchy || view.showReferences != showReferences {
            let meshes = NativeMemoryGalaxy3DGeometry.make(layout: layout, nodes: nodes, edges: edges,
                selectedID: selectedID, showFolders: showFolders, showHierarchy: showHierarchy,
                showReferences: showReferences, colorMode: colorMode, folderDepth: folderDepth)
            let initialGeometry = view.renderedIDs.isEmpty
            view.sceneRadius = layout.positions.values.reduce(Float(1)) { max($0, simd_length($1)) }
            view.pointNode?.geometry = meshes.points
            view.lineNode?.geometry = meshes.lines
            view.hitIDs = meshes.renderedIDs
            view.hitPositions = meshes.renderedIDs.compactMap { layout.positions[Data($0.utf8)] }
            let labels = NativeMemoryGalaxy3DGeometry.labels(nodes: nodes)
            view.hitLabels = meshes.renderedIDs.map { labels[Data($0.utf8)] ?? $0 }
            view.renderedIDs = ids; view.renderedEdgeIDs = edgeIDs
            view.selectedBytes = selectedBytes; view.showFolders = showFolders
            view.showHierarchy = showHierarchy; view.showReferences = showReferences
            view.layoutTick = layout.tick; view.colorMode = colorMode; view.folderDepth = folderDepth
            if initialGeometry {
                if let cameraPose { view.restoreCamera(cameraPose) }
                else { view.resetCamera() }
            }
        }
        view.showLabels = showLabels
        if !showLabels { view.toolTip = nil }
        if view.resetGeneration != resetGeneration {
            view.resetGeneration = resetGeneration
            view.resetCamera()
        }
        view.followSearch(focusBytes, position: focusID.flatMap { layout.positions[Data($0.utf8)] },
            layoutTick: layout.tick, animated: !reduceMotion)
    }
}

final class NativeMemoryGalaxy3DSceneKitView: SCNView {
    var pointNode: SCNNode?
    var lineNode: SCNNode?
    var layoutTick = -1
    var colorMode: NativeMemoryGalaxyStore.ColorMode = .cluster
    var folderDepth = 1
    var onSelect: ((String) -> Void)?
    var onCameraChange: ((NativeMemoryGalaxy3DCameraPose) -> Void)?
    var renderedIDs = [Data]()
    var renderedEdgeIDs = [Data]()
    var hitIDs = [String]()
    var hitLabels = [String]()
    var hitPositions = [SIMD3<Float>]()
    var selectedBytes: Data?
    var focusBytes: Data?
    private(set) var focusLayoutTick = -1
    private(set) var manualCameraRevision = 0
    private var focusFollowRevision = 0
    var showFolders = false
    var showHierarchy = false
    var showReferences = true
    var showLabels = true
    var resetGeneration = 0
    var sceneRadius: Float = 175
    private var cameraPose = NativeMemoryGalaxy3DCameraPose()
    private var lastDrag: NSPoint?
    private var dragTravel: CGFloat = 0
    private var galaxyTrackingArea: NSTrackingArea?
    private var cameraFitted = false

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if !cameraFitted && newSize.width > 0 && newSize.height > 0 { resetCamera() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let galaxyTrackingArea { removeTrackingArea(galaxyTrackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect], owner: self)
        addTrackingArea(area)
        galaxyTrackingArea = area
    }

    func resetCamera() {
        cameraFitted = bounds.width > 0 && bounds.height > 0
        let aspect = min(1, max(0.1, Float(bounds.width / max(1, bounds.height))))
        cameraPose = .init(distance: max(220, sceneRadius * 1.15 / (tan(27.5 * .pi / 180) * aspect)))
        applyCamera()
    }

    func restoreCamera(_ pose: NativeMemoryGalaxy3DCameraPose) {
        cameraPose = pose
        cameraFitted = true
        applyCamera()
    }

    func focus(on point: SIMD3<Float>, animated: Bool) {
        cameraPose.target = point
        SCNTransaction.begin()
        SCNTransaction.animationDuration = animated ? 0.35 : 0
        applyCamera()
        SCNTransaction.commit()
    }

    func followSearch(_ id: Data?, position: SIMD3<Float>?, layoutTick: Int, animated: Bool) {
        let changed = focusBytes != id
        if changed {
            focusBytes = id
            focusFollowRevision = manualCameraRevision
        }
        guard id != nil, let position,
              changed || (focusLayoutTick != layoutTick && focusFollowRevision == manualCameraRevision) else { return }
        focusLayoutTick = layoutTick
        focus(on: position, animated: animated)
    }

    func orbit(deltaX: CGFloat, deltaY: CGFloat) {
        manualCameraRevision &+= 1
        cameraPose.yaw += Float(deltaX) * 0.008
        cameraPose.pitch = min(1.45, max(-1.45, cameraPose.pitch + Float(deltaY) * 0.008))
        applyCamera()
    }

    private func applyCamera() {
        let yaw = cameraPose.yaw, pitch = cameraPose.pitch
        let direction = SIMD3<Float>(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch))
        pointOfView?.simdPosition = cameraPose.target + direction * cameraPose.distance
        pointOfView?.simdLook(at: cameraPose.target)
        onCameraChange?(cameraPose)
    }

    override func mouseDown(with event: NSEvent) { lastDrag = convert(event.locationInWindow, from: nil); dragTravel = 0 }
    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let lastDrag { orbit(deltaX: point.x - lastDrag.x, deltaY: point.y - lastDrag.y); dragTravel += hypot(point.x - lastDrag.x, point.y - lastDrag.y) }
        lastDrag = point
    }
    override func mouseUp(with event: NSEvent) {
        if dragTravel < 4, let hit = nearest(to: convert(event.locationInWindow, from: nil)) { onSelect?(hit.0) }
        lastDrag = nil
    }
    override func rightMouseDown(with event: NSEvent) { lastDrag = convert(event.locationInWindow, from: nil) }
    override func rightMouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let lastDrag { pan(deltaX: point.x - lastDrag.x, deltaY: point.y - lastDrag.y) }
        lastDrag = point
    }
    override func rightMouseUp(with event: NSEvent) { lastDrag = nil }
    override func scrollWheel(with event: NSEvent) { zoom(delta: event.scrollingDeltaY) }

    func pan(deltaX: CGFloat, deltaY: CGFloat) {
        manualCameraRevision &+= 1
        let scale = cameraPose.distance / 550
        let yaw = cameraPose.yaw, pitch = cameraPose.pitch
        let right = SIMD3<Float>(cos(yaw), 0, -sin(yaw))
        let up = SIMD3<Float>(-sin(yaw) * sin(pitch), cos(pitch), -cos(yaw) * sin(pitch))
        cameraPose.target -= right * Float(deltaX) * scale
        cameraPose.target -= up * Float(deltaY) * scale
        applyCamera()
    }

    func zoom(delta: CGFloat) {
        manualCameraRevision &+= 1
        cameraPose.distance = min(1800, max(35, cameraPose.distance * exp(Float(delta) * 0.012)))
        applyCamera()
    }
    override func mouseMoved(with event: NSEvent) {
        toolTip = showLabels ? nearest(to: convert(event.locationInWindow, from: nil))?.1 : nil
    }

    func nearest(to point: NSPoint) -> (String, String)? {
        guard point.x.isFinite, point.y.isFinite, let cameraNode = pointOfView,
              let camera = cameraNode.camera else { return nil }
        // Snapshot SceneKit once; projecting every note through the renderer stalls pointer events.
        let projection = simd_float4x4(camera.projectionTransform(withViewportSize: bounds.size))
        let worldToClip = projection * simd_inverse(cameraNode.presentation.simdWorldTransform)
        var best: (Int, CGFloat)?
        for (index, position) in hitPositions.enumerated() {
            guard let projected = Self.projectedPoint(position, worldToClip: worldToClip, viewport: bounds) else { continue }
            let distance = hypot(projected.x - point.x, projected.y - point.y)
            if distance < 10 && (best == nil || distance < best!.1) { best = (index, distance) }
        }
        guard let index = best?.0, hitIDs.indices.contains(index), hitLabels.indices.contains(index) else { return nil }
        return (hitIDs[index], hitLabels[index])
    }

    static func projectedPoint(_ position: SIMD3<Float>, worldToClip: simd_float4x4,
        viewport: NSRect) -> NSPoint? {
        guard viewport.width.isFinite, viewport.height.isFinite, viewport.width > 0, viewport.height > 0 else { return nil }
        let clip = worldToClip * SIMD4<Float>(position, 1)
        guard clip.x.isFinite, clip.y.isFinite, clip.z.isFinite, clip.w.isFinite,
              clip.w > 0, clip.z >= -clip.w, clip.z <= clip.w else { return nil }
        return NSPoint(x: viewport.minX + CGFloat(clip.x / clip.w + 1) * viewport.width / 2,
                       y: viewport.minY + CGFloat(clip.y / clip.w + 1) * viewport.height / 2)
    }
}

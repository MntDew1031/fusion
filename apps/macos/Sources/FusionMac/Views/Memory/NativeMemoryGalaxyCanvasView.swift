import SwiftUI

struct NativeMemoryGalaxyCanvasView: View {
    let store: NativeMemoryGalaxyStore
    var onSelectNode: ((String) -> Void)? = nil
    @Environment(\.self) private var environment
    @State private var size: CGSize = .zero
    @State private var panStart: (x: Double, y: Double)?
    @State private var magnifyStart: Double?

    var body: some View {
        let zoomPercentage = Int(store.camera.zoom * 100)
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button("Pan left", systemImage: "arrow.left") { store.camera.offsetX -= 60 }.help("Pan left")
                Button("Pan right", systemImage: "arrow.right") { store.camera.offsetX += 60 }.help("Pan right")
                Button("Pan up", systemImage: "arrow.up") { store.camera.offsetY -= 60 }.help("Pan up")
                Button("Pan down", systemImage: "arrow.down") { store.camera.offsetY += 60 }.help("Pan down")
                Divider().frame(height: 16)
                Button("Zoom out", systemImage: "minus.magnifyingglass") { store.camera.setZoom(store.camera.zoom / 1.25) }
                    .keyboardShortcut("-", modifiers: .command).help("Zoom out")
                Text("\(zoomPercentage)%")
                    .font(.caption.monospacedDigit()).frame(width: 42)
                    .accessibilityLabel(Text(verbatim: "Zoom \(zoomPercentage) percent"))
                Button("Zoom in", systemImage: "plus.magnifyingglass") { store.camera.setZoom(store.camera.zoom * 1.25) }
                    .keyboardShortcut("+", modifiers: .command).help("Zoom in")
                Button("Fit", systemImage: "arrow.up.left.and.arrow.down.right") { store.camera.fit(store.layout, size: size) }
                    .help("Fit graph")
                Button("Reset", systemImage: "arrow.counterclockwise") { store.camera = .init() }
                    .help("Reset viewport")
                Spacer(minLength: 0)
            }
            .labelStyle(.iconOnly).controlSize(.small).padding(8)
            GeometryReader { geometry in
                Canvas { context, canvasSize in
                    let nodes = store.visibleNodes
                    let points = Dictionary(nodes.compactMap { node -> (Data, CGPoint)? in
                        let id = Data(node.id.utf8)
                        guard let position = store.layout.positions[id] else { return nil }
                        return (id, store.camera.screen(position, size: canvasSize))
                    }, uniquingKeysWith: { first, _ in first })
                    let referenceColor = Spectrum.info.opacity(0.7).resolve(in: environment).cgColor
                    let hierarchyColor = Spectrum.edge.opacity(0.45).resolve(in: environment).cgColor
                    let noteColor = Spectrum.info.resolve(in: environment).cgColor
                    let folderColor = Spectrum.accent.resolve(in: environment).cgColor
                    let selectedColor = Spectrum.warning.resolve(in: environment).cgColor
                    // Draw independent segments directly; compound crossings and per-edge display items are costly.
                    context.withCGContext { graphics in
                        graphics.setShouldAntialias(store.camera.zoom >= 0.7)
                        var previousReference: Bool?
                        for edge in store.visibleEdges {
                            let reference = edge.kind == .reference
                            guard (reference ? store.showReferences : store.showHierarchy),
                                  let from = points[Data(edge.source.utf8)],
                                  let to = points[Data(edge.target.utf8)] else { continue }
                            if previousReference != reference {
                                graphics.setStrokeColor(reference ? referenceColor : hierarchyColor)
                                graphics.setLineWidth(reference ? 1.5 : 1)
                                // Dense overview dashes add raster work without useful detail.
                                graphics.setLineDash(phase: 0, lengths: reference && store.camera.zoom >= 0.7 ? [4, 3] : [])
                                previousReference = reference
                            }
                            graphics.move(to: from); graphics.addLine(to: to)
                            graphics.strokePath()
                        }
                        graphics.setShouldAntialias(true)
                        graphics.setLineDash(phase: 0, lengths: [])
                        for node in nodes {
                            guard let point = points[Data(node.id.utf8)],
                                  point.x.isFinite, point.y.isFinite,
                                  point.x >= -100, point.x <= canvasSize.width + 100,
                                  point.y >= -30, point.y <= canvasSize.height + 30 else { continue }
                            let radius = store.camera.nodeRadius(isNote: node.kind == .note)
                            let rect = CGRect(x: point.x - radius, y: point.y - radius,
                                              width: radius * 2, height: radius * 2)
                            graphics.setFillColor(node.kind == .note ? noteColor : folderColor)
                            graphics.fillEllipse(in: rect)
                            if store.isSelected(node.id) {
                                graphics.setStrokeColor(selectedColor); graphics.setLineWidth(2)
                                graphics.strokeEllipse(in: rect.insetBy(dx: -5, dy: -5))
                            }
                        }
                    }
                    for node in nodes {
                        guard let point = points[Data(node.id.utf8)],
                              point.x.isFinite, point.y.isFinite,
                              point.x >= -100, point.x <= canvasSize.width + 100,
                              point.y >= -30, point.y <= canvasSize.height + 30 else { continue }
                        let radius = store.camera.nodeRadius(isNote: node.kind == .note)
                        if store.showLabels && (nodes.count <= 500 || store.camera.zoom >= 0.7 || store.isSelected(node.id) || !node.path.contains("/")) {
                            context.draw(Text(verbatim: node.label).font(.caption2).foregroundColor(Spectrum.text),
                                         at: CGPoint(x: point.x, y: point.y + radius + 9))
                        }
                    }
                }
                .background(Spectrum.canvas)
                .accessibilityLabel("Memory Galaxy graph; use the adjacent list to navigate all notes and folders")
                .accessibilityAddTraits(.isImage)
                .onAppear { size = geometry.size; store.camera.fit(store.layout, size: geometry.size) }
                .onChange(of: geometry.size) { _, newValue in
                    size = newValue
                    store.camera.fit(store.layout, size: newValue)
                }
                .onChange(of: store.result?.snapshotId) { _, _ in store.camera.fit(store.layout, size: geometry.size) }
                .onChange(of: store.selectedWireID) { _, _ in
                    guard let id = store.selectedID, let point = store.layout.positions[Data(id.utf8)] else { return }
                    let projected = store.camera.screen(point, size: geometry.size)
                    guard !CGRect(origin: .zero, size: geometry.size).insetBy(dx: 20, dy: 20).contains(projected) else { return }
                    store.camera.offsetX = -point.x * store.camera.zoom
                    store.camera.offsetY = -point.y * store.camera.zoom
                }
                .simultaneousGesture(DragGesture(minimumDistance: 3)
                    .onChanged { value in
                        if panStart == nil { panStart = (store.camera.offsetX, store.camera.offsetY) }
                        store.camera.offsetX = (panStart?.x ?? 0) + value.translation.width
                        store.camera.offsetY = (panStart?.y ?? 0) + value.translation.height
                    }
                    .onEnded { _ in panStart = nil })
                .simultaneousGesture(MagnifyGesture()
                    .onChanged { value in
                        if magnifyStart == nil { magnifyStart = store.camera.zoom }
                        store.camera.setZoom((magnifyStart ?? 1) * Double(value.magnification))
                    }
                    .onEnded { _ in magnifyStart = nil })
                .simultaneousGesture(SpatialTapGesture().onEnded { value in
                    let world = store.camera.world(value.location, size: geometry.size)
                    let threshold = 16 / store.camera.zoom
                    let hit = store.visibleNodes.compactMap { node -> (String, Double)? in
                        guard let point = store.layout.positions[Data(node.id.utf8)] else { return nil }
                        let distance = hypot(world.x - point.x, world.y - point.y)
                        return distance <= threshold ? (node.id, distance) : nil
                    }.min { $0.1 < $1.1 }
                    if let hit {
                        if let onSelectNode { onSelectNode(hit.0) } else { store.select(hit.0) }
                    }
                })
            }
        }
    }
}

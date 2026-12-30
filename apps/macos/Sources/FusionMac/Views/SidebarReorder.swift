import AppKit
import SwiftUI

enum SidebarItem: Hashable {
    case project(String), chat(UUID)
}

/// One drag in the sidebar. An item moves only within its own list: Projects
/// among Projects, and a chat inside its Project, Pinned or Chats.
@Observable @MainActor
final class SidebarReorder {
    static let space = "sidebar.rows"

    struct Landing: Equatable {
        let target: SidebarItem
        let after: Bool
        let line: CGRect
    }

    private(set) var dragging: SidebarItem?
    private(set) var landing: Landing?
    @ObservationIgnored fileprivate var frames: [SidebarItem: CGRect] = [:]
    @ObservationIgnored fileprivate weak var scrollProbe: NSView?

    func update(_ item: SidebarItem, among siblings: [SidebarItem], to point: CGPoint) {
        dragging = item
        let next = Self.landing(for: item, at: point, rows: siblings.compactMap { id in frames[id].map { (id, $0) } })
        if next != landing { landing = next }
        if let event = NSApp.currentEvent, event.type == .leftMouseDragged { scrollProbe?.autoscroll(with: event) }
    }

    func finish() -> Landing? {
        defer { cancel() }
        return landing
    }

    func cancel() {
        if dragging != nil { dragging = nil }
        if landing != nil { landing = nil }
    }

    /// Nothing lands when the item would stay where it is, or when the pointer
    /// has clearly left its list. Letting go there cancels the drag.
    static func landing(for item: SidebarItem, at point: CGPoint, rows: [(SidebarItem, CGRect)]) -> Landing? {
        let slack = Spectrum.Metric.sidebarRow
        guard let own = rows.firstIndex(where: { $0.0 == item }), let first = rows.first?.1, let last = rows.last?.1,
              (first.minY - slack...last.maxY + slack).contains(point.y),
              (first.minX - slack * 2...first.maxX + slack * 2).contains(point.x) else { return nil }
        let above = rows.prefix { $0.1.midY < point.y }.count
        guard above != own, above != own + 1 else { return nil }
        let (target, frame) = rows[max(above - 1, 0)]
        return Landing(target: target, after: above > 0,
                       line: CGRect(x: frame.minX, y: above > 0 ? frame.maxY : frame.minY, width: frame.width, height: 0))
    }
}

struct SidebarLandingLine: View {
    let reorder: SidebarReorder

    var body: some View {
        if let line = reorder.landing?.line {
            HStack(spacing: 0) {
                Circle().strokeBorder(Spectrum.accent, lineWidth: 2).frame(width: 8, height: 8)
                Capsule().fill(Spectrum.accent).frame(height: 2)
            }
            .frame(width: line.width, height: 8)
            .offset(x: line.minX, y: line.minY - 4)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Lets a drag near the edge scroll the list it is in.
struct SidebarScrollProbe: NSViewRepresentable {
    let reorder: SidebarReorder

    func makeNSView(context: Context) -> ProbeView { ProbeView() }
    func updateNSView(_ view: ProbeView, context: Context) { reorder.scrollProbe = view }

    final class ProbeView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

extension View {
    /// Reports where an item is, and fades it while it is being dragged.
    func sidebarReorderFrame(_ item: SidebarItem, in reorder: SidebarReorder) -> some View {
        modifier(SidebarReorderFrame(item: item, reorder: reorder))
    }

    func sidebarReorderHandle(_ item: SidebarItem, among siblings: [SidebarItem], in reorder: SidebarReorder,
                              click: ((Bool) -> Void)? = nil,
                              move: @escaping (SidebarReorder.Landing) -> Void) -> some View {
        modifier(SidebarReorderHandle(item: item, siblings: siblings, reorder: reorder,
                                      click: click, move: move))
    }
}

private struct SidebarReorderFrame: ViewModifier {
    let item: SidebarItem
    let reorder: SidebarReorder
    @Environment(\.fusionReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(reorder.dragging == item ? 0.45 : 1)
            .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: reorder.dragging == item)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(SidebarReorder.space)) } action: {
                reorder.frames[item] = $0
            }
            .onDisappear { reorder.frames[item] = nil }
    }
}

private struct SidebarReorderHandle: ViewModifier {
    let item: SidebarItem
    let siblings: [SidebarItem]
    let reorder: SidebarReorder
    let click: ((Bool) -> Void)?
    let move: (SidebarReorder.Landing) -> Void
    @GestureState private var isActive = false
    @State private var lastClick: (time: Date, point: CGPoint)?
    private let movementThreshold: CGFloat = 5

    private var drag: some Gesture {
        DragGesture(minimumDistance: click == nil ? movementThreshold : 0,
                    coordinateSpace: .named(SidebarReorder.space))
            .updating($isActive) { _, active, _ in active = true }
            .onChanged { value in
                guard siblings.count > 1,
                      reorder.dragging == item || movedPastThreshold(value.translation) else { return }
                lastClick = nil
                reorder.update(item, among: siblings, to: value.location)
            }
            .onEnded { value in
                if reorder.dragging == item {
                    reorder.update(item, among: siblings, to: value.location)
                    if let landing = reorder.finish() { move(landing) }
                } else if let click, !movedPastThreshold(value.translation) {
                    let previous = lastClick
                    let isDoubleClick = previous.map {
                        value.time.timeIntervalSince($0.time) <= NSEvent.doubleClickInterval &&
                            !movedPastThreshold(CGSize(width: value.location.x - $0.point.x,
                                                       height: value.location.y - $0.point.y))
                    } ?? false
                    lastClick = isDoubleClick ? nil : (value.time, value.location)
                    click(isDoubleClick)
                }
            }
    }

    private func movedPastThreshold(_ movement: CGSize) -> Bool {
        hypot(movement.width, movement.height) >= movementThreshold
    }

    func body(content: Content) -> some View {
        // Chat rows use the same mouse gesture for clicks and drags so neither
        // competes with the other. Their Button still handles keyboard focus.
        content
            .highPriorityGesture(drag, including: click != nil || siblings.count > 1 ? .all : .subviews)
            .onChange(of: isActive) { _, active in
                if !active, reorder.dragging == item { reorder.cancel() }
            }
    }
}

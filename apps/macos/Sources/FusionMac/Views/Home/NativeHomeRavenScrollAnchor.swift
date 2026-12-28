import AppKit
import SwiftUI

/// Keeps the same visible message at the same viewport position across a Home visit.
@MainActor
final class NativeHomeRavenScrollAnchor {
    private struct Position {
        let messageID: String
        let distanceFromTop: CGFloat
    }

    private let rows = NSMapTable<NSString, NSView>.strongToWeakObjects()
    private var position: Position?
    private var pendingRestore: Task<Void, Never>?

    func register(_ view: NSView, messageID: String) {
        rows.setObject(view, forKey: messageID as NSString)
    }

    func capture() {
        discard()
        let candidates = rows.keyEnumerator().allObjects.compactMap { key -> Position? in
            guard let key = key as? NSString, let row = rows.object(forKey: key),
                  let scroll = row.enclosingScrollView, row.window != nil else { return nil }
            let clip = scroll.contentView
            let rect = row.convert(row.bounds, to: clip)
            guard !rect.isEmpty, clip.bounds.intersects(rect) else { return nil }
            return Position(messageID: key as String, distanceFromTop: Self.distance(rect, in: clip))
        }
        position = candidates.min { abs($0.distanceFromTop) < abs($1.distanceFromTop) }
    }

    func restore() {
        guard position != nil else { return }
        restorePosition()
        pendingRestore = Task { @MainActor [weak self] in
            // Enabling the composer and laying out the lazy transcript can move its measured origin.
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.restorePosition()
            self.position = nil
            self.pendingRestore = nil
        }
    }

    func discard() {
        pendingRestore?.cancel()
        pendingRestore = nil
        position = nil
    }

    private func restorePosition() {
        guard let position, let row = rows.object(forKey: position.messageID as NSString),
              let scroll = row.enclosingScrollView, let window = row.window else { return }
        window.contentView?.layoutSubtreeIfNeeded()
        let clip = scroll.contentView
        let rect = row.convert(row.bounds, to: clip)
        let shift = Self.distance(rect, in: clip) - position.distanceFromTop
        guard abs(shift) >= 0.25 else { return }
        let origin = clip.bounds.origin
        clip.scroll(to: NSPoint(x: origin.x, y: origin.y + (clip.isFlipped ? shift : -shift)))
        scroll.reflectScrolledClipView(clip)
    }

    private static func distance(_ rect: NSRect, in clip: NSClipView) -> CGFloat {
        clip.isFlipped ? rect.minY - clip.bounds.minY : clip.bounds.maxY - rect.maxY
    }
}

private struct NativeHomeRavenScrollAnchorKey: EnvironmentKey {
    static let defaultValue: NativeHomeRavenScrollAnchor? = nil
}

extension EnvironmentValues {
    var homeRavenScrollAnchor: NativeHomeRavenScrollAnchor? {
        get { self[NativeHomeRavenScrollAnchorKey.self] }
        set { self[NativeHomeRavenScrollAnchorKey.self] = newValue }
    }
}

struct NativeHomeRavenScrollMarker: NSViewRepresentable {
    let anchor: NativeHomeRavenScrollAnchor
    let messageID: String

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        anchor.register(view, messageID: messageID)
    }
}

import AppKit
import SwiftUI

/// SwiftUI 5 does not expose a macOS scroll phase. This inert overlay observes
/// only transcript-scoped user input and never consumes it. Admission happens
/// in the local event monitor, before AppKit dispatches the event, so a queued
/// programmatic scroll cannot override a newly admitted manual gesture.
struct ChatScrollIntentMonitor: NSViewRepresentable {
    let isNearLatest: Bool
    var readIsNearLatest: (() -> Bool)? = nil
    let onUserScrollBegan: () -> Void
    let onUserScrollEnded: () -> Void
    let onScrollPositionChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            isNearLatest: isNearLatest,
            readIsNearLatest: readIsNearLatest,
            onUserScrollBegan: onUserScrollBegan,
            onUserScrollEnded: onUserScrollEnded,
            onScrollPositionChanged: onScrollPositionChanged
        )
    }

    func makeNSView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.setAccessibilityElement(false)
        context.coordinator.attach(view)
        return view
    }

    func updateNSView(_ view: MarkerView, context: Context) {
        context.coordinator.isNearLatest = isNearLatest
        context.coordinator.readIsNearLatest = readIsNearLatest
        context.coordinator.onUserScrollBegan = onUserScrollBegan
        context.coordinator.onUserScrollEnded = onUserScrollEnded
        context.coordinator.onScrollPositionChanged = onScrollPositionChanged
        context.coordinator.scheduleScrollViewBinding()
    }

    static func dismantleNSView(_ view: MarkerView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class MarkerView: NSView {
        var windowDidChange: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            windowDidChange?()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    final class Coordinator {
        var isNearLatest: Bool
        var readIsNearLatest: (() -> Bool)?
        var onUserScrollBegan: () -> Void
        var onUserScrollEnded: () -> Void
        var onScrollPositionChanged: (Bool) -> Void

        private weak var view: MarkerView?
        private weak var transcriptScrollView: NSScrollView?
        private var monitor: Any?
        private var boundsObserver: Any?
        private var endWorkItem: DispatchWorkItem?
        private var positionWorkItem: DispatchWorkItem?
        private var bindingScheduled = false
        private var isTrackingScrollbar = false
        // updateNSView refreshes isNearLatest from SwiftUI geometry. Keep the
        // native report history separate so disagreement cannot rearm a loop.
        private var lastReportedNearLatest: Bool?

        init(
            isNearLatest: Bool,
            readIsNearLatest: (() -> Bool)? = nil,
            onUserScrollBegan: @escaping () -> Void,
            onUserScrollEnded: @escaping () -> Void,
            onScrollPositionChanged: @escaping (Bool) -> Void
        ) {
            self.isNearLatest = isNearLatest
            self.readIsNearLatest = readIsNearLatest
            self.onUserScrollBegan = onUserScrollBegan
            self.onUserScrollEnded = onUserScrollEnded
            self.onScrollPositionChanged = onScrollPositionChanged
        }

        func attach(_ view: MarkerView) {
            self.view = view
            view.windowDidChange = { [weak self] in self?.scheduleScrollViewBinding() }
            let mask: NSEvent.EventTypeMask = [
                .scrollWheel, .keyDown, .leftMouseDown, .leftMouseDragged, .leftMouseUp,
            ]
            monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                self?.handle(event)
                return event
            }
            scheduleScrollViewBinding()
        }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            endWorkItem?.cancel()
            endWorkItem = nil
            positionWorkItem?.cancel()
            positionWorkItem = nil
            bindingScheduled = false
            removeBoundsObserver()
            isTrackingScrollbar = false
            view?.windowDidChange = nil
            view = nil
        }

        func scheduleScrollViewBinding() {
            guard !bindingScheduled else { return }
            bindingScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.bindingScheduled = false
                self.bindTranscriptScrollViewIfNeeded()
            }
        }

        /// Internal for the AppKit boundary regression; normal callers use the
        /// scheduled binding after the representable enters its window.
        func bindTranscriptScrollViewIfNeeded() {
            guard let view else {
                removeBoundsObserver()
                return
            }
            guard let scrollView = findTranscriptScrollView(for: view) else {
                removeBoundsObserver()
                return
            }
            guard transcriptScrollView !== scrollView else { return }
            removeBoundsObserver()
            transcriptScrollView = scrollView
            scrollView.contentView.postsBoundsChangedNotifications = true
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                self?.schedulePositionReport()
            }
            schedulePositionReport()
        }

        /// Internal for deterministic AppKit tests; production delivery is
        /// coalesced onto the next main-loop turn after the clip view updates.
        func reportBoundScrollPosition() {
            guard let scrollView = transcriptScrollView,
                  scrollView.hasVerticalScroller,
                  let verticalScroller = scrollView.verticalScroller,
                  let documentView = scrollView.documentView else {
                removeBoundsObserver()
                scheduleScrollViewBinding()
                return
            }
            let isNear = ChatScrollPositionMetrics.isNearLatest(
                verticalScrollerValue: Double(verticalScroller.floatValue),
                documentHeight: documentView.frame.height,
                viewportHeight: scrollView.contentView.bounds.height
            )
            guard lastReportedNearLatest != isNear else { return }
            lastReportedNearLatest = isNear
            isNearLatest = isNear
            onScrollPositionChanged(isNear)
        }

        private func handle(_ event: NSEvent) {
            guard let view, let window = view.window, event.window === window else { return }
            switch event.type {
            case .scrollWheel:
                guard containsPointer(event, in: view) else { return }
                admit(
                    ChatScrollInputClassifier.wheel(
                        horizontal: event.scrollingDeltaX,
                        vertical: event.scrollingDeltaY
                    ),
                    settleAfter: 0.14
                )

            case .keyDown:
                guard keyboardTargetsTranscript(in: view, window: window) else { return }
                admit(
                    ChatScrollInputClassifier.keyboard(
                        keyCode: event.keyCode,
                        shift: event.modifierFlags.contains(.shift),
                        command: event.modifierFlags.contains(.command)
                    ),
                    settleAfter: 0.08
                )

            case .leftMouseDown:
                guard containsPointer(event, in: view),
                      let part = scrollbarPart(at: event, in: window) else { return }
                let intent = ChatScrollInputClassifier.scrollbar(part)
                guard ChatScrollInputClassifier.shouldBegin(intent, isNearLatest: readIsNearLatest?() ?? isNearLatest) else {
                    return
                }
                isTrackingScrollbar = true
                beginGesture()

            case .leftMouseDragged:
                // Mouse-down admission already invalidated queued scrolls.
                break

            case .leftMouseUp:
                guard isTrackingScrollbar else { return }
                isTrackingScrollbar = false
                scheduleEnd(after: 0.05)

            default:
                break
            }
        }

        private func admit(_ intent: ChatScrollInputIntent, settleAfter delay: TimeInterval) {
            guard ChatScrollInputClassifier.shouldBegin(intent, isNearLatest: readIsNearLatest?() ?? isNearLatest) else {
                return
            }
            beginGesture()
            scheduleEnd(after: delay)
        }

        private func beginGesture() {
            endWorkItem?.cancel()
            endWorkItem = nil
            onUserScrollBegan()
        }

        private func scheduleEnd(after delay: TimeInterval) {
            endWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.endWorkItem = nil
                self.onUserScrollEnded()
            }
            endWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }

        private func schedulePositionReport() {
            positionWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.positionWorkItem = nil
                self.reportBoundScrollPosition()
            }
            positionWorkItem = item
            DispatchQueue.main.async(execute: item)
        }

        private func removeBoundsObserver() {
            if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
            boundsObserver = nil
            transcriptScrollView = nil
            lastReportedNearLatest = nil
        }

        private func findTranscriptScrollView(for marker: MarkerView) -> NSScrollView? {
            guard let contentView = marker.window?.contentView else { return nil }
            let markerRect = marker.convert(marker.bounds, to: contentView)
            let markerArea = markerRect.width * markerRect.height
            guard markerArea > 0 else { return nil }

            var best: (view: NSScrollView, area: CGFloat, depth: Int)?
            var pending = contentView.subviews.map { ($0, 1) }
            while let (candidate, depth) = pending.popLast() {
                pending.append(contentsOf: candidate.subviews.map { ($0, depth + 1) })
                guard let scrollView = candidate as? NSScrollView,
                      scrollView.hasVerticalScroller,
                      scrollView.verticalScroller != nil else { continue }
                let frame = scrollView.convert(scrollView.bounds, to: contentView)
                let intersection = markerRect.intersection(frame)
                guard !intersection.isNull else { continue }
                let area = intersection.width * intersection.height
                guard area / markerArea >= 0.5 else { continue }
                if best == nil || area > best!.area + 0.5 ||
                    (abs(area - best!.area) <= 0.5 && depth > best!.depth) {
                    // The transcript is vertical and nested inside the
                    // window-wide horizontal pane canvas. Prefer the deepest
                    // equal-area vertical candidate; small horizontal code
                    // scrollers fail both the vertical and coverage gates.
                    best = (scrollView, area, depth)
                }
            }
            return best?.view
        }

        private func containsPointer(_ event: NSEvent, in view: MarkerView) -> Bool {
            view.bounds.contains(view.convert(event.locationInWindow, from: nil))
        }

        private func keyboardTargetsTranscript(in view: MarkerView, window: NSWindow) -> Bool {
            guard !(window.firstResponder is NSText),
                  let responderView = window.firstResponder as? NSView,
                  responderView.window === window else { return false }
            let responderBounds = view.convert(responderView.bounds, from: responderView)
            return responderBounds.intersects(view.bounds)
        }

        private func scrollbarPart(at event: NSEvent, in window: NSWindow) -> ChatScrollbarInputPart? {
            guard let contentView = window.contentView else { return nil }
            let point = contentView.convert(event.locationInWindow, from: nil)
            var candidate: NSView? = contentView.hitTest(point)
            while let current = candidate {
                if let scroller = current as? NSScroller {
                    guard scroller.frame.height > scroller.frame.width else { return nil }
                    switch scroller.testPart(scroller.convert(event.locationInWindow, from: nil)) {
                    case .decrementLine, .decrementPage:
                        return .decrement
                    case .incrementLine, .incrementPage:
                        return .increment
                    case .knob:
                        return .knob
                    default:
                        return nil
                    }
                }
                candidate = current.superview
            }
            return nil
        }

        deinit { detach() }
    }
}

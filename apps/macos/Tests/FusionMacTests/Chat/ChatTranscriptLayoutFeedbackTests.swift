import AppKit
import Observation
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class ChatTranscriptLayoutFeedbackTests: XCTestCase {
    func testUnchangedNativeScrollPositionDoesNotRepublishAcrossHostedUpdates() async throws {
        let probe = PositionReportProbe()
        let input = HostedPositionInput()
        let host = NSHostingView(rootView: TranscriptFeedbackHarness(input: input, probe: probe))
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 520)

        let window = NSWindow(
            contentRect: host.bounds,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.orderOut(nil) }

        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        let transcript = try XCTUnwrap(findVerticalScrollView(in: host))
        let initialNativePosition = try XCTUnwrap(probe.values.last)

        // Force SwiftUI's geometry input to disagree with the retained native
        // result. updateNSView must not rearm an identical native callback.
        input.presentedNearLatest = !initialNativePosition
        input.revision += 1
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(40))
        let countAfterBinding = probe.count

        for _ in 0..<12 {
            NotificationCenter.default.post(
                name: NSView.boundsDidChangeNotification,
                object: transcript.contentView
            )
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertLessThanOrEqual(
            probe.count - countAfterBinding,
            1,
            "An unchanged clip-view position must not republish state on every bounds notification"
        )
    }

    func testHostedNativeScrollPositionPublishesInitialAndRealTransitions() async throws {
        let probe = PositionReportProbe()
        let input = HostedPositionInput()
        let host = NSHostingView(rootView: TranscriptFeedbackHarness(input: input, probe: probe))
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 320)

        let window = NSWindow(
            contentRect: host.bounds,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.orderOut(nil) }

        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        let transcript = try XCTUnwrap(findVerticalScrollView(in: host))
        XCTAssertEqual(probe.values.last, false, "Binding must publish the initial away position")
        let initialCount = probe.count

        scrollToBottom(transcript)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(probe.values.last, true)

        transcript.contentView.scroll(to: .zero)
        transcript.reflectScrolledClipView(transcript.contentView)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(Array(probe.values.dropFirst(initialCount)), [true, false])
    }

    private func findVerticalScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.hasVerticalScroller {
            return scroll
        }
        for child in view.subviews {
            if let match = findVerticalScrollView(in: child) { return match }
        }
        return nil
    }

    private func scrollToBottom(_ scrollView: NSScrollView) {
        let documentHeight = scrollView.documentView?.frame.height ?? 0
        let bottom = max(0, documentHeight - scrollView.contentView.bounds.height)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: bottom))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }
}

@MainActor
private final class PositionReportProbe {
    var values: [Bool] = []
    var count: Int { values.count }
}

@MainActor
@Observable
private final class HostedPositionInput {
    var presentedNearLatest = false
    var revision = 0
}

private struct TranscriptFeedbackHarness: View {
    let input: HostedPositionInput
    let probe: PositionReportProbe
    @State private var followController = ChatTranscriptFollowController()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading) {
                ForEach(0..<80, id: \.self) { index in
                    Text("Transcript row \(index)")
                }
            }
            .padding(24)
        }
        .overlay {
            ChatScrollIntentMonitor(
                isNearLatest: input.presentedNearLatest,
                onUserScrollBegan: {},
                onUserScrollEnded: {},
                onScrollPositionChanged: { isNearLatest in
                    probe.values.append(isNearLatest)
                    followController.observePhysicalScrollPosition(isNearLatest: isNearLatest)
                }
            )
            .allowsHitTesting(false)
        }
        .overlay(alignment: .topLeading) {
            Text(String(input.revision)).hidden().accessibilityHidden(true)
        }
    }
}

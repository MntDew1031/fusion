import AppKit
import Observation
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class ChatLongTranscriptResponsivenessTests: XCTestCase {
    func testScrollSchedulerCoalescesBurstToLatestRequest() async throws {
        let scheduler = ChatLatestScrollScheduler()
        let ownerObject = LongTranscriptOwner()
        let owner = ObjectIdentifier(ownerObject)
        scheduler.bind(to: owner)
        var delivered: [Int] = []

        for revision in 0..<1_000 {
            scheduler.schedule(for: owner) { delivered.append(revision) }
        }

        try await Task.sleep(for: .milliseconds(140))
        XCTAssertEqual(delivered, [999])
    }

    func testUserFenceCancelsPendingScrollAndExplicitReturnIsImmediate() async throws {
        let scheduler = ChatLatestScrollScheduler()
        let originalOwner = LongTranscriptOwner()
        let replacementOwner = LongTranscriptOwner()
        scheduler.bind(to: ObjectIdentifier(originalOwner))
        var delivered: [String] = []

        scheduler.schedule(for: ObjectIdentifier(originalOwner)) { delivered.append("stale stream") }
        scheduler.bind(to: ObjectIdentifier(replacementOwner))
        scheduler.schedule(for: ObjectIdentifier(originalOwner)) { delivered.append("wrong chat") }
        scheduler.schedule(for: ObjectIdentifier(replacementOwner), immediate: true) {
            delivered.append("explicit return")
        }

        XCTAssertEqual(delivered, ["explicit return"])
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertEqual(delivered, ["explicit return"])
    }

    func testHostedNearLimitTranscriptKeepsExactContentAndOneScrollPerBurst() async throws {
        let input = LongTranscriptInput()
        let probe = LongTranscriptProbe()
        let host = NSHostingView(rootView: LongTranscriptHarness(input: input, probe: probe))
        host.frame = NSRect(x: 0, y: 0, width: 720, height: 520)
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
        let initialContentWasObserved = try await waitUntil {
            probe.didAppear && probe.observedRevision == 0 && probe.presentedSource.isEmpty
        }
        XCTAssertTrue(initialContentWasObserved)
        let initialScrollWasDelivered = try await waitUntil { probe.scrollDeliveries >= 1 }
        XCTAssertTrue(initialScrollWasDelivered)
        let chunk = String(repeating: "Exact streamed Unicode 👋 layout. ", count: 5) + "\n"
        for batch in 0..<3 {
            let deliveriesBeforeBatch = probe.scrollDeliveries
            let expectedRevision = (batch + 1) * 24
            for offset in 1...24 {
                input.source.append(chunk)
                input.revision = batch * 24 + offset
                host.layoutSubtreeIfNeeded()
            }
            let finalRevisionWasObserved = try await waitUntil {
                probe.observedRevision == expectedRevision && probe.presentedSource == input.source
            }
            XCTAssertTrue(finalRevisionWasObserved)
            let scrollWasDelivered = try await waitUntil {
                probe.scrollDeliveries >= deliveriesBeforeBatch + 1
            }
            XCTAssertTrue(scrollWasDelivered)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(
                probe.scrollDeliveries,
                deliveriesBeforeBatch + 1,
                "Each main-actor burst must perform only its final anchor layout"
            )
        }

        XCTAssertEqual(probe.presentedSource, input.source)
        XCTAssertEqual(input.source, String(repeating: chunk, count: 72))
        XCTAssertGreaterThan(input.source.utf8.count, 12 * 1_024)
        XCTAssertLessThanOrEqual(input.source.utf8.count, 16 * 1_024)
        XCTAssertGreaterThan(LongTranscriptHarness.completedMarkdown.utf8.count, 12 * 1_024)
        XCTAssertLessThanOrEqual(LongTranscriptHarness.completedMarkdown.utf8.count, 16 * 1_024)
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        _ condition: @MainActor () -> Bool
    ) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            guard clock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}

private final class LongTranscriptOwner {}

@MainActor
@Observable
private final class LongTranscriptInput {
    var source = ""
    var revision = 0
}

@MainActor
private final class LongTranscriptProbe {
    var presentedSource = ""
    var observedRevision = -1
    var scrollDeliveries = 0
    var didAppear = false
}

private struct LongTranscriptHarness: View {
    let input: LongTranscriptInput
    let probe: LongTranscriptProbe
    @State private var scheduler = ChatLatestScrollScheduler()
    private let latestAnchor = "long-transcript-latest"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ChatMessageContentView(
                            source: Self.completedMarkdown,
                            isStreaming: false
                        )
                    }
                    ChatMessageContentView(source: input.source, isStreaming: true)
                    Color.clear.frame(height: 1).id(latestAnchor)
                }
                .frame(maxWidth: 640, alignment: .leading)
                .padding(24)
            }
            .onChange(of: input.source, initial: true) { _, source in
                probe.presentedSource = source
            }
            .onChange(of: input.revision, initial: true) { _, _ in
                let owner = ObjectIdentifier(input)
                // Bind here as well as onAppear so either SwiftUI callback
                // order admits the initial follow request.
                scheduler.bind(to: owner)
                probe.observedRevision = input.revision
                scheduler.schedule(for: owner) {
                    probe.scrollDeliveries += 1
                    proxy.scrollTo(latestAnchor, anchor: .bottom)
                }
            }
            .onAppear {
                scheduler.bind(to: ObjectIdentifier(input))
                probe.didAppear = true
            }
            .onDisappear { scheduler.cancel() }
        }
    }

    fileprivate static let completedMarkdown = String(
        repeating: """
        ## Completed response section

        The retained answer contains **formatted Markdown**, `inline code`, and enough prose to exercise the completed-message layout before the next response streams.

        - stable transcript identity
        - selectable content
        - existing follow geometry

        """,
        count: 52
    )
}

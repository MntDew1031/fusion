import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class FusionMotionAndFocusTests: XCTestCase {
    override func tearDown() {
        FusionMotion.systemReduceMotionOverride = nil
        FusionKeyboardFocusMonitor.shared.recordPointerInput()
        super.tearDown()
    }

    func testDurationsStayWithin150To350Milliseconds() {
        let durations: [(String, TimeInterval)] = [
            ("feedback", FusionMotion.feedbackDuration),
            ("enter", FusionMotion.enterDuration),
            ("exit", FusionMotion.exitDuration),
            ("toastEnter", FusionMotion.toastEnterDuration),
            ("toastExit", FusionMotion.toastExitDuration),
            ("shake", FusionMotion.shakeDuration),
        ]
        for (name, value) in durations {
            XCTAssertGreaterThanOrEqual(value, 0.15, "\(name) must be >= 150 ms")
            XCTAssertLessThanOrEqual(value, 0.35, "\(name) must be <= 350 ms")
        }
        XCTAssertGreaterThan(FusionMotion.enterDuration, FusionMotion.exitDuration,
                             "Standard entrances must be slower than exits")
        XCTAssertGreaterThan(FusionMotion.toastEnterDuration, FusionMotion.toastExitDuration,
                             "Toasts and banners must arrive slower than they leave")
    }

    func testReduceMotionCollapsesAllAnimationsToNil() {
        XCTAssertNil(FusionMotion.animation(entering: true, reduceMotion: true))
        XCTAssertNil(FusionMotion.animation(entering: false, reduceMotion: true))
        XCTAssertNil(FusionMotion.toastAnimation(entering: true, reduceMotion: true))
        XCTAssertNil(FusionMotion.toastAnimation(entering: false, reduceMotion: true))
        XCTAssertNil(FusionMotion.feedbackAnimation(reduceMotion: true))
        XCTAssertNil(FusionMotion.spring(reduceMotion: true))

        XCTAssertNotNil(FusionMotion.animation(entering: true, reduceMotion: false))
        XCTAssertNotNil(FusionMotion.animation(entering: false, reduceMotion: false))
        XCTAssertNotNil(FusionMotion.toastAnimation(entering: true, reduceMotion: false))
        XCTAssertNotNil(FusionMotion.toastAnimation(entering: false, reduceMotion: false))
        XCTAssertNotNil(FusionMotion.feedbackAnimation(reduceMotion: false))
        XCTAssertNotNil(FusionMotion.spring(reduceMotion: false))
    }

    func testReduceMotionResolutionHonorsWorkspaceEnvironmentAndOverride() {
        XCTAssertFalse(FusionMotion.resolveReduceMotion(accessibility: false, disabled: false, workspace: false))
        XCTAssertTrue(FusionMotion.resolveReduceMotion(accessibility: true, disabled: false, workspace: false))
        XCTAssertTrue(FusionMotion.resolveReduceMotion(accessibility: false, disabled: true, workspace: false))
        XCTAssertTrue(FusionMotion.resolveReduceMotion(accessibility: false, disabled: false, workspace: true))

        FusionMotion.systemReduceMotionOverride = true
        var env = EnvironmentValues()
        env.fusionMotionDisabled = false
        XCTAssertTrue(env.fusionReduceMotion, "NSWorkspace Reduce Motion must enable fusionReduceMotion")

        FusionMotion.systemReduceMotionOverride = false
        env.fusionMotionDisabled = true
        XCTAssertTrue(env.fusionReduceMotion, "Explicit fusionMotionDisabled must enable fusionReduceMotion")

        env.fusionMotionDisabled = false
        XCTAssertEqual(env.fusionReduceMotion, env.accessibilityReduceMotion)
    }

    func testErrorShakeDecaysWithSmallerLastShakeAndZeroesUnderReduceMotion() {
        let keyframes = FusionErrorShakeEffect.keyframes
        XCTAssertEqual(keyframes.first, 0)
        XCTAssertEqual(keyframes.last, 0)

        let peaks = keyframes.filter { $0 != 0 }.map { abs($0) }
        XCTAssertGreaterThanOrEqual(peaks.count, 3)
        // Distinct oscillation amplitudes should monotonically decrease (8 -> 5 -> 2).
        let uniquePeaks = peaks.reduce(into: [CGFloat]()) { acc, val in
            if acc.last != val { acc.append(val) }
        }
        XCTAssertEqual(uniquePeaks, [8, 5, 2], "Error shake must decay with a smaller final shake")
        for index in 1..<uniquePeaks.count {
            XCTAssertLessThan(uniquePeaks[index], uniquePeaks[index - 1])
        }

        XCTAssertEqual(FusionErrorShakeEffect.offset(for: 0, reduceMotion: false), 0, accuracy: 0.0001)
        XCTAssertEqual(FusionErrorShakeEffect.offset(for: 1, reduceMotion: false), 0, accuracy: 0.0001)

        // Under Reduce Motion, shake offset is strictly zero across the entire curve.
        for step in 0...20 {
            let progress = CGFloat(step) / 20
            XCTAssertEqual(FusionErrorShakeEffect.offset(for: progress, reduceMotion: true), 0,
                           "Reduce Motion must suppress shake travel at progress \(progress)")
        }
    }

    func testKeyboardFocusMonitorHidesRingOnPointerAndShowsOnNavigationKeys() {
        let monitor = FusionKeyboardFocusMonitor.shared
        monitor.recordPointerInput()
        XCTAssertFalse(monitor.isKeyboardNavigationActive)

        monitor.recordKeyboardNavigation()
        XCTAssertTrue(monitor.isKeyboardNavigationActive)

        monitor.recordPointerInput()
        XCTAssertFalse(monitor.isKeyboardNavigationActive)

        XCTAssertTrue(FusionKeyboardFocusMonitor.isNavigationKeyEvent(keyCode: 48, modifiers: [])) // Tab
        XCTAssertFalse(FusionKeyboardFocusMonitor.isNavigationKeyEvent(keyCode: 53, modifiers: [])) // Escape dismisses
        XCTAssertTrue(FusionKeyboardFocusMonitor.isNavigationKeyEvent(keyCode: 125, modifiers: [])) // Down arrow
        XCTAssertTrue(FusionKeyboardFocusMonitor.isNavigationKeyEvent(keyCode: 0, modifiers: [.command])) // Cmd+A
        XCTAssertFalse(FusionKeyboardFocusMonitor.isNavigationKeyEvent(keyCode: 0, modifiers: [])) // Plain 'a'
    }

    func testMotionViewsRenderCleanlyUnderNormalAndReduceMotion() {
        _ = NSApplication.shared
        for reduced in [false, true] {
            let host = NSHostingView(rootView:
                VStack(spacing: 8) {
                    FusionIconSwapView(systemName: reduced ? "stop.fill" : "arrow.up", reduceMotion: reduced)
                    FusionIconSwapView(systemName: reduced ? "checkmark" : "doc.on.doc", reduceMotion: reduced)
                    ChatThinkingView(reasoning: "Checking edge cases.", isStreaming: true)
                    NativeDismissibleNoticeStrip(identity: "test-\(reduced)") {
                        Text("Synthetic banner")
                    }
                    Text("Shake target").fusionErrorShake(trigger: reduced ? 1 : 0)
                    Text("Arriving message").fusionMessageArrival(shouldAnimate: true)
                }
                .environment(\.fusionMotionDisabled, reduced)
                .frame(width: 320, height: 260)
            )
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.width, 0)
            XCTAssertGreaterThan(host.fittingSize.height, 0)
        }
    }

    func testComposerPrimaryActionDoesNotHardcodeBlackOrWhite() throws {
        let macOS = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(contentsOf: macOS.appendingPathComponent("Sources/FusionMac/Views/ChatPaneView.swift"),
                                encoding: .utf8)
        XCTAssertFalse(source.contains(".foregroundStyle(Color.black)"))
        XCTAssertFalse(source.contains(".background(Color.white, in: Circle())"))
        XCTAssertTrue(source.contains("Spectrum.primaryButtonText"))
        XCTAssertTrue(source.contains("Spectrum.primaryButton"))
    }
}

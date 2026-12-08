import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

/// Pure presentation and native rendering coverage; no service is launched.
@MainActor
final class NativeLanguageServiceControlTests: XCTestCase {
    typealias Control = NativeLanguageServiceControl
    typealias Phase = ProjectLanguageServiceCoordinator.Phase

    func testPresentationMatrixKeepsActionsAlignedWithLifecycle() {
        struct Case {
            let phase: Phase?
            let canEnable: Bool
            let canStop: Bool
            let expected: Control.Presentation
        }

        let cases: [Case] = [
            .init(phase: nil, canEnable: true, canStop: true,
                  expected: .init(status: "Swift · No Project", symbol: "curlybraces", tone: .secondary,
                                  action: nil, actionEnabled: false, detail: "Open a project to use Swift language services.", isInert: true)),
            .init(phase: .disabled, canEnable: true, canStop: false,
                  expected: .init(status: "Swift · Off", symbol: "curlybraces", tone: .secondary,
                                  action: .enable, actionEnabled: true, detail: nil, isInert: false)),
            .init(phase: .disabled, canEnable: false, canStop: true,
                  expected: .init(status: "Swift · Off", symbol: "curlybraces", tone: .secondary,
                                  action: .enable, actionEnabled: false, detail: nil, isInert: false)),
            .init(phase: .starting, canEnable: true, canStop: true,
                  expected: .init(status: "Swift · Starting", symbol: "hourglass", tone: .info,
                                  action: .stop, actionEnabled: true, detail: nil, isInert: false)),
            .init(phase: .starting, canEnable: false, canStop: false,
                  expected: .init(status: "Swift · Starting", symbol: "hourglass", tone: .info,
                                  action: .stop, actionEnabled: false, detail: nil, isInert: false)),
            .init(phase: .ready, canEnable: true, canStop: true,
                  expected: .init(status: "Swift · Ready", symbol: "checkmark.circle.fill", tone: .success,
                                  action: .stop, actionEnabled: true, detail: nil, isInert: false)),
            .init(phase: .stopping, canEnable: true, canStop: true,
                  expected: .init(status: "Swift · Stopping", symbol: "hourglass", tone: .warning,
                                  action: nil, actionEnabled: false, detail: "Cleanup is in progress.", isInert: false)),
            .init(phase: .unavailable, canEnable: true, canStop: true,
                  expected: .init(status: "Swift · Unavailable", symbol: "exclamationmark.triangle.fill", tone: .warning,
                                  action: .retry, actionEnabled: true, detail: nil, isInert: false)),
            .init(phase: .unavailable, canEnable: false, canStop: true,
                  expected: .init(status: "Swift · Unavailable", symbol: "exclamationmark.triangle.fill", tone: .warning,
                                  action: nil, actionEnabled: false, detail: "Actions are unavailable in the current workspace.", isInert: false)),
            .init(phase: .closed, canEnable: true, canStop: true,
                  expected: .init(status: "Swift · Closed", symbol: "curlybraces", tone: .secondary,
                                  action: nil, actionEnabled: false,
                                  detail: "Swift language services are unavailable for this closed project.", isInert: true))
        ]

        for item in cases {
            XCTAssertEqual(Control.presentation(phase: item.phase, canEnable: item.canEnable, canStop: item.canStop),
                           item.expected, "Unexpected presentation for \(String(describing: item.phase))")
        }
        XCTAssertEqual(Control.Action.enable.title, "Enable Swift Language Services")
        XCTAssertEqual(Control.Action.retry.title, "Retry Swift Language Services")
        XCTAssertEqual(Control.Action.stop.title, "Turn Off Swift Language Services")
    }

    func testControlRendersAtNarrowDarkAndWideLightDesktopWidths() async throws {
        _ = NSApplication.shared
        for (name, width, scheme, phase) in [
            ("narrow-dark", 220.0, ColorScheme.dark, Phase.unavailable),
            ("wide-light", 520.0, ColorScheme.light, Phase.ready)
        ] {
            var enableCalls = 0, stopCalls = 0
            let view = HStack {
                Spacer(minLength: 0)
                NativeLanguageServiceControl(phase: phase, canEnable: true, canStop: true,
                                             onEnable: { enableCalls += 1 }, onStop: { stopCalls += 1 })
            }
            .padding(.horizontal, 10)
            .background(Spectrum.raised)
            .environment(\.colorScheme, scheme)
            .frame(width: width, height: 25)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 25),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.frame = NSRect(x: 0, y: 0, width: width, height: 25)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, width, accuracy: 1)
            XCTAssertEqual(host.fittingSize.height, 25, accuracy: 1)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: "/private/tmp/fusion-language-control-\(name).png"), options: .atomic)
            XCTAssertGreaterThan(data.count, 0)
            XCTAssertEqual(enableCalls, 0, "Rendering must not enable the service")
            XCTAssertEqual(stopCalls, 0, "Rendering must not stop the service")
        }
    }
}

#if DEBUG && !FUSION_RELEASE_BUILD
import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeMacPeerFirstPairVisualTests: XCTestCase {
    func testLinkedMacsPairingStatesOffscreen() throws {
        guard let output = ProcessInfo.processInfo.environment["FUSION_MAC_PAIR_CAPTURES"],
              DisposableTestRoot.isCapturePath(output, prefix: "fusion-mac-pair-") else {
            throw XCTSkip("Set FUSION_MAC_PAIR_CAPTURES to a private capture directory.")
        }
        let steps: [(String, NativeMacPeerFirstPair.State, String?, String)] = [
            ("01-create", .idle, nil, ""),
            ("02-code-created", .waiting, "6TF38MX2", ""),
            ("03-enter-code", .idle, nil, "6TF3 8MX2"),
            ("04-compare-words", .compare(["mint", "river", "stone"]), nil, ""),
            ("05-waiting", .approved, nil, ""),
            ("06-paired", .paired, nil, ""),
            ("07-not-found", .failed(.notFound), nil, ""),
            ("08-wrong-code", .failed(.wrongCode), nil, ""),
            ("09-expired", .failed(.expired), nil, ""),
            ("10-declined", .failed(.declined), nil, ""),
            ("11-network-changed", .failed(.networkChanged), nil, ""),
            ("12-invalid-code-format", .failed(.invalidCode), nil, "6TF3 8MX"),
        ]
        let root = URL(fileURLWithPath: output, isDirectory: true)
        for (name, state, code, draft) in steps {
            for style in [ColorScheme.light, .dark] {
                let section = NativeMacFirstPairSettingsSection(enabled: .constant(true)) {
                    NativeMacPeerFirstPairPresentation(
                        state: state, code: code, networks: [.init(name: "Wi-Fi", identityName: "en0")],
                        selectedNetwork: .constant("en0"), codeDraft: .constant(draft),
                        actionInFlight: false, fallbackError: nil,
                        create: {}, join: {}, approve: {}, decline: {}, cancel: {}, done: {}
                    )
                }
                // The detached host draws the same rows and native controls as
                // Settings, without constructing or ordering an NSWindow.
                let content = VStack(alignment: .leading, spacing: 16) {
                    Text("Linked Macs")
                        .font(.headline)
                    VStack(alignment: .leading, spacing: 16) {
                        section.rows
                    }
                }
                .padding(24)
                .frame(width: 570, height: 360, alignment: .topLeading)
                .background(Spectrum.surface)
                .environment(\.colorScheme, style)
                .environment(\.appearsActive, true)
                let host = NSHostingView(rootView: content)
                host.appearance = NSAppearance(named: style == .dark ? .darkAqua : .aqua)
                host.frame = CGRect(x: 0, y: 0, width: 570, height: 360)
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                XCTAssertGreaterThan(png.count, 8_000, "Capture must include visible content for \(name)")
                let appearance = style == .dark ? "dark" : "light"
                try png.write(to: root.appendingPathComponent("\(name)-\(appearance).png"), options: .withoutOverwriting)
            }
        }
    }
}
#endif

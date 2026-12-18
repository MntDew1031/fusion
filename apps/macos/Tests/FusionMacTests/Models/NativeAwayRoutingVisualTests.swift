import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

/// Opt-in component captures with isolated settings, synthetic routes and no network requests.
@MainActor final class NativeAwayRoutingVisualTests: XCTestCase {
    func testHomePickerFitsItsLabelAndChevronWithoutFillAtRest() async throws {
        let suite = "FusionPickerWidth-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let home = try XCTUnwrap(NativeGatewayMAC(rawValue: "02:11:22:33:44:55"))
        let away = NativeAwayRouteState(defaults: defaults, observeNetwork: false, readGateway: { home },
            readTailscale: { false })
        let local = NativeModelConnectionStore(preferences: AwayVisualPreferences(), vault: AwayVisualVault(),
            catalog: AwayVisualCatalog(), away: away)
        await local.load()
        try await local.save(kind: .ollama, baseURL: "http://10.43.0.20:11434", modelID: "fixture", apiKeyUpdate: .unchanged)
        try local.saveCurrentHome(label: "Fixture home")
        XCTAssertEqual(local.awayDecision(for: .ollama).route, .home)
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: local)
        try selection.selectProvider(.ollama)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
            openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
            openBrowser: { _ in false })
        _ = NSApplication.shared

        let label = NSHostingView(rootView: HStack(spacing: 4) {
            Text("Fixture")
            Text("Home").font(.caption)
            Image(systemName: "chevron.down").font(.system(size: 9))
        }.font(.system(size: 13)))
        let textOnly = NSHostingView(rootView: HStack(spacing: 4) {
            Text("Fixture")
            Text("Home").font(.caption)
        }.font(.system(size: 13)))
        let chevron = NSHostingView(rootView: Image(systemName: "chevron.down").font(.system(size: 9)))
        // The button deliberately adds an 8 pt hit-area inset on each side.
        let horizontalInsets: CGFloat = 16
        let shortWidth = label.fittingSize.width + horizontalInsets
        XCTAssertGreaterThan(chevron.fittingSize.width, 0)
        let sentinel = NSColor(srgbRed: 0.22, green: 0.42, blue: 0.62, alpha: 1)
        for (title, expectedWidth) in [("Fixture", shortWidth), (String(repeating: "Very long model ", count: 10).trimmingCharacters(in: .whitespaces), 200)] {
            try selection.updateCatalog([.init(id: "fixture", displayName: title)], for: .ollama,
                                        routeID: local.catalogRouteID(for: .ollama))
            let host = NSHostingView(rootView: ChatModelPicker(disabled: false)
                .environment(local).environment(selection).environment(codex).environment(claude)
                .defaultAppStorage(defaults).background(Color(nsColor: sentinel)))
            let size = host.fittingSize
            print("HOME_PICKER_WIDTH_PT=\(size.width) EXPECTED=\(expectedWidth)")
            XCTAssertEqual(size.width, expectedWidth, accuracy: 2, "Picker width should match content up to 200 pt")
            if title == "Fixture" {
                XCTAssertEqual(size.width - horizontalInsets - textOnly.fittingSize.width,
                               4 + chevron.fittingSize.width, accuracy: 2,
                               "The trailing chevron and its spacing must fit beside the labels")
            }
            XCTAssertLessThanOrEqual(size.width, 200)
            XCTAssertEqual(size.height, 28, accuracy: 1)
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let pixel = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: 2)?.usingColorSpace(.sRGB))
            XCTAssertEqual(pixel.redComponent, sentinel.redComponent, accuracy: 0.02)
            XCTAssertEqual(pixel.greenComponent, sentinel.greenComponent, accuracy: 0.02)
            XCTAssertEqual(pixel.blueComponent, sentinel.blueComponent, accuracy: 0.02)
        }
    }

    func testAwayRoutingCaptures() async throws {
        guard let directory = ProcessInfo.processInfo.environment["FUSION_AWAY_CAPTURES"],
              DisposableTestRoot.isCapturePath(directory, prefix: "fusion-away-") else {
            throw XCTSkip("Set FUSION_AWAY_CAPTURES to a dedicated disposable screenshot directory")
        }
        let root = URL(fileURLWithPath: directory).standardizedFileURL
        guard DisposableTestRoot.isCapturePath(root.path, prefix: "fusion-away-") else {
            throw XCTSkip("Capture destination must stay inside a disposable away-routing fixture")
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "FusionAwayVisual-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let homeMAC = try XCTUnwrap(NativeGatewayMAC(rawValue: "02:11:22:33:44:55"))
        let otherMAC = try XCTUnwrap(NativeGatewayMAC(rawValue: "02:aa:bb:cc:dd:ee"))
        let gateway = AwayVisualGateway(current: homeMAC)
        let away = NativeAwayRouteState(defaults: defaults, observeNetwork: false, readGateway: { gateway.current },
            readTailscale: { gateway.tailscale })
        let local = NativeModelConnectionStore(preferences: AwayVisualPreferences(), vault: AwayVisualVault(),
            catalog: AwayVisualCatalog(), away: away)
        await local.load()
        try await local.save(kind: .custom, baseURL: "http://10.43.0.20:31031/v1",
            modelID: "synthetic-model", apiKeyUpdate: .unchanged)
        try local.saveAwaySettings(for: .custom, address: "100.64.0.2", mode: .automatic)
        try local.saveCurrentHome(label: "Test home")
        gateway.current = otherMAC
        try local.saveCurrentHome(label: "Second home")
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: local)
        try selection.selectProvider(.custom)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
            openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
            openBrowser: { _ in false })
        _ = NSApplication.shared

        for state in ["home", "tailscale", "tailscale-down", "unavailable", "ask"] {
            gateway.tailscale = state != "tailscale-down"
            switch state {
            case "tailscale-down":
                gateway.current = nil
                away.refresh(networkChanged: true)
                try local.saveAwaySettings(for: .custom, address: "100.64.0.2", mode: .automatic)
                XCTAssertEqual(local.awayDecision(for: .custom).route, .tailscaleDown)
                XCTAssertThrowsError(try local.chatConfiguration(for: .custom)) {
                    XCTAssertEqual($0 as? NativeAwayStateError, .tailscaleDisconnected)
                }
            case "home":
                gateway.current = homeMAC
                away.refresh(networkChanged: true)
                try local.saveAwaySettings(for: .custom, address: "100.64.0.2", mode: .automatic)
                XCTAssertEqual(local.awayDecision(for: .custom).route, .home)
            case "tailscale":
                gateway.current = nil
                away.refresh(networkChanged: true)
                try local.saveAwaySettings(for: .custom, address: "100.64.0.2", mode: .automatic)
                XCTAssertEqual(local.awayDecision(for: .custom).route, .tailscale)
            case "unavailable":
                gateway.current = nil
                away.refresh(networkChanged: true)
                try local.saveAwaySettings(for: .custom, address: "100.64.0.2", mode: .off)
                XCTAssertEqual(local.awayDecision(for: .custom).route, .unavailable)
            default:
                gateway.current = nil
                away.refresh(networkChanged: true)
                try local.saveAwaySettings(for: .custom, address: "100.64.0.2", mode: .ask)
                XCTAssertEqual(local.awayDecision(for: .custom).route, .ask)
            }
            for (scheme, name) in [(ColorScheme.dark, "dark"), (.light, "light")] {
                let settings = ModelsSettingsView(showsSubscriptionAccounts: false)
                    .environment(local).environment(codex).environment(claude)
                    .defaultAppStorage(defaults)
                try await capture(settings, width: 680, height: 900, scheme: scheme,
                    at: root.appendingPathComponent("provider-\(state)-\(name).png"))
                if state != "ask" {
                    let picker = ChatModelPicker(disabled: false)
                        .environment(local).environment(selection).environment(codex).environment(claude)
                        .defaultAppStorage(defaults)
                    try await capture(picker, width: 360, height: 92, scheme: scheme,
                        at: root.appendingPathComponent("picker-\(state)-\(name).png"))
                } else {
                    let prompt = ChatPaneView.NativeAwayRoutePrompt(kind: .custom,
                        routeAvailable: true, connections: local)
                    try await capture(prompt, width: 450, height: 105, scheme: scheme,
                        at: root.appendingPathComponent("ask-prompt-\(name).png"))
                }
            }
        }
    }

    private func capture<Content: View>(_ content: Content, width: CGFloat, height: CGFloat,
                                        scheme: ColorScheme, at file: URL) async throws {
        let root = content
            .padding(12)
            .frame(width: width, height: height, alignment: .topLeading)
            .background(Spectrum.surface)
            .environment(\.colorScheme, scheme)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: file)
    }
}

@MainActor private final class AwayVisualGateway {
    var current: NativeGatewayMAC?
    var tailscale = true
    init(current: NativeGatewayMAC?) { self.current = current }
}

@MainActor private final class AwayVisualPreferences: NativeModelPreferences {
    private var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}

private struct AwayVisualVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}

private struct AwayVisualCatalog: NativeModelCatalog {
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] {
        ["synthetic-model"]
    }
}

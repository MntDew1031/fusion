import AppKit
import FusionCore
import Observation
import SwiftUI
import XCTest
import Vision
@testable import FusionMac

/// Opt-in native component evidence; no app bootstrap, accounts, library or network.
@MainActor final class ChatModelChooserVisualTests: XCTestCase {
    func testOpenNamedChooserKeepsFourClickableModelsInLightAndDark() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let records = [
            NativeNamedModelConnection(id: UUID(), name: "LiteLLM", type: .openAICompatible,
                baseURL: "http://127.0.0.1:31031/v1", models: (1...5).map {
                    .init(id: "desk-\($0)", name: "Desk model \($0)")
                }),
            NativeNamedModelConnection(id: UUID(), name: "llama.cpp", type: .openAICompatible,
                baseURL: "http://127.0.0.1:31032/v1"),
            NativeNamedModelConnection(id: UUID(), name: "Ollama", type: .ollama,
                baseURL: "http://127.0.0.1:31033", models: [.init(id: "orchard", name: "Orchard")]),
            NativeNamedModelConnection(id: UUID(), name: "Disabled", type: .openAICompatible,
                baseURL: "http://127.0.0.1:31034/v1", isEnabled: false)
        ]
        for (scheme, appearance, label) in [(ColorScheme.dark, NSAppearance.Name.darkAqua, "dark"),
                                             (.light, .aqua, "light")] {
            let state = NamedChooserPictureState(selected: records[0].id)
            let size = CGSize(width: 360, height: 540)
            let host = NSHostingView(rootView: NamedChooserPicturePanel(records: records, state: state)
                .frame(width: size.width, height: size.height, alignment: .top)
                .background(Spectrum.surface).environment(\.colorScheme, scheme))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.close() }
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            let closed = try chooserPicture(host)
            try clickNamedChooser(at: chooserTextPoint("LiteLLM", bitmap: closed, size: size), in: window, number: 1)
            try await Task.sleep(for: .milliseconds(300))
            host.layoutSubtreeIfNeeded()
            let open = try chooserPicture(host)
            if let path = ProcessInfo.processInfo.environment["FUSION_CHOOSER_CAPTURES"] {
                XCTAssertTrue(DisposableTestRoot.isCapturePath(path, prefix: "fusion-model-chooser-"))
                if DisposableTestRoot.isCapturePath(path, prefix: "fusion-model-chooser-") {
                    let picture = URL(fileURLWithPath: path, isDirectory: true)
                        .appendingPathComponent("m71-chooser-open-\(label).png")
                    try XCTUnwrap(open.representation(using: .png, properties: [:]))
                        .write(to: picture, options: .withoutOverwriting)
                }
            }
            let fourth = try chooserTextPoint("Desk model 4", bitmap: open, size: size)
            try clickNamedChooser(at: fourth, in: window, number: 2)
            XCTAssertEqual(state.model, "desk-4", "The fourth model is usable with the disclosure still open")
            let route = try chooserTextPoint("llama.cpp", bitmap: open, size: size)
            try clickNamedChooser(at: route, in: window, number: 3)
            XCTAssertEqual(state.selected, records[1].id, "The named connection row receives the mouse action")
            try await Task.sleep(for: .milliseconds(300))
            let empty = try chooserPicture(host)
            let settings = try chooserTextPoint("Open Models settings", bitmap: empty, size: size)
            try clickNamedChooser(at: settings, in: window, number: 4)
            XCTAssertEqual(state.settingsOpens, 1)
        }
    }

    private func chooserPicture(_ view: NSView) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    private func chooserTextPoint(_ label: String, bitmap: NSBitmapImageRep, size: CGSize) throws -> CGPoint {
        let request = VNRecognizeTextRequest()
        try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage)).perform([request])
        func compact(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        let results = request.results ?? []
        let match = try XCTUnwrap(results.filter {
            compact($0.topCandidates(1).first?.string ?? "").contains(compact(label))
        }.max(by: { $0.boundingBox.midY < $1.boundingBox.midY }),
            "Expected \(label) in the fixture. Rendered: \(results.compactMap { $0.topCandidates(1).first?.string })")
        return CGPoint(x: size.width * match.boundingBox.midX, y: size.height * (1 - match.boundingBox.midY))
    }

    // Send only to the fixture's own AppKit window; no desktop input or screen capture.
    private func clickNamedChooser(at point: CGPoint, in window: NSWindow, number: Int) throws {
        let view = try XCTUnwrap(window.contentView)
        let location = CGPoint(x: point.x, y: view.isFlipped ? point.y : view.bounds.height - point.y)
        XCTAssertTrue(view.bounds.contains(location))
        let windowPoint = view.convert(location, to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: windowPoint, modifierFlags: [],
                timestamp: timestamp, windowNumber: window.windowNumber, context: nil, eventNumber: number,
                clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        }
        window.becomeKey()
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        NSApp.sendEvent(try event(.leftMouseDown))
        if let release = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) {
            if release.eventNumber == number && release.windowNumber == window.windowNumber {
                NSApp.sendEvent(release)
            } else {
                NSApp.postEvent(release, atStart: true)
            }
        }
    }

    func testPickerRendersWithNoOptionalChatGPTOwner() async throws {
        let suite = "FusionChooserNilChatGPT-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = NativeModelConnectionStore(preferences: ChooserVisualPreferences(),
            vault: ChooserVisualVault(), catalog: ChooserVisualCatalog())
        await local.load()
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: local)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
            openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
            openBrowser: { _ in false })
        _ = NSApplication.shared
        let host = NSHostingView(rootView: ChatModelPicker(disabled: false)
            .environment(local).environment(selection).environment(codex).environment(claude)
            .defaultAppStorage(defaults))
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        XCTAssertGreaterThan(host.fittingSize.height, 0)
    }

    func testPanelKeepsCompactWidthWithLongSavedModelName() {
        _ = NSApplication.shared
        let chosen = "local-coder/very-long-exact-model-identifier-with-quantization-q4_K_M"
        let model = NativeChatModelOption(id: chosen, displayName: "Local coder with a deliberately long model name")
        let presentation = ChatModelChooserPresentation(provider: .litellm,
            connection: .init(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1", modelID: chosen, customContextLimit: 131_072),
            chosen: chosen, catalog: [model], loading: false, error: nil,
            connected: true, credentialPending: false, credentialFailed: false)
        let panel = ChatModelChooserPanel(provider: .constant(.litellm),
            destinations: [.litellm: presentation.destination], chosen: chosen, models: [model],
            catalogIDs: [model.wireID], presentation: presentation, canChoose: true, canRefresh: true,
            choose: { _ in }, refresh: {}, settings: {})
        let host = NSHostingView(rootView: panel)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize.width, 312, accuracy: 1)
        XCTAssertLessThanOrEqual(host.fittingSize.height, 600)
    }

    func testLocalPickerKeepsLimitsInSettings() async throws {
        _ = NSApplication.shared
        let model = NativeChatModelOption(id: "example-legacy-qwen3.8:27b", displayName: "example-legacy-qwen3.8:27b")
        let presentation = ChatModelChooserPresentation(provider: .litellm,
            connection: .init(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1",
                modelID: model.id, customContextLimit: 131_072),
            chosen: model.id, catalog: [model], loading: false, error: nil,
            connected: true, credentialPending: false, credentialFailed: false)
        for (value, label, name) in [("2048", "2,048 tokens", "local-output-2048-dark.png"),
                                     ("", "32,768 tokens", "local-output-default-dark.png")] {
            let panel = ChatModelChooserPanel(provider: .constant(.litellm),
                destinations: [.litellm: presentation.destination], chosen: model.id, models: [model],
                catalogIDs: [model.wireID], presentation: presentation, canChoose: true, canRefresh: true,
                choose: { _ in }, refresh: {}, settings: {}, scopeLabel: "This chat · running responses stay unchanged",
                contextLimit: .constant(""), applyContext: {}, effectiveOutputAllowance: label,
                outputAllowance: .constant(value), applyOutputAllowance: {})
            let host = NSHostingView(rootView: panel.environment(\.colorScheme, .dark)
                .frame(width: 360, height: 700, alignment: .top).background(Spectrum.surface))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 700),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            let natural = NSHostingView(rootView: panel)
            natural.layoutSubtreeIfNeeded()
            XCTAssertEqual(natural.fittingSize.width, 312, accuracy: 1)
            XCTAssertLessThan(natural.fittingSize.height, 450, "Limits belong in Models settings")
            if let directory = ProcessInfo.processInfo.environment["FUSION_CHOOSER_CAPTURES"],
               DisposableTestRoot.isCapturePath(directory, prefix: "fusion-model-chooser-") {
                let root = URL(fileURLWithPath: directory)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: root.appendingPathComponent(name))
            }
        }
    }

    func testOutputAllowanceApplyIntentUsesCurrentScopeAndRevision() async throws {
        let suite = "FusionChooserOutputIntent-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = NativeModelConnectionStore(preferences: ChooserVisualPreferences(),
            vault: ChooserVisualVault(), catalog: ChooserVisualCatalog())
        await local.load()
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: local)
        let revision = try XCTUnwrap(selection.choices(for: nil)?.revision)
        let intent = ChatModelContextIntent(chatKey: nil, revision: revision)
        XCTAssertTrue(intent.isCurrent(chatKey: nil, selection: selection))
        XCTAssertFalse(intent.isCurrent(chatKey: .init(ownerID: LocalProfileID(), threadID: UUID()), selection: selection))
        try selection.setOutputAllowance("2048", for: nil)
        XCTAssertFalse(intent.isCurrent(chatKey: nil, selection: selection),
            "An Apply captured before a settings revision must not overwrite the newer allowance")
        let current = try XCTUnwrap(selection.choices(for: nil)?.revision)
        XCTAssertTrue(ChatModelContextIntent(chatKey: nil, revision: current).isCurrent(chatKey: nil, selection: selection))
    }

    func testClaudeReportedResolutionPanelCaptures() async throws {
        guard let directory = ProcessInfo.processInfo.environment["FUSION_CHOOSER_CAPTURES"],
              DisposableTestRoot.isCapturePath(directory, prefix: "fusion-model-chooser-") else {
            throw XCTSkip("Opt-in synthetic Claude catalog presentation captures")
        }
        let root = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let models: [NativeChatModelOption] = [
            .init(id: "default", displayName: "Default (recommended)", reportedResolvedModelID: "claude-opus-5-5"),
            .init(id: "opus", displayName: "Opus",
                  reasoningEfforts: [.init(effort: "low", description: "Synthetic fast level"),
                                     .init(effort: "high", description: "Synthetic thorough level")],
                  reportedResolvedModelID: "claude-opus-5-5"),
            .init(id: "sonnet", displayName: "Sonnet", reportedResolvedModelID: "claude-sonnet-5-5"),
            .init(id: "haiku", displayName: "Haiku", reportedResolvedModelID: "claude-haiku-5-5")
        ]
        for stale in [false, true] {
            let presentation = ChatModelChooserPresentation(provider: .claude, connection: nil,
                chosen: "opus", catalog: models, loading: false, error: stale ? "Synthetic refresh unavailable." : nil,
                connected: true, credentialPending: false, credentialFailed: false)
            let panel = ChatModelChooserPanel(provider: .constant(.claude), destinations: [.claude: presentation.destination],
                chosen: "opus", models: models, catalogIDs: Set(models.map(\.wireID)), presentation: presentation,
                canChoose: true, canRefresh: true, choose: { _ in }, refresh: {}, settings: {},
                scopeLabel: "Synthetic catalog · not account entitlement evidence",
                reasoningEffort: "high", reasoningOptions: models[1].reasoningEfforts,
                canChooseReasoning: true, chooseReasoning: { _ in })
            let host = NSHostingView(rootView: panel.environment(\.colorScheme, .dark)
                .frame(width: 360, height: 600, alignment: .top).background(Spectrum.surface))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 600),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, 360, accuracy: 1)
            XCTAssertLessThanOrEqual(host.fittingSize.height, 600)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
                to: root.appendingPathComponent(stale ? "claude-resolution-stale.png" : "claude-resolution-loaded.png"))
        }
    }

    func testNativeChooserCaptures() async throws {
        guard let directory = ProcessInfo.processInfo.environment["FUSION_CHOOSER_CAPTURES"] else {
            throw XCTSkip("Opt-in native chooser captures")
        }
        let root = URL(fileURLWithPath: directory).standardizedFileURL
        guard DisposableTestRoot.isCapturePath(root.path, prefix: "fusion-model-chooser-") else {
            throw XCTSkip("Capture destination must be a dedicated disposable chooser fixture")
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "FusionChooserVisual-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = NativeModelConnectionStore(preferences: ChooserVisualPreferences(),
            vault: ChooserVisualVault(), catalog: ChooserVisualCatalog())
        await local.load()
        try await local.save(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1",
            modelID: "example-legacy-qwen3.8:27b", customContextLimit: 131_072, apiKeyUpdate: .unchanged)
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: local)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        _ = NSApplication.shared
        for (width, scheme, name) in [(CGFloat(600), ColorScheme.dark, "wide-dark"), (CGFloat(248), .dark, "narrow-dark"), (CGFloat(600), .light, "wide-light")] {
            let host = NSHostingView(rootView: ChatModelPicker(disabled: false)
                .environment(local).environment(selection).environment(codex).environment(claude)
                .defaultAppStorage(defaults).padding(12)
                .frame(width: width, height: 160, alignment: .topLeading)
                .background(Spectrum.surface).environment(\.colorScheme, scheme))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 160),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Fusion chooser — synthetic preview"
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(200))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, width, accuracy: 1)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent(name + ".png"))
            if name == "wide-dark", let seconds = ProcessInfo.processInfo.environment["FUSION_CHOOSER_INTERACTION_SECONDS"].flatMap(Int.init), (1...180).contains(seconds) {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
                print("CHOOSER_INTERACTION_READY pid=\(ProcessInfo.processInfo.processIdentifier)")
                for _ in 0..<seconds { try await Task.sleep(for: .seconds(1)) }
                print("CHOOSER_INTERACTION_SELECTION provider=\(selection.selectedProvider.rawValue) model=\(selection.modelID(for: selection.selectedProvider, local: local) ?? "none")")
            }
        }
    }

    func testPanelStateCaptures() async throws {
        guard let directory = ProcessInfo.processInfo.environment["FUSION_CHOOSER_CAPTURES"],
              DisposableTestRoot.isCapturePath(directory, prefix: "fusion-model-chooser-") else {
            throw XCTSkip("Opt-in native chooser panel captures")
        }
        let root = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let rows: [NativeChatModelOption] = [.init(id: "example-legacy-qwen3.8:27b", displayName: "example-legacy-qwen3.8:27b"),
            .init(id: "local-coder/very-long-exact-model-identifier-with-quantization-q4_K_M", displayName: "Local coder with a deliberately long model name"),
            .init(id: "small-local-model", displayName: "Small local model")]
        for state in ["loaded", "stale", "empty", "failed", "configured", "loading"] {
            for scheme in [ColorScheme.dark, .light] {
                let catalog: [NativeChatModelOption]? = ["failed", "configured"].contains(state) ? nil : state == "empty" ? [] : rows
                let presentation = ChatModelChooserPresentation(provider: .litellm,
                    connection: .init(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1", modelID: "example-legacy-qwen3.8:27b", customContextLimit: 131_072),
                    chosen: "example-legacy-qwen3.8:27b", catalog: catalog, loading: state == "loading",
                    error: ["stale", "failed"].contains(state) ? NativeModelConnectionError.unreachable.localizedDescription : nil,
                    connected: true, credentialPending: false, credentialFailed: false)
                let panel = ChatModelChooserPanel(provider: .constant(.litellm), destinations: [.litellm: presentation.destination],
                    chosen: "example-legacy-qwen3.8:27b", models: (catalog?.isEmpty == false ? catalog : nil) ?? [.init(id: "example-legacy-qwen3.8:27b", displayName: "example-legacy-qwen3.8:27b")],
                    catalogIDs: Set((catalog ?? []).map(\.wireID)), presentation: presentation, canChoose: true, canRefresh: state != "loading",
                    choose: { _ in }, refresh: {}, settings: {}, scopeLabel: "This chat · running responses stay unchanged",
                    contextLimit: .constant("131072"), applyContext: {})
                let host = NSHostingView(rootView: panel.environment(\.colorScheme, scheme)
                    .frame(width: 360, height: 540, alignment: .top).background(Spectrum.surface))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 540), styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                window.contentView = host
                defer { window.close() }
                try await Task.sleep(for: .milliseconds(100))
                host.layoutSubtreeIfNeeded()
                XCTAssertLessThanOrEqual(host.fittingSize.height, 540)
                XCTAssertEqual(host.fittingSize.width, 360, accuracy: 1)
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent("panel-\(state)-\(scheme == .dark ? "dark" : "light").png"))
            }
        }
    }

    func testSubscriptionReasoningPanelCaptures() async throws {
        guard let directory = ProcessInfo.processInfo.environment["FUSION_CHOOSER_CAPTURES"],
              DisposableTestRoot.isCapturePath(directory, prefix: "fusion-model-chooser-") else {
            throw XCTSkip("Opt-in subscription reasoning panel captures")
        }
        let root = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let longDescription = String(repeating: "Detailed vendor reasoning guidance for this level. ", count: 8)
        let efforts = [NativeModelReasoningEffort(effort: "low", description: "Fast response"),
                       NativeModelReasoningEffort(effort: "high", description: longDescription)]
        for provider in [NativeLocalProviderKind.codex, .claude] {
            for state in ["unknown", "loaded", "unavailable"] {
                let option = NativeChatModelOption(id: provider == .codex ? "codex-fixture" : "sonnet", displayName: "Synthetic model",
                    reasoningEfforts: state == "unknown" ? nil : efforts,
                    defaultReasoningEffort: provider == .codex && state != "unknown" ? "low" : nil)
                let selectedEffort: String? = state == "unavailable" ? "retired" : state == "loaded" ? "high" : nil
                let presentation = ChatModelChooserPresentation(provider: provider, connection: nil,
                    chosen: option.id, catalog: [option], loading: false, error: nil,
                    connected: true, credentialPending: false, credentialFailed: false,
                    selectionProblem: state == "unavailable" ? "Saved reasoning level is not listed for this model." : nil)
                let panel = ChatModelChooserPanel(provider: .constant(provider), destinations: [provider: presentation.destination],
                    chosen: option.id, models: [option], catalogIDs: [option.wireID], presentation: presentation,
                    canChoose: true, canRefresh: true, choose: { _ in }, refresh: {}, settings: {},
                    scopeLabel: "This chat · running responses stay unchanged", reasoningEffort: selectedEffort,
                    reasoningOptions: option.reasoningEfforts, reportedDefaultReasoningEffort: option.defaultReasoningEffort,
                    canChooseReasoning: true, chooseReasoning: { _ in })
                let host = NSHostingView(rootView: panel.environment(\.colorScheme, .dark)
                    .frame(width: 360, height: 540, alignment: .top).background(Spectrum.surface))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 540),
                    styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: .darkAqua)
                window.contentView = host
                defer { window.close() }
                try await Task.sleep(for: .milliseconds(100))
                host.layoutSubtreeIfNeeded()
                XCTAssertLessThanOrEqual(host.fittingSize.height, 540)
                XCTAssertEqual(host.fittingSize.width, 360, accuracy: 1)
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent("panel-reasoning-\(provider.rawValue)-\(state)-dark.png"))
            }
        }
    }

    func testChatGPTRegistrationReasoningCatalogPanelCaptures() async throws {
        guard let directory = ProcessInfo.processInfo.environment["FUSION_CHOOSER_CAPTURES"],
              DisposableTestRoot.isCapturePath(directory, prefix: "fusion-model-chooser-") else {
            throw XCTSkip("Opt-in synthetic ChatGPT registration chooser captures")
        }
        let root = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let registration = UUID()
        for metadataPresent in [true, false] {
            var row: [String: Any] = ["slug": "synthetic-chatgpt-model",
                                      "display_name": "Synthetic ChatGPT model", "visibility": "list"]
            if metadataPresent {
                row["supported_reasoning_levels"] = [
                    ["effort": "low", "description": "Synthetic shorter response"],
                    ["effort": "high", "description": "Synthetic more detailed response"]]
                row["default_reasoning_level"] = "low"
            }
            let catalog = try NativeChatGPTCatalogClient.parse(
                JSONSerialization.data(withJSONObject: ["models": [row]]))
            let reported = try XCTUnwrap(catalog.first)
            let option = NativeChatModelOption(id: reported.id, displayName: reported.displayName,
                reasoningEfforts: reported.reasoningEfforts,
                defaultReasoningEffort: reported.defaultReasoningEffort)
            XCTAssertEqual(option.reasoningEfforts?.map(\.effort), metadataPresent ? ["low", "high"] : nil)
            XCTAssertEqual(option.defaultReasoningEffort, metadataPresent ? "low" : nil)
            let reference = NativeCodexConnectionReference.chatGPTRegistration(registration)
            let presentation = ChatModelChooserPresentation(provider: .codex, connection: nil,
                chosen: option.id, catalog: [option], loading: false, error: nil,
                connected: true, credentialPending: false, credentialFailed: false,
                codexConnection: reference)
            XCTAssertEqual(presentation.destination, "ChatGPT in Fusion")
            XCTAssertEqual(presentation.context, "Unknown · not reported here")
            XCTAssertEqual(presentation.output, "Provider-managed · not reported here")
            let panel = ChatModelChooserPanel(provider: .constant(.codex),
                destinations: [.codex: presentation.destination], chosen: option.id, models: [option],
                catalogIDs: [option.wireID], presentation: presentation,
                canChoose: true, canRefresh: true, choose: { _ in }, refresh: {}, settings: {},
                codexConnection: reference, chatGPTRegistrationID: registration,
                selectCodexConnection: { _ in }, scopeLabel: "Synthetic catalog · no account eligibility claim",
                reasoningEffort: nil, reasoningOptions: option.reasoningEfforts,
                reportedDefaultReasoningEffort: option.defaultReasoningEffort,
                canChooseReasoning: true, chooseReasoning: { _ in })
            let host = NSHostingView(rootView: panel.environment(\.colorScheme, .dark)
                .frame(width: 360, height: 540, alignment: .top).background(Spectrum.surface))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 540),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, 360, accuracy: 1)
            XCTAssertLessThanOrEqual(host.fittingSize.height, 540)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let name = metadataPresent ? "panel-chatgpt-reasoning-loaded-dark.png"
                : "panel-chatgpt-reasoning-metadata-absent-dark.png"
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: root.appendingPathComponent(name))
        }
    }
}

@MainActor private final class ChooserVisualPreferences: NativeModelPreferences {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}
private struct ChooserVisualVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}
private struct ChooserVisualCatalog: NativeModelCatalog {
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] {
        ["example-legacy-qwen3.8:27b", "small-local-model"] + (1...50).map { "synthetic-coding-model-\($0)" }
    }
}

@MainActor @Observable private final class NamedChooserPictureState {
    var selected: UUID
    var model: String? = "desk-1"
    var settingsOpens = 0
    init(selected: UUID) { self.selected = selected }
}

private struct NamedChooserPicturePanel: View {
    let records: [NativeNamedModelConnection]
    let state: NamedChooserPictureState

    var body: some View {
        let record = records.first { $0.id == state.selected }
        let provider = record?.runtimeKind ?? .custom
        let model = state.model ?? ""
        let presentation = ChatModelChooserPresentation(provider: provider,
            connection: record.map { .init(kind: provider, baseURL: $0.baseURL, modelID: model) },
            chosen: model, catalog: nil, loading: false, error: nil, connected: true,
            credentialPending: false, credentialFailed: false)
        ChatModelChooserPanel(provider: .constant(provider),
            destinations: [.codex: "Connected", .claude: "Connected"], chosen: model,
            models: [], catalogIDs: [], presentation: presentation, canChoose: true, canRefresh: false,
            choose: { _ in }, refresh: {}, settings: { state.settingsOpens += 1 }, unifiedChatGPT: true,
            namedRecords: records, selectedNamedID: state.selected, canChooseNamed: true,
            chooseNamed: { _, id in state.model = id },
            selectNamedConnection: { id in state.selected = id; state.model = nil })
    }
}

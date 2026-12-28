import AppKit
import Observation
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeNamedModelPicturesTests: XCTestCase {
    private var mouseEventNumber = 0

    func testNativeConnectionSurfacesRenderInBothAppearances() async throws {
        let proof = try PictureProof()
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        _ = NSApplication.shared
        for scheme in PictureScheme.allCases {
            let (named, local) = await proof.makeStores()
            try await render(Form {
                NativeNamedModelsSettingsSection(local: local, named: named)
            }.formStyle(.grouped), name: "native-settings", scheme: scheme, size: .init(width: 620, height: 400), proof: proof)
            try await render(NamedModelEditor(local: local, named: named, selection: nil,
                                              testSaveFailed: { XCTFail("Unexpected test status failure") }),
                name: "native-add", scheme: scheme, size: .init(width: 560, height: 528), proof: proof)
            try await render(NamedModelEditor(local: local, named: named, selection: nil, record: proof.first,
                                              testSaveFailed: { XCTFail("Unexpected test status failure") }),
                name: "native-edit", scheme: scheme, size: .init(width: 560, height: 528), proof: proof)
            try await render(NativeNamedModelPickerGroups(records: [proof.first, proof.second],
                selectionID: proof.second.id, selectedModel: "shared", disabled: false) { _, _ in },
                name: "native-picker", scheme: scheme, size: .init(width: 370, height: 244), proof: proof)
        }
    }

    func testSettingsAddsAnIndependentConnectionByMouseInLightAndDark() async throws {
        let proof = try PictureProof()
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        for scheme in PictureScheme.allCases {
            let (named, local) = await proof.makeStores()
            XCTAssertTrue(named.isLoaded)
            let window = host(Form {
                NativeNamedModelsSettingsSection(local: local, named: named)
            }.formStyle(.grouped), title: "Models settings fixture", scheme: scheme, size: .init(width: 620, height: 640))
            defer { window.close() }
            try await capture(try XCTUnwrap(window.contentView), name: "models-settings-list", scheme: scheme, proof: proof)
            try click(.init(x: 76, y: 255), in: window)
            let sheet = try await waitFor("Opening the Add connection sheet") { window.attachedSheet }
            defer { if window.attachedSheet === sheet { window.endSheet(sheet) } }
            try await capture(try XCTUnwrap(sheet.contentView), name: "models-settings-add", scheme: scheme, proof: proof)
            try type("Field notes", at: .init(x: 408, y: 116), in: sheet)
            try type(proof.endpoint, at: .init(x: 408, y: 191), in: sheet)
            try await capture(try XCTUnwrap(sheet.contentView), name: "models-settings-http-notice", scheme: scheme, proof: proof)
            try click(.init(x: sheet.contentLayoutRect.width - 41, y: 270), in: sheet)
            try await capture(try XCTUnwrap(sheet.contentView), name: "models-settings-http-dismissed", scheme: scheme, proof: proof)
            let beforeLoad = proof.catalogRequestCount()
            try click(.init(x: 82, y: 326), in: sheet)
            try await waitFor("Loading models from the synthetic catalog") {
                proof.catalogRequestCount() == beforeLoad + 1 ? () : nil
            }
            try await capture(try XCTUnwrap(sheet.contentView), name: "models-settings-loaded", scheme: scheme, proof: proof)
            try click(.init(x: sheet.contentLayoutRect.width - 47, y: sheet.contentLayoutRect.height - 24), in: sheet)
            let saved = try await waitFor("Saving the loaded connection") {
                named.records.first { $0.name == "Field notes" }
            }
            XCTAssertEqual(saved.baseURL, proof.endpoint)
            XCTAssertNil(saved.credentialRevision)
            XCTAssertEqual(saved.models.map(\.id), ["shared"])
            XCTAssertEqual(named.records.count, 3)
            XCTAssertNotEqual(saved.id, proof.first.id)
            XCTAssertNotEqual(saved.id, proof.second.id)
        }
    }

    func testChooserSelectsEachConnectionWithTheSameModelIDByMouseInLightAndDark() async throws {
        let proof = try PictureProof()
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        for scheme in PictureScheme.allCases {
            let choice = PictureSelection()
            let window = host(PictureChooser(records: [proof.first, proof.second], choice: choice),
                              title: "Models picker fixture", scheme: scheme, size: .init(width: 370, height: 270))
            defer { window.close() }
            try await capture(try XCTUnwrap(window.contentView), name: "models-picker-initial", scheme: scheme, proof: proof)
            try click(.init(x: 78, y: 143), in: window)
            try await waitFor("Selecting the second connection") { choice.connectionID == proof.second.id ? () : nil }
            XCTAssertEqual(choice.modelID, "shared")
            try await capture(try XCTUnwrap(window.contentView), name: "models-picker-second", scheme: scheme, proof: proof)

            try click(.init(x: 150, y: 87), in: window)
            try await waitFor("Selecting the first connection") { choice.connectionID == proof.first.id ? () : nil }
            XCTAssertEqual(choice.modelID, "shared")
            try await capture(try XCTUnwrap(window.contentView), name: "models-picker-first", scheme: scheme, proof: proof)
            try type("Shared", at: .init(x: 76, y: 25), in: window)
            try await capture(try XCTUnwrap(window.contentView), name: "models-picker-search-focus", scheme: scheme, proof: proof)
        }
    }

    private func host(_ content: some View, title: String, scheme: PictureScheme, size: CGSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: 80, y: 80), size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "\(title) \(scheme.rawValue) \(UUID())"
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        window.contentView = NSHostingView(rootView: content
            .environment(\.colorScheme, scheme.colorScheme)
            .frame(width: size.width, height: size.height))
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private func waitFor<T>(_ description: String, _ value: () throws -> T?) async throws -> T {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            if let found = try value() { return found }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(nil, description)
    }

    // Mouse points are in the captured fixture's content area, measured from the top left.
    private func click(_ location: CGPoint, in window: NSWindow) throws {
        let view = try XCTUnwrap(window.contentView)
        let y = view.isFlipped ? location.y : view.bounds.height - location.y
        let local = CGPoint(x: location.x, y: y)
        XCTAssertTrue(view.bounds.contains(local), "Mouse point must be in its own fixture window")
        let point = view.convert(local, to: nil)
        mouseEventNumber += 1
        let number = mouseEventNumber
        let timestamp = ProcessInfo.processInfo.systemUptime
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: timestamp, windowNumber: window.windowNumber, context: nil, eventNumber: number,
                clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        }
        window.becomeKey()
        let release = try event(.leftMouseUp)
        NSApp.postEvent(release, atStart: true)
        NSApp.sendEvent(try event(.leftMouseDown))
        if let release = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) {
            if release.eventNumber == number && release.windowNumber == window.windowNumber {
                NSApp.sendEvent(release)
            } else {
                NSApp.postEvent(release, atStart: true)
            }
        }
    }

    private func type(_ value: String, at point: CGPoint, in window: NSWindow) throws {
        try click(point, in: window)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView, "Mouse click should focus the field editor")
        XCTAssertTrue(editor.string.isEmpty, "The clicked input should be the empty field")
        editor.selectAll(nil)
        editor.insertText(value, replacementRange: editor.selectedRange())
    }

    private func capture(_ view: NSView, name: String, scheme: PictureScheme, proof: PictureProof) async throws {
        try await Task.sleep(for: .milliseconds(110))
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: proof.pictures.appendingPathComponent("\(name)-\(scheme.rawValue).png"), options: .atomic)
    }

    private func render(_ content: some View, name: String, scheme: PictureScheme, size: CGSize,
                        proof: PictureProof) async throws {
        let view = NSHostingView(rootView: content
            .padding(12)
            .background(.background)
            .environment(\.colorScheme, scheme.colorScheme)
            .frame(width: size.width, height: size.height))
        view.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        view.frame = NSRect(origin: .zero, size: size)
        try await capture(view, name: name, scheme: scheme, proof: proof)
    }
}

private enum PictureScheme: String, CaseIterable {
    case light, dark

    var colorScheme: ColorScheme { self == .light ? .light : .dark }
}

@MainActor @Observable private final class PictureSelection {
    var connectionID: UUID?
    var modelID: String?
}

@MainActor private struct PictureChooser: View {
    let records: [NativeNamedModelConnection]
    let choice: PictureSelection

    var body: some View {
        NativeNamedModelPickerGroups(records: records, selectionID: choice.connectionID, selectedModel: choice.modelID,
                                     disabled: false) { id, model in
            choice.connectionID = id
            choice.modelID = model
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background)
    }
}

private struct PictureProof {
    private struct Ports: Decodable { let port: UInt16 }
    let pictures: URL
    let endpoint: String
    let first: NativeNamedModelConnection
    let second: NativeNamedModelConnection

    init() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let fixturePath = environment["FUSION_NAMED_MODEL_FIXTURE"],
              let picturePath = environment["FUSION_NAMED_MODEL_PICTURES"] else {
            throw XCTSkip("Requires the isolated localhost catalog fixture and picture folder.")
        }
        let fixture = URL(fileURLWithPath: fixturePath, isDirectory: true).appendingPathComponent("catalog-fixture.json")
        let port = try JSONDecoder().decode(Ports.self, from: Data(contentsOf: fixture)).port
        _ = try XCTUnwrap(port > 1023 ? port : nil, "Expected the temporary unprivileged catalog port")
        endpoint = "http://127.0.0.1:\(port)/lm/v1"
        pictures = URL(fileURLWithPath: picturePath, isDirectory: true)
        first = .init(id: UUID(), name: "Research desk", type: .openAICompatible, baseURL: endpoint,
                      models: [.init(id: "shared", name: "Shared model")], selectedModelID: "shared")
        second = .init(id: UUID(), name: "Writing desk", type: .openAICompatible, baseURL: endpoint,
                       models: [.init(id: "shared", name: "Shared model")], selectedModelID: "shared")
    }

    func catalogRequestCount() -> Int {
        let log = pictures.deletingLastPathComponent().appendingPathComponent("catalog-requests.jsonl")
        let requests = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        return requests.split(separator: "\n").filter { $0.contains("/lm/v1/models") }.count
    }

    @MainActor func makeStores() async -> (NativeNamedModelConnectionStore, NativeModelConnectionStore) {
        let document = NativeNamedModelDocument(records: [first, second], defaultConnectionID: first.id,
                                                defaultModelID: "shared")
        let named = NativeNamedModelConnectionStore(persistence: PicturePersistence(document), vault: PictureVault())
        let away = NativeAwayRouteState(namedStorage: true, readGateway: { nil }, readTailscale: { false })
        let network = NativeNetworkObservation(gateway: { nil }, interfaces: { ["lo0": ["127.0.0.1"]] })
        let local = NativeModelConnectionStore(preferences: PictureLegacyPreferences(), vault: PictureVault(),
            away: away, network: network, named: named) { [endpoint] kind, address in
                guard kind == .custom, address == endpoint else { throw NativeModelConnectionError.invalidEndpoint }
            }
        await local.load()
        return (named, local)
    }
}

private actor PicturePersistence: NativeNamedModelPersisting {
    private var document: NativeNamedModelDocument

    init(_ document: NativeNamedModelDocument) { self.document = document }

    func load() async throws -> NativeNamedModelDocument? { document }

    func replace(_ replacement: NativeNamedModelDocument, expecting prior: NativeNamedModelDocument?) async throws -> Bool {
        guard prior == document else { return false }
        document = replacement
        return true
    }
}

private struct PictureVault: NativeNamedModelCredentialVault, NativeModelCredentialVault {
    func load(_ scope: NativeNamedModelKeyScope) async throws -> String? { nil }
    func save(_ value: String?, for scope: NativeNamedModelKeyScope) async throws { throw CredentialMutation() }

    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws { throw CredentialMutation() }

    private struct CredentialMutation: Error {}
}

@MainActor private struct PictureLegacyPreferences: NativeModelPreferences {
    func read() throws -> Data? { nil }
    func write(_ data: Data) {}
}

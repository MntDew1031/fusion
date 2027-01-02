import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

private actor M84NamedPersistence: NativeNamedModelPersisting {
    var document: NativeNamedModelDocument?
    init(_ document: NativeNamedModelDocument?) { self.document = document }
    func load() -> NativeNamedModelDocument? { document }
    func replace(_ replacement: NativeNamedModelDocument, expecting prior: NativeNamedModelDocument?) -> Bool {
        guard document == prior else { return false }
        document = replacement
        return true
    }
}

private actor M84NamedVault: NativeNamedModelCredentialVault {
    var values: [NativeNamedModelKeyScope: String] = [:]
    func load(_ scope: NativeNamedModelKeyScope) -> String? { values[scope] }
    func save(_ value: String?, for scope: NativeNamedModelKeyScope) { values[scope] = value }
}

@MainActor private final class M84MemoryPreferences: NativeModelPreferences {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}

private final class M84PictureURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var routes: [String: Data] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = Self.routes[request.url?.absoluteString ?? ""] ?? Data("{}".utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor final class NativeModelLimitsVisualTests: XCTestCase {
    func testDefaultLimitsDraftStateTracksChangesAndValidation() {
        var state = NativeDefaultLimitsDraftState(savedContext: "32768", savedReply: "", context: "32768", reply: "")
        XCTAssertFalse(state.hasChanges)
        XCTAssertFalse(state.canSave, "Save must be disabled while nothing changed")
        state.context = "65536"
        XCTAssertTrue(state.canSave)
        state.context = "99"
        XCTAssertFalse(state.canSave)
    }

    func testRowSummaryShowsTheValueReallyUsedAndItsSource() {
        XCTAssertEqual(
            NativeModelLimitCopy.rowSummary(userContext: nil, reportedContext: nil, serverLabel: "Ollama"),
            "Context: Automatic, 16,384 assumed until the server reports a size"
        )
        XCTAssertEqual(
            NativeModelLimitCopy.rowSummary(userContext: nil, reportedContext: nil, serverLabel: "Ollama", generalDefault: 32_768),
            "Context: Automatic, 32,768 from Default limits"
        )
        XCTAssertEqual(
            NativeModelLimitCopy.rowSummary(userContext: nil, reportedContext: 65_536, serverLabel: "Ollama", generalDefault: 32_768),
            "Context: Automatic, 65,536 reported by Ollama"
        )
        XCTAssertEqual(
            NativeModelLimitCopy.rowSummary(userContext: 8_192, reportedContext: 65_536, serverLabel: "Ollama"),
            "Context: 8,192, set by you"
        )
        XCTAssertEqual(NativeModelLimitCopy.automaticContext(generalDefault: 32_768).value, 32_768)
        XCTAssertEqual(NativeModelLimitCopy.automaticContext(generalDefault: nil).value, 16_384)
        XCTAssertEqual(NativeModelLimitCopy.defaultContextExplanation,
                       "How much text this model can read at once, including your message, files and tools. Leave empty to let Fusion assume a size.")
    }

    func testLimitFieldsShowThousandsSeparatorsAndStorePlainDigits() {
        XCTAssertEqual(NativeModelLimitCopy.displayTokens("32768"), "32,768")
        XCTAssertEqual(NativeModelLimitCopy.displayTokens("12"), "12")
        XCTAssertEqual(NativeModelLimitCopy.displayTokens(""), "")
        XCTAssertEqual(NativeModelLimitCopy.storageTokens("32,768"), "32768")
    }

    func testM84RealLimitScreensRenderLightAndDarkNormalAndSmallPictures() async throws {
        guard let outputDir = ProcessInfo.processInfo.environment["FUSION_M84_PICTURE_DIR"], !outputDir.isEmpty else {
            throw XCTSkip("Set FUSION_M84_PICTURE_DIR to render M84 light and dark evidence pictures.")
        }
        let dirURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let base = "http://127.0.0.1:11434"
        let automatic = NativeNamedModelOption(id: "local-test-long-model-name-automatic-v2:latest",
                                               name: "local-test-long-model-name-automatic-v2:latest")
        let reported = NativeNamedModelOption(id: "local-test-long-model-name-reported-context-v2:32b",
                                              name: "local-test-long-model-name-reported-context-v2:32b")
        var custom = NativeNamedModelOption(id: "local-test-long-model-name-custom-override-v2:9b",
                                            name: "local-test-long-model-name-custom-override-v2:9b")
        custom.limits = .init(context: 32_768, reply: nil)
        let record = NativeNamedModelConnection(
            id: UUID(), name: "Local Ollama", type: .ollama, baseURL: base,
            models: [automatic, reported, custom], selectedModelID: automatic.id
        )
        let named = NativeNamedModelConnectionStore(
            persistence: M84NamedPersistence(.init(records: [record], defaultConnectionID: record.id, defaultModelID: automatic.id)),
            vault: M84NamedVault()
        )
        let local = NativeModelConnectionStore(preferences: M84MemoryPreferences(), catalog: NativeModelCatalogClient(configuration: { let c = URLSessionConfiguration.ephemeral; c.protocolClasses = [M84PictureURLProtocol.self]; return c }), initialConnections: [], named: named)
        await local.load()
        M84PictureURLProtocol.routes = [
            base + "/api/tags": Data(#"{"models":[{"name":"local-test-long-model-name-automatic-v2:latest"},{"name":"local-test-long-model-name-reported-context-v2:32b"},{"name":"local-test-long-model-name-custom-override-v2:9b"}]}"#.utf8),
            base + "/api/ps": Data(#"{"models":[{"name":"local-test-long-model-name-reported-context-v2:32b","model":"local-test-long-model-name-reported-context-v2:32b","context_length":65536}]}"#.utf8),
        ]
        _ = await local.refreshNamedServerLimitQuietly(connectionID: record.id, modelID: reported.id)
        let selection = NativeChatModelSelectionStore(defaults: UserDefaults(suiteName: "m84-pictures-\(UUID().uuidString)")!,
                                                      synchronize: { true })
        selection.load(local: local)

        for (scheme, appearance, schemeName) in [(ColorScheme.light, NSAppearance.Name.aqua, "light"),
                                                  (.dark, .darkAqua, "dark")] {
            for (width, sizeName) in [(CGFloat(560), "normal"), (CGFloat(498), "small")] {
                let editor = NamedModelEditor(
                    local: local, named: named, selection: selection, record: record, testSaveFailed: {},
                    previewExpandedModelIDs: [custom.id],
                    previewLimitDrafts: [custom.id: (context: "32768", reply: "12")]
                )
                .frame(width: width, height: 980)
                .background(scheme == .dark ? Color(white: 0.12) : Color(white: 0.96))
                .environment(\.colorScheme, scheme)
                try renderPicture(editor, appearance: appearance,
                                  to: dirURL.appendingPathComponent("m84-real-edit-connection-\(sizeName)-\(schemeName).png"))
            }

            let defaults = Form {
                NativeChatModelLimitsSettingsSection(selection: selection, scope: .defaultForNewChats)
            }
            .formStyle(.grouped)
            .frame(width: 520)
            .background(scheme == .dark ? Color(white: 0.12) : Color(white: 0.96))
            .environment(\.colorScheme, scheme)
            try renderPicture(defaults, appearance: appearance,
                              to: dirURL.appendingPathComponent("m84-real-default-limits-\(schemeName).png"))
        }
    }

    private func renderPicture<V: View>(_ view: V, appearance: NSAppearance.Name, to url: URL) throws {
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: appearance)
        let fitting = host.fittingSize
        host.frame = CGRect(origin: .zero, size: CGSize(width: max(fitting.width, 1), height: max(fitting.height, 1)))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: url, options: .atomic)
    }
}

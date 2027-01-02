import Foundation
import XCTest
@testable import FusionMac

private actor M82RunPersistence: NativeNamedModelPersisting {
    var document: NativeNamedModelDocument?
    init(_ document: NativeNamedModelDocument?) { self.document = document }
    func load() -> NativeNamedModelDocument? { document }
    func replace(_ replacement: NativeNamedModelDocument, expecting prior: NativeNamedModelDocument?) -> Bool {
        guard document == prior else { return false }
        document = replacement
        return true
    }
}

private actor M82RunVault: NativeNamedModelCredentialVault {
    func load(_ scope: NativeNamedModelKeyScope) -> String? { nil }
    func save(_ value: String?, for scope: NativeNamedModelKeyScope) {}
}

@MainActor private final class M82RunPreferences: NativeModelPreferences {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}

private final class M82RunURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var routes: [String: Data] = [:]
    nonisolated(unsafe) static var hits: [String] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let key = request.url?.absoluteString ?? ""
        Self.hits.append(key)
        let body = Self.routes[key] ?? Data("{}".utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor final class NativeQuietServerLimitChatRunTests: XCTestCase {
    private let base = "http://127.0.0.1:11434"

    private func makeStore(record: NativeNamedModelConnection, sidecar: URL?) -> NativeModelConnectionStore {
        let named = NativeNamedModelConnectionStore(
            persistence: M82RunPersistence(.init(records: [record], defaultConnectionID: record.id, defaultModelID: "local-test-9b")),
            vault: M82RunVault()
        )
        let client = NativeModelCatalogClient(configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [M82RunURLProtocol.self]
            return config
        })
        return NativeModelConnectionStore(preferences: M82RunPreferences(), catalog: client, initialConnections: [],
                                          named: named, namedReportedLimitsURL: sidecar)
    }

    private func makeRecord() -> NativeNamedModelConnection {
        NativeNamedModelConnection(id: UUID(), name: "Local Ollama", type: .ollama, baseURL: base,
                                   models: [.init(id: "local-test-9b", name: "local-test-9b")],
                                   selectedModelID: "local-test-9b")
    }

    func testChatRunStartReadsServerLimitWithoutAwaitingItAndShowsNoticeWhenReportedIsSmaller() async throws {
        let record = makeRecord()
        M82RunURLProtocol.routes = [
            base + "/api/tags": Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b"}]}"#.utf8),
            base + "/api/ps": Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b","context_length":4096}]}"#.utf8),
        ]
        M82RunURLProtocol.hits = []
        let store = makeStore(record: record, sidecar: nil)
        await store.load()
        let configuration = try store.namedConfiguration(connectionID: record.id, modelID: "local-test-9b", refreshNetwork: false)

        let runtime = try M88ReadbackRuntime(requested: 16_384, active: 4_096, estimatedInput: 6_000)
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: configuration.provider,
                                       configuration: { configuration })
        var refreshCalls = 0
        var releaseRefresh = false
        pane.quietNamedServerLimitRefresh = { connectionID, modelID in
            refreshCalls += 1
            XCTAssertEqual(connectionID, record.id, "Only the connection in use is read")
            while !releaseRefresh { await Task.yield() }
            return await store.refreshNamedServerLimitQuietly(connectionID: connectionID, modelID: modelID)
        }

        pane.draft = String(repeating: "Please summarize this long note. ", count: 700)
        XCTAssertTrue(pane.send(), pane.errorMessage ?? "send refused")
        XCTAssertEqual(pane.quietNamedServerLimitReadCount, 1, "Run start must trigger the quiet read")
        XCTAssertNil(pane.serverTruncationNotice, "Send returned without waiting for the quiet read")

        releaseRefresh = true
        for _ in 0..<400 where pane.serverTruncationNotice == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(refreshCalls, 1)
        let notice = try XCTUnwrap(pane.serverTruncationNotice, "Notice must appear when the reported size is smaller than the sent request")
        XCTAssertTrue(notice.contains("may have cut"), notice)
        XCTAssertTrue(notice.contains("local-test-9b"), notice)
        XCTAssertGreaterThanOrEqual(pane.quietNamedServerLimitReadCount, 2, "The read runs again after the first reply")
    }

    func testReportedServerLimitSurvivesRestart() async throws {
        let record = makeRecord()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("m82-sidecar-\(UUID().uuidString)", isDirectory: true)
        let sidecar = dir.appendingPathComponent("reported-limits.json")
        defer { try? FileManager.default.removeItem(at: dir) }
        M82RunURLProtocol.routes = [
            base + "/api/tags": Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b"}]}"#.utf8),
            base + "/api/ps": Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b","context_length":4096}]}"#.utf8),
        ]
        let first = makeStore(record: record, sidecar: sidecar)
        await first.load()
        let reported = await first.refreshNamedServerLimitQuietly(connectionID: record.id, modelID: "local-test-9b")
        XCTAssertEqual(reported, 4_096)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))

        let restarted = makeStore(record: record, sidecar: sidecar)
        await restarted.load()
        XCTAssertEqual(restarted.namedReportedLimit(connectionID: record.id, modelID: "local-test-9b"), 4_096,
                       "The reported limit must survive a restart")
    }
}

import Foundation
import XCTest
@testable import FusionMac

final class NativeNamedModelCatalogTests: XCTestCase {
    private struct Fixture: Decodable { let port: Int; let down: Int }

    func testExactEndpointCatalogsWithAndWithoutKeysAndUnavailableServers() async throws {
        guard let root = ProcessInfo.processInfo.environment["FUSION_NAMED_MODEL_FIXTURE"] else {
            throw XCTSkip("The guarded local run supplies a loopback-only fixture.")
        }
        let folder = URL(fileURLWithPath: root, isDirectory: true)
        let fixture = try JSONDecoder().decode(Fixture.self,
            from: Data(contentsOf: folder.appendingPathComponent("catalog-fixture.json")))
        let base = "http://127.0.0.1:\(fixture.port)"
        let client = NativeModelCatalogClient()
        let inputs: [(String, NativeNamedModelConnectionType, String?, Set<String>)] = [
            ("lm", .openAICompatible, nil, ["shared"]),
            ("vllm", .openAICompatible, "synthetic-alpha", ["shared", "alpha"]),
            ("vllm", .openAICompatible, "synthetic-beta", ["shared", "beta"]),
            ("ollama", .ollama, nil, ["shared"]),
            ("anthropic", .anthropicCompatible, "synthetic-alpha", ["shared"]),
        ]
        for (path, type, key, expected) in inputs {
            let rows = try await client.discoveredModels(kind: type.legacyKind, baseURL: base + "/" + path,
                apiKey: key, gate: nil, namedType: type)
            XCTAssertEqual(Set(rows.map(\.id)), expected)
        }
        for endpoint in [base + "/manual", base + "/redirect", "http://127.0.0.1:\(fixture.down)"] {
            do {
                _ = try await client.discoveredModels(kind: .custom, baseURL: endpoint,
                    apiKey: "synthetic-alpha", gate: nil, namedType: .openAICompatible)
                XCTFail("Unavailable and redirecting lists must fail.")
            } catch {}
        }
        let log = try String(contentsOf: folder.appendingPathComponent("catalog-requests.jsonl"), encoding: .utf8)
        XCTAssertFalse(log.contains("unexpected-target"))
        XCTAssertFalse(log.contains("synthetic-alpha"))
        XCTAssertFalse(log.contains("synthetic-beta"))
    }
}

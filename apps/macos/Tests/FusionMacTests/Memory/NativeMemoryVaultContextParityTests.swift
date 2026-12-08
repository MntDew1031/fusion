import Foundation
import XCTest
@testable import FusionMac

final class NativeMemoryVaultContextParityTests: XCTestCase {
    private struct Fixture: Decodable {
        struct File: Decodable {
            let path: String
            let content: String?
            let repeatCharacter: String?
            let repeatCount: Int?
        }
        struct Scenario: Decodable {
            let workspaceKey: String
            let canInspect: Bool
            let loadedPaths: [String]
            let omittedPaths: [String]
            let expected: String
        }
        let folders: [String]
        let files: [File]
        let pins: [String]
        let defaultWriteFolder: String
        let cases: [Scenario]
    }

    func testFullPinnedContextMatchesWebFormatterBytes() async throws {
        let fixtureURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/memory-vault-context-parity.json")
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: fixtureURL))
        let root = URL(fileURLWithPath: "/private/tmp/fusion-vault-context-parity-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try NativeMemoryVault(url: root)
        for folder in fixture.folders { try await vault.makeFolder(folder) }
        for file in fixture.files {
            let text: String
            if let content = file.content { text = content }
            else { text = String(repeating: try XCTUnwrap(file.repeatCharacter), count: try XCTUnwrap(file.repeatCount)) }
            _ = try await vault.save(file.path, text: text, expectedHash: nil)
        }
        for path in fixture.pins { try await vault.togglePin(path) }
        try await vault.setDefault(fixture.defaultWriteFolder)

        for scenario in fixture.cases {
            let context = try await vault.context(workspaceKey: scenario.workspaceKey, canInspect: scenario.canInspect)
            XCTAssertEqual(context.loaded.map(\.path), scenario.loadedPaths)
            XCTAssertEqual(context.omitted, scenario.omittedPaths)
            XCTAssertEqual(Data(context.formatted.utf8), Data(scenario.expected.utf8),
                           "Full context bytes differ from web formatter for workspace \(scenario.workspaceKey), canInspect=\(scenario.canInspect)")
        }
    }
}

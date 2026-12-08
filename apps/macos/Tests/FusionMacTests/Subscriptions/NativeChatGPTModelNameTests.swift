import Foundation
import XCTest
@testable import FusionMac

/// 57D: ChatGPT models are shown by the provider's own display name in one form.
/// Settings (NativeChatGPTSettingsSection) and the picker (ChatModelPicker) both
/// read NativeCodexModel.displayName, so the form is fixed where models are made.
final class NativeChatGPTModelNameTests: XCTestCase {
    func testBothCatalogSourcesShowOneConsistentNameForm() throws {
        let rows: [(slug: String, name: String, shown: String)] = [
            ("gpt-6.1-terra", "GPT-6.1 Terra", "GPT-6.1 Terra"),
            ("gpt-6.1-sol", "GPT-6.1-Sol", "GPT-6.1 Sol"),
            ("gpt-5.4-mini", "GPT-5.4-Mini", "GPT-5.4 Mini"),
            ("gpt-5.5", "GPT-5.5", "GPT-5.5"),
            ("auto-review", "Codex Auto Review", "Codex Auto Review")
        ]
        let catalog = try JSONSerialization.data(withJSONObject: ["models": rows.map {
            ["slug": $0.slug, "display_name": $0.name, "visibility": "list"]
        }])
        let page = try JSONSerialization.data(withJSONObject: ["data": rows.map {
            ["id": $0.slug, "displayName": $0.name, "model": $0.slug]
        }])
        let fromCatalog = try NativeChatGPTCatalogClient.parse(catalog)
        let fromCodex = try NativeCodexModel.parsePage(page).models
        for models in [fromCatalog, fromCodex] {
            XCTAssertEqual(models.map(\.displayName), rows.map(\.shown))
            XCTAssertEqual(models.map(\.id), rows.map(\.slug), "Identity stays the provider's exact id")
        }
        XCTAssertEqual(fromCatalog.map(\.displayName), fromCodex.map(\.displayName))
    }
}

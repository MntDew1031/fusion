import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeExtensionsStoreTests: XCTestCase {
    func testSaveNamesDuplicateServerAndMissingCredential() async throws {
        let root = try ProjectDirectoryFixture()
        let store = NativeExtensionsStore(root: root.root, owner: LocalProfileID(), credentials: ExtensionTestCredentials())
        await store.load()
        let server = NativeMCPServer(name: "hindsight", url: "http://127.0.0.1:9/mcp")
        try await store.save(server, replacing: nil, secret: nil)

        let duplicate = NativeMCPServer(name: server.name, url: server.url)
        do {
            try await store.save(duplicate, replacing: nil, secret: nil)
            XCTFail("Duplicate MCP server name was accepted")
        } catch {
            XCTAssertEqual(error as? NativeMCPError, .duplicateName)
        }
        let authenticated = NativeMCPServer(name: "other", url: server.url, authType: .bearer)
        do {
            try await store.save(authenticated, replacing: nil, secret: nil)
            XCTFail("MCP server with a missing credential was accepted")
        } catch {
            XCTAssertEqual(error as? NativeMCPError, .invalidCredential)
        }
        XCTAssertEqual(store.catalog.servers, [server])
    }

    func test74EReadOnlyMCPAutoCheckKeepsUnclassifiedAndDestructiveCallsInReview() {
        let read = NativeMCPTool(name: "lookup", description: "Synthetic read", readOnly: true)
        let destructive = NativeMCPTool(name: "erase", description: "Synthetic mutation", readOnly: true, destructive: true)
        let unclassified = NativeMCPTool(name: "send", description: "Synthetic unknown")
        XCTAssertEqual(NativeExtensionApprovalPolicy.decision(for: read, mode: .askForApproval), .automatic)
        XCTAssertEqual(NativeExtensionApprovalPolicy.decision(for: read, mode: .approveForMe), .automatic)
        XCTAssertEqual(NativeExtensionApprovalPolicy.decision(for: read, mode: .fullAccess),
                       .review(reason: "This connector requires permission to send the request."))
        XCTAssertEqual(NativeExtensionApprovalPolicy.decision(for: destructive, mode: .approveForMe),
                       .review(reason: "This MCP tool is marked destructive."))
        XCTAssertEqual(NativeExtensionApprovalPolicy.decision(for: unclassified, mode: .approveForMe),
                       .review(reason: "This MCP tool is not marked read-only."))
    }

    func testProjectionIsScopedByProjectAllowlistAndRouteWithNoCredentialMetadata() async throws {
        let root = try ProjectDirectoryFixture()
        let credentials = ExtensionTestCredentials()
        let owner = LocalProfileID()
        let store = NativeExtensionsStore(root: root.root, owner: owner, credentials: credentials)
        await store.load()
        let project = try NativeChatProjectReference(key: String(repeating: "a", count: 64), displayName: "Fixture A")
        let other = try NativeChatProjectReference(key: String(repeating: "b", count: 64), displayName: "Fixture B")
        let secret = "Synthetic-\(UUID().uuidString)"
        let server = NativeMCPServer(name: "fixture", url: "http://127.0.0.1:9/mcp", authType: .bearer,
            enabledWorkspaceKeys: [project.key])
        try await store.save(server, replacing: nil, secret: secret)
        let saved = try XCTUnwrap(store.catalog.servers.first)
        let savedSecret = try await credentials.load(for: saved)
        XCTAssertTrue(savedSecret == secret)
        try await store.editServer(saved) {
            $0.discoveredTools = [.init(name: "allowed", description: "First fixture tool"),
                                  .init(name: "excluded", description: "Second fixture tool"),
                                  .init(name: "missing", description: "Unavailable", available: false)]
            $0.allowedToolNames = ["allowed", "missing"]
        }
        let skill = NativeExtensionSkill(name: "fixture-skill", description: "Test scope", instructions: "Fixture guidance.",
            enabledProjectKeys: [project.key])
        try await store.save(skill)
        let binding = try XCTUnwrap(store.binding(project: project, provider: .custom, allowsTools: true, isCurrent: { true }))
        XCTAssertEqual(binding.configuration.tools.map(\.toolName), ["allowed"])
        XCTAssertEqual(binding.configuration.skills.map(\.name), [skill.name])
        XCTAssertNil(try store.binding(project: other, provider: .openai, allowsTools: true, isCurrent: { true }))
        for route in [NativeLocalProviderKind.codex, .claude] {
            XCTAssertNil(try store.binding(project: project, provider: route, allowsTools: true, isCurrent: { true }))
        }
        let request = try NativeRuntimeGenerateRequest(prompt: "fixture", provider: .developerDefault, extensionBinding: binding)
        let wire = try NativeRuntimeWireCodec.generate(request)
        let catalog = try Data(contentsOf: root.root.appendingPathComponent("extensions/extensions.json"))
        XCTAssertTrue(!wire.containsSubsequence(Data(secret.utf8)) && !catalog.containsSubsequence(Data(secret.utf8)))
        XCTAssertNil(wire.range(of: Data(saved.url.utf8)))
        let fromDisk = NativeExtensionsStore(root: root.root, owner: owner, credentials: credentials)
        await fromDisk.load()
        XCTAssertEqual(fromDisk.catalog, store.catalog)
    }

    func testDeleteRequiresMatchingReviewedItem() async throws {
        let root = try ProjectDirectoryFixture()
        let store = NativeExtensionsStore(root: root.root, owner: LocalProfileID(), credentials: ExtensionTestCredentials())
        await store.load()
        let skill = NativeExtensionSkill(name: "fixture", description: "Description", instructions: "Instructions")
        try await store.save(skill)
        var stale = skill
        stale.description = "Stale description"
        do { try await store.delete(.skill(stale)); XCTFail("Stale delete accepted") }
        catch NativeExtensionsError.changed {}
        XCTAssertEqual(store.catalog.skills, [skill])
        try await store.delete(.skill(skill))
        XCTAssertTrue(store.catalog.skills.isEmpty)
    }
}

private extension Data {
    func containsSubsequence(_ bytes: Data) -> Bool { range(of: bytes) != nil }
}

private actor ExtensionTestCredentials: NativeMCPCredentialVault {
    private var value: String?
    func load(for server: NativeMCPServer) async throws -> String? { value }
    func save(_ credential: String?, for server: NativeMCPServer) async throws { value = credential }
}

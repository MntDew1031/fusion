import CryptoKit
import Foundation
import FusionCore

enum NativePreviewScriptCatalog {
    struct Script: Equatable, Identifiable, Sendable {
        let name: String
        let manager: String
        fileprivate let digest: SHA256.Digest
        var id: String { name }
        var command: String { "\(manager) run \(name)" }
    }

    private struct Package: Decodable {
        let packageManager: String?
        let scripts: [String: String]?
    }

    private static let manifestLimit = 256 * 1024
    private static let eligibleName = #"(?i)\A(dev|start|preview|serve)(?:[:_-][A-Za-z0-9:_-]+)?\z"#

    static func parse(_ data: Data) throws -> [Script] {
        guard data.count <= manifestLimit else { throw AgentWorkspaceFailure.tooLarge }
        let package = try JSONDecoder().decode(Package.self, from: data)
        let declared = package.packageManager?.split(separator: "@", maxSplits: 1).first ?? "npm"
        let manager = ["pnpm", "yarn", "bun"].contains(declared) ? String(declared) : "npm"
        let names = package.scripts?.keys.sorted() ?? []
        let digest = SHA256.hash(data: data)
        return names.filter { $0.utf8.count <= 80 && $0.range(of: eligibleName, options: .regularExpression) != nil }
            .prefix(12).map { Script(name: $0, manager: manager, digest: digest) }
    }

    static func read(directory: URL, selection: ProjectSelectionContext) throws -> [Script] {
        let root = try AgentWorkspaceRoot(url: directory)
        guard try ProjectDescriptorIdentity.read(root.descriptor.value).fileIdentity == selection.rootIdentity else {
            throw ProjectAccessError.staleSelection
        }
        let package = try root.read(path: "package.json", maximumBytes: manifestLimit)
        return try parse(package.bytes)
    }
}

import Foundation
import FusionCore
import OSLog

private struct NativeMemoryCodingKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

enum NativeMemoryToolLimits {
    static let names = ["memory_inspect", "memory_read", "memory_write"]
    static let maximumCalls = 16
    static let maximumResultBytes = 65_536
    static let maximumResultBytesPerTurn = 262_144
    static let maximumTextBytes = 32_768

    static func validPath(_ path: String, markdown: Bool) -> Bool {
        guard !path.isEmpty, path.utf8.count <= NativeMemoryVault.maximumScopedPathBytes, !path.hasPrefix("/"), !path.contains("\\"),
              !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format }),
              path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && !$0.allSatisfy({ $0 == "." }) }) else { return false }
        return !markdown || path.hasSuffix(".md")
    }

    static func validVaultComponents(_ path: String, directory: Bool) -> Bool {
        (try? NativeMemoryGalaxySnapshotReader.validatePath(
            path.split(separator: "/", omittingEmptySubsequences: false).map(String.init), directory: directory)) != nil
    }
}

struct NativeMemoryConfiguration: Codable, Equatable, Sendable {
    let version: Int
    let grantId: String
    let tools: [String]

    init(grantID: String, tools: [String] = NativeMemoryToolLimits.names) throws {
        guard NativeWorkspaceToolLimits.validID(grantID), !tools.isEmpty,
              Set(tools).count == tools.count, tools.allSatisfy(NativeMemoryToolLimits.names.contains) else {
            throw NativeRuntimeError.unsafeCapabilities
        }
        version = 1; grantId = grantID; self.tools = tools
    }

    private enum CodingKeys: String, CodingKey { case version, grantId, tools }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: NativeMemoryCodingKey.self)
        guard Set(raw.allKeys.map { $0.stringValue }) == ["version", "grantId", "tools"] else {
            throw NativeRuntimeError.malformedResponse
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try values.decode(Int.self, forKey: .version) == 1 else { throw NativeRuntimeError.unsafeCapabilities }
        try self.init(grantID: values.decode(String.self, forKey: .grantId), tools: values.decode([String].self, forKey: .tools))
    }
}

struct NativeMemoryToolArguments: Decodable, Equatable, Sendable {
    let path: String?
    let relativePath: String?
    let text: String?
    let expectedHash: String?
    let destination: String?
    private let shapeError: String?

    struct Refusal: Equatable, Sendable {
        let argument: String
        let rule: String
        let message: String
    }

    private enum CodingKeys: String, CodingKey { case path, relativePath, text, expectedHash, destination }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: NativeMemoryCodingKey.self)
        let allowed = Set(["path", "relativePath", "text", "expectedHash", "destination"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        path = try? values.decode(String.self, forKey: .path)
        relativePath = try? values.decode(String.self, forKey: .relativePath)
        text = try? values.decode(String.self, forKey: .text)
        expectedHash = try? values.decode(String.self, forKey: .expectedHash)
        destination = try? values.decode(String.self, forKey: .destination)
        shapeError = raw.allKeys.first(where: { !allowed.contains($0.stringValue) }).map { _ in "arguments" }
            ?? ["path", "relativePath", "text", "expectedHash", "destination"].first(where: { key in
                let codingKey = NativeMemoryCodingKey(stringValue: key)
                return raw.contains(codingKey) && (try? raw.decode(String.self, forKey: codingKey)) == nil
            })
    }

    func refusal(tool: String, defaultDestination: String? = nil) -> Refusal? {
        func denied(_ argument: String, _ rule: String, _ message: String) -> Refusal {
            .init(argument: argument, rule: rule, message: "\(argument): \(message)")
        }
        func workspaceKeyRefusal(_ path: String, argument: String) -> Refusal? {
            let parts = path.split(separator: "/")
            guard parts.first == "workspaces",
                  parts.count < 2 || !NativeMemoryVault.validWorkspaceKey(parts[1]) else { return nil }
            return denied(argument, "invalid-workspace-key",
                          "In workspaces/<key>/, use a key of 1 to 80 ASCII letters, digits, hyphens, or underscores.")
        }
        if let shapeError {
            switch shapeError {
            case "relativePath": return denied("relativePath", "invalid-type", "Use a relative Markdown filename such as note.md below destination.")
            case "text": return denied("text", "invalid-type", "Use a UTF-8 string of at most 32768 bytes without NUL.")
            case "expectedHash": return denied("expectedHash", "invalid-type", "Use the 64-character lowercase SHA256 hash from memory_read, or omit it.")
            case "destination": return denied("destination", "invalid-type", "Use lowercase shared or handoffs, or an existing scoped folder; omit it for the default.")
            case "path": return denied("path", "invalid-type", "Use a vault-relative Markdown path such as shared/note.md.")
            default: return denied("arguments", "unexpected-argument", "Use only the documented arguments; omit unknown arguments.")
            }
        }
        switch tool {
        case "memory_inspect":
            if path != nil || relativePath != nil || text != nil || expectedHash != nil || destination != nil {
                return denied("arguments", "unexpected-argument", "memory_inspect accepts no arguments.")
            }
        case "memory_read":
            guard let path, NativeMemoryToolLimits.validPath(path, markdown: true),
                  NativeMemoryToolLimits.validVaultComponents(path, directory: false),
                  ["shared", "handoffs", "workspaces"].contains(path.split(separator: "/").first.map(String.init) ?? ""),
                  path.split(separator: "/").count >= (path.hasPrefix("workspaces/") ? 3 : 2) else {
                return denied("path", "invalid-note-path", "Use a vault-relative Markdown path such as shared/note.md; no traversal or absolute path.")
            }
            if let refusal = workspaceKeyRefusal(path, argument: "path") { return refusal }
            if relativePath != nil || text != nil || expectedHash != nil || destination != nil {
                return denied("arguments", "unexpected-argument", "memory_read accepts only path.")
            }
        case "memory_write":
            if path != nil { return denied("path", "unexpected-argument", "Use relativePath for memory_write; omit path.") }
            guard let relativePath, NativeMemoryToolLimits.validPath(relativePath, markdown: true),
                  NativeMemoryToolLimits.validVaultComponents(relativePath, directory: false),
                  relativePath.utf8.count <= 180,
                  !["shared", "handoffs", "workspaces"].contains(relativePath.split(separator: "/").first.map(String.init) ?? "") else {
                return denied("relativePath", "invalid-relative-note-path", "Use a Markdown filename such as note.md below destination; do not include shared/, handoffs/, or workspaces/.")
            }
            guard let text, text.utf8.count <= NativeMemoryToolLimits.maximumTextBytes, !text.contains("\0") else {
                return denied("text", "invalid-text", "Use a UTF-8 string of at most 32768 bytes without NUL.")
            }
            if let expectedHash, expectedHash.range(of: "^[a-f0-9]{64}$", options: .regularExpression) == nil {
                return denied("expectedHash", "invalid-hash", "Use the 64-character lowercase SHA256 hash from memory_read, or omit it when creating a note.")
            }
            if let destination, !(NativeMemoryToolLimits.validPath(destination, markdown: false) &&
                NativeMemoryToolLimits.validVaultComponents(destination, directory: true) &&
                (destination == "shared" || destination == "handoffs" || destination.hasPrefix("shared/") ||
                 destination.hasPrefix("handoffs/") || destination.hasPrefix("workspaces/"))) {
                return denied("destination", "invalid-scope-folder", "Use lowercase shared, handoffs, or an existing folder below shared/, handoffs/, or workspaces/; for Handoffs use handoffs.")
            }
            if let base = destination ?? defaultDestination {
                if let refusal = workspaceKeyRefusal(base, argument: "destination") { return refusal }
                let path = base + "/" + relativePath
                if !NativeMemoryToolLimits.validPath(path, markdown: true) {
                    return denied("relativePath", "combined-path-length",
                                  "Use a shorter destination or filename, at most 240 UTF-8 bytes together including the slash.")
                }
                if !NativeMemoryToolLimits.validVaultComponents(path, directory: false) {
                    return denied("relativePath", "combined-path-depth",
                                  "Use fewer folders so the complete path has at most \(NativeMemoryGalaxyLimits.maximumDepth) components.")
                }
            }
        default: return nil
        }
        return nil
    }

    func validate(tool: String) throws {
        guard refusal(tool: tool) == nil else { throw NativeRuntimeError.malformedResponse }
        switch tool {
        case "memory_inspect":
            guard path == nil, relativePath == nil, text == nil, expectedHash == nil, destination == nil else { throw NativeRuntimeError.malformedResponse }
        case "memory_read":
            guard let path, NativeMemoryToolLimits.validPath(path, markdown: true), relativePath == nil,
                  text == nil, expectedHash == nil, destination == nil else { throw NativeRuntimeError.malformedResponse }
        case "memory_write":
            guard path == nil, let relativePath, NativeMemoryToolLimits.validPath(relativePath, markdown: true),
                  let text, text.utf8.count <= NativeMemoryToolLimits.maximumTextBytes, !text.contains("\0"),
                  expectedHash == nil || expectedHash!.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
                  destination == nil || (NativeMemoryToolLimits.validPath(destination!, markdown: false) &&
                    (destination == "shared" || destination == "handoffs" || destination!.hasPrefix("shared/") ||
                     destination!.hasPrefix("handoffs/") || destination!.hasPrefix("workspaces/"))) else {
                throw NativeRuntimeError.malformedResponse
            }
        default: throw NativeRuntimeError.unsafeCapabilities
        }
    }
}

struct NativeMemoryToolCall: Equatable, Sendable {
    let callID: String
    let grantID: String
    let toolName: String
    let arguments: NativeMemoryToolArguments

    func validateGrant(configuration: NativeMemoryConfiguration) throws {
        guard NativeWorkspaceToolLimits.validID(callID), grantID == configuration.grantId,
              configuration.tools.contains(toolName) else { throw NativeRuntimeError.unsafeCapabilities }
    }

    func validate(configuration: NativeMemoryConfiguration) throws {
        try validateGrant(configuration: configuration)
        try arguments.validate(tool: toolName)
    }
}

struct NativeMemoryToolResult: Sendable {
    let success: Bool
    let output: String
}

/// Serializes a bounded native frame write with replacement or Forget of its exact bookmark.
final class NativeMemoryGrantPublicationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var current = true

    func revoke() { lock.withLock { current = false } }
    var isCurrent: Bool { lock.withLock { current } }

    func publish(_ write: () throws -> Void) throws -> Bool {
        try lock.withLock {
            guard current else { return false }
            try write()
            return true
        }
    }
}

/// Native-only snapshot of one profile's chosen vault. Only configuration is
/// encoded to the child; the bookmark and vault actor remain in this process.
final class NativeMemoryRunBinding: @unchecked Sendable, Equatable {
    static func == (lhs: NativeMemoryRunBinding, rhs: NativeMemoryRunBinding) -> Bool { lhs === rhs }
    static let vaultChangedRefusal = "Memory vault changed. Retry this action."
    private static let logger = Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "MemoryToolRefusal")
    let configuration: NativeMemoryConfiguration
    let fence: NativeWorkspacePublicationFence
    let selectionFence: NativeWorkspacePublicationFence
    let grantPublication = NativeMemoryGrantPublicationGate()
    private let profile: LocalProfileID
    private let record: NativeMemoryGalaxyBookmarks.Record
    private let chatDestination: String?
    private let workspaceKey: String
    private let access: NativeMemoryVaultAccess
    private let afterRead: (@Sendable () async -> Void)?
    private let receiptLock = NSLock()
    private var publishedReadPaths = Set<String>()
    private var publishedPinnedPaths = Set<String>()
    private var onSelectionRevoked: (@Sendable () -> Void)?

    @MainActor init(profile: LocalProfileID, record: NativeMemoryGalaxyBookmarks.Record, destination: String?,
                    workspaceKey: String,
                    access: NativeMemoryVaultAccess = .shared,
                    afterRead: (@Sendable () async -> Void)? = nil) throws {
        guard record.profileID == profile,
              destination == nil || NativeMemoryToolLimits.validPath(destination!, markdown: false) else {
            throw NativeRuntimeError.unsafeCapabilities
        }
        configuration = try NativeMemoryConfiguration(grantID: UUID().uuidString.lowercased())
        fence = try NativeWorkspacePublicationFence(grantID: configuration.grantId)
        selectionFence = try NativeWorkspacePublicationFence(grantID: configuration.grantId)
        self.profile = profile; self.record = record; chatDestination = destination
        self.workspaceKey = workspaceKey
        self.access = access; self.afterRead = afterRead
        _ = try access.bookmarks.observe(record, owner: self) { [weak self, grantPublication, selectionFence] in
            grantPublication.revoke(); selectionFence.revoke()
            guard let self else { return }
            let action = self.receiptLock.withLock { self.onSelectionRevoked }
            action?()
        }
    }

    func cancel() { fence.revoke() }

    func onRevoked(_ action: @escaping @Sendable () -> Void) {
        receiptLock.withLock { onSelectionRevoked = action }
        if !grantPublication.isCurrent { action() }
    }

    func loadPinnedContext() async throws -> NativeMemoryVault.PinnedContext {
        guard grantPublication.isCurrent, !Task.isCancelled else { throw NativeMemoryVault.Failure.unavailable }
        let vault = try await access.vault(profile, matching: record)
        let context = try await vault.context(workspaceKey: workspaceKey, canInspect: false)
        try await access.bookmarks.requireCurrent(record, profile: profile)
        guard grantPublication.isCurrent, !Task.isCancelled else { throw NativeMemoryVault.Failure.unavailable }
        return context
    }

    func recordPublishedRead(_ path: String) { receiptLock.withLock { publishedReadPaths.insert(path) } }
    func recordPublishedPins(_ paths: [String]) { receiptLock.withLock { publishedPinnedPaths.formUnion(paths) } }

    @MainActor func citationReceipt() -> (vaultID: UUID, paths: [String])? {
        guard grantPublication.isCurrent,
              (try? access.bookmarks.requireCurrent(record, profile: profile)) != nil else { return nil }
        let paths = receiptLock.withLock { publishedReadPaths.union(publishedPinnedPaths).sorted() }
        return (record.id, paths)
    }

    private func refusalResult(_ refusal: NativeMemoryToolArguments.Refusal, tool: String) -> NativeMemoryToolResult {
        Self.logger.notice("tool=\(tool, privacy: .public) argument=\(refusal.argument, privacy: .public) rule=\(refusal.rule, privacy: .public)")
        return .init(success: false, output: refusal.message)
    }

    func execute(_ call: NativeMemoryToolCall) async -> NativeMemoryToolResult {
        do {
            try call.validateGrant(configuration: configuration)
            if let refusal = call.arguments.refusal(tool: call.toolName, defaultDestination: chatDestination) {
                return refusalResult(refusal, tool: call.toolName)
            }
            guard fence.authorize(grantID: configuration.grantId), !Task.isCancelled else { throw NativeRuntimeError.cancelled }
            let vault = try await access.vault(profile, matching: record)
            let data: Data
            switch call.toolName {
            case "memory_inspect":
                data = try JSONEncoder().encode(try await vault.entries())
            case "memory_read":
                data = try JSONEncoder().encode(try await vault.read(call.arguments.path!))
            case "memory_write":
                let destination: String
                if let explicit = call.arguments.destination ?? chatDestination { destination = explicit }
                else if workspaceKey.isEmpty { destination = try await vault.configuration().defaultFolder }
                else { destination = try await vault.defaultWriteFolder(workspaceKey: workspaceKey) }
                if let refusal = call.arguments.refusal(tool: call.toolName, defaultDestination: destination) {
                    return refusalResult(refusal, tool: call.toolName)
                }
                let document = try await vault.writeFromAgent(call.arguments.relativePath!, text: call.arguments.text!,
                    expectedHash: call.arguments.expectedHash, destination: destination,
                    authorize: .init(fence: fence, grantID: configuration.grantId))
                data = try JSONEncoder().encode(document)
                await access.bookmarks.noteDidChange(in: record)
            default: throw NativeRuntimeError.unsafeCapabilities
            }
            await afterRead?()
            guard fence.authorize(grantID: configuration.grantId), !Task.isCancelled,
                  data.count <= NativeMemoryToolLimits.maximumResultBytes else { throw NativeRuntimeError.cancelled }
            return .init(success: true, output: String(decoding: data, as: UTF8.self))
        } catch {
            let detail = (error as? NativeMemoryVault.Failure)?.errorDescription
                ?? "Memory action failed. Check the selected vault and note state before retrying."
            return .init(success: false, output: detail)
        }
    }
}

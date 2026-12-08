import Foundation
import FusionCore

enum NativeMemoryGalaxyError: String, Error, Sendable {
    case notSelected, hostedUnsupported, unsafeRoot, permissionLost, stale, unsupportedRuntime, savedVaultUnavailable
    case invalidSnapshot, tooLarge, cancelled, deadline, unavailable

    var message: String {
        switch self {
        case .notSelected: "Choose an existing local Memory vault."
        case .savedVaultUnavailable: "Saved vault is stale, moved, or cannot be restored. Choose vault again."
        case .hostedUnsupported: "Hosted Memory is unavailable here. Choose a local vault."
        case .unsafeRoot: "This folder cannot be used as a local Memory vault."
        case .permissionLost: "Access to this vault was lost. Choose it again."
        case .stale: "The vault changed during the scan. Refresh to try again."
        case .unsupportedRuntime: "This version cannot build a Memory Galaxy."
        case .invalidSnapshot: "The Memory Galaxy result was invalid. Refresh to try again."
        case .tooLarge: "This vault exceeds the current Memory Galaxy limits."
        case .cancelled: "The Memory Galaxy scan was cancelled."
        case .deadline: "The Memory Galaxy scan timed out. Refresh to try again."
        case .unavailable: "The Memory Galaxy is unavailable. Refresh to try again."
        }
    }
}

struct MemoryGalaxyResultV2: Codable, Sendable {
    enum Status: String, Codable, Sendable { case complete, partial }
    enum VaultLayout: String, Codable, Sendable { case fusion, markdown }
    enum Scope: String, Codable, Sendable { case shared, handoffs, workspace, vault }
    struct Skipped: Codable, Sendable, Equatable {
        var hiddenEntries: Int = 0
        var nodeModules: Int = 0
        var symlinks: Int = 0
        var hardLinkedMarkdown: Int = 0
        var nonMarkdownFiles: Int = 0
        var unsupportedEntries: Int = 0
        var total: Int { hiddenEntries + nodeModules + symlinks + hardLinkedMarkdown + nonMarkdownFiles + unsupportedEntries }
    }
    enum Kind: String, Codable, Sendable { case scope, workspace, folder, note }
    enum EdgeKind: String, Codable, Sendable { case hierarchy, reference }
    enum ParseState: String, Codable, Sendable {
        case parsed, documentLimit, byteLimit, fileTooLarge, invalidUTF8
    }

    struct Omissions: Codable, Sendable {
        let documentLimit: Int
        let byteLimit: Int
        let fileTooLarge: Int
        let invalidUTF8: Int
        var total: Int { documentLimit + byteLimit + fileTooLarge + invalidUTF8 }
    }

    struct Parse: Codable, Sendable {
        let eligibleDocuments: Int
        let parsedDocuments: Int
        let parsedUTF8Bytes: Int
        let readUTF8Bytes: Int
        let omitted: Omissions
    }

    struct Node: Codable, Identifiable, Sendable {
        let id: String
        let kind: Kind
        let scope: Scope
        let label: String
        let path: String
        let parentId: String?
        let workspaceKey: String?
        let size: Int?
        let updatedAt: Int?
        let referenceCount: Int
        let parseState: ParseState?
    }

    struct Edge: Codable, Identifiable, Sendable {
        let id: String
        let source: String
        let target: String
        let kind: EdgeKind
    }

    let version: Int
    let snapshotId: String
    let generatedAt: Int
    let status: Status
    let parse: Parse
    let inventoryComplete: Bool
    let noteCount: Int
    let folderCount: Int
    let nodes: [Node]
    let edges: [Edge]

    let layout: VaultLayout
    let skipped: Skipped
    let unresolvedLinks: Int

    init(version: Int, snapshotId: String, generatedAt: Int, status: Status, parse: Parse,
         inventoryComplete: Bool, noteCount: Int, folderCount: Int, nodes: [Node], edges: [Edge],
         layout: VaultLayout = .fusion, skipped: Skipped = .init(), unresolvedLinks: Int = 0) {
        self.version = version; self.snapshotId = snapshotId; self.generatedAt = generatedAt
        self.status = status; self.parse = parse; self.inventoryComplete = inventoryComplete
        self.noteCount = noteCount; self.folderCount = folderCount; self.nodes = nodes; self.edges = edges
        self.layout = layout; self.skipped = skipped; self.unresolvedLinks = unresolvedLinks
    }

    static func decode(_ bytes: Data) throws -> Self {
        guard bytes.count <= NativeMemoryGalaxyLimits.maximumOutputBytes else { throw NativeMemoryGalaxyError.tooLarge }
        do {
            try StrictLocalJSONDocument.validate(bytes)
            let raw = try JSONSerialization.jsonObject(with: bytes)
            try exactKeys(raw, ["version", "snapshotId", "generatedAt", "status", "parse", "inventoryComplete", "noteCount", "folderCount", "nodes", "edges", "layout", "skipped", "unresolvedLinks"])
            let object = try dictionary(raw)
            try exactKeys(object["skipped"], ["hiddenEntries", "nodeModules", "symlinks", "hardLinkedMarkdown", "nonMarkdownFiles", "unsupportedEntries"])
            try exactKeys(object["parse"], ["eligibleDocuments", "parsedDocuments", "parsedUTF8Bytes", "readUTF8Bytes", "omitted"])
            try exactKeys(try dictionary(object["parse"])["omitted"], ["documentLimit", "byteLimit", "fileTooLarge", "invalidUTF8"])
            for rawNode in try array(object["nodes"]) {
                try exactKeys(rawNode, ["id", "kind", "scope", "label", "path", "parentId", "workspaceKey", "size", "updatedAt", "referenceCount", "parseState"],
                              required: ["id", "kind", "scope", "label", "path", "referenceCount"])
                guard !(try dictionary(rawNode)).values.contains(where: { $0 is NSNull }) else {
                    throw NativeMemoryGalaxyError.invalidSnapshot
                }
            }
            for rawEdge in try array(object["edges"]) {
                try exactKeys(rawEdge, ["id", "source", "target", "kind"])
            }
            let result = try JSONDecoder().decode(Self.self, from: bytes)
            try result.validate()
            return result
        } catch let error as NativeMemoryGalaxyError {
            throw error
        } catch {
            throw NativeMemoryGalaxyError.invalidSnapshot
        }
    }

    func validate() throws {
        func require(_ value: Bool) throws {
            if Task.isCancelled { throw NativeMemoryGalaxyError.cancelled }
            if !value { throw NativeMemoryGalaxyError.invalidSnapshot }
        }
        try require(version == 2 && UUID(uuidString: snapshotId)?.uuidString.lowercased() == snapshotId)
        try require(generatedAt >= 0 && inventoryComplete && nodes.count <= NativeMemoryGalaxyLimits.maximumNodes && edges.count <= NativeMemoryGalaxyLimits.maximumEdges)
        let p = parse
        try require(p.eligibleDocuments >= 0 && p.parsedDocuments >= 0 && p.parsedDocuments <= NativeMemoryGalaxyLimits.maximumNotes)
        try require(p.parsedUTF8Bytes >= 0 && p.parsedUTF8Bytes <= p.readUTF8Bytes && p.readUTF8Bytes <= NativeMemoryGalaxyLimits.maximumReadBytes)
        try require([p.eligibleDocuments, noteCount, folderCount, p.omitted.documentLimit, p.omitted.byteLimit,
                     p.omitted.fileTooLarge, p.omitted.invalidUTF8].allSatisfy { (0...NativeMemoryGalaxyLimits.maximumNodes).contains($0) })
        try require(p.eligibleDocuments == noteCount && p.parsedDocuments + p.omitted.total == noteCount)
        try require(p.omitted.documentLimit == 0 && p.omitted.byteLimit == 0 && noteCount <= NativeMemoryGalaxyLimits.maximumNotes)
        try require(status == (p.parsedDocuments == noteCount ? .complete : .partial))
        try require(noteCount >= 0 && folderCount >= 0 && noteCount + folderCount == nodes.count)

        try require(generatedAt <= 9_007_199_254_740_991 && unresolvedLinks >= 0 && unresolvedLinks <= NativeMemoryGalaxyLimits.maximumReadBytes)
        try require([skipped.hiddenEntries, skipped.nodeModules, skipped.symlinks, skipped.hardLinkedMarkdown,
                     skipped.nonMarkdownFiles, skipped.unsupportedEntries].allSatisfy { (0...NativeMemoryGalaxyLimits.maximumEntries).contains($0) })
        try require(skipped.total + nodes.count <= NativeMemoryGalaxyLimits.maximumEntries)
        let expectedLayout: VaultLayout = NativeMemoryGalaxySnapshotReader.isFusionLayout(
            notes: nodes.filter { $0.kind == .note }.map(\.path), directories: nodes.filter { $0.kind != .note }.map(\.path)) ? .fusion : .markdown
        // A writable selection can have no admitted paths from which to infer a layout.
        try require(nodes.isEmpty || layout == expectedLayout)
        let byID = Dictionary(nodes.map { (Data($0.id.utf8), $0) }, uniquingKeysWith: { first, _ in first })
        try require(byID.count == nodes.count && Set(nodes.map { Data($0.path.utf8) }).count == nodes.count)
        try require(Set(edges.map { Data($0.id.utf8) }).count == edges.count)
        try require(nodes.filter { $0.kind == .note }.count == noteCount)
        let omittedStates: [ParseState: Int] = [.documentLimit: p.omitted.documentLimit, .byteLimit: p.omitted.byteLimit,
                                                .fileTooLarge: p.omitted.fileTooLarge, .invalidUTF8: p.omitted.invalidUTF8]
        for (state, count) in omittedStates {
            try require(nodes.filter { $0.parseState == state }.count == count)
        }
        try require(nodes.filter { $0.parseState == .parsed }.count == p.parsedDocuments)
        let parsed = nodes.filter { $0.parseState == .parsed }
        let invalidUTF8 = nodes.filter { $0.parseState == .invalidUTF8 }
        try require((parsed + invalidUTF8).allSatisfy { (0...NativeMemoryGalaxyLimits.maximumNoteBytes).contains($0.size ?? -1) })
        try require(parsed.reduce(0) { $0 + ($1.size ?? 0) } == p.parsedUTF8Bytes)
        try require((parsed + invalidUTF8).reduce(0) { $0 + ($1.size ?? 0) } == p.readUTF8Bytes)

        try require(nodes.filter { $0.parseState == .fileTooLarge }.allSatisfy { ($0.size ?? 0) > NativeMemoryGalaxyLimits.maximumNoteBytes })
        var incoming = [Data: Int](), outgoing = [Data: Int]()
        var hierarchyTargets = Set<Data>()
        for node in nodes {
            try require(Self.validPath(node.path, note: node.kind == .note, vaultTypes: layout == .fusion))
            try require(node.id.utf8.elementsEqual("\(node.kind == .note ? "note" : "folder"):\(node.path)".utf8))
            try require(!node.label.isEmpty && !node.label.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }))
            try require(node.referenceCount >= 0)
            let parts = node.path.split(separator: "/").map(String.init)
            let last = parts[parts.count - 1]
            let expectedLabel: String
            switch layout == .fusion ? node.path : "" {
            case "shared": expectedLabel = "Shared"
            case "handoffs": expectedLabel = "Handoffs"
            case "workspaces": expectedLabel = "Workspaces"
            default:
                if node.kind == .note, let dot = last.lastIndex(of: ".") {
                    expectedLabel = String(last[..<dot])
                } else {
                    expectedLabel = last
                }
            }
            try require(node.label.utf8.elementsEqual(expectedLabel.utf8))
            let expectedScope: Scope = layout == .markdown ? .vault : parts[0] == "shared" ? .shared : parts[0] == "handoffs" ? .handoffs : .workspace
            try require(node.scope == expectedScope)
            let expectedKey = layout == .fusion && parts[0] == "workspaces" && parts.count >= 2 ? parts[1] : nil
            try require(node.workspaceKey?.utf8.elementsEqual(expectedKey?.utf8 ?? "".utf8) ?? (expectedKey == nil))
            let parentPath = parts.dropLast().joined(separator: "/")
            let expectedParent = parentPath.isEmpty ? nil : "folder:\(parentPath)"
            try require(node.parentId?.utf8.elementsEqual(expectedParent?.utf8 ?? "".utf8) ?? (expectedParent == nil))
            if let expectedParent { try require(byID[Data(expectedParent.utf8)] != nil) }
            if node.kind == .note {
                try require(node.parseState != nil && node.size != nil && node.updatedAt != nil)
                try require((0...9_007_199_254_740_991).contains(node.size ?? -1) && (0...9_007_199_254_740_991).contains(node.updatedAt ?? -1))
            } else {
                try require(node.parseState == nil && node.size == nil && node.updatedAt == nil)
                if layout == .fusion && (node.path == "shared" || node.path == "handoffs" || node.path == "workspaces") {
                    try require(node.kind == .scope)
                } else if layout == .fusion && parts[0] == "workspaces" && parts.count == 2 {
                    try require(node.kind == .workspace)
                } else {
                    try require(node.kind == .folder)
                }
            }
        }
        for edge in edges {
            guard let source = byID[Data(edge.source.utf8)], let target = byID[Data(edge.target.utf8)] else {
                throw NativeMemoryGalaxyError.invalidSnapshot
            }
            try require(edge.source.utf8.elementsEqual(source.id.utf8) &&
                        edge.target.utf8.elementsEqual(target.id.utf8))
            switch edge.kind {
            case .hierarchy:
                try require(target.parentId?.utf8.elementsEqual(source.id.utf8) == true &&
                            edge.id.utf8.elementsEqual("hierarchy:\(source.id):\(target.id)".utf8))
                try require(hierarchyTargets.insert(Data(target.id.utf8)).inserted)
            case .reference:
                try require(source.kind == .note && target.kind == .note && Data(source.id.utf8) != Data(target.id.utf8))
                try require(source.parseState == .parsed)
                try require(edge.id.utf8.elementsEqual("reference:\(source.id):\(target.id)".utf8))
                outgoing[Data(source.id.utf8), default: 0] += 1
                incoming[Data(target.id.utf8), default: 0] += 1
            }
        }
        for node in nodes {
            try require((node.parentId == nil) == !hierarchyTargets.contains(Data(node.id.utf8)))
            try require(node.referenceCount == incoming[Data(node.id.utf8), default: 0] + outgoing[Data(node.id.utf8), default: 0])
        }
    }

    static func validPath(_ path: String, note: Bool, vaultTypes: Bool = false) -> Bool {
        do {
            try NativeMemoryGalaxySnapshotReader.validatePath(path.split(separator: "/", omittingEmptySubsequences: false).map(String.init), directory: !note, vaultTypes: vaultTypes)
            return true
        } catch { return false }
    }

    private static func dictionary(_ value: Any?) throws -> [String: Any] {
        guard let value = value as? [String: Any] else { throw NativeMemoryGalaxyError.invalidSnapshot }
        return value
    }

    private static func array(_ value: Any?) throws -> [Any] {
        guard let value = value as? [Any] else { throw NativeMemoryGalaxyError.invalidSnapshot }
        return value
    }

    private static func exactKeys(_ value: Any?, _ allowed: Set<String>, required: Set<String>? = nil) throws {
        let object = try dictionary(value)
        guard Set(object.keys).isSubset(of: allowed), (required ?? allowed).isSubset(of: Set(object.keys)) else {
            throw NativeMemoryGalaxyError.invalidSnapshot
        }
    }
}

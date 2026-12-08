import Darwin
import Foundation
import FusionCore

struct MemoryGalaxySnapshotV2: Encodable, Sendable {
    struct Summary: Encodable, Sendable { let path: String; let size: Int; let updatedAt: Int }
    struct Document: Encodable, Sendable { let path: String; let content: String; let size: Int; let updatedAt: Int }
    struct Omission: Encodable, Sendable { let path: String; let reason: String }
    let version = 2
    let snapshotId: String
    let generatedAt: Int
    let inventory: [Summary]
    let directories: [String]
    let documents: [Document]
    let parse: MemoryGalaxyResultV2.Parse
    let parseOmissions: [Omission]
    let layout: MemoryGalaxyResultV2.VaultLayout
    let skipped: MemoryGalaxyResultV2.Skipped
    init(snapshotId: String, generatedAt: Int, inventory: [Summary], directories: [String],
         documents: [Document], parse: MemoryGalaxyResultV2.Parse, parseOmissions: [Omission],
         layout: MemoryGalaxyResultV2.VaultLayout = .fusion, skipped: MemoryGalaxyResultV2.Skipped = .init()) {
        self.snapshotId = snapshotId; self.generatedAt = generatedAt; self.inventory = inventory
        self.directories = directories; self.documents = documents; self.parse = parse
        self.parseOmissions = parseOmissions; self.layout = layout; self.skipped = skipped
    }
    func encoded() throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= NativeMemoryGalaxyLimits.maximumInputBytes else { throw NativeMemoryGalaxyError.tooLarge }
        return data
    }
}

struct NativeMemoryGalaxyCapture: Sendable {
    let input: MemoryGalaxySnapshotV2
    fileprivate let witness: [Data: ProjectContentMetadata]
    fileprivate let skipped: MemoryGalaxyResultV2.Skipped
}

struct NativeMemoryGalaxySnapshotReader: Sendable {
    let directories: any ReaderFileSystem
    let content: any ProjectContentFileSystem
    init(directories: any ReaderFileSystem = ReaderPOSIXFileSystem(),
         content: any ProjectContentFileSystem = ProjectContentPOSIXFileSystem()) {
        self.directories = directories; self.content = content
    }

    func capture(_ selection: NativeMemoryGalaxySelection, operation: NativeMemoryGalaxyOperation,
                 progress: @Sendable (NativeMemoryGalaxyProgress) -> Void = { _ in }) throws -> NativeMemoryGalaxyCapture {
        try operation.check(); try selection.validate()
        let activity = try selection.budget.reserve([.init(.activeEnumeration), .init(.activeContentRead)], windowID: selection.windowID)
        defer { activity.release() }
        progress(.init(stage: .inventory, completed: 0, total: nil))
        let initial = try inventory(selection, operation: operation, progress: progress)
        let notes = initial.admitted.filter { $0.value.identity.fileType == S_IFREG }.sorted { $0.key.lexicographicallyPrecedes($1.key) }
        let folders = initial.admitted.filter { !$0.key.isEmpty && $0.value.identity.isDirectory }.map { String(decoding: $0.key, as: UTF8.self) }.sorted(by: utf8Less)
        var summaries: [MemoryGalaxySnapshotV2.Summary] = [], documents: [MemoryGalaxySnapshotV2.Document] = []
        var omissions: [MemoryGalaxySnapshotV2.Omission] = []
        var tooLarge = 0, invalid = 0, readBytes = 0, parsedBytes = 0, admittedBytes = 0
        for entry in notes {
            try operation.check()
            let summary = try Self.summary(path: String(decoding: entry.key, as: UTF8.self), metadata: entry.value)
            summaries.append(summary)
            if summary.size <= NativeMemoryGalaxyLimits.maximumNoteBytes {
                guard summary.size <= operation.maximumReadBytes - admittedBytes else { throw NativeMemoryGalaxyError.tooLarge }
                admittedBytes += summary.size
            }
        }
        progress(.init(stage: .reading, completed: 0, total: notes.count))
        var lastProgress = ContinuousClock.now
        for (index, entry) in notes.enumerated() {
            try operation.check()
            let summary = summaries[index]
            let reason: String?
            if summary.size > NativeMemoryGalaxyLimits.maximumNoteBytes { tooLarge += 1; reason = "fileTooLarge" }
            else {
                let bytes = try read(entry.key, expected: entry.value, selection: selection, operation: operation)
                readBytes += bytes.count
                if let text = String(data: bytes, encoding: .utf8) {
                    documents.append(.init(path: summary.path, content: text, size: bytes.count, updatedAt: summary.updatedAt))
                    parsedBytes += bytes.count; reason = nil
                } else { invalid += 1; reason = "invalidUTF8" }
            }
            if let reason { omissions.append(.init(path: summary.path, reason: reason)) }
            if index + 1 == notes.count || ((index + 1).isMultiple(of: 32) && lastProgress.duration(to: .now) >= .milliseconds(100)) {
                progress(.init(stage: .reading, completed: index + 1, total: notes.count)); lastProgress = .now
            }
        }
        try selection.validate(); try operation.check()
        let final = try inventory(selection, operation: operation)
        guard final.witness == initial.witness, final.skipped == initial.skipped else { throw NativeMemoryGalaxyError.stale }
        let layout: MemoryGalaxyResultV2.VaultLayout = selection.vaultTypes || Self.isFusionLayout(notes: summaries.map(\.path), directories: folders) ? .fusion : .markdown
        let input = MemoryGalaxySnapshotV2(snapshotId: UUID().uuidString.lowercased(),
            generatedAt: Int(Date().timeIntervalSince1970 * 1000), inventory: summaries, directories: folders,
            documents: documents, parse: .init(eligibleDocuments: summaries.count, parsedDocuments: documents.count,
                parsedUTF8Bytes: parsedBytes, readUTF8Bytes: readBytes,
                omitted: .init(documentLimit: 0, byteLimit: 0, fileTooLarge: tooLarge, invalidUTF8: invalid)),
            parseOmissions: omissions, layout: layout, skipped: initial.skipped)
        _ = try input.encoded()
        try operation.check()
        progress(.init(stage: .building, completed: 0, total: nil))
        return .init(input: input, witness: initial.witness, skipped: initial.skipped)
    }

    func validate(_ capture: NativeMemoryGalaxyCapture, selection: NativeMemoryGalaxySelection,
                  operation: NativeMemoryGalaxyOperation) throws {
        try operation.check(); try selection.validate()
        let activity = try selection.budget.reserve([.init(.activeEnumeration)], windowID: selection.windowID)
        defer { activity.release() }
        let current = try inventory(selection, operation: operation)
        guard current.witness == capture.witness, current.skipped == capture.skipped else { throw NativeMemoryGalaxyError.stale }
        try selection.validate(); try operation.check()
    }

    private struct Inventory {
        var admitted: [Data: ProjectContentMetadata] = [:]
        var witness: [Data: ProjectContentMetadata] = [:]
        var skipped = MemoryGalaxyResultV2.Skipped()
    }

    private func inventory(_ selection: NativeMemoryGalaxySelection, operation: NativeMemoryGalaxyOperation,
                           progress: @Sendable (NativeMemoryGalaxyProgress) -> Void = { _ in }) throws -> Inventory {
        var result = Inventory(), visited = 0, noteCount = 0
        var lastProgress = ContinuousClock.now
        let root = try content.metadata(of: selection.root.descriptor)
        guard root.identity == selection.root.identity, try content.isLocalAPFS(selection.root.descriptor) else { throw NativeMemoryGalaxyError.unsafeRoot }
        let vaultTypes = selection.vaultTypes
        result.admitted[Data()] = root; result.witness[Data()] = root
        func walk(_ fd: Int32, path: [String], expected: ProjectContentMetadata,
                  slot: ProjectResourceBudget.Reservation) throws {
            let stream: any ReaderDirectoryStream
            do { stream = try directories.makeStream(owning: fd) }
            catch { directories.close(fd); slot.release(); throw error }
            defer { stream.close(); slot.release() }
            guard try content.metadata(of: fd) == expected, try content.isLocalAPFS(fd) else { throw NativeMemoryGalaxyError.stale }
            while let raw = try stream.nextName() {
                try operation.check()
                if raw == Data([46]) || raw == Data([46, 46]) { continue }
                visited += 1; guard visited <= NativeMemoryGalaxyLimits.maximumEntries else { throw NativeMemoryGalaxyError.tooLarge }
                if visited.isMultiple(of: 32), lastProgress.duration(to: .now) >= .milliseconds(100) {
                    progress(.init(stage: .inventory, completed: visited, total: nil)); lastProgress = .now
                }
                if raw.first == 46 { result.skipped.hiddenEntries += 1; continue }
                if raw == Data("node_modules".utf8) { result.skipped.nodeModules += 1; continue }
                if vaultTypes, path.isEmpty, !NativeMemoryVault.scopes.contains(String(decoding: raw, as: UTF8.self)) { continue }
                _ = try ProjectRawName(bytes: raw)
                let metadata = try content.metadata(at: raw, in: fd)
                let prefix = path.isEmpty ? Data() : Data((path.joined(separator: "/") + "/").utf8)
                let key = prefix + raw
                result.witness[key] = metadata
                if metadata.identity.fileType == S_IFLNK { result.skipped.symlinks += 1; continue }
                guard metadata.identity.device == root.identity.device else { throw NativeMemoryGalaxyError.unsafeRoot }
                guard let name = String(data: raw, encoding: .utf8), Data(name.utf8) == raw else {
                    result.skipped.unsupportedEntries += 1; continue
                }
                let isDirectory = metadata.identity.isDirectory
                let ext = (name as NSString).pathExtension.lowercased()
                let isNote = ext == "md" || vaultTypes && NativeMemoryVaultPortability.supportedFileExtensions.contains(ext)
                if !isDirectory, metadata.identity.fileType == S_IFREG {
                    if isNote && metadata.linkCount != 1 { result.skipped.hardLinkedMarkdown += 1; continue }
                    if !isNote { result.skipped.nonMarkdownFiles += 1; continue }
                }
                guard isDirectory || metadata.identity.fileType == S_IFREG else {
                    result.skipped.unsupportedEntries += 1; continue
                }
                let components = path + [name]
                if vaultTypes {
                    let scope = components[0]
                    if (components.count == 1 && !isDirectory) ||
                        (scope == "workspaces" && components.count > 1 &&
                         (!NativeMemoryVault.validWorkspaceKey(components[1][...]) || components.count == 2 && !isDirectory)) {
                        result.skipped.unsupportedEntries += 1
                        continue
                    }
                }
                guard components.count <= NativeMemoryGalaxyLimits.maximumDepth,
                      key.count <= NativeMemoryGalaxyLimits.maximumPathBytes else { throw NativeMemoryGalaxyError.tooLarge }
                do { try Self.validatePath(components, directory: isDirectory, vaultTypes: vaultTypes) }
                catch { result.skipped.unsupportedEntries += 1; continue }
                guard result.admitted.count - 1 < NativeMemoryGalaxyLimits.maximumNodes else { throw NativeMemoryGalaxyError.tooLarge }
                if !isDirectory {
                    noteCount += 1
                    guard noteCount <= NativeMemoryGalaxyLimits.maximumNotes else { throw NativeMemoryGalaxyError.tooLarge }
                }
                result.admitted[key] = metadata
                if isDirectory {
                    let childSlot = try selection.budget.reserve([.init(.fileDescriptor)])
                    let child: Int32
                    do { child = try content.openDirectory(at: raw, in: fd) }
                    catch { childSlot.release(); throw error }
                    try walk(child, path: components, expected: metadata, slot: childSlot)
                    guard try content.metadata(at: raw, in: fd) == metadata else { throw NativeMemoryGalaxyError.stale }
                }
            }
            guard try content.metadata(of: fd) == expected else { throw NativeMemoryGalaxyError.stale }
        }
        let rootSlot = try selection.budget.reserve([.init(.fileDescriptor)])
        let rootFD: Int32
        do { rootFD = try directories.openDirectory(at: Data([46]), in: selection.root.descriptor) }
        catch { rootSlot.release(); throw error }
        try walk(rootFD, path: [], expected: root, slot: rootSlot)
        return result
    }

    private func read(_ path: Data, expected: ProjectContentMetadata, selection: NativeMemoryGalaxySelection,
                      operation: NativeMemoryGalaxyOperation) throws -> Data {
        let names = path.split(separator: 47).map { Data($0) }
        var fd = selection.root.descriptor
        var owned: [(Int32, ProjectResourceBudget.Reservation)] = []
        defer { for (child, slot) in owned.reversed() { content.close(child); slot.release() } }
        for name in names.dropLast() {
            try operation.check()
            let slot = try selection.budget.reserve([.init(.fileDescriptor)])
            do {
                let next = try content.openDirectory(at: name, in: fd)
                owned.append((next, slot)); fd = next
                guard try content.isLocalAPFS(fd), try content.metadata(of: fd).identity.device == selection.root.identity.device else { throw NativeMemoryGalaxyError.unsafeRoot }
            } catch { slot.release(); throw error }
        }
        guard let leaf = names.last else { throw NativeMemoryGalaxyError.invalidSnapshot }
        let slot = try selection.budget.reserve([.init(.fileDescriptor)])
        let file: Int32
        do { file = try content.openFile(at: leaf, in: fd) }
        catch { slot.release(); throw error }
        defer { content.close(file); slot.release() }
        guard try content.metadata(of: file) == expected, expected.identity.fileType == S_IFREG, expected.linkCount == 1 else { throw NativeMemoryGalaxyError.stale }
        var bytes = Data()
        while Int64(bytes.count) < expected.byteCount {
            try operation.check()
            let remaining = Int(expected.byteCount) - bytes.count
            let requested = try operation.reserveRead(maximum: min(8192, remaining))
            let chunk = try content.read(file, offset: bytes.count, count: requested)
            try operation.completeRead(requested: requested, actual: chunk.count)
            guard !chunk.isEmpty else { throw NativeMemoryGalaxyError.stale }
            bytes.append(chunk)
        }
        // No EOF probe: growth is detected by the exact metadata/path witness below,
        // never by reading a byte outside the admitted file/aggregate budget.
        guard Int64(bytes.count) == expected.byteCount, try content.metadata(of: file) == expected,
              try content.metadata(at: leaf, in: fd) == expected else { throw NativeMemoryGalaxyError.stale }
        return bytes
    }

    static func summary(path: String, metadata: ProjectContentMetadata) throws -> MemoryGalaxySnapshotV2.Summary {
        let safe: Int64 = 9_007_199_254_740_991
        guard metadata.byteCount >= 0, metadata.modificationSeconds >= 0,
              (0..<1_000_000_000).contains(metadata.modificationNanoseconds) else { throw NativeMemoryGalaxyError.invalidSnapshot }
        guard metadata.byteCount <= safe, metadata.modificationSeconds <= safe / 1000 else { throw NativeMemoryGalaxyError.tooLarge }
        let millis = metadata.modificationSeconds * 1000 + metadata.modificationNanoseconds / 1_000_000
        guard millis <= safe else { throw NativeMemoryGalaxyError.tooLarge }
        return .init(path: path, size: Int(metadata.byteCount), updatedAt: Int(millis))
    }

    static func validatePath(_ components: [String], directory: Bool, vaultTypes: Bool = false) throws {
        let path = components.joined(separator: "/")
        guard !components.isEmpty, components.count <= NativeMemoryGalaxyLimits.maximumDepth,
              path.utf8.count <= NativeMemoryGalaxyLimits.maximumPathBytes,
              components.allSatisfy({ component in
                  !component.isEmpty && component.utf8.count <= 255 && !component.hasPrefix(".") &&
                  component != "node_modules" && !component.contains("/") && !component.contains("\\") &&
                  Data(component.trimmingCharacters(in: .whitespacesAndNewlines).utf8) == Data(component.utf8) &&
                  component.unicodeScalars.allSatisfy { $0.value >= 32 && !(127...159).contains($0.value) && $0.properties.generalCategory != .format }
              }), directory || (components.last! as NSString).pathExtension.lowercased() == "md" ||
                vaultTypes && NativeMemoryVaultPortability.supportedFileExtensions.contains((components.last! as NSString).pathExtension.lowercased()) else {
            throw NativeMemoryGalaxyError.unsafeRoot
        }
    }

    static func isFusionLayout(notes: [String], directories: [String]) -> Bool {
        guard directories.contains(where: { ["shared", "handoffs", "workspaces"].contains($0) }) else { return false }
        func conventional(_ path: String, note: Bool) -> Bool {
            let parts = path.split(separator: "/").map(String.init)
            guard let first = parts.first, ["shared", "handoffs", "workspaces"].contains(first) else { return false }
            if first == "workspaces", parts.count > 1 {
                let key = parts[1]
                guard key.utf8.count <= 80, key.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45 }) else { return false }
            }
            return !note || parts.count >= (first == "workspaces" ? 3 : 2)
        }
        return notes.allSatisfy { conventional($0, note: true) } && directories.allSatisfy { conventional($0, note: false) }
    }
}

private func utf8Less(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.lexicographicallyPrecedes(rhs.utf8) }

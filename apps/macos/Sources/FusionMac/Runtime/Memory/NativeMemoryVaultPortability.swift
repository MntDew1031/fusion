import CryptoKit
import Darwin
import Foundation
import FusionCore

/// The web Memory Vault v1 wire format. This type never opens the selected vault.
enum NativeMemoryVaultPortability {
    static let maximumExportBytes = 12_000_000
    static let maximumImportBytes = 12_500_000
    static let maximumRevisions = 1_000
    static let supportedFileExtensions: Set<String> = ["md", "txt", "json", "yaml", "yml"]

    struct Archive: Codable, Sendable {
        let kind: String
        let version: Int
        let exportedAt: String
        let directories: [String]
        let documents: [Document]
        let workspaceConfigs: [WorkspaceConfig]
        let history: [HistoryGroup]?
        let stats: Stats
    }

    struct Document: Codable, Sendable {
        let path: String
        let size: Int
        let updatedAt: Int
        let hash: String
        let content: String
    }

    struct Revision: Codable, Sendable {
        let id: String
        let path: String
        let createdAt: Int
        let reason: String
        let size: Int
        let hash: String
        let content: String
    }

    struct HistoryGroup: Codable, Sendable {
        let path: String
        let revisions: [Revision]
    }

    struct WorkspaceConfig: Codable, Equatable, Sendable {
        let workspaceKey: String
        let config: Config
    }

    struct Config: Codable, Equatable, Sendable {
        let version: Int
        let includeShared: Bool
        let selectedPaths: [String]
        let defaultWriteFolder: String?
        let workspacePresentation: WorkspacePresentation?
    }

    struct WorkspacePresentation: Codable, Equatable, Sendable {
        let label: String?
        let archived: Bool?
    }

    struct Stats: Codable, Sendable {
        let directories: Int
        let documents: Int
        let revisions: Int
        let bytes: Int
    }

    struct WorkspaceMapping: Sendable {
        let sourceWorkspaceKey: String
        let targetWorkspaceKey: String
    }

    struct FolderEntry: Sendable {
        let relativePath: String
        let targetPath: String
        let content: String
        let sourceSize: Int
    }

    struct SkippedInput: Sendable {
        let relativePath: String
        let reason: String
    }

    struct FolderPlan: Sendable {
        let entries: [FolderEntry]
        let skipped: [SkippedInput]
        let directories: [String]
    }

    enum Failure: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            if case let .invalid(message) = self { return message }
            return nil
        }
    }

    static func decode(_ data: Data) throws -> Archive {
        guard data.count <= maximumImportBytes else { throw Failure.invalid("The Memory Vault archive exceeds the 12.5 MB import limit.") }
        try StrictLocalJSONDocument.validate(data)
        if let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
           !Set(object.keys).isSubset(of: ["kind", "version", "exportedAt", "directories", "documents", "workspaceConfigs", "history", "stats"]) {
            throw Failure.invalid("This is not a supported Memory Vault archive.")
        }
        let archive = try JSONDecoder().decode(Archive.self, from: data)
        try validate(archive)
        return archive
    }

    static func encode(_ archive: Archive) throws -> Data {
        try validate(archive)
        let data = try JSONEncoder().encode(archive)
        guard data.count <= maximumImportBytes else { throw Failure.invalid("The Memory Vault archive exceeds the 12.5 MB import limit.") }
        return data
    }

    static func validate(_ archive: Archive) throws {
        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard archive.kind == "fusion.memory-vault", archive.version == 1,
              (dateFormatter.date(from: archive.exportedAt) ?? ISO8601DateFormatter().date(from: archive.exportedAt)) != nil else {
            throw Failure.invalid("This is not a supported Memory Vault archive.")
        }
        guard archive.directories.count <= 500, archive.documents.count <= 500,
              archive.workspaceConfigs.count <= 500, (archive.history?.count ?? 0) <= 500 else {
            throw Failure.invalid("The Memory Vault archive exceeds its entry limit.")
        }
        var folders = Set<String>()
        for path in archive.directories {
            try validatePath(path, folder: true)
            guard folders.insert(path.lowercased(with: Locale(identifier: "en_US"))).inserted else {
                throw Failure.invalid("The archive contains duplicate or case-colliding Memory folders.")
            }
        }
        var workspaceKeys = Set<String>()
        for item in archive.workspaceConfigs {
            try validateWorkspaceKey(item.workspaceKey)
            guard workspaceKeys.insert(item.workspaceKey.lowercased(with: Locale(identifier: "en_US"))).inserted else {
                throw Failure.invalid("The archive contains duplicate or case-colliding workspace settings.")
            }
            try validateConfig(item.config)
        }
        var paths = Set<String>()
        var bytes = 0
        for document in archive.documents {
            try validatePath(document.path, folder: false)
            try validateContent(document.content, size: document.size, hash: document.hash, path: document.path)
            guard document.updatedAt >= 0,
                  paths.insert(document.path.lowercased(with: Locale(identifier: "en_US"))).inserted else {
                throw Failure.invalid("The archive contains duplicate or case-colliding Memory paths.")
            }
            let parts = document.path.split(separator: "/").map(String.init)
            for depth in 2..<parts.count {
                let ancestor = parts.prefix(depth).joined(separator: "/")
                if isDirectoryPath(ancestor), !folders.contains(ancestor.lowercased(with: Locale(identifier: "en_US"))) {
                    throw Failure.invalid("Archive folder topology is incomplete for \(document.path).")
                }
            }
            bytes += document.size
        }
        var historyPaths = Set<String>()
        var revisions = 0
        for group in archive.history ?? [] {
            guard archive.documents.contains(where: { $0.path == group.path }) else {
                throw Failure.invalid("Archive history references a missing current note: \(group.path).")
            }
            guard group.revisions.count <= 20,
                  historyPaths.insert(group.path.lowercased(with: Locale(identifier: "en_US"))).inserted else {
                throw Failure.invalid("The archive contains duplicate history groups or too many revisions.")
            }
            for revision in group.revisions {
                guard revision.path == group.path, revision.createdAt >= 0,
                      ["overwrite", "delete", "restore"].contains(revision.reason),
                      revision.id.count <= 80, revision.id.range(of: "^[0-9]+-[a-f0-9-]+$", options: .regularExpression) != nil else {
                    throw Failure.invalid("Archive history integrity check failed for \(group.path).")
                }
                try validateContent(revision.content, size: revision.size, hash: revision.hash, path: group.path)
                revisions += 1
                bytes += revision.size
            }
        }
        guard revisions <= maximumRevisions else {
            throw Failure.invalid("This Memory Vault has more than 1,000 saved revisions. Export without version history.")
        }
        guard bytes <= maximumExportBytes else {
            throw Failure.invalid("This Memory Vault export exceeds the 12 MB portable export limit. Export again without version history.")
        }
        guard archive.stats.bytes == bytes, archive.stats.documents == archive.documents.count,
              archive.stats.directories == archive.directories.count, archive.stats.revisions == revisions else {
            throw Failure.invalid("Archive statistics do not match its contents.")
        }
    }

    static func map(_ archive: Archive, mappings: [WorkspaceMapping]) throws -> Archive {
        try validate(archive)
        let values = archive.directories
            + archive.documents.map(\.path) + (archive.history ?? []).map(\.path)
        let sourceKeys = Set(values.compactMap { path -> String? in
            let parts = path.split(separator: "/")
            return parts.count >= 2 && parts[0] == "workspaces" ? String(parts[1]) : nil
        }).union(archive.workspaceConfigs.map(\.workspaceKey))
        var table: [String: String] = [:]
        var targets = Set<String>()
        for mapping in mappings {
            try validateWorkspaceKey(mapping.sourceWorkspaceKey)
            try validateWorkspaceKey(mapping.targetWorkspaceKey)
            guard sourceKeys.contains(mapping.sourceWorkspaceKey) else { throw Failure.invalid("The workspace mapping contains an unknown source workspace.") }
            guard table.updateValue(mapping.targetWorkspaceKey, forKey: mapping.sourceWorkspaceKey) == nil else {
                throw Failure.invalid("Each source workspace can be mapped only once.")
            }
            guard targets.insert(mapping.targetWorkspaceKey.lowercased(with: Locale(identifier: "en_US"))).inserted else {
                throw Failure.invalid("Two source workspaces cannot be restored into the same destination workspace.")
            }
        }
        guard table.count == sourceKeys.count else { throw Failure.invalid("Choose a destination for every workspace before continuing.") }
        func mapped(_ path: String) -> String {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count >= 2, parts[0] == "workspaces", let target = table[String(parts[1])] else { return path }
            return (["workspaces", target] + parts.dropFirst(2).map(String.init)).joined(separator: "/")
        }
        let result = Archive(kind: archive.kind, version: archive.version, exportedAt: archive.exportedAt,
                             directories: archive.directories.map(mapped),
                             documents: archive.documents.map { .init(path: mapped($0.path), size: $0.size, updatedAt: $0.updatedAt, hash: $0.hash, content: $0.content) },
                             workspaceConfigs: archive.workspaceConfigs.map {
                                 .init(workspaceKey: table[$0.workspaceKey]!, config: .init(version: $0.config.version,
                                     includeShared: $0.config.includeShared, selectedPaths: $0.config.selectedPaths.map(mapped),
                                     defaultWriteFolder: $0.config.defaultWriteFolder.map(mapped),
                                     workspacePresentation: $0.config.workspacePresentation))
                             },
                             history: archive.history?.map { group in
                                 .init(path: mapped(group.path), revisions: group.revisions.map {
                                     .init(id: $0.id, path: mapped($0.path), createdAt: $0.createdAt, reason: $0.reason,
                                           size: $0.size, hash: $0.hash, content: $0.content)
                                 })
                             }, stats: archive.stats)
        try validate(result)
        return result
    }

    static func archiveWorkspaceKeys(_ archive: Archive) -> [String] {
        let paths = archive.directories + archive.documents.map(\.path) + (archive.history ?? []).map(\.path)
        let keys = paths.compactMap { path -> String? in
            let parts = path.split(separator: "/")
            return parts.count >= 2 && parts[0] == "workspaces" ? String(parts[1]) : nil
        }
        return Array(Set(keys).union(archive.workspaceConfigs.map(\.workspaceKey))).sorted()
    }

    static func planFolderImport(sourceURLs: [URL], destination: String) throws -> FolderPlan {
        try validatePath(destination, folder: true, allowScopeRoot: true)
        guard !sourceURLs.isEmpty else { throw Failure.invalid("Choose a folder or supported text files to import.") }
        var entries: [FolderEntry] = []
        var skipped: [SkippedInput] = []
        var directories = Set<String>()
        var seen = Set<String>()
        var totalBytes = 0
        var scanned = 0

        func visit(_ parent: Int32, name: String, relative: String) throws {
            scanned += 1
            guard scanned <= 1_000 else { throw Failure.invalid("The source contains too many files to preview.") }
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                skipped.append(.init(relativePath: relative, reason: "The source is unavailable."))
                return
            }
            if name.hasPrefix(".") || (info.st_flags & UInt32(UF_HIDDEN)) != 0 {
                skipped.append(.init(relativePath: relative, reason: "Hidden files and folders are skipped."))
                return
            }
            if (info.st_mode & S_IFMT) == S_IFLNK {
                skipped.append(.init(relativePath: relative, reason: "Symbolic links are skipped."))
                return
            }
            if (info.st_mode & S_IFMT) == S_IFDIR {
                let folder = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                guard folder >= 0 else { throw Failure.invalid("The source folder changed during import preview.") }
                defer { close(folder) }
                if !relative.isEmpty {
                    let path = destination + "/" + relative
                    do { try validatePath(path, folder: true); directories.insert(path) }
                    catch { skipped.append(.init(relativePath: relative, reason: "The folder path is not supported.")); return }
                }
                for child in try directoryNames(folder) {
                    let childRelative = relative.isEmpty ? child : relative + "/" + child
                    try visit(folder, name: child, relative: childRelative)
                }
                return
            }
            guard (info.st_mode & S_IFMT) == S_IFREG else {
                skipped.append(.init(relativePath: relative, reason: "Only regular text files can be imported."))
                return
            }
            guard supportedFileExtensions.contains((name as NSString).pathExtension.lowercased()) else {
                skipped.append(.init(relativePath: relative, reason: "Only .md, .txt, .json, .yaml, and .yml files can be imported."))
                return
            }
            let path = destination + "/" + relative
            do { try validatePath(path, folder: false) }
            catch { skipped.append(.init(relativePath: relative, reason: "The file path is not supported.")); return }
            guard seen.insert(path.lowercased(with: Locale(identifier: "en_US"))).inserted else {
                skipped.append(.init(relativePath: relative, reason: "Another selected file resolves to the same Memory path."))
                return
            }
            guard entries.count < 100, info.st_size <= 100_000 else {
                skipped.append(.init(relativePath: relative, reason: "The Memory import is limited to 100 notes of 100 KB each."))
                return
            }
            let data = try readRegularFile(parent: parent, name: name)
            guard let content = String(data: data, encoding: .utf8), !content.contains("\0") else {
                skipped.append(.init(relativePath: relative, reason: "The source is not a UTF-8 text file."))
                return
            }
            guard totalBytes + max(Int(info.st_size), data.count) <= 2_000_000 else {
                skipped.append(.init(relativePath: relative, reason: "A Memory import is limited to 2 MB at a time."))
                return
            }
            totalBytes += max(Int(info.st_size), data.count)
            entries.append(.init(relativePath: relative, targetPath: path, content: content, sourceSize: Int(info.st_size)))
        }

        for source in sourceURLs {
            guard source.isFileURL, source.host == nil || source.host == "" else {
                throw Failure.invalid("Choose a local folder or supported text file.")
            }
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let parent = try AgentWorkspaceRoot.openAbsoluteDirectory(source.deletingLastPathComponent().path)
            var info = stat()
            guard fstatat(parent.value, source.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                skipped.append(.init(relativePath: source.lastPathComponent, reason: "The source is unavailable."))
                continue
            }
            try visit(parent.value, name: source.lastPathComponent,
                      relative: (info.st_mode & S_IFMT) == S_IFDIR ? "" : source.lastPathComponent)
        }
        return .init(entries: entries, skipped: skipped,
                     directories: directories.sorted { $0.split(separator: "/").count < $1.split(separator: "/").count ||
                         ($0.split(separator: "/").count == $1.split(separator: "/").count && $0 < $1) })
    }

    private static func directoryNames(_ fd: Int32) throws -> [String] {
        let stream = fdopendir(dup(fd))
        guard let stream else { throw Failure.invalid("The source folder is unavailable.") }
        defer { closedir(stream) }
        var names: [String] = []
        errno = 0
        while let entry = readdir(stream) {
            guard names.count < 1_000 else { throw Failure.invalid("The source contains too many files to preview.") }
            let bytes = withUnsafeBytes(of: &entry.pointee.d_name) { Data($0.prefix(Int(entry.pointee.d_namlen))) }
            guard let name = String(data: bytes, encoding: .utf8), Data(name.utf8) == bytes else {
                throw Failure.invalid("The source contains a file name that is not UTF-8.")
            }
            if name != "." && name != ".." { names.append(name) }
            errno = 0
        }
        guard errno == 0 else { throw Failure.invalid("The source folder changed during import preview.") }
        return names.sorted()
    }

    private static func readRegularFile(parent: Int32, name: String) throws -> Data {
        let file = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw Failure.invalid("The source file changed during import preview.") }
        defer { close(file) }
        var before = stat()
        guard fstat(file, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG,
              before.st_nlink == 1, before.st_size <= 100_000 else {
            throw Failure.invalid("The source file changed during import preview.")
        }
        var data = Data(count: Int(before.st_size))
        let count = data.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            var offset = 0
            while offset < buffer.count {
                let amount = read(file, base.advanced(by: offset), buffer.count - offset)
                if amount <= 0 { return -1 }
                offset += amount
            }
            return offset
        }
        var after = stat(), named = stat()
        guard count == data.count, fstat(file, &after) == 0,
              fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              try ProjectDescriptorIdentity(metadata: before) == ProjectDescriptorIdentity(metadata: after),
              try ProjectDescriptorIdentity(metadata: before) == ProjectDescriptorIdentity(metadata: named),
              before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw Failure.invalid("The source file changed during import preview.")
        }
        return data
    }

    private static func validateContent(_ content: String, size: Int, hash: String, path: String) throws {
        guard content.count <= 100_000, size >= 0, size <= 100_000, size == content.utf8.count,
              hash == digest(content) else { throw Failure.invalid("Archive integrity check failed for \(path).") }
    }

    static func digest(_ content: String) -> String {
        SHA256.hash(data: Data(content.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func validateWorkspaceKey(_ key: String) throws {
        guard NativeMemoryVault.validWorkspaceKey(key[...]) else { throw Failure.invalid("The archive contains an invalid workspace key.") }
    }

    static func validateConfig(_ config: Config) throws {
        guard config.version == 1, config.selectedPaths.count <= 16 else {
            throw Failure.invalid("The archive contains invalid workspace settings.")
        }
        for path in config.selectedPaths { try validatePath(path, folder: false) }
        if let path = config.defaultWriteFolder { try validatePath(path, folder: true, allowScopeRoot: true) }
        if let label = config.workspacePresentation?.label,
           (label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || label.utf16.count > 80) {
            throw Failure.invalid("The archive contains invalid workspace settings.")
        }
    }

    static func validatePath(_ path: String, folder: Bool, allowScopeRoot: Bool = false) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, path.utf8.count <= (folder ? 220 : 240), path == path.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !path.contains("\\"), !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0 == ".fusion" || $0 == ".fusion-native-vault" }),
              ["shared", "handoffs", "workspaces"].contains(parts[0]),
              parts[0] != "workspaces" || (parts.count >= 2 && NativeMemoryVault.validWorkspaceKey(parts[1][...])),
              (allowScopeRoot || !folder || parts.count >= (parts[0] == "workspaces" ? 3 : 2)),
              folder || parts.count >= (parts[0] == "workspaces" ? 3 : 2) else {
            throw Failure.invalid("Memory paths must stay inside shared, handoffs, or workspaces/<workspace>.")
        }
        if !folder, !supportedFileExtensions.contains((path as NSString).pathExtension.lowercased()) {
            throw Failure.invalid("Memory files must use .md, .txt, .json, .yaml, or .yml.")
        }
    }

    private static func isDirectoryPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        return parts.count >= (parts.first == "workspaces" ? 3 : 2)
    }
}

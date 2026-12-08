import CryptoKit
import Darwin
import Foundation
import FusionCore

/// Recognizes an existing recovery FORMAT, not authenticated Fusion authorship.
/// Exact replicas can match. This observation is only for visible grouping and
/// Stage protection; it never authorizes cleanup, restoration or broader reads.
/// Complete v1 journals are supported. Unknown/incomplete records stay ordinary.
struct NativeGitRecoveryMetadata: Sendable {
    private static let prefix = ".fusion-agent-recovery-"
    private static let lockName = Data(".fusion-agent-recovery-lock".utf8)
    private static let leaves: Set<Data> = Set(["intent.json", "verified.json", "original", "proposed"].map { Data($0.utf8) })
    private static let recoveryText = "original is the reviewed snapshot; after replacement proposed contains the displaced file. Preserve all files if verification is absent."
    private enum Invalid: Error { case evidence }
    private struct CheckFailure: Error { let underlying: Error }
    private let budget: ProjectResourceBudget
    private let fs = ProjectContentPOSIXFileSystem()

    init(budget: ProjectResourceBudget) { self.budget = budget }

    /// The caller retains its claimed root lease and supplies its original
    /// cancellation/deadline check. Inspection errors leave candidates ordinary.
    func classify(root: Int32, expectedRoot: ProjectFileIdentity, status: GitStatusSnapshot,
                  prioritizing selectedPath: Data? = nil, check: () throws -> Void) throws -> Set<Data> {
        func checked() throws {
            do { try check() } catch { throw CheckFailure(underlying: error) }
        }
        do {
            try checked()
            var candidates = Set<Data>()
            // Native staging prioritizes the selected journal (or a lock's
            // sibling journals), so unrelated lookalikes cannot exhaust its cap.
            let entries = status.entries.sorted { left, right in
                Self.isPriority(left.path.bytes, for: selectedPath) && !Self.isPriority(right.path.bytes, for: selectedPath)
            }
            for entry in entries where entry.kind == .untracked {
                try checked()
                let names = entry.path.bytes.split(separator: 47, omittingEmptySubsequences: false).map { Data($0) }
                guard names.count >= 2, Self.leaves.contains(names.last!),
                      Self.isJournal(names[names.count - 2]) else { continue }
                // Bounds the total work even for adversarial porcelain input.
                if candidates.count < 128 { candidates.insert(Self.join(Array(names.dropLast()))) }
            }
            var recognized = Set<Data>(), corroboratedParents = Set<Data>()
            for path in candidates.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                try checked()
                let prefix = path + Data([47])
                guard !status.entries.contains(where: {
                    $0.kind != .untracked && ($0.path.bytes == path || $0.path.bytes.starts(with: prefix))
                }) else { continue }
                do {
                    let before = try observeJournal(root: root, expectedRoot: expectedRoot, path: path, check: checked)
                    guard before == (try observeJournal(root: root, expectedRoot: expectedRoot, path: path, check: checked)) else {
                        throw Invalid.evidence
                    }
                    for entry in status.entries where entry.kind == .untracked && entry.path.bytes.starts(with: prefix) {
                        if before.files[Data(entry.path.bytes.dropFirst(prefix.count))] != nil { recognized.insert(entry.path.bytes) }
                    }
                    let parentNames = Array(path.split(separator: 47).dropLast().map { Data($0) })
                    corroboratedParents.insert(Self.join(parentNames))
                    if parentNames.last == Data(AgentWorkspaceRoot.recoveryArchiveName.utf8) {
                        corroboratedParents.insert(Self.join(Array(parentNames.dropLast())))
                    }
                } catch let error as CheckFailure { throw error }
                catch { /* Uncertain ownership/format remains visible and actionable. */ }
            }
            // An empty lock has no unique ownership evidence. The safe shape
            // plus a recognized sibling journal is deliberately only a heuristic.
            for entry in status.entries where entry.kind == .untracked {
                try checked()
                let names = entry.path.bytes.split(separator: 47, omittingEmptySubsequences: false).map { Data($0) }
                guard names.last == Self.lockName,
                      corroboratedParents.contains(Self.join(Array(names.dropLast()))) else { continue }
                do {
                    let parent = try openDirectory(root: root, expectedRoot: expectedRoot, names: Array(names.dropLast()), check: checked)
                    let before = try readFile(parent.directory.value, name: Self.lockName, maximum: 0, privateMode: true, check: checked)
                    let after = try readFile(parent.directory.value, name: Self.lockName, maximum: 0, privateMode: true, check: checked)
                    let current = try openDirectory(root: root, expectedRoot: expectedRoot, names: Array(names.dropLast()), check: checked)
                    guard before == after, parent.chain == current.chain else { throw Invalid.evidence }
                    recognized.insert(entry.path.bytes)
                } catch let error as CheckFailure { throw error }
                catch { }
            }
            try checked()
            return recognized
        } catch let error as CheckFailure { throw error.underlying }
    }

    /// A separate current-state check for non-deleting legacy rotation. The
    /// format observation above alone never establishes a settled mutation.
    func settledLegacyJournal(root: AgentWorkspaceRoot, leaf: String) throws
        -> (identity: AgentWorkspaceMetadata, files: [String: Data]) {
        guard Self.isJournal(Data(leaf.utf8)) else { throw Invalid.evidence }
        try root.validate()
        let expectedRoot = try ProjectDescriptorIdentity.read(root.descriptor.value).fileIdentity
        let before = try observeJournal(root: root.descriptor.value, expectedRoot: expectedRoot,
            path: Data(leaf.utf8), check: { try Task.checkCancellation() })
        let intent = try JSONDecoder().decode(Intent.self, from: before.files[Data("intent.json".utf8)]!.bytes)
        guard !intent.path.split(separator: "/").contains(where: { AgentWorkspaceRoot.isRecoveryName($0) }) else {
            throw Invalid.evidence
        }
        let (destination, chain) = try root.open(path: intent.path, directory: false)
        let actual = try destination.metadata()
        _ = try root.requirePlainMetadata(destination)
        guard actual.links == 1, root.mutationHash(try root.readMutationBytes(destination)) == intent.proposedHash else {
            throw Invalid.evidence
        }
        if let displaced = before.files[Data("proposed".utf8)]?.metadata {
            guard actual.mode == displaced.mode, actual.group == displaced.group else { throw Invalid.evidence }
        } else {
            guard actual.mode & 0o7777 == 0o600 else { throw Invalid.evidence }
        }
        try root.verify(path: intent.path, directory: false, chain: chain)
        guard try destination.metadata() == actual,
              before == (try observeJournal(root: root.descriptor.value, expectedRoot: expectedRoot,
                path: Data(leaf.utf8), check: { try Task.checkCancellation() })),
              let identity = before.chain.last else { throw Invalid.evidence }
        var files: [String: Data] = [:]
        for (name, file) in before.files {
            guard let key = String(data: name, encoding: .utf8) else { throw Invalid.evidence }
            files[key] = file.bytes
        }
        return (identity, files)
    }

    private struct File: Equatable {
        let metadata: AgentWorkspaceMetadata
        let bytes: Data
    }
    private struct Journal: Equatable {
        let chain: [AgentWorkspaceMetadata]
        let files: [Data: File]
    }
    private struct Intent: Decodable {
        let version: Int
        let operation: String
        let path: String
        let expectedHash: String?
        let proposedHash: String
        let recovery: String
    }

    private func observeJournal(root: Int32, expectedRoot: ProjectFileIdentity, path: Data,
                                check: () throws -> Void) throws -> Journal {
        let names = path.split(separator: 47, omittingEmptySubsequences: false).map { Data($0) }
        let opened = try openDirectory(root: root, expectedRoot: expectedRoot, names: names, check: check)
        let directory = opened.directory.value
        guard let metadata = opened.chain.last, metadata.owner == geteuid(), metadata.mode & 0o7777 == 0o700 else {
            throw Invalid.evidence
        }
        let namesBefore = try children(directory, check: check)
        guard namesBefore.isSubset(of: Self.leaves), namesBefore.contains(Data("intent.json".utf8)),
              namesBefore.contains(Data("verified.json".utf8)) else { throw Invalid.evidence }
        var files: [Data: File] = [:]
        for name in namesBefore.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            let isContent = name == Data("original".utf8) || name == Data("proposed".utf8)
            files[name] = try readFile(directory, name: name, maximum: isContent ? NativeWorkspaceToolLimits.maximumTextBytes : 8192,
                                       privateMode: name != Data("proposed".utf8), check: check)
        }
        let intentBytes = files[Data("intent.json".utf8)]!.bytes
        let fields = try NativeSubscriptionStrictJSON.objectFields(intentBytes, maximumBytes: 8192)
        let intent = try JSONDecoder().decode(Intent.self, from: intentBytes)
        let replacing = intent.operation == "replaceFile" || intent.operation == "editFile"
        let keys = Set((["version", "operation", "path", "proposedHash", "recovery"] + (replacing ? ["expectedHash"] : [])).map { Data($0.utf8) })
        guard Set(fields.keys) == keys, fields[Data("version".utf8)] == Data("1".utf8), intent.version == 1,
              replacing || intent.operation == "createFile", validHash(intent.proposedHash),
              NativeWorkspaceToolLimits.validPath(intent.path, allowRoot: false),
              !intent.path.split(separator: "/").contains(where: { $0.lowercased().hasPrefix(Self.prefix) }),
              Data(intent.recovery.utf8) == Data(Self.recoveryText.utf8) else { throw Invalid.evidence }
        let verified = try NativeSubscriptionStrictJSON.objectFields(files[Data("verified.json".utf8)]!.bytes, maximumBytes: 8192)
        guard verified == [Data("verified".utf8): Data("true".utf8)] else { throw Invalid.evidence }
        if replacing {
            guard namesBefore == Self.leaves, let expected = intent.expectedHash, validHash(expected) else { throw Invalid.evidence }
            for name in ["original", "proposed"] {
                let bytes = files[Data(name.utf8)]!.bytes
                guard !bytes.contains(0), String(data: bytes, encoding: .utf8) != nil,
                      SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == expected else { throw Invalid.evidence }
            }
        } else {
            guard namesBefore == Set([Data("intent.json".utf8), Data("verified.json".utf8)]), intent.expectedHash == nil else {
                throw Invalid.evidence
            }
        }
        try check()
        guard try children(directory, check: check) == namesBefore,
              try metadataOf(directory) == metadata else { throw Invalid.evidence }
        return Journal(chain: opened.chain, files: files)
    }

    private func openDirectory(root: Int32, expectedRoot: ProjectFileIdentity, names: [Data],
                               check: () throws -> Void) throws -> (directory: Descriptor, chain: [AgentWorkspaceMetadata]) {
        try check()
        guard names.count <= ProjectLimits.maximumPathDepth, Self.join(names).count <= 4096 else { throw Invalid.evidence }
        if !names.isEmpty { _ = try ProjectRelativePath(components: names.map { try ProjectRawName(bytes: $0) }) }
        guard !names.contains(where: { Data($0.map { (65...90).contains($0) ? $0 + 32 : $0 }) == Data(".git".utf8) }),
              try ProjectDescriptorIdentity.read(root).fileIdentity == expectedRoot,
              try fs.isLocalAPFS(root) else { throw Invalid.evidence }
        var current = try Descriptor(parent: root, name: Data(".".utf8), directory: true, budget: budget)
        var chain = [try metadataOf(current.value)]
        guard chain[0].kind == "directory" else { throw Invalid.evidence }
        for name in names {
            try check()
            let next = try Descriptor(parent: current.value, name: name, directory: true, budget: budget)
            let metadata = try metadataOf(next.value)
            guard metadata.kind == "directory", metadata.device == chain[0].device else { throw Invalid.evidence }
            chain.append(metadata); current = next
        }
        return (current, chain)
    }

    private func readFile(_ parent: Int32, name: Data, maximum: Int, privateMode: Bool,
                          check: () throws -> Void) throws -> File {
        try check()
        let file = try Descriptor(parent: parent, name: name, directory: false, budget: budget)
        let initial = try metadataOf(file.value)
        guard initial.kind == "file", initial.device == (try metadataOf(parent)).device,
              initial.owner == geteuid(), initial.links == 1,
              initial.mode & 0o7000 == 0, !privateMode || initial.mode & 0o777 == 0o600,
              initial.size >= 0, initial.size <= maximum else { throw Invalid.evidence }
        var bytes = Data()
        while bytes.count < initial.size {
            try check()
            let chunk = try fs.read(file.value, offset: bytes.count, count: min(4096, Int(initial.size) - bytes.count))
            guard !chunk.isEmpty else { throw Invalid.evidence }
            bytes.append(chunk)
        }
        try check()
        guard try metadataOf(file.value) == initial else { throw Invalid.evidence }
        return File(metadata: initial, bytes: bytes)
    }

    private func children(_ directory: Int32, check: () throws -> Void) throws -> Set<Data> {
        let reservation = try budget.reserve([.init(.fileDescriptor)])
        defer { reservation.release() }
        let fd = Darwin.openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Invalid.evidence }
        guard let stream = Darwin.fdopendir(fd) else { Darwin.close(fd); throw Invalid.evidence }
        defer { Darwin.closedir(stream) }
        var names = Set<Data>()
        while true {
            try check()
            errno = 0
            guard let item = Darwin.readdir(stream) else {
                guard errno == 0 else { throw Invalid.evidence }
                return names
            }
            let name = withUnsafeBytes(of: item.pointee.d_name) { Data($0.prefix(Int(item.pointee.d_namlen))) }
            if name == Data(".".utf8) || name == Data("..".utf8) { continue }
            guard names.count < 4, names.insert(name).inserted else { throw Invalid.evidence }
        }
    }

    private func metadataOf(_ fd: Int32) throws -> AgentWorkspaceMetadata {
        var value = stat()
        guard Darwin.fstat(fd, &value) == 0, value.st_flags == 0 else { throw Invalid.evidence }
        return AgentWorkspaceMetadata(value)
    }
    private func validHash(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private static func isPriority(_ path: Data, for selected: Data?) -> Bool {
        guard let selected else { return false }
        let selectedNames = selected.split(separator: 47).map { Data($0) }
        let names = path.split(separator: 47).map { Data($0) }
        if selectedNames.last == lockName {
            let parent = Array(names.dropLast(2))
            let expected = Array(selectedNames.dropLast())
            return parent == expected || (parent.last == Data(AgentWorkspaceRoot.recoveryArchiveName.utf8)
                && Array(parent.dropLast()) == expected)
        }
        return names.count == selectedNames.count && Array(names.dropLast()) == Array(selectedNames.dropLast())
    }

    private static func isJournal(_ name: Data) -> Bool {
        guard let text = String(data: name, encoding: .utf8), text.hasPrefix(prefix),
              let uuid = UUID(uuidString: String(text.dropFirst(prefix.count))) else { return false }
        return name == Data((prefix + uuid.uuidString.lowercased()).utf8)
    }
    private static func join(_ names: [Data]) -> Data { names.reduce(into: Data()) { result, name in
        if !result.isEmpty { result.append(47) }; result.append(name)
    } }

    private final class Descriptor {
        let value: Int32
        let reservation: ProjectResourceBudget.Reservation
        init(parent: Int32, name: Data, directory: Bool, budget: ProjectResourceBudget) throws {
            reservation = try budget.reserve([.init(.fileDescriptor)])
            let fs = ProjectContentPOSIXFileSystem()
            do {
                if directory && name == Data(".".utf8) {
                    let opened = Darwin.openat(parent, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard opened >= 0 else { throw Invalid.evidence }
                    value = opened
                } else { value = try directory ? fs.openDirectory(at: name, in: parent) : fs.openFile(at: name, in: parent) }
            }
            catch { reservation.release(); throw error }
        }
        deinit { Darwin.close(value); reservation.release() }
    }
}

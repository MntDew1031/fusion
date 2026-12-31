import AppKit
import CryptoKit
import Darwin
import Foundation
import FusionCore

/// A literal, single-target rm may use the native reviewed Trash writer.
struct NativeAgentSimpleRemove {
    let call: NativeWorkspaceToolCall
    let recursively: Bool

    static func parse(_ commandCall: NativeWorkspaceToolCall) -> Self? {
        guard commandCall.toolName == "runCommand", commandCall.arguments.requestsNetwork != true,
              commandCall.arguments.commandID == nil, let command = commandCall.arguments.command,
              let match = syntax.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)) else {
            return nil
        }
        func group(_ index: Int) -> String {
            Range(match.range(at: index), in: command).map { String(command[$0]) } ?? ""
        }
        let options = group(1)
        let raw = group(3).isEmpty ? group(4) : group(3)
        let operand = raw.hasPrefix("./") ? String(raw.dropFirst(2)) : raw
        guard !raw.hasPrefix("-") || !group(2).isEmpty,
              NativeWorkspaceToolLimits.validPath(operand),
              NativeWorkspaceToolLimits.validPath(commandCall.arguments.path, allowRoot: true) else { return nil }
        let directory = commandCall.arguments.path
        let path = directory == "." ? operand : directory + "/" + operand
        guard NativeWorkspaceToolLimits.validPath(path) else { return nil }
        return .init(call: .init(callID: commandCall.callID, grantID: commandCall.grantID,
            toolName: "trashPath", arguments: .init(path: path)),
            recursively: options.contains("r") || options.contains("R"))
    }

    // No expansion, redirects, multiple targets, command lists, or shell
    // escapes. Single quotes admit literal spaces.
    private static let syntax = try! NSRegularExpression(
        pattern: #"\A[ \t]*(?:/bin/)?rm[ \t]+(-[frR]+[ \t]+)?(--[ \t]+)?(?:'([^'\r\n]+)'|([a-zA-Z0-9_./-]+))[ \t]*\z"#)
}

struct NativeAgentDeleteReview: Equatable, Sendable {
    enum ContentEncoding: String, Equatable, Sendable { case utf8, base64 }
    struct Entry: Equatable, Sendable {
        let path: String
        let isDirectory: Bool
        let byteCount: Int
        let content: String?
        let contentEncoding: ContentEncoding?
    }
    let entries: [Entry]
    /// Native comparison only. Never included in a provider-visible result.
    let scopeDigest: String
    var fileCount: Int { entries.filter { !$0.isDirectory }.count }
    var directoryCount: Int { entries.filter(\.isDirectory).count }
    var byteCount: Int { entries.reduce(0) { $0 + $1.byteCount } }
    var fullText: String {
        if entries.count == 1, let entry = entries.first, !entry.isDirectory { return entry.content ?? "" }
        return entries.map { entry in
            if entry.isDirectory { return "Folder: \(entry.path)\n" }
            return "File: \(entry.path) (\(entry.byteCount) bytes, \(entry.contentEncoding?.rawValue ?? ""))\n\(entry.content ?? "")\n"
        }.joined(separator: "\n")
    }
}

enum NativeAgentDeleteFailure: Error, LocalizedError {
    case inventoryLimit, unsupported, changed, privateRecoveryRequired, trashUnavailable, trashUnverified
    var errorDescription: String? {
        switch self {
        case .inventoryLimit: "Delete review requires the complete inventory. This item exceeds 128 entries or 4 MiB; no partial delete was prepared."
        case .unsupported: "Delete review cannot safely read every item. Links, protected paths, special files and unsupported metadata are not deleted. No partial delete was prepared."
        case .changed: "The reviewed item or one of its descendants changed. Request a fresh delete review."
        case .privateRecoveryRequired: "Delete requires private recovery storage on the project volume. The item was kept."
        case .trashUnavailable: "The move to Trash could not be confirmed."
        case .trashUnverified: "Fusion could not verify that the item in Trash matches the review."
        }
    }
    static func isStaleReview(_ error: Error) -> Bool {
        if case .changed? = error as? Self { return true }
        if case .changed? = error as? AgentWorkspaceFailure { return true }
        return false
    }
}

struct NativeAgentPreparedDelete {
    let records: [NativeAgentDeleteRecord]
    let digest: String
}

/// Retains inode generation/birth and all content-relevant stamps, not only name/hash.
struct NativeAgentDeleteStamp: Codable, Equatable {
    let device: String, inode: String
    let generation: UInt32
    let birthSeconds: Int, birthNanos: Int
    let mode: UInt32, owner: UInt32, group: UInt32
    let size: Int64, links: UInt64
    let modifiedSeconds: Int, modifiedNanos: Int, changedSeconds: Int, changedNanos: Int
    init(_ value: AgentWorkspaceMetadata) {
        device = String(value.device); inode = String(value.inode); generation = value.generation
        birthSeconds = value.birthSeconds; birthNanos = value.birthNanos
        mode = UInt32(value.mode); owner = value.owner; group = value.group
        size = Int64(value.size); links = UInt64(value.links)
        modifiedSeconds = value.modifiedSeconds; modifiedNanos = value.modifiedNanos
        changedSeconds = value.changedSeconds; changedNanos = value.changedNanos
    }
    func sameObject(as other: Self) -> Bool {
        device == other.device && inode == other.inode && generation == other.generation &&
            birthSeconds == other.birthSeconds && birthNanos == other.birthNanos &&
            mode == other.mode && owner == other.owner && group == other.group
    }
    func matchesAfterRename(_ other: Self) -> Bool {
        sameObject(as: other) && size == other.size && links == other.links &&
            modifiedSeconds == other.modifiedSeconds && modifiedNanos == other.modifiedNanos
    }
}

struct NativeAgentDeleteRecord: Codable, Equatable {
    let path: String
    let stamp: NativeAgentDeleteStamp
    let bytes: Data?
    var reviewEntry: NativeAgentDeleteReview.Entry {
        let text = bytes.flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.contains("\0") ? nil : $0 }
        return .init(path: path, isDirectory: bytes == nil, byteCount: bytes?.count ?? 0,
                     content: text ?? bytes?.base64EncodedString(),
                     contentEncoding: bytes == nil ? nil : (text == nil ? .base64 : .utf8))
    }
}

enum NativeAgentDeleteTrash {
    @MainActor static func recycle(_ url: URL) async -> URL? {
        await withCheckedContinuation { continuation in
            NSWorkspace.shared.recycle([url]) { moved, _ in
                continuation.resume(returning: moved[url])
            }
        }
    }
}

fileprivate enum NativeAgentDeleteLocation {
    case child(parent: AgentWorkspaceDescriptor, name: String)
    case recycledItem(path: String)

    func metadata() throws -> AgentWorkspaceMetadata {
        var item = stat()
        let result: Int32
        switch self {
        case .child(let parent, let name): result = fstatat(parent.value, name, &item, AT_SYMLINK_NOFOLLOW)
        case .recycledItem(let path): result = lstat(path, &item)
        }
        guard result == 0 else { throw NativeAgentDeleteFailure.changed }
        return AgentWorkspaceMetadata(item)
    }

    func descriptor(directory: Bool) throws -> AgentWorkspaceDescriptor {
        let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | (directory ? O_DIRECTORY : 0)
        let result: Int32
        switch self {
        case .child(let parent, let name): result = openat(parent.value, name, flags | O_NOFOLLOW)
        case .recycledItem(let path):
            // The Trash parent may permit lookup of this named item without allowing a directory open.
            result = Darwin.open(path, flags | O_NOFOLLOW_ANY)
        }
        return try AgentWorkspaceDescriptor(result)
    }
}

extension AgentWorkspaceRoot {
    func prepareDelete(_ call: NativeWorkspaceToolCall, policy: NativeAgentProtectedPaths) throws -> NativeAgentPreparedMutation {
        try call.arguments.validate(tool: "trashPath")
        let parts = call.arguments.path.split(separator: "/").map(String.init)
        let parentPath = parts.count == 1 ? "." : parts.dropLast().joined(separator: "/")
        let leaf = try parts.last.unwrapDelete()
        let (parent, chain) = try open(path: parentPath, directory: true)
        try requireWritableMutationParent(parent)
        let records = try deleteInventory(at: .child(parent: parent, name: leaf), path: call.arguments.path, policy: policy) {
            try self.verifyDeleteParent(parentPath, chain: chain)
        }
        let digest = mutationHash(try deleteRecordData(records))
        let presentation = NativeAgentDeleteReview(entries: records.map(\.reviewEntry), scopeDigest: digest)
        var named = stat()
        guard fstatat(parent.value, leaf, &named, AT_SYMLINK_NOFOLLOW) == 0,
              NativeAgentDeleteStamp(AgentWorkspaceMetadata(named)) == records.first?.stamp else {
            throw NativeAgentDeleteFailure.changed
        }
        let review = try NativeAgentMutationReview(call: call, oldText: presentation.fullText,
            sourceIdentity: ProjectDescriptorIdentity(metadata: named).fileIdentity,
            proposedText: nil, deleteReview: presentation)
        return .init(review: review, parentPath: parentPath, leaf: leaf, parentChain: chain,
            originalIdentity: AgentWorkspaceMetadata(named), provenance: nil, destination: nil,
            deletion: .init(records: records, digest: digest))
    }

    func validateDelete(_ pending: NativeAgentPreparedMutation, policy: NativeAgentProtectedPaths) throws {
        guard let deletion = pending.deletion, let review = pending.review.deleteReview,
              deletion.digest == review.scopeDigest else { throw NativeAgentDeleteFailure.changed }
        try verifyDeleteParent(pending.parentPath, chain: pending.parentChain)
        let (parent, _) = try open(path: pending.parentPath, directory: true)
        try requireWritableMutationParent(parent)
        let current = try deleteInventory(at: .child(parent: parent, name: pending.leaf),
                                          path: pending.review.path, policy: policy) {
            try self.verifyDeleteParent(pending.parentPath, chain: pending.parentChain)
        }
        guard current == deletion.records, mutationHash(try deleteRecordData(current)) == deletion.digest else {
            throw NativeAgentDeleteFailure.changed
        }
    }

    fileprivate func verifyDeleteParent(_ path: String, chain: [AgentWorkspaceMetadata]) throws {
        let (_, current) = try open(path: path, directory: true)
        guard current.count == chain.count,
              zip(current, chain).allSatisfy({ NativeAgentDeleteStamp($0).sameObject(as: NativeAgentDeleteStamp($1)) }) else {
            throw NativeAgentDeleteFailure.changed
        }
    }

    fileprivate func deleteRecordData(_ records: [NativeAgentDeleteRecord]) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(records)
    }

    /// Two complete observations; no result-limit truncation and no symlink following.
    fileprivate func deleteInventory(at location: NativeAgentDeleteLocation, path: String,
                                     policy: NativeAgentProtectedPaths,
                                     expectedAfterRename: [NativeAgentDeleteRecord]? = nil,
                                     check: () throws -> Void) throws -> [NativeAgentDeleteRecord] {
        func observe() throws -> [NativeAgentDeleteRecord] {
            var records: [NativeAgentDeleteRecord] = [], total = 0
            func walk(_ location: NativeAgentDeleteLocation, _ path: String,
                      validateParent: () throws -> Void) throws {
                try validateParent()
                guard NativeWorkspaceToolLimits.validPath(path, allowRoot: false),
                      !path.split(separator: "/").contains(where: { Self.isRecoveryName($0) }) else {
                    throw NativeAgentDeleteFailure.unsupported
                }
                try policy.validateRestrictedWrite(url.appendingPathComponent(path), projectRoot: url)
                guard records.count < 128 else { throw NativeAgentDeleteFailure.inventoryLimit }
                var metadata = try location.metadata()
                let directory = metadata.kind == "directory"
                let position = records.count
                if let expectedAfterRename {
                    guard expectedAfterRename.indices.contains(position) else { throw NativeAgentDeleteFailure.changed }
                    let expected = expectedAfterRename[position]
                    let stamp = NativeAgentDeleteStamp(metadata)
                    guard expected.path == path,
                          position == 0 ? expected.stamp.matchesAfterRename(stamp) : expected.stamp == stamp else {
                        throw NativeAgentDeleteFailure.changed
                    }
                }
                guard metadata.device == identity.device,
                      directory || (metadata.kind == "file" && metadata.links == 1) else {
                    throw NativeAgentDeleteFailure.unsupported
                }
                let item = try location.descriptor(directory: directory)
                func validateItem() throws {
                    try validateParent()
                    guard try location.metadata() == metadata, try item.metadata() == metadata else {
                        throw NativeAgentDeleteFailure.changed
                    }
                }
                try validateItem()
                if case .recycledItem = location {
                    // macOS can set an access marker and update ctime while the returned item is opened.
                    // Rebind that stamp before reading, with the named item and open descriptor still matching.
                    _ = try NativeAgentFileMetadata.requirePlainMetadata(item.value, stripPickerMarker: true)
                    let current = try item.metadata()
                    guard try location.metadata() == current,
                          NativeAgentDeleteStamp(metadata).matchesAfterRename(.init(current)) else {
                        throw NativeAgentDeleteFailure.changed
                    }
                    metadata = current
                } else {
                    _ = try requirePlainMetadata(item)
                }
                var bytes: Data?
                if !directory {
                    guard metadata.size >= 0, metadata.size <= 4 * 1024 * 1024 - total else {
                        throw NativeAgentDeleteFailure.inventoryLimit
                    }
                    var content = Data(), buffer = [UInt8](repeating: 0, count: 16_384)
                    while content.count < Int(metadata.size) {
                        try validateItem()
                        let count = pread(item.value, &buffer, min(buffer.count, Int(metadata.size) - content.count), off_t(content.count))
                        if count < 0, errno == EINTR { continue }
                        guard count > 0 else { throw NativeAgentDeleteFailure.changed }
                        content.append(contentsOf: buffer.prefix(count))
                    }
                    total += content.count; bytes = content
                }
                if let expectedAfterRename, expectedAfterRename[position].bytes != bytes {
                    throw NativeAgentDeleteFailure.changed
                }
                records.append(.init(path: path, stamp: .init(metadata), bytes: bytes))
                if directory {
                    let streamFD = openat(item.value, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard streamFD >= 0 else { throw NativeAgentDeleteFailure.unsupported }
                    guard let stream = fdopendir(streamFD) else { Darwin.close(streamFD); throw NativeAgentDeleteFailure.unsupported }
                    defer { closedir(stream) }
                    var names: [String] = []
                    while true {
                        try validateItem(); errno = 0
                        guard let entry = readdir(stream) else {
                            guard errno == 0 else { throw NativeAgentDeleteFailure.unsupported }; break
                        }
                        let count = Int(entry.pointee.d_namlen)
                        guard let name = withUnsafeBytes(of: entry.pointee.d_name, { String(bytes: $0.prefix(count), encoding: .utf8) }) else {
                            throw NativeAgentDeleteFailure.unsupported
                        }
                        if name == "." || name == ".." { continue }
                        guard names.count < 128 else { throw NativeAgentDeleteFailure.inventoryLimit }
                        names.append(name)
                    }
                    for child in names.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                        try walk(.child(parent: item, name: child), path + "/" + child, validateParent: validateItem)
                    }
                }
                try validateItem()
            }
            try walk(location, path, validateParent: check)
            return records
        }
        let first = try observe(), second = try observe()
        guard first == second, (expectedAfterRename?.count ?? first.count) == first.count else {
            throw NativeAgentDeleteFailure.changed
        }
        return first
    }
}

private extension Optional {
    func unwrapDelete() throws -> Wrapped {
        guard let self else { throw NativeAgentDeleteFailure.unsupported }; return self
    }
}

/// Owns the existing native recovery lock through quarantine, Trash and receipt.
/// A failed post-move check retains all evidence; it never removes a raced item.
final class NativeAgentDeleteStage {
    let itemURL: URL
    private let source: AgentWorkspaceRoot
    private let pending: NativeAgentPreparedMutation
    private let policy: NativeAgentProtectedPaths
    private let session: NativeAgentRecoverySession
    private let archive: AgentWorkspaceDescriptor
    private let journal: AgentWorkspaceDescriptor
    private let journalIdentity: AgentWorkspaceMetadata
    private let journalLeaf: String
    private let parent: AgentWorkspaceDescriptor
    private let authorization: NativeWorkspacePublicationFence
    private let artifacts: [(String, AgentWorkspaceDescriptor, AgentWorkspaceMetadata)]
    private let artifactBytes: [String: Data]
    private var retainedPath: String
    private var moved = false

    fileprivate init(source: AgentWorkspaceRoot, pending: NativeAgentPreparedMutation,
                     policy: NativeAgentProtectedPaths, session: NativeAgentRecoverySession,
                     archive: AgentWorkspaceDescriptor, journal: AgentWorkspaceDescriptor, journalLeaf: String,
                     parent: AgentWorkspaceDescriptor, authorization: NativeWorkspacePublicationFence,
                     artifacts: [(String, AgentWorkspaceDescriptor, AgentWorkspaceMetadata)], artifactBytes: [String: Data]) throws {
        self.source = source; self.pending = pending; self.policy = policy; self.session = session; self.archive = archive
        self.journal = journal; journalIdentity = try journal.metadata(); self.journalLeaf = journalLeaf
        self.parent = parent; self.authorization = authorization; self.artifacts = artifacts
        self.artifactBytes = artifactBytes; retainedPath = journalLeaf
        itemURL = session.root.url.appendingPathComponent(journalLeaf, isDirectory: true).appendingPathComponent("deleted")
    }

    private func check() throws {
        try Task.checkCancellation()
        guard authorization.authorize(grantID: pending.review.grantID) else { throw CancellationError() }
        try session.revalidate()
        _ = try session.root.authenticateRecoveryArchive(archive)
        try source.verifyDeleteParent(pending.parentPath, chain: pending.parentChain)
        try session.root.authenticateMutationDirectory(parent: session.root.descriptor.value,
            leaf: journalLeaf, expected: journalIdentity)
        guard NativeAgentDeleteStamp(try journal.metadata()).sameObject(as: .init(journalIdentity)) else {
            throw NativeAgentDeleteFailure.changed
        }
        _ = try source.requirePlainMetadata(journal)
        for (name, held, expected) in artifacts {
            var named = stat()
            guard fstatat(journal.value, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  AgentWorkspaceMetadata(named) == expected, try held.metadata() == expected else {
                throw NativeAgentDeleteFailure.changed
            }
        }
    }

    func publish(checkpoint: @Sendable (NativeAgentMutationBoundary) throws -> Void) throws {
        try check()
        try source.validateDelete(pending, policy: policy)
        try source.requireAbsent(journal.value, "deleted")
        let flags = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)
        try authorization.performAuthorized(grantID: pending.review.grantID) {
            var named = stat()
            guard fstatat(parent.value, pending.leaf, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  NativeAgentDeleteStamp(AgentWorkspaceMetadata(named)) == pending.deletion?.records.first?.stamp,
                  renameatx_np(parent.value, pending.leaf, journal.value, "deleted", flags) == 0 else {
                throw NativeAgentDeleteFailure.changed
            }
        }
        moved = true
        guard fsync(parent.value) == 0, fsync(journal.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
        try checkpoint(.afterCommit)
    }

    func validateBeforeRecycle() throws {
        try check()
        guard moved, let expected = pending.deletion?.records else { throw NativeAgentDeleteFailure.changed }
        try source.requireAbsent(parent.value, pending.leaf)
        _ = try source.deleteInventory(at: .child(parent: journal, name: "deleted"), path: pending.review.path,
            policy: policy, expectedAfterRename: expected, check: check)
    }

    private func validateRecycledItem(_ destination: URL, expected: [NativeAgentDeleteRecord]) throws {
        let leaf = destination.lastPathComponent
        guard destination.isFileURL, destination.path.hasPrefix("/"), !leaf.contains("/"),
              NativeWorkspaceToolLimits.validPath(leaf, allowRoot: false) else {
            throw NativeAgentDeleteFailure.trashUnverified
        }
        _ = try source.deleteInventory(at: .recycledItem(path: destination.path), path: pending.review.path,
            policy: policy, expectedAfterRename: expected, check: check)
    }

    func finish(recycledTo destination: URL?) throws -> NativeAgentMutationCommitResult {
        guard let destination else { throw NativeAgentDeleteFailure.trashUnavailable }
        try check()
        try source.requireAbsent(journal.value, "deleted")
        try source.requireAbsent(parent.value, pending.leaf)
        guard let review = pending.review.deleteReview, let deletion = pending.deletion,
              let original = artifactBytes["original-tree.json"],
              source.mutationHash(original) == deletion.digest else { throw NativeAgentDeleteFailure.changed }
        do { try validateRecycledItem(destination, expected: deletion.records) }
        catch { throw NativeAgentDeleteFailure.trashUnverified }

        struct Receipt: Encodable {
            let operation = "trashPath"
            let path: String
            let fileCount: Int, directoryCount: Int, byteCount: Int
            var recoveryPath: String
            let status = "verified"
        }
        var receipt = Receipt(path: pending.review.path, fileCount: review.fileCount,
            directoryCount: review.directoryCount, byteCount: review.byteCount, recoveryPath: journalLeaf)
        let encoded = try JSONEncoder().encode(receipt)
        try check()
        let verified = try source.createMutationFile(parent: journal.value, name: "verified.json", bytes: encoded)
        guard fsync(journal.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
        let files = artifactBytes.merging(["verified.json": encoded]) { _, new in new }
        let proof = try NativeAgentDeleteArchiveProof(journal: journal,
            artifacts: artifacts + [("verified.json", verified, try verified.metadata())], files: files,
            authorization: authorization, grantID: pending.review.grantID)
        try check()
        try source.requireAbsent(journal.value, "deleted")
        try source.requireAbsent(parent.value, pending.leaf)
        var recoveryPath: String? = journalLeaf
        defer { retainedPath = recoveryPath ?? retainedPath }
        try session.root.rotateVerifiedRecovery(leaf: journalLeaf, journal: journal, expected: journalIdentity,
            files: files, recoveryPath: &recoveryPath, archive: archive, deleteProof: proof)
        try session.revalidate()
        try source.verifyDeleteParent(pending.parentPath, chain: pending.parentChain)
        try source.requireAbsent(parent.value, pending.leaf)
        receipt.recoveryPath = try recoveryPath.unwrapDelete()
        // Delete has no live text-editor replacement receipt.
        return .init(toolResult: .init(success: true, output: String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self)),
                     disposition: .mayHaveChanged)
    }

    func failure(_ error: Error) -> NativeAgentMutationCommitResult {
        let reason = (error as? LocalizedError)?.errorDescription ?? "The delete could not be safely verified."
        let suffix = moved
            ? " The item may have moved. Do not retry automatically. The complete reviewed snapshot is retained in private recovery at \(retainedPath). Any item still in staging is left there."
            : " No project item was moved or deleted. Recovery evidence is retained at \(retainedPath)."
        return .init(toolResult: .init(success: false, output: reason + suffix),
                     disposition: moved ? .mayHaveChanged : .noCommit,
                     needsFreshDeleteReview: !moved && NativeAgentDeleteFailure.isStaleReview(error))
    }
}

extension AgentWorkspaceRoot {
    func makeDeleteStage(_ pending: NativeAgentPreparedMutation, policy: NativeAgentProtectedPaths,
                         authorization: NativeWorkspacePublicationFence,
                         checkpoint: @Sendable (NativeAgentMutationBoundary) throws -> Void) throws -> NativeAgentDeleteStage {
        guard authorization.authorize(grantID: pending.review.grantID) else { throw CancellationError() }
        try validateDelete(pending, policy: policy)
        // Test boundary runs before even creating a recovery stage for this delete.
        try checkpoint(.beforeCommit)
        try validateDelete(pending, policy: policy)
        if case .project = recoveryLocation { throw NativeAgentDeleteFailure.privateRecoveryRequired }
        let session = try beginRecovery(authorization: authorization, grantID: pending.review.grantID)
        try session.revalidate()
        try validateDelete(pending, policy: policy)
        let archive = try session.root.recoveryArchive(create: true)
        let leaf = ".fusion-agent-recovery-" + pending.review.id.uuidString.lowercased()
        try authorization.performAuthorized(grantID: pending.review.grantID) {
            guard mkdirat(session.root.descriptor.value, leaf, 0o700) == 0 else { throw NativeAgentMutationFailure.unavailable }
        }
        let journal = try AgentWorkspaceDescriptor(openat(session.root.descriptor.value, leaf,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        let deletion = try pending.deletion.unwrapDelete()
        // Exact bytes/metadata are durable before the source name moves. This is native-only recovery data.
        func artifact(_ name: String, _ bytes: Data) throws -> (String, AgentWorkspaceDescriptor, AgentWorkspaceMetadata) {
            let file = try createMutationFile(parent: journal.value, name: name, bytes: bytes)
            let expected = try file.metadata()
            var copy = Data(), buffer = [UInt8](repeating: 0, count: 16_384)
            while copy.count < bytes.count {
                let count = pread(file.value, &buffer, min(buffer.count, bytes.count - copy.count), off_t(copy.count))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw NativeAgentDeleteFailure.changed }
                copy.append(contentsOf: buffer.prefix(count))
            }
            guard copy == bytes, try file.metadata() == expected else { throw NativeAgentDeleteFailure.changed }
            return (name, file, expected)
        }
        let originalBytes = try deleteRecordData(deletion.records)
        guard originalBytes.count <= NativeAgentDeleteArchiveProof.maximumArtifactBytes else {
            throw NativeAgentDeleteFailure.inventoryLimit
        }
        let snapshot = try artifact("original-tree.json", originalBytes)
        struct Intent: Encodable {
            let version = 1
            let operation = "trashPath"
            let path: String
            let scopeDigest: String
            let recovery = "Preserve the complete snapshot and deleted entry if verified.json is absent. Never restore over an occupied path."
        }
        let intentBytes = try JSONEncoder().encode(Intent(path: pending.review.path, scopeDigest: deletion.digest))
        let intent = try artifact("intent.json", intentBytes)
        guard fsync(journal.value) == 0, fsync(session.root.descriptor.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
        let (parent, _) = try open(path: pending.parentPath, directory: true)
        let stage = try NativeAgentDeleteStage(source: self, pending: pending, policy: policy, session: session,
            archive: archive, journal: journal, journalLeaf: leaf, parent: parent, authorization: authorization, artifacts: [snapshot, intent],
            artifactBytes: ["original-tree.json": originalBytes, "intent.json": intentBytes])
        try checkpoint(.recoveryReady)
        return stage
    }
}

/// Minted only during the live, verified delete completion. Disk markers cannot
/// construct this proof or authorize archival after a crash/restart.
final class NativeAgentDeleteArchiveProof {
    static let maximumArtifactBytes = 6 * 1024 * 1024
    private let journalStamp: NativeAgentDeleteStamp
    private let artifacts: [(String, AgentWorkspaceDescriptor, AgentWorkspaceMetadata)]
    private let expectedFiles: [String: Data]
    private let authorization: NativeWorkspacePublicationFence
    private let grantID: String

    fileprivate init(journal: AgentWorkspaceDescriptor,
                     artifacts: [(String, AgentWorkspaceDescriptor, AgentWorkspaceMetadata)],
                     files: [String: Data], authorization: NativeWorkspacePublicationFence, grantID: String) throws {
        guard Set(files.keys) == Set(["original-tree.json", "intent.json", "verified.json"]),
              Set(artifacts.map { $0.0 }) == Set(files.keys), artifacts.count == 3,
              files.values.allSatisfy({ $0.count <= Self.maximumArtifactBytes }) else {
            throw NativeAgentDeleteFailure.changed
        }
        journalStamp = .init(try journal.metadata())
        self.artifacts = artifacts; expectedFiles = files
        self.authorization = authorization; self.grantID = grantID
        try authenticate(journal: journal, files: files)
    }

    func authorizeArchiveRename(_ move: () -> Int32) throws -> Int32 {
        try authorization.performAuthorized(grantID: grantID, operation: move)
    }

    func authenticate(journal: AgentWorkspaceDescriptor, files: [String: Data]) throws {
        guard files == expectedFiles else { throw NativeAgentDeleteFailure.changed }
        let before = try journal.metadata()
        guard before.kind == "directory", before.owner == geteuid(), before.mode & 0o7777 == 0o700,
              NativeAgentDeleteStamp(before).sameObject(as: journalStamp) else { throw NativeAgentDeleteFailure.changed }
        _ = try NativeAgentFileMetadata.requirePlainMetadata(journal.value)
        let streamFD = openat(journal.value, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard streamFD >= 0 else { throw NativeAgentDeleteFailure.changed }
        guard let stream = fdopendir(streamFD) else { Darwin.close(streamFD); throw NativeAgentDeleteFailure.changed }
        defer { closedir(stream) }
        var names = Set<String>()
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw NativeAgentDeleteFailure.changed }; break
            }
            guard let name = withUnsafeBytes(of: entry.pointee.d_name, {
                String(bytes: $0.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
            }) else { throw NativeAgentDeleteFailure.changed }
            if name == "." || name == ".." { continue }
            guard files[name] != nil, names.insert(name).inserted else { throw NativeAgentDeleteFailure.changed }
        }
        guard names == Set(files.keys) else { throw NativeAgentDeleteFailure.changed }
        for (name, held, expected) in artifacts {
            guard let bytes = files[name], bytes.count <= Self.maximumArtifactBytes,
                  expected.kind == "file", expected.links == 1, expected.owner == geteuid(),
                  expected.mode & 0o7777 == 0o600, expected.size == bytes.count else {
                throw NativeAgentDeleteFailure.changed
            }
            func validateFile() throws {
                var named = stat()
                guard fstatat(journal.value, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                      AgentWorkspaceMetadata(named) == expected, try held.metadata() == expected else {
                    throw NativeAgentDeleteFailure.changed
                }
                _ = try NativeAgentFileMetadata.requirePlainMetadata(held.value)
            }
            try validateFile()
            var content = Data(), buffer = [UInt8](repeating: 0, count: 16_384)
            while content.count < bytes.count {
                try validateFile()
                let count = pread(held.value, &buffer, min(buffer.count, bytes.count - content.count), off_t(content.count))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw NativeAgentDeleteFailure.changed }
                content.append(contentsOf: buffer.prefix(count))
            }
            guard content == bytes else { throw NativeAgentDeleteFailure.changed }
            try validateFile()
        }
        guard try journal.metadata() == before else { throw NativeAgentDeleteFailure.changed }
    }
}

import Foundation

enum NativeSSHHelperWire {
    static let version = 3
    static let maxFrame = 65_536
    static let maxRead = 32_768
    static let maxFile = 4_194_304
    static let maxTrashEntries = 64
    static let maxCheckpoints = 16
    static let missingRevision = NativeSSHHelperRelease.digest(Data("fusion-revision-absent-v2".utf8))

    enum Opcode: UInt8 {
        case hello = 1, list, stat, read, beginWrite, writeChunk, commit
        case create, rename, moveToTrash, trash, restore, emptyTrash, readRecovery
        case checkpoints, checkpointPreview, readCheckpoint, rollbackCheckpoint, purgeCheckpoint
        case beginTransaction = 40, transactionChunk, commitTransaction, undoTransaction, recoverTransactions
        case gitResolve = 45, gitConflict = 47
    }

    struct Path: Encodable {
        let path: String
        let cursor: String?
    }

    struct Hello: Decodable {
        let version: Int
        let build: String
        let arch: String
        let root: String
        let capabilities: [String]
        let maxFrame: Int
        let maxRead: Int
        let maxFile: Int
    }

    struct Entry: Decodable, Equatable, Identifiable, Sendable {
        enum Kind: String, Codable, Sendable { case file, directory, symlink, other }
        let name: String
        let kind: Kind
        let size: Int64
        let mode: Int
        let mtime: Int64
        var id: Data { Data(name.utf8) }
        var valid: Bool { NativeSSHHelperWire.validComponent(name) && size >= 0 && (0...0o7777).contains(mode) && !name.hasPrefix(".fusion-") }
    }

    struct List: Decodable, Sendable {
        let entries: [Entry]
        let nextCursor: String?
    }

    struct Read: Sendable {
        let entry: Entry
        let data: Data
        let sha256: String
        let revision: String?

        init(entry: Entry, data: Data, sha256: String, revision: String? = nil) {
            self.entry = entry
            self.data = data
            self.sha256 = sha256
            self.revision = revision
        }
    }

    struct ReadChunk: Decodable, Sendable {
        let entry: Entry
        let data: Data
        let sha256: String
        let revision: String
        let offset: Int
        let total: Int
    }

    struct WriteReceipt: Decodable, Sendable {
        enum Outcome: String, Decodable, Sendable { case saved, displaced }
        let outcome: Outcome
        let recoveryId: String?
        let revision: String

        func validate(expected: String) throws {
            guard validDigest(revision), revision != missingRevision else { throw NativeSSHHelperError.invalidResponse }
            if expected == missingRevision {
                guard outcome == .saved, recoveryId == nil else { throw NativeSSHHelperError.invalidResponse }
            } else {
                guard let recoveryId, validCursor(recoveryId) else { throw NativeSSHHelperError.invalidResponse }
            }
        }
    }

    struct TrashEntry: Decodable, Identifiable, Sendable {
        let id: String
        let path: String
        let kind: Entry.Kind
        let reason: String

        var valid: Bool {
            validCursor(id) && validRelative(path, allowEmpty: false) &&
                ["deleted", "displaced", "pending"].contains(reason)
        }
    }

    struct CheckpointEntry: Decodable, Equatable, Identifiable, Sendable {
        enum Action: String, Decodable, Sendable { case save, create, rename, trash, restore, rollback }
        enum State: String, Decodable, Sendable {
            case committed, published, uncertain
            case notPublished = "not-published"
        }

        let id: String
        let path: String
        let destination: String?
        let kind: Entry.Kind
        let action: Action
        let state: State
        let recoveryId: String?

        var canRollback: Bool { state == .committed || state == .published }
        var reconciled: Bool { state != .committed }

        var valid: Bool {
            guard validCursor(id), validRelative(path, allowEmpty: false),
                  kind == .file || kind == .directory,
                  recoveryId.map(validCursor) ?? true else { return false }
            if let destination {
                return (action == .rename || action == .rollback) &&
                    !path.utf8.elementsEqual(destination.utf8) && validRelative(destination, allowEmpty: false)
            }
            return action != .rename
        }
    }

    struct CheckpointList: Decodable, Sendable {
        let entries: [CheckpointEntry]
        let limit: Int
        var valid: Bool {
            limit == maxCheckpoints && entries.count <= limit &&
                entries.allSatisfy(\.valid) && Set(entries.map(\.id)).count == entries.count
        }
    }

    struct CheckpointMetadata: Decodable, Sendable {
        let entry: CheckpointEntry
        let beforeRevision: String
        let postRevision: String
        let currentRevision: String
        let beforeExists: Bool
        let currentExists: Bool
        let conflict: Bool

        func validate(id: String) throws {
            guard entry.valid, entry.id == id,
                  validDigest(beforeRevision), validDigest(postRevision), validDigest(currentRevision),
                  beforeExists == (beforeRevision != missingRevision),
                  currentExists == (currentRevision != missingRevision),
                  conflict || currentRevision == postRevision else {
                throw NativeSSHHelperError.invalidResponse
            }
        }
    }

    struct CheckpointPreview: Sendable {
        let entry: CheckpointEntry
        let beforeRevision: String
        let postRevision: String
        let currentRevision: String
        let beforeExists: Bool
        let currentExists: Bool
        let conflict: Bool
        let before: Read?
        let current: Read?

        var withoutContent: Self {
            Self(entry: entry, beforeRevision: beforeRevision, postRevision: postRevision,
                 currentRevision: currentRevision, beforeExists: beforeExists, currentExists: currentExists,
                 conflict: conflict, before: nil, current: nil)
        }
    }

    struct RollbackReceipt: Decodable { let checkpointId: String }
    struct Empty: Codable {}
    struct TrashList: Decodable { let entries: [TrashEntry] }
    struct TrashReceipt: Decodable { let recoveryId: String }
    struct EmptyTrashReceipt: Decodable { let count: Int }

    private struct UncertainReceipt: Decodable { let recoveryId: String? }

    static func collectRead(filename: Substring? = nil,
                            fetch: (_ offset: Int) async throws -> ReadChunk) async throws -> Read {
        var data = Data()
        var first: ReadChunk?
        for _ in 0..<(maxFile / maxRead) {
            let chunk = try await fetch(data.count)
            guard chunk.entry.valid, chunk.entry.kind == .file,
                  filename.map({ chunk.entry.name.utf8.elementsEqual($0.utf8) }) ?? true,
                  (0...maxFile).contains(chunk.total), chunk.entry.size == Int64(chunk.total),
                  chunk.offset == data.count, chunk.offset <= chunk.total,
                  chunk.data.count == min(maxRead, chunk.total - chunk.offset),
                  validDigest(chunk.sha256), validDigest(chunk.revision), chunk.revision != missingRevision else {
                throw NativeSSHHelperError.invalidResponse
            }
            if let first {
                guard first.entry == chunk.entry, first.entry.id == chunk.entry.id, first.total == chunk.total,
                      first.sha256 == chunk.sha256, first.revision == chunk.revision else {
                    throw NativeSSHHelperError.invalidResponse
                }
            } else {
                first = chunk
            }
            data.append(chunk.data)
            if data.count == chunk.total {
                guard NativeSSHHelperRelease.digest(data) == chunk.sha256 else { throw NativeSSHHelperError.invalidResponse }
                return Read(entry: chunk.entry, data: data, sha256: chunk.sha256, revision: chunk.revision)
            }
        }
        throw NativeSSHHelperError.invalidResponse
    }

    static func validRoot(_ root: String) -> Bool {
        root.hasPrefix("/") && root.utf8.count <= 512 && validRelative(String(root.dropFirst()), allowEmpty: false)
    }

    static func validRelative(_ path: String, allowEmpty: Bool) -> Bool {
        if path.isEmpty { return allowEmpty }
        return path.utf8.count <= 1024 && path.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { validComponent(String($0)) && !$0.hasPrefix(".fusion-") }
    }

    static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && name.utf8.count <= 255 &&
        !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.value == 0xFFFD })
    }

    static func validCursor(_ cursor: String) -> Bool {
        validHex(cursor, count: 32)
    }

    static func validDigest(_ digest: String) -> Bool {
        validHex(digest, count: 64)
    }

    private static func validHex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func frame<Payload: Encodable>(_ opcode: Opcode, id: UInt32, payload: Payload) throws -> Data {
        var result = Data([opcode.rawValue])
        withUnsafeBytes(of: id.bigEndian) { result.append(contentsOf: $0) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        result.append(try encoder.encode(payload))
        guard id != 0, result.count <= maxFrame else { throw NativeSSHHelperError.invalidResponse }
        return result
    }

    @discardableResult
    static func validateHello(_ frame: Data, root: String,
                              architecture: NativeSSHHelperArchitecture?,
                              build: String = NativeSSHHelperPin.version) throws -> NativeSSHHelperArchitecture {
        do {
            let hello = try decode(Hello.self, frame: frame, id: 1)
            let baseCapabilities = ["list", "stat", "read", "write", "trash", "checkpoints"]
            let capabilities = build == NativeSSHHelperPin.previousVersion ? baseCapabilities :
                baseCapabilities + ["transactions", "gitConflict"]
            guard hello.version == version, hello.build == build,
                  let observed = NativeSSHHelperArchitecture(rawValue: hello.arch),
                  architecture.map({ $0 == observed }) ?? true,
                  hello.root.utf8.elementsEqual(root.utf8), hello.capabilities == capabilities,
                  hello.maxFrame == maxFrame, hello.maxRead == maxRead, hello.maxFile == maxFile else {
                throw NativeSSHHelperError.handshake
            }
            return observed
        } catch { throw NativeSSHHelperError.handshake }
    }

    static func decode<Result: Decodable>(_ type: Result.Type, frame: Data, id: UInt32) throws -> Result {
        guard (5...maxFrame).contains(frame.count), let status = frame.first,
              frame.dropFirst().prefix(4).reduce(UInt32(0), { ($0 << 8) | UInt32($1) }) == id else {
            throw NativeSSHHelperError.invalidResponse
        }
        switch status {
        case 0:
            do { return try JSONDecoder().decode(type, from: frame.dropFirst(5)) }
            catch { throw NativeSSHHelperError.invalidResponse }
        case 2: throw NativeSSHHelperError.pathRefused
        case 3: throw NativeSSHHelperError.pathMissing
        case 4: throw NativeSSHHelperError.limit
        case 5: throw NativeSSHHelperError.remoteIO
        case 7: throw NativeSSHHelperError.conflict
        case 8:
            let receipt = try? JSONDecoder().decode(UncertainReceipt.self, from: frame.dropFirst(5))
            let recoveryId = receipt?.recoveryId.flatMap { validCursor($0) ? $0 : nil }
            throw NativeSSHHelperError.uncertain(recoveryId: recoveryId)
        case 9: throw NativeSSHHelperError.checkpointLimit
        case 10: throw NativeSSHHelperError.checkpointReferenced
        case 11: throw NativeSSHHelperError.noLongerUndoable
        default: throw NativeSSHHelperError.invalidResponse
        }
    }
}

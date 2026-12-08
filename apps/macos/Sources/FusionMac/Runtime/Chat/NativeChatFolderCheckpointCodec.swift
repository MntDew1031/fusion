import CoreFoundation
import CryptoKit
import Foundation
import FusionCore

/// The v1 context document embedded in a folder chat's context.json.
enum NativeChatFolderCheckpointCodec {
    static let currentVersion = 1
    static let maximumCheckpointsPerThread = 4
    static let maximumThreads = 16
    static let maximumDocumentBytes = 4 * 1_024 * 1_024

    struct Document: Equatable, Sendable {
        let threads: [UUID: [NativeChatContextCheckpoint]]

        init(threads: [UUID: [NativeChatContextCheckpoint]] = [:]) {
            self.threads = threads.filter { !$0.value.isEmpty }
        }

        func checkpoints(for threadID: UUID) -> [NativeChatContextCheckpoint] {
            threads[threadID] ?? []
        }

        func recording(_ checkpoint: NativeChatContextCheckpoint) -> Document {
            var updated = threads
            var checkpoints = checkpoints(for: checkpoint.threadID)
            checkpoints.removeAll { $0.id == checkpoint.id || $0.throughMessageID == checkpoint.throughMessageID }
            checkpoints.append(checkpoint)
            updated[checkpoint.threadID] = Array(checkpoints.suffix(maximumCheckpointsPerThread))
            if updated.count > maximumThreads, let victim = updated.filter({ $0.key != checkpoint.threadID }).min(by: {
                ($0.value.map(\.createdAtMilliseconds).max() ?? 0, $0.key.uuidString)
                    < ($1.value.map(\.createdAtMilliseconds).max() ?? 0, $1.key.uuidString)
            }) {
                updated.removeValue(forKey: victim.key)
            }
            return Document(threads: updated)
        }
    }

    static func encode(_ document: Document) throws -> Data {
        let threads = document.threads.keys.sorted { $0.uuidString < $1.uuidString }.map { id in
            [
                "threadID": id.uuidString,
                "checkpoints": document.checkpoints(for: id).map(encodedV1),
            ] as [String: Any]
        }
        let object: [String: Any] = [
            "domain": "fusion.native-chat-context-checkpoints",
            "version": currentVersion,
            "threads": threads,
        ]
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        data.append(10)
        return data
    }

    static func decode(_ data: Data) throws -> Document {
        guard data.count <= maximumDocumentBytes else { throw NativeChatLibraryError.documentTooLarge }
        do { try StrictLocalJSONDocument.validate(data) }
        catch { throw NativeChatLibraryError.corrupt }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["domain", "version", "threads"],
              object["domain"] as? String == "fusion.native-chat-context-checkpoints",
              let version = object["version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(), isIntegral(version),
              let entries = object["threads"] as? [[String: Any]],
              entries.count <= maximumThreads else {
            throw NativeChatLibraryError.corrupt
        }
        guard version.intValue == currentVersion else { throw NativeChatLibraryError.unsupportedSchema }
        var threads: [UUID: [NativeChatContextCheckpoint]] = [:]
        for entry in entries {
            guard Set(entry.keys) == ["threadID", "checkpoints"],
                  let rawID = entry["threadID"] as? String, let threadID = UUID(uuidString: rawID),
                  threads[threadID] == nil,
                  let rawCheckpoints = entry["checkpoints"] as? [[String: Any]],
                  (1...maximumCheckpointsPerThread).contains(rawCheckpoints.count) else {
                throw NativeChatLibraryError.corrupt
            }
            var checkpoints: [NativeChatContextCheckpoint] = []
            for raw in rawCheckpoints {
                let checkpoint = try decodedV1(raw)
                guard checkpoint.threadID == threadID,
                      !checkpoints.contains(where: {
                          $0.id == checkpoint.id || $0.throughMessageID == checkpoint.throughMessageID
                      }) else { throw NativeChatLibraryError.corrupt }
                checkpoints.append(checkpoint)
            }
            threads[threadID] = checkpoints
        }
        return Document(threads: threads)
    }

    private static func encodedV1(_ checkpoint: NativeChatContextCheckpoint) -> [String: Any] {
        [
            "id": checkpoint.id.uuidString,
            "threadID": checkpoint.threadID.uuidString,
            "sourceThreadRevision": checkpoint.sourceThreadRevision,
            "throughMessageID": checkpoint.throughMessageID.uuidString,
            "sourceDigest": checkpoint.sourceDigest.map { String(format: "%02x", $0) }.joined(),
            "summary": checkpoint.summary,
            "createdAtMilliseconds": checkpoint.createdAtMilliseconds,
        ]
    }

    private static func decodedV1(
        _ raw: [String: Any]
    ) throws -> NativeChatContextCheckpoint {
        let expected: Set<String> = [
            "id", "threadID", "sourceThreadRevision", "throughMessageID",
            "sourceDigest", "summary", "createdAtMilliseconds",
        ]
        guard Set(raw.keys) == expected,
              let rawID = raw["id"] as? String, let id = UUID(uuidString: rawID),
              let rawThread = raw["threadID"] as? String, let threadID = UUID(uuidString: rawThread),
              let revision = raw["sourceThreadRevision"] as? NSNumber,
              CFGetTypeID(revision) != CFBooleanGetTypeID(), isIntegral(revision),
              revision.int64Value >= 0,
              let rawThrough = raw["throughMessageID"] as? String,
              let throughMessageID = UUID(uuidString: rawThrough),
              let rawDigest = raw["sourceDigest"] as? String,
              let digest = digestBytes(rawDigest),
              let summary = raw["summary"] as? String,
              let created = raw["createdAtMilliseconds"] as? NSNumber,
              CFGetTypeID(created) != CFBooleanGetTypeID(), isIntegral(created) else {
            throw NativeChatLibraryError.corrupt
        }
        do {
            return try NativeChatContextCheckpoint(
                id: id,
                threadID: threadID,
                sourceThreadRevision: UInt64(revision.int64Value),
                throughMessageID: throughMessageID,
                sourceDigest: digest,
                summary: summary,
                createdAtMilliseconds: created.int64Value
            )
        } catch {
            // The value validator is the single source of truth for what a
            // checkpoint may contain; a stored record that no longer satisfies it
            // is corrupt, never repaired into something acceptable.
            throw NativeChatLibraryError.corrupt
        }
    }

    /// A stored count is an exact integer. Reading only `intValue` would accept
    /// 1.9 as 1 and a fractional or out-of-range revision as a truncated one.
    private static func isIntegral(_ value: NSNumber) -> Bool {
        let double = value.doubleValue
        return double.isFinite && double.rounded() == double
            && abs(double) <= 9_007_199_254_740_991
    }

    private static func digestBytes(_ value: String) -> Data? {
        let characters = Array(value)
        guard characters.count == SHA256.byteCount * 2 else { return nil }
        var bytes = Data(capacity: SHA256.byteCount)
        var index = 0
        while index < characters.count {
            guard let byte = UInt8(String(characters[index...(index + 1)]), radix: 16),
                  characters[index].isHexDigit, characters[index + 1].isHexDigit,
                  !characters[index].isUppercase, !characters[index + 1].isUppercase else {
                return nil
            }
            bytes.append(byte)
            index += 2
        }
        return bytes
    }
}

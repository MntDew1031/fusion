import CryptoKit
import Foundation
import FusionCore

/// Physical JSONL framing for a logical folder transaction. Each part is bounded;
/// only a validated commit trailer's newline publishes the logical transaction.
/// The existing folder writer owns locking, authorization, fsync and metadata CAS.
enum NativeChatMultipartJournal {
    static let payloadBytes = 512 * 1_024
    private struct Probe: Decodable { let multipart: Int? }
    private struct Record: Codable {
        let multipart: Int
        let kind: String
        let id: UUID
        let index: Int?
        let payload: Data?
        let partCount: Int?
        let byteCount: Int?
        let partsBytes: Int64?
        let sha256: Data?
    }
    private static func record(_ bytes: Data) throws -> Record? {
        guard try JSONDecoder().decode(Probe.self, from: bytes).multipart != nil else { return nil }
        let value = try JSONDecoder().decode(Record.self, from: bytes)
        guard value.multipart == 1 else { throw NativeChatLibraryError.unsupportedSchema }
        if value.kind == "part" {
            guard let index = value.index, index >= 0,
                  let payload = value.payload, !payload.isEmpty, payload.count <= payloadBytes,
                  value.partCount == nil, value.byteCount == nil, value.partsBytes == nil,
                  value.sha256 == nil else { throw NativeChatLibraryError.corrupt }
        } else if value.kind == "commit" {
            guard value.index == nil, value.payload == nil,
                  let count = value.partCount, count > 1,
                  let bytes = value.byteCount, bytes > payloadBytes,
                  let physical = value.partsBytes, physical > 0,
                  value.sha256?.count == SHA256.byteCount else { throw NativeChatLibraryError.corrupt }
        } else { throw NativeChatLibraryError.corrupt }
        let expected: Set<String> = value.kind == "part"
            ? ["multipart", "kind", "id", "index", "payload"]
            : ["multipart", "kind", "id", "partCount", "byteCount", "partsBytes", "sha256"]
        guard let fields = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              Set(fields.keys) == expected else { throw NativeChatLibraryError.corrupt }
        return value
    }
    private static func line(_ record: Record, maximumRecordBytes: Int) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var result = try encoder.encode(record)
        guard result.count < maximumRecordBytes else { throw NativeChatLibraryError.invalidMessage }
        result.append(10)
        return result
    }
    static func encode(_ logical: Data, id: UUID, maximumRecordBytes: Int) throws -> Data {
        if logical.count < maximumRecordBytes { var result = logical; result.append(10); return result }
        var result = Data(), offset = 0, count = 0
        while offset < logical.count {
            let end = min(offset + payloadBytes, logical.count)
            result.append(try line(.init(multipart: 1, kind: "part", id: id,
                index: count, payload: logical.subdata(in: offset..<end), partCount: nil,
                byteCount: nil, partsBytes: nil, sha256: nil), maximumRecordBytes: maximumRecordBytes))
            offset = end; count += 1
        }
        let trailer = Record(multipart: 1, kind: "commit", id: id, index: nil, payload: nil,
            partCount: count, byteCount: logical.count, partsBytes: Int64(result.count),
            sha256: Data(SHA256.hash(data: logical)))
        result.append(try line(trailer, maximumRecordBytes: maximumRecordBytes))
        return result
    }
    static func forward(_ log: Int32, at offset: Int64, end: Int64, maximumRecordBytes: Int) throws -> (Data, Int64) {
        let (first, next) = try physicalForward(log, at: offset, end: end, maximumRecordBytes: maximumRecordBytes)
        guard let initial = try record(first) else { return (first, next) }
        guard initial.kind == "part", initial.index == 0 else { throw NativeChatLibraryError.corrupt }
        var logical = Data(), cursor = offset, count = 0
        while cursor < end {
            try Task.checkCancellation()
            let (bytes, following) = try physicalForward(log, at: cursor, end: end, maximumRecordBytes: maximumRecordBytes)
            guard let row = try record(bytes), row.id == initial.id else { throw NativeChatLibraryError.corrupt }
            if row.kind == "commit" {
                guard row.partCount == count, row.byteCount == logical.count,
                      row.partsBytes == cursor - offset,
                      row.sha256 == Data(SHA256.hash(data: logical)) else { throw NativeChatLibraryError.corrupt }
                return (logical, following)
            }
            guard row.index == count, let payload = row.payload else { throw NativeChatLibraryError.corrupt }
            logical.append(payload); count += 1; cursor = following
        }
        throw NativeChatLibraryError.corrupt
    }
    static func previousStart(_ log: Int32, end: Int64, maximumRecordBytes: Int) throws -> Int64 {
        let trailerStart = try physicalPreviousStart(log, end: end, maximumRecordBytes: maximumRecordBytes)
        let bytes = try NativeChatFolderIO.read(log, offset: trailerStart, count: Int(end - trailerStart - 1))
        guard let trailer = try record(bytes) else { return trailerStart }
        guard trailer.kind == "commit", let partsBytes = trailer.partsBytes,
              partsBytes <= trailerStart else { throw NativeChatLibraryError.corrupt }
        let start = trailerStart - partsBytes
        if start > 0 {
            guard try NativeChatFolderIO.read(log, offset: start - 1, count: 1).first == 10 else {
                throw NativeChatLibraryError.corrupt
            }
        }
        return start
    }
    /// Ignore only a contiguous, correctly ordered uncommitted multipart suffix.
    /// A complete malformed row or a committed bad digest remains corruption.
    static func completeEnd(_ log: Int32, size: Int64, maximumRecordBytes: Int) throws -> Int64 {
        var cursor = size, complete: Int64 = 0
        while cursor > 0 {
            let start = max(0, cursor - 65_536)
            let chunk = try NativeChatFolderIO.read(log, offset: start, count: Int(cursor - start))
            if let newline = chunk.lastIndex(of: 10) { complete = start + Int64(newline) + 1; break }
            guard size - start < maximumRecordBytes else { throw NativeChatLibraryError.corrupt }
            cursor = start
        }
        guard complete > 0 else { return 0 }
        var end = complete, expected: Int?, id: UUID?
        while end > 0 {
            let start = try physicalPreviousStart(log, end: end, maximumRecordBytes: maximumRecordBytes)
            let bytes = try NativeChatFolderIO.read(log, offset: start, count: Int(end - start - 1))
            guard let part = try record(bytes), part.kind == "part" else {
                guard expected == nil else { throw NativeChatLibraryError.corrupt }
                return complete
            }
            guard let index = part.index, expected == nil || expected == index,
                  id == nil || id == part.id else { throw NativeChatLibraryError.corrupt }
            if index == 0 { return start }
            expected = index - 1; id = part.id; end = start
        }
        throw NativeChatLibraryError.corrupt
    }
    private static func physicalPreviousStart(_ log: Int32, end: Int64, maximumRecordBytes: Int) throws -> Int64 {
        var cursor = end - 1
        while cursor > 0 {
            let start = max(0, cursor - 65_536)
            let chunk = try NativeChatFolderIO.read(log, offset: start, count: Int(cursor - start))
            if let newline = chunk.lastIndex(of: 10) {
                let position = start + Int64(newline) + 1
                guard end - position <= maximumRecordBytes else { throw NativeChatLibraryError.corrupt }
                return position
            }
            guard end - start <= maximumRecordBytes else { throw NativeChatLibraryError.corrupt }
            cursor = start
        }
        return 0
    }
    private static func physicalForward(_ log: Int32, at offset: Int64, end: Int64, maximumRecordBytes: Int) throws -> (Data, Int64) {
        var data = Data(), cursor = offset
        while cursor < end {
            let count = Int(min(65_536, end - cursor))
            let chunk = try NativeChatFolderIO.read(log, offset: cursor, count: count)
            if let newline = chunk.firstIndex(of: 10) {
                guard data.count + newline + 1 <= maximumRecordBytes else { throw NativeChatLibraryError.corrupt }
                data.append(chunk.prefix(newline))
                return (data, cursor + Int64(newline) + 1)
            }
            data.append(chunk)
            guard data.count < maximumRecordBytes else { throw NativeChatLibraryError.corrupt }
            cursor += Int64(count)
        }
        throw NativeChatLibraryError.corrupt
    }
}

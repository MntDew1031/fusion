import Darwin
import Foundation
import FusionCore

/// Only accounting aggregates, optional limits and short-lived request hashes cross this boundary.
actor NativeModelUsagePersistence {
    private typealias IO = NativeChatFolderIO
    private let rootURL: URL
    private let ownerID: LocalProfileID
    private let namedConnections: Bool
    private let fileName = "usage.json"
    private let lockName = ".usage.lock"
    private static let legacyDirectoryName = "model-usage"
    private var directoryName: String { namedConnections ? "model-usage-v3" : Self.legacyDirectoryName }

    init(rootURL: URL, ownerID: LocalProfileID, namedConnections: Bool = false) {
        self.rootURL = rootURL
        self.ownerID = ownerID
        self.namedConnections = namedConnections
    }

    func load() throws -> NativeModelUsageRecord {
        try coordinated { directory in
            if let current = try read(directory, named: namedConnections) { return current }
            guard namedConnections else { return NativeModelUsageRecord(ownerID: ownerID) }
            // Commit even an empty initial record so a subsequent run of an
            // older app cannot silently re-import its changed usage or limits.
            var current = try legacyRecord() ?? NativeModelUsageRecord(ownerID: ownerID)
            current.version = 3
            current.revision = 0
            try writeRecord(current, in: directory)
            return current
        }
    }

    func write(_ record: NativeModelUsageRecord, expecting revision: UInt64) throws {
        guard record.ownerID == ownerID, record.isValid,
              namedConnections ? record.version == 3 : record.version <= 2,
              revision < UInt64.max, record.revision == revision + 1 else { throw NativeModelUsageError.invalid }
        try coordinated { directory in
            let current = try read(directory, named: namedConnections)
            guard (current?.revision ?? 0) == revision else { throw NativeModelUsageError.changed }
            try writeRecord(record, in: directory)
        }
    }

    private func writeRecord(_ record: NativeModelUsageRecord, in directory: Int32) throws {
        guard record.isValid else { throw NativeModelUsageError.invalid }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(record)
        guard data.count <= Self.maximumBytes(named: namedConnections) else { throw NativeModelUsageError.capacity }
        try IO.atomic(directory, name: fileName, data: data)
    }

    private func coordinated<T>(_ body: (Int32) throws -> T) throws -> T {
        let parent = try IO.parent(rootURL)
        defer { Darwin.close(parent) }
        let directory = try IO.directory(parent, directoryName, create: true)
        defer { Darwin.close(directory) }
        return try withLock(in: directory, name: directoryName,
                            create: !entryExists(directory, fileName), body)
    }

    private func legacyRecord() throws -> NativeModelUsageRecord? {
        let parent = try IO.parent(rootURL, create: false)
        defer { Darwin.close(parent) }
        let name = Self.legacyDirectoryName
        guard try entryExists(parent, name) else { return nil }
        let directory = try IO.directory(parent, name)
        defer { Darwin.close(directory) }
        guard try entryExists(directory, fileName) else { return nil }
        return try withLock(in: directory, name: name, create: false) {
            try read($0, named: false)
        }
    }

    private func entryExists(_ directory: Int32, _ name: String) throws -> Bool {
        var info = stat()
        let exists = fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0
        guard exists || errno == ENOENT else { throw IO.fail() }
        return exists
    }

    private func withLock<T>(in directory: Int32, name: String, create: Bool,
                             _ body: (Int32) throws -> T) throws -> T {
        let lock = try IO.file(directory, lockName, create: create)
        defer { Darwin.close(lock) }
        try IO.lock(lock)
        defer { _ = flock(lock, LOCK_UN) }
        try IO.matches(lock, directory, lockName)
        try validateLocation(directory, name: name)
        let result = try body(directory)
        try IO.matches(lock, directory, lockName)
        try validateLocation(directory, name: name)
        return result
    }

    private func validateLocation(_ directory: Int32, name: String) throws {
        let parent = try IO.parent(rootURL, create: false)
        defer { Darwin.close(parent) }
        let current = try IO.directory(parent, name)
        defer { Darwin.close(current) }
        var expected = stat(), actual = stat()
        guard fstat(directory, &expected) == 0, fstat(current, &actual) == 0,
              expected.st_dev == actual.st_dev, expected.st_ino == actual.st_ino else {
            throw NativeModelUsageError.changed
        }
    }

    private func validPeriods(_ periods: [[String: Any]], version: Int) -> Bool {
        let required: Set<String> = ["modelID", "route", "requests", "reportedInputTokens", "estimatedInputTokens", "reportedRequests", "estimatedRequests"]
        var optional: Set<String> = version == 1 ? [] : ["reportedOutputTokens", "outputReportingRequests", "reportedTotalTokens", "totalReportingRequests", "reportedCostMicros", "costReportingRequests"]
        if version == 3 { optional.insert("reportedCostProvider") }
        return periods.allSatisfy { period in
            guard Set(period.keys) == ["month", "rows"], let rows = period["rows"] as? [[String: Any]] else { return false }
            return rows.allSatisfy { required.isSubset(of: Set($0.keys)) && Set($0.keys).isSubset(of: required.union(optional)) }
        }
    }

    private static func maximumBytes(named: Bool) -> Int { named ? 16_777_216 : 2_097_152 }

    private func read(_ directory: Int32, named: Bool) throws -> NativeModelUsageRecord? {
        var info = stat()
        if fstatat(directory, fileName, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw IO.fail()
        }
        let fd = try IO.file(directory, fileName)
        defer { Darwin.close(fd) }
        let size = try IO.info(fd).st_size
        guard size <= Int64(Self.maximumBytes(named: named)) else { throw NativeModelUsageError.capacity }
        let data = try IO.read(fd, offset: 0, count: Int(size))
        try StrictLocalJSONDocument.validate(data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["version"] as? Int, named ? version == 3 : (1...2).contains(version),
              Set(object.keys) == (version == 1
                ? ["version", "ownerID", "revision", "policy", "months"]
                : ["version", "ownerID", "revision", "policy", "months", "days", "replayEntries"]),
              let policy = object["policy"] as? [String: Any],
              Set(policy.keys).isSubset(of: version == 1 ? ["requestLimit", "inputTokenLimit"]
                : ["requestLimit", "inputTokenLimit", "dailyRequestLimit", "dailyInputTokenLimit"]),
              let months = object["months"] as? [[String: Any]],
              validPeriods(months, version: version) else { throw NativeModelUsageError.invalid }
        if version >= 2 {
            guard let days = object["days"] as? [[String: Any]], validPeriods(days, version: version),
                  let replay = object["replayEntries"] as? [[String: Any]],
                  replay.allSatisfy({ Set($0.keys) == ["digest", "createdAtMilliseconds"] }) else {
                throw NativeModelUsageError.invalid
            }
        }
        let record = try JSONDecoder().decode(NativeModelUsageRecord.self, from: data)
        guard record.ownerID == ownerID, record.isValid else { throw NativeModelUsageError.invalid }
        return record
    }
}

import Darwin
import Foundation
import FusionCore

/// Only accounting aggregates, optional limits and short-lived request hashes cross this boundary.
actor NativeModelUsagePersistence {
    private typealias IO = NativeChatFolderIO
    private let rootURL: URL
    private let ownerID: LocalProfileID
    private let fileName = "usage.json"
    private let lockName = ".usage.lock"

    init(rootURL: URL, ownerID: LocalProfileID) {
        self.rootURL = rootURL
        self.ownerID = ownerID
    }

    func load() throws -> NativeModelUsageRecord {
        try coordinated { directory in
            try read(directory) ?? NativeModelUsageRecord(ownerID: ownerID)
        }
    }

    func write(_ record: NativeModelUsageRecord, expecting revision: UInt64) throws {
        guard record.ownerID == ownerID, record.isValid,
              revision < UInt64.max, record.revision == revision + 1 else { throw NativeModelUsageError.invalid }
        try coordinated { directory in
            let current = try read(directory)
            guard (current?.revision ?? 0) == revision else { throw NativeModelUsageError.changed }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(record)
            guard data.count <= 2_097_152 else { throw NativeModelUsageError.capacity }
            try IO.atomic(directory, name: fileName, data: data)
        }
    }

    private func coordinated<T>(_ body: (Int32) throws -> T) throws -> T {
        let parent = try IO.parent(rootURL)
        defer { Darwin.close(parent) }
        let directory = try IO.directory(parent, "model-usage", create: true)
        defer { Darwin.close(directory) }
        var info = stat()
        let exists = fstatat(directory, fileName, &info, AT_SYMLINK_NOFOLLOW) == 0
        guard exists || errno == ENOENT else { throw IO.fail() }
        let lock = try IO.file(directory, lockName, create: !exists)
        defer { Darwin.close(lock) }
        try IO.lock(lock)
        defer { _ = flock(lock, LOCK_UN) }
        try IO.matches(lock, directory, lockName)
        try validateLocation(directory)
        let result = try body(directory)
        try IO.matches(lock, directory, lockName)
        try validateLocation(directory)
        return result
    }

    private func validateLocation(_ directory: Int32) throws {
        let parent = try IO.parent(rootURL, create: false)
        defer { Darwin.close(parent) }
        let current = try IO.directory(parent, "model-usage")
        defer { Darwin.close(current) }
        var expected = stat(), actual = stat()
        guard fstat(directory, &expected) == 0, fstat(current, &actual) == 0,
              expected.st_dev == actual.st_dev, expected.st_ino == actual.st_ino else {
            throw NativeModelUsageError.changed
        }
    }

    private func validPeriods(_ periods: [[String: Any]], version: Int) -> Bool {
        let required: Set<String> = ["modelID", "route", "requests", "reportedInputTokens", "estimatedInputTokens", "reportedRequests", "estimatedRequests"]
        let optional: Set<String> = version == 1 ? [] : ["reportedOutputTokens", "outputReportingRequests", "reportedTotalTokens", "totalReportingRequests", "reportedCostMicros", "costReportingRequests"]
        return periods.allSatisfy { period in
            guard Set(period.keys) == ["month", "rows"], let rows = period["rows"] as? [[String: Any]] else { return false }
            return rows.allSatisfy { required.isSubset(of: Set($0.keys)) && Set($0.keys).isSubset(of: required.union(optional)) }
        }
    }

    private func read(_ directory: Int32) throws -> NativeModelUsageRecord? {
        var info = stat()
        if fstatat(directory, fileName, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw IO.fail()
        }
        let fd = try IO.file(directory, fileName)
        defer { Darwin.close(fd) }
        let size = try IO.info(fd).st_size
        guard size <= 2_097_152 else { throw NativeModelUsageError.capacity }
        let data = try IO.read(fd, offset: 0, count: Int(size))
        try StrictLocalJSONDocument.validate(data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["version"] as? Int, (1...2).contains(version),
              Set(object.keys) == (version == 1
                ? ["version", "ownerID", "revision", "policy", "months"]
                : ["version", "ownerID", "revision", "policy", "months", "days", "replayEntries"]),
              let policy = object["policy"] as? [String: Any],
              Set(policy.keys).isSubset(of: version == 1 ? ["requestLimit", "inputTokenLimit"]
                : ["requestLimit", "inputTokenLimit", "dailyRequestLimit", "dailyInputTokenLimit"]),
              let months = object["months"] as? [[String: Any]],
              validPeriods(months, version: version) else { throw NativeModelUsageError.invalid }
        if version == 2 {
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

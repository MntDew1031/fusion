import Foundation
import CoreFoundation
import CryptoKit
import Darwin

struct GuardFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}
struct GuardSystemFailure: Error, CustomStringConvertible {
    let description: String
    init(_ path: String) { description = "[Errno \(errno)] \(String(cString: strerror(errno))): '\(path)'" }
}
struct GuardIdentity: Equatable { let device: dev_t; let inode: ino_t }
struct GuardPair { let date: String; let path: String; let scoped: Bool; let build: Int }
extension String {
    var guardName: String { (self as NSString).lastPathComponent }
    var guardParent: String { (self as NSString).deletingLastPathComponent }
    func guardJoin(_ child: String) -> String { self == "/" ? "/" + child : self + "/" + child }
}
enum GuardFS {
    static func fail(_ message: String) throws -> Never { throw GuardFailure(message) }
    static func check(_ value: Bool, _ message: String) throws { if !value { throw GuardFailure(message) } }
    static func statPath(_ path: String) throws -> stat { var info = stat(); if lstat(path, &info) != 0 { throw GuardSystemFailure(path) }; return info }
    static func statAt(_ fd: Int32, _ name: String) throws -> stat { var info = stat(); if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 { throw GuardSystemFailure(name) }; return info }
    static func statFD(_ fd: Int32) throws -> stat { var info = stat(); if fstat(fd, &info) != 0 { throw GuardSystemFailure("descriptor") }; return info }
    static func exists(_ path: String) -> Bool { var info = stat(); return lstat(path, &info) == 0 }
    static func dir(_ s: stat) -> Bool { s.st_mode & S_IFMT == S_IFDIR }
    static func file(_ s: stat) -> Bool { s.st_mode & S_IFMT == S_IFREG }
    static func link(_ s: stat) -> Bool { s.st_mode & S_IFMT == S_IFLNK }
    static func mode(_ s: stat) -> mode_t { s.st_mode & 0o7777 }
    static func id(_ s: stat) -> GuardIdentity { GuardIdentity(device: s.st_dev, inode: s.st_ino) }
    static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), !["f", "d"].contains(String(cString: number.objCType)) else { return nil }
        return number.int64Value
    }
    static func bool(_ value: Any?, _ expected: Bool) -> Bool { guard let value = value as? NSNumber else { return false }; return CFGetTypeID(value) == CFBooleanGetTypeID() && value.boolValue == expected }
    static func equal(_ a: Any?, _ b: Any?) -> Bool { guard let a = a, let b = b else { return a == nil && b == nil }; return (a as AnyObject).isEqual?(b) ?? false }
    static func match(_ pattern: String, _ value: String) -> [String]? {
        let regex = try! NSRegularExpression(pattern: "^(?:" + pattern + ")$")
        let range = NSRange(value.startIndex..., in: value)
        guard let result = regex.firstMatch(in: value, range: range), result.range == range else { return nil }
        return (0..<result.numberOfRanges).map { i in guard let r = Range(result.range(at: i), in: value) else { return "" }; return String(value[r]) }
    }
    static func requireDirectory(_ path: String) throws { let s = try statPath(path); try check(dir(s) && s.st_uid == getuid(), "expected owned directory: \(path.guardName)") }
    static func requireRegular(_ path: String) throws { let s = try statPath(path); try check(file(s) && s.st_uid == getuid(), "expected owned regular file: \(path.guardName)") }
    static func directory<T>(_ path: String, _ body: (Int32) throws -> T) throws -> T {
        try check(path.hasPrefix("/"), "expected an absolute directory path")
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var descriptor = open("/", flags)
        if descriptor < 0 { throw GuardSystemFailure("/") }
        defer { close(descriptor) }
        for part in path.split(separator: "/") where part != "." {
            try check(part != "..", "untrusted directory path")
            let child = openat(descriptor, String(part), flags)
            if child < 0 { throw GuardSystemFailure(String(part)) }
            close(descriptor); descriptor = child
        }
        return try body(descriptor)
    }
    static func names(_ fd: Int32) throws -> [String] {
        // A separately opened descriptor avoids sharing a directory stream offset.
        let copy = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if copy < 0 { throw GuardSystemFailure(".") }
        guard let stream = fdopendir(copy) else { close(copy); throw GuardSystemFailure("directory stream") }
        defer { closedir(stream) }
        var names: [String] = []
        errno = 0
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) } }
            if name != "." && name != ".." { names.append(name) }
            errno = 0
        }
        if errno != 0 { throw GuardSystemFailure("directory stream") }
        return names
    }
    static func names(_ path: String) throws -> [String] { try directory(path) { try names($0) } }
    static func sync(_ fd: Int32) throws { if fsync(fd) != 0 { throw GuardSystemFailure("fsync") } }
    static func read(_ fd: Int32, limit: Int? = nil) throws -> Data {
        var data = Data(), bytes = [UInt8](repeating: 0, count: 1024 * 1024)
        while true {
            let capacity = limit.map { min(bytes.count, $0 + 1 - data.count) } ?? bytes.count
            if capacity <= 0 { break }
            let count = Darwin.read(fd, &bytes, capacity)
            if count < 0 { if errno == EINTR { continue }; throw GuardSystemFailure("read") }
            if count == 0 { break }; data.append(contentsOf: bytes.prefix(count))
        }
        return data
    }
    static func write(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0 { if errno == EINTR { continue }; throw GuardSystemFailure("write") }
                if count == 0 { throw GuardFailure("short receipt write") }; offset += count
            }
        }
    }
    static func receipt(_ fd: Int32) throws -> [String: Any] {
        let fileFD = openat(fd, "VERIFIED.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fileFD < 0 { throw GuardSystemFailure("VERIFIED.json") }; defer { close(fileFD) }
        let s = try statFD(fileFD)
        try check(file(s) && s.st_uid == getuid() && s.st_nlink == 1, "expected owned regular file: VERIFIED.json")
        let data = try read(fileFD, limit: 1024 * 1024)
        try check(data.count <= 1024 * 1024, "oversized paired backup receipt")
        guard let json = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] else { throw GuardFailure("newest earlier paired backup receipt is malformed") }
        return json
    }
    static func verifiedReceipt(_ path: String, _ validation: String) throws -> [String: Any] {
        let json = try directory(path) { try receipt($0) }
        try check(json["status"] as? String == "verified" && json["backup"] as? String == path, "newest earlier paired backup has no matching verified receipt")
        try check(json["privateValidation"] as? String == validation, "newest earlier paired backup validation is unknown")
        try requireDirectory(path.guardJoin("Fusion.app")); try requireDirectory(path.guardJoin("preferences"))
        let typed = bool(json["allowlistedPreferenceSnapshot"], true)
        let opaque = bool(json["opaquePreferenceBackup"], true) && bool(json["preferenceValuesParsed"], false)
        try check(typed != opaque, "newest earlier paired backup has no unambiguous preference snapshot")
        try requireRegular(path.guardJoin("preferences/" + (typed ? "nonsecret.plist" : "production-preferences.plist")))
        return json
    }
    static let pairedPattern = "(scoped-)?preinstall-([0-9]+)-([0-9]{8}T[0-9]{6}Z)"
    static func pair(_ path: String) -> GuardPair? { guard let m = match(pairedPattern, path.guardName), let build = Int(m[2]) else { return nil }; return GuardPair(date: m[3], path: path, scoped: !m[1].isEmpty, build: build) }
    static func sortedPairs(_ pairs: [GuardPair]) -> [GuardPair] { pairs.sorted { $0.date == $1.date ? $0.path > $1.path : $0.date > $1.date } }
    static func earlierPairs(_ backups: String, _ build: Int, _ paired: String?) throws -> [GuardPair] { sortedPairs(try names(backups).compactMap { pair(backups.guardJoin($0)) }.filter { $0.build <= build && $0.path != paired }) }
    static func validation(_ scoped: Bool) -> String { (scoped ? "scoped " : "") + "opaque copies and metadata inventory" }
    static func arguments(_ args: [String], values: Set<String>, flags: Set<String> = []) throws -> [String: String] {
        var result: [String: String] = [:], i = 0
        while i < args.count {
            let arg = args[i]
            if flags.contains(arg) { result[arg] = "true"; i += 1 }
            else if values.contains(arg), i + 1 < args.count { result[arg] = args[i + 1]; i += 2 }
            else { throw GuardFailure("unrecognized or incomplete argument: \(arg)") }
        }
        return result
    }
    static func output(_ text: String) { print(text); fflush(stdout) }
    static func error(_ text: String) { fputs(text + "\n", stderr) }
    static func normalized(_ path: String) -> String { let prefix = path.hasPrefix("/") ? "/" : ""; let parts = path.split(separator: "/").filter { $0 != "." }; return prefix + parts.joined(separator: "/") }
}

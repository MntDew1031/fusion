import Darwin
import Foundation

/// An owner-created local opt-in for Developer updates only. It neither grants
/// server access nor changes the Stable/Beta feed or update verification policy.
enum NativeDeveloperUpdateProfile {
    static let fileName = "DeveloperUpdateProfile.json"
    private static let maximumBytes = 4_096

    static func feedURL(profileDirectory: URL) -> URL? {
        guard profileDirectory.isFileURL, !profileDirectory.path.utf8.contains(0) else { return nil }
        let directory = open(profileDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        var directoryInfo = stat()
        guard fstat(directory, &directoryInfo) == 0,
              directoryInfo.st_mode & S_IFMT == S_IFDIR,
              directoryInfo.st_uid == getuid(), directoryInfo.st_mode & 0o7777 == 0o700 else { return nil }

        let file = openat(directory, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var before = stat()
        guard fstat(file, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_uid == getuid(), before.st_nlink == 1, before.st_mode & 0o7777 == 0o600,
              before.st_size > 0, before.st_size <= maximumBytes else { return nil }
        var bytes = [UInt8](repeating: 0, count: maximumBytes + 1)
        let count = bytes.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, $0.count) }
        var after = stat()
        var named = stat()
        guard count == before.st_size,
              fstat(file, &after) == 0, sameFile(before, after),
              fstatat(directory, fileName, &named, AT_SYMLINK_NOFOLLOW) == 0, sameFile(after, named),
              let text = String(bytes: bytes.prefix(count), encoding: .utf8) else { return nil }

        // JSONSerialization collapses duplicate keys. First require exactly one
        // literal field and one JSON string, then let it decode string escapes.
        let schema = #"\A[ \t\r\n]*\{[ \t\r\n]*"feedURL"[ \t\r\n]*:[ \t\r\n]*"(?:[^"\\\x00-\x1F]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*"[ \t\r\n]*\}[ \t\r\n]*\z"#
        guard text.range(of: schema, options: .regularExpression) != nil,
              let value = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String],
              value.count == 1, let raw = value["feedURL"] else { return nil }
        return validatedFeedURL(raw)
    }

    private static func sameFile(_ left: stat, _ right: stat) -> Bool {
        left.st_dev == right.st_dev && left.st_ino == right.st_ino && left.st_uid == right.st_uid
            && left.st_mode == right.st_mode && left.st_nlink == right.st_nlink && left.st_size == right.st_size
            && left.st_mtimespec.tv_sec == right.st_mtimespec.tv_sec
            && left.st_mtimespec.tv_nsec == right.st_mtimespec.tv_nsec
            && left.st_ctimespec.tv_sec == right.st_ctimespec.tv_sec
            && left.st_ctimespec.tv_nsec == right.st_ctimespec.tv_nsec
    }

    private static func validatedFeedURL(_ raw: String) -> URL? {
        guard raw.unicodeScalars.allSatisfy({ (0x21...0x7e).contains($0.value) }),
              raw.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !raw.contains("%"), !raw.contains("\\"), !raw.contains("/./"), !raw.contains("/../"),
              let url = URL(string: raw), url.scheme == "https",
              let path = URLComponents(string: raw)?.percentEncodedPath,
              let host = url.host,
              host.range(of: #"\A[A-Za-z0-9.-]+\z"#, options: .regularExpression) != nil,
              url.port.map({ (1...65_535).contains($0) }) ?? true,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              path.range(of: #"\A/api/v1/repos/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/releases/latest\z"#,
                             options: .regularExpression) != nil ||
              path.range(of: #"\A/(?:[A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+\.json\z"#,
                             options: .regularExpression) != nil else { return nil }
        return url
    }
}

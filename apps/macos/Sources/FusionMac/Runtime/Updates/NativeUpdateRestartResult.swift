import Darwin
import Foundation

struct NativeUpdateProblem {
    let message: String
    let downloadTitle: String
    let downloadURL: URL?

    init(_ message: String, version: String, build: Int, afterRestart: Bool = false,
         downloadTrack: NativeUpdateFeed.GitHubRelease.Track? = .stable,
         github: NativeUpdateFeed.GitHubRelease = .publicRelease) {
        self.message = message
        downloadTitle = afterRestart ? "Download it instead" : "Download the update"
        downloadURL = downloadTrack.map {
            github.dmgURL(version: version, build: build, track: $0)
        }
    }

    static var retryAfterPreferencesWrite: Self {
        Self(retryMessage: "Fusion couldn't finish preparing the update. Try again.")
    }

    private init(retryMessage: String) {
        message = retryMessage
        downloadTitle = ""
        downloadURL = nil
    }
}

// The updater writes only a code. Never display shell output or a filesystem path.
enum NativeUpdateFailureReason: String {
    case permission, location, quarantine, signature, staged, running, profile, preferencesPending, replacement, relaunch, unknown

    var explanation: String {
        switch self {
        case .permission: "Fusion no longer has permission to replace the app"
        case .location: "Fusion was opened from a different install location"
        case .quarantine: "macOS opened Fusion from a temporary location"
        case .signature: "the app's signature or notarization could not be verified"
        case .staged: "the verified update files were missing or changed"
        case .running: "Fusion did not finish quitting"
        case .profile: "Fusion could not prepare its local update files"
        case .preferencesPending: "macOS did not finish saving Fusion's update settings"
        case .replacement: "macOS could not replace the app"
        case .relaunch: "macOS could not reopen the updated app"
        case .unknown: "the updater did not finish"
        }
    }
}

enum NativeUpdateRestartResult {
    case installed(version: String, build: Int)
    case failed(NativeUpdateProblem)

    static let targetKey = "fusion.native.updates.restartTarget"
    private static let maximumResultSize = 64
    private static let preferencesRetryMarker = "update-preferences-retry.txt"

    static func consume(defaults: UserDefaults, profile: URL?, version: String?, build: Int,
                        github: NativeUpdateFeed.GitHubRelease = .publicRelease) -> Self? {
        let retryAttempt = takePreferencesRetry(profile: profile)
        guard let target = defaults.dictionary(forKey: targetKey) else {
            return retryAttempt.map { _ in .failed(.retryAfterPreferencesWrite) }
        }
        defaults.removeObject(forKey: targetKey)
        let attempt = target["attempt"] as? String
        if let retryAttempt, retryAttempt == attempt { return .failed(.retryAfterPreferencesWrite) }
        guard let targetVersion = target["version"] as? String,
              targetVersion.utf8.count <= 64,
              targetVersion.range(of: #"\A[0-9]+\.[0-9]+\.[0-9]+\z"#, options: .regularExpression) != nil,
              let targetBuild = target["build"] as? Int, (1...999_999_999).contains(targetBuild) else { return nil }
        if targetVersion == version && targetBuild == build { return .installed(version: targetVersion, build: targetBuild) }
        let reason = readReason(profile: profile, attempt: attempt) ?? .unknown
        if reason == .preferencesPending { return .failed(.retryAfterPreferencesWrite) }
        // Older restart records predate profiles and used the Stable download link.
        let downloadTrack: NativeUpdateFeed.GitHubRelease.Track? = if let raw = target["downloadTrack"] {
            (raw as? String).flatMap(NativeUpdateFeed.GitHubRelease.Track.init(rawValue:))
        } else {
            .stable
        }
        return .failed(NativeUpdateProblem("Update to \(targetVersion) didn't install: \(reason.explanation).",
                                           version: targetVersion, build: targetBuild, afterRestart: true,
                                           downloadTrack: downloadTrack, github: github))
    }

    static func canPrepare(in profile: URL) -> Bool {
        guard let parent = openProfile(profile) else { return false }
        defer { close(parent) }
        guard Darwin.access(profile.path, W_OK | X_OK) == 0,
              Darwin.access(profile.path, _WRITE_OK) == 0 else { return false }
        var info = stat()
        if fstatat(parent, "logs", &info, AT_SYMLINK_NOFOLLOW) != 0 {
            return errno == ENOENT && Darwin.access(profile.path, _APPEND_OK) == 0
        }
        return info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid()
            && faccessat(parent, "logs", W_OK | X_OK, AT_SYMLINK_NOFOLLOW) == 0
    }

    private static func openProfile(_ profile: URL) -> Int32? {
        let parent = open(profile.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { return nil }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700 else {
            close(parent)
            return nil
        }
        return parent
    }

    private static func readReason(profile: URL?, attempt: String?) -> NativeUpdateFailureReason? {
        guard let attempt, UUID(uuidString: attempt)?.uuidString.lowercased() == attempt,
              let code = readResultLine(profile: profile, name: "update-result-\(attempt).txt") else { return nil }
        return NativeUpdateFailureReason(rawValue: code)
    }

    private static func takePreferencesRetry(profile: URL?) -> String? {
        guard let attempt = readResultLine(profile: profile, name: preferencesRetryMarker, consume: true),
              UUID(uuidString: attempt)?.uuidString.lowercased() == attempt else { return nil }
        return attempt
    }

    private static func readResultLine(profile: URL?, name: String, consume: Bool = false) -> String? {
        guard let profile, let parent = openProfile(profile) else { return nil }
        defer { close(parent) }
        let file = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o7777 == 0o600,
              info.st_size > 1, info.st_size <= maximumResultSize else { return nil }
        var bytes = [UInt8](repeating: 0, count: maximumResultSize + 1)
        let count = bytes.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, $0.count) }
        guard count == info.st_size, bytes[count - 1] == 0x0a,
              let value = String(bytes: bytes.prefix(count - 1), encoding: .ascii) else { return nil }
        if consume {
            var current = stat()
            guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  current.st_dev == info.st_dev, current.st_ino == info.st_ino,
                  unlinkat(parent, name, 0) == 0 else { return nil }
        }
        return value
    }
}

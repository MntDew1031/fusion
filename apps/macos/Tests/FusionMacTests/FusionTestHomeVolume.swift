import Darwin
import Foundation

/// Returns a directory without symlink components on the same local volume as `HOME`.
/// On standard Macs where `HOME` and `/private/tmp` share a volume, this returns `/private/tmp`.
/// When tests isolate `HOME` onto an external SSD volume, this uses `<HOME>/.fusion-test-tmp`
/// so same-volume APFS recovery and home-volume identity checks match `Application Support`.
enum FusionTestHomeVolume {
    static var baseDirectory: URL {
        let manager = FileManager.default
        let home = manager.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        let appSupport = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        try? manager.createDirectory(at: appSupport, withIntermediateDirectories: true,
                                     attributes: [.posixPermissions: 0o700])
        if let override = ProcessInfo.processInfo.environment["FUSION_AGENT_RECOVERY_VOLUME"],
           !override.isEmpty {
            let url = URL(fileURLWithPath: override, isDirectory: true).resolvingSymlinksInPath()
            try? manager.createDirectory(at: url, withIntermediateDirectories: true,
                                         attributes: [.posixPermissions: 0o700])
            return url
        }
        let systemTmp = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        var homeStat = stat()
        var tmpStat = stat()
        if stat(home.path, &homeStat) == 0, stat(systemTmp.path, &tmpStat) == 0,
           homeStat.st_dev == tmpStat.st_dev {
            return systemTmp
        }
        let localTmp = home.appendingPathComponent(".fusion-test-tmp", isDirectory: true)
        try? manager.createDirectory(at: localTmp, withIntermediateDirectories: true,
                                     attributes: [.posixPermissions: 0o700])
        return localTmp
    }
}

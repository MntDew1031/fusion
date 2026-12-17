import Foundation

/// Direct runtime fixtures can use a verified pinned Node when the developer Node is unavailable.
/// The override applies only to test process launches.
enum NativeMemoryFixtureNode {
    static let executableURL: URL = {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["FUSION_NATIVE_FIXTURE_NODE"] {
            precondition(path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: path),
                         "Memory runtime fixtures require an executable absolute Node path.")
            return URL(fileURLWithPath: path)
        }
        let homebrew = "/opt/homebrew/bin/node"
        if FileManager.default.isExecutableFile(atPath: homebrew) {
            return URL(fileURLWithPath: homebrew)
        }
        if let searchPath = environment["PATH"] {
            for directory in searchPath.split(separator: ":") {
                let candidate = URL(fileURLWithPath: String(directory), isDirectory: true)
                    .appendingPathComponent("node").path
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return URL(fileURLWithPath: candidate)
                }
            }
        }
        return URL(fileURLWithPath: homebrew)
    }()
}

import Foundation

/// Direct runtime fixtures can use a verified pinned Node when the developer Node is unavailable.
/// The override applies only to test process launches.
enum NativeMemoryFixtureNode {
    static let executableURL: URL = {
        guard let path = ProcessInfo.processInfo.environment["FUSION_NATIVE_FIXTURE_NODE"] else {
            return URL(fileURLWithPath: "/opt/homebrew/bin/node")
        }
        precondition(path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: path),
                     "Memory runtime fixtures require an executable absolute Node path.")
        return URL(fileURLWithPath: path)
    }()
}

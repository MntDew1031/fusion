#if DEBUG && !FUSION_RELEASE_BUILD
import Foundation
import Network
import WebKit

@MainActor
enum NativeTestWebKitNetwork {
    // The packaging build can use DEBUG. Only XCTest should honor fixture settings.
    private static var isXCTestHost: Bool { ProcessInfo.processInfo.processName == "xctest" }

    static func permitsNavigation(to url: URL?) -> Bool {
        let environment = ProcessInfo.processInfo.environment
        guard isXCTestHost, environment["FUSION_NATIVE_TEST_WEBKIT_PROXY_PORT"] != nil,
              let url, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return true }
        let host = url.host(percentEncoded: false)?.lowercased()
        if host == "localhost" || host == "::1" || host == "[::1]" { return true }
        if let host, IPv4Address(host)?.rawValue.first == 127 { return true }
        if let path = environment["FUSION_NATIVE_TEST_NETWORK_VIOLATION"] {
            do {
                try Data("Non-loopback WebKit navigation blocked\n".utf8)
                    .write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
            } catch CocoaError.fileWriteFileExists {
                // A prior refusal already makes this run fail.
            } catch {
                preconditionFailure("Could not record the native fixture network refusal")
            }
        }
        return false
    }

    static func configure(_ configuration: WKWebViewConfiguration) {
        guard isXCTestHost,
              let value = ProcessInfo.processInfo.environment["FUSION_NATIVE_TEST_WEBKIT_PROXY_PORT"] else { return }
        guard let number = UInt16(value), number != 0, let port = NWEndpoint.Port(rawValue: number) else {
            preconditionFailure("Invalid native test WebKit proxy port")
        }
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))
        proxy.excludedDomains = ["localhost", "127.0.0.1", "::1"]
        proxy.allowFailover = false
        configuration.websiteDataStore.proxyConfigurations = [proxy]
    }
}
#endif

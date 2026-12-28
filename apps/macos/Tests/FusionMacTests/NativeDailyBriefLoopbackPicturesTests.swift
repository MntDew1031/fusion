import AppKit
import Foundation
import FusionCore
import Security
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeDailyBriefLoopbackPicturesTests: XCTestCase {
    func testProductionReaderOnLoopbackAndCaptureStates() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let fixture = environment["FUSION_BRIEF_PICTURE_FIXTURE"],
              let pictures = environment["FUSION_HOME_PICTURES"] else {
            throw XCTSkip("The guarded Daily Brief proof supplies a private HTTPS fixture.")
        }
        let root = URL(fileURLWithPath: fixture, isDirectory: true)
        let output = URL(fileURLWithPath: pictures, isDirectory: true)
        let certificate = try Data(contentsOf: root.appendingPathComponent("tls/ca.der"))
        let preferences = try XCTUnwrap(UserDefaults(suiteName: "FusionHomeProof-\(UUID())"))
        XCTAssertFalse(preferences.bool(forKey: "fusion.homeBrief.enabled"))
        var clients: [String: PictureTransport] = [:]
        var models: [String: NativeHomeBrief] = [:]
        let fixtureNode = HomeBriefManagedNode(id: try XCTUnwrap(UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")),
                                               name: "Sample Node")
        for name in ["ready", "waiting", "empty", "old-server"] {
            let text = try String(contentsOf: root.appendingPathComponent(name + ".port"), encoding: .utf8)
            let port = try XCTUnwrap(Int(text.trimmingCharacters(in: .whitespacesAndNewlines)))
            let issuer = try NativeIssuer("https://127.0.0.1:\(port)")
            let session = try NativeSession(issuer: issuer, sessionId: UUID(),
                account: NativeAccount(ownerId: "daily-brief-proof", displayName: "Sample account",
                                       email: "daily-brief@example.invalid"),
                expiresAt: .distantFuture, capabilities: NativeCapability.allCases)
            let token = try NativeAccessToken("fna1_" + String(repeating: "A", count: 43))
            let transport = try PictureTransport(port: port, certificate: certificate)
            clients[name] = transport
            models[name] = NativeHomeBrief(client: NativeHomeBriefClient(
                grant: NativeSessionGrant(session: session, accessToken: token), transport: transport), managedNodes: [fixtureNode])
            let journal = root.appendingPathComponent(name + ".jsonl")
            let recorded = (try? Data(contentsOf: journal)) ?? Data()
            XCTAssertTrue(recorded.isEmpty, "The reader made a request before the opt-in.")
        }

        preferences.set(true, forKey: "fusion.homeBrief.enabled")
        for model in models.values { await model.refresh() }
        let ready = try XCTUnwrap(models["ready"])
        let waiting = try XCTUnwrap(models["waiting"])
        let oldServer = try XCTUnwrap(models["old-server"])
        XCTAssertNotNil(ready.result(for: .goodNews))
        XCTAssertNotNil(ready.result(for: .weather))
        XCTAssertNil(waiting.result(for: .weather))
        XCTAssertEqual(oldServer.scenario, .unavailable)
        XCTAssertTrue(ready.query.isEmpty)
        let empty = try XCTUnwrap(models["empty"])
        XCTAssertTrue(empty.isFirstStart)
        let noServer = NativeHomeBrief(client: nil, initialScenario: .noServer)
        let offline = NativeHomeBrief(client: nil, initialScenario: .offlineEmpty)

        _ = NSApplication.shared
        for (name, model) in [("ready", ready), ("no-brief-yet", waiting), ("first-home", empty), ("old-server", oldServer),
                              ("no-server", noServer), ("offline", offline)] {
            for dark in [false, true] {
                try await capture(model, dark: dark, at: output.appendingPathComponent(
                    name + (dark ? "-dark.png" : "-light.png")))
            }
        }
        await ready.refresh()
        ready.openCustomize()
        ready.startLocation()
        XCTAssertEqual(ready.confirmation, .enable(.weather))
        XCTAssertTrue(ready.weatherZIP.isEmpty)
        for _ in 0..<300 where ready.weatherZIPListState == .loading {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(ready.weatherZIPListState, .ready)
        for dark in [false, true] {
            try await capture(ready, dark: dark, at: output.appendingPathComponent(
                "weather-setup" + (dark ? "-dark.png" : "-light.png")))
        }
        for transport in clients.values { transport.session.finishTasksAndInvalidate() }
    }

    private func capture(_ model: NativeHomeBrief, dark: Bool, at url: URL) async throws {
        let width: CGFloat = 920, height: CGFloat = 770
        let content = NativeHomeBriefView(model: model, onBack: {})
            .environment(\.colorScheme, dark ? .dark : .light)
            .frame(width: width, height: height)
        let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: content)
        window.contentView = host
        defer { window.close() }
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(110))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }
}

private final class PictureTransport: NSObject, NativeHTTPTransport, URLSessionTaskDelegate, @unchecked Sendable {
    private let port: Int
    private let certificate: SecCertificate
    private(set) lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 5
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    init(port: Int, certificate: Data) throws {
        self.port = port
        self.certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, certificate as CFData))
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        guard request.url?.host == "127.0.0.1", request.url?.port == port else {
            throw HomeBriefClientError.invalidConfiguration
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, let url = http.url, data.count <= maximumResponseBytes else {
            throw HomeBriefClientError.invalidResponse
        }
        return .init(statusCode: http.statusCode, url: url, mimeType: http.mimeType, data: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.host == "127.0.0.1", space.port == port,
              space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust,
              SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

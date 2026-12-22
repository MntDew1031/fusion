import CryptoKit
import Foundation
import XCTest
@testable import FusionMac

final class NativeUpdateFeedTests: XCTestCase {
    private let feedURL = URL(string: "https://updates.example.invalid/feed.json")!
    private let dmgURL = URL(string: "https://updates.example.invalid/Fusion.dmg")!

    func testManifestRequiresAllFieldsAndStrictTypes() throws {
        let valid = fixture()
        XCTAssertEqual(try NativeUpdateFeed.parse(json(valid)).build, 42)
        for key in valid.keys {
            var missing = valid
            missing.removeValue(forKey: key)
            XCTAssertThrowsError(try NativeUpdateFeed.parse(json(missing)), "Missing \(key)")
        }
        let wrongTypes: [(String, Any)] = [
            ("version", 42), ("build", "42"), ("build", 42.5), ("build", true),
            ("dmg_url", 42), ("dmg_sha256", 42), ("dmg_size", "5"),
            ("minimum_macos", 14), ("release_notes", 42)
        ]
        for (key, value) in wrongTypes {
            var malformed = valid
            malformed[key] = value
            XCTAssertThrowsError(try NativeUpdateFeed.parse(json(malformed)), "Wrong type for \(key)")
        }
        for (key, value) in [
            ("version", "<script>"), ("version", "1.0\n2"), ("minimum_macos", "14.x"),
            ("dmg_sha256", "not-a-hash"), ("release_notes", "bad\u{0000}notes")
        ] {
            var malformed = valid
            malformed[key] = value
            XCTAssertThrowsError(try NativeUpdateFeed.parse(json(malformed)), "Malformed \(key)")
        }
        for key in ["build", "dmg_size"] {
            for value in [0, -1] {
                var malformed = valid
                malformed[key] = value
                XCTAssertThrowsError(try NativeUpdateFeed.parse(json(malformed)), "Invalid \(key)")
            }
        }
    }

    func testManifestHasBoundedParserAndSafeURLs() throws {
        XCTAssertThrowsError(try NativeUpdateFeed.parse(Data(repeating: 0x20, count: 65_537)))
        for raw in ["http://updates.example.invalid/Fusion.dmg", "https://user@updates.example.invalid/Fusion.dmg",
                    "https://updates.example.invalid/Fusion.dmg#part", "file:///tmp/Fusion.dmg"] {
            var malformed = fixture()
            malformed["dmg_url"] = raw
            XCTAssertThrowsError(try NativeUpdateFeed.parse(json(malformed)), raw)
        }
#if DEBUG && !FUSION_RELEASE_BUILD
        var local = fixture()
        local["dmg_url"] = "http://127.0.0.1:12345/Fusion.dmg"
        XCTAssertNoThrow(try NativeUpdateFeed.parse(json(local)))
#endif
    }

    func testEligibilityUsesStrictlyNewerBuildAndMinimumOS() throws {
        let manifest = try NativeUpdateFeed.parse(json(fixture()))
        XCTAssertTrue(manifest.isEligible(currentBuild: 41, macOSVersion: .init(majorVersion: 14, minorVersion: 0, patchVersion: 0)))
        XCTAssertFalse(manifest.isEligible(currentBuild: 42, macOSVersion: .init(majorVersion: 14, minorVersion: 0, patchVersion: 0)))
        XCTAssertFalse(manifest.isEligible(currentBuild: 43, macOSVersion: .init(majorVersion: 14, minorVersion: 0, patchVersion: 0)))
        XCTAssertFalse(manifest.isEligible(currentBuild: 41, macOSVersion: .init(majorVersion: 13, minorVersion: 9, patchVersion: 9)))
        XCTAssertTrue(manifest.isEligible(currentBuild: 41, macOSVersion: .init(majorVersion: 15, minorVersion: 0, patchVersion: 0)))
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    func testGiteaDiscoveryUsesOnlyTheExpectedTaggedReleaseAssets() async throws {
        let feed = testFeed()
        let url = feedURL.deletingLastPathComponent().appendingPathComponent("api/v1/repos/owner/fusion/releases/latest")
        let manifest = try await feed.giteaManifest(at: url)
        XCTAssertEqual(manifest.version, "1.2.3")
        XCTAssertEqual(manifest.build, 42)
        XCTAssertEqual(manifest.dmgURL.path, "/owner/fusion/releases/download/fusion-1.2.3-42/Fusion-1.2.3.dmg")

        let unavailable = url.deletingLastPathComponent().appendingPathComponent("missing")
        do {
            _ = try await feed.giteaManifest(at: unavailable)
            XCTFail("Missing Gitea release must stay unavailable")
        } catch {
            XCTAssertEqual(error as? NativeUpdateFeedError, .releaseUnavailable)
        }
    }

    func testGitHubLatestManifestFollowsSameRepositoryAndCDN() async throws {
        let url = try XCTUnwrap(URL(string:
            "https://github.com/fixture/fusion/releases/latest/download/fusion-macos-update.json"))
        let manifest = try await testFeed().manifest(at: url)
        XCTAssertEqual(manifest.build, 42)
        XCTAssertEqual(manifest.dmgURL.absoluteString,
            "https://github.com/fixture/fusion/releases/download/fusion-1.2.3-42/Fusion-1.2.3.dmg")
    }

    func testPublicLoopbackDownloadsOnlyTheBoundReleaseWithoutCookiesOrCredentials() async throws {
        // Release verification can use the real private candidate and hand its
        // downloaded bytes to the disposable install check. CI uses three bytes.
        let fixture = ProcessInfo.processInfo.environment
        let realDMG = fixture["FUSION_TEST_GITHUB_DMG_PATH"]
        let keepAt = fixture["FUSION_TEST_GITHUB_STAGING_FILE"]
        XCTAssertEqual(realDMG == nil, keepAt == nil)
        let payloadBytes = try realDMG.map { try Data(contentsOf: URL(fileURLWithPath: $0)) } ?? Data("dmg".utf8)
        let digest = SHA256.hash(data: payloadBytes).map { String(format: "%02x", $0) }.joined()
        let routes = try GitHubFixture(version: realDMG == nil ? "1.2.3" : "1.0.0",
            build: realDMG == nil ? 42 : 466, size: payloadBytes.count, sha256: digest)
        let latest = try await AdmissionLoopbackServer(body: "", redirect: routes.tagged,
            responseHeaders: ["Set-Cookie": "update_fixture=synthetic; Path=/"])
        let tagged = try await AdmissionLoopbackServer(body: "", redirect: routes.metadata)
        let metadata = try await AdmissionLoopbackServer(body: routes.manifestBody)
        let dmg = try await AdmissionLoopbackServer(body: "", redirect: routes.payload)
        let payload = try await AdmissionLoopbackServer(bodyBytes: payloadBytes)
        let privateProbe = try await AdmissionLoopbackServer()
        let feed = try loopbackFeed([
            routes.latest: latest, routes.tagged: tagged, routes.metadata: metadata,
            routes.dmg: dmg, routes.payload: payload, feedURL: privateProbe
        ])

        let manifest = try await feed.manifest(at: routes.latest)
        let publicRelease = try XCTUnwrap(NativeUpdateFeed.GitHubRelease(feedURL: routes.latest))
        let destination = keepAt.map { URL(fileURLWithPath: $0) } ??
            FileManager.default.temporaryDirectory.appendingPathComponent("fusion-dmg-\(UUID()).dmg")
        defer {
            if keepAt == nil { try? FileManager.default.trashItem(at: destination, resultingItemURL: nil) }
        }
        try await feed.download(manifest, to: destination, github: publicRelease)
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: destination)), SHA256.hash(data: payloadBytes))
        for server in [latest, tagged, metadata, dmg, payload] {
            XCTAssertEqual(server.requestCount, 1)
            XCTAssertFalse(server.sawAuthorization)
            XCTAssertFalse(server.text.lowercased().contains("\r\ncookie:"))
        }
        XCTAssertEqual(privateProbe.requestCount, 0)
    }

    func testPublicLoopbackRefusesForeignRepoForeignHostInsecureAndThirdHop() async throws {
        let routes = try GitHubFixture()
        let forbidden = try await AdmissionLoopbackServer()
        for raw in [
            "http://github.com/OWNER/fusion/releases/download/fusion-1.2.3-42/fusion-macos-update.json",
            "https://github.com/OTHER/fusion/releases/download/fusion-1.2.3-42/fusion-macos-update.json",
            "https://github.com/OWNER/other/releases/download/fusion-1.2.3-42/fusion-macos-update.json",
            "https://foreign.example.invalid/OWNER/fusion/releases/download/fusion-1.2.3-42/fusion-macos-update.json",
            "https://github.com/OWNER/fusion/releases/download/fusion-1.2.3-42/fusion-macos-update.json?extra=1",
        ] {
            let target = try XCTUnwrap(URL(string: raw))
            let origin = try await AdmissionLoopbackServer(body: "", redirect: target)
            let feed = try loopbackFeed([routes.latest: origin, target: forbidden])
            await XCTAssertThrowsErrorAsync { _ = try await feed.manifest(at: routes.latest) }
            XCTAssertEqual(origin.requestCount, 1)
            XCTAssertEqual(forbidden.requestCount, 0, raw)
        }

        let next = try XCTUnwrap(URL(string: "https://objects.githubusercontent.com/github-production-release-asset-2e65be/42/fourth"))
        let origin = try await AdmissionLoopbackServer(body: "", redirect: routes.tagged)
        let tagged = try await AdmissionLoopbackServer(body: "", redirect: routes.metadata)
        let cdn = try await AdmissionLoopbackServer(body: "", redirect: next)
        let feed = try loopbackFeed([routes.latest: origin, routes.tagged: tagged, routes.metadata: cdn, next: forbidden])
        await XCTAssertThrowsErrorAsync { _ = try await feed.manifest(at: routes.latest) }
        XCTAssertEqual([origin.requestCount, tagged.requestCount, cdn.requestCount], [1, 1, 1])
        XCTAssertEqual(forbidden.requestCount, 0)
    }

    func testPublicLoopbackRejectsMetadataForAnyOtherTagOrDMG() async throws {
        let routes = try GitHubFixture()
        for body in [
            routes.manifestBody.replacingOccurrences(of: #""build":42"#, with: #""build":43"#),
            routes.manifestBody.replacingOccurrences(of: "/OWNER/fusion/", with: "/OTHER/fusion/"),
        ] {
            let origin = try await AdmissionLoopbackServer(body: "", redirect: routes.tagged)
            let tagged = try await AdmissionLoopbackServer(body: "", redirect: routes.metadata)
            let cdn = try await AdmissionLoopbackServer(body: body)
            let subject = try loopbackFeed([routes.latest: origin, routes.tagged: tagged, routes.metadata: cdn])
            await XCTAssertThrowsErrorAsync { _ = try await subject.manifest(at: routes.latest) }
            XCTAssertEqual(cdn.requestCount, 1)
        }
    }

    func testBetaPointerDownloadsExactVersionedPrereleaseWithExistingRedirectPolicy() async throws {
        let bytes = Data("dmg".utf8)
        let routes = try GitHubFixture(sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        let prerelease = routes.manifestBody.replacingOccurrences(of: "/download/fusion-", with: "/download/fusion-beta-")
        let betaAsset = try XCTUnwrap(URL(string: routes.dmg.absoluteString
            .replacingOccurrences(of: "/download/fusion-", with: "/download/fusion-beta-")))
        let pointer = try await AdmissionLoopbackServer(body: "", redirect: routes.metadata)
        let metadata = try await AdmissionLoopbackServer(body: prerelease)
        let release = try await AdmissionLoopbackServer(body: "", redirect: routes.payload)
        let asset = try await AdmissionLoopbackServer(bodyBytes: bytes)
        let feed = try loopbackFeed([routes.beta: pointer, routes.metadata: metadata, betaAsset: release, routes.payload: asset])
        let manifest = try await feed.manifest(at: routes.beta)
        let github = try XCTUnwrap(NativeUpdateFeed.GitHubRelease(feedURL: routes.beta))
        XCTAssertEqual(github.artifactTrack(for: manifest), .beta)
        let staged = try disposablePath("beta-dmg")
        try await feed.download(manifest, to: staged, github: github)
        XCTAssertEqual(try Data(contentsOf: staged), bytes)
        for server in [pointer, metadata, release, asset] {
            XCTAssertEqual(server.requestCount, 1)
            XCTAssertFalse(server.sawAuthorization)
            XCTAssertFalse(server.text.lowercased().contains("\r\ncookie:"))
        }
    }

    func testBetaPointerCanAdvanceFromPrereleaseToANewerStableAsset() async throws {
        let earlierBeta = try GitHubFixture(build: 42)
        let newerStable = try GitHubFixture(build: 43)
        let betaManifest = earlierBeta.manifestBody.replacingOccurrences(of: "/download/fusion-", with: "/download/fusion-beta-")
        let earlier = try await AdmissionLoopbackServer(body: betaManifest)
        let stable = try await AdmissionLoopbackServer(body: newerStable.manifestBody)
        let github = try XCTUnwrap(NativeUpdateFeed.GitHubRelease(feedURL: earlierBeta.beta))
        let first = try await loopbackFeed([earlierBeta.beta: earlier]).manifest(at: earlierBeta.beta)
        let next = try await loopbackFeed([earlierBeta.beta: stable]).manifest(at: earlierBeta.beta)
        XCTAssertEqual(github.artifactTrack(for: first), .beta)
        XCTAssertEqual(github.artifactTrack(for: next), .stable)
        XCTAssertTrue(next.isEligible(currentBuild: first.build,
                                      macOSVersion: .init(majorVersion: 14, minorVersion: 0, patchVersion: 0)))
        XCTAssertEqual(next.dmgURL, newerStable.dmg)
    }

    func testStableRejectsBetaTagAndBetaPayloadInStableManifest() async throws {
        let routes = try GitHubFixture()
        let betaTag = try XCTUnwrap(URL(string: routes.tagged.absoluteString
            .replacingOccurrences(of: "/download/fusion-", with: "/download/fusion-beta-")))
        let betaAsset = routes.manifestBody.replacingOccurrences(of: "/download/fusion-", with: "/download/fusion-beta-")
        let forbidden = try await AdmissionLoopbackServer(body: betaAsset)
        let wrongRedirect = try await AdmissionLoopbackServer(body: "", redirect: betaTag)
        let wrongRoute = try loopbackFeed([routes.latest: wrongRedirect, betaTag: forbidden])
        await XCTAssertThrowsErrorAsync { _ = try await wrongRoute.manifest(at: routes.latest) }
        XCTAssertEqual(forbidden.requestCount, 0)

        let taggedRedirect = try await AdmissionLoopbackServer(body: "", redirect: routes.tagged)
        let wrongManifest = try loopbackFeed([routes.latest: taggedRedirect, routes.tagged: forbidden])
        await XCTAssertThrowsErrorAsync { _ = try await wrongManifest.manifest(at: routes.latest) }
        XCTAssertEqual(forbidden.requestCount, 1)
    }

    func testBetaRefusesWrongOwnerTagFilenameAndRedirectHost() async throws {
        let routes = try GitHubFixture()
        let betaManifest = routes.manifestBody.replacingOccurrences(of: "/download/fusion-", with: "/download/fusion-beta-")
        for body in [
            betaManifest.replacingOccurrences(of: "/OWNER/fusion/", with: "/OTHER/fusion/"),
            betaManifest.replacingOccurrences(of: "fusion-beta-1.2.3-42", with: "fusion-beta-1.2.3-43"),
            betaManifest.replacingOccurrences(of: "Fusion-1.2.3.dmg", with: "Other.dmg"),
        ] {
            let pointer = try await AdmissionLoopbackServer(body: body)
            let feed = try loopbackFeed([routes.beta: pointer])
            await XCTAssertThrowsErrorAsync { _ = try await feed.manifest(at: routes.beta) }
            XCTAssertEqual(pointer.requestCount, 1)
        }
        let wrongHost = try XCTUnwrap(URL(string: "https://foreign.example.invalid/github-production-release-asset/42/meta"))
        let outside = try await AdmissionLoopbackServer(body: betaManifest)
        let redirected = try await AdmissionLoopbackServer(body: "", redirect: wrongHost)
        let feed = try loopbackFeed([routes.beta: redirected, wrongHost: outside])
        await XCTAssertThrowsErrorAsync { _ = try await feed.manifest(at: routes.beta) }
        XCTAssertEqual(outside.requestCount, 0)
    }

    func testPrivateGiteaDiscoveryNeverFollowsRedirect() async throws {
        let routes = try GitHubFixture()
        let releaseURL = try XCTUnwrap(URL(string: "https://private-gitea.example.invalid/api/v1/repos/owner/fusion/releases/latest"))
        let origin = try await AdmissionLoopbackServer(body: "", redirect: routes.latest)
        let target = try await AdmissionLoopbackServer()
        let subject = try loopbackFeed([releaseURL: origin, routes.latest: target])
        await XCTAssertThrowsErrorAsync { _ = try await subject.giteaManifest(at: releaseURL) }
        XCTAssertEqual(origin.requestCount, 1)
        XCTAssertEqual(target.requestCount, 0)
    }

    private struct GitHubFixture {
        let latest: URL
        let beta: URL
        let tagged: URL
        let metadata: URL
        let dmg: URL
        let payload: URL

        let version: String
        let build: Int
        let size: Int
        let sha256: String

        var manifestBody: String {
            #"{"version":"\#(version)","build":\#(build),"dmg_url":"\#(dmg.absoluteString)","dmg_sha256":"\#(sha256)","dmg_size":\#(size),"minimum_macos":"14.0","release_notes":"Ready"}"#
        }

        init(version: String = "1.2.3", build: Int = 42, size: Int = 3,
             sha256: String = String(repeating: "a", count: 64)) throws {
            self.version = version
            self.build = build
            self.size = size
            self.sha256 = sha256
            let base = "https://github.com/OWNER/fusion/releases"
            let release = base + "/download/fusion-\(version)-\(build)"
            latest = try XCTUnwrap(URL(string: base + "/latest/download/fusion-macos-update.json"))
            beta = try XCTUnwrap(URL(string: base + "/download/macos-beta-latest/fusion-macos-update.json"))
            tagged = try XCTUnwrap(URL(string: release + "/fusion-macos-update.json"))
            dmg = try XCTUnwrap(URL(string: release + "/Fusion-\(version).dmg"))
            metadata = try XCTUnwrap(URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/42/meta?fixture=synthetic"))
            payload = try XCTUnwrap(URL(string: "https://objects.githubusercontent.com/github-production-release-asset-2e65be/42/payload"))
        }
    }

    private func loopbackFeed(_ servers: [URL: AdmissionLoopbackServer]) throws -> NativeUpdateFeed {
        let endpoints = try servers.mapValues { server in
            try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/asset"))
        }
        return NativeUpdateFeed(configuration: .ephemeral, loopbackEndpoint: { endpoints[$0] })
    }

    func testTransportRejectsCrossHostRedirectWithoutFollowing() async throws {
        let target = try await AdmissionLoopbackServer()
        let location = try XCTUnwrap(URL(string: "http://localhost:\(target.port)/feed.json"))
        let origin = try await AdmissionLoopbackServer(body: "", redirect: location)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(origin.port)/redirect"))
        do {
            _ = try await NativeUpdateFeed().manifest(at: url)
            XCTFail("Redirect was accepted")
        } catch {
            XCTAssertEqual(error as? NativeUpdateFeedError, .invalidResponse)
        }
        XCTAssertEqual(origin.requestCount, 1)
        XCTAssertEqual(target.requestCount, 0)
    }

    func testTransportRejectsOversizedAndNonSuccessResponses() async throws {
        let feed = testFeed()
        for path in ["oversized", "missing"] {
            do {
                _ = try await feed.manifest(at: feedURL.appendingPathComponent(path))
                XCTFail("Accepted \(path)")
            } catch {
                XCTAssertTrue(error is NativeUpdateFeedError)
            }
        }
    }

    func testDownloadCreatesExclusiveBoundedFile() async throws {
        let feed = testFeed()
        var small = fixture()
        small["dmg_size"] = 3
        let manifest = try NativeUpdateFeed.parse(json(small))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("Fusion.dmg")
        try await feed.download(manifest, to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), Data("dmg".utf8))
        await XCTAssertThrowsErrorAsync { try await feed.download(manifest, to: destination) }
        let symlink = directory.appendingPathComponent("link.dmg")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: destination)
        await XCTAssertThrowsErrorAsync { try await feed.download(manifest, to: symlink) }
        XCTAssertEqual(try Data(contentsOf: destination), Data("dmg".utf8))

        small["dmg_size"] = 2
        let capped = try NativeUpdateFeed.parse(json(small))
        await XCTAssertThrowsErrorAsync { try await feed.download(capped, to: directory.appendingPathComponent("capped.dmg")) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("capped.dmg").path))
    }

    private func testFeed() -> NativeUpdateFeed {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NativeUpdateFixtureProtocol.self]
        return NativeUpdateFeed(configuration: configuration)
    }
#endif

    private func fixture() -> [String: Any] {
        ["version": "1.2.3", "build": 42, "dmg_url": dmgURL.absoluteString,
         "dmg_sha256": String(repeating: "a", count: 64), "dmg_size": 3,
         "minimum_macos": "14.0", "release_notes": "Changes\n- Safer updates"]
    }

    private func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }
}

#if DEBUG && !FUSION_RELEASE_BUILD
private final class NativeUpdateFixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let gh = "https://github.com/fixture/fusion/releases"
        let asset = "https://release-assets.githubusercontent.com/github-production-release-asset/42/fixture"
        let location = switch url.absoluteString {
        case "\(gh)/latest/download/fusion-macos-update.json":
            "\(gh)/download/fusion-1.2.3-42/fusion-macos-update.json"
        case "\(gh)/download/fusion-1.2.3-42/fusion-macos-update.json": asset
        default: ""
        }
        if !location.isEmpty || url.absoluteString == asset {
            let body = location.isEmpty
                ? Data(#"{"version":"1.2.3","build":42,"dmg_url":"https://github.com/fixture/fusion/releases/download/fusion-1.2.3-42/Fusion-1.2.3.dmg","dmg_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","dmg_size":3,"minimum_macos":"14.0","release_notes":"Ready"}"#.utf8)
                : Data()
            let response = HTTPURLResponse(url: url, statusCode: location.isEmpty ? 200 : 302,
                httpVersion: "HTTP/1.1", headerFields: ["Location": location, "Content-Length": String(body.count)])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let status: Int
        let payload: Data
        switch url.lastPathComponent {
        case "oversized":
            status = 200
            payload = Data(repeating: 0x20, count: 65_537)
        case "missing":
            status = 404
            payload = Data()
        case "latest":
            status = 200
            payload = Data(#"{"tag_name":"fusion-1.2.3-42","assets":[{"name":"fusion-macos-update.json"}]}"#.utf8)
        case "fusion-macos-update.json":
            status = url.path == "/owner/fusion/releases/download/fusion-1.2.3-42/fusion-macos-update.json" ? 200 : 404
            payload = Data(#"{"version":"1.2.3","build":42,"dmg_url":"https://updates.example.invalid/owner/fusion/releases/download/fusion-1.2.3-42/Fusion-1.2.3.dmg","dmg_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","dmg_size":3,"minimum_macos":"14.0","release_notes":"Ready"}"#.utf8)
        case "Fusion.dmg":
            status = 200
            payload = Data("dmg".utf8)
        default:
            status = 500
            payload = Data()
        }
        let headers = ["Content-Length": String(payload.count)]
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func XCTAssertThrowsErrorAsync(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
    do { try await operation(); XCTFail("Expected error", file: file, line: line) }
    catch { }
}
#endif

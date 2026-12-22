import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeUpdateProfileTests: XCTestCase {
    private let preference = "fusion.native.updates.profile"
    private let feedOwner = NativeUpdateFeed.GitHubRelease.publicRelease.owner

    func testExistingInstallUsesStableAndRetainsItsLastCheck() async throws {
        let fixture = try makeFixture()
        let savedDate = Date(timeIntervalSince1970: 42_000)
        fixture.defaults.set(savedDate, forKey: "fusion.native.updates.lastSuccessfulCheck")
        let updates = fixture.controller()
        XCTAssertEqual(updates.profile, .stable)
        XCTAssertEqual(updates.lastCheck, savedDate)
        await updates.checkNow()
        XCTAssertEqual(ProfileFeedProtocol.requests, ["/stable/manifest.json"])
        XCTAssertEqual(updates.status, "Fusion is up to date.")
    }

    func testAllSwitchDirectionsAndOneTimeBetaConfirmationSurviveRestart() async throws {
        let fixture = try makeFixture()
        var updates = fixture.controller()
        await updates.selectProfile(.beta)
        XCTAssertEqual(updates.profile, .stable)
        XCTAssertTrue(ProfileFeedProtocol.requests.isEmpty)
        XCTAssertTrue(updates.needsBetaConfirmation)

        await updates.selectProfile(.beta, confirmingBeta: true)
        XCTAssertEqual(updates.profile, .beta)
        XCTAssertFalse(updates.needsBetaConfirmation)
        updates = fixture.controller()
        XCTAssertEqual(updates.profile, .beta)
        XCTAssertFalse(updates.needsBetaConfirmation)
        XCTAssertNotNil(updates.lastCheck)

        let remainingDirections: [NativeUpdateProfile] = [.developer, .stable, .developer, .beta, .stable]
        for profile in remainingDirections {
            await updates.selectProfile(profile)
            XCTAssertEqual(updates.profile, profile)
        }
        XCTAssertEqual(fixture.controller().profile, .stable)
        XCTAssertEqual(ProfileFeedProtocol.requests, [
            "/beta/manifest.json", "/developer/manifest.json", "/stable/manifest.json",
            "/developer/manifest.json", "/beta/manifest.json", "/stable/manifest.json"
        ])
    }

    func testBadPreferenceUsesStableAndMissingBetaNeverFallsThrough() async throws {
        let fixture = try makeFixture()
        for invalid: Any in ["unknown", 7, ["profile": "beta"]] {
            fixture.defaults.set(invalid, forKey: preference)
            XCTAssertEqual(fixture.controller().profile, .stable)
        }
        let stableOnly = fixture.controller(feeds: [.stable])
        XCTAssertFalse(stableOnly.isProfileAvailable(.beta))
        XCTAssertEqual(stableOnly.offeredProfiles, [.stable, .beta])
        await stableOnly.selectProfile(.beta, confirmingBeta: true)
        XCTAssertEqual(stableOnly.profile, .stable)
        XCTAssertTrue(stableOnly.needsBetaConfirmation)
        fixture.defaults.set("beta", forKey: preference)
        let missing = fixture.controller(feeds: [.stable])
        XCTAssertEqual(missing.profile, .beta)
        await missing.checkNow()
        XCTAssertEqual(missing.status, "Beta updates are unavailable in this build.")
        XCTAssertTrue(ProfileFeedProtocol.requests.isEmpty)
    }

    func testBundleSeparatelyValidatesEveryStampedFeed() throws {
        for invalidBeta in [
            "https://private.example.invalid/manifest.json",
            betaFeed.replacingOccurrences(of: feedOwner, with: "OTHER"),
            betaFeed.replacingOccurrences(of: "macos-beta-latest", with: "made-up"),
            stableFeed
        ] {
            let fixture = try makeFixture()
            let bundle = try makeBundle(in: fixture.app, beta: invalidBeta)
            XCTAssertEqual(NativeUpdateController.productionFeedURL(in: bundle)?.absoluteString, stableFeed)
            XCTAssertNil(NativeUpdateController.productionFeedURL(for: .beta, in: bundle))
            XCTAssertNil(NativeUpdateController.productionFeedURL(for: .developer, in: bundle))
        }
    }

    func testStampedOwnerBindsBothChannels() throws {
        let fixture = try makeFixture()
        let forkedStable = stableFeed.replacingOccurrences(of: feedOwner, with: "FixtureOwner")
        let forkedBeta = betaFeed.replacingOccurrences(of: feedOwner, with: "FixtureOwner")
        let bundle = try makeBundle(in: fixture.app, beta: forkedBeta,
                                    configuredOwner: "FixtureOwner", stable: forkedStable)
        XCTAssertEqual(NativeUpdateController.productionFeedURL(in: bundle)?.absoluteString, forkedStable)
        XCTAssertEqual(NativeUpdateController.productionFeedURL(for: .beta, in: bundle)?.absoluteString, forkedBeta)
    }

    func testPublicPackageOffersDeveloperOnlyWithAValidLocalFile() async throws {
        let fixture = try makeFixture()
        let bundle = try makeBundle(in: fixture.app, beta: betaFeed)
        let profile = fixture.root.appendingPathComponent("profile", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let path = profile.appendingPathComponent(NativeDeveloperUpdateProfile.fileName)
        fixture.defaults.set("developer", forKey: preference)

        func configuredFeeds() -> [NativeUpdateProfile: URL] {
            NativeUpdateController.productionFeedURLs(in: bundle, profileDirectory: profile)
        }

        let probe = try await AdmissionLoopbackServer()
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:\(probe.port)/unexpected"))
        let isolated = NativeUpdateFeed(configuration: .ephemeral, loopbackEndpoint: { _ in endpoint })
        let absent = fixture.controller(urls: configuredFeeds(), transport: isolated)
        XCTAssertEqual(absent.profile, .developer)
        XCTAssertEqual(absent.profileTitle, "Unavailable")
        XCTAssertEqual(absent.offeredProfiles, [.stable, .beta])
        await absent.checkNow()
        XCTAssertEqual(absent.status, "The saved update profile is unavailable.")
        XCTAssertEqual(probe.requestCount, 0)

        let developerFeed = "https://dev.example.invalid/manifest.json"
        func write(_ text: String) throws {
            try Data(text.utf8).write(to: path)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        }
        try write(#"{"feedURL":"\#(developerFeed)"}"#)
        let presentFeeds = configuredFeeds()
        XCTAssertEqual(presentFeeds[.stable]?.absoluteString, stableFeed)
        XCTAssertEqual(presentFeeds[.beta]?.absoluteString, betaFeed)
        XCTAssertEqual(presentFeeds[.developer]?.absoluteString, developerFeed)
        let present = fixture.controller(urls: presentFeeds)
        XCTAssertEqual(present.profile, .developer)
        XCTAssertEqual(present.offeredProfiles, [.stable, .beta, .developer])

        try write(#"{"feedURL":"\#(developerFeed)","stable":"https://dev.example.invalid/stable.json"}"#)
        let damagedFeeds = configuredFeeds()
        XCTAssertEqual(damagedFeeds[.stable]?.absoluteString, stableFeed)
        XCTAssertEqual(damagedFeeds[.beta]?.absoluteString, betaFeed)
        let damaged = fixture.controller(urls: damagedFeeds, transport: isolated)
        XCTAssertEqual(damaged.offeredProfiles, [.stable, .beta])
        XCTAssertEqual(damaged.profileTitle, "Unavailable")
        await damaged.checkNow()
        XCTAssertEqual(probe.requestCount, 0)
    }

    func testSyntheticGiteaToGitHubCutoverKeepsProfileAndMakesNoPrivateRequest() async throws {
        let fixture = try makeFixture()
        let profile = fixture.root.appendingPathComponent("prior-profile", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let syntheticState = [
            "chat.json": #"["first","second"]"#,
            "draft.txt": "unsent ordinary  draft\nsecond line",
            "settings.json": #"{"provider":"inert-fixture"}"#,
            "account.json": #"{"fixture":"signed-in-account-reference"}"#,
            "paired-device.json": #"{"fixture":"original-iphone-link"}"#
        ]
        for (name, content) in syntheticState {
            try Data(content.utf8).write(to: profile.appendingPathComponent(name))
        }
        let oldOrigin = try await AdmissionLoopbackServer()
        let oldURL = URL(string: "https://legacy-private.example.invalid/api/v1/repos/Owner/fusion/releases/latest")!
        let priorInfo = fixture.app.appendingPathComponent("Info.plist")
        try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": "com.obsidian-raven.fusion.mac.app",
            "FusionUpdateFeedURL": oldURL.absoluteString
        ], format: .xml, options: 0).write(to: priorInfo)
        fixture.defaults.set(false, forKey: "fusion.native.updates.automatic")

        // Simulate the externally supplied GitHub app occupying the same bundle
        // path. The profile and preferences are independent of the bundle.
        let replacement = try makeBundle(in: fixture.app, beta: betaFeed, identity: "com.obsidian-raven.fusion.mac.app")
        XCTAssertEqual(replacement.bundleIdentifier, "com.obsidian-raven.fusion.mac.app")
        let stable = try XCTUnwrap(URL(string: stableFeed))
        let tag = "https://github.com/MntDew1031/fusion/releases/download/fusion-1.0.0-500"
        let taggedManifest = try XCTUnwrap(URL(string: tag + "/fusion-macos-update.json"))
        let pointer = try await AdmissionLoopbackServer(body: "", redirect: taggedManifest)
        let manifest = try await AdmissionLoopbackServer(body:
            """
            {"version":"1.0.0","build":500,"dmg_url":"\(tag)/Fusion-1.0.0.dmg",
             "dmg_sha256":"\(String(repeating: "a", count: 64))","dmg_size":3,
             "minimum_macos":"14.0","release_notes":"Synthetic migration"}
            """)
        let endpoints = [stable: pointer.port, taggedManifest: manifest.port, oldURL: oldOrigin.port]
        let transport = NativeUpdateFeed(configuration: .ephemeral, loopbackEndpoint: { url in
            endpoints[url].flatMap { URL(string: "http://127.0.0.1:\($0)/asset") }
        })
        let updates = fixture.controller(urls: NativeUpdateController.productionFeedURLs(in: replacement,
            profileDirectory: profile), transport: transport)
        XCTAssertEqual(updates.profile, .stable)
        XCTAssertFalse(updates.checksAutomatically)
        await updates.checkNow()
        XCTAssertEqual(updates.status, "Fusion is up to date.")
        XCTAssertEqual(pointer.requestCount, 1)
        XCTAssertEqual(manifest.requestCount, 1)
        XCTAssertEqual(oldOrigin.requestCount, 0)
        for (name, content) in syntheticState {
            XCTAssertEqual(try Data(contentsOf: profile.appendingPathComponent(name)), Data(content.utf8))
        }
    }

    private let stableFeed = "https://github.com/MntDew1031/fusion/releases/latest/download/fusion-macos-update.json"
    private let betaFeed = "https://github.com/MntDew1031/fusion/releases/download/macos-beta-latest/fusion-macos-update.json"

    private func makeBundle(in app: URL, beta: String, identity: String = "invalid.fusion.profile.\(UUID().uuidString)",
                            configuredOwner: String? = nil, stable: String? = nil) throws -> Bundle {
        let info: [String: Any] = [
            "CFBundleIdentifier": identity,
            "FusionUpdateGitHubOwner": configuredOwner ?? feedOwner,
            "FusionUpdateFeedURL": stable ?? stableFeed,
            "FusionBetaUpdateFeedURL": beta,
            "FusionDeveloperUpdateFeedURL": "https://ignored.example.invalid/manifest.json"
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Info.plist"), options: .atomic)
        return try XCTUnwrap(Bundle(url: app))
    }

    func testSwitchCancelsCheckingAndBetaCanComplete() async throws {
        let fixture = try makeFixture()
        ProfileFeedProtocol.set("/stable/manifest.json", .held)
        let updates = fixture.controller()
        let oldCheck = Task { await updates.checkNow() }
        defer { oldCheck.cancel() }
        try await waitFor { ProfileFeedProtocol.requests == ["/stable/manifest.json"] }

        await updates.selectProfile(.beta, confirmingBeta: true)
        await oldCheck.value
        XCTAssertEqual(ProfileFeedProtocol.requests, ["/stable/manifest.json", "/beta/manifest.json"])
        XCTAssertTrue(ProfileFeedProtocol.cancelled.contains("/stable/manifest.json"))
        XCTAssertEqual(updates.profile, .beta)
        XCTAssertEqual(updates.status, "Fusion is up to date.")
        XCTAssertFalse(updates.isChecking)
        XCTAssertNil(fixture.defaults.object(forKey: "fusion.native.updates.retryAfter"))
    }

    func testSwitchCancelsDownloadAndDiscardsOldOffer() async throws {
        let fixture = try makeFixture()
        fixture.stageFeed(.stable, build: 501, payload: .held)
        let updates = fixture.controller()
        let oldCheck = Task { await updates.checkNow() }
        defer { oldCheck.cancel() }
        try await waitFor { ProfileFeedProtocol.requests.contains("/stable/Fusion-1.0.0.dmg") }
        XCTAssertEqual(updates.checkProgress, .downloading)
        XCTAssertNotNil(updates.availablePresentation)

        await updates.selectProfile(.beta, confirmingBeta: true)
        await oldCheck.value
        XCTAssertTrue(ProfileFeedProtocol.cancelled.contains("/stable/Fusion-1.0.0.dmg"))
        XCTAssertNil(updates.availablePresentation)
        XCTAssertNil(updates.downloadProgress)
        XCTAssertNil(updates.readyVersion)
        XCTAssertFalse(updates.canRestartToUpdate)
        try fixture.assertNoStaging()
    }

    func testSwitchDiscardsAStageAndIsBlockedOnceRestartBegins() async throws {
        let fixture = try makeFixture()
        fixture.stageFeed(.stable, build: 501)
        var restartRequests = 0
        let updates = fixture.controller { restartRequests += 1 }
        await updates.checkNow()
        XCTAssertEqual(updates.readyPresentation?.build, 501)
        XCTAssertNotNil(try fixture.stagedFiles().first)

        await updates.selectProfile(.beta, confirmingBeta: true)
        XCTAssertNil(updates.readyPresentation)
        XCTAssertFalse(updates.canRestartToUpdate)
        try fixture.assertNoStaging()
        updates.restartToUpdate()
        XCTAssertEqual(restartRequests, 0)

        fixture.stageFeed(.beta, build: 502)
        await updates.checkNow()
        XCTAssertEqual(updates.readyPresentation?.build, 502)
        updates.restartToUpdate()
        XCTAssertEqual(restartRequests, 1)
        XCTAssertFalse(updates.canSwitchProfiles)
        let requests = ProfileFeedProtocol.requests
        await updates.selectProfile(.stable)
        XCTAssertEqual(updates.profile, .beta)
        XCTAssertEqual(updates.readyPresentation?.build, 502)
        XCTAssertEqual(ProfileFeedProtocol.requests, requests)
    }

    func testLateVerificationCannotPublishOrOverwriteNewerCheck() async throws {
        let fixture = try makeFixture(verifier: """
            test "$1" = --verify || exit 1
            if test "$4" = 501; then
              touch "${2%/*}/old-verifier-started"
              count=0
              while test ! -e "${2%/*}/release-old-verifier"; do
                count=$((count + 1))
                test "$count" -le 150 || exit 1
                sleep 0.05
              done
            fi
            exit 0
            """)
        fixture.stageFeed(.stable, build: 501)
        fixture.stageFeed(.beta, build: 502)
        let updates = fixture.controller()
        let release = fixture.root.appendingPathComponent("release-old-verifier")
        let oldCheck = Task { await updates.checkNow() }
        defer { try? Data().write(to: release); oldCheck.cancel() }
        try await waitFor {
            FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("old-verifier-started").path)
        }

        await updates.selectProfile(.beta, confirmingBeta: true)
        XCTAssertEqual(updates.readyPresentation?.build, 502)
        let betaCheck = try XCTUnwrap(updates.lastCheck)
        try Data().write(to: release)
        await oldCheck.value
        XCTAssertEqual(updates.readyPresentation?.build, 502)
        XCTAssertEqual(updates.lastCheck, betaCheck)
        XCTAssertNil(updates.status)
        XCTAssertTrue(updates.canRestartToUpdate)
        XCTAssertEqual(try fixture.stagedFiles().count, 1)
    }

    func testNewerThanStableNeverOffersDowngrade() async throws {
        let fixture = try makeFixture()
        fixture.stageFeed(.stable, build: 499)
        fixture.defaults.set("beta", forKey: preference)
        let updates = fixture.controller()
        await updates.selectProfile(.stable)
        XCTAssertEqual(updates.profile, .stable)
        XCTAssertEqual(updates.status, "You’re on a newer version than Stable. You’ll get the next Stable release after this one.")
        XCTAssertNil(updates.availablePresentation)
        XCTAssertFalse(updates.canRestartToUpdate)
        XCTAssertEqual(ProfileFeedProtocol.requests, ["/stable/manifest.json"])
    }

    private func makeFixture(verifier: String = "test \"$1\" = --verify") throws -> ProfileFixture {
        ProfileFeedProtocol.reset()
        let name = "FusionUpdateProfiles-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let root = try disposablePath("update-profiles")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let app = root.appendingPathComponent("Fusion.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        let script = root.appendingPathComponent("synthetic-verify.sh")
        try verifier.write(to: script, atomically: true, encoding: .utf8)
        let fixture = ProfileFixture(root: root, app: app, script: script, defaults: defaults)
        for profile in NativeUpdateProfile.allCases { fixture.stageFeed(profile, build: 500) }
        return fixture
    }

    private func waitFor(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() {
            guard ContinuousClock.now < deadline else { return XCTFail("Synthetic update did not reach its checkpoint") }
            try await Task.sleep(for: .milliseconds(15))
        }
    }
}

private struct ProfileFixture {
    let root: URL
    let app: URL
    let script: URL
    let defaults: UserDefaults

    private static let host = "https://fusion-update-profile.invalid"

    @MainActor
    func controller(feeds: [NativeUpdateProfile] = NativeUpdateProfile.allCases,
                    urls: [NativeUpdateProfile: URL]? = nil, transport: NativeUpdateFeed? = nil,
                    terminate: @escaping @MainActor () -> Void = { XCTFail("Unexpected restart") }) -> NativeUpdateController {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProfileFeedProtocol.self]
        return NativeUpdateController(feed: transport ?? NativeUpdateFeed(configuration: config), feedURL: nil,
            installedAppURL: app, stagingParent: root, updaterScript: script, defaults: defaults, currentBuild: 500,
            enforcesDirectFeedBinding: true, profileFeeds: urls ?? Dictionary(uniqueKeysWithValues: feeds.map {
                ($0, URL(string: "\(Self.host)/\($0.rawValue)/manifest.json")!)
            }), terminate: terminate)
    }

    func stageFeed(_ profile: NativeUpdateProfile, build: Int,
                   payload: ProfileFeedProtocol.Reply = .complete(Data("dmg".utf8))) {
        let folder = "/\(profile.rawValue)"
        let file = "\(folder)/Fusion-1.0.0.dmg"
        let manifest = """
            {"version":"1.0.0","build":\(build),"dmg_url":"\(Self.host)\(file)",
             "dmg_sha256":"\(String(repeating: "a", count: 64))","dmg_size":3,
             "minimum_macos":"14.0","release_notes":"Synthetic \(profile.title) notes"}
            """
        ProfileFeedProtocol.set("\(folder)/manifest.json", .complete(Data(manifest.utf8)))
        ProfileFeedProtocol.set(file, payload)
    }

    func stagedFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("fusion-update-") }
    }

    func assertNoStaging() throws { XCTAssertTrue(try stagedFiles().isEmpty) }
}

private final class ProfileFeedProtocol: URLProtocol {
    enum Reply { case complete(Data), held }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var routes: [String: Reply] = [:]
    nonisolated(unsafe) private static var observed: [String] = []
    nonisolated(unsafe) private static var stopped: [String] = []

    static var requests: [String] { lock.withLock { observed } }
    static var cancelled: [String] { lock.withLock { stopped } }

    static func reset() {
        lock.withLock { routes = [:]; observed = []; stopped = [] }
    }

    static func set(_ path: String, _ reply: Reply) {
        lock.withLock { routes[path] = reply }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "fusion-update-profile.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let reply = Self.lock.withLock {
            Self.observed.append(url.path)
            return Self.routes[url.path]
        }
        switch reply {
        case .held:
            break
        case .complete(let data):
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": String(data.count)])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case nil:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
        }
    }

    override func stopLoading() {
        guard let path = request.url?.path else { return }
        Self.lock.withLock { Self.stopped.append(path) }
    }
}

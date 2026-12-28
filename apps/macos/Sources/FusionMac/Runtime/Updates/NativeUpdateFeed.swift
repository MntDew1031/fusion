import Foundation
import Darwin
import Network

enum NativeUpdateFeedError: Error, Equatable {
    case releaseUnavailable
    case invalidManifest
    case invalidURL
    case invalidResponse
    case httpStatus(Int)
    case responseTooLarge
    case destinationUnavailable
    case downloadInterrupted
}

struct NativeUpdateManifest: Decodable, Sendable {
    let version: String
    let build: Int
    let dmgURL: URL
    let dmgSHA256: String
    let dmgSize: Int64
    let minimumMacOS: String
    let releaseNotes: String

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(String.self, forKey: .version)
        build = try values.decode(Int.self, forKey: .build)
        dmgURL = try values.decode(URL.self, forKey: .dmgURL)
        dmgSHA256 = try values.decode(String.self, forKey: .dmgSHA256)
        dmgSize = try values.decode(Int64.self, forKey: .dmgSize)
        minimumMacOS = try values.decode(String.self, forKey: .minimumMacOS)
        releaseNotes = try values.decode(String.self, forKey: .releaseNotes)
        guard build > 0, dmgSize > 0,
              version.range(of: #"\A[0-9]+(?:\.[0-9]+){1,3}(?:[-+][A-Za-z0-9.-]+)?\z"#, options: .regularExpression) != nil,
              Self.macOSComponents(minimumMacOS) != nil,
              dmgSHA256.range(of: #"\A[0-9a-fA-F]{64}\z"#, options: .regularExpression) != nil,
              releaseNotes.unicodeScalars.allSatisfy({ $0.value >= 32 || $0 == "\n" || $0 == "\t" }),
              NativeUpdateFeed.isAllowedURL(dmgURL) else { throw NativeUpdateFeedError.invalidManifest }
    }

    private enum CodingKeys: String, CodingKey {
        case version, build
        case dmgURL = "dmg_url"
        case dmgSHA256 = "dmg_sha256"
        case dmgSize = "dmg_size"
        case minimumMacOS = "minimum_macos"
        case releaseNotes = "release_notes"
    }

    func isEligible(currentBuild: Int, macOSVersion: OperatingSystemVersion) -> Bool {
        guard build > currentBuild, let minimum = Self.macOSComponents(minimumMacOS) else { return false }
        let installed = [macOSVersion.majorVersion, macOSVersion.minorVersion, macOSVersion.patchVersion]
        return !installed.lexicographicallyPrecedes(minimum)
    }

    private static func macOSComponents(_ value: String) -> [Int]? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count) else { return nil }
        let numbers = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(part)
        }
        guard numbers.count == parts.count else { return nil }
        return numbers + Array(repeating: 0, count: 3 - numbers.count)
    }
}

private final class NativeUpdateSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        respond(to: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        respond(to: challenge, completionHandler: completionHandler)
    }

    private func respond(to challenge: URLAuthenticationChallenge,
                         completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

final class NativeUpdateFeed: @unchecked Sendable {
    static let maximumManifestBytes = 65_536
    static let maximumDMGBytes: Int64 = 1_073_741_824
    private let manifestSession: URLSession
    private let downloadSession: URLSession
    private let cacheLock = NSLock()
    private var validatedRelease: ValidatedRelease?
#if DEBUG && !FUSION_RELEASE_BUILD
    private let loopbackEndpoint: (@Sendable (URL) -> URL?)?
#endif

    struct GitHubRelease: Sendable {
        enum Track: String, Sendable { case stable, beta }

        private static let manifestName = "fusion-macos-update.json"
        private static let betaPointerTag = "macos-beta-latest"
        static let publicRelease = GitHubRelease(feedURL: URL(string:
            "https://github.com/MntDew1031/fusion/releases/latest/download/fusion-macos-update.json")!)!
        let feedURL: URL
        let track: Track
        let owner: String
        private var repository: String { "/\(owner)/fusion" }

        init?(feedURL: URL) {
            guard let parts = URLComponents(url: feedURL, resolvingAgainstBaseURL: false),
                  parts.scheme == "https", parts.percentEncodedHost == "github.com",
                  parts.port == nil, parts.user == nil, parts.password == nil,
                  parts.query == nil, parts.fragment == nil else { return nil }
            let path = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
            guard path.count == 7, path[0].isEmpty, path[2] == "fusion", path[3] == "releases",
                  path[6] == Self.manifestName,
                  path[1].range(of: #"\A[A-Za-z0-9][A-Za-z0-9-]{0,38}\z"#,
                                options: .regularExpression) != nil,
                  !path[1].hasSuffix("-"), !path[1].contains("--") else { return nil }
            if path[4] == "latest" && path[5] == "download" {
                track = .stable
            } else if path[4] == "download" && path[5] == Self.betaPointerTag {
                track = .beta
            } else {
                return nil
            }
            self.feedURL = feedURL
            owner = String(path[1])
        }

        func manifestURL(for manifest: NativeUpdateManifest) -> URL {
            assetURL(Self.manifestName, tag: tag(version: manifest.version, build: manifest.build, track: .stable))
        }

        func dmgURL(version: String, build: Int, track: Track = .stable) -> URL {
            assetURL("Fusion-\(version).dmg", tag: tag(version: version, build: build, track: track))
        }

        func artifactTrack(for manifest: NativeUpdateManifest) -> Track? {
            guard manifest.version.range(of: #"\A[0-9]+\.[0-9]+\.[0-9]+\z"#, options: .regularExpression) != nil,
                  (1...999_999_999).contains(manifest.build) else { return nil }
            let location = manifest.dmgURL.absoluteString
            if location == dmgURL(version: manifest.version, build: manifest.build).absoluteString { return .stable }
            if track == .beta,
               location == dmgURL(version: manifest.version, build: manifest.build, track: .beta).absoluteString {
                return .beta
            }
            return nil
        }

        private func tag(version: String, build: Int, track: Track) -> String {
            track == .beta ? "fusion-beta-\(version)-\(build)" : "fusion-\(version)-\(build)"
        }

        private func assetURL(_ name: String, tag: String) -> URL {
            URL(string: "https://github.com\(repository)/releases/download/\(tag)/\(name)")!
        }

        func allowsRedirect(from current: URL, to next: URL) -> Bool {
            if track == .stable && current == feedURL {
                let segments = next.path.split(separator: "/")
                guard segments.count == 6,
                      segments[4].range(of: #"\Afusion-[0-9]+\.[0-9]+\.[0-9]+-[1-9][0-9]{0,8}\z"#,
                                        options: .regularExpression) != nil else { return false }
                return next.absoluteString == assetURL(Self.manifestName, tag: String(segments[4])).absoluteString
            }
            // Only the fixed Beta pointer or a validated versioned asset can
            // reach this hop. Never allow a CDN to redirect the request again.
            guard current.host == "github.com",
                  let parts = URLComponents(url: next, resolvingAgainstBaseURL: false),
                  parts.scheme == "https", parts.port == nil, parts.user == nil, parts.password == nil,
                  parts.fragment == nil, let host = parts.percentEncodedHost,
                  ["release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(host) else {
                return false
            }
            let path = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
            return path.count == 4 && path[0].isEmpty &&
                ["github-production-release-asset", "github-production-release-asset-2e65be"].contains(path[1]) &&
                path[2].range(of: #"\A[0-9]+\z"#, options: .regularExpression) != nil &&
                path[3].range(of: #"\A[A-Za-z0-9-]+\z"#, options: .regularExpression) != nil
        }
    }

    private struct ValidatedRelease {
        let url: URL
        let manifest: NativeUpdateManifest
        let etag: String?
        let lastModified: String?

        var conditionalHeaders: [String: String] {
            if let etag { return ["If-None-Match": etag] }
            if let lastModified { return ["If-Modified-Since": lastModified] }
            return [:]
        }
    }

    init() {
#if DEBUG && !FUSION_RELEASE_BUILD
        loopbackEndpoint = nil
#endif
        manifestSession = Self.makeSession(from: .ephemeral, timeout: 10)
        downloadSession = Self.makeSession(from: .ephemeral, timeout: 900)
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    init(configuration: URLSessionConfiguration, loopbackEndpoint: (@Sendable (URL) -> URL?)? = nil) {
        self.loopbackEndpoint = loopbackEndpoint
        manifestSession = Self.makeSession(from: configuration, timeout: 10)
        downloadSession = Self.makeSession(from: configuration, timeout: 900)
    }
#endif

    deinit {
        manifestSession.invalidateAndCancel()
        downloadSession.invalidateAndCancel()
    }

    static func parse(_ data: Data) throws -> NativeUpdateManifest {
        guard data.count <= maximumManifestBytes else { throw NativeUpdateFeedError.responseTooLarge }
        do { return try JSONDecoder().decode(NativeUpdateManifest.self, from: data) }
        catch { throw NativeUpdateFeedError.invalidManifest }
    }

    func manifest(at url: URL) async throws -> NativeUpdateManifest {
        let github = GitHubRelease(feedURL: url)
        let reply = try await metadata(at: url, maximum: Self.maximumManifestBytes, github: github)
        let manifest = try Self.parse(reply.data)
        if let github {
            guard github.artifactTrack(for: manifest) != nil,
                  github.track == .beta || reply.taggedManifestURL == github.manifestURL(for: manifest) else {
                throw NativeUpdateFeedError.invalidManifest
            }
        }
        return manifest
    }

    /// Gitea's stable discovery URL identifies the tagged release; the manifest
    /// and DMG are direct assets on that release. Transport still rejects redirects.
    func giteaManifest(at releaseURL: URL) async throws -> NativeUpdateManifest {
        let prior = cacheLock.withLock { validatedRelease?.url == releaseURL ? validatedRelease : nil }
        let headers = prior?.conditionalHeaders ?? [:]
        let result: (data: Data, response: HTTPURLResponse)
        do {
            let reply = try await metadata(at: releaseURL, maximum: 262_144,
                                           headers: headers, acceptsNotModified: !headers.isEmpty)
            result = (reply.data, reply.response)
        } catch {
            try Task.checkCancellation()
            throw NativeUpdateFeedError.releaseUnavailable
        }
        try Task.checkCancellation()
        if result.response.statusCode == 304, let prior { return prior.manifest }
        // A changed representation must pass all release/asset checks before it
        // can seed another conditional success. Nothing is persisted across launch.
        cacheLock.withLock { validatedRelease = nil }
        let release = try JSONDecoder().decode(GiteaRelease.self, from: result.data)
        guard let manifestURL = release.manifestURL(relativeTo: releaseURL) else {
            throw NativeUpdateFeedError.releaseUnavailable
        }
        let manifest = try await manifest(at: manifestURL)
        guard release.tag == "fusion-\(manifest.version)-\(manifest.build)",
              manifest.dmgURL == release.assetURL("Fusion-\(manifest.version).dmg", relativeTo: releaseURL) else {
            throw NativeUpdateFeedError.invalidManifest
        }
        try Task.checkCancellation()
        let validated = ValidatedRelease(url: releaseURL, manifest: manifest,
            etag: Self.validator(result.response.value(forHTTPHeaderField: "ETag")),
            lastModified: Self.validator(result.response.value(forHTTPHeaderField: "Last-Modified")))
        cacheLock.withLock { validatedRelease = validated }
        return manifest
    }

    private static func validator(_ value: String?) -> String? {
        guard let value, !value.isEmpty,
              value.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) else { return nil }
        return value
    }

    private struct GiteaRelease: Decodable {
        struct Asset: Decodable { let name: String }
        let tag: String
        let assets: [Asset]

        private enum CodingKeys: String, CodingKey {
            case tag = "tag_name"
            case assets
        }

        func manifestURL(relativeTo releaseURL: URL) -> URL? {
            let name = "fusion-macos-update.json"
            guard tag.range(of: #"\Afusion-[0-9]+\.[0-9]+\.[0-9]+-[1-9][0-9]{0,8}\z"#,
                            options: .regularExpression) != nil,
                  assets.contains(where: { $0.name == name }) else { return nil }
            return assetURL(name, relativeTo: releaseURL)
        }

        func assetURL(_ name: String, relativeTo releaseURL: URL) -> URL? {
            let prefix = "/api/v1/repos"
            guard releaseURL.path.hasPrefix(prefix + "/"),
                  releaseURL.path.hasSuffix("/releases/latest"),
                  var parts = URLComponents(url: releaseURL, resolvingAgainstBaseURL: false) else { return nil }
            let repository = releaseURL.path.dropFirst(prefix.count).dropLast("/releases/latest".count)
            parts.path = "\(repository)/releases/download/\(tag)/\(name)"
            parts.query = nil
            return parts.url
        }
    }

    private func metadata(at url: URL, maximum: Int, headers: [String: String] = [:],
                          acceptsNotModified: Bool = false, github: GitHubRelease? = nil) async throws ->
        (data: Data, response: HTTPURLResponse, taggedManifestURL: URL?) {
        guard Self.isAllowedURL(url) else { throw NativeUpdateFeedError.invalidURL }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 10)
        request.allHTTPHeaderFields = headers
        let (bytes, http, taggedManifestURL) = try await response(to: request, using: manifestSession, github: github)
        defer { bytes.task.cancel() }
        if http.statusCode == 304, acceptsNotModified {
            try Task.checkCancellation()
            return (Data(), http, nil)
        }
        try Self.validateResponse(http, maximum: Int64(maximum))
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < maximum else { throw NativeUpdateFeedError.responseTooLarge }
            data.append(byte)
        }
        return (data, http, taggedManifestURL)
    }

    func download(_ manifest: NativeUpdateManifest, to destination: URL, github: GitHubRelease? = nil,
                  progress: (@Sendable (Int64) async -> Void)? = nil) async throws {
        guard Self.isAllowedURL(manifest.dmgURL) else { throw NativeUpdateFeedError.invalidURL }
        if let github, github.artifactTrack(for: manifest) == nil {
            throw NativeUpdateFeedError.invalidManifest
        }
        guard destination.isFileURL, !destination.path.isEmpty else { throw NativeUpdateFeedError.destinationUnavailable }
        let limit = min(manifest.dmgSize, Self.maximumDMGBytes)
        guard limit > 0 else { throw NativeUpdateFeedError.invalidManifest }
        let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw NativeUpdateFeedError.destinationUnavailable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        // Leave failed partial downloads in the owned work directory for the controller to Trash.
        defer { try? file.close() }
        func write(_ data: Data) throws {
            do { try file.write(contentsOf: data) }
            catch { throw NativeUpdateFeedError.destinationUnavailable }
        }
        var request = URLRequest(url: manifest.dmgURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 900)
        request.httpMethod = "GET"
        let (bytes, http, _) = try await response(to: request, using: downloadSession, github: github)
        defer { bytes.task.cancel() }
        try Self.validateResponse(http, maximum: limit)
        var count: Int64 = 0
        let progressInterval = max(1, limit / 100)
        var nextProgress = progressInterval
        var chunk = Data()
        for try await byte in bytes {
            guard count < limit else { throw NativeUpdateFeedError.responseTooLarge }
            count += 1
            chunk.append(byte)
            if chunk.count == 65_536 {
                try Task.checkCancellation()
                try write(chunk)
                chunk.removeAll(keepingCapacity: true)
                if count >= nextProgress {
                    await progress?(count)
                    nextProgress = count + progressInterval
                }
            }
        }
        try Task.checkCancellation()
        guard count >= http.expectedContentLength else { throw NativeUpdateFeedError.downloadInterrupted }
        if !chunk.isEmpty { try write(chunk) }
        do { try file.close() }
        catch { throw NativeUpdateFeedError.destinationUnavailable }
        await progress?(count)
    }

    private func response(to initialRequest: URLRequest, using session: URLSession, github: GitHubRelease?) async throws ->
        (URLSession.AsyncBytes, HTTPURLResponse, taggedManifestURL: URL?) {
        var request = initialRequest
        var taggedManifestURL: URL?
        for hop in 0...2 {
            try Task.checkCancellation()
            guard let logicalURL = request.url else { throw NativeUpdateFeedError.invalidURL }
            var outbound = request
#if DEBUG && !FUSION_RELEASE_BUILD
            if let loopbackEndpoint {
                guard let destination = loopbackEndpoint(logicalURL),
                      destination.scheme == "http", destination.host == "127.0.0.1",
                      Self.isAllowedURL(destination) else { throw NativeUpdateFeedError.invalidURL }
                outbound.url = destination
            }
#endif
            let (bytes, reply) = try await session.bytes(for: outbound)
            guard let http = reply as? HTTPURLResponse, http.url == outbound.url else {
                bytes.task.cancel()
                throw NativeUpdateFeedError.invalidResponse
            }
            guard http.statusCode == 302, let github else { return (bytes, http, taggedManifestURL) }
            bytes.task.cancel()
            guard hop < 2, let location = http.value(forHTTPHeaderField: "Location"),
                  location.utf8.count <= 16_384,
                  let target = URL(string: location), target.absoluteString == location,
                  github.allowsRedirect(from: logicalURL, to: target) else {
                throw NativeUpdateFeedError.invalidResponse
            }
            if github.track == .stable && logicalURL == github.feedURL { taggedManifestURL = target }
            // The redirect delegate never forwards the original request. Each
            // approved location gets a new GET without app headers or cookies.
            request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: initialRequest.timeoutInterval)
        }
        throw NativeUpdateFeedError.invalidResponse
    }

    static func isAllowedURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil else { return false }
        if scheme == "https" { return true }
#if DEBUG && !FUSION_RELEASE_BUILD
        return scheme == "http" && ["127.0.0.1", "::1", "[::1]", "localhost"].contains(host.lowercased())
#else
        return false
#endif
    }

    private static func makeSession(from input: URLSessionConfiguration, timeout: TimeInterval) -> URLSession {
        let configuration = CookieFreeNativeHTTPTransport.makeConfiguration(from: input, requestTimeout: timeout, resourceTimeout: timeout)
        configuration.httpAdditionalHeaders = [:]
        configuration.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0,
                                                   "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
        configuration.proxyConfigurations = []
        return URLSession(configuration: configuration, delegate: NativeUpdateSessionDelegate(), delegateQueue: nil)
    }

    private static func validateResponse(_ response: HTTPURLResponse, maximum: Int64) throws {
        if (400...599).contains(response.statusCode) { throw NativeUpdateFeedError.httpStatus(response.statusCode) }
        guard (200...299).contains(response.statusCode) else { throw NativeUpdateFeedError.invalidResponse }
        guard response.expectedContentLength <= maximum else { throw NativeUpdateFeedError.responseTooLarge }
    }
}

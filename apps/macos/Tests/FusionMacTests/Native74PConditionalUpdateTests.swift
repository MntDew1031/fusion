import Foundation
import XCTest
@testable import FusionMac

final class Native74PConditionalUpdateTests: XCTestCase {
    private let url = URL(string: "https://fusion-update-74p.invalid/api/v1/repos/owner/fusion/releases/latest")!
    private let etag = "\"release-42\""
    private let modified = "Fri, 04 Dec 2026 10:00:00 GMT"

    func testETag304ReusesOnlyPreviouslyValidatedManifest() async throws {
        let feed = makeFeed()
        Update74PProtocol.enqueue(.release(headers: ["ETag": etag, "Last-Modified": modified]), .manifest(), .notModified)
        let initial = try await feed.giteaManifest(at: url)
        let cached = try await feed.giteaManifest(at: url)
        XCTAssertEqual(cached.build, initial.build)
        XCTAssertEqual(cached.dmgSHA256, initial.dmgSHA256)
        let requests = Update74PProtocol.requests
        XCTAssertEqual(requests.count, 3, "304 must not refetch the validated release asset")
        XCTAssertNil(requests.first?.value(forHTTPHeaderField: "If-None-Match"))
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "If-None-Match"), etag)
        XCTAssertNil(requests.last?.value(forHTTPHeaderField: "If-Modified-Since"), "ETag takes precedence")
    }

    func testLastModifiedUsedWhenETagUnavailable() async throws {
        let feed = makeFeed()
        Update74PProtocol.enqueue(.release(headers: ["Last-Modified": modified]), .manifest(), .notModified)
        _ = try await feed.giteaManifest(at: url)
        let cached = try await feed.giteaManifest(at: url)
        XCTAssertEqual(cached.build, 42)
        XCTAssertEqual(Update74PProtocol.requests.last?.value(forHTTPHeaderField: "If-Modified-Since"), modified)
        XCTAssertNil(Update74PProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match"))
    }

    func testUnsolicited304AndFreshFeedCannotReuseAnotherFeedsCache() async throws {
        let feed = makeFeed()
        Update74PProtocol.enqueue(.notModified, .release(headers: ["ETag": etag]), .manifest(), .notModified)
        await assertRejected { try await feed.giteaManifest(at: self.url) }
        _ = try await feed.giteaManifest(at: url)
        let fresh = makeFeed(reset: false)
        await assertRejected { try await fresh.giteaManifest(at: self.url) }
        XCTAssertNil(Update74PProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match"))
    }

    func testRejectedManifestCannotSeedConditionalSuccess() async throws {
        let feed = makeFeed()
        Update74PProtocol.enqueue(.release(headers: ["ETag": etag]), .manifest(build: 43), .notModified)
        await assertRejected { try await feed.giteaManifest(at: self.url) }
        await assertRejected { try await feed.giteaManifest(at: self.url) }
        XCTAssertNil(Update74PProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match"))
    }

    func test304RequiresValidatorAndExactDiscoveryURL() async throws {
        let feed = makeFeed()
        Update74PProtocol.enqueue(.release(), .manifest(), .notModified)
        _ = try await feed.giteaManifest(at: url)
        await assertRejected { try await feed.giteaManifest(at: self.url) }
        Update74PProtocol.enqueue(.release(headers: ["ETag": etag]), .manifest(), .notModified)
        _ = try await feed.giteaManifest(at: url)
        let other = URL(string: "https://fusion-update-74p.invalid/api/v1/repos/other/fusion/releases/latest")!
        await assertRejected { try await feed.giteaManifest(at: other) }
        XCTAssertNil(Update74PProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match"))
    }

    func testChanged200ValidatesNewReleaseAndReplacesValidator() async throws {
        let feed = makeFeed()
        Update74PProtocol.enqueue(.release(headers: ["ETag": etag]), .manifest(),
                                 .release(build: 43, headers: ["ETag": "\"release-43\""]), .manifest(build: 43), .notModified)
        _ = try await feed.giteaManifest(at: url)
        let changed = try await feed.giteaManifest(at: url)
        XCTAssertEqual(changed.build, 43)
        let cached = try await feed.giteaManifest(at: url)
        XCTAssertEqual(cached.build, 43)
        XCTAssertEqual(Update74PProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match"), "\"release-43\"")
    }

    func testChangedReleaseWithMismatchedManifestDropsOldValidator() async throws {
        let feed = makeFeed()
        Update74PProtocol.enqueue(.release(headers: ["ETag": etag]), .manifest(),
                                 .release(build: 43, headers: ["ETag": "\"release-43\""]), .manifest(), .notModified)
        _ = try await feed.giteaManifest(at: url)
        await assertRejected { try await feed.giteaManifest(at: self.url) }
        await assertRejected { try await feed.giteaManifest(at: self.url) }
        XCTAssertNil(Update74PProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match"))
    }

    private func makeFeed(reset: Bool = true) -> NativeUpdateFeed {
        if reset { Update74PProtocol.reset() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Update74PProtocol.self]
        return NativeUpdateFeed(configuration: configuration)
    }

    private func assertRejected(_ operation: () async throws -> NativeUpdateManifest,
                                file: StaticString = #filePath, line: UInt = #line) async {
        do { _ = try await operation(); XCTFail("Untrusted response was accepted", file: file, line: line) }
        catch { XCTAssertTrue(error is NativeUpdateFeedError, "\(error)", file: file, line: line) }
    }
}

private final class Update74PProtocol: URLProtocol, @unchecked Sendable {
    struct Reply {
        let status: Int
        let headers: [String: String]
        let body: Data
        static let notModified = Reply(status: 304, headers: [:], body: Data())
        static func release(build: Int = 42, headers: [String: String] = [:]) -> Reply {
            Reply(status: 200, headers: headers,
                  body: Data("{\"tag_name\":\"fusion-1.2.3-\(build)\",\"assets\":[{\"name\":\"fusion-macos-update.json\"}]}".utf8))
        }
        static func manifest(build: Int = 42) -> Reply {
            Reply(status: 200, headers: [:], body: Data("""
                {"version":"1.2.3","build":\(build),"dmg_url":"https://fusion-update-74p.invalid/owner/fusion/releases/download/fusion-1.2.3-\(build)/Fusion-1.2.3.dmg","dmg_sha256":"\(String(repeating: "a", count: 64))","dmg_size":3,"minimum_macos":"14.0","release_notes":"Ready"}
                """.utf8))
        }
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [URLRequest] = []
    nonisolated(unsafe) private static var replies: [Reply] = []
    static var requests: [URLRequest] { lock.withLock { recorded } }
    static func reset() { lock.withLock { recorded = []; replies = [] } }
    static func enqueue(_ values: Reply...) { lock.withLock { replies.append(contentsOf: values) } }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "fusion-update-74p.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = Self.lock.withLock {
            Self.recorded.append(request)
            return Self.replies.isEmpty ? Reply(status: 500, headers: [:], body: Data()) : Self.replies.removeFirst()
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status,
                                       httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !reply.body.isEmpty { client?.urlProtocol(self, didLoad: reply.body) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

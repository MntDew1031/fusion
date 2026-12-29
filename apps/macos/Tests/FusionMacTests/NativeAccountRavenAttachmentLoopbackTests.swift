import AppKit
import FusionCore
import XCTest
@testable import FusionMac

/// Runs the real client and controller against the real web handler and a throwaway database.
/// Start TestsSupport/account-raven-attachments-loopback.mts from the pinned web checkout first.
@MainActor final class NativeAccountRavenAttachmentLoopbackTests: XCTestCase {
    private var server: URL!
    private var folder: URL!

    override func setUp() async throws {
        guard let value = ProcessInfo.processInfo.environment["FUSION_RAVEN_FILES_LOOPBACK"], let url = URL(string: value),
              url.scheme == "http", url.host == "127.0.0.1" else {
            throw XCTSkip("Set FUSION_RAVEN_FILES_LOOPBACK to the running fixture, such as http://127.0.0.1:3417.")
        }
        server = url
        RavenLoopbackProtocol.server = url
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("raven-loopback-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await control("reset")
    }
    override func tearDown() async throws { if let folder { try? FileManager.default.removeItem(at: folder) } }

    func testPicturesAndTextGoWithAMessageAndOpenAgainFromCloud() async throws {
        let controller = try await signedIn()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        let photo = folder.appendingPathComponent("Lake.heic"), notes = folder.appendingPathComponent("Notes é.md")
        try writePhoto(to: photo)
        try Data("# Synthetic notes\n".utf8).write(to: notes)
        controller.addFiles(NativeRavenFileReader.files([photo, notes]))
        try await wait("uploads") { controller.canSendDraft }
        // Cloud stores its own smaller copy of a picture as WebP.
        XCTAssertEqual(controller.tray.ready.map(\.type), ["image/webp", "text/plain"])
        controller.sendDraft()
        try await wait("reply") { controller.messages.last?.text == "A synthetic reply from Raven." && !controller.isRunActive }
        let seen = try await observed()
        XCTAssertEqual(seen.files, [2])
        XCTAssertEqual(seen.types, [["image/webp", "text/plain"]])

        // Another Mac on the same account sees the files, and opens the exact bytes.
        let other = try await signedIn()
        defer { other.bind(scope: nil, grantID: nil, client: nil) }
        try await wait("history") { other.messages.count == 2 }
        XCTAssertEqual(other.messages[0].text, "")
        let files = other.attachments(for: other.messages[0].id)
        XCTAssertEqual(files.map(\.name), ["Lake.jpg", "Notes é.md"])
        other.loadPreview(files[0])
        try await wait("preview") { other.previews[files[0].id] != nil }
        other.openFile(files[1])
        try await wait("text") { other.openedFile != nil }
        guard case .text("# Synthetic notes\n")? = other.openedFile?.content else { return XCTFail("Expected the same text") }
        other.closeOpenedFile()
        other.openFile(files[0])
        try await wait("picture") { other.openedFile != nil }
        guard case .picture(let image)? = other.openedFile?.content else { return XCTFail("Expected a picture") }
        XCTAssertLessThan(image.width, image.height)
    }

    func testEarlierFilesReachAThirdPartyModelOnlyWhenChosenAndOmittedOnesAreNamed() async throws {
        let controller = try await signedIn()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        try await sendText("private.txt", "First.", controller)
        controller.selectModel("fixture-remote")
        try await wait("remote") { controller.canSend && controller.earlierFiles.count == 1 }
        XCTAssertTrue(controller.showsCloudNotice)
        XCTAssertEqual(controller.earlierFiles[0].source, .local)
        controller.draft = "Without it."
        controller.choosePrivacy(\.priorLocal, include: true)
        controller.sendDraft()
        try await wait("reply") { controller.messages.count == 4 && !controller.isRunActive }
        try await wait("named") { controller.omittedNotice(for: controller.messages[3].id) != nil }
        XCTAssertEqual(controller.omittedNotice(for: controller.messages[3].id), "Earlier files not included in this reply: private.txt")
        try await wait("ready") { controller.canSend && controller.earlierFiles.count == 1 }
        controller.draft = "With it."
        controller.choosePrivacy(\.priorLocal, include: true)
        controller.chooseEarlierFile(controller.earlierFiles[0], include: true)
        XCTAssertEqual(controller.privacyChoices.earlierFiles.count, 1)
        controller.sendDraft()
        try await wait("second reply") { controller.messages.count == 6 && !controller.isRunActive }
        let seen = try await observed()
        XCTAssertEqual(seen.files, [1, 0, 0])
        XCTAssertEqual(seen.earlier, [0, 0, 1])
        XCTAssertNil(controller.omittedNotice(for: controller.messages[5].id))
    }

    func testOlderNodesHideFilesAndTextOnlyModelsSayWhy() async throws {
        try await control("catalog", ["capable": false])
        let old = try await signedIn()
        defer { old.bind(scope: nil, grantID: nil, client: nil) }
        XCTAssertFalse(old.offersAttachments)
        old.draft = "Plain."
        old.sendDraft()
        try await wait("older Node still replies") { old.messages.count == 2 && !old.isRunActive }

        try await control("catalog", ["vision": false])
        let controller = try await signedIn()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        XCTAssertTrue(controller.offersAttachments)
        let photo = folder.appendingPathComponent("Lake.jpg")
        try writePhoto(to: photo)
        controller.addFiles(NativeRavenFileReader.files([photo]))
        try await wait("refused") { controller.tray.items.first?.problem?.message == NativeRavenAttachmentProblem.vision }
    }

    func testRetryRemoveAndSignOut() async throws {
        let controller = try await signedIn()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        try await control("uploads", ["mode": "fail"])
        controller.addFiles([try text("a.txt")])
        try await wait("failure") { controller.tray.items.first?.problem?.canRetry == true }
        try await control("uploads", ["mode": "pass"])
        controller.tray.retry(controller.tray.items[0].id)
        try await wait("retry") { controller.tray.isReady }
        controller.tray.remove(controller.tray.items[0].id)
        XCTAssertTrue(controller.tray.isEmpty)
        try await control("uploads", ["mode": "hold"])
        controller.addFiles([try text("b.txt")])
        try await wait("uploading") { controller.tray.items.first?.state == .uploading(0) }
        try await Task.sleep(for: .milliseconds(400))
        controller.bind(scope: nil, grantID: nil, client: nil)
        try await wait("Cloud sees it stop") { try await self.observed().cancelled == 1 }
        XCTAssertTrue(controller.tray.isEmpty)
    }

    /// The tunnel the other tests use hides progress, so this one sends straight to the socket.
    func testProgressCoversTheWholeFileAndCancellingClosesTheConnection() async throws {
        try await control("uploads", ["mode": "hold"])
        final class Seen: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Double] = []
            func add(_ value: Double) { lock.withLock { values.append(value) } }
            var all: [Double] { lock.withLock { values } }
        }
        let seen = Seen()
        var request = URLRequest(url: server.appendingPathComponent("api/native/v1/account-raven/attachments"))
        request.httpMethod = "POST"
        let ready = request
        let transfer = Task {
            try await NativeRavenFileTransfer.run(ready, body: Data(repeating: 0x61, count: 10_485_760), configuration: .ephemeral,
                                                  limit: 65_536, progress: { seen.add($0) }) {}
        }
        try await wait("all bytes") { seen.all.last == 1 }
        XCTAssertGreaterThan(seen.all.count, 3)
        XCTAssertEqual(seen.all, seen.all.sorted())
        transfer.cancel()
        try await wait("closed") { try await self.observed().cancelled == 1 }
        do { _ = try await transfer.value; XCTFail("Expected an end") } catch { XCTAssertTrue(error is CancellationError) }
    }

    /// Cloud gives one file 20 seconds. This waits for the real stop.
    func testCloudsTwentySecondStopIsExplained() async throws {
        let controller = try await signedIn()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        try await control("uploads", ["mode": "slow"])
        let started = Date()
        controller.addFiles([try text("slow.txt", String(repeating: "a", count: 60))])
        try await wait("stop", seconds: 40) { controller.tray.items.first?.problem != nil }
        XCTAssertGreaterThan(Date().timeIntervalSince(started), 18)
        XCTAssertEqual(controller.tray.items[0].problem, .upload(NativeAccountRavenError.server(status: 400, code: "upload_size_mismatch")))
        try await control("uploads", ["mode": "pass"])
        controller.tray.retry(controller.tray.items[0].id)
        try await wait("retry") { controller.tray.isReady }
    }

    func testClearingOnAnotherMacAndHostileReplies() async throws {
        let first = try await signedIn(), second = try await signedIn()
        defer { for item in [first, second] { item.bind(scope: nil, grantID: nil, client: nil) } }
        let hostile = "[x](mailto:%FF@b.test) ![Lake](https://img.test/a.png) <img src=\"https://img.test/b.png\">"
        try await control("reply", ["text": hostile])
        try await sendText("a.txt", "Go.", first)
        XCTAssertEqual(first.messages[1].text, hostile, "Stored text and Copy keep the original.")
        second.refreshThread()
        try await wait("history") { second.messages.count == 2 }
        second.addFiles([try text("b.txt")])
        try await wait("upload") { second.tray.isReady }
        first.clearConversation(generation: try XCTUnwrap(first.transcriptGeneration))
        try await wait("cleared") { first.messages.isEmpty && !first.isClearingThread }
        second.refreshThread()
        try await wait("changed") { second.tray.items.first?.problem == .conversationChanged }
    }

    // MARK: Helpers

    private func signedIn() async throws -> NativeAccountRavenController {
        struct Session: Decodable { let sessionId: UUID; let accessToken: String; let ownerId: String }
        let session = try JSONDecoder().decode(Session.self, from: try await call("session", nil))
        let issuer = try NativeIssuer(RavenLoopbackProtocol.origin)
        let native = try NativeSession(issuer: issuer, sessionId: session.sessionId,
            account: .init(ownerId: session.ownerId, displayName: "Synthetic Device", email: "fixture@example.test"),
            expiresAt: .distantFuture, capabilities: NativeCapability.allCases)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RavenLoopbackProtocol.self]
        let client = NativeAccountRavenClient(grant: .init(session: native, accessToken: try NativeAccessToken(session.accessToken)),
            transport: CookieFreeNativeHTTPTransport(configuration: configuration), streamConfiguration: configuration, supportsPrivacy: true)
        let controller = NativeAccountRavenController(ravenVisibilityEnabled: true, sleep: { duration in
            try await Task.sleep(for: min(duration, .milliseconds(500)))
        })
        controller.bind(scope: .init(account: .init(issuer: issuer, ownerId: session.ownerId), sessionId: session.sessionId),
                        grantID: UUID(), client: client)
        try await wait("Raven is ready") { controller.canSend }
        return controller
    }

    private func sendText(_ name: String, _ draft: String, _ controller: NativeAccountRavenController) async throws {
        controller.addFiles([try text(name)])
        try await wait("upload") { controller.tray.isReady && !controller.tray.isEmpty && controller.canSend }
        controller.draft = draft
        controller.sendDraft()
        try await wait("reply") { controller.messages.count >= 2 && !controller.isRunActive && controller.canSend }
    }

    private func text(_ name: String, _ body: String = "Synthetic text.") throws -> NativeRavenAttachmentTray.Choice {
        let url = folder.appendingPathComponent(name)
        try Data(body.utf8).write(to: url)
        return NativeRavenFileReader.files([url])[0]
    }

    private func writePhoto(to url: URL) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1_600, height: 1_200, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1_600, height: 700))
        let type = url.pathExtension == "heic" ? "public.heic" : "public.jpeg"
        let output = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil))
        CGImageDestinationAddImage(output, try XCTUnwrap(context.makeImage()), [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(output))
    }

    private func call(_ path: String, _ body: [String: Any]?) async throws -> Data {
        var request = URLRequest(url: server.appendingPathComponent("__fixture/" + path))
        if let body {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, path)
        return data
    }
    private func control(_ path: String, _ body: [String: Any] = [:]) async throws { _ = try await call(path, body) }

    private func observed() async throws -> (files: [Int], earlier: [Int], types: [[String]], cancelled: Int) {
        struct Seen: Decodable {
            struct Run: Decodable { let files: Int; let earlier: Int; let types: [String] }
            let runs: [Run]; let cancelledUploads: Int
        }
        let seen = try JSONDecoder().decode(Seen.self, from: try await call("observed", nil))
        return (seen.runs.map(\.files), seen.runs.map(\.earlier), seen.runs.map(\.types), seen.cancelledUploads)
    }

    private func wait(_ description: String, seconds: Double = 15, line: UInt = #line, until condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !(try await condition()) {
            if Date() >= deadline { XCTFail("Timed out waiting for \(description)", line: line); throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}

/// Carries the client's https requests to the plain loopback fixture. File transfers cross the socket
/// through the app's own transfer code.
private final class RavenLoopbackProtocol: URLProtocol {
    static let origin = "https://raven-files.example.test"
    nonisolated(unsafe) static var server = URL(string: "http://127.0.0.1:1")!
    private var work: Task<Void, Never>?

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "raven-files.example.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let original = request.url, var parts = URLComponents(url: original, resolvingAgainstBaseURL: false) else { return }
        parts.scheme = "http"; parts.host = Self.server.host; parts.port = Self.server.port
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer[..<count])
            }
        }
        var copy = request
        copy.url = parts.url
        copy.httpBodyStream = nil
        let forwarded = copy, bytes = body, isFile = original.path.hasSuffix("/attachments") || original.path.hasSuffix("/attachment-download")
        work = Task { [weak self] in
            do {
                if isFile {
                    var request = forwarded
                    let isUpload = original.path.hasSuffix("/attachments")
                    if !isUpload { request.httpBody = bytes }
                    let (response, data) = try await NativeRavenFileTransfer.run(request, body: isUpload ? bytes : nil,
                        configuration: .ephemeral, limit: 11_000_000) {}
                    self?.answer(original, response)
                    if let self { self.client?.urlProtocol(self, didLoad: data) }
                } else {
                    var request = forwarded
                    request.httpBody = bytes.isEmpty ? nil : bytes
                    let (stream, response) = try await URLSession(configuration: .ephemeral).bytes(for: request)
                    self?.answer(original, response as! HTTPURLResponse)
                    var line = Data()
                    for try await byte in stream {
                        line.append(byte)
                        if byte == 10 { if let self { self.client?.urlProtocol(self, didLoad: line) }; line = Data() }
                    }
                    if !line.isEmpty, let self { self.client?.urlProtocol(self, didLoad: line) }
                }
                if let self { self.client?.urlProtocolDidFinishLoading(self) }
            } catch {
                if let self, !Task.isCancelled { self.client?.urlProtocol(self, didFailWithError: error) }
            }
        }
    }

    private func answer(_ url: URL, _ response: HTTPURLResponse) {
        let headers = Dictionary(uniqueKeysWithValues: response.allHeaderFields.map { ("\($0.key)", "\($0.value)") })
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: response.statusCode, httpVersion: "HTTP/1.1",
                                                              headerFields: headers)!, cacheStoragePolicy: .notAllowed)
    }

    override func stopLoading() { work?.cancel() }
}

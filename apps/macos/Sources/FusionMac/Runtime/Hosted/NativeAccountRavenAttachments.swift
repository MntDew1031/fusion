import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A file Cloud has stored for the shared Raven conversation. Names and types come from the network.
struct NativeAccountRavenAttachment: Decodable, Identifiable, Equatable, Sendable {
    static let capability = "account-raven-attachments-v1"
    static let maximumCount = 4
    static let maximumBytes = 10 * 1_024 * 1_024
    static let maximumTextBytes = 1_024 * 1_024
    static let maximumTurnBytes = 20 * 1_024 * 1_024
    static let types: Set<String> = ["image/png", "image/jpeg", "image/webp", "application/pdf", "text/plain"]

    let id: String
    let name: String
    let type: String
    let size: Int
    var truncated: Bool? = nil
    var unavailable: Bool? = nil

    var isPicture: Bool { type.hasPrefix("image/") }
    var isUnavailable: Bool { unavailable == true }
    var sizeLabel: String { ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file) }
    var isValid: Bool {
        UUID(uuidString: id) != nil && Self.types.contains(type) && !name.isEmpty && name.utf16.count <= 180 &&
            NativeRavenAttachmentPreparation.cleanName(name, ending: nil) == name &&
            (isUnavailable || (1...Self.maximumBytes).contains(size))
    }
}

struct NativeAccountRavenAttachmentRoute: Decodable, Equatable, Sendable {
    let locality: String
    let destinationId: String
}

struct NativeAccountRavenUpload: Encodable, Equatable, Sendable {
    let agentId: String
    let modelId: String
    let chatId: String
    let threadGeneration: String
    let uploadId: String
    let name: String
}

/// Earlier files Cloud left out of one reply.
struct NativeAccountRavenOmittedFiles: Equatable, Sendable {
    let count: Int
    let ids: [String]
}

struct NativeRavenAttachmentProblem: Error, Equatable, Sendable {
    let message: String
    var canRetry = false

    static let vision = "This model can't read pictures yet. If it supports them, turn on This model can read pictures in Raven's Models settings on your Node."
    static let limits = "Add up to four files, 20 MB total."
    static let unreadable = Self(message: "This file could not be opened.")
    static let unsupported = Self(message: "Choose a picture, PDF, or plain text or code file.")
    static let folder = Self(message: "Folders and apps can't be attached. Choose a picture, PDF, or plain text or code file.")
    static let tooLarge = Self(message: "This file is too large. Files can be up to 10 MB, and text up to 1 MB.")
    static let pictureTooLarge = Self(message: "This picture is too large. Choose a smaller one.")
    static let conversationChanged = Self(message: "This conversation changed. Add this file again.")
    static let noLongerAvailable = Self(message: "This file is no longer available. Add it again.")

    static func upload(_ error: Error) -> Self {
        guard case .server(_, let code)? = error as? NativeAccountRavenError else {
            if case .temporary(429, _)? = error as? NativeAccountRavenError {
                return .init(message: "Raven is busy with other files. Try again.", canRetry: true)
            }
            return .init(message: "Upload failed. Try again.", canRetry: true)
        }
        return switch code {
        case "file_size_limit": tooLarge
        case "image_size_limit": pictureTooLarge
        case "pdf_no_readable_text": .init(message: "This PDF has no readable text.")
        case "pdf_page_or_encryption_limit": .init(message: "Use an unlocked PDF with up to 50 pages.")
        case "invalid_utf8": .init(message: "Save this text file as UTF-8 and add it again.")
        case "unsupported_format": unsupported
        case "processing_limit": .init(message: "This file is too complex to read.")
        case "invalid_or_unavailable_processor": .init(message: "Raven could not read this file.")
        case "vision_required": .init(message: vision)
        case "attachment_quota": .init(message: "Attachment storage limit reached.")
        case "thread_changed", "stale_generation": conversationChanged
        case "upload_key_conflict": .init(message: "This file changed. Add it again.")
        case "attachments_unavailable": .init(message: "Attachments are unavailable for this route.", canRetry: true)
        case "model_unavailable", "route_changed": .init(message: "The model changed. Check your choice, then try again.", canRetry: true)
        case "upload_size_mismatch":
            // Cloud stops reading a file after 20 seconds, however far it has got.
            .init(message: "This upload was cut off. Your Cloud allows 20 seconds for each file. Try again on a faster connection, or use a smaller file.",
                  canRetry: true)
        case "upload_in_progress", "rate_limited": .init(message: "Raven is busy with other files. Try again.", canRetry: true)
        case "attachment_processor_unavailable": .init(message: "Your Cloud can't check this file right now. Try again.", canRetry: true)
        default: .init(message: "Upload failed. Try again.", canRetry: true)
        }
    }
}

// MARK: - Temporary copies

/// Holds files another app hands over during a drag. Everything else stays in memory. The folder goes
/// with its owner, and any folder left by an app that is no longer running goes at the next start.
final class NativeRavenAttachmentFolder: Sendable {
    static let defaultRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("fusion-raven-attachments", isDirectory: true)
    let url: URL

    init(root: URL = defaultRoot) throws {
        url = root.appendingPathComponent("\(getpid())-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    /// Quitting ends the app before every owner is released, so its folders go here.
    static func removeOwn(root: URL = defaultRoot) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names where name.hasPrefix("\(getpid())-") {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
    }

    static func removeLeftovers(root: URL = defaultRoot) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names {
            guard let owner = name.split(separator: "-").first.flatMap({ pid_t($0) }), owner > 0,
                  owner != getpid(), kill(owner, 0) != 0, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
    }
}

// MARK: - Preparing

/// Turns a chosen, dropped or pasted item into the exact bytes to upload.
enum NativeRavenAttachmentPreparation {
    static let maximumPixels = 12_000_000

    enum Source: Sendable {
        /// `folder` keeps a handed-over copy on disk until it has been read.
        case file(URL, folder: NativeRavenAttachmentFolder? = nil)
        case picture(Data, name: String)
    }

    struct Prepared: @unchecked Sendable {
        let name: String
        let data: Data
        let isPicture: Bool
        let thumbnail: CGImage?
    }

    static func prepare(_ source: Source) throws -> Prepared {
        switch source {
        case .picture(let data, let name):
            guard let image = CGImageSourceCreateWithData(data as CFData, uncached), let type = pictureType(image) else {
                throw NativeRavenAttachmentProblem.unreadable
            }
            // A copied picture arrives as TIFF or PNG whatever it started as, so its own type says little.
            return try picture(decode(image), name: name, isPNG: type.conforms(to: .png) || type.conforms(to: .tiff))
        case .file(let chosen, let folder):
            defer { withExtendedLifetime(folder) {} }
            let scoped = chosen.startAccessingSecurityScopedResource()
            defer { if scoped { chosen.stopAccessingSecurityScopedResource() } }
            let url = chosen.resolvingSymlinksInPath(), name = chosen.lastPathComponent
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isDirectoryKey])
            if values?.isDirectory == true { throw NativeRavenAttachmentProblem.folder }
            guard values?.isRegularFile == true, let size = values?.fileSize else { throw NativeRavenAttachmentProblem.unreadable }
            guard size > 0 else { throw NativeRavenAttachmentProblem(message: "This file is empty.") }
            if let image = CGImageSourceCreateWithURL(url as CFURL, uncached), let type = pictureType(image) {
                return try picture(decode(image), name: name, isPNG: type.conforms(to: .png))
            }
            guard size <= NativeAccountRavenAttachment.maximumBytes else { throw NativeRavenAttachmentProblem.tooLarge }
            guard let data = read(url, upTo: NativeAccountRavenAttachment.maximumBytes + 1) else {
                throw NativeRavenAttachmentProblem.unreadable
            }
            // The file may have grown since its size was read.
            guard data.count <= NativeAccountRavenAttachment.maximumBytes else { throw NativeRavenAttachmentProblem.tooLarge }
            if data.starts(with: Data("%PDF-".utf8)) {
                return .init(name: cleanName(name, ending: "pdf"), data: data, isPicture: false, thumbnail: nil)
            }
            guard !data.contains(0) else { throw NativeRavenAttachmentProblem.unsupported }
            guard data.count <= NativeAccountRavenAttachment.maximumTextBytes else { throw NativeRavenAttachmentProblem.tooLarge }
            guard String(data: data, encoding: .utf8) != nil else {
                throw NativeRavenAttachmentProblem(message: "Save this text file as UTF-8 and add it again.")
            }
            return .init(name: cleanName(name, ending: nil), data: data, isPicture: false, thumbnail: nil)
        }
    }

    private static let uncached = [kCGImageSourceShouldCache: false] as CFDictionary

    private static func pictureType(_ source: CGImageSource) -> UTType? {
        guard let type = CGImageSourceGetType(source).flatMap({ UTType($0 as String) }),
              type.conforms(to: .image), !type.conforms(to: .pdf), !type.conforms(to: .svg) else { return nil }
        return type
    }

    private static func read(_ url: URL, upTo limit: Int) -> Data? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        return try? file.read(upToCount: limit)
    }

    /// The largest whole size within the pixel limit that keeps the shape. It never enlarges.
    static func fitted(width: Int, height: Int) -> (width: Int, height: Int) {
        let width = Double(max(1, width)), height = Double(max(1, height)), limit = Double(maximumPixels)
        let scale = min(1, (limit / (width * height)).squareRoot())
        let fittedWidth = min(limit, max(1, (width * scale).rounded(.down)))
        let fittedHeight = max(1, (height * scale).rounded(.down))
        // A sliver keeps one pixel on its short side, so its long side has to give.
        if fittedHeight == 1 { return (Int(fittedWidth), 1) }
        return (Int(fittedWidth), Int(min(fittedHeight, (limit / fittedWidth).rounded(.down))))
    }

    /// Decodes upright, applying the camera's rotation, at no more than the pixel limit.
    private static func decode(_ source: CGImageSource) throws -> CGImage {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else {
            throw NativeRavenAttachmentProblem.unreadable
        }
        let size = fitted(width: width, height: height)
        var longest = max(size.width, size.height)
        while longest > 0 {
            guard let image = downsampled(source, longest: longest) else { throw NativeRavenAttachmentProblem.unreadable }
            // The scaler may round a side up past the limit.
            if image.width * image.height <= maximumPixels { return image }
            longest = longest * 99 / 100
        }
        throw NativeRavenAttachmentProblem.unreadable
    }

    private static func downsampled(_ source: CGImageSource, longest: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: longest,
        ] as CFDictionary)
    }

    /// Draws the picture again into a new file, so only its pixels go. Location, camera and display
    /// details stay behind.
    private static func picture(_ image: CGImage, name: String, isPNG: Bool) throws -> Prepared {
        let hasAlpha = ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let thumbnail = redrawn(image, longest: 480, keepsAlpha: hasAlpha)
        // Screenshots and drawings stay sharp as PNG. Photos, whose decoder may add an unused alpha channel, do not.
        if isPNG, let copy = redrawn(image, longest: nil, keepsAlpha: hasAlpha),
           let data = encode(copy, as: .png, quality: nil), data.count <= NativeAccountRavenAttachment.maximumBytes / 2 {
            return .init(name: cleanName(name, ending: "png"), data: data, isPicture: true, thumbnail: thumbnail)
        }
        guard let copy = redrawn(image, longest: nil, keepsAlpha: false) else { throw NativeRavenAttachmentProblem.unreadable }
        for quality in [0.85, 0.7, 0.5] {
            if let data = encode(copy, as: .jpeg, quality: quality), data.count <= NativeAccountRavenAttachment.maximumBytes {
                return .init(name: cleanName(name, ending: "jpg"), data: data, isPicture: true, thumbnail: thumbnail)
            }
        }
        throw NativeRavenAttachmentProblem.pictureTooLarge
    }

    private static func redrawn(_ image: CGImage, longest: Int?, keepsAlpha: Bool) -> CGImage? {
        let scale = longest.map { min(1, Double($0) / Double(max(image.width, image.height))) } ?? 1
        let width = max(1, Int(Double(image.width) * scale)), height = max(1, Int(Double(image.height) * scale))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: (keepsAlpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue) else { return nil }
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        if !keepsAlpha {
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(frame)
        }
        context.interpolationQuality = .high
        context.draw(image, in: frame)
        return context.makeImage()
    }

    private static func encode(_ image: CGImage, as type: UTType, quality: Double?) -> Data? {
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(output, image, quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary })
        return CGImageDestinationFinalize(output) ? data as Data : nil
    }

    /// A small upright copy of a checked download, for the conversation or the preview.
    static func image(from data: Data, longest: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, uncached), pictureType(source) != nil else { return nil }
        return downsampled(source, longest: longest)
    }

    /// Cloud accepts 1 to 180 UTF-16 units with no slash, control, format or line-separator characters.
    static func cleanName(_ name: String, ending: String?) -> String {
        var base = String(String.UnicodeScalarView(name.unicodeScalars.map { scalar -> Unicode.Scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: "-"
            default: scalar == "/" || scalar == "\\" ? "-" : scalar
            }
        })).trimmingCharacters(in: .whitespacesAndNewlines)
        var suffix = (base as NSString).pathExtension
        base = (base as NSString).deletingPathExtension
        if let ending, suffix.lowercased() != ending, !(ending == "jpg" && suffix.lowercased() == "jpeg") { suffix = ending }
        if suffix.utf16.count > 20 { base += "." + suffix; suffix = "" }
        let tail = suffix.isEmpty ? "" : "." + suffix
        while base.utf16.count + tail.utf16.count > 180 { base.removeLast() }
        base = base.trimmingCharacters(in: .whitespacesAndNewlines)
        return (base.isEmpty ? "File" : base) + tail
    }
}

// MARK: - Moving bytes

/// One upload or download on its own connection. A 10 MiB file plus Cloud's checks needs longer than the
/// 25 and 30 seconds every other request keeps. It never follows a redirect and bounds what it reads.
final class NativeRavenFileTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let idleTimeout: TimeInterval = 90
    static let totalTimeout: TimeInterval = 180

    private let limit: Int
    private let progress: (@Sendable (Double) -> Void)?
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(HTTPURLResponse, Data), Error>?
    private var session: URLSession?
    private var isCancelled = false
    private var response: HTTPURLResponse?
    private var received = Data()

    private init(limit: Int, progress: (@Sendable (Double) -> Void)?) {
        self.limit = limit
        self.progress = progress
    }

    /// `check` runs throughout, so a signed-out account closes the connection at once.
    static func run(_ request: URLRequest, body: Data?, configuration: URLSessionConfiguration, limit: Int,
                    progress: (@Sendable (Double) -> Void)? = nil,
                    check: @escaping @Sendable () throws -> Void) async throws -> (HTTPURLResponse, Data) {
        let transfer = NativeRavenFileTransfer(limit: limit, progress: progress)
        let watchdog = Task {
            do {
                while !Task.isCancelled {
                    try check()
                    try await Task.sleep(for: .milliseconds(100))
                }
            } catch { transfer.cancel() }
        }
        defer { watchdog.cancel(); transfer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { transfer.start(request, body: body, configuration: configuration, $0) }
        } onCancel: { transfer.cancel() }
    }

    private func start(_ request: URLRequest, body: Data?, configuration: URLSessionConfiguration,
                       _ continuation: CheckedContinuation<(HTTPURLResponse, Data), Error>) {
        lock.lock()
        guard !isCancelled else {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session
        lock.unlock()
        let task = body.map { session.uploadTask(with: request, from: $0) } ?? session.dataTask(with: request)
        task.resume()
    }

    private func cancel() {
        finish(.failure(CancellationError()))
        lock.withLock { isCancelled = true; return session }?.invalidateAndCancel()
    }

    private func finish(_ result: Result<(HTTPURLResponse, Data), Error>) {
        let waiting = lock.withLock { () -> CheckedContinuation<(HTTPURLResponse, Data), Error>? in
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        progress?(min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.expectedContentLength <= Int64(limit) else {
            finish(.failure(NativeAccountRavenError.invalidResponse))
            return completionHandler(.cancel)
        }
        lock.withLock { self.response = http }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let fits = lock.withLock { () -> Bool in
            guard received.count + data.count <= limit else { return false }
            received.append(data)
            return true
        }
        guard !fits else { return }
        finish(.failure(NativeAccountRavenError.invalidResponse))
        dataTask.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (response, data) = lock.withLock { (self.response, received) }
        // Cloud can answer and close before it has read a whole file. The answer is the useful part.
        if let response, error == nil || (response.statusCode != 200 && !data.isEmpty) { finish(.success((response, data))) }
        else { finish(.failure(error ?? NativeAccountRavenError.invalidResponse)) }
    }
}

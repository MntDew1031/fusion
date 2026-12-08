import Foundation
import FusionCore
import CoreFoundation

/// Bounds each SSE record before decoding; a response may contain many records.
private struct NativeHostedSSEByteFramer {
    private let maximumRecordBytes: Int
    private var line = Data()
    private var recordBytes = 0

    init(maximumRecordBytes: Int = 1_048_576) { self.maximumRecordBytes = maximumRecordBytes }

    mutating func accept(_ byte: UInt8) throws -> String? {
        recordBytes += 1
        guard recordBytes <= maximumRecordBytes else { throw NativeHostedStreamError.responseTooLarge }
        if byte == 10 {
            if line.last == 13 { line.removeLast() }
            guard let text = String(data: line, encoding: .utf8) else { throw NativeHostedStreamError.invalidEvent }
            line.removeAll(keepingCapacity: true)
            if text.isEmpty { recordBytes = 0 }
            return text
        }
        line.append(byte)
        return nil
    }

    var isComplete: Bool { line.isEmpty }
}

enum NativeHostedStreamError: Error, LocalizedError, Equatable, Sendable {
    case invalidEvent, interrupted, responseTooLarge

    var errorDescription: String? {
        switch self {
        case .invalidEvent: "The hosted event stream was invalid."
        case .interrupted: "The hosted event stream was interrupted."
        case .responseTooLarge: "The hosted event stream exceeded its size limit."
        }
    }
}

/// A response-scoped decoder. Unknown JSON fields and event types do not change
/// sequence accounting; callers only receive event types understood by v1.
struct NativeHostedTypedStreamDecoder {
    enum Kind: String, Sendable, CaseIterable {
        case ready, start = "start", finish, abort, error
        case startStep = "start-step", finishStep = "finish-step", messageMetadata = "message-metadata"
        case textStart = "text-start", textDelta = "text-delta", textEnd = "text-end"
        case reasoningStart = "reasoning-start", reasoningDelta = "reasoning-delta", reasoningEnd = "reasoning-end"
        case toolInputStart = "tool-input-start", toolInputDelta = "tool-input-delta"
        case toolInputAvailable = "tool-input-available", toolInputError = "tool-input-error"
        case toolApprovalRequest = "tool-approval-request", toolOutputAvailable = "tool-output-available"
        case toolOutputError = "tool-output-error", toolOutputDenied = "tool-output-denied"
        case sourceURL = "source-url", sourceDocument = "source-document", file, data, unsupported
    }

    struct Event: Sendable, Equatable {
        let type: Kind
        let id: String
        let seq: Int
        /// Opaque JSON object. Decode the payload for a specific event only at its consumer.
        let payloadJSON: Data
    }

    enum End: Equatable { case finish, abort, error }

    private var responseID: String?
    private var nextSequence = 1
    private var pendingData: [String] = []
    private(set) var terminal: End?

    mutating func receive(line: String) throws -> Event? {
        guard terminal == nil else { throw NativeHostedStreamError.invalidEvent }
        if line.isEmpty {
            guard !pendingData.isEmpty else { return nil }
            defer { pendingData.removeAll(keepingCapacity: true) }
            return try decode(Data(pendingData.joined(separator: "\n").utf8))
        }
        if line.hasPrefix(":") { return nil }
        let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.first == "data", parts.count == 2 else { return nil }
        pendingData.append(String(parts[1].first == " " ? parts[1].dropFirst() : parts[1][...]))
        return nil
    }

    mutating func close() throws -> End {
        // An incomplete final SSE record cannot claim a terminal event.
        guard pendingData.isEmpty, let terminal else { throw NativeHostedStreamError.interrupted }
        return terminal
    }

    private mutating func decode(_ data: Data) throws -> Event? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["protocol"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(), version.doubleValue == 1,
              let sequence = object["seq"] as? NSNumber, CFGetTypeID(sequence) != CFBooleanGetTypeID(),
              sequence.doubleValue == Double(nextSequence),
              let id = object["id"] as? String, let separator = id.lastIndex(of: ":"),
              let uuid = UUID(uuidString: String(id[..<separator])), uuid.uuidString.lowercased() == id[..<separator],
              id[id.index(after: separator)...] == String(nextSequence),
              let typeName = object["type"] as? String,
              let payload = object["payload"] as? [String: Any]
        else { throw NativeHostedStreamError.invalidEvent }
        let prefix = String(id[..<separator])
        guard responseID == nil || responseID == prefix else { throw NativeHostedStreamError.invalidEvent }
        responseID = prefix
        nextSequence += 1
        guard let type = Kind(rawValue: typeName), type != .unsupported else { return nil }
        guard Self.validPayload(payload, for: type),
              let payloadJSON = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        else { throw NativeHostedStreamError.invalidEvent }
        switch type {
        case .finish: terminal = .finish
        case .abort: terminal = .abort
        case .error: terminal = .error
        default: break
        }
        return Event(type: type, id: id, seq: nextSequence - 1, payloadJSON: payloadJSON)
    }

    private static func validPayload(_ payload: [String: Any], for type: Kind) -> Bool {
        func strings(_ keys: String...) -> Bool { keys.allSatisfy { payload[$0] is String } }
        return switch type {
        case .messageMetadata: payload["messageMetadata"] != nil
        case .error: strings("errorText")
        case .textStart, .textEnd, .reasoningStart, .reasoningEnd: strings("id")
        case .textDelta, .reasoningDelta: strings("id", "delta")
        case .toolInputStart: strings("toolCallId", "toolName")
        case .toolInputDelta: strings("toolCallId", "inputTextDelta")
        case .toolInputAvailable: strings("toolCallId", "toolName") && payload["input"] != nil
        case .toolInputError: strings("toolCallId", "toolName", "errorText") && payload["input"] != nil
        case .toolApprovalRequest: strings("toolCallId", "approvalId")
        case .toolOutputAvailable: strings("toolCallId") && payload["output"] != nil
        case .toolOutputError: strings("toolCallId", "errorText")
        case .toolOutputDenied: strings("toolCallId")
        case .sourceURL: strings("sourceId", "url")
        case .sourceDocument: strings("sourceId", "mediaType", "title")
        case .file: strings("url", "mediaType")
        case .data: strings("partType") && payload["data"] != nil
        case .ready, .start, .startStep, .finishStep, .finish, .abort, .unsupported: true
        }
    }
}

enum NativeHostedEvent: Sendable, Equatable { case ready, finish }

enum NativeHostedRefusal {
    static func error(bytes: URLSession.AsyncBytes, response: HTTPURLResponse) async -> NativeHostedError {
        let maximumBytes = 4_096
        guard response.mimeType?.lowercased() == "application/json",
              response.expectedContentLength <= Int64(maximumBytes) else { return .updateRequired }
        var data = Data()
        do {
            for try await byte in bytes {
                guard data.count < maximumBytes else { return .updateRequired }
                data.append(byte)
            }
            return NativeHostedHandshake.refusalError(data)
        } catch { return .updateRequired }
    }
}

protocol NativeHostedEventStreaming: Sendable {
    func events(issuer: NativeIssuer, accessToken: NativeAccessToken,
                onEvent: @escaping @Sendable (NativeHostedEvent) async throws -> Void) async throws
}

final class NativeHostedNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class URLSessionNativeHostedEventClient: NativeHostedEventStreaming, @unchecked Sendable {
    private static let maximumBytes = 65_536
    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        session = URLSession(configuration: CookieFreeNativeHTTPTransport.makeConfiguration(from: configuration),
                             delegate: NativeHostedNoRedirect(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func events(issuer: NativeIssuer, accessToken: NativeAccessToken,
                onEvent: @escaping @Sendable (NativeHostedEvent) async throws -> Void) async throws {
        var request = URLRequest(url: issuer.endpoint("/api/native/v1/events"))
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "X-Fusion-Hosted-Protocol")
        request.setValue("Bearer " + accessToken.rawValue, forHTTPHeaderField: "Authorization")
        let (bytes, rawResponse): (URLSession.AsyncBytes, URLResponse)
        do { (bytes, rawResponse) = try await session.bytes(for: request) }
        catch is CancellationError { throw CancellationError() }
        catch { throw NativeHostedError.unavailable }
        defer { bytes.task.cancel() }
        guard let response = rawResponse as? HTTPURLResponse, response.url == request.url else { throw NativeHostedError.invalidResponse }
        if response.statusCode == 426 { throw await NativeHostedRefusal.error(bytes: bytes, response: response) }
        guard response.statusCode == 200, response.mimeType?.lowercased() == "text/event-stream",
              response.value(forHTTPHeaderField: "X-Fusion-Hosted-Protocol") == "1"
        else { throw NativeHostedError.invalidResponse }
        guard response.expectedContentLength <= Int64(Self.maximumBytes) else { throw NativeHostedStreamError.responseTooLarge }
        var decoder = NativeHostedTypedStreamDecoder()
        var framer = NativeHostedSSEByteFramer(maximumRecordBytes: Self.maximumBytes)
        var count = 0
        var ready = false
        do {
            for try await byte in bytes {
                try Task.checkCancellation()
                count += 1
                guard count <= Self.maximumBytes else { throw NativeHostedStreamError.responseTooLarge }
                if let text = try framer.accept(byte), let event = try decoder.receive(line: text) {
                    switch event.type {
                    case .ready where !ready:
                        ready = true
                        try await onEvent(.ready)
                    case .finish where ready:
                        break
                    default: throw NativeHostedStreamError.invalidEvent
                    }
                }
            }
        } catch is CancellationError { throw CancellationError() }
        catch let error as NativeHostedStreamError { throw error }
        catch let error as NativeHostedError { throw error }
        catch { throw NativeHostedError.unavailable }
        try Task.checkCancellation()
        guard framer.isComplete, try decoder.close() == .finish, ready else { throw NativeHostedStreamError.interrupted }
        try await onEvent(.finish)
    }
}

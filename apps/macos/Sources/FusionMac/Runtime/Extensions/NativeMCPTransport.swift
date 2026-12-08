import Foundation

struct NativeMCPHTTPResponse: Sendable {
    var data: Data
    var sessionID: String?
}

protocol NativeMCPTransport: Sendable {
    func send(_ request: URLRequest, responseID: Int?) async throws -> NativeMCPHTTPResponse
}

private final class NativeMCPRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// Streamable HTTP only: no background GET stream, OAuth, cookies, redirects or credential cache.
final class URLSessionNativeMCPTransport: NativeMCPTransport, @unchecked Sendable {
    private let session: URLSession
    init(configuration: URLSessionConfiguration = .ephemeral, timeout: TimeInterval = 8) {
        let configuration = CookieFreeNativeHTTPTransport.makeConfiguration(from: configuration,
            requestTimeout: timeout, resourceTimeout: timeout)
        configuration.connectionProxyDictionary = [:]
        session = URLSession(configuration: configuration, delegate: NativeMCPRedirectDelegate(), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }

    func send(_ request: URLRequest, responseID: Int?) async throws -> NativeMCPHTTPResponse {
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let response = response as? HTTPURLResponse, response.url == request.url,
                  (200...299).contains(response.statusCode),
                  response.expectedContentLength <= NativeMCPValidation.responseByteLimit else { throw NativeMCPError.unavailable }
            let sessionID = response.value(forHTTPHeaderField: "Mcp-Session-Id")
            if let sessionID, !(1...256).contains(sessionID.utf8.count) || !sessionID.utf8.allSatisfy({ (33...126).contains($0) }) {
                throw NativeMCPError.invalidResponse
            }
            if responseID == nil { return .init(data: Data(), sessionID: sessionID) }
            let sse = response.mimeType?.lowercased() == "text/event-stream"
            guard sse || response.mimeType?.lowercased() == "application/json" else { throw NativeMCPError.invalidResponse }
            var data = Data(), event = Data()
            for try await byte in bytes {
                try Task.checkCancellation()
                guard data.count < NativeMCPValidation.responseByteLimit else { throw NativeMCPError.invalidResponse }
                data.append(byte)
                if sse {
                    event.append(byte)
                    if event.suffix(2) == Data([10, 10]) || event.suffix(4) == Data([13, 10, 13, 10]) {
                        if let payload = try Self.eventPayload(event, responseID: responseID!) {
                            return .init(data: payload, sessionID: sessionID)
                        }
                        event.removeAll(keepingCapacity: true)
                    }
                }
            }
            guard !sse else { throw NativeMCPError.invalidResponse }
            return .init(data: data, sessionID: sessionID)
        } catch is CancellationError { throw CancellationError() }
        catch let error as NativeMCPError { throw error }
        catch { if Task.isCancelled { throw CancellationError() }; throw NativeMCPError.unavailable }
    }

    static func eventPayload(_ data: Data, responseID: Int) throws -> Data? {
        guard let text = String(data: data, encoding: .utf8) else { throw NativeMCPError.invalidResponse }
        let payload = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.hasPrefix("data:") }.map { String($0.dropFirst(5)).replacingOccurrences(of: "^ ", with: "", options: .regularExpression) }
            .joined(separator: "\n")
        guard !payload.isEmpty else { return nil }
        let bytes = Data(payload.utf8)
        guard let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { throw NativeMCPError.invalidResponse }
        return (object["id"] as? Int) == responseID ? bytes : nil
    }
}

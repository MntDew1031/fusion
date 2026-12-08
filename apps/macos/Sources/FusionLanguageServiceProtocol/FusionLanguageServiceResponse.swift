import Foundation

/// A closed, request-bound reply from the local language-service helper.
///
/// Foundation's `JSONDecoder` does not retain duplicate JSON-key information.
/// This type validates decoded key sets, but does not claim to reject duplicate
/// keys that Foundation has already collapsed.
public struct FusionLanguageServiceResponse: Sendable {
    public enum Status: String, Decodable, Sendable, Equatable {
        case ok
        case error
    }

    public enum ErrorCode: String, Decodable, Sendable, Equatable {
        case invalidState
        case documentLimit
        case invalidRequest
        case sourcekitFailed
        case invalidResponse
        case unsupportedCancellation
    }

    public enum Severity: String, Decodable, Sendable, Equatable {
        case error
        case warning
        case note
    }

    public struct Placeholder: Sendable, Equatable {
        public let offset: Int
        public let length: Int
    }

    public struct Completion: Sendable, Equatable {
        public let label: String
        public let insertText: String
        public let replaceOffset: Int
        public let replaceLength: Int
        public let placeholders: [Placeholder]
    }

    public struct Diagnostic: Sendable, Equatable {
        public let message: String
        public let severity: Severity
        public let offset: Int
        public let length: Int
    }

    public static let maximumFrameBytes = 16 * 1024 * 1024
    public static let maximumStringUTF8Bytes = 8 * 1024
    public static let maximumCompletions = 256
    public static let maximumDiagnostics = 512
    public static let maximumPlaceholders = 32

    public let version: Int
    public let generation: UUID
    public let id: UInt64
    public let status: Status
    public let documentID: UUID?
    public let revision: UInt64?
    public let error: ErrorCode?
    public let completions: [Completion]?
    public let diagnostics: [Diagnostic]?
    public let truncated: Bool?

    public static func decode(_ data: Data, for request: FusionLanguageServiceRequest) throws -> Self {
        guard !data.isEmpty, data.count <= maximumFrameBytes else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: [],
                debugDescription: "Language-service response frame is outside the allowed size."
            ))
        }
        let decoder = JSONDecoder()
        decoder.userInfo[.fusionLanguageServiceRequest] = RequestBox(request)
        return try decoder.decode(Envelope.self, from: data).response
    }

    fileprivate init(from decoder: Decoder, request: FusionLanguageServiceRequest) throws {
        let container = try decoder.container(keyedBy: ResponseFieldKey.self)
        let status = try container.decode(Status.self, forKey: Self.key("status"))
        try Self.validateKeys(container, expected: Self.keys(for: request, status: status))

        let version = try container.decode(Int.self, forKey: Self.key("version"))
        guard version == FusionLanguageServiceRequest.protocolVersion else {
            throw Self.invalid(container, "Unsupported language-service response version.")
        }
        let generation = try container.decode(UUID.self, forKey: Self.key("generation"))
        let id = try container.decode(UInt64.self, forKey: Self.key("id"))
        guard generation == request.generation, id == request.id else {
            throw Self.invalid(container, "Response identity does not match its request.")
        }

        let hasDocumentScope = Self.hasDocumentScope(request.method)
        let documentID: UUID?
        let revision: UInt64?
        if hasDocumentScope {
            let responseDocumentID = try container.decode(UUID.self, forKey: Self.key("documentID"))
            let responseRevision = try container.decode(UInt64.self, forKey: Self.key("revision"))
            guard responseDocumentID == request.documentID, responseRevision == request.revision else {
                throw Self.invalid(container, "Response document scope does not match its request.")
            }
            documentID = responseDocumentID
            revision = responseRevision
        } else {
            documentID = nil
            revision = nil
        }

        var error: ErrorCode?
        var completions: [Completion]?
        var diagnostics: [Diagnostic]?
        var truncated: Bool?

        switch status {
        case .error:
            error = try container.decode(ErrorCode.self, forKey: Self.key("error"))

        case .ok:
            guard request.method != .cancel else {
                throw Self.invalid(container, "Cancellation cannot acknowledge success.")
            }
            switch request.method {
            case .completion:
                completions = try Self.decodeCompletions(container, request: request)
                truncated = try container.decode(Bool.self, forKey: Self.key("truncated"))

            case .diagnostics:
                diagnostics = try Self.decodeDiagnostics(container)
                truncated = try container.decode(Bool.self, forKey: Self.key("truncated"))

            case .initialize, .shutdown, .open, .change, .close, .cancel:
                break
            }
        }

        self.version = version
        self.generation = generation
        self.id = id
        self.status = status
        self.documentID = documentID
        self.revision = revision
        self.error = error
        self.completions = completions
        self.diagnostics = diagnostics
        self.truncated = truncated
    }

    private static func decodeCompletions(
        _ container: KeyedDecodingContainer<ResponseFieldKey>,
        request: FusionLanguageServiceRequest
    ) throws -> [Completion] {
        var values = try container.nestedUnkeyedContainer(forKey: key("completions"))
        var completions: [Completion] = []
        while !values.isAtEnd {
            guard completions.count < maximumCompletions else {
                throw invalid(container, "Response contains too many completions.")
            }
            completions.append(try completion(values.decode(CompletionWire.self), request: request, container: container))
        }
        return completions
    }

    private static func decodeDiagnostics(
        _ container: KeyedDecodingContainer<ResponseFieldKey>
    ) throws -> [Diagnostic] {
        var values = try container.nestedUnkeyedContainer(forKey: key("diagnostics"))
        var diagnostics: [Diagnostic] = []
        while !values.isAtEnd {
            guard diagnostics.count < maximumDiagnostics else {
                throw invalid(container, "Response contains too many diagnostics.")
            }
            diagnostics.append(try diagnostic(values.decode(DiagnosticWire.self), container: container))
        }
        return diagnostics
    }

    private static func completion(
        _ value: CompletionWire,
        request: FusionLanguageServiceRequest,
        container: KeyedDecodingContainer<ResponseFieldKey>
    ) throws -> Completion {
        try validateString(value.label, container: container)
        try validateString(value.insertText, container: container)
        guard !value.insertText.contains("<#"), !value.insertText.contains("#>") else {
            throw invalid(container, "Completion insertion contains a raw placeholder marker.")
        }
        guard value.replaceOffset >= 0, value.replaceLength >= 0 else {
            throw invalid(container, "Completion replacement range is negative.")
        }
        let (replaceEnd, replacementOverflow) = value.replaceOffset.addingReportingOverflow(value.replaceLength)
        guard !replacementOverflow, replaceEnd == request.offset else {
            throw invalid(container, "Completion replacement range does not end at the request offset.")
        }
        guard value.placeholders.count <= maximumPlaceholders else {
            throw invalid(container, "Completion contains too many placeholders.")
        }

        let insertionBytes = Array(value.insertText.utf8)
        var placeholders: [Placeholder] = []
        var previousEnd = 0
        for span in value.placeholders {
            guard span.offset >= previousEnd, span.length > 0 else {
                throw invalid(container, "Completion placeholders are not sorted and nonoverlapping.")
            }
            let (end, overflow) = span.offset.addingReportingOverflow(span.length)
            guard !overflow, end <= insertionBytes.count,
                  utf8Boundary(span.offset, bytes: insertionBytes),
                  utf8Boundary(end, bytes: insertionBytes) else {
                throw invalid(container, "Completion placeholder range is invalid.")
            }
            placeholders.append(.init(offset: span.offset, length: span.length))
            previousEnd = end
        }
        return .init(
            label: value.label,
            insertText: value.insertText,
            replaceOffset: value.replaceOffset,
            replaceLength: value.replaceLength,
            placeholders: placeholders
        )
    }

    private static func diagnostic(
        _ value: DiagnosticWire,
        container: KeyedDecodingContainer<ResponseFieldKey>
    ) throws -> Diagnostic {
        try validateString(value.message, container: container)
        guard value.offset >= 0, value.length >= 0 else {
            throw invalid(container, "Diagnostic range is negative.")
        }
        let (end, overflow) = value.offset.addingReportingOverflow(value.length)
        guard !overflow, end <= FusionLanguageServiceRequest.maximumTextUTF8Bytes else {
            throw invalid(container, "Diagnostic range is outside the allowed bounds.")
        }
        return .init(message: value.message, severity: value.severity, offset: value.offset, length: value.length)
    }

    private static func validateString(_ value: String, container: KeyedDecodingContainer<ResponseFieldKey>) throws {
        guard value.utf8.count <= maximumStringUTF8Bytes,
              !value.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw invalid(container, "Response string is outside the allowed bounds.")
        }
    }

    private static func utf8Boundary(_ offset: Int, bytes: [UInt8]) -> Bool {
        offset >= 0 && offset <= bytes.count && (offset == bytes.count || bytes[offset] & 0xC0 != 0x80)
    }

    private static func hasDocumentScope(_ method: FusionLanguageServiceRequest.Method) -> Bool {
        switch method {
        case .open, .change, .completion, .diagnostics, .close:
            return true
        case .initialize, .shutdown, .cancel:
            return false
        }
    }

    private static func keys(for request: FusionLanguageServiceRequest, status: Status) -> Set<String> {
        var keys: Set<String> = ["version", "generation", "id", "status"]
        if hasDocumentScope(request.method) {
            keys.formUnion(["documentID", "revision"])
        }
        switch status {
        case .error:
            keys.insert("error")
        case .ok:
            switch request.method {
            case .completion:
                keys.formUnion(["completions", "truncated"])
            case .diagnostics:
                keys.formUnion(["diagnostics", "truncated"])
            case .initialize, .shutdown, .open, .change, .close, .cancel:
                break
            }
        }
        return keys
    }

    private static func validateKeys(_ container: KeyedDecodingContainer<ResponseFieldKey>, expected: Set<String>) throws {
        guard Set(container.allKeys.map(\.stringValue)) == expected else {
            throw invalid(container, "Response keys do not match the request schema.")
        }
    }

    private static func key(_ value: String) -> ResponseFieldKey {
        ResponseFieldKey(stringValue: value)!
    }

    private static func invalid(_ container: KeyedDecodingContainer<ResponseFieldKey>, _ message: String) -> DecodingError {
        .dataCorrupted(.init(codingPath: container.codingPath, debugDescription: message))
    }
}

private struct Envelope: Decodable {
    let response: FusionLanguageServiceResponse

    init(from decoder: Decoder) throws {
        guard let request = decoder.userInfo[.fusionLanguageServiceRequest] as? RequestBox else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Response request context is missing."))
        }
        response = try FusionLanguageServiceResponse(from: decoder, request: request.request)
    }
}

private final class RequestBox {
    let request: FusionLanguageServiceRequest
    init(_ request: FusionLanguageServiceRequest) {
        self.request = request
    }
}

private extension CodingUserInfoKey {
    static let fusionLanguageServiceRequest = CodingUserInfoKey(rawValue: "fusionLanguageServiceRequest")!
}

private struct ResponseFieldKey: CodingKey, Hashable {
    let stringValue: String
    let intValue: Int? = nil

    init?(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        return nil
    }
}

private struct CompletionWire: Decodable {
    let label: String
    let insertText: String
    let replaceOffset: Int
    let replaceLength: Int
    let placeholders: [PlaceholderWire]

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: ResponseFieldKey.self)
        try validateNestedKeys(container, expected: ["label", "insertText", "replaceOffset", "replaceLength", "placeholders"])
        label = try container.decode(String.self, forKey: ResponseFieldKey(stringValue: "label")!)
        insertText = try container.decode(String.self, forKey: ResponseFieldKey(stringValue: "insertText")!)
        replaceOffset = try container.decode(Int.self, forKey: ResponseFieldKey(stringValue: "replaceOffset")!)
        replaceLength = try container.decode(Int.self, forKey: ResponseFieldKey(stringValue: "replaceLength")!)
        var spans = try container.nestedUnkeyedContainer(forKey: ResponseFieldKey(stringValue: "placeholders")!)
        var values: [PlaceholderWire] = []
        while !spans.isAtEnd {
            guard values.count < FusionLanguageServiceResponse.maximumPlaceholders else {
                throw DecodingError.dataCorrupted(.init(codingPath: container.codingPath, debugDescription: "Completion contains too many placeholders."))
            }
            values.append(try spans.decode(PlaceholderWire.self))
        }
        placeholders = values
    }
}

private struct PlaceholderWire: Decodable {
    let offset: Int
    let length: Int

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: ResponseFieldKey.self)
        try validateNestedKeys(container, expected: ["offset", "length"])
        offset = try container.decode(Int.self, forKey: ResponseFieldKey(stringValue: "offset")!)
        length = try container.decode(Int.self, forKey: ResponseFieldKey(stringValue: "length")!)
    }
}

private struct DiagnosticWire: Decodable {
    let message: String
    let severity: FusionLanguageServiceResponse.Severity
    let offset: Int
    let length: Int

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: ResponseFieldKey.self)
        try validateNestedKeys(container, expected: ["message", "severity", "offset", "length"])
        message = try container.decode(String.self, forKey: ResponseFieldKey(stringValue: "message")!)
        severity = try container.decode(FusionLanguageServiceResponse.Severity.self, forKey: ResponseFieldKey(stringValue: "severity")!)
        offset = try container.decode(Int.self, forKey: ResponseFieldKey(stringValue: "offset")!)
        length = try container.decode(Int.self, forKey: ResponseFieldKey(stringValue: "length")!)
    }
}

private func validateNestedKeys(_ container: KeyedDecodingContainer<ResponseFieldKey>, expected: Set<String>) throws {
    guard Set(container.allKeys.map(\.stringValue)) == expected else {
        throw DecodingError.dataCorrupted(.init(codingPath: container.codingPath, debugDescription: "Nested response keys do not match the schema."))
    }
}

import Foundation

/// A closed, syntax-only request accepted by the local language-service helper.
///
/// Foundation's `JSONDecoder` does not retain duplicate JSON-key information.
/// This type validates the decoded top-level key set, but does not claim to
/// reject duplicate keys that Foundation has already collapsed.
public struct FusionLanguageServiceRequest: Decodable, Sendable {
    public static let protocolVersion = 1
    public static let maximumFrameBytes = 16 * 1024 * 1024
    public static let maximumTextUTF8Bytes = 2 * 1024 * 1024
    public static let maximumRelativePathUTF8Bytes = 4 * 1024

    public enum Method: String, Decodable, Sendable, Equatable {
        case initialize
        case shutdown
        case open
        case change
        case completion
        case diagnostics
        case close
        case cancel
    }

    public let version: Int
    public let generation: UUID
    public let id: UInt64
    public let method: Method
    public let documentID: UUID?
    public let revision: UInt64?
    public let relativePath: String?
    public let text: String?
    public let offset: Int?
    public let targetID: UInt64?

    public static func decode(_ frame: Data) throws -> Self {
        guard !frame.isEmpty, frame.count <= maximumFrameBytes else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: [],
                debugDescription: "Language-service request frame is outside the allowed size."
            ))
        }
        return try JSONDecoder().decode(Self.self, from: frame)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: FieldKey.self)
        let methodKey = Self.key("method")
        let method = try container.decode(Method.self, forKey: methodKey)
        try Self.validateKeys(container, expected: Self.keys(for: method))

        let version = try container.decode(Int.self, forKey: Self.key("version"))
        guard version == Self.protocolVersion else {
            throw Self.invalid(container, "Unsupported language-service protocol version.")
        }
        let generation = try container.decode(UUID.self, forKey: Self.key("generation"))
        let id = try container.decode(UInt64.self, forKey: Self.key("id"))
        guard id > 0 else {
            throw Self.invalid(container, "Request ID must be positive.")
        }

        var documentID: UUID?
        var revision: UInt64?
        var relativePath: String?
        var text: String?
        var offset: Int?
        var targetID: UInt64?

        switch method {
        case .initialize, .shutdown:
            break

        case .open:
            let path = try container.decode(String.self, forKey: Self.key("relativePath"))
            try Self.validateRelativeSwiftPath(path, container: container)
            let requestText = try container.decode(String.self, forKey: Self.key("text"))
            try Self.validateText(requestText, container: container)
            documentID = try container.decode(UUID.self, forKey: Self.key("documentID"))
            revision = try Self.positiveRevision(container)
            relativePath = path
            text = requestText

        case .change:
            let requestText = try container.decode(String.self, forKey: Self.key("text"))
            try Self.validateText(requestText, container: container)
            documentID = try container.decode(UUID.self, forKey: Self.key("documentID"))
            revision = try Self.positiveRevision(container)
            text = requestText

        case .completion:
            let requestOffset = try container.decode(Int.self, forKey: Self.key("offset"))
            guard (0...Self.maximumTextUTF8Bytes).contains(requestOffset) else {
                throw Self.invalid(container, "Completion offset is outside the allowed range.")
            }
            documentID = try container.decode(UUID.self, forKey: Self.key("documentID"))
            revision = try Self.positiveRevision(container)
            offset = requestOffset

        case .diagnostics, .close:
            documentID = try container.decode(UUID.self, forKey: Self.key("documentID"))
            revision = try Self.positiveRevision(container)

        case .cancel:
            let requestTargetID = try container.decode(UInt64.self, forKey: Self.key("targetID"))
            guard requestTargetID > 0, requestTargetID < id else {
                throw Self.invalid(container, "Cancel target ID must be positive and precede its request ID.")
            }
            targetID = requestTargetID
        }

        self.version = version
        self.generation = generation
        self.id = id
        self.method = method
        self.documentID = documentID
        self.revision = revision
        self.relativePath = relativePath
        self.text = text
        self.offset = offset
        self.targetID = targetID
    }

    private static func positiveRevision(_ container: KeyedDecodingContainer<FieldKey>) throws -> UInt64 {
        let revision = try container.decode(UInt64.self, forKey: key("revision"))
        guard revision > 0 else {
            throw invalid(container, "Document revision must be positive.")
        }
        return revision
    }

    private static func validateText(_ text: String, container: KeyedDecodingContainer<FieldKey>) throws {
        guard text.utf8.count <= maximumTextUTF8Bytes, !text.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw invalid(container, "Document text is outside the allowed bounds.")
        }
    }

    private static func validateRelativeSwiftPath(_ path: String, container: KeyedDecodingContainer<FieldKey>) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty,
              path.utf8.count <= maximumRelativePathUTF8Bytes,
              !path.contains("\0"),
              !path.contains("\\"),
              path.hasSuffix(".swift"),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw invalid(container, "Relative Swift path is invalid.")
        }
    }

    private static func validateKeys(_ container: KeyedDecodingContainer<FieldKey>, expected: Set<String>) throws {
        guard Set(container.allKeys.map(\.stringValue)) == expected else {
            throw invalid(container, "Request keys do not match the method schema.")
        }
    }

    private static func keys(for method: Method) -> Set<String> {
        let common: Set<String> = ["version", "generation", "id", "method"]
        switch method {
        case .initialize, .shutdown:
            return common
        case .open:
            return common.union(["documentID", "revision", "relativePath", "text"])
        case .change:
            return common.union(["documentID", "revision", "text"])
        case .completion:
            return common.union(["documentID", "revision", "offset"])
        case .diagnostics, .close:
            return common.union(["documentID", "revision"])
        case .cancel:
            return common.union(["targetID"])
        }
    }

    private static func key(_ value: String) -> FieldKey {
        FieldKey(stringValue: value)!
    }

    private static func invalid(_ container: KeyedDecodingContainer<FieldKey>, _ message: String) -> DecodingError {
        .dataCorrupted(.init(codingPath: container.codingPath, debugDescription: message))
    }
}

private struct FieldKey: CodingKey, Hashable {
    let stringValue: String
    let intValue: Int? = nil

    init?(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        return nil
    }
}

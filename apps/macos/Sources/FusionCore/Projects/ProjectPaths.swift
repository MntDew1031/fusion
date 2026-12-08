import Foundation

/// Exact filesystem bytes are identity; display text must never become an operation path.
public struct ProjectRawName: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let bytes: Data
    public var description: String { "ProjectRawName([redacted])" }
    public var debugDescription: String { description }

    public init(bytes: Data) throws {
        guard !bytes.isEmpty, !bytes.contains(0), !bytes.contains(47),
              bytes != Data([46]), bytes != Data([46, 46]) else { throw ProjectError.invalidName }
        guard bytes.count <= ProjectLimits.maximumNameBytes else { throw ProjectError.nameByteLimit }
        self.bytes = bytes.withUnsafeBytes { Data($0) }
    }

    public var displayName: String {
        String(decoding: bytes, as: UTF8.self).unicodeScalars.map { scalar in
            if scalar.value == 92 { return "\\\\" }
            if scalar.value < 32 || (127...159).contains(scalar.value) {
                return String(format: "\\x%02X", scalar.value)
            }
            if scalar.properties.generalCategory == .format {
                return "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            }
            return String(scalar)
        }.joined()
    }

    public var isHidden: Bool { bytes.first == 46 }
    public var isExcludedDirectoryName: Bool {
        Self.excludedNames.contains(bytes)
    }
    private static let excludedNames = Set(["node_modules", ".git", ".build", "dist", "vendor"].map { Data($0.utf8) })
}

/// A validated component sequence, never an absolute path or a filesystem authority.
public struct ProjectRelativePath: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let components: [ProjectRawName]
    public var description: String { "ProjectRelativePath(components: \(components.count))" }
    public var debugDescription: String { description }
    public static let root = Self(validated: [])

    public init(components: [ProjectRawName]) throws {
        guard components.count <= ProjectLimits.maximumPathDepth else { throw ProjectError.pathDepthLimit }
        guard components.reduce(0, { $0 + $1.bytes.count }) <= ProjectLimits.maximumRelativePathBytes else {
            throw ProjectError.pathByteLimit
        }
        self.components = components
    }

    private init(validated components: [ProjectRawName]) { self.components = components }
    public var rawByteCount: Int { components.reduce(0) { $0 + $1.bytes.count } }
    public var parent: Self? { components.isEmpty ? nil : Self(validated: Array(components.dropLast())) }
    public func appending(_ name: ProjectRawName) throws -> Self { try Self(components: components + [name]) }
}

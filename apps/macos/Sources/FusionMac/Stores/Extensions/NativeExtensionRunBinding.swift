import Foundation
import FusionCore

enum NativeExtensionJSON: Codable, Equatable, Sendable {
    case object([String: Self]), array([Self]), string(String), integer(Int64), number(Double), bool(Bool), null

    init(from decoder: Decoder) throws {
        guard decoder.codingPath.count <= 16 else { throw NativeRuntimeError.malformedResponse }
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let resolved = try? value.decode(Bool.self) { self = .bool(resolved) }
        else if let resolved = try? value.decode(Int64.self) { self = .integer(resolved) }
        else if let resolved = try? value.decode(Double.self) { self = .number(resolved) }
        else if let resolved = try? value.decode(String.self) { self = .string(resolved) }
        else if let resolved = try? value.decode([String: Self].self) { self = .object(resolved) }
        else { self = .array(try value.decode([Self].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .object(let contents): try value.encode(contents)
        case .array(let contents): try value.encode(contents)
        case .string(let contents): try value.encode(contents)
        case .integer(let contents): try value.encode(contents)
        case .number(let contents): try value.encode(contents)
        case .bool(let contents): try value.encode(contents)
        case .null: try value.encodeNil()
        }
    }
}

struct NativeExtensionConfiguration: Encodable, Equatable, Sendable {
    struct Skill: Encodable, Equatable, Sendable {
        let id: UUID
        let name: String
        let description: String
        let instructions: String
    }

    struct Tool: Encodable, Equatable, Sendable {
        let serverId: UUID
        let serverName: String
        let toolName: String
        let description: String
        let inputSchema: [String: NativeExtensionJSON]
    }

    let version = 1
    let grantId: UUID
    let skills: [Skill]
    let tools: [Tool]
}

struct NativeExtensionToolCall: Equatable, Sendable {
    let callID: String
    let grantID: UUID
    let serverID: UUID
    let toolName: String
    let arguments: Data
}

struct NativeExtensionRunBinding: Equatable, Sendable {
    let configuration: NativeExtensionConfiguration
    let execute: @Sendable (NativeExtensionToolCall) async -> NativeWorkspaceToolResult
    let recordDelivery: @Sendable (String) async throws -> Void
    let isCurrent: @MainActor @Sendable () -> Bool

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.configuration == rhs.configuration }

    func tool(for call: NativeExtensionToolCall) -> NativeExtensionConfiguration.Tool? {
        guard call.grantID == configuration.grantId,
              UUID(uuidString: call.callID) != nil, call.arguments.count <= 16_384 else { return nil }
        return configuration.tools.first { $0.serverId == call.serverID && $0.toolName == call.toolName }
    }
}

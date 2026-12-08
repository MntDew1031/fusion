import Foundation

/// Strict validator for one executable-profile-bound native tool-result echo.
/// This establishes no publication or replay fact; the owning ledger consumes
/// the returned event and exact prepared reply under its own run identity.
enum NativeClaudeWorkspaceEcho {
    struct Verified: Sendable {
        let eventUUID: NativeSubscriptionOpaqueID
        let identity: NativeSubscriptionVendorCallIdentity
        let reply: NativeSubscriptionPreparedReply

        fileprivate init(
            eventUUID: NativeSubscriptionOpaqueID,
            identity: NativeSubscriptionVendorCallIdentity,
            reply: NativeSubscriptionPreparedReply
        ) {
            self.eventUUID = eventUUID
            self.identity = identity
            self.reply = reply
        }
    }

    static func decode(
        _ originalJSON: Data,
        sessionID: NativeSubscriptionOpaqueID,
        expectedScope: NativeSubscriptionVendorScope,
        reply: NativeSubscriptionPreparedReply,
        protocolProfile: NativeClaudeProtocolProfile = .pinned2_1_133
    ) throws -> Verified {
        let top = try NativeSubscriptionStrictJSON.objectFields(originalJSON)
        do {
            try requireKeys(top, [
                "type", "message", "parent_tool_use_id", "session_id",
                "uuid", "tool_use_result"
            ] + (protocolProfile.isCandidate ? [] : ["timestamp"]), allowsMetadata: protocolProfile.isCandidate)
            guard case .claude = expectedScope, reply.identity.scope == expectedScope else {
                throw NativeSubscriptionToolError.invalidIdentity
            }
            guard try string(top[key("type")]!) == Data("user".utf8),
                  top[key("parent_tool_use_id")]! == Data("null".utf8),
                  NativeWorkspaceToolLimits.validID(sessionID.string),
                  try string(top[key("session_id")]!) == sessionID.bytes else {
                throw NativeSubscriptionToolError.invalidIdentity
            }

            let eventBytes = try string(top[key("uuid")]!)
            let eventString = String(decoding: eventBytes, as: UTF8.self)
            guard NativeWorkspaceToolLimits.validID(eventString) else {
                throw NativeSubscriptionToolError.invalidIdentity
            }
            let eventUUID = try NativeSubscriptionOpaqueID(eventString)
            let timestamp = try protocolProfile.isCandidate ? Data("metadata".utf8) : string(top[key("timestamp")]!)
            guard (1...256).contains(timestamp.count),
                  !String(decoding: timestamp, as: UTF8.self).unicodeScalars.contains(where: {
                      CharacterSet.controlCharacters.contains($0)
                  }) else {
                throw NativeSubscriptionToolError.invalidJSON
            }

            let message = try NativeSubscriptionStrictJSON.objectFields(top[key("message")]!)
            try requireKeys(message, ["role", "content"], allowsMetadata: protocolProfile.isCandidate)
            guard try string(message[key("role")]!) == Data("user".utf8) else {
                throw NativeSubscriptionToolError.invalidJSON
            }
            let decoder = JSONDecoder()
            decoder.userInfo[Self.additiveMetadataKey] = protocolProfile.isCandidate
            let results = try decoder.decode([ToolResult].self, from: message[key("content")]!)
            guard results.count == 1 else { throw NativeSubscriptionToolError.invalidResult }
            let result = results[0]
            guard result.typeUTF8 == Data("tool_result".utf8),
                  result.toolUseIDUTF8 == reply.identity.call.bytes else {
                throw NativeSubscriptionToolError.invalidIdentity
            }
            let topResult = try decoder.decode(EchoContent.self, from: top[key("tool_use_result")]!)
            if reply.projection.nativeSuccess {
                try validateSuccess(result, top: topResult, expected: reply.projection.textBlocks)
            } else {
                try validateFailure(result, top: topResult, expected: reply.projection.textBlocks)
            }
            return Verified(eventUUID: eventUUID, identity: reply.identity, reply: reply)
        } catch let error as NativeSubscriptionToolError {
            throw error
        } catch {
            throw NativeSubscriptionToolError.invalidJSON
        }
    }

    private static func validateSuccess(
        _ result: ToolResult,
        top: EchoContent,
        expected: [String]
    ) throws {
        guard result.keys == ["type", "content", "tool_use_id"],
              result.isError == nil,
              case .blocks(let nested) = result.content,
              case .blocks(let repeated) = top,
              equal(nested, expected), equal(repeated, expected) else {
            throw NativeSubscriptionToolError.invalidResult
        }
    }

    private static func validateFailure(
        _ result: ToolResult,
        top: EchoContent,
        expected: [String]
    ) throws {
        guard expected.count == 1,
              result.keys == ["type", "content", "is_error", "tool_use_id"],
              result.isError == true,
              case .string(let nested) = result.content,
              nested == Data(expected[0].utf8),
              case .string(let repeated) = top else {
            throw NativeSubscriptionToolError.invalidResult
        }
        var prefixed = Data("Error: ".utf8)
        prefixed.append(contentsOf: expected[0].utf8)
        guard repeated == prefixed else { throw NativeSubscriptionToolError.invalidResult }
    }

    private static func equal(_ actual: [Data], _ expected: [String]) -> Bool {
        actual.count == expected.count && zip(actual, expected).allSatisfy { pair in
            pair.0 == Data(pair.1.utf8)
        }
    }

    private static func key(_ value: String) -> Data { Data(value.utf8) }

    private static func string(_ data: Data) throws -> Data {
        do { return Data(try JSONDecoder().decode(String.self, from: data).utf8) }
        catch { throw NativeSubscriptionToolError.invalidJSON }
    }

    private static let additiveMetadataKey = CodingUserInfoKey(rawValue: "fusion-additive-metadata")!

    private static func requireKeys(_ fields: [Data: Data], _ expected: [String], allowsMetadata: Bool = false) throws {
        guard allowsMetadata ? Set(expected.map(key)).isSubset(of: Set(fields.keys)) : Set(fields.keys) == Set(expected.map(key)) else {
            throw NativeSubscriptionToolError.invalidJSON
        }
    }

    private struct WireKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    private enum EchoContent: Decodable {
        case string(Data)
        case blocks([Data])

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let text = try? value.decode(String.self) {
                self = .string(Data(text.utf8))
                return
            }
            self = .blocks(try value.decode([TextBlock].self).map(\.textUTF8))
        }
    }

    private struct ToolResult: Decodable {
        let keys: Set<String>
        let typeUTF8: Data
        let toolUseIDUTF8: Data
        let content: EchoContent
        let isError: Bool?

        init(from decoder: Decoder) throws {
            let raw = try decoder.container(keyedBy: WireKey.self)
            let allowed = Set(["type", "content", "is_error", "tool_use_id"])
            let additive = decoder.userInfo[NativeClaudeWorkspaceEcho.additiveMetadataKey] as? Bool == true
            let consumedKeys = additive ? Set(raw.allKeys.map(\.stringValue)).intersection(allowed) : Set(raw.allKeys.map(\.stringValue))
            keys = consumedKeys
            guard consumedKeys.isSubset(of: allowed),
                  try raw.allKeys.filter({ consumedKeys.contains($0.stringValue) }).allSatisfy({ try !raw.decodeNil(forKey: $0) }) else {
                throw NativeSubscriptionToolError.invalidJSON
            }
            let type = WireKey(stringValue: "type")!
            let toolUse = WireKey(stringValue: "tool_use_id")!
            let contentKey = WireKey(stringValue: "content")!
            typeUTF8 = Data(try raw.decode(String.self, forKey: type).utf8)
            toolUseIDUTF8 = Data(try raw.decode(String.self, forKey: toolUse).utf8)
            content = try raw.decode(EchoContent.self, forKey: contentKey)
            let flag = WireKey(stringValue: "is_error")!
            isError = raw.contains(flag) ? try raw.decode(Bool.self, forKey: flag) : nil
        }
    }

    private struct TextBlock: Decodable {
        let textUTF8: Data

        init(from decoder: Decoder) throws {
            let raw = try decoder.container(keyedBy: WireKey.self)
            let actual = Set(raw.allKeys.map(\.stringValue))
            let required: Set<String> = ["type", "text"]
            let additive = decoder.userInfo[NativeClaudeWorkspaceEcho.additiveMetadataKey] as? Bool == true
            guard additive ? required.isSubset(of: actual) : actual == required else {
                throw NativeSubscriptionToolError.invalidJSON
            }
            let type = WireKey(stringValue: "type")!
            let text = WireKey(stringValue: "text")!
            guard Data(try raw.decode(String.self, forKey: type).utf8) == Data("text".utf8) else {
                throw NativeSubscriptionToolError.invalidJSON
            }
            textUTF8 = Data(try raw.decode(String.self, forKey: text).utf8)
        }
    }
}

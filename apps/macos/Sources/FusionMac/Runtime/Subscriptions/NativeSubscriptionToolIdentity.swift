import Foundation

/// Equality follows decoded UTF-8 bytes, not Swift String canonical equivalence.
struct NativeSubscriptionOpaqueID: Hashable, Sendable {
    let bytes: Data
    var string: String { String(decoding: bytes, as: UTF8.self) }
    init(_ value: String) throws {
        guard !value.isEmpty, value.utf8.count <= 256,
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw NativeSubscriptionToolError.invalidIdentity
        }
        bytes = Data(value.utf8)
    }
}

enum NativeSubscriptionRPCID: Hashable, Sendable {
    case integer(Int64), string(NativeSubscriptionOpaqueID)
}

enum NativeSubscriptionVendorScope: Hashable, Sendable {
    case codex(session: UUID, thread: NativeSubscriptionOpaqueID, turn: NativeSubscriptionOpaqueID)
    case claude(session: UUID)
}

struct NativeSubscriptionVendorCallIdentity: Hashable, Sendable {
    let scope: NativeSubscriptionVendorScope
    let rpc: NativeSubscriptionRPCID
    let call: NativeSubscriptionOpaqueID
    /// Claude message / outer control identity. Codex uses nil.
    let message: NativeSubscriptionOpaqueID?
    let outerControl: NativeSubscriptionOpaqueID?
}

enum NativeSubscriptionToolError: Error, Equatable {
    case invalidIdentity, invalidJSON, unsupported, stale, busy, replay, limit, invalidResult, invalidPhase, terminal, transfer
}

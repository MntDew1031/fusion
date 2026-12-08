import Foundation

/// Replay is addressed in raw PTY bytes, before UTF-8 decoding or rendering.
struct NativeSSHPTYCursor {
    enum Failure: LocalizedError {
        case invalidFrame, sequence, rootChanged
        var errorDescription: String? {
            switch self {
            case .rootChanged: "The reviewed remote project root changed. No command was sent. Select the folder again."
            case .invalidFrame, .sequence: "The remote terminal response was invalid."
            }
        }
    }
    enum Update: Equatable {
        case ready(String), output(Data), gap, exited, closed, sessions([String])
    }

    private struct Event: Decodable {
        let type: String
        var id: String?
        var offset: UInt64?
        var data: String?
        struct Session: Decodable { let id: String }
        var sessions: [Session]?
    }

    private(set) var id: String?
    private(set) var offset: UInt64 = 0
    private var isReady = false

    init(id: String? = nil) { self.id = id }

    mutating func beginAttachment() { isReady = false }

    static func validID(_ value: String) -> Bool { isHex(value, count: 32) }
    static func validSecret(_ value: String) -> Bool { isHex(value, count: 64) }

    private static func isHex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func request(_ opcode: UInt8, id: UInt32, fields: [String: Any]) throws -> Data {
        var be = id.bigEndian
        var payload = Data([opcode])
        withUnsafeBytes(of: &be) { payload.append(contentsOf: $0) }
        payload.append(try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]))
        guard (1...3).contains(opcode), id > 0, payload.count <= 65_536 else { throw Failure.invalidFrame }
        return payload
    }

    mutating func consume(_ payload: Data) throws -> Update {
        if payload.count > 5, payload[0] == 7, Data(payload[1..<5]) == Data([0, 0, 0, 1]),
           let response = try? JSONSerialization.jsonObject(with: payload.dropFirst(5)) as? [String: Any],
           response["type"] as? String == "refused", response["reason"] as? String != nil {
            throw Failure.rootChanged
        }
        guard payload.count > 5, payload.count <= 65_536,
              payload.prefix(5) == Data([0, 0, 0, 0, 1]) else { throw Failure.invalidFrame }
        let event = try JSONDecoder().decode(Event.self, from: payload.dropFirst(5))
        switch event.type {
        case "ready":
            guard !isReady, let new = event.id, Self.validID(new), id == nil || id == new,
                  event.offset == offset else { throw Failure.sequence }
            id = new
            isReady = true
            return .ready(new)
        case "gap":
            guard isReady, let start = event.offset, start > offset else { throw Failure.sequence }
            offset = start
            return .gap
        case "data":
            guard isReady, let start = event.offset, start <= offset, let encoded = event.data,
                  let data = Data(base64Encoded: encoded), (1...32_768).contains(data.count) else {
                throw Failure.sequence
            }
            let (end, overflow) = start.addingReportingOverflow(UInt64(data.count))
            guard !overflow else { throw Failure.sequence }
            if end <= offset { return .output(Data()) }
            let newBytes = Data(data.dropFirst(Int(offset - start)))
            offset = end
            return .output(newBytes)
        case "exit":
            guard let sessionID = event.id, Self.validID(sessionID), id == nil || id == sessionID else { throw Failure.sequence }
            if !isReady { return .closed }
            guard event.offset == offset else { throw Failure.sequence }
            isReady = false
            return .exited
        case "sessions":
            guard !isReady, let sessions = event.sessions, sessions.count <= 128,
                  sessions.allSatisfy({ Self.validID($0.id) }),
                  Set(sessions.map(\.id)).count == sessions.count else { throw Failure.invalidFrame }
            return .sessions(sessions.map(\.id))
        default:
            throw Failure.invalidFrame
        }
    }
}

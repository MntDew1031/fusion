import Foundation

/// Fixed parser locations, never vendor output. These describe malformed text
/// responses without reclassifying them as account/capability violations.
enum NativeClaudeMalformedDiagnostic: String, Equatable, Sendable, CaseIterable {
    case emptyFrame = "empty-frame"
    case jsonStructure = "json-structure"
    case objectShape = "object-shape"
    case eventType = "event-type"
    case streamEnvelope = "stream-envelope"
    case eventLimit = "event-limit"
    case eventReplay = "event-replay"
    case streamEvent = "stream-event"
    case messageStart = "message-start"
    case textBlock = "text-block"
    case deltaEnvelope = "delta-envelope"
    case textDelta = "text-delta"
    case blockStop = "block-stop"
    case messageDelta = "message-delta"
    case messageStop = "message-stop"

    var message: String {
        "Fusion could not read Claude's response [claude-response-\(rawValue)]."
    }
}

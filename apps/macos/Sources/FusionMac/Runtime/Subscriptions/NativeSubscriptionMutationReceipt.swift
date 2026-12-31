import CoreFoundation
import CryptoKit
import Foundation

/// Validates the existing native writer's success receipt without rewriting it.
/// Edit/move content verification belongs to that writer: their full source bytes
/// are deliberately absent from the model call and cannot be reconstructed here.
enum NativeSubscriptionMutationReceipt {
    enum RecordedPathMutation {
        case move(destination: String)
        case trash
    }

    /// Saved review metadata can identify the approved destination. Older or
    /// automatically approved results carry it only in the validated receipt.
    static func recordedPathMutation(_ data: Data, toolName: String, path: String,
                                     reviewedDestination: String?) throws -> RecordedPathMutation {
        let (object, _) = try verifiedObject(data, path: path)
        switch toolName {
        case "movePath":
            guard let destination = object["destination"] as? String else { throw NativeSubscriptionToolError.invalidResult }
            try validatePathChange(object, moving: true, destination: reviewedDestination ?? destination)
            return .move(destination: destination)
        case "trashPath":
            try validateTrash(object)
            return .trash
        default: throw NativeSubscriptionToolError.unsupported
        }
    }

    static func validate(_ data: Data, call: NativeWorkspaceToolCall,
                         selected: NativeAgentSelectedMutationReceipt? = nil) throws {
        let (object, uuid) = try verifiedObject(data, path: call.arguments.path)
        switch call.toolName {
        case "createFile", "replaceFile", "editFile":
            let standard: Set<String> = ["path", "byteCount", "sha256", "recoveryPath", "status"]
            guard Set(object.keys) == (selected == nil ? standard : standard.union(["selectedHunkCount", "message"])),
                  exact(object["status"], "written-and-verified") else { throw NativeSubscriptionToolError.invalidResult }
            let size = try integer(object["byteCount"], maximum: UInt64(NativeWorkspaceToolLimits.maximumTextBytes))
            let hash = try sha256(object["sha256"])
            if let selected {
                guard call.toolName != "createFile", selected.reviewID == uuid,
                      exact(selected.callID, call.callID), exact(selected.grantID, call.grantID),
                      exact(selected.path, call.arguments.path), UInt64(selected.byteCount) == size,
                      exact(hash, selected.sha256), selected.count > 0, selected.count < selected.selection.total,
                      exact(object["message"], selected.selection.message),
                      try integer(object["selectedHunkCount"], maximum: 2048) == UInt64(selected.count)
                else { throw NativeSubscriptionToolError.invalidResult }
            } else if call.toolName != "editFile" {
                guard let text = call.arguments.text else { throw NativeSubscriptionToolError.invalidResult }
                let bytes = Data(text.utf8)
                guard UInt64(bytes.count) == size, exact(hash, digest(bytes)) else { throw NativeSubscriptionToolError.invalidResult }
            }
        case "createDirectory", "movePath":
            guard selected == nil else { throw NativeSubscriptionToolError.invalidResult }
            try validatePathChange(object, moving: call.toolName == "movePath", destination: call.arguments.destination)
        case "trashPath":
            guard selected == nil else { throw NativeSubscriptionToolError.invalidResult }
            try validateTrash(object)
        default: throw NativeSubscriptionToolError.unsupported
        }
    }

    private static func verifiedObject(_ data: Data, path: String) throws -> ([String: Any], UUID) {
        try NativeSubscriptionStrictJSON.validate(data, maximumBytes: NativeWorkspaceToolLimits.maximumResultBytes)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              exact(object["path"], path),
              let recovery = object["recoveryPath"] as? String,
              recovery.hasPrefix(".fusion-agent-recovery-") else { throw NativeSubscriptionToolError.invalidResult }
        let archivePrefix = AgentWorkspaceRoot.recoveryArchiveName + "/"
        let journal = recovery.hasPrefix(archivePrefix) ? String(recovery.dropFirst(archivePrefix.count)) : recovery
        guard journal.hasPrefix(".fusion-agent-recovery-") else { throw NativeSubscriptionToolError.invalidResult }
        let identifier = String(journal.dropFirst(".fusion-agent-recovery-".count))
        guard let uuid = UUID(uuidString: identifier), identifier == uuid.uuidString.lowercased() else {
            throw NativeSubscriptionToolError.invalidResult
        }
        return (object, uuid)
    }

    private static func validatePathChange(_ object: [String: Any], moving: Bool, destination: String?) throws {
        let keys: Set<String> = moving
            ? ["operation", "path", "destination", "byteCount", "sha256", "identity", "recoveryPath", "status"]
            : ["operation", "path", "identity", "recoveryPath", "status"]
        guard Set(object.keys) == keys, exact(object["status"], "verified"),
              exact(object["operation"], moving ? "moveFile" : "createDirectory") else { throw NativeSubscriptionToolError.invalidResult }
        if moving {
            guard let destination, exact(object["destination"], destination) else { throw NativeSubscriptionToolError.invalidResult }
            _ = try integer(object["byteCount"], maximum: UInt64(NativeWorkspaceToolLimits.maximumTextBytes))
            _ = try sha256(object["sha256"])
        }
        try identity(object["identity"], directory: !moving)
    }

    private static func validateTrash(_ object: [String: Any]) throws {
        guard Set(object.keys) == ["operation", "path", "fileCount", "directoryCount", "byteCount", "recoveryPath", "status"],
              exact(object["operation"], "trashPath"), exact(object["status"], "verified") else {
            throw NativeSubscriptionToolError.invalidResult
        }
        let files = try integer(object["fileCount"], maximum: 128)
        let folders = try integer(object["directoryCount"], maximum: 128)
        _ = try integer(object["byteCount"], maximum: 4_194_304)
        guard (1...128).contains(files + folders) else { throw NativeSubscriptionToolError.invalidResult }
    }

    private static func identity(_ value: Any?, directory: Bool) throws {
        guard let object = value as? [String: Any],
              Set(object.keys) == ["device", "inode", "kind", "mode", "owner", "group"],
              exact(object["kind"], directory ? "directory" : "file"),
              let device = object["device"] as? String, let deviceValue = Int32(device), device == String(deviceValue),
              let inode = object["inode"] as? String, let inodeValue = UInt64(inode), inodeValue > 0, inode == String(inodeValue)
        else { throw NativeSubscriptionToolError.invalidResult }
        let mode = try integer(object["mode"], maximum: UInt64(UInt16.max))
        guard mode & 0o170000 == (directory ? 0o040000 : 0o100000), mode & 0o7000 == 0 else {
            throw NativeSubscriptionToolError.invalidResult
        }
        _ = try integer(object["owner"], maximum: UInt64(UInt32.max))
        _ = try integer(object["group"], maximum: UInt64(UInt32.max))
    }

    private static func integer(_ value: Any?, maximum: UInt64) throws -> UInt64 {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: number.objCType)),
              let result = UInt64(number.stringValue), result <= maximum else { throw NativeSubscriptionToolError.invalidResult }
        return result
    }

    private static func sha256(_ value: Any?) throws -> String {
        guard let value = value as? String, value.utf8.count == 64,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw NativeSubscriptionToolError.invalidResult }
        return value
    }

    private static func exact(_ value: Any?, _ expected: String) -> Bool {
        guard let value = value as? String else { return false }
        return Data(value.utf8) == Data(expected.utf8)
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

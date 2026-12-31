import CoreFoundation
import Foundation

/// Checks native command evidence, including failure receipts. This never
/// derives execution authority from vendor text or from a receipt's own flags.
enum NativeSubscriptionCommandReceipt {
    static func validate(result: NativeWorkspaceToolResult, call: NativeWorkspaceToolCall,
                         commandExecuted: Bool = false,
                         declaredCommandID: String? = nil) throws {
        guard call.toolName == "runCommand" else { throw NativeSubscriptionToolError.unsupported }
        if let declaredCommandID {
            try call.arguments.validateDeclaredCommand(id: declaredCommandID)
        } else {
            try call.arguments.validate(tool: call.toolName)
        }
        if result.nativeRemovalPath != nil {
            guard declaredCommandID == nil else { throw NativeSubscriptionToolError.invalidResult }
            try result.validateNativeRemoval(for: call, commandExecuted: commandExecuted)
            return
        }
        let source = Data(result.output.utf8)
        let first = result.output.first { !$0.isWhitespace }
        let structured = first == "{" || first == "["
        if !result.success, !commandExecuted, !structured {
            guard source.count <= NativeWorkspaceToolLimits.maximumFailureResultBytes, !result.output.contains("\0") else {
                throw NativeSubscriptionToolError.limit
            }
            return // Native pre-execution review/lease denial; no launch claim.
        }
        guard source.count <= 524288 else { throw NativeSubscriptionToolError.limit }
        try NativeSubscriptionStrictJSON.validate(source, maximumBytes: 524288)
        guard let object = try JSONSerialization.jsonObject(with: source) as? [String: Any] else { throw NativeSubscriptionToolError.invalidResult }
        let required: Set<String> = ["status", "output", "truncated", "timedOut", "cancelled", "launched", "cleanupIncomplete", "workspaceChanged", "message"]
        let externalKeys: Set<String> = ["capabilityLimits", "executionKind", "externalEffect", "resourceName"]
        guard required.isSubset(of: Set(object.keys)), Set(object.keys).isSubset(of: required.union(["exitCode", "terminationSignal"]).union(externalKeys)),
              !object.values.contains(where: { $0 is NSNull }),
              let status = object["status"] as? String,
              ["completed", "notLaunched", "cancelled", "timedOut", "outputLimit", "workspaceChanged", "supervisionFailed", "cleanupIncomplete"].contains(status),
              let output = object["output"] as? String, output.utf8.count <= 196608,
              let message = object["message"] as? String, message.utf8.count <= 4096 else { throw NativeSubscriptionToolError.invalidResult }
        let truncated = try boolean(object["truncated"]), timedOut = try boolean(object["timedOut"])
        let cancelled = try boolean(object["cancelled"]), launched = try boolean(object["launched"])
        let cleanup = try boolean(object["cleanupIncomplete"]), changed = try boolean(object["workspaceChanged"])
        let exit = try object["exitCode"].map { try integer($0, range: 0...255) }
        let signal = try object["terminationSignal"].map { try integer($0, range: 1...128) }
        let executionKind = object["executionKind"] as? String
        let externalEffect = object["externalEffect"] as? String
        let resourceName = object["resourceName"] as? String
        if executionKind == "externalDocker" {
            guard object["capabilityLimits"] == nil,
                  ["absent", "present", "unknown"].contains(externalEffect),
                  (externalEffect == "present") == (resourceName != nil),
                  (resourceName?.utf8.count ?? 0) <= 128 else { throw NativeSubscriptionToolError.invalidResult }
        } else {
            guard executionKind == nil, externalEffect == nil, resourceName == nil else {
                throw NativeSubscriptionToolError.invalidResult
            }
        }
        guard exit == nil || signal == nil, !launched || commandExecuted,
              result.success == (status == "completed" && exit == 0 && !truncated && !timedOut && !cancelled && !cleanup && !changed) else { throw NativeSubscriptionToolError.invalidResult }
        if !launched {
            guard status == "notLaunched", output.isEmpty, exit == nil, signal == nil,
                  !truncated, !timedOut, !cancelled, !cleanup, !changed else { throw NativeSubscriptionToolError.invalidResult }
        } else {
            guard status != "notLaunched", cleanup == (status == "cleanupIncomplete") else { throw NativeSubscriptionToolError.invalidResult }
            // Other reasons can coexist: a timed-out process may also be
            // cancelled during cleanup. Validate the selected reason without
            // inventing mutually exclusive flags that the native worker lacks.
            if status == "cancelled", !cancelled { throw NativeSubscriptionToolError.invalidResult }
            if status == "timedOut", !timedOut { throw NativeSubscriptionToolError.invalidResult }
            if status == "outputLimit", !truncated { throw NativeSubscriptionToolError.invalidResult }
            if status == "workspaceChanged", !changed { throw NativeSubscriptionToolError.invalidResult }
            if status == "completed" {
                guard exit != nil || signal != nil, !truncated, !timedOut, !cancelled, !changed else { throw NativeSubscriptionToolError.invalidResult }
            }
        }
    }

    private static func boolean(_ value: Any?) throws -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { throw NativeSubscriptionToolError.invalidResult }
        return number.boolValue
    }
    private static func integer(_ value: Any, range: ClosedRange<Int>) throws -> Int {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: number.objCType)),
              let integer = Int(number.stringValue), range.contains(integer) else { throw NativeSubscriptionToolError.invalidResult }
        return integer
    }
}

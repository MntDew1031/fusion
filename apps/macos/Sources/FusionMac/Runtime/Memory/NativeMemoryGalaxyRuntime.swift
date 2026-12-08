import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import FusionCore

/// Dedicated provider-free client; no root path or filesystem grant crosses this boundary.
protocol NativeMemoryGalaxyBuilding: Sendable {
    func build(_ input: MemoryGalaxySnapshotV2, operation: NativeMemoryGalaxyOperation) async throws -> Data
}

struct NativeMemoryGalaxyRuntime: NativeMemoryGalaxyBuilding {
    let locator: any NativeRuntimeExecutableLocating
    init(locator: any NativeRuntimeExecutableLocating = BundledNativeRuntimeExecutableLocator()) { self.locator = locator }

    func build(_ input: MemoryGalaxySnapshotV2, operation: NativeMemoryGalaxyOperation) async throws -> Data {
        try operation.check()
        let bytes = try input.encoded(), location = try locator.locate()
        guard let cwd = location.currentDirectoryURL else { throw NativeMemoryGalaxyError.unavailable }
        let descriptor = Darwin.open(cwd.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw NativeMemoryGalaxyError.unavailable }
        defer { Darwin.close(descriptor) }
        var secret = try NativeRuntimeWireCodec.makeBootstrapSecret()
        defer { secret.resetBytes(in: 0..<secret.count) }
        let admission = NativeOwnedDuplexProcess.Admission(deadline: operation.deadline)
        operation.attachAdmission(admission)
        try operation.check()
        let process = try NativeOwnedDuplexProcess.launch(executable: location.executableURL,
            arguments: location.arguments + ["--memory-galaxy-service"], cwdDescriptor: descriptor,
            environment: [NativeRuntimeProtocolV3.bootstrapSecretEnvironment: NativeRuntimeWireCodec.base64URL(secret)],
            lifetime: Lifetime(), admission: admission,
            limits: .init(queuedFrames: 2, queuedBytes: 1_048_576, stderrBytes: 1024,
                          maximumPayloadBytes: 262_144, maximumSendPayloadBytes: 65_536))
        operation.attach(process)
        defer { process.cancel() }
        return try await withTaskCancellationHandler {
            let challengeBytes = try await receive(process, operation: operation)
            try exact(challengeBytes, keys: ["protocol", "version", "type", "algorithm", "childNonce"])
            let challenge = try NativeRuntimeWireCodec.decodeChallenge(challengeBytes)
            let authID = UUID().uuidString.lowercased()
            let auth = try NativeRuntimeWireCodec.authentication(bootstrapSecret: secret, requestID: authID, childNonce: challenge.childNonce)
            secret.resetBytes(in: 0..<secret.count)
            try process.send(Self.binaryPayload(try NativeRuntimeWireCodec.authenticate(requestID: authID, material: auth)))
            var inbound = 1, outbound = 1
            func response() async throws -> [String: Any] {
                let frame = try await receive(process, operation: operation)
                try exact(frame, keys: ["protocol", "version", "type", "sessionId", "sequence", "payload", "mac"])
                let payload = try NativeRuntimeWireCodec.authenticatedResponsePayload(frame, sessionKey: auth.sessionKey,
                    expectedSessionID: auth.sessionID, expectedSequence: inbound)
                inbound += 1
                return try object(payload)
            }
            let ready = try await response()
            try Self.validateReady(ready, authenticationID: authID, sessionID: auth.sessionID)
            func exchange(_ type: String, fields: [String: Any] = [:]) async throws -> [String: Any] {
                try operation.check()
                let requestID = UUID().uuidString.lowercased()
                var body: [String: Any] = ["type": type, "requestId": requestID, "operationId": input.snapshotId, "version": 2]
                for (key, value) in fields { body[key] = value }
                let payload = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
                let frame = try NativeRuntimeWireCodec.authenticatedRequest(payload: payload, sessionKey: auth.sessionKey,
                    sessionID: auth.sessionID, sequence: outbound)
                outbound += 1
                try process.send(Self.binaryPayload(frame))
                let reply = try await response()
                guard reply["requestId"] as? String == requestID, reply["operationId"] as? String == input.snapshotId,
                      integer(reply["version"]) == 2 else { throw NativeMemoryGalaxyError.invalidSnapshot }
                if reply["type"] as? String == "memory-galaxy-failure" {
                    try keys(reply, ["type", "requestId", "operationId", "version", "code"])
                    guard let code = reply["code"] as? String,
                          ["invalidSnapshot", "tooLarge", "cancelled", "deadline", "unavailable"].contains(code),
                          let error = NativeMemoryGalaxyError(rawValue: code) else { throw NativeMemoryGalaxyError.invalidSnapshot }
                    throw error
                }
                return reply
            }
            let chunks = (bytes.count + 32_767) / 32_768
            let begin = try await exchange("memory-galaxy-begin", fields: ["byteLength": bytes.count, "sha256": Self.hash(bytes), "chunkCount": chunks])
            try Self.ack(begin, nextIndex: 0)
            for index in 0..<chunks {
                let lower = index * 32_768, upper = min(bytes.count, lower + 32_768)
                let reply = try await exchange("memory-galaxy-chunk", fields: ["index": index, "data": bytes.subdata(in: lower..<upper).base64EncodedString()])
                try Self.ack(reply, nextIndex: index + 1)
            }
            let built = try await exchange("memory-galaxy-build")
            try keys(built, ["type", "requestId", "operationId", "version", "byteLength", "sha256", "chunkCount"])
            guard built["type"] as? String == "memory-galaxy-ready", let length = integer(built["byteLength"]),
                  (1...67_108_864).contains(length), let count = integer(built["chunkCount"]),
                  count == (length + 98_303) / 98_304, (1...683).contains(count),
                  let digest = built["sha256"] as? String, digest.count == 64,
                  digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw NativeMemoryGalaxyError.invalidSnapshot }
            var result = Data()
            for index in 0..<count {
                let reply = try await exchange("memory-galaxy-read", fields: ["index": index])
                try keys(reply, ["type", "requestId", "operationId", "version", "index", "data", "last"])
                guard reply["type"] as? String == "memory-galaxy-data", integer(reply["index"]) == index,
                      boolean(reply["last"]) == (index == count - 1), let encoded = reply["data"] as? String,
                      let data = Data(base64Encoded: encoded), data.base64EncodedString() == encoded,
                      data.count == min(98_304, length - result.count) else { throw NativeMemoryGalaxyError.invalidSnapshot }
                result.append(data)
            }
            guard result.count == length, Self.hash(result) == digest else { throw NativeMemoryGalaxyError.invalidSnapshot }
            try StrictLocalJSONDocument.validate(result)
            let released = try await exchange("memory-galaxy-release")
            try keys(released, ["type", "requestId", "operationId", "version"])
            guard released["type"] as? String == "memory-galaxy-released" else { throw NativeMemoryGalaxyError.invalidSnapshot }
            process.cancel()
            let cleanupDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while process.snapshot.cleanup != .settled && ContinuousClock.now < cleanupDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard process.snapshot.cleanup == .settled else { throw NativeMemoryGalaxyError.unavailable }
            try operation.check()
            return result
        } onCancel: { operation.cancel() }
    }

    static func binaryPayload(_ encodedLine: Data) throws -> Data {
        guard encodedLine.last == 10 else { throw NativeMemoryGalaxyError.invalidSnapshot }
        let bytes = Data(encodedLine.dropLast())
        guard !bytes.isEmpty, bytes.count <= 65_536 else { throw NativeMemoryGalaxyError.tooLarge }
        return bytes
    }

    static func hash(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }

    static func validateReady(_ value: [String: Any], authenticationID: String, sessionID: String) throws {
        try keys(value, ["type", "requestId", "sessionId", "capabilities", "limits"])
        guard value["type"] as? String == "ready", value["requestId"] as? String == authenticationID,
              value["sessionId"] as? String == sessionID, let caps = value["capabilities"] as? [String: Any],
              let limits = value["limits"] as? [String: Any] else { throw NativeMemoryGalaxyError.unsupportedRuntime }
        try keys(caps, ["generate", "cancel", "tools", "filesystem", "memoryGalaxy"])
        guard boolean(caps["generate"]) == false, boolean(caps["cancel"]) == true,
              boolean(caps["tools"]) == false, boolean(caps["filesystem"]) == false,
              let galaxy = caps["memoryGalaxy"] as? [String: Any] else { throw NativeMemoryGalaxyError.unsupportedRuntime }
        try keys(galaxy, ["version"])
        guard integer(galaxy["version"]) == 2 else { throw NativeMemoryGalaxyError.unsupportedRuntime }
        let expected = ["requestFrameBytes": 65_536, "responseFrameBytes": 262_144, "inputBytes": 134_217_728,
            "outputBytes": 67_108_864, "inputChunkBytes": 32_768, "outputChunkBytes": 98_304,
            "inputChunks": 4_096, "outputChunks": 683, "deadlineMs": 120_000]
        try keys(limits, Set(expected.keys))
        guard expected.allSatisfy({ integer(limits[$0.key]) == $0.value }) else { throw NativeMemoryGalaxyError.unsupportedRuntime }
    }

    private static func ack(_ reply: [String: Any], nextIndex: Int) throws {
        try keys(reply, ["type", "requestId", "operationId", "version", "nextIndex"])
        guard reply["type"] as? String == "memory-galaxy-ack", integer(reply["nextIndex"]) == nextIndex else { throw NativeMemoryGalaxyError.invalidSnapshot }
    }

    private struct Lifetime: Sendable {}
}

private func receive(_ process: NativeOwnedDuplexProcess, operation: NativeMemoryGalaxyOperation) async throws -> Data {
    while true {
        try operation.check()
        if let bytes = process.takeNextFrame() { return bytes }
        guard process.snapshot.termination == nil else { throw NativeMemoryGalaxyError.unavailable }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private func object(_ data: Data) throws -> [String: Any] {
    try StrictLocalJSONDocument.validate(data)
    guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw NativeMemoryGalaxyError.invalidSnapshot }
    return result
}
private func exact(_ data: Data, keys expected: Set<String>) throws { try keys(object(data), expected) }
private func keys(_ value: [String: Any], _ expected: Set<String>) throws {
    guard Set(value.keys) == expected else { throw NativeMemoryGalaxyError.invalidSnapshot }
}
private func integer(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
          number.doubleValue.isFinite, number.doubleValue >= 0,
          number.doubleValue <= 9_007_199_254_740_991, number.doubleValue.rounded() == number.doubleValue else { return nil }
    return number.intValue
}
private func boolean(_ value: Any?) -> Bool? {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
    return number.boolValue
}

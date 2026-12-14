import Foundation
import Observation

/// One process-wide, off-main toolchain probe. Reading status never launches a process.
@MainActor @Observable final class NativeSwiftFormatAvailability {
    enum Status: Equatable { case unknown, checking, available, unavailable }
    static let shared = NativeSwiftFormatAvailability()

    private(set) var status: Status = .unknown
    @ObservationIgnored private let probe: @Sendable () -> Bool

    init(probe: @escaping @Sendable () -> Bool = NativeDocumentFormatter.probeSwiftFormat) {
        self.probe = probe
    }

    func startIfNeeded() {
        guard status == .unknown else { return }
        status = .checking
        let probe = self.probe
        Task { @MainActor [weak self] in
            let available = await Task.detached(priority: .utility) { probe() }.value
            self?.status = available ? .available : .unavailable
        }
    }
}

/// Formats supplied editor text only. It receives no project URL or file authority.
enum NativeDocumentFormatter {
    enum Failure: LocalizedError {
        case unavailable(String)
        case invalidJSON
        case unsafeJSONNumber
        case unsafeJSONStructure
        case swiftFormatFailed

        var errorDescription: String? {
            switch self {
            case .unavailable(let reason): reason
            case .invalidJSON: "The JSON is invalid. Fix its syntax before formatting."
            case .unsafeJSONNumber: "The JSON contains a number that this formatter cannot preserve exactly."
            case .unsafeJSONStructure: "The JSON contains repeated keys or strings this formatter cannot preserve."
            case .swiftFormatFailed: "Swift formatting failed. The document was not changed."
            }
        }
    }

    @MainActor static func unavailableReason(fileName: String, text: String,
                                            availability: NativeSwiftFormatAvailability = .shared) -> String? {
        if let reason = basicUnavailableReason(fileName: fileName, text: text) { return reason }
        guard (fileName as NSString).pathExtension.lowercased() == "swift" else { return nil }
        switch availability.status {
        case .unknown, .checking: return "Checking for Swift formatter…"
        case .unavailable: return "Swift formatting requires an installed Swift toolchain."
        case .available: return nil
        }
    }

    private static func basicUnavailableReason(fileName: String, text: String) -> String? {
        let suffix = (fileName as NSString).pathExtension.lowercased()
        guard suffix == "json" || suffix == "swift" else {
            return suffix.isEmpty ? "No formatter is available for this file type."
                : "No formatter is available for .\(suffix) files."
        }
        guard !text.isEmpty else { return "The document is empty." }
        return nil
    }

    static func format(_ text: String, fileName: String) throws -> String {
        if let reason = basicUnavailableReason(fileName: fileName, text: text) {
            throw Failure.unavailable(reason)
        }
        switch (fileName as NSString).pathExtension.lowercased() {
        case "json":
            guard let value = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]),
                  let data = try? JSONSerialization.data(withJSONObject: value,
                      options: [.fragmentsAllowed, .prettyPrinted, .withoutEscapingSlashes]),
                  let formatted = String(data: data, encoding: .utf8) else { throw Failure.invalidJSON }
            let originalNumbers = jsonNumberLexemes(text)
            guard originalNumbers.allSatisfy({ $0.filter(\.isNumber).count <= 15 }),
                  originalNumbers == jsonNumberLexemes(formatted) else { throw Failure.unsafeJSONNumber }
            guard jsonStringTokenCount(text) == jsonStringTokenCount(formatted) else {
                throw Failure.unsafeJSONStructure
            }
            return formatted + "\n"
        case "swift":
            return try runSwiftFormat(text, fileName: fileName)
        default:
            throw Failure.unavailable("No formatter is available for this file type.")
        }
    }

    /// Compare JSON number spellings outside strings. Foundation may coerce a
    /// long integer through floating point; refusing it protects source bytes.
    private static func jsonNumberLexemes(_ text: String) -> [String] {
        let bytes = Array(text.utf8)
        var result: [String] = []
        var index = 0, inString = false, escaped = false
        while index < bytes.count {
            let byte = bytes[index]
            if inString {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { inString = false }
                index += 1
                continue
            }
            if byte == 34 { inString = true; index += 1; continue }
            guard byte == 45 || (48...57).contains(byte) else { index += 1; continue }
            let start = index
            index += 1
            while index < bytes.count,
                  (48...57).contains(bytes[index]) || [43, 45, 46, 69, 101].contains(bytes[index]) {
                index += 1
            }
            result.append(String(decoding: bytes[start..<index], as: UTF8.self))
        }
        return result
    }

    private static func jsonStringTokenCount(_ text: String) -> Int {
        var count = 0, inString = false, escaped = false
        for byte in text.utf8 {
            if inString {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { inString = false }
            } else if byte == 34 {
                count += 1
                inString = true
            }
        }
        return count
    }

    static func probeSwiftFormat() -> Bool {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/xcrun") else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["--find", "swift-format"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run(); process.waitUntilExit(); return process.terminationStatus == 0 }
        catch { return false }
    }

    private static func runSwiftFormat(_ text: String, fileName: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["swift-format", "format", "--no-color-diagnostics", "--assume-filename", fileName, "-"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw Failure.swiftFormatFailed }
        let bytes = Data(text.utf8)
        DispatchQueue.global(qos: .userInitiated).async {
            input.fileHandleForWriting.write(bytes)
            try? input.fileHandleForWriting.close()
        }
        let formatted = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let result = String(data: formatted, encoding: .utf8) else {
            throw Failure.swiftFormatFailed
        }
        return result
    }
}

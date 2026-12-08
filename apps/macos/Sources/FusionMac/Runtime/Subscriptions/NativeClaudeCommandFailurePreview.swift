import CryptoKit
import Foundation

/// Representation only. The projection factory validates original native command
/// execution and receipt before calling this helper; it retains those full bytes.
enum NativeClaudeCommandFailurePreview {
    // Leave room below the pinned CLI's generic 10,000 UTF-16 error cap.
    static let maximumTextUTF16Units = 9_000

    static func make(source: Data) throws -> String {
        let receipt = try JSONDecoder().decode(Receipt.self, from: source)
        let scalars = Array(receipt.output.unicodeScalars)
        let captured = Data(receipt.output.utf8)
        let capturedHash = hash(captured), sourceHash = hash(source)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        func encode(sampleCount: Int) throws -> String {
            let prefixCount = (sampleCount + 1) / 2, suffixCount = sampleCount / 2
            let prefix = String(String.UnicodeScalarView(scalars.prefix(prefixCount)))
            let suffix = String(String.UnicodeScalarView(scalars.suffix(suffixCount)))
            let included = prefix.utf8.count + suffix.utf8.count
            let sample = OutputPreview(prefix: prefix, suffix: suffix,
                capturedUTF8Bytes: captured.count, includedUTF8Bytes: included,
                omittedUTF8Bytes: captured.count - included, capturedSHA256: capturedHash,
                previewTruncated: included < captured.count)
            let preview = Preview(receipt: receipt, outputPreview: sample,
                sourceReceiptUTF8Bytes: source.count, sourceReceiptSHA256: sourceHash)
            return String(decoding: try encoder.encode(preview), as: UTF8.self)
        }

        var selected = try encode(sampleCount: 0)
        guard selected.utf16.count <= maximumTextUTF16Units else { throw NativeSubscriptionToolError.transfer }
        var lower = 0, upper = scalars.count
        while lower < upper {
            let count = lower + (upper - lower + 1) / 2
            let candidate = try encode(sampleCount: count)
            if candidate.utf16.count <= maximumTextUTF16Units {
                selected = candidate; lower = count
            } else { upper = count - 1 }
        }
        return selected
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private struct Receipt: Decodable {
        let status: String
        let output: String
        let exitCode: Int?
        let terminationSignal: Int?
        let truncated: Bool
        let timedOut: Bool
        let cancelled: Bool
        let launched: Bool
        let cleanupIncomplete: Bool
        let workspaceChanged: Bool
        let message: String
        let capabilityLimits: [String]?
        let executionKind: String?
        let externalEffect: String?
        let resourceName: String?
    }

    private struct OutputPreview: Encodable {
        let prefix: String
        let suffix: String
        let capturedUTF8Bytes: Int
        let includedUTF8Bytes: Int
        let omittedUTF8Bytes: Int
        let capturedSHA256: String
        let previewTruncated: Bool
    }

    private struct Preview: Encodable {
        let representation = "fusion.commandFailurePreview"
        let version = 1
        let nativeSuccess = false
        let status: String
        let exitCode: Int?
        let terminationSignal: Int?
        let truncated: Bool
        let timedOut: Bool
        let cancelled: Bool
        let launched: Bool
        let cleanupIncomplete: Bool
        let workspaceChanged: Bool
        let message: String
        let capabilityLimits: [String]?
        let executionKind: String?
        let externalEffect: String?
        let resourceName: String?
        let outputPreview: OutputPreview
        let sourceReceiptUTF8Bytes: Int
        let sourceReceiptSHA256: String
        let notice = "Output preview only; omitted output has not been inspected. Full captured text is visible in Fusion while this is the latest command. No persistent artifact is created."

        init(receipt: Receipt, outputPreview: OutputPreview, sourceReceiptUTF8Bytes: Int, sourceReceiptSHA256: String) {
            status = receipt.status; exitCode = receipt.exitCode; terminationSignal = receipt.terminationSignal
            truncated = receipt.truncated; timedOut = receipt.timedOut; cancelled = receipt.cancelled
            launched = receipt.launched; cleanupIncomplete = receipt.cleanupIncomplete
            workspaceChanged = receipt.workspaceChanged; message = receipt.message
            capabilityLimits = receipt.capabilityLimits; executionKind = receipt.executionKind
            externalEffect = receipt.externalEffect; resourceName = receipt.resourceName
            self.outputPreview = outputPreview; self.sourceReceiptUTF8Bytes = sourceReceiptUTF8Bytes
            self.sourceReceiptSHA256 = sourceReceiptSHA256
        }
    }
}

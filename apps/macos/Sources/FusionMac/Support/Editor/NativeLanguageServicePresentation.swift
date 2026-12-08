import Foundation
import FusionLanguageServiceProtocol

/// Pure conversion of validated language-service reply offsets into AppKit
/// ranges. This type does not establish document identity or authority, and it
/// never mutates editor state.
enum NativeLanguageServicePresentation {
    struct Completion: Sendable, Equatable {
        let label: String
        let insertText: String
        let range: NSRange
        let placeholders: [NSRange]
    }

    struct Diagnostic: Sendable, Equatable {
        let message: String
        let severity: FusionLanguageServiceResponse.Severity
        let range: NSRange
    }

    static func completions(
        _ reply: FusionLanguageServiceResponse,
        source: String
    ) -> [Completion]? {
        guard reply.status == .ok,
              let values = reply.completions,
              let sourceCoordinates = NativeSourceTextCoordinates(source) else {
            return nil
        }

        let spans = values.map { (offset: $0.replaceOffset, length: $0.replaceLength) }
        guard let replacementRanges = sourceCoordinates.utf16Ranges(forUTF8Spans: spans) else {
            return nil
        }
        var result: [Completion] = []
        result.reserveCapacity(values.count)
        for (value, range) in zip(values, replacementRanges) {
            guard !value.insertText.contains("<#"), !value.insertText.contains("#>"),
                  let insertionCoordinates = NativeSourceTextCoordinates(value.insertText) else {
                return nil
            }

            var placeholders: [NSRange] = []
            placeholders.reserveCapacity(value.placeholders.count)
            for placeholder in value.placeholders {
                guard let range = insertionCoordinates.utf16Range(
                    forUTF8Offset: placeholder.offset,
                    length: placeholder.length
                ) else {
                    return nil
                }
                placeholders.append(range)
            }
            result.append(.init(
                label: value.label,
                insertText: value.insertText,
                range: range,
                placeholders: placeholders
            ))
        }
        return result
    }

    static func diagnostics(
        _ reply: FusionLanguageServiceResponse,
        source: String
    ) -> [Diagnostic]? {
        guard reply.status == .ok,
              let values = reply.diagnostics,
              let sourceCoordinates = NativeSourceTextCoordinates(source) else {
            return nil
        }

        let spans = values.map { (offset: $0.offset, length: $0.length) }
        guard let ranges = sourceCoordinates.utf16Ranges(forUTF8Spans: spans) else { return nil }
        var result: [Diagnostic] = []
        result.reserveCapacity(values.count)
        for (value, range) in zip(values, ranges) {
            result.append(.init(message: value.message, severity: value.severity, range: range))
        }
        return result
    }
}

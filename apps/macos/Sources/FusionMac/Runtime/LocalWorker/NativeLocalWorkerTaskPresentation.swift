import Foundation

/// Pure presentation helper for Local Worker task summaries and rows.
enum NativeLocalWorkerTaskPresentation {
    /// The maximum length in Swift Characters for a derived task-row brief.
    static let maximumBriefCharacters = 120

    /// Derives a concise task-row brief from a multi-line prompt.
    ///
    /// - Parameter prompt: The raw multi-line task prompt.
    /// - Returns: The first non-empty line trimmed of surrounding whitespace and
    ///   safely limited to 120 Swift Characters, or an empty string if the prompt
    ///   is whitespace-only or empty.
    static func taskRowBrief(from prompt: String) -> String {
        var firstNonEmpty: String?
        prompt.enumerateLines { line, stop in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                firstNonEmpty = trimmed
                stop = true
            }
        }
        guard let trimmed = firstNonEmpty else { return "" }
        if trimmed.count > maximumBriefCharacters {
            return String(trimmed.prefix(maximumBriefCharacters))
        }
        return trimmed
    }

    /// A task with an undelivered native outcome must be cancelled after the
    /// user reviews its retained private checkout. Terminal tasks remain
    /// historical records, so they must not advertise a second cancellation.
    static func shouldOfferUncertainDeliveryCancellation(
        hasUncertainDelivery: Bool,
        phase: NativeLocalWorkerTaskStore.Phase
    ) -> Bool {
        hasUncertainDelivery && [.ready, .interrupted, .pausedNeedsRevalidation].contains(phase)
    }
}

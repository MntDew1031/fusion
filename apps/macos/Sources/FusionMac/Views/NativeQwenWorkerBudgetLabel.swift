import SwiftUI

/// Internal SwiftUI helper view that formats and displays a safe, single-line
/// summary of the Local Worker context budget.
///
/// Format:
/// - `liveConfirmed`: `Qwen worker input: <effectiveInputTokens> tokens / Live verified`
/// - `serverAdvertised`: `Qwen worker input: <effectiveInputTokens> tokens / Verify recommended`
/// - `conservativeFallback`: `Qwen worker input: <effectiveInputTokens> tokens / Conservative`
struct NativeQwenWorkerBudgetLabel: View {
    let budget: NativeQwenContextNegotiation.WorkerBudget

    var body: some View {
        Text(Self.line(for: budget))
            .font(.caption)
            .foregroundStyle(Self.foregroundStyle(for: budget))
            .lineLimit(1)
            .accessibilityLabel(Self.line(for: budget))
            .accessibilityIdentifier("qwenWorkerBudget.label")
    }

    /// Computes the safe diagnostic line for the given worker budget.
    static func line(for budget: NativeQwenContextNegotiation.WorkerBudget) -> String {
        switch budget.evidence {
        case .liveConfirmed:
            return "Qwen worker input: \(budget.effectiveInputTokens) tokens / Live verified"
        case .serverAdvertised:
            return "Qwen worker input: \(budget.effectiveInputTokens) tokens / Verify recommended"
        case .conservativeFallback:
            return "Qwen worker input: \(budget.effectiveInputTokens) tokens / Conservative"
        }
    }

    /// Returns the semantic color for the budget's evidence state.
    static func foregroundStyle(for budget: NativeQwenContextNegotiation.WorkerBudget) -> Color {
        switch budget.evidence {
        case .liveConfirmed:
            return Spectrum.success
        case .serverAdvertised:
            return Spectrum.warning
        case .conservativeFallback:
            return Spectrum.secondary
        }
    }
}

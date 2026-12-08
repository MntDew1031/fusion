import SwiftUI

/// One semantic child sequence survives every width: Provider, Model, actions.
/// Measurement never publishes geometry into view or application state.
struct ChatModelControlsLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrangement(width: proposal.width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let plan = arrangement(width: bounds.width, subviews: subviews)
        for (index, rectangle) in plan.frames.enumerated() {
            // SwiftUI mirrors Layout placement for the actual RTL environment.
            let x = rectangle.minX
            subviews[index].place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + rectangle.minY),
                                 anchor: .topLeading,
                                 proposal: ProposedViewSize(width: rectangle.width, height: rectangle.height))
        }
    }

    private func arrangement(width: CGFloat?, subviews: Subviews) -> ChatModelControlArrangement {
        let ideal = subviews.map { $0.sizeThatFits(.unspecified) }
        return ChatModelControlArrangement(proposedWidth: width, idealSizes: ideal) { index, width in
            subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }
    }
}

/// The preferred model minimum chooses a row arrangement; it never overrides
/// a narrower offered width. Heights are measured at the final allocated width.
struct ChatModelControlArrangement {
    enum Rows { case one, two, three }
    let size: CGSize
    let frames: [CGRect]
    let rows: Rows

    init(proposedWidth: CGFloat?, idealSizes: [CGSize], height: (Int, CGFloat) -> CGFloat) {
        guard idealSizes.count == 3 else { size = .zero; frames = []; rows = .three; return }
        func valid(_ value: CGFloat) -> CGFloat { value.isFinite ? max(0, value) : 0 }
        let provider = valid(idealSizes[0].width), controls = valid(idealSizes[2].width)
        let gap: CGFloat = 10, rowGap: CGFloat = 8
        let ideal = provider + 260 + controls + gap * 2
        let width = proposedWidth.flatMap { $0.isFinite ? max(0, $0) : nil } ?? ideal
        let widths: [CGFloat]
        if width >= provider + 150 + controls + gap * 2 {
            rows = .one
            widths = [provider, min(220, width - provider - controls - gap * 2), controls]
        } else if width >= provider + controls + gap {
            rows = .two
            widths = [provider, min(220, width), controls]
        } else {
            rows = .three
            widths = [min(provider, width), min(220, width), min(controls, width)]
        }
        let heights = widths.enumerated().map { valid(height($0.offset, $0.element)) }
        let origins: [CGPoint]
        let totalHeight: CGFloat
        switch rows {
        case .one:
            origins = [.zero, CGPoint(x: widths[0] + gap, y: 0), CGPoint(x: widths[0] + widths[1] + gap * 2, y: 0)]
            totalHeight = heights.max() ?? 0
        case .two:
            let firstHeight = max(heights[0], heights[2])
            origins = [.zero, CGPoint(x: 0, y: firstHeight + rowGap), CGPoint(x: widths[0] + gap, y: 0)]
            totalHeight = firstHeight + rowGap + heights[1]
        case .three:
            origins = [.zero, CGPoint(x: 0, y: heights[0] + rowGap), CGPoint(x: 0, y: heights[0] + heights[1] + rowGap * 2)]
            totalHeight = heights.reduce(0, +) + rowGap * 2
        }
        frames = (0..<3).map { CGRect(origin: origins[$0], size: CGSize(width: widths[$0], height: heights[$0])) }
        size = CGSize(width: width, height: totalHeight)
    }
}

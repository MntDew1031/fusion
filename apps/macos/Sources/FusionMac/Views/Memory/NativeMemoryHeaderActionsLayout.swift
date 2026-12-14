import SwiftUI

/// Wrap whole native controls, preserving their full visible and accessible labels.
struct NativeMemoryHeaderActionsLayout: Layout {
    var spacing: CGFloat = 10
    var rowSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrangement(width: proposal.width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let plan = arrangement(width: bounds.width, subviews: subviews)
        for (index, frame) in plan.frames.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrangement(width: CGFloat?, subviews: Subviews) -> NativeMemoryHeaderActionArrangement {
        NativeMemoryHeaderActionArrangement(width: width, sizes: subviews.map { $0.sizeThatFits(.unspecified) },
            spacing: spacing, rowSpacing: rowSpacing)
    }
}

struct NativeMemoryHeaderActionArrangement {
    let size: CGSize
    let frames: [CGRect]

    init(width: CGFloat?, sizes: [CGSize], spacing: CGFloat = 10, rowSpacing: CGFloat = 6) {
        let idealWidth = sizes.reduce(0) { $0 + $1.width } + CGFloat(max(0, sizes.count - 1)) * spacing
        let available = width.flatMap { $0.isFinite ? max(0, $0) : nil } ?? idealWidth
        var rows: [[Int]] = []
        var row: [Int] = [], used: CGFloat = 0
        for index in sizes.indices {
            if !row.isEmpty, used + spacing + sizes[index].width > available {
                rows.append(row); row = []; used = 0
            }
            used += (row.isEmpty ? 0 : spacing) + sizes[index].width
            row.append(index)
        }
        if !row.isEmpty { rows.append(row) }
        var result = Array(repeating: CGRect.zero, count: sizes.count)
        var y: CGFloat = 0
        for row in rows {
            let rowWidth = row.reduce(0) { $0 + sizes[$1].width } + CGFloat(row.count - 1) * spacing
            let rowHeight = row.map { sizes[$0].height }.max() ?? 0
            var x = max(0, available - rowWidth)
            for index in row {
                result[index] = CGRect(x: x, y: y + (rowHeight - sizes[index].height) / 2,
                    width: sizes[index].width, height: sizes[index].height)
                x += sizes[index].width + spacing
            }
            y += rowHeight + rowSpacing
        }
        frames = result
        size = CGSize(width: available, height: max(0, y - (rows.isEmpty ? 0 : rowSpacing)))
    }
}

import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

final class ChatModelControlsLayoutTests: XCTestCase {
    private let ideal = [CGSize(width: 120, height: 24), CGSize(width: 260, height: 24), CGSize(width: 100, height: 24)]

    func testThresholdsChooseRowsWithoutViolatingFiniteWidth() {
        for (width, rows) in [(229.0, ChatModelControlArrangement.Rows.three), (230, .two), (231, .two), (389, .two), (390, .one), (391, .one)] {
            let plan = ChatModelControlArrangement(proposedWidth: width, idealSizes: ideal) { _, _ in 24 }
            XCTAssertEqual(plan.rows, rows)
            XCTAssertTrue(plan.frames.allSatisfy { $0.minX >= 0 && $0.maxX <= width })
            XCTAssertTrue(plan.frames.allSatisfy { $0.minY >= 0 && $0.maxY <= plan.size.height })
        }
        let wide = ChatModelControlArrangement(proposedWidth: 900, idealSizes: ideal) { _, _ in 24 }
        XCTAssertEqual(wide.frames[1].width, 220, "The model selector should not stretch across the composer")
        XCTAssertLessThanOrEqual(wide.frames[1].maxX, wide.frames[2].minX)
    }

    func testZeroNarrowAndNonfiniteProposalsRemainFiniteAndUseAllocatedWidths() {
        for proposed: CGFloat? in [nil, 0, -1, 1, 149, 248, .infinity, .nan] {
            var measured: [CGFloat] = []
            let plan = ChatModelControlArrangement(proposedWidth: proposed, idealSizes: ideal) { _, width in
                measured.append(width)
                return width < 100 ? 48 : 24
            }
            XCTAssertTrue(plan.size.width.isFinite && plan.size.height.isFinite)
            XCTAssertGreaterThanOrEqual(plan.size.width, 0)
            XCTAssertEqual(measured, plan.frames.map(\.width))
            if let proposed, proposed.isFinite { XCTAssertEqual(plan.size.width, max(0, proposed)) }
            XCTAssertTrue(plan.frames.allSatisfy { $0.maxX <= plan.size.width })
        }
    }

    @MainActor func testActualPlacementPreservesOriginAndMirrorsOnlyHorizontalCoordinates() async throws {
        for width: CGFloat in [600, 248, 150] {
            let left = try await positions(width: width, direction: .leftToRight)
            let right = try await positions(width: width, direction: .rightToLeft)
            XCTAssertEqual(left.count, 3); XCTAssertEqual(right.count, 3)
            for index in 0..<3 {
                XCTAssertEqual(left[index].width, right[index].width, accuracy: 0.5)
                XCTAssertEqual(left[index].minY, right[index].minY, accuracy: 0.5)
                XCTAssertEqual(left[index].minX + right[index].maxX, width, accuracy: 0.5)
            }
        }
    }

    @MainActor private func positions(width: CGFloat, direction: LayoutDirection) async throws -> [CGRect] {
        let views = (0..<3).map { _ in NSView() }
        let host = NSHostingView(rootView: ChatModelControlsLayout() {
            LayoutControlProbe(view: views[0], ideal: ideal[0])
            LayoutControlProbe(view: views[1], ideal: ideal[1])
            LayoutControlProbe(view: views[2], ideal: ideal[2])
        }.frame(width: width, height: 160, alignment: .topLeading).environment(\.layoutDirection, direction))
        // Nonzero native hosting origin exercises coordinate-space conversion.
        let root = NSView(frame: NSRect(x: 0, y: 0, width: width + 80, height: 240))
        host.frame = NSRect(x: 31, y: 23, width: width, height: 160); root.addSubview(host)
        let window = NSWindow(contentRect: root.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = root
        defer { window.orderOut(nil) }
        root.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
        return views.map { host.convert($0.bounds, from: $0) }
    }
}

private struct LayoutControlProbe: NSViewRepresentable {
    let view: NSView
    let ideal: CGSize
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? ideal.width, height: 24)
    }
}

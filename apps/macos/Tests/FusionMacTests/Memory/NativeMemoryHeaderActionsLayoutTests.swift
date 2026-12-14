import SwiftUI
import XCTest
@testable import FusionMac

final class NativeMemoryHeaderActionsLayoutTests: XCTestCase {
    func testNarrowHeaderWrapsCompleteControlsWithoutClippingOrOverlap() {
        let controls = [CGSize(width: 108, height: 22), CGSize(width: 91, height: 22),
                        CGSize(width: 164, height: 24), CGSize(width: 101, height: 22)]
        for width: CGFloat in [276, 376, 456, 496, 736] {
            let plan = NativeMemoryHeaderActionArrangement(width: width, sizes: controls)
            XCTAssertEqual(plan.size.width, width)
            for (index, frame) in plan.frames.enumerated() {
                XCTAssertEqual(frame.size, controls[index], "Whole control labels must retain their intrinsic size")
                XCTAssertGreaterThanOrEqual(frame.minX, 0)
                XCTAssertLessThanOrEqual(frame.maxX, width)
                XCTAssertLessThanOrEqual(frame.maxY, plan.size.height)
                for other in plan.frames.dropFirst(index + 1) { XCTAssertFalse(frame.intersects(other)) }
            }
            if width < 494 { XCTAssertGreaterThan(plan.size.height, 24) }
            else { XCTAssertEqual(plan.size.height, 24) }
        }
    }

    func testWideHeaderKeepsOneTrailingRowAndUnspecifiedMeasurementIsIntrinsic() {
        let controls = [CGSize(width: 110, height: 22), CGSize(width: 90, height: 22)]
        let wide = NativeMemoryHeaderActionArrangement(width: 700, sizes: controls)
        XCTAssertEqual(wide.frames.map(\.minY), [0, 0])
        XCTAssertEqual(wide.frames.last?.maxX, 700)
        XCTAssertEqual(wide.frames.first?.minX, 490)
        let ideal = NativeMemoryHeaderActionArrangement(width: nil, sizes: controls)
        XCTAssertEqual(ideal.size, CGSize(width: 210, height: 22))
    }
}

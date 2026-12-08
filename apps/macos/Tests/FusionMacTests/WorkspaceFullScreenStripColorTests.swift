import AppKit
import Foundation
import XCTest

/// Reads authorized physical screen captures; NSView caching omits the native full-screen toolbar.
final class WorkspaceFullScreenStripColorTests: XCTestCase {
    private struct Capture: Decodable {
        let appearance: String
        let image: String
        let stripY: Int
        let stripXs: [Int]
        let railX: Int
        let railY: Int
    }

    func testPhysicalFullScreenStripMatchesVisibleRailInDarkAndLight() throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_FULLSCREEN_STRIP_CAPTURES"] else {
            throw XCTSkip("Requires user-authorized physical Fusion full-screen captures")
        }
        let captures = try JSONDecoder().decode([Capture].self,
            from: Data(contentsOf: URL(fileURLWithPath: path)))
        XCTAssertEqual(Set(captures.map(\.appearance)), ["dark", "light"],
            "Provide one physical capture for each appearance")
        XCTAssertEqual(captures.count, 2)
        for capture in captures {
            let imageURL = URL(fileURLWithPath: capture.image)
            let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: imageURL)))
            XCTAssertGreaterThan(image.pixelsWide, 1000)
            XCTAssertGreaterThan(image.pixelsHigh, 500)
            XCTAssertGreaterThanOrEqual(capture.stripXs.count, 4)
            let rail = try rgb(image, x: capture.railX, y: capture.railY)
            for x in capture.stripXs {
                let strip = try rgb(image, x: x, y: capture.stripY)
                let delta = zip(strip, rail).map { abs($0 - $1) }.max() ?? .max
                XCTAssertLessThanOrEqual(delta, 2,
                    "\(capture.appearance) full-screen strip at (\(x), \(capture.stripY)) is \(strip), visible rail is \(rail)")
            }
        }
    }

    private func rgb(_ image: NSBitmapImageRep, x: Int, y: Int) throws -> [Int] {
        guard x >= 0, x < image.pixelsWide, y >= 0, y < image.pixelsHigh else {
            throw CaptureError.outOfBounds
        }
        let color = try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        return [color.redComponent, color.greenComponent, color.blueComponent]
            .map { Int(($0 * 255).rounded()) }
    }

    private enum CaptureError: Error { case outOfBounds }
}

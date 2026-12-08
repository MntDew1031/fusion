import Foundation
import XCTest
@testable import FusionMac

@MainActor final class Native74AUpdateTimingTests: XCTestCase {
    func testNativeFeedAndDownloadTiming() async throws {
        guard let origin = ProcessInfo.processInfo.environment["FUSION_74A_UPDATE_TIMING_ORIGIN"],
              let url = URL(string: origin + "/api/v1/repos/Fusion/qa/releases/latest"),
              url.scheme == "http", url.host == "127.0.0.1", url.port != nil else {
            throw XCTSkip("Set the disposable 74A loopback timing origin")
        }
        let destination = try disposablePath("update-timing")
        let feed = NativeUpdateFeed()
        let clock = ContinuousClock()
        let beginFeed = clock.now
        let manifest = try await feed.giteaManifest(at: url)
        let feedDuration = beginFeed.duration(to: clock.now).components
        XCTAssertEqual(manifest.build, 432)
        let beginDownload = clock.now
        try await feed.download(manifest, to: destination)
        let downloadDuration = beginDownload.duration(to: clock.now).components
        let bytes = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)
        XCTAssertEqual(bytes.int64Value, manifest.dmgSize)
        func seconds(_ value: (seconds: Int64, attoseconds: Int64)) -> Double {
            Double(value.seconds) + Double(value.attoseconds) / 1e18
        }
        print("UPDATE-TIMING feed_s=\(seconds(feedDuration)) download_s=\(seconds(downloadDuration)) bytes=\(bytes)")
    }
}

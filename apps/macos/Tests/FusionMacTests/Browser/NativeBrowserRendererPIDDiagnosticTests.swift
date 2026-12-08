#if FUSION_QA_PROFILE && !FUSION_VISUAL_QA_PROFILE && !FUSION_CHATGPT_CATALOG_QA
import Foundation
import Darwin
import XCTest
@testable import FusionMac

@MainActor final class NativeBrowserRendererPIDDiagnosticTests: XCTestCase {
    func testRecordIsBoundToLoopbackURLAndExactTabRunDocument() throws {
        let pane = UUID(), session = UUID(), run = UUID(), document = UUID()
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:8123/upload"))
        let record = try XCTUnwrap(NativeBrowserRendererPIDDiagnostic.validatedRecord(
            pid: 1234, url: url, paneID: pane, sessionID: session,
            runID: run, documentID: document, observedAt: time))
        XCTAssertEqual(record.pid, 1234)
        XCTAssertEqual(record.appPID, getpid())
        XCTAssertEqual(record.url, url.absoluteString)
        XCTAssertEqual(record.paneID, pane)
        XCTAssertEqual(record.sessionID, session)
        XCTAssertEqual(record.runID, run)
        XCTAssertEqual(record.documentID, document)
        XCTAssertEqual(record.observedAt, time)
        XCTAssertEqual(try JSONDecoder().decode(NativeBrowserRendererPIDDiagnostic.Record.self,
                                               from: JSONEncoder().encode(record)), record)
    }

    func testRecordRejectsInvalidPIDAndNonFixtureURL() throws {
        let id = UUID()
        for (pid, raw) in [(0, "http://127.0.0.1:8123/upload"),
                           (1234, "https://example.com/upload"),
                           (1234, "http://127.0.0.1:8123/upload?token=secret"),
                           (1234, "http://127.0.0.1:8123/upload#fragment")] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertNil(NativeBrowserRendererPIDDiagnostic.validatedRecord(
                pid: pid_t(pid), url: url, paneID: id, sessionID: id, runID: id, documentID: id))
        }
    }
}
#endif

import Foundation
import XCTest
@testable import FusionCore

final class NativeChatProjectReferenceTests: XCTestCase {
    func testProjectSurvivesMessageRenameAndExecutionLifecycle() throws {
        let project = try NativeChatProjectReference(key: String(repeating: "a", count: 64), displayName: "Workspace")
        let date = Date(timeIntervalSince1970: 100)
        let original = try NativeChatThreadRecord(createdAt: date, project: project)
        let user = try NativeChatMessageRecord(role: .user, content: "Inspect project", createdAt: date)
        let running = try NativeChatExecutionRecord(executionID: "project-run", userMessageID: user.id,
            startedAtMilliseconds: 100_000, providerKind: "litellm", providerID: "local", modelID: "test", status: .running)
        let active = try original.beginningExecution(userMessage: user, execution: running, updatedAt: date)
        let terminal = try running.transitioning(status: .cancelled, completedAtMilliseconds: 100_001)
        let ended = try active.terminalizingExecution(expectedRunning: running, terminalExecution: terminal,
            updatedAt: date.addingTimeInterval(0.001))
        let renamed = try ended.renamed(to: "Project work", updatedAt: date.addingTimeInterval(1))
        for thread in [original, active, ended, renamed] { XCTAssertEqual(thread.project, project) }
        let decoded = try JSONDecoder().decode(NativeChatThreadRecord.self, from: JSONEncoder().encode(renamed))
        XCTAssertEqual(decoded.project, project)
    }

    func testMalformedOrExtraProjectMetadataRejected() throws {
        for json in [
            #"{"key":"bad","displayName":"Project"}"#,
            "{\"key\":\"\(String(repeating: "a", count: 64))\",\"displayName\":\"Project\",\"grant\":true}",
        ] {
            XCTAssertThrowsError(try JSONDecoder().decode(NativeChatProjectReference.self, from: Data(json.utf8)))
        }
        XCTAssertThrowsError(try NativeChatProjectReference(key: String(repeating: "a", count: 64), displayName: "bad\nname"))
    }
}

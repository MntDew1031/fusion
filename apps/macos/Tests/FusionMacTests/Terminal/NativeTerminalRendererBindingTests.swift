import AppKit
import XCTest
import FusionCore
import SwiftTerm
@testable import FusionMac

@MainActor
final class NativeTerminalRendererBindingTests: XCTestCase {
    private enum Failure: Error { case timeout, missingHelper }
    private let replacement = NSRange(location: NSNotFound, length: 0)

    private func until(_ predicate: () async -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while ProcessInfo.processInfo.systemUptime < deadline {
            if await predicate() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw Failure.timeout
    }
    private func lines(_ binding: NativeTerminalRendererBinding) -> [String] {
        let terminal = (binding.hostView as! TerminalView).getTerminal()
        return (0..<terminal.rows).map { row in
            terminal.getLine(row: row)?.translateToString(trimRight: true,
                skipNullCellsFollowingWide: true, characterProvider: { terminal.getCharacter(for: $0) }) ?? ""
        }
    }
    private func type(_ text: String, into binding: NativeTerminalRendererBinding) {
        (binding.hostView as! TerminalView).insertText(text, replacementRange: replacement)
    }
    private func withBinding(_ body: (NativeTerminalRendererBinding, URL) async throws -> Void) async throws {
        let helper = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/FusionTerminalBootstrap")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw Failure.missingHelper }
        let directory = URL(fileURLWithPath: "/private/tmp/fusion-terminal-binding-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let session = try await NativeTerminalSession.launch(helper: helper, directory: directory, identity: .init())
        let binding = NativeTerminalRendererBinding(session: session)
        do {
            try await until { binding.state == .running }
            type("PS1='BIND> '; stty -echo; printf '\\nBIND_READY\\n'\n", into: binding)
            try await until { self.lines(binding).contains("BIND_READY") }
            try await body(binding, directory)
        } catch {
            try? await session.stop(identity: session.identity)
            try? await until { await session.snapshot().state == .exited }
            _ = await binding.disposeIfExited()
            throw error
        }
        try await session.stop(identity: session.identity)
        try await until { await session.snapshot().state == .exited }
        let disposed = await binding.disposeIfExited()
        XCTAssertTrue(disposed)
    }

    func testNativeViewInputWritesUnicodeFileAndRendersActualShellOutput() async throws {
        try await withBinding { binding, directory in
            self.type("printf '%s\\n' 'café 🌱' > unicode.txt; printf '\\033[32mRENDERED café 🌱\\033[0m\\n'\n", into: binding)
            try await self.until { self.lines(binding).contains("RENDERED café 🌱") }
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("unicode.txt")), Data("café 🌱\n".utf8))
            XCTAssertGreaterThan(binding.renderedBytes, 0)
            XCTAssertNil(binding.issue)
        }
    }

    func testHiddenViewRetainsSessionParsesOutputAndRefusesUserInput() async throws {
        try await withBinding { binding, directory in
            let view = binding.hostView, pid = binding.session.originalPID
            XCTAssertTrue(binding.setVisible(false))
            self.type("printf bad > hidden-input\n", into: binding)
            try await binding.session.write(Data("printf 'HIDDEN_RENDERED\\n'\n".utf8), identity: binding.identity)
            try await self.until { self.lines(binding).contains(where: { $0.contains("HIDDEN_RENDERED") }) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("hidden-input").path))
            XCTAssertTrue(binding.setVisible(true)); XCTAssertTrue(binding.hostView === view)
            XCTAssertEqual(binding.session.originalPID, pid)
            self.type("printf visible > visible-input\n", into: binding)
            try await self.until { (try? Data(contentsOf: directory.appendingPathComponent("visible-input"))) == Data("visible".utf8) }
            XCTAssertNil(binding.issue)
        }
    }

    func testActorHoldPreservesBindingInputThenReleaseDeliversExactly() async throws {
        try await withBinding { binding, directory in
            let attempt = UUID(), command = "printf '%s\\n' 'retained 🌱' > held-input\n"
            try await binding.session.write(Data("(while [[ ! -e hold-output ]]; do sleep 0.01; done; printf 'HOLD_OUTPUT\\n') & printf 'HOLD_GATE_READY\\n'\n".utf8), identity: binding.identity)
            try await self.until { self.lines(binding).contains(where: { $0.contains("HOLD_GATE_READY") }) }
            try await binding.session.holdInput(identity: binding.identity, attemptID: attempt)
            self.type(command, into: binding)
            XCTAssertEqual(binding.pendingInputBytes, command.utf8.count)
            XCTAssertTrue(binding.setInputEnabled(false))
            try Data().write(to: directory.appendingPathComponent("hold-output"))
            try await self.until { self.lines(binding).contains(where: { $0.contains("HOLD_OUTPUT") }) }
            XCTAssertEqual(binding.pendingInputBytes, command.utf8.count)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("held-input").path))
            try await binding.session.releaseInputHold(identity: binding.identity, attemptID: attempt)
            XCTAssertTrue(binding.setInputEnabled(true))
            try await self.until { (try? Data(contentsOf: directory.appendingPathComponent("held-input"))) == Data("retained 🌱\n".utf8) }
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("held-input")), Data("retained 🌱\n".utf8))
            XCTAssertNil(binding.issue)
        }
    }

    func testOversizedPasteIsRejectedWholeAndLaterSmallInputWorks() async throws {
        try await withBinding { binding, directory in
            self.type(String(repeating: "x", count: 65_537), into: binding)
            XCTAssertEqual(binding.pendingInputBytes, 0)
            XCTAssertNotNil(binding.issue)
            binding.dismissIssue()
            self.type("printf ok > after-paste\n", into: binding)
            try await self.until { (try? Data(contentsOf: directory.appendingPathComponent("after-paste"))) == Data("ok".utf8) }
            XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("after-paste")), "ok")
            XCTAssertNil(binding.issue)
        }
    }

    func testNativeResizeReachesPTYAndHideKeepsLastGeometry() async throws {
        try await withBinding { binding, directory in
            binding.layout(width: 720, height: 420)
            let expected = "\(binding.renderer.rows) \(binding.renderer.columns)"
            // Input and resize share one pump; pending geometry reaches the actor first.
            self.type("stty size > geometry\n", into: binding)
            try await self.until {
                guard let bytes = try? Data(contentsOf: directory.appendingPathComponent("geometry")) else { return false }
                return bytes.last == 10
            }
            XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("geometry")).trimmingCharacters(in: .whitespacesAndNewlines), expected)
            XCTAssertTrue(binding.setVisible(false))
            binding.layout(width: 1_000, height: 700)
            XCTAssertEqual("\(binding.renderer.rows) \(binding.renderer.columns)", expected)
        }
    }

    func testHiddenRendererAnswersActualPTYCursorQuery() async throws {
        try await withBinding { binding, directory in
            XCTAssertTrue(binding.setVisible(false))
            let command = "stty -icanon min 1 time 20 -echo; printf '\\033[6n'; answer=''; for n in {1..32}; do read -r -k 1 ch || break; answer+=\"$ch\"; [[ $ch == R ]] && break; done; printf '%s' \"$answer\" > query-reply; stty icanon; printf 'QUERY_DONE\\n'\n"
            try await binding.session.write(Data(command.utf8), identity: binding.identity)
            let result = directory.appendingPathComponent("query-reply")
            try await self.until {
                guard let bytes = try? Data(contentsOf: result) else { return false }
                return bytes.last == UInt8(ascii: "R")
            }
            let reply = String(decoding: try Data(contentsOf: result), as: UTF8.self)
            XCTAssertNotNil(reply.range(of: "^\\x1b\\[[0-9]+;[0-9]+R$", options: .regularExpression))
            XCTAssertNil(binding.issue)
        }
    }

    func testBindingQueueRemainsBoundedDuringHoldAndCommittedStopDiscardsIt() async throws {
        try await withBinding { binding, directory in
            let attempt = UUID()
            try await binding.session.holdInput(identity: binding.identity, attemptID: attempt)
            let chunk = String(repeating: "x", count: 65_536)
            for _ in 0..<4 { self.type(chunk, into: binding) }
            XCTAssertEqual(binding.pendingInputBytes, 256 * 1024)
            self.type("printf bad > overflow\n", into: binding)
            XCTAssertEqual(binding.pendingInputBytes, 256 * 1024)
            XCTAssertNotNil(binding.issue)
            try await binding.session.commitInputHoldForStop(identity: binding.identity, attemptID: attempt)
            try await self.until { binding.state == .exited && binding.pendingInputBytes == 0 }
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("overflow").path))
        }
    }

    func testExitedBindingRetainsDecodedExitOutcome() async throws {
        try await withBinding { binding, _ in
            self.type("exit 7\n", into: binding)
            try await self.until { binding.state == .exited }
            XCTAssertEqual(binding.terminalOutcome, "exit 7")
        }
    }

    func testLiveDisposalRefusedAndMarkedTextBlocksVisibilityAndAdmissionLoss() async throws {
        try await withBinding { binding, _ in
            let early = await binding.disposeIfExited()
            XCTAssertFalse(early); XCTAssertFalse(binding.isDisposed)
            let view = binding.hostView as! TerminalView
            view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: self.replacement)
            XCTAssertTrue(binding.hasMarkedText)
            XCTAssertFalse(binding.setVisible(false)); XCTAssertFalse(binding.setInputEnabled(false))
            view.insertText("日本", replacementRange: self.replacement)
            XCTAssertFalse(binding.hasMarkedText)
            XCTAssertTrue(binding.setInputEnabled(false))
            XCTAssertTrue(binding.setVisible(false))
        }
    }
}

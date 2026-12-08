import Foundation
import XCTest
@testable import FusionMac

final class NativeTerminalShellSetupTests: XCTestCase {
    func testUserBootstrapRunsInteractiveLoginWithSyntheticAccountAndStartup() throws {
        try checkBootstrap("user")
    }

    func testIsolatedBootstrapUsesPrivateHomeAndDropsPersonalEnvironment() throws {
        try checkBootstrap("isolated")
    }

    func testAgentToolProtocolCannotListAttachReadOrWriteManualTerminals() throws {
        let id = UUID().uuidString.lowercased()
        let config = try NativeWorkspaceConfiguration(grantID: id, tools: NativeWorkspaceToolLimits.toolNames)
        for tool in ["listTerminals", "attachTerminal", "readTerminal", "writeTerminal"] {
            XCTAssertThrowsError(try NativeWorkspaceConfiguration(grantID: id, tools: [tool]))
            let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: id,
                toolName: tool, arguments: .init(path: "."))
            XCTAssertThrowsError(try call.validate(configuration: config))
        }
        for tool in config.tools {
            let data = Data(#"{"path":".","terminalID":"manual-pane","shellSetup":"user"}"#.utf8)
            XCTAssertThrowsError(try JSONDecoder().decode(NativeWorkspaceToolArguments.self, from: data).validate(configuration: config, tool: tool))
        }
        let scratch = URL(fileURLWithPath: "/private/tmp/disposable-command-fixture")
        let env = NativeAgentCommandSandbox.environment(scratch: scratch)
        XCTAssertTrue(env.contains("HOME=" + scratch.path))
        XCTAssertFalse(env.contains { $0.hasPrefix("SSH_AUTH_SOCK=") })
    }

    private func checkBootstrap(_ mode: String) throws {
        let mac = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [mac.appendingPathComponent("Tests/Fixtures/terminal_shell_setup.py").path,
                             mac.appendingPathComponent(".build/debug/FusionTerminalBootstrap").path, mode, NativeAgentCommandSandbox.profile]
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "Synthetic \(mode) bootstrap check failed")
    }
}

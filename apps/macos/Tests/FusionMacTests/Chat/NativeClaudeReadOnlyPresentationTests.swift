import XCTest
@testable import FusionMac

final class NativeClaudeReadOnlyPresentationTests: XCTestCase {
    func testClaudeAvailabilityShowsReadOnlyProjectControlsAndStatus() {
        let presentation = NativeChatProjectToolPresentation(provider: .claude,
            codexWorkspaceReadsAvailable: false, claudeWorkspaceReadsAvailable: true,
            codexWorkspaceMutationsAvailable: true, codexWorkspaceCommandsAvailable: true)

        XCTAssertEqual(presentation, .claudeReadOnly)
        XCTAssertTrue(presentation.showsAgentAccess)
        XCTAssertFalse(presentation.offersMutationPermissions)
        XCTAssertFalse(presentation.offersCommandPermissions)
        XCTAssertEqual(presentation.accessLabel(
            allowsEditing: true, allowsCommands: true, approvalMode: .fullAccess
        ), "Project tools limited")
        XCTAssertTrue(presentation.summary.contains("Claude can list, read, and search project files"))
        XCTAssertTrue(presentation.summary.contains("Edits, commands"))
        XCTAssertFalse(presentation.summary(
            approvalMode: .fullAccess, allowsEditing: true, allowsCommands: true
        ).contains("Full Access"))
    }

    func testClaudeMutationControlsRespectSelectedProviderAndApprovalMode() {
        let editing = NativeChatProjectToolPresentation(provider: .claude,
            codexWorkspaceReadsAvailable: true, claudeWorkspaceReadsAvailable: true,
            claudeWorkspaceMutationsAvailable: true,
            codexWorkspaceMutationsAvailable: true, codexWorkspaceCommandsAvailable: true)
        XCTAssertEqual(editing, .claudeReviewed)
        XCTAssertTrue(editing.offersMutationPermissions)
        XCTAssertFalse(editing.offersCommandPermissions)
        XCTAssertEqual(editing.accessLabel(allowsEditing: true, allowsCommands: true, approvalMode: .fullAccess), "Full Access · edits")
        XCTAssertEqual(editing.accessLabel(allowsEditing: true, allowsCommands: true), "Ask · edits")
        XCTAssertTrue(editing.summary(approvalMode: .fullAccess, allowsEditing: true, allowsCommands: true).contains("without per-action prompts"))
        XCTAssertTrue(editing.summary(approvalMode: .askForApproval, allowsEditing: true, allowsCommands: true).contains("review before each file change"))
        XCTAssertTrue(editing.summary(approvalMode: .fullAccess, allowsEditing: true, allowsCommands: true).contains("Commands and browser tools are not available"))
        XCTAssertEqual(NativeChatProjectToolPresentation(provider: .claude,
            codexWorkspaceReadsAvailable: true, claudeWorkspaceMutationsAvailable: true), .textOnly)
        XCTAssertEqual(NativeChatProjectToolPresentation(provider: .codex,
            codexWorkspaceReadsAvailable: true, claudeWorkspaceReadsAvailable: true,
            claudeWorkspaceMutationsAvailable: true), .codexReadOnly)
    }

    func testClaudeCommandControlsRequireAllProviderPrerequisitesAndReflectGrantMode() {
        for reads in [false, true] { for mutations in [false, true] { for commands in [false, true] {
            let presentation = NativeChatProjectToolPresentation(provider: .claude,
                codexWorkspaceReadsAvailable: true, claudeWorkspaceReadsAvailable: reads,
                claudeWorkspaceMutationsAvailable: mutations, claudeWorkspaceCommandsAvailable: commands,
                codexWorkspaceMutationsAvailable: true, codexWorkspaceCommandsAvailable: true)
            XCTAssertEqual(presentation.offersCommandPermissions, reads && mutations && commands)
            if reads && mutations && commands {
                XCTAssertEqual(presentation, .claudeReviewedCommands)
                XCTAssertTrue(presentation.offersMutationPermissions)
                XCTAssertEqual(presentation.accessLabel(allowsEditing: true, allowsCommands: true, approvalMode: .fullAccess), "Full Access · edits and commands")
                XCTAssertEqual(presentation.accessLabel(allowsEditing: true, allowsCommands: true), "Ask · edits and commands")
                XCTAssertTrue(presentation.summary(approvalMode: .fullAccess, allowsEditing: true, allowsCommands: true).contains("without per-action prompts"))
                let commandSummary = presentation.summary(approvalMode: .askForApproval, allowsEditing: true, allowsCommands: true)
                XCTAssertTrue(commandSummary.contains("project read-only"))
                XCTAssertTrue(commandSummary.contains("Reading commands need no question"))
                XCTAssertTrue(commandSummary.contains("asks before that exact command runs with write access"))
                XCTAssertTrue(presentation.summary(approvalMode: .fullAccess, allowsEditing: true, allowsCommands: false).contains("commands are supported but are not granted"))
                XCTAssertFalse(presentation.summary.contains("Codex"))
            }
        } } }
        let codex = NativeChatProjectToolPresentation(provider: .codex, codexWorkspaceReadsAvailable: true,
            claudeWorkspaceReadsAvailable: true, claudeWorkspaceMutationsAvailable: true, claudeWorkspaceCommandsAvailable: true)
        XCTAssertEqual(codex, .codexReadOnly)
    }

    func testClaudeDefaultsClosedAndProviderCapabilitiesDoNotCrossEnable() {
        XCTAssertEqual(NativeChatProjectToolPresentation(provider: .claude,
            codexWorkspaceReadsAvailable: true), .textOnly)
        XCTAssertEqual(NativeChatProjectToolPresentation(provider: .codex,
            codexWorkspaceReadsAvailable: false, claudeWorkspaceReadsAvailable: true), .textOnly)
    }

    func testClaudeConfigurationRequiresReadMutationAndExplicitCommandPrerequisites() {
        let provider = NativeLocalModelProvider(kind: .claude, providerId: "claude",
            modelId: "default", baseUrl: "")
        let closed = NativeModelConfiguration(provider: provider)
        XCTAssertFalse(closed.admitsWorkspaceBinding)

        let reads = NativeModelConfiguration(provider: provider,
            supportsSubscriptionWorkspaceReads: true,
            supportsSubscriptionWorkspaceMutations: false,
            supportsSubscriptionWorkspaceCommands: true)
        XCTAssertTrue(reads.admitsWorkspaceBinding)
        XCTAssertTrue(reads.supportsSubscriptionWorkspaceReads)
        XCTAssertFalse(reads.supportsSubscriptionWorkspaceMutations)
        XCTAssertFalse(reads.supportsSubscriptionWorkspaceCommands)

        let local = NativeModelConfiguration(provider: .developerDefault,
            supportsSubscriptionWorkspaceReads: true,
            supportsSubscriptionWorkspaceMutations: true,
            supportsSubscriptionWorkspaceCommands: true)
        XCTAssertFalse(local.supportsSubscriptionWorkspaceReads)
        XCTAssertFalse(local.supportsSubscriptionWorkspaceMutations)
        XCTAssertFalse(local.supportsSubscriptionWorkspaceCommands)
        XCTAssertTrue(local.admitsWorkspaceBinding)
    }
}

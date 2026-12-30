import XCTest
@testable import FusionMac

final class NativeChatProjectToolPresentationTests: XCTestCase {
    func testConnectedCodexShowsOnlyEffectiveReadAccessForBroaderGrant() {
        let presentation = NativeChatProjectToolPresentation(provider: .codex, codexWorkspaceReadsAvailable: true)
        XCTAssertTrue(presentation.showsAgentAccess)
        XCTAssertFalse(presentation.offersMutationPermissions)
        XCTAssertEqual(presentation.accessLabel(allowsEditing: true, allowsCommands: true), "Project tools limited")
        XCTAssertTrue(presentation.summary.contains("list, read, and search"))
    }
    func testReviewedCodexOffersEditsWithoutInheritingCommandPermission() {
        let presentation = NativeChatProjectToolPresentation(provider: .codex,
            codexWorkspaceReadsAvailable: true, codexWorkspaceMutationsAvailable: true)
        XCTAssertTrue(presentation.showsAgentAccess)
        XCTAssertTrue(presentation.offersMutationPermissions)
        XCTAssertFalse(presentation.offersCommandPermissions)
        XCTAssertEqual(presentation.accessLabel(allowsEditing: true, allowsCommands: true), "Ask · edits")
        XCTAssertEqual(presentation.accessLabel(allowsEditing: false, allowsCommands: true), "Project editing unavailable")
        XCTAssertTrue(presentation.summary(
            approvalMode: .askForApproval,
            allowsEditing: true,
            allowsCommands: false
        ).contains("review before each file change"))
    }

    func testCommandCapableCodexOffersReviewedCommandsOnlyWithAllCapabilities() {
        let presentation = NativeChatProjectToolPresentation(provider: .codex,
            codexWorkspaceReadsAvailable: true, codexWorkspaceMutationsAvailable: true,
            codexWorkspaceCommandsAvailable: true)
        XCTAssertEqual(presentation, .codexReviewedCommands)
        XCTAssertTrue(presentation.showsAgentAccess)
        XCTAssertTrue(presentation.offersMutationPermissions)
        XCTAssertTrue(presentation.offersCommandPermissions)
        XCTAssertEqual(presentation.accessLabel(allowsEditing: false, allowsCommands: true), "Project editing unavailable")
        XCTAssertEqual(presentation.accessLabel(allowsEditing: true, allowsCommands: false), "Ask · edits")
        XCTAssertEqual(presentation.accessLabel(allowsEditing: true, allowsCommands: true), "Ask · edits and commands")
        XCTAssertTrue(presentation.summary.contains("strict offline commands"))
        XCTAssertTrue(presentation.summary.contains(
            "Browser tools and full terminal access are not available."))
    }

    func testFullAccessLabelsRequireAnEffectiveEditingGrant() {
        let edits = NativeChatProjectToolPresentation(provider: .codex,
            codexWorkspaceReadsAvailable: true, codexWorkspaceMutationsAvailable: true)
        XCTAssertEqual(edits.accessLabel(
            allowsEditing: false,
            allowsCommands: true,
            approvalMode: .fullAccess
        ), "Project editing unavailable")
        XCTAssertEqual(edits.accessLabel(
            allowsEditing: true,
            allowsCommands: true,
            approvalMode: .fullAccess
        ), "Full Access · edits")

        let commands = NativeChatProjectToolPresentation(provider: .codex,
            codexWorkspaceReadsAvailable: true, codexWorkspaceMutationsAvailable: true,
            codexWorkspaceCommandsAvailable: true)
        XCTAssertEqual(commands.accessLabel(
            allowsEditing: true,
            allowsCommands: true,
            approvalMode: .fullAccess
        ), "Full Access · edits and commands")
        let summary = commands.summary(
            approvalMode: .fullAccess,
            allowsEditing: true,
            allowsCommands: true
        )
        XCTAssertTrue(summary.contains("without per-action prompts"))
        XCTAssertTrue(summary.contains("direct commands"))
        XCTAssertFalse(summary.contains("strict offline"))
        XCTAssertFalse(summary.contains("You review"))
        XCTAssertTrue(summary.contains("full terminal access"))
    }

    func testCapabilitySummaryDoesNotClaimAReviewModeWithoutAnEditingGrant() {
        let presentation = NativeChatProjectToolPresentation(provider: .codex,
            codexWorkspaceReadsAvailable: true, codexWorkspaceMutationsAvailable: true,
            codexWorkspaceCommandsAvailable: true)
        let summary = presentation.summary(
            approvalMode: .fullAccess,
            allowsEditing: false,
            allowsCommands: false
        )
        XCTAssertFalse(summary.contains("Full Access"))
        XCTAssertFalse(summary.contains("without per-action prompts"))
        XCTAssertFalse(summary.contains("review each"))
        XCTAssertTrue(summary.contains("when you grant them"))
    }

    func testCommandFlagCannotBypassReadMutationOrProviderCapability() {
        for (provider, reads, mutations) in [
            (NativeLocalProviderKind.codex, false, false), (.codex, true, false),
            (.claude, true, true)
        ] {
            let presentation = NativeChatProjectToolPresentation(provider: provider,
                codexWorkspaceReadsAvailable: reads, codexWorkspaceMutationsAvailable: mutations,
                codexWorkspaceCommandsAvailable: true)
            XCTAssertFalse(presentation.offersCommandPermissions)
        }
    }

    func testMutationFlagCannotEnableDisconnectedCodexOrClaudeControls() {
        for provider in [NativeLocalProviderKind.codex, .claude] {
            let presentation = NativeChatProjectToolPresentation(provider: provider,
                codexWorkspaceReadsAvailable: false, codexWorkspaceMutationsAvailable: true,
                codexWorkspaceCommandsAvailable: true)
            XCTAssertFalse(presentation.showsAgentAccess)
            XCTAssertFalse(presentation.offersMutationPermissions)
            XCTAssertFalse(presentation.offersCommandPermissions)
        }
        XCTAssertEqual(NativeChatProjectToolPresentation(provider: .claude,
            codexWorkspaceReadsAvailable: true, codexWorkspaceMutationsAvailable: true,
            codexWorkspaceCommandsAvailable: true), .textOnly)
    }
    func testDisconnectedCodexAndClaudeDoNotShowWorkspaceControls() {
        for (provider, capability) in [(NativeLocalProviderKind.codex, false), (.claude, false), (.claude, true)] {
            let presentation = NativeChatProjectToolPresentation(provider: provider, codexWorkspaceReadsAvailable: capability)
            XCTAssertFalse(presentation.showsAgentAccess)
            XCTAssertFalse(presentation.offersMutationPermissions)
            XCTAssertEqual(presentation.accessLabel(allowsEditing: true, allowsCommands: true), "Project tools unavailable")
        }
    }
    func testSwitchingBackToLocalKeepsActualGrantLabelsAndPermissionChoices() {
        let presentation = NativeChatProjectToolPresentation(provider: .litellm, codexWorkspaceReadsAvailable: true)
        XCTAssertTrue(presentation.showsAgentAccess)
        XCTAssertTrue(presentation.offersMutationPermissions)
        XCTAssertEqual(presentation.accessLabel(allowsEditing: false, allowsCommands: false), "Project editing unavailable")
        XCTAssertEqual(presentation.accessLabel(allowsEditing: true, allowsCommands: false), "Ask · edits")
        XCTAssertEqual(presentation.accessLabel(allowsEditing: true, allowsCommands: true), "Ask · edits and commands")
    }
}

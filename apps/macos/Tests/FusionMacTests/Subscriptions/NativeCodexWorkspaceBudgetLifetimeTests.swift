import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexWorkspaceBudgetLifetimeTests: XCTestCase {
    func testFailedActualAccountOwnedPreflightReleasesBudgetOwnershipAndOriginalFence() async throws {
        let weakFence = try await exerciseActualOwner()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while weakFence.value != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertNil(weakFence.value, "Ownership must not retain itself through the installed budget's expiry callback")
    }

    private func exerciseActualOwner() async throws -> BudgetWeakFence {
        let descriptor = Darwin.open("/dev/null", O_RDONLY)
        guard descriptor >= 0 else { throw NativeRuntimeError.runtimeUnavailable }
        let launch = NativeCodexAccountLaunch(arguments: [], directory: URL(fileURLWithPath: "/private/tmp"),
            environment: [:], lease: NativeCodexStateLease(descriptor))
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
            XCTFail("Rejected preflight must not call the native host")
            return .init(success: false, output: "")
        }
        let weakFence = BudgetWeakFence(workspace.publicationFence)
        let binding = NativeSubscriptionRunBinding(requestID: "budget-lifetime", subscriptionConnectionID: UUID().uuidString,
            workspace: workspace, isCurrent: { false })
        let client = try NativeCodexWorkspaceClient.accountOwned(binding: binding,
            onAccepted: { XCTFail("Rejected preflight accepted") }, onDelta: { _ in XCTFail("Rejected preflight published") },
            capture: { _ in XCTFail("Rejected preflight launched a provider") })
        do {
            _ = try await client.runBorrowed(launch: launch, model: "synthetic-model", prompt: "preflight", remaining: .seconds(30))
            XCTFail("Stale project entered a run")
        } catch {}
        let settled = await client.cancelAndDrain()
        XCTAssertTrue(settled)
        return weakFence
    }
}

private final class BudgetWeakFence: @unchecked Sendable {
    weak var value: NativeWorkspacePublicationFence?
    init(_ value: NativeWorkspacePublicationFence) { self.value = value }
}

import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeGitToolLocatorTests: XCTestCase {
    func testInstalledAppleGitResolvesAndPassesActualReadCapabilities() async throws {
        let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
        let tool = try await fixture.locate()
        XCTAssertTrue(tool.executable.path.hasSuffix("/git"))
        XCTAssertEqual(tool.sandboxExecutable.path, "/usr/bin/sandbox-exec")
        XCTAssertTrue(tool.version.hasPrefix("git version 2.50.") || tool.version.hasPrefix("git version 2.54."))
        XCTAssertTrue(tool.version.contains("(Apple Git-"))
        try tool.revalidate()
        XCTAssertNil(fixture.locator?.unresolvedProcess)
        XCTAssertEqual(fixture.locator?.isSettled, true)
        XCTAssertEqual(try Data(contentsOf: fixture.locatorScratch.appendingPathComponent("capability-repository/.git/config")),
                       Data("[core]\nrepositoryformatversion = 0\nbare = false\n".utf8))
    }

    func testVersionPolicyRejectsUnknownFamilyAndMalformedBytes() throws {
        XCTAssertEqual(try NativeGitToolLocator.Operation.supportedVersion(Data("git version 2.50.1 (Apple Git-155)\n".utf8)),
                       "git version 2.50.1 (Apple Git-155)")
        XCTAssertEqual(try NativeGitToolLocator.Operation.supportedVersion(Data("git version 2.54.0 (Apple Git-157)\n".utf8)),
                       "git version 2.54.0 (Apple Git-157)")
        for value in ["git version 2.49.1 (Apple Git-155)\n", "git version 2.51.0 (Apple Git-155)\n",
                      "git version 2.53.9 (Apple Git-156)\n", "git version 2.55.0 (Apple Git-158)\n",
                      "git version 3.50.1 (Apple Git-155)\n", "git version 2.50.1\n", "git version 2.50.1 (Apple Git-155)",
                      "git version 2.50.1 (Apple Git-155)\nextra\n", "git version 2.50.x (Apple Git-155)\n"] {
            XCTAssertThrowsError(try NativeGitToolLocator.Operation.supportedVersion(Data(value.utf8))) {
                XCTAssertEqual($0 as? NativeGitToolLocator.Failure, .unsupportedVersion)
            }
        }
        XCTAssertThrowsError(try NativeGitToolLocator.Operation.supportedVersion(Data([0xff])))
    }

    func testMissingUnsignedForeignAndSymbolicBinariesCannotBecomeTrustedGit() async throws {
        let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
        let tool = try await fixture.locate()
        try NativeGitToolLocator.validateGitBinaryForTesting(tool.executable)
        let missing = fixture.root.appendingPathComponent("missing-git")
        XCTAssertThrowsError(try NativeGitToolLocator.validateGitBinaryForTesting(missing))
        let fake = fixture.root.appendingPathComponent("git")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fake)
        XCTAssertEqual(chmod(fake.path, 0o700), 0)
        XCTAssertThrowsError(try NativeGitToolLocator.validateGitBinaryForTesting(fake)) {
            XCTAssertEqual($0 as? NativeGitToolLocator.Failure, .invalidSignature)
        }
        XCTAssertThrowsError(try NativeGitToolLocator.validateGitBinaryForTesting(URL(fileURLWithPath: "/usr/bin/true"))) {
            XCTAssertEqual($0 as? NativeGitToolLocator.Failure, .invalidSignature)
        }
        let link = fixture.root.appendingPathComponent("linked-git")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: tool.executable)
        XCTAssertThrowsError(try NativeGitToolLocator.validateGitBinaryForTesting(link))
        try NativeGitToolLocator.validateGitBinaryForTesting(tool.executable)
    }

    func testLocatorIsRegistrableWithoutLaunchAndCancelledOrExpiredNeverStarts() async throws {
        for expired in [false, true] {
            let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
            let operation = try fixture.makeLocator(deadline: .now.advanced(by: expired ? .seconds(-1) : .seconds(15)))
            XCTAssertNil(operation.unresolvedProcess)
            XCTAssertFalse(operation.isSettled, "A nil process before launch does not authorize scratch removal")
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.locatorScratch.path).isEmpty)
            if !expired { operation.cancel(); XCTAssertTrue(operation.isSettled) }
            guard case .failed(let failure) = await operation.result() else { return XCTFail("No child may launch") }
            XCTAssertEqual(failure, expired ? .timedOut : .cancelled)
            XCTAssertTrue(operation.isSettled)
            XCTAssertNil(operation.unresolvedProcess)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.locatorScratch.path).isEmpty)
        }
    }

    func testBetweenPhaseCancellationCannotSettleBeforeResolverReturns() async throws {
        let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
        let entered = expectation(description: "Resolver holds between process phases")
        let gate = DispatchSemaphore(value: 0); defer { gate.signal() }
        let operation = try fixture.makeLocator(beforeProbePreparationForTesting: {
            entered.fulfill()
            if gate.wait(timeout: .now() + 3) != .success { XCTFail("Fixture preparation gate timed out") }
        })
        let result = Task { await operation.result() }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertNil(operation.unresolvedProcess, "No child is active in this specific phase")
        XCTAssertFalse(operation.isSettled, "Resolver still owns possible scratch access")
        operation.cancel()
        XCTAssertFalse(operation.isSettled, "Cancellation request alone cannot join resolver")
        gate.signal()
        guard case .failed(.cancelled) = await result.value else { return XCTFail("Expected cancellation") }
        XCTAssertTrue(operation.isSettled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.locatorScratch.appendingPathComponent("capability-repository").path))
    }

    func testScratchRequiresExactDirectoryDescriptorAndPrivateEmptyOwnership() throws {
        let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
        let foreign = open(fixture.repo.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC); defer { Darwin.close(foreign) }
        XCTAssertThrowsError(try NativeGitToolLocator.Operation(scratch: fixture.locatorScratch, cwdDescriptor: foreign,
            lifetime: fixture, deadline: .now.advanced(by: .seconds(15))))
        let valid = try fixture.makeLocator(); XCTAssertNil(valid.unresolvedProcess)
        try Data().write(to: fixture.locatorScratch.appendingPathComponent("not-empty"))
        XCTAssertThrowsError(try fixture.makeLocator())
    }
}

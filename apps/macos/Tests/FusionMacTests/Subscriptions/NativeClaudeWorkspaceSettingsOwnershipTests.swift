import Darwin
import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeClaudeWorkspaceSettingsOwnershipTests: XCTestCase {
    private static let candidateContent = Data(#"{"disableAllHooks":true,"autoMemoryEnabled":false,"enabledPlugins":{"cc-plugin-agents-md@builtin":false,"cc-plugin-plugin-authoring@builtin":false,"cc-plugin-privacy@builtin":false}}"#.utf8)

    func testPinned318DisablesTheBuiltinPrivacyPluginAdvertisedAtInit() throws {
        try withDirectory { root in
            let url = root.appendingPathComponent("settings.json")
            let owner = NativeClaudeWorkspaceSettingsOwner(url: url, protocolProfile: .current("2.1.318"))
            try owner.createAndWrite()
            defer { XCTAssertEqual(owner.cleanup(), .settled) }
            let settings = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let plugins = try XCTUnwrap(settings["enabledPlugins"] as? [String: Bool])
            XCTAssertEqual(plugins["cc-plugin-privacy@builtin"], false)
        }
    }

    func testRealSettingsAreExactPrivateAndRemovedWithEachDescriptorClosedOnce() throws {
        for profile in NativeClaudeProtocolProfile.allCases { try withDirectory { root in
            let trace = ClaudeSettingsTrace(), url = root.appendingPathComponent("settings.json")
            let owner = NativeClaudeWorkspaceSettingsOwner(url: url, protocolProfile: profile, operations: tracedOperations(trace))
            XCTAssertEqual(owner.cleanupState, .pending)
            try owner.createAndWrite()
            let expected = profile == .pinned2_1_133
                ? Data(#"{"disableAllHooks":true,"autoMemoryEnabled":false}"#.utf8) : Self.candidateContent
            XCTAssertEqual(try Data(contentsOf: url), expected)
            var metadata = stat(); XCTAssertEqual(lstat(url.path, &metadata), 0)
            XCTAssertEqual(metadata.st_mode & 0o777, 0o600)
            XCTAssertEqual(owner.cleanupState, .pending)
            XCTAssertEqual(owner.cleanup(), .settled)
            XCTAssertEqual(owner.cleanup(), .settled)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertEqual(trace.snapshot().closes.values.sorted(), [1, 1])
            XCTAssertEqual(trace.snapshot().unlinks, 1)
        } }
    }

    func testCloseProofLossNeverRetriesTheReusedFileDescriptor() throws {
        try withDirectory { root in
            let trace = ClaudeSettingsTrace(), url = root.appendingPathComponent("settings.json")
            var operations = tracedOperations(trace)
            operations.close = { descriptor in
                trace.closed(descriptor)
                guard descriptor == trace.snapshot().file else { return Darwin.close(descriptor) }
                guard Darwin.close(descriptor) == 0 else { return -1 }
                let replacement = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
                guard replacement >= 0 else { return -1 }
                if replacement != descriptor {
                    guard Darwin.dup2(replacement, descriptor) == descriptor else { Darwin.close(replacement); return -1 }
                    Darwin.close(replacement)
                }
                trace.reused(descriptor)
                // Simulate a close which released its number but lost its receipt.
                errno = EINTR
                return -1
            }
            var owner: NativeClaudeWorkspaceSettingsOwner? = .init(url: url, operations: operations)
            defer { if let descriptor = trace.snapshot().reused { Darwin.close(descriptor) } }
            XCTAssertThrowsError(try owner?.createAndWrite())
            XCTAssertEqual(owner?.cleanupState, .ownershipUnknown)
            XCTAssertEqual(owner?.cleanup(), .ownershipUnknown)
            XCTAssertEqual(owner?.cleanup(), .ownershipUnknown)
            owner = nil
            let reused = try XCTUnwrap(trace.snapshot().reused)
            XCTAssertGreaterThanOrEqual(fcntl(reused, F_GETFD), 0, "A repeated close must never close the replacement FD")
            XCTAssertEqual(trace.snapshot().closes[reused], 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }

    func testDirectoryCloseProofLossRemainsUnknownAfterSuccessfulUnlink() throws {
        try withDirectory { root in
            let trace = ClaudeSettingsTrace(), url = root.appendingPathComponent("settings.json")
            var operations = tracedOperations(trace)
            operations.close = { descriptor in
                trace.closed(descriptor)
                let result = Darwin.close(descriptor)
                return descriptor == trace.snapshot().directory ? -1 : result
            }
            let owner = NativeClaudeWorkspaceSettingsOwner(url: url, operations: operations)
            try owner.createAndWrite()
            XCTAssertEqual(owner.cleanup(), .ownershipUnknown)
            XCTAssertEqual(owner.cleanup(), .ownershipUnknown)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertEqual(trace.snapshot().closes.values.sorted(), [1, 1])
        }
    }

    func testObservedReplacementIsNeverUnlinkedAndUnknownCannotUpgrade() throws {
        for profile in NativeClaudeProtocolProfile.allCases { try withDirectory { root in
            let trace = ClaudeSettingsTrace(), url = root.appendingPathComponent("settings.json")
            let retained = root.appendingPathComponent("original.json")
            let owner = NativeClaudeWorkspaceSettingsOwner(url: url, protocolProfile: profile, operations: tracedOperations(trace))
            try owner.createAndWrite()
            XCTAssertEqual(Darwin.rename(url.path, retained.path), 0)
            let replacement = Data("replacement sentinel".utf8)
            try replacement.write(to: url)
            XCTAssertEqual(owner.cleanup(), .ownershipUnknown)
            XCTAssertEqual(trace.snapshot().unlinks, 0)
            XCTAssertEqual(try Data(contentsOf: url), replacement)
            XCTAssertEqual(try Data(contentsOf: retained),
                           profile == .pinned2_1_133 ? NativeClaudeWorkspaceSettingsOwner.content : Self.candidateContent)
            // Restoring the old pathname cannot repair a consumed cleanup proof.
            try FileManager.default.removeItem(at: url)
            XCTAssertEqual(Darwin.rename(retained.path, url.path), 0)
            XCTAssertEqual(owner.cleanup(), .ownershipUnknown)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            XCTAssertEqual(trace.snapshot().unlinks, 0)
        } }
    }

    func testHeldDirectoryIdentityRemovesOriginalAfterDirectoryPathReplacement() throws {
        try withDirectory { root in
            let originalDirectory = root.appendingPathComponent("working"), movedDirectory = root.appendingPathComponent("moved")
            try FileManager.default.createDirectory(at: originalDirectory, withIntermediateDirectories: false)
            let url = originalDirectory.appendingPathComponent("settings.json")
            let owner = NativeClaudeWorkspaceSettingsOwner(url: url)
            try owner.createAndWrite()
            XCTAssertEqual(Darwin.rename(originalDirectory.path, movedDirectory.path), 0)
            try FileManager.default.createDirectory(at: originalDirectory, withIntermediateDirectories: false)
            let replacement = Data("replacement directory entry".utf8)
            try replacement.write(to: url)
            XCTAssertEqual(owner.cleanup(), .settled)
            XCTAssertEqual(try Data(contentsOf: url), replacement)
            XCTAssertFalse(FileManager.default.fileExists(atPath: movedDirectory.appendingPathComponent("settings.json").path))
        }
    }

    func testSymlinkReplacementIsNotFollowedOrRemoved() throws {
        try withDirectory { root in
            let trace = ClaudeSettingsTrace(), url = root.appendingPathComponent("settings.json")
            let original = root.appendingPathComponent("original.json"), target = root.appendingPathComponent("target")
            let owner = NativeClaudeWorkspaceSettingsOwner(url: url, operations: tracedOperations(trace))
            try owner.createAndWrite()
            XCTAssertEqual(Darwin.rename(url.path, original.path), 0)
            try Data("target sentinel".utf8).write(to: target)
            XCTAssertEqual(Darwin.symlink(target.path, url.path), 0)
            XCTAssertEqual(owner.cleanup(), .ownershipUnknown)
            var metadata = stat(); XCTAssertEqual(lstat(url.path, &metadata), 0)
            XCTAssertEqual(metadata.st_mode & S_IFMT, S_IFLNK)
            XCTAssertEqual(try Data(contentsOf: target), Data("target sentinel".utf8))
            XCTAssertEqual(trace.snapshot().unlinks, 0)
        }
    }

    func testUnlinkReceiptLossNeverDeletesLaterReplacement() throws {
        try withDirectory { root in
            let trace = ClaudeSettingsTrace(), url = root.appendingPathComponent("settings.json")
            var operations = tracedOperations(trace)
            operations.unlink = { parent, name in
                trace.unlinked()
                _ = Darwin.unlinkat(parent, name, 0)
                errno = EIO
                return -1
            }
            let owner = NativeClaudeWorkspaceSettingsOwner(url: url, operations: operations)
            try owner.createAndWrite()
            XCTAssertEqual(owner.cleanup(), .ownershipUnknown)
            let replacement = Data("later replacement".utf8)
            try replacement.write(to: url)
            XCTAssertEqual(owner.cleanup(), .ownershipUnknown)
            XCTAssertEqual(try Data(contentsOf: url), replacement)
            XCTAssertEqual(trace.snapshot().unlinks, 1)
        }
    }

    func testFailedPostCreateIdentityStillOwnsAndClosesBothDescriptors() throws {
        try withDirectory { root in
            let trace = ClaudeSettingsTrace(), url = root.appendingPathComponent("settings.json")
            let native = NativeClaudeWorkspaceSettingsOwner.Operations()
            var operations = tracedOperations(trace)
            operations.descriptorIdentity = { descriptor in
                if descriptor == trace.snapshot().file { return nil }
                return native.descriptorIdentity(descriptor)
            }
            let owner = NativeClaudeWorkspaceSettingsOwner(url: url, operations: operations)
            XCTAssertThrowsError(try owner.createAndWrite())
            XCTAssertEqual(owner.cleanup(), .ownershipUnknown)
            XCTAssertEqual(trace.snapshot().closes.values.sorted(), [1, 1])
            XCTAssertEqual(trace.snapshot().unlinks, 0)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
    }

    func testExclusiveCreationFailureDoesNotAdoptOrRemoveExistingPath() throws {
        try withDirectory { root in
            let trace = ClaudeSettingsTrace(), url = root.appendingPathComponent("settings.json")
            let sentinel = Data("existing".utf8); try sentinel.write(to: url)
            let owner = NativeClaudeWorkspaceSettingsOwner(url: url, operations: tracedOperations(trace))
            XCTAssertThrowsError(try owner.createAndWrite())
            XCTAssertEqual(owner.cleanup(), .settled)
            XCTAssertEqual(try Data(contentsOf: url), sentinel)
            XCTAssertEqual(trace.snapshot().unlinks, 0)
            XCTAssertEqual(trace.snapshot().closes.values.sorted(), [1])
        }
    }

    func testSettingsRemainPresentUntilOriginalDownstreamSettlement() throws {
        try withDirectory { root in
            let trace = ClaudeSettingsTrace(), url = root.appendingPathComponent("settings.json")
            let owner = NativeClaudeWorkspaceSettingsOwner(url: url, operations: tracedOperations(trace))
            let fence = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
            let operation = try NativeClaudeWorkspaceOperation(requestID: "owned-settings", fence: fence, timeout: .seconds(30))
            defer { operation.budget.cancel() }
            operation.settings = owner
            try owner.createAndWrite()
            operation.cancel()
            XCTAssertFalse(operation.recordDownstreamSettlement(false))
            XCTAssertEqual(operation.settingsCleanupState, .pending)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            XCTAssertEqual(trace.snapshot().unlinks, 0)
            XCTAssertTrue(operation.recordDownstreamSettlement(true))
            XCTAssertEqual(operation.settingsCleanupState, .settled)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }

    func testActualAccountShortWriteFailureCleansSettingsWithoutLaunching() async throws {
        for profile in NativeClaudeProtocolProfile.allCases { try await withAccount(profile) { client, root in
            let trace = ClaudeSettingsTrace()
            let expected = profile == .pinned2_1_133 ? NativeClaudeWorkspaceSettingsOwner.content : Self.candidateContent
            var operations = self.tracedOperations(trace)
            operations.write = { descriptor, data in
                XCTAssertEqual(data, expected)
                return data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, 1) }
            }
            let (request, binding) = try self.requestAndBinding()
            do {
                try await client.generateWorkspace(request, binding: binding, settingsOperations: operations) { _ in XCTFail("No vendor output") }
                XCTFail("Short write was accepted")
            } catch { XCTAssertEqual(error as? NativeRuntimeError, .writeFailed) }
            let active = await client.active, retained = await client.workspaceOperation
            XCTAssertNil(active); XCTAssertNil(retained)
            XCTAssertEqual(trace.snapshot().closes.values.sorted(), [1, 1])
            XCTAssertEqual(trace.snapshot().unlinks, 1)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("neutral").path), [])
        } }
    }

    func testActualAccountCloseUnknownRetainsOriginalOperationOnRetry() async throws {
        try await withAccount { client, _ in
            let trace = ClaudeSettingsTrace()
            var operations = self.tracedOperations(trace)
            operations.close = { descriptor in
                trace.closed(descriptor)
                let result = Darwin.close(descriptor)
                return descriptor == trace.snapshot().file ? -1 : result
            }
            let (request, binding) = try self.requestAndBinding()
            do {
                try await client.generateWorkspace(request, binding: binding, settingsOperations: operations) { _ in XCTFail("Unknown settings emitted") }
                XCTFail("Unknown close was accepted")
            } catch { XCTAssertEqual(error as? NativeClaudeAccountError, .cleanupIncomplete) }
            let reserved = await client.workspaceOperation
            let original = try XCTUnwrap(reserved)
            XCTAssertFalse(original.settled)
            XCTAssertEqual(original.settingsCleanupState, .ownershipUnknown)
            let child = await client.active; XCTAssertNil(child)
            do { _ = try await client.readAccount(); XCTFail("Unknown settings released account admission") }
            catch { XCTAssertEqual(error as? NativeClaudeAccountError, .busy) }
            let stopped = await client.settleWorkspace(original)
            XCTAssertFalse(stopped)
            let retained = await client.workspaceOperation; XCTAssertTrue(retained === original)
            XCTAssertEqual(original.settingsCleanupState, .ownershipUnknown)
            XCTAssertEqual(trace.snapshot().closes.values.sorted(), [1, 1])
        }
    }

    func testActualAccountWriteAndUnlinkFailureCannotSettleOriginalOperation() async throws {
        try await withAccount { client, _ in
            let trace = ClaudeSettingsTrace()
            var operations = self.tracedOperations(trace)
            operations.write = { _, _ in -1 }
            operations.unlink = { _, _ in trace.unlinked(); return -1 }
            let (request, binding) = try self.requestAndBinding()
            do {
                try await client.generateWorkspace(request, binding: binding, settingsOperations: operations) { _ in XCTFail() }
                XCTFail("Unproven unlink was accepted")
            } catch { XCTAssertEqual(error as? NativeClaudeAccountError, .cleanupIncomplete) }
            let reserved = await client.workspaceOperation
            let original = try XCTUnwrap(reserved)
            XCTAssertEqual(original.settingsCleanupState, .ownershipUnknown)
            let stopped = await client.settleWorkspace(original); XCTAssertFalse(stopped)
            let retained = await client.workspaceOperation; XCTAssertTrue(retained === original)
            XCTAssertEqual(trace.snapshot().unlinks, 1)
        }
    }

    func testActualAccountCancellationAfterWriteCleansBeforeAnyLaunch() async throws {
        for profile in NativeClaudeProtocolProfile.allCases { try await withAccount(profile) { client, root in
            let trace = ClaudeSettingsTrace(), native = NativeClaudeWorkspaceSettingsOwner.Operations()
            let expected = profile == .pinned2_1_133 ? NativeClaudeWorkspaceSettingsOwner.content : Self.candidateContent
            var operations = self.tracedOperations(trace)
            operations.write = { descriptor, data in
                XCTAssertEqual(data, expected)
                let count = native.write(descriptor, data)
                withUnsafeCurrentTask { $0?.cancel() }
                return count
            }
            let (request, binding) = try self.requestAndBinding()
            do {
                try await client.generateWorkspace(request, binding: binding, settingsOperations: operations) { _ in XCTFail("Cancelled constructor emitted") }
                XCTFail("Cancelled settings preparation launched")
            } catch { XCTAssertTrue(error is CancellationError) }
            let active = await client.active, operation = await client.workspaceOperation
            XCTAssertNil(active); XCTAssertNil(operation)
            XCTAssertFalse(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
            XCTAssertEqual(trace.snapshot().unlinks, 1)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("neutral").path), [])
        } }
    }

    func testCandidateDiscoveryAndTextFactoriesSeeExactSettingsBeforeLaunch() async throws {
        let probe = ClaudeSettingsFactoryProbe()
        let factory: NativeClaudeAccountClient.AccountProcessFactory = { arguments, _ in
            guard arguments.filter({ $0 == "--settings" }).count == 1,
                  let index = arguments.firstIndex(of: "--settings"), arguments.indices.contains(index + 1) else {
                throw NativeClaudeAccountError.invalidRequest
            }
            let url = URL(fileURLWithPath: arguments[index + 1])
            var metadata = stat()
            guard lstat(url.path, &metadata) == 0 else { throw NativeClaudeAccountError.invalidRequest }
            probe.record(url: url, data: try Data(contentsOf: url), mode: metadata.st_mode & 0o777)
            throw NativeClaudeAccountError.invalidRequest // No vendor child is created.
        }
        try await withAccount(.candidate2_1_301, accountProcessFactory: factory) { client, root in
            do { _ = try await client.models(); XCTFail("Discovery factory refusal was accepted") }
            catch { XCTAssertEqual(error as? NativeClaudeAccountError, .invalidRequest) }
            XCTAssertEqual(probe.snapshot().count, 1)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("neutral").path), [])
        }
        try await withAccount(.candidate2_1_301, accountProcessFactory: factory) { client, root in
            let (request, _) = try self.requestAndBinding()
            do { try await client.generateText(request) { _ in XCTFail("No vendor output") }; XCTFail("Text factory refusal was accepted") }
            catch { XCTAssertEqual(error as? NativeClaudeAccountError, .invalidRequest) }
            XCTAssertEqual(probe.snapshot().count, 2)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("neutral").path), [])
        }
        for observation in probe.snapshot() {
            XCTAssertEqual(observation.data, Self.candidateContent)
            XCTAssertEqual(observation.mode, 0o600)
            XCTAssertFalse(FileManager.default.fileExists(atPath: observation.url.path))
        }
    }

    func testUnknownOwnerRetainsOriginalStateLeaseAfterClientIndependentDrop() throws {
        for profile in NativeClaudeProtocolProfile.allCases { try withDirectory { root in
            let trace = ClaudeSettingsTrace(), probe = ClaudeSettingsWeakLease()
            var operations = tracedOperations(trace)
            operations.close = { descriptor in
                trace.closed(descriptor)
                let result = Darwin.close(descriptor)
                return descriptor == trace.snapshot().file ? -1 : result
            }
            var owner: NativeClaudeWorkspaceSettingsOwner? = try ownerWithLease(root: root, probe: probe,
                                                                                protocolProfile: profile, operations: operations)
            weak var originalOwner = owner
            XCTAssertThrowsError(try owner?.createAndWrite())
            XCTAssertEqual(owner?.cleanup(), .ownershipUnknown)
            owner = nil
            XCTAssertNotNil(originalOwner)
            XCTAssertNotNil(probe.lease, "Unknown settings must retain the exact original state lease")
            XCTAssertFalse(try canAcquireFixtureLock(root))
            XCTAssertEqual(trace.snapshot().closes.values.sorted(), [1, 1])
        } }
    }

    func testProvenCleanupReleasesIndependentOriginalStateLease() throws {
        try withDirectory { root in
            let probe = ClaudeSettingsWeakLease()
            let owner = try ownerWithLease(root: root, probe: probe, operations: .init())
            try owner.createAndWrite()
            XCTAssertNotNil(probe.lease)
            XCTAssertFalse(try canAcquireFixtureLock(root))
            XCTAssertEqual(owner.cleanup(), .settled)
            XCTAssertNil(probe.lease)
            XCTAssertTrue(try canAcquireFixtureLock(root))
        }
    }

    private func ownerWithLease(root: URL, probe: ClaudeSettingsWeakLease,
                                protocolProfile: NativeClaudeProtocolProfile = .pinned2_1_133,
                                operations: NativeClaudeWorkspaceSettingsOwner.Operations) throws -> NativeClaudeWorkspaceSettingsOwner {
        let descriptor = Darwin.open(root.appendingPathComponent("lease-lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw NativeRuntimeError.launchFailed }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(descriptor); throw NativeRuntimeError.busy }
        let lease = NativeClaudeStateLease(descriptor)
        probe.lease = lease
        return .init(url: root.appendingPathComponent("settings.json"), lifetime: lease,
                     protocolProfile: protocolProfile, operations: operations)
    }
    private func canAcquireFixtureLock(_ root: URL) throws -> Bool {
        let descriptor = Darwin.open(root.appendingPathComponent("lease-lock").path, O_RDWR | O_CLOEXEC)
        guard descriptor >= 0 else { throw NativeRuntimeError.launchFailed }
        defer { Darwin.close(descriptor) }
        let acquired = flock(descriptor, LOCK_EX | LOCK_NB) == 0
        if acquired { _ = flock(descriptor, LOCK_UN) }
        return acquired
    }

    private func tracedOperations(_ trace: ClaudeSettingsTrace) -> NativeClaudeWorkspaceSettingsOwner.Operations {
        let native = NativeClaudeWorkspaceSettingsOwner.Operations()
        var operations = native
        operations.openDirectory = { url in let fd = native.openDirectory(url); trace.openedDirectory(fd); return fd }
        operations.create = { parent, name in let fd = native.create(parent, name); trace.created(fd); return fd }
        operations.close = { descriptor in trace.closed(descriptor); return native.close(descriptor) }
        operations.unlink = { parent, name in trace.unlinked(); return native.unlink(parent, name) }
        return operations
    }
    private func requestAndBinding() throws -> (NativeRuntimeGenerateRequest, NativeSubscriptionRunBinding) {
        let ticket = UUID().uuidString
        let request = try NativeRuntimeGenerateRequest(prompt: "fixture", provider: .init(kind: .claude,
            providerId: "claude", modelId: "default", baseUrl: ""), timeout: .seconds(10), subscriptionConnectionID: ticket)
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: NativeSubscriptionToolCatalog.readNames)
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in XCTFail("No tools"); return .init(success: false, output: "fixture") }
        return (request, .init(requestID: request.requestID, subscriptionConnectionID: ticket, workspace: workspace, isCurrent: { true }))
    }
    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let root = URL(fileURLWithPath: "/private/tmp/FusionClaudeSettings-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }
    private func withAccount(_ profile: NativeClaudeProtocolProfile = .pinned2_1_133,
                             accountProcessFactory: NativeClaudeAccountClient.AccountProcessFactory? = nil,
                             _ body: (NativeClaudeAccountClient, URL) async throws -> Void) async throws {
        let root = URL(fileURLWithPath: "/private/tmp/FusionClaudeSettingsAccount-" + UUID().uuidString)
        let base = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root)
        let launch = NativeClaudeAccountLaunch(directory: base.directory, environment: base.environment,
            prefixArguments: base.prefixArguments, lease: base.lease, protocolProfile: profile)
        let client = NativeClaudeAccountClient(launch: launch, accountProcessFactory: accountProcessFactory)
        defer { try? FileManager.default.removeItem(at: root) }
        do { try await body(client, root) }
        catch { _ = await client.disconnect(); throw error }
        _ = await client.disconnect()
    }
}

private final class ClaudeSettingsTrace: @unchecked Sendable {
    struct Snapshot {
        var directory: Int32?
        var file: Int32?
        var reused: Int32?
        var closes: [Int32: Int] = [:]
        var unlinks = 0
    }
    private let lock = NSLock()
    private var value = Snapshot()
    func snapshot() -> Snapshot { lock.withLock { value } }
    func openedDirectory(_ descriptor: Int32) { lock.withLock { if descriptor >= 0 { value.directory = descriptor } } }
    func created(_ descriptor: Int32) { lock.withLock { if descriptor >= 0 { value.file = descriptor } } }
    func reused(_ descriptor: Int32) { lock.withLock { value.reused = descriptor } }
    func closed(_ descriptor: Int32) { lock.withLock { value.closes[descriptor, default: 0] += 1 } }
    func unlinked() { lock.withLock { value.unlinks += 1 } }
}

private final class ClaudeSettingsWeakLease {
    weak var lease: NativeClaudeStateLease?
}

private final class ClaudeSettingsFactoryProbe: @unchecked Sendable {
    struct Observation {
        let url: URL
        let data: Data
        let mode: mode_t
    }
    private let lock = NSLock()
    private var observations: [Observation] = []
    func record(url: URL, data: Data, mode: mode_t) {
        lock.withLock { observations.append(.init(url: url, data: data, mode: mode)) }
    }
    func snapshot() -> [Observation] { lock.withLock { observations } }
}

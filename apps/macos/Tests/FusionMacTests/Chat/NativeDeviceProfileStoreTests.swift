import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

private struct FixedProjectGrantStore: ProjectGrantStoring {
    let document: ProjectGrantDocument?

    init(_ document: ProjectGrantDocument? = nil) { self.document = document }
    func load() async throws -> ProjectGrantDocument? { document }
    func replace(_: ProjectGrantRecord, expecting _: ProjectGrantRecord?) async throws -> Bool { false }
    func remove(_: ProjectGrantRecord) async throws -> Bool { false }
}

private actor LegacyDeviceProfileProvider: NativeDeviceProfileProviding {
    let ownerID = LocalProfileID()
    func bootstrap() async throws -> LocalProfileID { ownerID }
    func mintChatMutationID(for _: LocalProfileID) async throws -> NativeChatMutationID {
        try NativeChatMutationID(sequence: 1)
    }
}

final class NativeDeviceProfileStoreTests: XCTestCase {
    func testBarrieredFirstLaunchRaceCommitsOneOwnerAndRelaunchReusesIt() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("application", isDirectory: true)
        let bothMissed = expectation(description: "both bootstrap contenders saw no lock")
        bothMissed.expectedFulfillmentCount = 2
        let release = DispatchSemaphore(value: 0)
        let checkpoint: @Sendable (NativeDeviceProfileStore.Checkpoint) throws -> Void = { reached in
            guard reached == .coordinationMissing else { return }
            bothMissed.fulfill()
            guard release.wait(timeout: .now() + 3) == .success else {
                throw NativeDeviceProfileError.lockTimedOut
            }
        }
        let one = NativeDeviceProfileStore(rootURL: root, projectStorage: FixedProjectGrantStore(),
                                           checkpoint: checkpoint)
        let two = NativeDeviceProfileStore(rootURL: root, projectStorage: FixedProjectGrantStore(),
                                           checkpoint: checkpoint)
        let first = Task { try await one.bootstrapWithOrigin() }
        let second = Task { try await two.bootstrapWithOrigin() }
        await fulfillment(of: [bothMissed], timeout: 2)
        release.signal(); release.signal()

        let firstResult = try await first.value, secondResult = try await second.value
        let firstID = firstResult.profileID
        XCTAssertEqual(firstID, secondResult.profileID)
        XCTAssertEqual(Set([firstResult.origin, secondResult.origin]), Set([.created, .existing]))
        let relaunched = try await NativeDeviceProfileStore(
            rootURL: root, projectStorage: FixedProjectGrantStore()
        ).bootstrapWithOrigin()
        XCTAssertEqual(relaunched.profileID, firstID)
        XCTAssertEqual(relaunched.origin, .existing)
        XCTAssertEqual(try mode(root), 0o700)
        XCTAssertEqual(try mode(root.appendingPathComponent("device-profile.json")), 0o600)
        XCTAssertEqual(try mode(root.appendingPathComponent(".profile.lock")), 0o600)
    }

    func testExistingProjectGrantOwnerWinsUpgradeRace() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("application", isDirectory: true)
        let owner = LocalProfileID()
        let grants = try ProjectGrantDocument(profileID: owner, revision: 1, grants: [])
        let one = NativeDeviceProfileStore(rootURL: root, projectStorage: FixedProjectGrantStore(grants))
        let two = NativeDeviceProfileStore(rootURL: root, projectStorage: FixedProjectGrantStore(grants))
        async let first = one.bootstrapWithOrigin(), second = two.bootstrapWithOrigin()
        let values = try await [first, second]
        XCTAssertEqual(values.map(\.profileID), [owner, owner])
        XCTAssertEqual(Set(values.map(\.origin)), Set([.adoptedProjectGrant, .existing]))
    }

    func testPriorRootArtifactsSuppressAutomaticGuideWithoutBlockingProfileBootstrap() async throws {
        for artifact in ["accounts", "chats-v2", ".profile-interrupted.tmp"] {
            let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
            let root = try fixture.makeDirectory("application")
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(artifact, isDirectory: true),
                withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let store = NativeDeviceProfileStore(rootURL: root, projectStorage: FixedProjectGrantStore())
            let result = try await store.bootstrapWithOrigin()
            XCTAssertEqual(result.origin, .createdWithPriorData,
                "\(artifact) must not look like a pristine first run")
            let relaunched = try await store.bootstrapWithOrigin()
            XCTAssertEqual(relaunched.profileID, result.profileID)
            XCTAssertEqual(relaunched.origin, .existing)
        }
    }

    func testProfileAndGrantMismatchFailsClosedAndPreservesWinner() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("application", isDirectory: true)
        let initial = NativeDeviceProfileStore(rootURL: root, projectStorage: FixedProjectGrantStore())
        let winner = try await initial.bootstrap()
        let bytes = try Data(contentsOf: root.appendingPathComponent("device-profile.json"))
        let foreign = LocalProfileID()
        let grants = try ProjectGrantDocument(profileID: foreign, revision: 1, grants: [])
        do {
            _ = try await NativeDeviceProfileStore(
                rootURL: root, projectStorage: FixedProjectGrantStore(grants)
            ).bootstrap()
            XCTFail("Mismatched project owner was accepted")
        } catch { XCTAssertEqual(error as? NativeDeviceProfileError, .ownerConflict) }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("device-profile.json")), bytes)
        let relaunched = try await initial.bootstrap()
        XCTAssertEqual(relaunched, winner)
    }

    func testCorruptNewerAndMissingCoordinationArePreserved() async throws {
        let invalidRecords = [
            Data("broken".utf8),
            Data(#"{"lastChatMutationSequence":0,"profileID":"00000000-0000-0000-0000-000000000001","version":2}"#.utf8),
            Data(#"{"lastChatMutationSequence":0,"profileID":"00000000-0000-0000-0000-000000000001","profileID":"00000000-0000-0000-0000-000000000002","version":1}"#.utf8),
            Data(#"{"lastChatMutationSequence":0,"lastChatMutationSequence":1,"profileID":"00000000-0000-0000-0000-000000000001","version":1}"#.utf8),
            Data(#"{"lastChatMutationSequence":0,"profileID":"00000000-0000-0000-0000-000000000001","version":1,"version":1}"#.utf8),
        ]
        for replacement in invalidRecords {
            let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
            let root = fixture.root.appendingPathComponent("application", isDirectory: true)
            let store = NativeDeviceProfileStore(rootURL: root, projectStorage: FixedProjectGrantStore())
            _ = try await store.bootstrap()
            let file = root.appendingPathComponent("device-profile.json")
            try overwrite(replacement, at: file)
            do { _ = try await store.bootstrap(); XCTFail("Invalid profile was accepted") }
            catch {
                let accepted = [NativeDeviceProfileError.corrupt, .unsupportedSchema]
                XCTAssertTrue((error as? NativeDeviceProfileError).map(accepted.contains) ?? false)
            }
            XCTAssertEqual(try Data(contentsOf: file), replacement)
        }

        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("application", isDirectory: true)
        let store = NativeDeviceProfileStore(rootURL: root, projectStorage: FixedProjectGrantStore())
        _ = try await store.bootstrap()
        let file = root.appendingPathComponent("device-profile.json"), before = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: root.appendingPathComponent(".profile.lock"))
        do { _ = try await store.bootstrap(); XCTFail("Missing stable lock was repaired") }
        catch { XCTAssertEqual(error as? NativeDeviceProfileError, .unsafeStorage) }
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testConcurrentMutationIdentityMintingIsDurableUniqueAndOwnerBound() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("application", isDirectory: true)
        let one = NativeDeviceProfileStore(rootURL: root, projectStorage: FixedProjectGrantStore())
        let two = NativeDeviceProfileStore(rootURL: root, projectStorage: FixedProjectGrantStore())
        let owner = try await one.bootstrap()
        let sequences = try await withThrowingTaskGroup(of: UInt64.self, returning: [UInt64].self) { group in
            for index in 0..<40 {
                let store = index.isMultiple(of: 2) ? one : two
                group.addTask { try await store.mintChatMutationID(for: owner).sequence }
            }
            var values: [UInt64] = []
            for try await value in group { values.append(value) }
            return values.sorted()
        }
        XCTAssertEqual(sequences, Array(1...40).map(UInt64.init))
        let next = try await NativeDeviceProfileStore(
            rootURL: root, projectStorage: FixedProjectGrantStore()
        ).mintChatMutationID(for: owner).sequence
        XCTAssertEqual(next, 41)
        do { _ = try await one.mintChatMutationID(for: LocalProfileID()); XCTFail("Foreign owner minted identity") }
        catch { XCTAssertEqual(error as? NativeDeviceProfileError, .ownerConflict) }
    }

    func testReadChatMutationSequenceReturnsExactValuesWithoutChangingTheProfile() async throws {
        for sequence: UInt64 in [0, UInt64.max - 7, UInt64.max] {
            let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
            let root = fixture.root.appendingPathComponent("application-\(sequence)", isDirectory: true)
            let store = NativeDeviceProfileStore(rootURL: root, projectStorage: FixedProjectGrantStore())
            let owner = try await store.bootstrap()
            let file = root.appendingPathComponent("device-profile.json")
            if sequence != 0 {
                try overwrite(profileBytes(owner: owner, sequence: sequence), at: file)
            }
            let bytes = try Data(contentsOf: file)
            let identity = try fileIdentity(file)
            let provider: any NativeDeviceProfileProviding = store

            let firstRead = try await store.readChatMutationSequence(for: owner)
            let secondRead = try await provider.readChatMutationSequence(for: owner)
            XCTAssertEqual(firstRead, sequence)
            XCTAssertEqual(secondRead, sequence)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            XCTAssertEqual(try fileIdentity(file), identity)
        }
    }

    func testReadChatMutationSequenceRejectsWrongOwnerCorruptionAndUnsafeFileWithoutMutation() async throws {
        let wrongOwnerFixture = try ProjectDirectoryFixture(); defer { try? wrongOwnerFixture.remove() }
        let wrongOwnerRoot = wrongOwnerFixture.root.appendingPathComponent("application", isDirectory: true)
        let wrongOwnerStore = NativeDeviceProfileStore(
            rootURL: wrongOwnerRoot, projectStorage: FixedProjectGrantStore()
        )
        _ = try await wrongOwnerStore.bootstrap()
        let wrongOwnerFile = wrongOwnerRoot.appendingPathComponent("device-profile.json")
        let wrongOwnerBytes = try Data(contentsOf: wrongOwnerFile)
        let wrongOwnerIdentity = try fileIdentity(wrongOwnerFile)
        do {
            _ = try await wrongOwnerStore.readChatMutationSequence(for: LocalProfileID())
            XCTFail("A foreign owner read the profile mutation sequence")
        } catch { XCTAssertEqual(error as? NativeDeviceProfileError, .ownerConflict) }
        XCTAssertEqual(try Data(contentsOf: wrongOwnerFile), wrongOwnerBytes)
        XCTAssertEqual(try fileIdentity(wrongOwnerFile), wrongOwnerIdentity)

        let corruptFixture = try ProjectDirectoryFixture(); defer { try? corruptFixture.remove() }
        let corruptRoot = corruptFixture.root.appendingPathComponent("application", isDirectory: true)
        let corruptStore = NativeDeviceProfileStore(rootURL: corruptRoot, projectStorage: FixedProjectGrantStore())
        let corruptOwner = try await corruptStore.bootstrap()
        let corruptFile = corruptRoot.appendingPathComponent("device-profile.json")
        let corruptBytes = Data("broken profile".utf8)
        try overwrite(corruptBytes, at: corruptFile)
        let corruptIdentity = try fileIdentity(corruptFile)
        do {
            _ = try await corruptStore.readChatMutationSequence(for: corruptOwner)
            XCTFail("A corrupt profile supplied a mutation sequence")
        } catch { XCTAssertEqual(error as? NativeDeviceProfileError, .corrupt) }
        XCTAssertEqual(try Data(contentsOf: corruptFile), corruptBytes)
        XCTAssertEqual(try fileIdentity(corruptFile), corruptIdentity)

        let unsafeFixture = try ProjectDirectoryFixture(); defer { try? unsafeFixture.remove() }
        let unsafeRoot = unsafeFixture.root.appendingPathComponent("application", isDirectory: true)
        let unsafeStore = NativeDeviceProfileStore(rootURL: unsafeRoot, projectStorage: FixedProjectGrantStore())
        let unsafeOwner = try await unsafeStore.bootstrap()
        let unsafeFile = unsafeRoot.appendingPathComponent("device-profile.json")
        XCTAssertEqual(Darwin.chmod(unsafeFile.path, 0o644), 0)
        let unsafeBytes = try Data(contentsOf: unsafeFile)
        let unsafeIdentity = try fileIdentity(unsafeFile)
        do {
            _ = try await unsafeStore.readChatMutationSequence(for: unsafeOwner)
            XCTFail("An unsafe profile supplied a mutation sequence")
        } catch { XCTAssertEqual(error as? NativeDeviceProfileError, .unsafeStorage) }
        XCTAssertEqual(try Data(contentsOf: unsafeFile), unsafeBytes)
        XCTAssertEqual(try fileIdentity(unsafeFile), unsafeIdentity)
    }

    func testReadChatMutationSequenceDoesNotCreateMissingStorage() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let absentRoot = fixture.root.appendingPathComponent("absent-application", isDirectory: true)
        let absentStore = NativeDeviceProfileStore(
            rootURL: absentRoot, projectStorage: FixedProjectGrantStore()
        )
        do {
            _ = try await absentStore.readChatMutationSequence(for: LocalProfileID())
            XCTFail("A missing profile returned a mutation sequence")
        } catch { XCTAssertEqual(error as? NativeDeviceProfileError, .unavailable) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: absentRoot.path))

        let emptyRoot = try fixture.makeDirectory("empty-application")
        let emptyStore = NativeDeviceProfileStore(rootURL: emptyRoot, projectStorage: FixedProjectGrantStore())
        do {
            _ = try await emptyStore.readChatMutationSequence(for: LocalProfileID())
            XCTFail("An empty profile root returned a mutation sequence")
        } catch { XCTAssertEqual(error as? NativeDeviceProfileError, .unavailable) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: emptyRoot.path), [])

        let root = fixture.root.appendingPathComponent("application", isDirectory: true)
        let store = NativeDeviceProfileStore(rootURL: root, projectStorage: FixedProjectGrantStore())
        let owner = try await store.bootstrap()
        let file = root.appendingPathComponent("device-profile.json")
        let lock = root.appendingPathComponent(".profile.lock")
        try FileManager.default.removeItem(at: file)
        let lockBytes = try Data(contentsOf: lock)
        let lockIdentity = try fileIdentity(lock)
        do {
            _ = try await store.readChatMutationSequence(for: owner)
            XCTFail("A missing profile record returned a mutation sequence")
        } catch { XCTAssertEqual(error as? NativeDeviceProfileError, .unavailable) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try Data(contentsOf: lock), lockBytes)
        XCTAssertEqual(try fileIdentity(lock), lockIdentity)

        let missingLockRoot = fixture.root.appendingPathComponent("missing-lock-application", isDirectory: true)
        let missingLockStore = NativeDeviceProfileStore(
            rootURL: missingLockRoot, projectStorage: FixedProjectGrantStore()
        )
        let missingLockOwner = try await missingLockStore.bootstrap()
        let preservedProfile = missingLockRoot.appendingPathComponent("device-profile.json")
        let removedLock = missingLockRoot.appendingPathComponent(".profile.lock")
        let preservedBytes = try Data(contentsOf: preservedProfile)
        let preservedIdentity = try fileIdentity(preservedProfile)
        try FileManager.default.removeItem(at: removedLock)
        do {
            _ = try await missingLockStore.readChatMutationSequence(for: missingLockOwner)
            XCTFail("A profile without stable coordination supplied a mutation sequence")
        } catch { XCTAssertEqual(error as? NativeDeviceProfileError, .unsafeStorage) }
        XCTAssertEqual(try Data(contentsOf: preservedProfile), preservedBytes)
        XCTAssertEqual(try fileIdentity(preservedProfile), preservedIdentity)
        XCTAssertFalse(FileManager.default.fileExists(atPath: removedLock.path))
    }

    func testDefaultSequenceImportFailsClosedForExistingProfileProviders() async throws {
        let provider = LegacyDeviceProfileProvider()
        let owner = try await provider.bootstrap()
        let result = try await provider.bootstrapWithOrigin()
        XCTAssertEqual(result.profileID, owner)
        XCTAssertEqual(result.origin, .existing)
        do {
            _ = try await provider.readChatMutationSequence(for: owner)
            XCTFail("The compatibility default invented an import sequence")
        } catch { XCTAssertEqual(error as? NativeDeviceProfileError, .unavailable) }
    }

    func testTwoChildProcessesBootstrapOneDurableOwner() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let processes = try ["one", "two"].map {
            try worker(fixture: fixture.root, slot: $0, existingGrants: false)
        }
        defer { processes.forEach { if $0.isRunning { $0.terminate() } } }
        try await waitUntil {
            ["one", "two"].allSatisfy {
                FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("ready-\($0)").path)
            }
        }
        try Data([1]).write(to: fixture.root.appendingPathComponent("go"))
        try await waitUntil { processes.allSatisfy { !$0.isRunning } }
        XCTAssertTrue(processes.allSatisfy { $0.terminationStatus == 0 })
        let values = try ["one", "two"].map {
            try String(contentsOf: fixture.root.appendingPathComponent("result-\($0)"), encoding: .utf8)
        }
        XCTAssertEqual(Set(values).count, 1)
        XCTAssertNotNil(UUID(uuidString: try XCTUnwrap(values.first)))
    }

    func testTwoChildProcessUpgradeRaceAdoptsExistingGrantOwner() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let appRoot = fixture.root.appendingPathComponent("application", isDirectory: true)
        let projectsRoot = appRoot.appendingPathComponent("projects", isDirectory: true)
        try FileManager.default.createDirectory(
            at: appRoot,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let owner = LocalProfileID(), timestamp = Date(timeIntervalSince1970: 1_900_000_000)
        let grant = try ProjectGrantRecord(
            ownerID: owner, revision: 1, bookmark: Data([1]), displayName: "existing",
            createdAt: timestamp, updatedAt: timestamp
        )
        let grantStorage = ProjectGrantStorage(
            rootURL: projectsRoot, budget: ProjectResourceBudget()
        )
        let grantStored = try await grantStorage.replace(grant, expecting: nil)
        XCTAssertTrue(grantStored)
        let processes = try ["one", "two"].map {
            try worker(fixture: fixture.root, slot: $0, existingGrants: true)
        }
        defer { processes.forEach { if $0.isRunning { $0.terminate() } } }
        try await waitUntil {
            ["one", "two"].allSatisfy {
                FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("ready-\($0)").path)
            }
        }
        try Data([1]).write(to: fixture.root.appendingPathComponent("go"))
        try await waitUntil { processes.allSatisfy { !$0.isRunning } }
        XCTAssertTrue(processes.allSatisfy { $0.terminationStatus == 0 })
        let values = try ["one", "two"].map {
            try String(contentsOf: fixture.root.appendingPathComponent("result-\($0)"), encoding: .utf8)
        }
        XCTAssertEqual(values, [owner.rawValue.uuidString, owner.rawValue.uuidString])
    }

    func testDeviceProfileProcessWorker() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["FUSION_DEVICE_PROFILE_FIXTURE"],
              let slot = environment["FUSION_DEVICE_PROFILE_SLOT"] else { return }
        let fixture = URL(fileURLWithPath: path, isDirectory: true)
        try Data([1]).write(to: fixture.appendingPathComponent("ready-\(slot)"))
        try await waitUntil { FileManager.default.fileExists(atPath: fixture.appendingPathComponent("go").path) }
        let appRoot = fixture.appendingPathComponent("application", isDirectory: true)
        let projectStorage = ProjectGrantStorage(
            rootURL: appRoot.appendingPathComponent("projects", isDirectory: true),
            budget: ProjectResourceBudget()
        )
        let owner = try await NativeDeviceProfileStore(
            rootURL: appRoot, projectStorage: projectStorage
        ).bootstrap()
        try Data(owner.rawValue.uuidString.utf8).write(to: fixture.appendingPathComponent("result-\(slot)"))
    }

    private func overwrite(_ data: Data, at url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_TRUNC | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NativeDeviceProfileError.unavailable }
        defer { Darwin.close(fd) }
        try data.withUnsafeBytes { bytes in
            guard Darwin.write(fd, bytes.baseAddress, bytes.count) == bytes.count else {
                throw NativeDeviceProfileError.unavailable
            }
        }
        guard fsync(fd) == 0 else { throw NativeDeviceProfileError.unavailable }
    }

    private struct FileIdentity: Equatable {
        let device: UInt64
        let inode: UInt64
    }

    private func profileBytes(owner: LocalProfileID, sequence: UInt64) -> Data {
        Data("""
        {"lastChatMutationSequence":\(sequence),"profileID":"\(owner.rawValue.uuidString)","version":1}
        """.utf8)
    }

    private func fileIdentity(_ url: URL) throws -> FileIdentity {
        var info = stat()
        guard Darwin.lstat(url.path, &info) == 0 else { throw NativeDeviceProfileError.unavailable }
        return FileIdentity(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
    }

    private func mode(_ url: URL) throws -> mode_t {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw NativeDeviceProfileError.unavailable }
        return info.st_mode & 0o7777
    }

    private func worker(fixture: URL, slot: String, existingGrants: Bool) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = [
            "xctest", "-XCTest",
            "FusionMacTests.NativeDeviceProfileStoreTests/testDeviceProfileProcessWorker",
            Bundle(for: Self.self).bundleURL.path,
        ]
        var environment = ProcessInfo.processInfo.environment
        environment["FUSION_DEVICE_PROFILE_FIXTURE"] = fixture.path
        environment["FUSION_DEVICE_PROFILE_SLOT"] = slot
        environment["FUSION_DEVICE_PROFILE_EXISTING"] = existingGrants ? "1" : "0"
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while !condition() {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw NativeDeviceProfileError.lockTimedOut
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

import Foundation
import FusionCore
@testable import FusionMac
import XCTest

@MainActor
final class NativeDeviceRecoveryStartupTests: XCTestCase {
    func testFreshProfileOffersSetupGuideOnceAfterReadyAcrossWindows() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("application", isDirectory: true)
        let projects = RecoveryStartupProjectStore()
        let profile = NativeDeviceProfileStore(rootURL: root, projectStorage: projects)
        let device = NativeDeviceServices(rootURL: root, projectStorage: projects, profileStore: profile,
            chatServiceFactory: { owner in
                NativeChatLibraryService(ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage())
            })

        XCTAssertFalse(device.claimSetupGuideAutomaticOffer())
        await device.start()
        XCTAssertEqual(device.state, .ready)
        XCTAssertEqual(device.setupGuideAutoOfferProfileID, device.profileID)
        XCTAssertTrue(device.claimSetupGuideAutomaticOffer())
        XCTAssertNil(device.setupGuideAutoOfferProfileID)
        XCTAssertFalse(device.claimSetupGuideAutomaticOffer())

        let relaunched = NativeDeviceServices(rootURL: root, projectStorage: projects, profileStore: profile,
            chatServiceFactory: { owner in
                NativeChatLibraryService(ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage())
            })
        await relaunched.start()
        XCTAssertEqual(relaunched.state, .ready)
        XCTAssertNil(relaunched.setupGuideAutoOfferProfileID)
        XCTAssertFalse(relaunched.claimSetupGuideAutomaticOffer())
    }

    func testFailedFreshStartupDoesNotOfferGuideAfterRecovery() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("application", isDirectory: true)
        let projects = RecoveryStartupProjectStore()
        let profile = NativeDeviceProfileStore(rootURL: root, projectStorage: projects)
        let factory = RecoveryStartupFirstFailureFactory(profile: profile)
        let device = NativeDeviceServices(rootURL: root, projectStorage: projects, profileStore: profile,
            chatServiceFactory: { try factory.make(for: $0) })

        await device.start()
        guard case .failed = device.state else { return XCTFail("Initial factory failure was not published") }
        XCTAssertNil(device.setupGuideAutoOfferProfileID)
        XCTAssertFalse(device.claimSetupGuideAutomaticOffer())

        await device.start()
        XCTAssertEqual(device.state, .ready)
        XCTAssertNil(device.setupGuideAutoOfferProfileID)
        XCTAssertFalse(device.claimSetupGuideAutomaticOffer())
    }

    func testCorruptExistingProfileNeverOffersSetupGuide() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("application", isDirectory: true)
        let projects = RecoveryStartupProjectStore()
        let profile = NativeDeviceProfileStore(rootURL: root, projectStorage: projects)
        _ = try await profile.bootstrap()
        let file = root.appendingPathComponent("device-profile.json")
        let corrupt = Data("broken profile".utf8)
        try corrupt.write(to: file)
        let device = NativeDeviceServices(rootURL: root, projectStorage: projects, profileStore: profile,
            chatServiceFactory: { owner in
                NativeChatLibraryService(ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage())
            })

        await device.start()
        guard case .failed = device.state else { return XCTFail("Corrupt profile was published") }
        XCTAssertNil(device.profileID)
        XCTAssertNil(device.setupGuideAutoOfferProfileID)
        XCTAssertFalse(device.claimSetupGuideAutomaticOffer())
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }

    func testLowChatDiskWarningRequiresKnownFreeSpaceBelowOneGiB() {
        let threshold = 1_073_741_824
        XCTAssertFalse(NativeDeviceServices.chatStorageSpaceIsLow(availableBytes: nil))
        XCTAssertFalse(NativeDeviceServices.chatStorageSpaceIsLow(availableBytes: -1))
        XCTAssertFalse(NativeDeviceServices.chatStorageSpaceIsLow(availableBytes: threshold))
        XCTAssertTrue(NativeDeviceServices.chatStorageSpaceIsLow(availableBytes: threshold - 1))
    }

    func testFailedChatLoadRetriesSameServiceAndConcurrentStartsCoalesce() async throws {
        let owner = LocalProfileID()
        let profile = RecoveryStartupProfileProvider(owners: [owner])
        let storage = try RecoveryStartupToggleChatStore(owner: owner)
        let chat = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        let factory = RecoveryStartupChatFactory([chat])
        let device = NativeDeviceServices(
            projectStorage: RecoveryStartupProjectStore(),
            profileStore: profile,
            chatServiceFactory: { try factory.make(for: $0) }
        )

        await device.start()

        guard case .failed = device.state else { return XCTFail("Failed chat load was published") }
        XCTAssertNil(device.profileID)
        XCTAssertNil(device.projects)
        XCTAssertNil(device.chats)
        XCTAssertEqual(factory.callCount, 1)
        var loads = await storage.loadCount
        XCTAssertEqual(loads, 1)

        await storage.pauseNextLoadThenSucceed()
        let first = Task { @MainActor in await device.start() }
        await storage.waitUntilLoadPaused()
        let secondEntered = expectation(description: "second concurrent start called")
        let second = Task { @MainActor in
            secondEntered.fulfill()
            await device.start()
        }
        await fulfillment(of: [secondEntered], timeout: 2)
        await storage.releaseLoad()
        await first.value
        await second.value

        XCTAssertEqual(device.state, .ready)
        XCTAssertEqual(device.profileID, owner)
        let published = try XCTUnwrap(device.chats)
        XCTAssertTrue(published === chat)
        XCTAssertTrue(published.canMutate)
        XCTAssertFalse(published.isWriteRecoveryRequired)
        XCTAssertEqual(factory.callCount, 1)
        XCTAssertEqual(factory.requestedOwners, [owner])
        loads = await storage.loadCount
        XCTAssertEqual(loads, 2)
        let bootstraps = await profile.bootstrapCount
        XCTAssertEqual(bootstraps, 2)
    }

    func testRetryRejectsBootOwnerSwitchWithoutRecreatingChatAuthority() async throws {
        let firstOwner = LocalProfileID()
        let secondOwner = LocalProfileID()
        let profile = RecoveryStartupProfileProvider(owners: [firstOwner, secondOwner])
        let storage = try RecoveryStartupToggleChatStore(owner: firstOwner)
        let retainedChat = NativeChatLibraryService(
            ownerID: firstOwner,
            profile: profile,
            storage: storage
        )
        let factory = RecoveryStartupChatFactory([retainedChat])
        let device = NativeDeviceServices(
            projectStorage: RecoveryStartupProjectStore(),
            profileStore: profile,
            chatServiceFactory: { try factory.make(for: $0) }
        )

        await device.start()
        guard case .failed = device.state else { return XCTFail("Initial load unexpectedly succeeded") }
        await storage.succeed()
        await device.start()

        guard case .failed = device.state else { return XCTFail("Changed boot owner was published") }
        XCTAssertNil(device.profileID)
        XCTAssertNil(device.projects)
        XCTAssertNil(device.chats)
        XCTAssertEqual(factory.callCount, 1)
        XCTAssertEqual(factory.requestedOwners, [firstOwner])
        let loads = await storage.loadCount
        XCTAssertEqual(loads, 1)
        let bootstraps = await profile.bootstrapCount
        XCTAssertEqual(bootstraps, 2)
    }

    func testWrongOwnerFactoryResultIsNotRetainedAndCorrectedRetrySucceeds() async throws {
        let owner = LocalProfileID()
        let foreign = LocalProfileID()
        let profile = RecoveryStartupProfileProvider(owners: [owner])
        let foreignChat = NativeChatLibraryService(
            ownerID: foreign,
            profile: RecoveryStartupProfileProvider(owners: [foreign]),
            storage: NativeChatThreadMemoryStorage(
                document: try NativeChatLibraryDocument(ownerID: foreign)
            )
        )
        let correctedChat = NativeChatLibraryService(
            ownerID: owner,
            profile: profile,
            storage: NativeChatThreadMemoryStorage(
                document: try NativeChatLibraryDocument(ownerID: owner)
            )
        )
        let factory = RecoveryStartupChatFactory([foreignChat, correctedChat])
        let device = NativeDeviceServices(
            projectStorage: RecoveryStartupProjectStore(),
            profileStore: profile,
            chatServiceFactory: { try factory.make(for: $0) }
        )

        await device.start()

        guard case .failed = device.state else { return XCTFail("Wrong-owner chat service was published") }
        XCTAssertEqual(foreignChat.state, .loading)
        XCTAssertNil(device.profileID)
        XCTAssertNil(device.projects)
        XCTAssertNil(device.chats)
        XCTAssertEqual(factory.callCount, 1)

        await device.start()

        XCTAssertEqual(device.state, .ready)
        XCTAssertEqual(device.profileID, owner)
        let published = try XCTUnwrap(device.chats)
        XCTAssertTrue(published === correctedChat)
        XCTAssertEqual(factory.callCount, 2)
        XCTAssertEqual(factory.requestedOwners, [owner, owner])
    }

}

private actor RecoveryStartupProjectStore: ProjectGrantStoring {
    func load() -> ProjectGrantDocument? { nil }
    func replace(_: ProjectGrantRecord, expecting _: ProjectGrantRecord?) -> Bool { false }
    func remove(_: ProjectGrantRecord) -> Bool { false }
}

private actor RecoveryStartupProfileProvider: NativeDeviceProfileProviding {
    private let owners: [LocalProfileID]
    private var ownerIndex = 0
    private var highWater: UInt64
    private(set) var bootstrapCount = 0

    init(owners: [LocalProfileID], highWater: UInt64 = 0) {
        precondition(!owners.isEmpty)
        self.owners = owners
        self.highWater = highWater
    }

    func bootstrap() async throws -> LocalProfileID {
        bootstrapCount += 1
        defer { ownerIndex += 1 }
        return owners[min(ownerIndex, owners.count - 1)]
    }

    func mintChatMutationID(for ownerID: LocalProfileID) async throws -> NativeChatMutationID {
        guard owners.contains(ownerID), highWater < .max else {
            throw NativeDeviceProfileError.ownerConflict
        }
        highWater += 1
        return try NativeChatMutationID(sequence: highWater)
    }

    func readChatMutationSequence(for ownerID: LocalProfileID) async throws -> UInt64 {
        guard owners.contains(ownerID) else { throw NativeDeviceProfileError.ownerConflict }
        return highWater
    }

    func advanceChatMutationSequence(
        toAtLeast minimum: UInt64,
        for ownerID: LocalProfileID,
        reserving remaining: UInt64
    ) async throws -> UInt64 {
        guard owners.contains(ownerID), UInt64.max - max(highWater, minimum) >= remaining else {
            throw NativeDeviceProfileError.ownerConflict
        }
        highWater = max(highWater, minimum)
        return highWater
    }
}

private actor RecoveryStartupToggleChatStore: NativeChatThreadStoring {
    private enum Mode { case failing, pausedSuccess, success }

    private let owner: LocalProfileID
    private let document: NativeChatLibraryDocument
    private var mode = Mode.failing
    private var didPause = false
    private var pauseObservers: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var loadCount = 0

    init(owner: LocalProfileID) throws {
        self.owner = owner
        document = try NativeChatLibraryDocument(ownerID: owner)
    }

    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument {
        loadCount += 1
        guard ownerID == owner else { throw NativeChatLibraryError.wrongOwner }
        switch mode {
        case .failing:
            throw NativeChatLibraryError.unavailable
        case .success:
            return document
        case .pausedSuccess:
            didPause = true
            let observers = pauseObservers
            pauseObservers.removeAll()
            observers.forEach { $0.resume() }
            await withCheckedContinuation { releaseWaiters.append($0) }
            return document
        }
    }

    func mutate(
        ownerID _: LocalProfileID,
        mutationID _: NativeChatMutationID,
        mutation _: NativeChatStorageMutation
    ) throws -> NativeChatStorageMutationResult {
        throw NativeChatLibraryError.unavailable
    }

    func pauseNextLoadThenSucceed() {
        mode = .pausedSuccess
        didPause = false
    }

    func waitUntilLoadPaused() async {
        if didPause { return }
        await withCheckedContinuation { pauseObservers.append($0) }
    }

    func releaseLoad() {
        mode = .success
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func succeed() {
        mode = .success
    }
}

@MainActor
private final class RecoveryStartupChatFactory {
    private var services: [NativeChatLibraryService]
    private(set) var callCount = 0
    private(set) var requestedOwners: [LocalProfileID] = []

    init(_ services: [NativeChatLibraryService]) {
        self.services = services
    }

    func make(for owner: LocalProfileID) throws -> NativeChatLibraryService {
        callCount += 1
        requestedOwners.append(owner)
        guard !services.isEmpty else { throw NativeChatLibraryError.unavailable }
        return services.removeFirst()
    }
}

@MainActor
private final class RecoveryStartupFirstFailureFactory {
    private let profile: NativeDeviceProfileStore
    private var failed = false

    init(profile: NativeDeviceProfileStore) { self.profile = profile }

    func make(for owner: LocalProfileID) throws -> NativeChatLibraryService {
        if !failed {
            failed = true
            throw NativeChatLibraryError.unavailable
        }
        return NativeChatLibraryService(ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage())
    }
}

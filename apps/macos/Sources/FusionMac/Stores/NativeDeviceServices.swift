import Foundation
import FusionCore
import Observation
import OSLog

/// Boots the device-local owner before publishing any project or chat service.
/// Every process-wide local authority receives this exact immutable owner.
@MainActor
@Observable
final class NativeDeviceServices {
    typealias ChatServiceFactory = @MainActor @Sendable (LocalProfileID) async throws -> NativeChatLibraryService
    private enum StartupError: LocalizedError {
        case chatLibrary(String)

        var errorDescription: String? {
            switch self {
            case .chatLibrary(let message): message
            }
        }
    }

    enum State: Equatable {
        case loading
        case ready
        case failed(String)
    }

    private(set) var state: State = .loading
    private(set) var profileID: LocalProfileID?
    private(set) var setupGuideAutoOfferProfileID: LocalProfileID?
    private(set) var projects: NativeProjectServices?
    private(set) var chats: NativeChatLibraryService?
    private(set) var presentations: WorkspacePresentationCoordinator?
    private(set) var localWorker: NativeLocalWorkerTaskCoordinator?
    @ObservationIgnored private let presentationStorage: any WorkspacePresentationStoring
    @ObservationIgnored private let appRoot: URL
    static func chatStorageSpaceIsLow(availableBytes: Int?) -> Bool {
        guard let availableBytes, availableBytes >= 0 else { return false }
        return availableBytes < 1_024 * 1_024 * 1_024
    }

    func chatStorageSpaceIsLow() async -> Bool {
        let storage = appRoot.appendingPathComponent("chats-v2", isDirectory: true)
        let available = await Task.detached(priority: .utility) {
            try? storage.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        }.value
        return Self.chatStorageSpaceIsLow(availableBytes: available)
    }

    @ObservationIgnored private var retainedPresentations: WorkspacePresentationCoordinator?
    @ObservationIgnored private var retainedLocalWorker: NativeLocalWorkerTaskCoordinator?

    @ObservationIgnored private let budget: ProjectResourceBudget
    @ObservationIgnored private let projectStorage: any ProjectGrantStoring
    @ObservationIgnored private let profileStore: any NativeDeviceProfileProviding
    @ObservationIgnored private let chatServiceFactory: ChatServiceFactory
    @ObservationIgnored private let bindsLocalCitationStore: Bool
    @ObservationIgnored private let namedModelUsage: Bool
    @ObservationIgnored private let sshPTYRecords: NativeSSHPTYRecordStore?
    @ObservationIgnored private var didSweepSSHPTYRecords = false
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    @ObservationIgnored private var bootOwner: LocalProfileID?
    @ObservationIgnored private var retainedProjects: NativeProjectServices?
    @ObservationIgnored private var retainedChats: NativeChatLibraryService?
    @ObservationIgnored private var quitID: UUID?
    @ObservationIgnored private var quitCancellationTask: Task<Void, Never>?

    init(
        rootURL: URL? = nil,
        budget: ProjectResourceBudget = ProjectResourceBudget(),
        projectStorage: (any ProjectGrantStoring)? = nil,
        profileStore: (any NativeDeviceProfileProviding)? = nil,
        chatStorage: (any NativeChatThreadStoring)? = nil,
        chatServiceFactory: ChatServiceFactory? = nil,
        presentationStorage: (any WorkspacePresentationStoring)? = nil,
        sshPTYRecords: NativeSSHPTYRecordStore? = nil,
        namedModelUsage: Bool = false
    ) {
        self.sshPTYRecords = sshPTYRecords
        self.namedModelUsage = namedModelUsage
        let appRoot = rootURL ?? FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0].appendingPathComponent("com.obsidian-raven.fusion.mac.dev", isDirectory: true)
        // Keep an explicit physical root. URL standardization can replace
        // /private/tmp with /tmp, which descriptor-relative stores reject as a symlink.
        self.appRoot = rootURL ?? appRoot.standardizedFileURL
        if let presentationStorage { self.presentationStorage = presentationStorage }
        else if rootURL == nil, profileStore != nil || chatStorage != nil || chatServiceFactory != nil {
            self.presentationStorage = WorkspacePresentationMemoryStorage()
        } else {
            self.presentationStorage = WorkspacePresentationFileStorage(
                rootURL: appRoot.appendingPathComponent("presentation", isDirectory: true), budget: budget)
        }
        let grants = projectStorage ?? ProjectGrantStorage(
            rootURL: appRoot.appendingPathComponent("projects", isDirectory: true),
            budget: budget
        )
        self.budget = budget
        self.projectStorage = grants
        let profile = profileStore ?? NativeDeviceProfileStore(
            rootURL: appRoot,
            projectStorage: grants,
            budget: budget
        )
        self.profileStore = profile
        bindsLocalCitationStore = chatServiceFactory == nil && chatStorage == nil
        if let chatServiceFactory {
            self.chatServiceFactory = chatServiceFactory
        } else if let storage = chatStorage {
            self.chatServiceFactory = { owner in
                NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
            }
        } else {
            self.chatServiceFactory = { owner in
                NativeChatLibraryService(ownerID: owner, profile: profile,
                    storage: NativeChatFolderThreadStorage(rootURL: appRoot, owner: owner),
                    sidebarOrder: NativeSidebarOrderStore(
                        fileURL: appRoot.appendingPathComponent("sidebar/order.json")))
            }
        }
    }

    func start() async {
        guard quitID == nil else { return }
        if let task = quitCancellationTask { await task.value; return }
        if state == .ready { return }
        if let startupTask {
            await startupTask.value
            return
        }
        state = .loading
        setupGuideAutoOfferProfileID = nil
        let task = Task { [self] in
            defer { startupTask = nil }
            do {
                let bootstrap = try await profileStore.bootstrapWithOrigin()
                let owner = bootstrap.profileID
                guard quitID == nil else { throw NativeChatLibraryServiceError.shuttingDown }
                if let bootOwner, bootOwner != owner { throw NativeDeviceProfileError.ownerConflict }
                bootOwner = owner
#if FUSION_QA_PROFILE
                let projectServices = retainedProjects ?? NativeProjectServices(
                    profileID: owner, budget: budget, projectStorage: projectStorage,
                    sourceSaveRuntime: ProjectSourceSaveRuntime(
                        appRoot: appRoot.appendingPathComponent("source-saving", isDirectory: true), budget: budget))
#else
                let projectServices = retainedProjects ?? NativeProjectServices(
                    profileID: owner,
                    budget: budget,
                    projectStorage: projectStorage
                )
#endif
                guard try await projectServices.access.loadProfile() == owner else {
                    throw NativeDeviceProfileError.ownerConflict
                }
                guard quitID == nil else { throw NativeChatLibraryServiceError.shuttingDown }
                retainedProjects = projectServices
                let chatServices: NativeChatLibraryService
                if let retainedChats { chatServices = retainedChats }
                else {
                    chatServices = try await chatServiceFactory(owner)
                    guard chatServices.ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
                    if bindsLocalCitationStore { chatServices.bindLocalCitationStore(appRoot: appRoot) }
                    // Retain before load so a failed reconciliation can retry
                    // against the same local chat authority.
                    retainedChats = chatServices
                }
                if let quitID {
                    chatServices.beginShutdown(attemptID: quitID)
                    throw NativeChatLibraryServiceError.shuttingDown
                }
                if chatServices.state == .shuttingDown {
                    guard await chatServices.cancelShutdownAndWait(), quitID == nil else {
                        throw NativeChatLibraryServiceError.shuttingDown
                    }
                }
                await chatServices.load()
                guard quitID == nil else { throw NativeChatLibraryServiceError.shuttingDown }
                switch chatServices.state {
                case .ready:
                    break
                case .failed(let message):
                    throw StartupError.chatLibrary(message)
                case .loading:
                    throw NativeChatLibraryServiceError.notReady
                case .shuttingDown:
                    throw NativeChatLibraryServiceError.shuttingDown
                }

                let presentationServices = retainedPresentations ?? WorkspacePresentationCoordinator(
                    ownerID: owner, storage: presentationStorage)
                retainedPresentations = presentationServices
                await presentationServices.load()
                guard quitID == nil else { throw NativeChatLibraryServiceError.shuttingDown }
                if let protected = presentationServices.protectedChatThreadIDsForCleanup {
                    // Cleanup is best effort. An uncertain delete leaves the row
                    // intact and must not prevent the user's library from opening.
                    try? await chatServices.cleanupAbandonedEmptyChats(protectedThreadIDs: protected)
                }
                guard quitID == nil else { throw NativeChatLibraryServiceError.shuttingDown }
                // Construct exactly once per app lifetime. Worker setup errors
                // remain local to its panel and never make chat/project startup
                // fail or introduce a second storage namespace per window.
                let worker = retainedLocalWorker ?? NativeLocalWorkerTaskCoordinator(rootURL: appRoot)
                retainedLocalWorker = worker
                if chatServices.modelUsage == nil {
                    let usage = NativeModelUsageStore(rootURL: appRoot, ownerID: owner,
                        namedConnections: namedModelUsage)
                    await usage.load()
                    chatServices.modelUsage = usage
                }
                if bindsLocalCitationStore, chatServices.agentRunHistory == nil {
                    // The library's session is already held. Only this app
                    // can recover unfinished Side Chat receipts at startup.
                    let ledger = NativeAgentRunHistoryLedger(rootURL: appRoot, ownerID: owner)
                    try? await ledger.load()
                    chatServices.agentRunHistory = ledger
                }
                if chatServices.extensions == nil {
#if FUSION_QA_PROFILE
                    let extensions = NativeExtensionsStore(root: appRoot, owner: owner, credentials: NativeQAExtensionVault())
#else
                    let extensions = NativeExtensionsStore(root: appRoot, owner: owner)
#endif
                    await extensions.load()
                    chatServices.extensions = extensions
                }
                if let sshPTYRecords, !didSweepSSHPTYRecords {
                    didSweepSSHPTYRecords = true
                    await Task.detached(priority: .utility) {
                        let log = Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "SSHRecords")
                        do {
                            let result = try sshPTYRecords.migrateLegacyRecords()
                            if result.migrated > 0 || result.refused > 0 {
                                log.notice("SSH reconnect migration moved \(result.migrated, privacy: .public), retained \(result.refused, privacy: .public).")
                            }
                        } catch { log.error("SSH reconnect migration could not open private storage.") }
                    }.value
                }
                guard quitID == nil else { throw NativeChatLibraryServiceError.shuttingDown }
                profileID = owner
                projects = projectServices
                chats = chatServices
                presentations = presentationServices
                localWorker = worker
                setupGuideAutoOfferProfileID = bootstrap.origin == .created ? owner : nil
                state = .ready
            } catch {
                profileID = nil
                setupGuideAutoOfferProfileID = nil
                projects = nil
                chats = nil
                localWorker = nil
                state = .failed(Self.message(error))
            }
        }
        startupTask = task
        await task.value
    }

    func retry() {
        guard case .failed = state, startupTask == nil, quitID == nil else { return }
        Task { await start() }
    }

    /// MainActor ownership makes an automatic offer one-shot across windows.
    func claimSetupGuideAutomaticOffer() -> Bool {
        guard state == .ready, quitID == nil,
              let offered = setupGuideAutoOfferProfileID,
              let owner = profileID, offered == owner else { return false }
        setupGuideAutoOfferProfileID = nil
        return true
    }

    var nativeQuitRefusalReason: String? {
        if quitCancellationTask != nil {
            return "Fusion is still reopening local data after a cancelled Quit. Wait for that work to finish, then try Quit again."
        }
        if quitID != nil {
            return "Fusion's local data service is already preparing to close. Wait for that Quit attempt to finish or cancel it, then try again."
        }
        return nil
    }

    /// Registered before startup so the chat service participates in Quit
    /// even before a workspace has been published.
    func prepareForNativeQuit() -> NativeQuitPreparation? {
        guard quitID == nil, quitCancellationTask == nil else { return nil }
        let id = UUID()
        let attempt = QuitAttempt()
        return NativeQuitPreparation(hasUnsavedChanges: false,
            isCurrent: { [weak self] in
                guard let self, !attempt.cancelled else { return false }
                return attempt.frozen ? self.quitID == id : self.quitID == nil
            },
            freeze: { [weak self] in
                guard let self, self.quitID == nil, !attempt.frozen, !attempt.cancelled else { return false }
                attempt.frozen = true
                self.quitID = id
                self.retainedChats?.beginShutdown(attemptID: id)
                guard self.retainedLocalWorker?.prepareForQuit(id) ?? true else {
                    self.quitID = nil
                    attempt.frozen = false
                    return false
                }
                self.setupGuideAutoOfferProfileID = nil
                return true
            },
            cancel: { [weak self] in
                guard !attempt.cancelled else { return }
                attempt.cancelled = true
                if attempt.frozen { self?.cancelQuit(id) }
            },
            drain: { [weak self] in
                guard let self, attempt.frozen, !attempt.cancelled, self.quitID == id else { return false }
                if let task = self.startupTask { await task.value }
                guard self.quitID == id else { return false }
                if let chats = self.retainedChats {
                    chats.beginShutdown(attemptID: id)
                    guard await chats.drainShutdown() else { return false }
                    await chats.modelUsage?.flush()
                }
                if let worker = self.retainedLocalWorker {
                    guard await worker.drainForQuit(id) else { return false }
                }
                return self.quitID == id && self.startupTask == nil
            })
    }

    private func cancelQuit(_ id: UUID) {
        guard quitID == id, quitCancellationTask == nil else { return }
        // Startup may finish constructing a service while this task joins it.
        // Only a service retained before cancellation was frozen for this Quit.
        let frozenChats = retainedChats
        quitID = nil
        quitCancellationTask = Task { [self] in
            if let task = startupTask { await task.value }
            if let chats = frozenChats, !(await chats.cancelShutdownAndWait(attemptID: id)) {
                // Never unmount an already-published workspace: cancelled Quit
                // must preserve unsaved editor state. Its chat notice owns Retry.
                // A never-published startup instead retries the retained service.
                if state != .ready {
                    state = .failed("Fusion could not yet confirm a pending chat save. Your history is preserved. Try again to recover it.")
                }
                quitCancellationTask = nil
                return
            }
            retainedLocalWorker?.cancelQuit(id)
            quitCancellationTask = nil
            if state != .ready { await start() }
        }
    }

    private final class QuitAttempt {
        var frozen = false
        var cancelled = false
    }

    private static func message(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription
            ?? "Fusion could not open its device-local data. Nothing was reassigned or replaced."
    }
}

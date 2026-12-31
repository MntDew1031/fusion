import Foundation
import FusionCore
import Observation

@MainActor @Observable
final class NativeChatSyncDriver {
    struct Input: Equatable {
        let account: NativeAccountKey?
        let profile: LocalProfileID?
        let storage: ObjectIdentifier?
        let grant: UUID?
        let advertised: Bool
        let consented: Bool
        var needsFreshOptIn = false
        var shouldRestoreLegacyServer = false
    }

    private(set) var enabled = false
    private(set) var isSyncing = false
    private(set) var lastSync: Date?
    var notice: String? { enableNotice ?? syncNotice }
    var copyDetails: String? {
        guard notice != nil else { return nil }
        return Self.copyDetails(skippedReasons: skippedReasons,
                                appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")
    }
    var isEnabling: Bool { pendingEnable != nil }
    private(set) var signInAgainIssuer: NativeIssuer?
    private var enableNotice: String?
    private var syncNotice: String?
    private(set) var skippedReasons: [UUID: NativeChatSyncCoordinator.SkipReason] = [:]
    private(set) var trashed: [NativeChatSyncTombstone] = []
    private(set) var conflictReviews: [NativeChatSyncCoordinator.ConflictReview] = []
    @ObservationIgnored private var worker: NativeChatSyncCoordinator?
    @ObservationIgnored private var key: Input?
    private var pendingEnable: EnableRequest?

    private struct EnableRequest: Sendable {
        let id = UUID()
        let account: NativeAccountKey
        let binding: NativeChatSyncCoordinator.Binding
        let storage: ObjectIdentifier
        let freshOptIn: Bool
        let lease = NativeMemoryVault.Lease()
    }
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var nextCheck = Date.distantPast
    @ObservationIgnored private var storageID: ObjectIdentifier?

    func wantsChatSyncConsent(for account: NativeAccountKey, library: NativeChatLibraryService?) async -> Bool {
        guard let library, let storage = library.chatSyncStorage else { return false }
        let binding = NativeChatSyncCoordinator.Binding(key: account, profile: library.ownerID)
        let coordinator = NativeChatSyncCoordinator(storage: storage)
        let enabled = try? await coordinator.hasEnabledIntent(for: binding)
        return library.chatSyncStorage === storage && enabled == true
    }

    func needsChatSyncPermission(connection: NativeConnectionStore, library: NativeChatLibraryService?) -> Bool {
        let current = input(connection: connection, library: library)
        return key == current && enabled && current.advertised && !current.consented
    }

    func input(connection: NativeConnectionStore, library: NativeChatLibraryService?) -> Input {
        let account = connection.connected
        let hosted = connection.hostedSession.flatMap { $0.credentialKey == account?.credentialKey ? $0 : nil }
        return .init(account: account?.key, profile: library?.ownerID,
                     storage: library?.chatSyncStorage.map(ObjectIdentifier.init),
                     grant: hosted?.chatSyncGrantID,
                     advertised: hosted?.advertisesChatSync == true,
                     consented: hosted?.hasCurrentChatSyncConsent == true,
                     needsFreshOptIn: account.map { connection.needsFreshChatSyncOptIn(for: $0.issuer) } ?? false,
                     shouldRestoreLegacyServer: connection.canRestoreLegacySyncServer)
    }

    func activate(_ input: Input, connection: NativeConnectionStore, library: NativeChatLibraryService?,
                  restart: Bool = false) {
        let storage = library?.chatSyncStorage
        let id = storage.map(ObjectIdentifier.init)
        guard restart || input != key || id != storageID else { return }
        monitor?.cancel()
        if key?.account != input.account || key?.profile != input.profile || id != storageID {
            enabled = false; lastSync = nil; trashed = []; skippedReasons = [:]
            if pendingEnable != nil {
                finishEnable("The account or local profile changed. Turn on chat sync for the current selection.")
            } else if input.account != nil || signInAgainIssuer == nil {
                enableNotice = nil
                signInAgainIssuer = nil
            }
        }
        key = input
        isSyncing = false
        syncNotice = nil
        skippedReasons = [:]
        conflictReviews = []
        if storageID != id {
            worker = storage.map { NativeChatSyncCoordinator(storage: $0) }
            storageID = id
        }
        guard let worker, let profile = input.profile, let library else { return }
        if input.shouldRestoreLegacyServer {
            monitor = Task { [weak self, weak connection] in
                guard let issuer = try? await worker.enrolledLegacyIssuer(profile: profile),
                      self?.key == input, !Task.isCancelled else { return }
                connection?.restoreLegacySyncServer(issuer)
            }
            return
        }
        guard let account = input.account else { return }
        if input.needsFreshOptIn {
            enabled = false
            lastSync = nil
            trashed = []
            return
        }
        let binding = NativeChatSyncCoordinator.Binding(key: account, profile: profile)
        if connection.hostedSession?.handshake == nil, input.consented {
            connection.hostedSession?.checkConnection(checkEvents: false)
        }

        monitor = Task { [weak self, weak library, weak connection] in
            guard let self, let library, let connection else { return }
            do {
                let status = try await worker.status(for: binding)
                guard self.key == input, !Task.isCancelled else { return }
                self.apply(status)
            } catch {
                guard self.key == input, !Task.isCancelled else { return }
                self.record(error)
                return
            }
            guard input.advertised && input.consented, self.enabled else { return }
            self.nextCheck = .distantPast
            while !Task.isCancelled, self.key == input {
                if self.enabled, !self.isEnabling, self.nextCheck <= .now, library.isIdleForChatSync,
                   let hosted = connection.hostedSession, hosted.credentialKey == connection.connected?.credentialKey,
                   let client = hosted.chatSyncClient() {
                    self.isSyncing = true
                    self.nextCheck = .now + 300
                    do {
                        let status = try await worker.synchronize(binding: binding, client: client)
                        guard self.key == input, !Task.isCancelled else { return }
                        try await library.refreshAfterChatSync(excludingUnreadable: Set(status.skipped.keys))
                        guard self.key == input, !Task.isCancelled else { return }
                        self.apply(status)
                    } catch {
                        guard self.key == input, !Task.isCancelled else { return }
                        self.record(error)
                    }
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    func setEnabled(_ newValue: Bool, connection: NativeConnectionStore, library: NativeChatLibraryService?) {
        if isEnabling {
            if !newValue {
                if connection.phase == .signingIn { connection.cancelSignIn() }
                finishEnable("Chat sync approval was cancelled.")
            }
            return
        }
        signInAgainIssuer = nil
        enableNotice = nil
        if isSyncing {
            enableNotice = "Chat sync is in progress. Try again when it finishes."
            return
        }
        let readiness = connection.chatSyncReadiness
        if newValue, readiness != .ready && readiness != .needsHostedCheck {
            showEnableReadiness(readiness)
            return
        }
        guard let account = connection.connected?.key, let library, let storage = library.chatSyncStorage else {
            enableNotice = "Local chat storage is unavailable."
            return
        }
        let captured = input(connection: connection, library: library)
        activate(captured, connection: connection, library: library)
        guard let worker else {
            enableNotice = "Local chat storage is unavailable."
            return
        }
        let binding = NativeChatSyncCoordinator.Binding(key: account, profile: library.ownerID)
        if newValue {
            let request = EnableRequest(account: account, binding: binding, storage: ObjectIdentifier(storage),
                                        freshOptIn: captured.needsFreshOptIn)
            pendingEnable = request
            if readiness == .needsHostedCheck, let hosted = connection.hostedSession {
                enableNotice = "Checking the Cloud connection for chat sync…"
                hosted.checkConnection(checkEvents: false)
                Task { [weak self, weak connection, weak library] in
                    await hosted.waitForCurrentOperation()
                    guard let self, self.pendingEnable?.id == request.id,
                          let connection, let library else { return }
                    guard self.matches(request, connection: connection, library: library) else {
                        self.finishEnable("The account or local profile changed. Turn on chat sync for the current selection.")
                        return
                    }
                    let readiness = connection.chatSyncReadiness
                    if readiness == .ready {
                        self.requestApproval(request, connection: connection, library: library, worker: worker)
                    } else {
                        self.finishEnable(nil)
                        self.showEnableReadiness(readiness)
                    }
                }
            } else {
                requestApproval(request, connection: connection, library: library, worker: worker)
            }
            return
        }

        monitor?.cancel()
        isSyncing = true
        Task {
            do {
                let updated = try await worker.setEnabled(false, binding: binding, authorize: {})
                await library.refreshChatDeletionPolicy()
                guard key == captured else { return }
                apply(updated)
                activate(captured, connection: connection, library: library, restart: true)
            } catch {
                if key == captured { record(error) }
            }
        }
    }

    func showEnableReadiness(_ readiness: NativeConnectionStore.ChatSyncReadiness) {
        signInAgainIssuer = nil
        switch readiness {
        case .ready: break
        case .busy:
            enableNotice = "An account operation is in progress. Try again when it finishes."
        case .expired(let issuer):
            enableNotice = "Your sign-in has expired. Sign in again to turn on chat sync."
            signInAgainIssuer = issuer
        case .disconnected:
            enableNotice = "Sign in to a Cloud account to turn on chat sync."
        case .sessionChanged:
            enableNotice = "The account connection changed. Check the connection and try again."
        case .needsHostedCheck:
            enableNotice = "The Cloud connection could not be verified for chat sync. Check the connection and try again."
        case .unavailable:
            enableNotice = "Chat sync is unavailable on this server."
        }
    }

    func signInAgain(connection: NativeConnectionStore) {
        guard !connection.isBusy, let issuer = signInAgainIssuer,
              connection.connected.map({ $0.issuer == issuer }) ?? true else { return }
        signInAgainIssuer = nil
        enableNotice = nil
        connection.connect(to: issuer.rawValue)
    }

    private func requestApproval(_ request: EnableRequest, connection: NativeConnectionStore,
                                 library: NativeChatLibraryService, worker: NativeChatSyncCoordinator) {
        if connection.hostedSession?.hasCurrentChatSyncConsent == true {
            completeApproval(.approved, request: request, connection: connection, library: library, worker: worker)
        } else {
            enableNotice = "Waiting for approval in your browser…"
            connection.authorizeChatSync { [weak self, weak connection, weak library] result in
                guard let self, let connection, let library else { return }
                self.completeApproval(result, request: request, connection: connection, library: library, worker: worker)
            }
        }
    }

    private func matches(_ request: EnableRequest, connection: NativeConnectionStore, library: NativeChatLibraryService) -> Bool {
        connection.connected?.key == request.account && library.ownerID == request.binding.profile &&
            library.chatSyncStorage.map(ObjectIdentifier.init) == request.storage
    }

    private func completeApproval(_ result: NativeConnectionStore.ChatSyncApproval, request: EnableRequest,
                                  connection: NativeConnectionStore, library: NativeChatLibraryService,
                                  worker: NativeChatSyncCoordinator) {
        guard pendingEnable?.id == request.id else { return }
        if case .refused(let message) = result {
            finishEnable(message)
            return
        }
        enableNotice = "Finishing chat sync setup…"
        Task {
            while pendingEnable?.id == request.id {
                guard matches(request, connection: connection, library: library),
                      let hosted = connection.hostedSession,
                      hosted.credentialKey == connection.connected?.credentialKey else {
                    finishEnable("The account or local profile changed. Turn on chat sync for the current selection.")
                    return
                }
                let generation = hosted.chatSyncGrantID
                if hosted.handshake == nil {
                    hosted.checkConnection(checkEvents: false)
                    await hosted.waitForCurrentOperation()
                }
                guard pendingEnable?.id == request.id else { return }
                if connection.hostedSession?.chatSyncGrantID != generation { continue }
                guard let client = hosted.chatSyncClient() else {
                    if case .expired(let issuer) = connection.chatSyncReadiness {
                        finishEnable("Your sign-in has expired. Sign in again to turn on chat sync.")
                        signInAgainIssuer = issuer
                    } else if hosted.handshake == nil {
                        finishEnable("Chat sync permission was granted, but the Cloud connection could not be verified. Check the connection and try again.")
                    } else if !hosted.advertisesChatSync {
                        finishEnable("Chat sync is unavailable on this server.")
                    } else {
                        finishEnable("The server did not grant chat sync permission. Turn on the switch to try again.")
                    }
                    return
                }

                monitor?.cancel()
                do {
                    let status = try await worker.setEnabled(true, binding: request.binding,
                                                             authorize: client.authorize, selection: request.lease,
                                                             freshOptIn: request.freshOptIn)
                    await library.refreshChatDeletionPolicy()
                    guard pendingEnable?.id == request.id else { return }
                    guard matches(request, connection: connection, library: library) else {
                        finishEnable("The account or local profile changed. Turn on chat sync for the current selection.")
                        return
                    }
                    connection.confirmChatSyncOptIn(for: request.account)
                    finishEnable(nil)
                    apply(status)
                    activate(input(connection: connection, library: library), connection: connection, library: library, restart: true)
                } catch {
                    guard pendingEnable?.id == request.id else { return }
                    finishEnable(nil)
                    record(error)
                    enableNotice = syncNotice
                }
                return
            }
        }
    }

    private func finishEnable(_ message: String?) {
        pendingEnable?.lease.revoke()
        pendingEnable = nil
        enableNotice = message
    }

    func checkSoon() { nextCheck = .distantPast }

    var reviewedDeletions: [NativeChatSyncTombstone] {
        let eligible = Set(conflictReviews.lazy.filter { $0.reason == .deletionNeedsReview }.map(\.id))
        return trashed.filter { eligible.contains($0.chatId) }
    }

    func deleteReviewed(_ selected: [NativeChatSyncTombstone], connection: NativeConnectionStore,
                        library: NativeChatLibraryService?) {
        guard enabled, !isSyncing, !isEnabling, !connection.isBusy, let worker, let library,
              let account = connection.connected?.key,
              let client = connection.hostedSession?.chatSyncClient(),
              !selected.isEmpty, Set(selected.map(\.chatId)).count == selected.count,
              selected.allSatisfy(reviewedDeletions.contains) else { return }
        let binding = NativeChatSyncCoordinator.Binding(key: account, profile: library.ownerID)
        let captured = input(connection: connection, library: library)
        isSyncing = true
        Task {
            do {
                let status = try await worker.deleteReviewed(selected, binding: binding, client: client)
                guard key == captured else { return }
                try await library.refreshAfterChatSync(excludingUnreadable: Set(status.skipped.keys))
                guard key == captured else { return }
                apply(status)
            } catch {
                guard key == captured else { return }
                if let status = try? await worker.status(for: binding), key == captured { apply(status) }
                guard key == captured else { return }
                record(error)
            }
        }
    }

    func restore(_ deleted: NativeChatSyncTombstone, connection: NativeConnectionStore,
                 library: NativeChatLibraryService?) {
        guard enabled, !isSyncing, let worker, let library, let account = connection.connected?.key,
              let client = connection.hostedSession?.chatSyncClient() else { return }
        let binding = NativeChatSyncCoordinator.Binding(key: account, profile: library.ownerID)
        let captured = input(connection: connection, library: library)
        isSyncing = true
        Task {
            do {
                try await worker.undo(deleted, binding: binding, client: client)
                guard key == captured else { return }
                let status = try await worker.status(for: binding)
                try await library.refreshAfterChatSync(excludingUnreadable: Set(status.skipped.keys))
                guard key == captured else { return }
                apply(status)
                checkSoon()
            } catch {
                if key == captured { record(error) }
            }
        }
    }

    private func apply(_ status: NativeChatSyncCoordinator.Status) {
        enabled = status.enabled; lastSync = status.lastSync; trashed = status.trashed; isSyncing = false
        skippedReasons = status.skippedReasons
        conflictReviews = status.conflictReviews
        syncNotice = Self.skippedNotice(status.skipped)
    }

    static func skippedNotice(_ skipped: [UUID: String]) -> String? {
        guard !skipped.isEmpty else { return nil }
        let titles = skipped.map { id, title in
            let printable = title.unicodeScalars.filter {
                !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
            }
            let cleaned = String(String.UnicodeScalarView(printable)).trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? "Chat \(id.uuidString.lowercased())" : cleaned
        }.sorted()
        let count = titles.count
        let subject = count == 1 ? "1 chat" : "\(count) chats"
        let kept = count == 1 ? "It was kept on this Mac." : "They were kept on this Mac."
        return "\(subject) could not sync: \(titles.joined(separator: ", ")). \(kept)"
    }

    static func copyDetails(skippedReasons: [UUID: NativeChatSyncCoordinator.SkipReason], appBuild: String) -> String {
        let allowed = CharacterSet(charactersIn: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz.-")
        let build = !appBuild.isEmpty && appBuild.utf8.count <= 64 &&
            appBuild.unicodeScalars.allSatisfy { allowed.contains($0) } ? appBuild : "unknown"
        let entries = skippedReasons.sorted { $0.key.uuidString < $1.key.uuidString }
            .map { "\($0.key.uuidString.lowercased()): \($0.value.rawValue)" }
        return (["Fusion chat sync", "App build: \(build)", "Skipped chats:"] +
                (entries.isEmpty ? ["none"] : entries)).joined(separator: "\n")
    }

    private func record(_ error: Error) {
        isSyncing = false
        skippedReasons = [:]
        switch error {
        case NativeChatSyncError.snapshotPreparing(let retryAfter):
            nextCheck = .now + retryAfter
            syncNotice = "The server is preparing the chat snapshot. Sync will retry shortly."
        case NativeChatSyncError.wrongAccount:
            syncNotice = "This local library is already linked to another Cloud account."
        case NativeChatSyncError.unauthorized, NativeChatSyncError.forbidden:
            syncNotice = "Chat sync needs current account consent and write access."
        case NativeChatSyncError.disabled:
            syncNotice = "Chat sync is unavailable on this server."
        case NativeChatSyncError.ownerLimit(let details):
            syncNotice = details.notice
        case NativeChatSyncError.limit:
            syncNotice = "The chat data exceeds a sync limit. Local chats were kept."
        case NativeChatSyncError.operationExpired, NativeChatSyncError.operationConflict:
            syncNotice = "A pending chat sync needs review. The original request was kept."
        case let item as NativeChatSyncUnexpectedItem:
            let name = item.displayName.map { " (\($0))" } ?? ""
            syncNotice = "Chat sync stopped. The local chat folder has an unexpected item\(name). Local chats were kept."
        case NativeChatLibraryError.unsafeStorage:
            syncNotice = "Chat sync stopped. The local chat folder has unsafe ownership, permissions, or links. Local chats were kept."
        case NativeChatLibraryError.documentTooLarge:
            syncNotice = "Chat sync stopped. Local sync data exceeds its storage limit. Local chats were kept."
        case NativeChatLibraryError.invalidTitle:
            syncNotice = "Chat sync stopped. A local chat title is invalid. Local chats were kept."
        case let storage as NativeChatLibraryError:
            syncNotice = "Chat sync stopped. \(storage.localizedDescription)"
        case is DecodingError:
            syncNotice = "Chat sync stopped. Local sync metadata is unreadable. Local chats were kept."
        default:
            syncNotice = "Chat sync could not finish. Local chats were kept."
        }
    }
}

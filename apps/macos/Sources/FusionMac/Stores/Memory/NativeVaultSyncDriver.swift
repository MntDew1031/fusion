import Foundation
import FusionCore
import Observation

@MainActor @Observable
final class NativeVaultSyncDriver {
    struct Input: Equatable, Sendable {
        let profile: LocalProfileID?
        let selection: UUID?
        let generation: UUID?
        let canSync: Bool
        let needsHandshake: Bool
    }
    struct Session: Sendable {
        let coordinator: NativeVaultSyncCoordinator
        let access: NativeHostedSession.VaultAccess
        let check: NativeVaultSyncCoordinator.Check
    }

    private(set) var session: Session?
    private(set) var syncing = false
    private(set) var lastSync: Date?
    private(set) var status: NativeVaultSyncCoordinator.Status?
    private(set) var notice: String?
    @ObservationIgnored private(set) var archiveCapture = NativeVaultSyncArchiveCapture()
    @ObservationIgnored private var input: Input?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var nextCheck = Date.distantPast
    @ObservationIgnored private var review: UUID?
    @ObservationIgnored private var selectionLease: NativeMemoryVault.Lease?
    @ObservationIgnored private var selectionObserver: UUID?

    func key(profile: LocalProfileID?, connection: NativeConnectionStore,
             bookmarks: NativeMemoryGalaxyBookmarks) -> Input {
        let hosted = connection.hostedSession
        return Input(profile: profile, selection: profile.flatMap { bookmarks.record($0)?.id },
            generation: hosted?.vaultGrantID,
            canSync: hosted?.advertisesVaultSync == true && hosted?.hasCurrentVaultConsent == true,
            needsHandshake: hosted?.hasCurrentVaultConsent == true && hosted?.handshake == nil && hosted?.isBlocked == false)
    }

    func activate(_ key: Input, connection: NativeConnectionStore, vaults: NativeMemoryVaultAccess) {
        guard input != key else { return }
        input = key
        selectionLease?.revoke()
        selectionLease = nil
        if let selectionObserver { vaults.bookmarks.removeObserver(selectionObserver) }
        selectionObserver = nil
        monitor?.cancel()
        monitor = nil
        session = nil
        archiveCapture = NativeVaultSyncArchiveCapture()
        status = nil
        lastSync = nil
        notice = nil
        syncing = false
        review = nil
        guard let profile = key.profile, let id = key.selection,
              let record = vaults.grant(profile), record.id == id, let hosted = connection.hostedSession else { return }
        if key.needsHandshake {
            hosted.checkConnection(checkEvents: false)
            return
        }
        guard key.canSync else { return }
        do {
            let lease = NativeMemoryVault.Lease()
            let observer = try vaults.bookmarks.observe(record, owner: self) { lease.revoke() }
            selectionObserver = observer
            selectionLease = lease
            guard let access = hosted.vaultAccess(verifySelection: {
                try vaults.bookmarks.requireCurrent(record, profile: profile)
            }, selectionLease: lease) else { return }
            let binding = NativeVaultSyncJournal.Binding(issuer: access.key.issuer.rawValue,
                owner: access.key.ownerId, vaultID: id.uuidString.lowercased())
            let worker = try NativeVaultSyncCoordinator(binding: binding)
            let check: NativeVaultSyncCoordinator.Check = { [weak self, weak hosted] in
                guard !Task.isCancelled, self?.input == key, connection.hostedSession === hosted,
                      hosted?.vaultGrantID == access.generation, hosted?.hasCurrentVaultConsent == true else {
                    throw CancellationError()
                }
                try vaults.bookmarks.requireCurrent(record, profile: profile)
            }
            session = Session(coordinator: worker, access: access, check: check)
            nextCheck = .distantPast
            monitor = Task { [weak self] in
                var contentRevision = vaults.bookmarks.contentRevisions[profile]
                while !Task.isCancelled {
                    guard let self, self.input == key else { return }
                    let revision = vaults.bookmarks.contentRevisions[profile]
                    if revision != contentRevision {
                        self.nextCheck = min(self.nextCheck, .now + 0.5)
                        contentRevision = revision
                    }
                    if self.review == nil, !vaults.bookmarks.isLocalMovePaused(profile), self.nextCheck <= .now {
                        self.syncing = true
                        do {
                            try check()
                            let vault = try await vaults.vault(profile, matching: record)
                            let next = try await worker.synchronize(client: access.client, vault: vault,
                                publication: access.publication, check: check)
                            try check()
                            self.status = next
                            if !next.offline { self.lastSync = .now }
                            if next.movedToRecovery > 0 {
                                let count = next.movedToRecovery
                                self.notice = "\(count) \(count == 1 ? "note" : "notes") moved to Recently removed."
                            } else {
                                self.notice = next.restoredSnapshot ? "A complete hosted snapshot was verified." :
                                    next.recoveredOperation ? "An interrupted hosted operation was reconciled." : nil
                            }
                            if next.modifiedLocal {
                                vaults.bookmarks.noteDidChange(in: record)
                                contentRevision = vaults.bookmarks.contentRevisions[profile]
                            }
                        } catch is CancellationError {
                            if self.input == key { self.syncing = false }
                            return
                        } catch {
                            guard self.input == key, !Task.isCancelled else { return }
                            switch error {
                            case NativeVaultSyncError.serviceDisabled, NativeVaultSyncError.unauthorized, NativeVaultSyncError.forbidden:
                                hosted.disableVaultSync(access.generation)
                            case NativeVaultSyncError.operationExpired:
                                self.notice = "A journaled request expired. The original request is kept for manual review."
                            default:
                                self.notice = "Vault sync could not be verified. Local notes and any pending request were kept."
                            }
                            self.status = nil
                        }
                        guard self.input == key, !Task.isCancelled else { return }
                        self.syncing = false
                        self.nextCheck = .now + ((self.status?.queued ?? 0) > 0 && self.status?.offline == false ? 2 : 25)
                    }
                    do { try await Task.sleep(for: .milliseconds(500)) }
                    catch { return }
                }
            }
        } catch { notice = "Vault sync storage could not be verified." }
    }

    func discardArchiveReview() { archiveCapture = NativeVaultSyncArchiveCapture() }

    func checkSoon() { nextCheck = .distantPast }
    func beginReview() -> UUID? {
        guard session != nil, !syncing, review == nil else { return nil }
        let id = UUID()
        review = id
        return id
    }
    func endReview(_ id: UUID) {
        guard review == id else { return }
        review = nil
        checkSoon()
    }
}

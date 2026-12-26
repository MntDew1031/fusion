import AppKit
import Foundation
import FusionCore
import SwiftUI

struct NativeShareAvailabilityView: View {
    @Environment(NativeConnectionStore.self) private var connection

    var body: some View {
        if let hosted = connection.hostedSession {
            if hosted.shareServiceDisabled || (hosted.handshake != nil && !hosted.advertisesSharing) {
                Text("Sharing is off on this Cloud server").foregroundStyle(.secondary)
            } else if hosted.canRequestShareConsent {
                Button("Allow sharing…") { connection.authorizeSharing() }
                    .disabled(connection.isBusy || hosted.isRunning)
                Text("Review conversation links and manage Cloud citation evidence with separate consent.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Sharing requires a verified Cloud connection. Check the connection in Account settings.")
                    .foregroundStyle(.secondary)
            }
        } else {
            Text("Sharing requires a verified Cloud connection.").foregroundStyle(.secondary)
        }
    }
}

struct NativeShareReviewSheet: View {
    let review: NativeShareReview
    let hosted: NativeHostedSession
    let access: NativeHostedSession.ShareAccess
    let owner: LocalProfileID
    @Environment(NativeConnectionStore.self) private var connection
    @Environment(NativeChatLibraryService.self) private var chats
    @Environment(\.dismiss) private var dismiss
    @State private var expiration = NativeShareExpiration.week
    @State private var created: NativeShareLink?
    @State private var existing: NativeAccountShareLink?
    @State private var didLoadLinks = false
    @State private var notice: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(existing == nil ? "Share selected conversation text" : "Update shared conversation text").font(.headline)
            if canShowCreatedLink, let created {
                Text(verbatim: created.viewerURL.absoluteString).textSelection(.enabled)
                LabeledContent("Expires", value: created.expiresAt.formatted())
                Button("Copy link") {
                    guard canShowCreatedLink else { return }
                    notice = ChatUnfinishedResponseView.copy(created.viewerURL.absoluteString) ? "Link copied." : "Could not copy link."
                }
            } else {
                if isCurrentReview, let existing {
                    Text(verbatim: existing.viewerURL.absoluteString).textSelection(.enabled)
                    LabeledContent("Current expiry", value: existing.expiresAt.formatted())
                    Button("Copy existing link") {
                        guard isCurrentReview else { return }
                        notice = ChatUnfinishedResponseView.copy(existing.viewerURL.absoluteString) ? "Link copied." : "Could not copy link."
                    }
                    if access.client.supportsManagement {
                        Text("Updating replaces the existing snapshot with exactly the text below and renews its expiry. The link stays the same.")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("This server does not support updating or renewing share links from Mac yet.")
                            .foregroundStyle(.secondary)
                    }
                }
                Text("Anyone with the link can see the text below until the link expires or you revoke it.")
                    .foregroundStyle(.secondary)
                Text(verbatim: review.title).font(.subheadline.weight(.medium))
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(review.messages.enumerated()), id: \.offset) { _, message in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(message.role.rawValue.capitalized).font(.caption).foregroundStyle(.secondary)
                                Text(verbatim: message.text).textSelection(.enabled)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }.frame(height: 250)
                Picker("Link expires", selection: $expiration) {
                    ForEach(NativeShareExpiration.allCases, id: \.self) {
                        Text($0.rawValue.capitalized).tag($0)
                    }
                }.disabled(task != nil)
            }
            if !didLoadLinks {
                if task != nil { ProgressView("Checking existing share links…") }
                else { Button("Retry checking share links", action: loadExisting).disabled(!isCurrentReview) }
            }
            if let notice { Text(notice).font(.callout) }
            if !isCurrentReview {
                Text(hosted.shareServiceDisabled ? "Sharing is off on this Cloud server" : "This share review is no longer active.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(canShowCreatedLink ? "Done" : "Cancel", role: .cancel) { dismiss() }
                    .disabled(task != nil)
                Spacer()
                if created == nil {
                    Button(existing == nil ? "Create public link" : "Update snapshot and renew", action: publish)
                        .buttonStyle(.fusionProminent)
                        .disabled(task != nil || !isCurrentReview || !didLoadLinks ||
                                  (existing != nil && !access.client.supportsManagement))
                }
            }
        }
        .padding(20)
        .frame(width: 530)
        .onAppear(perform: loadExisting)
        .onDisappear { task?.cancel() }
    }

    private var isCurrentReview: Bool {
        connection.hostedSession === hosted && access.generation == hosted.shareGrantID && hosted.advertisesSharing &&
            hosted.hasCurrentShareConsent && chats.isReady && owner == chats.ownerID
    }

    private var canShowCreatedLink: Bool { created != nil && isCurrentReview }

    private func loadExisting() {
        guard task == nil, isCurrentReview, !didLoadLinks else { return }
        notice = nil
        task = Task {
            defer { task = nil }
            do {
                let links = try await access.client.listAccount()
                guard !Task.isCancelled, isCurrentReview else { return }
                let matches = links.filter { $0.source == .native && UUID(uuidString: $0.threadID) == review.threadID }
                guard matches.count <= 1 else { throw NativeShareError.invalidResponse }
                existing = matches.first
                didLoadLinks = true
            } catch {
                notice = hosted.presentShareError(error, generation: access.generation)
            }
        }
    }

    private func publish() {
        guard task == nil, isCurrentReview, didLoadLinks else { return }
        guard existing == nil || access.client.supportsManagement else { return }
        let chosenExpiry = expiration
        notice = nil
        task = Task {
            defer { task = nil }
            do {
                let link: NativeShareLink
                if let existing {
                    link = try await access.client.update(existing, review: review, expiration: chosenExpiry,
                                                          confirmation: NativeShareClient.updateConfirmation)
                } else {
                    link = try await access.client.create(review, expiration: chosenExpiry,
                                                          confirmation: NativeShareClient.createConfirmation)
                }
                guard !Task.isCancelled, isCurrentReview else { return }
                created = link
            } catch {
                notice = hosted.presentShareError(error, generation: access.generation)
            }
        }
    }
}

struct NativeHostedShareControls: View {
    @Environment(NativeConnectionStore.self) private var connection
    let hosted: NativeHostedSession
    let generation: UUID
    @State private var shares: [NativeAccountShareLink]?
    @State private var storage: NativeCitationStorage?
    @State private var notice: String?
    @State private var pendingRevoke: NativeAccountShareLink?
    @State private var showRevokeConfirmation = false
    @State private var showCleanupConfirmation = false
    @State private var task: Task<Void, Never>?

    var body: some View {
        NativeSettingSection("Share links", .sharing) {
            if supportsManagement {
                Text("Links for this account from Mac and Cloud. To replace a Mac snapshot, open the chat’s export review and choose Share link.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("This server lists native share links only. Managing Cloud links and renewing snapshots from Mac requires server support.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button("Refresh share links") { run({ try await $0.listAccount() }) { shares = $0 } }
                .disabled(task != nil)
            if let shares {
                if shares.isEmpty { Text("No active share links.").foregroundStyle(.secondary) }
                ForEach(shares, id: \.id) { share in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: share.title)
                        Text(share.source == .native ? "Mac · public snapshot" : "Cloud · approved accounts only")
                            .font(.caption).foregroundStyle(.secondary)
                        LabeledContent("Expires", value: share.expiresAt.formatted())
                        HStack {
                            Button("Copy link") {
                                guard isCurrentAccess else { return }
                                notice = ChatUnfinishedResponseView.copy(share.viewerURL.absoluteString) ? "Link copied." : "Could not copy link."
                            }
                            Button("Revoke…", role: .destructive) {
                                pendingRevoke = share
                                showRevokeConfirmation = true
                            }.disabled(task != nil)
                        }
                    }
                }
            }
        }
        .confirmationDialog("Revoke this share link?", isPresented: $showRevokeConfirmation, presenting: pendingRevoke) { share in
            Button("Revoke link", role: .destructive) {
                run({ try await $0.revoke(share) }) { _ in
                    shares?.removeAll { $0.id == share.id }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("People with this link will lose access.") }

        Section("Cloud citation evidence") {
            Button("Refresh citation storage") { run({ try await $0.citationStorage() }) { storage = $0 } }
                .disabled(task != nil)
            if let storage {
                LabeledContent("Evidence records", value: "\(storage.recordCount) of \(storage.maxRecords)")
                LabeledContent("Sources", value: "\(storage.sourceCount)")
                LabeledContent("Space used", value: "\(Self.bytes(storage.usedBytes)) of \(Self.bytes(storage.maxBytes))")
                Picker("Retention", selection: Binding(get: { self.storage?.retentionDays ?? storage.retentionDays }, set: { days in
                    guard days != self.storage?.retentionDays else { return }
                    run({ try await $0.setCitationRetention(days) }, publish: showChange)
                })) {
                    ForEach(storage.allowedRetentionDays, id: \.self) { Text("\($0) days").tag($0) }
                }
                Text("Shortening retention can immediately delete expired evidence.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Delete expired") { run({ try await $0.deleteExpiredCitations() }, publish: showChange) }
                Button("Delete all citation evidence…", role: .destructive) { showCleanupConfirmation = true }
            }
            if let notice { Text(notice).font(.callout) }
        }
        .disabled(task != nil)
        .confirmationDialog("Delete all Cloud citation evidence?", isPresented: $showCleanupConfirmation) {
            Button("Delete all citation evidence", role: .destructive) {
                run({ try await $0.deleteAllCitations(confirmation: NativeShareClient.deleteCitationConfirmation) },
                    publish: showChange)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently removes Cloud citation evidence for the current account. Your chat messages stay in place.")
        }
        .onDisappear { task?.cancel() }
    }

    private var isCurrentAccess: Bool {
        connection.hostedSession === hosted && generation == hosted.shareGrantID &&
            hosted.advertisesSharing && hosted.hasCurrentShareConsent
    }

    private var supportsManagement: Bool {
        isCurrentAccess && hosted.shareAccess()?.client.supportsManagement == true
    }

    private func run<Value: Sendable>(
        _ operation: @escaping @Sendable (NativeShareClient) async throws -> Value,
        publish: @escaping @MainActor (Value) -> Void
    ) {
        guard task == nil, isCurrentAccess, let access = hosted.shareAccess() else { return }
        notice = nil
        task = Task {
            defer { task = nil }
            do {
                let result = try await operation(access.client)
                guard !Task.isCancelled, isCurrentAccess, access.generation == hosted.shareGrantID else { return }
                publish(result)
            } catch {
                notice = hosted.presentShareError(error, generation: access.generation)
            }
        }
    }

    private func showChange(_ change: NativeCitationStorageChange) {
        storage = change.storage
        notice = "Evidence records removed: \(change.removedRecords)."
    }

    private static func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }
}

struct NativeLocalCitationStatus: View {
    let chats: NativeChatLibraryService
    @State private var legacyCount: Int?
    @State private var status: String?
    @State private var task: Task<Void, Never>?
    @State private var reviewedEpoch: UUID?
    @State private var deleteConfirmation = ""
    @State private var showingDeleteConfirmation = false

    var body: some View {
        Group {
            if let storage = chats.localCitationSnapshot {
                LabeledContent("Current profile", value: "\(storage.count) local citation receipts")
                Picker("Local retention", selection: Binding(
                    get: { chats.localCitationSnapshot?.retention ?? .thirtyDays },
                    set: { retention in run { try await chats.setLocalCitationRetention(retention) } }
                )) {
                    ForEach(NativeLocalCitationStore.Retention.allCases) { retention in
                        Text("\(retention.rawValue) days").tag(retention)
                    }
                }.disabled(task != nil || !chats.isReady)
                Text("Expired citation records are removed automatically.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Delete all local citations…", role: .destructive) {
                    reviewedEpoch = storage.epoch
                    deleteConfirmation = ""
                    showingDeleteConfirmation = true
                }.disabled(task != nil || !chats.isReady || storage.count == 0)
            }
            if chats.localCitationStorageUnavailable {
                Text("The local citation store needs attention.").foregroundStyle(.secondary)
            }
            if let legacyCount { LabeledContent("Older citations", value: "\(legacyCount) receipts") }
            Button("Count older citations") {
                run { legacyCount = try await chats.localCitationReceiptCount(reviewedOwner: chats.ownerID) }
            }.disabled(task != nil || !chats.isReady)
            Text("Older citations stay with their chat until you delete that chat.")
                .font(.caption).foregroundStyle(.secondary)
            if let status { Text(status).foregroundStyle(.secondary) }
        }
        .alert("Delete all local citations?", isPresented: $showingDeleteConfirmation) {
            TextField(NativeLocalCitationStore.deleteConfirmation, text: $deleteConfirmation)
                .accessibilityLabel("Delete all local citations confirmation")
            Button("Delete all local citations", role: .destructive) {
                guard let reviewedEpoch else { return }
                let confirmation = deleteConfirmation
                run {
                    try await chats.deleteAllLocalCitations(confirmation: confirmation, reviewedEpoch: reviewedEpoch)
                    status = "Local citation evidence removed."
                }
            }.disabled(deleteConfirmation != NativeLocalCitationStore.deleteConfirmation)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Type \(NativeLocalCitationStore.deleteConfirmation) to remove the local citation store. Your chats and their older citations will stay.")
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        task = Task {
            defer { task = nil }
            status = nil
            do { try await action() }
            catch { status = "The local citation request could not be completed." }
        }
    }
}

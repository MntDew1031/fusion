#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import Foundation
import FusionCore
import Observation

/// Read-only projection for one explicitly enabled Mac pair's local owner.
/// The caller retains this adapter and supplies a fence for that exact owner
/// lifetime. It neither grants sharing nor reads or writes the phone consent.
@MainActor
final class NativeMacWorkspaceCatalog {
    struct RemoteRuns {
        let models: @MainActor () -> NativeDeviceLinkHost.ModelCatalog
        let start: @MainActor (NativeDeviceLinkHost, NativePhoneRunRequest, @escaping @MainActor () -> Bool)
            async throws -> NativePhoneRunHandle
    }

    let remoteRuns: RemoteRuns?

    struct Reads {
        let isReady: @MainActor () -> Bool
        let projects: @MainActor () async throws -> [NativeDeviceLinkHost.ProjectChoice]
        let sources: @MainActor (Set<String>) async -> NativeLinkedLibraryCatalog.Sources?
        let historyVersion: @MainActor (UUID) -> NativeLinkedHistoryMessage.Version?
        let history: @MainActor (UUID, NativeLinkedHistoryMessage.Version, NativeChatLogicalHistoryPageCursor?) async throws
            -> NativeChatLogicalHistoryPage
        var trackChanges: @MainActor (@escaping @Sendable () -> Void) -> Void = { _ in }
    }

    private enum Admission: Equatable {
        case project(ProjectGrantRecord, folderKey: String)
        case projectless

        var projectID: String? {
            if case .project(let grant, _) = self { return grant.id.rawValue.uuidString.lowercased() }
            return nil
        }

        var folderKey: String? {
            if case .project(_, let key) = self { return key }
            return nil
        }

        func isShared(in ids: Set<String>) -> Bool {
            projectID.map(ids.contains) ?? true
        }
    }

    private let owner: LocalProfileID
    private let isCurrent: @MainActor () -> Bool
    private let sharedProjectIDs: @MainActor () -> Set<String>
    private let reads: Reads
    private var admittedHistory: [UUID: Admission] = [:]

    convenience init(owner: LocalProfileID, router: NativeSettingsWorkspaceRouter, projects: NativeProjectServices,
                     library: NativeChatLibraryService, isCurrent: @escaping @MainActor () -> Bool,
                     sharedProjectIDs: @escaping @MainActor () -> Set<String>, remoteRuns: RemoteRuns? = nil) {
        self.init(owner: owner, isCurrent: isCurrent, sharedProjectIDs: sharedProjectIDs, remoteRuns: remoteRuns, reads: .init(
            isReady: { library.ownerID == owner && library.isReady && library.usesFolderStorage && projects.recoveryState == .idle },
            projects: { try await NativeSettingsWorkspaceRouter.phoneProjects(profileID: owner, projectServices: projects) },
            sources: { shared in
                guard let sources = await router.linkedLibrarySources(profileID: owner, projectServices: projects,
                    library: library, sharedProjectIDs: shared),
                    let current = try? await projects.access.rememberedGrants(), projects.recoveryState == .idle else { return nil }
                // Bookmark resolution suspends. A replaced or revoked grant
                // cannot keep the reference obtained from its previous revision.
                let byID = Dictionary(grouping: current.filter { $0.ownerID == owner }, by: \.id)
                let verified = sources.projects.filter { source in
                    guard let matches = byID[source.grant.id], matches.count == 1 else { return false }
                    return matches[0] == source.grant
                }
                return .init(profile: sources.profile, projects: verified, chatHeads: sources.chatHeads,
                    activityByThreadID: sources.activityByThreadID)
            }, historyVersion: { library.linkedHistoryVersion(threadID: $0) },
            history: { try await library.linkedHistoryPage(threadID: $0, version: $1, before: $2) },
            trackChanges: { onChange in
                withObservationTracking {
                    _ = library.state
                    _ = library.threads
                    _ = library.archivedChatIDs
                    _ = router.linkedLibraryActivity(library)
                } onChange: { onChange() }
            }))
    }

    /// A synthetic seam for metadata and history fixtures, without opening an
    /// app, a project root, a protected credential, or a transport.
    init(owner: LocalProfileID, isCurrent: @escaping @MainActor () -> Bool,
         sharedProjectIDs: @escaping @MainActor () -> Set<String>, remoteRuns: RemoteRuns? = nil, reads: Reads) {
        self.owner = owner
        self.isCurrent = isCurrent
        self.sharedProjectIDs = sharedProjectIDs
        self.remoteRuns = remoteRuns
        self.reads = reads
    }

    private var isReady: Bool { !Task.isCancelled && isCurrent() && reads.isReady() }

    /// Observation is one-shot; the owner rearms it after checking its lifetime.
    func trackChanges(_ onChange: @escaping @Sendable () -> Void) {
        guard isCurrent() else { return }
        reads.trackChanges(onChange)
    }

    func projects() async throws -> [NativeDeviceLinkHost.ProjectChoice] {
        guard isReady else { throw NativeChatLibraryServiceError.staleSelection }
        let choices = try await reads.projects()
        guard isReady else { throw NativeChatLibraryServiceError.staleSelection }
        let shared = sharedProjectIDs()
        let groups = Dictionary(grouping: choices, by: \.id)
        return choices.compactMap { choice in
            guard choice.isEligible, groups[choice.id]?.count == 1 else { return nil }
            return .init(id: choice.id, name: choice.name, isAllowed: shared.contains(choice.id))
        }
    }

    var library: NativeDeviceLinkHost.Library {
        .init(isReady: { [weak self] in self?.isReady == true }, load: { [weak self] requested in
            await self?.load(requested: requested)
        }, wasExplained: { [weak self] in self?.isReady == true }, historyVersion: { [weak self] thread in
            self?.historyVersion(thread)
        }, readHistory: { [weak self] thread, version, before in
            guard let self else { throw NativeChatLibraryServiceError.staleSelection }
            return try await self.history(thread, version: version, before: before)
        })
    }

    private func load(requested: Set<String>) async -> NativeLinkedLibraryCatalog.Sources? {
        guard isReady, let choices = try? await projects(), isReady else {
            admittedHistory = [:]
            return nil
        }
        let allowed = sharedProjectIDs()
        let shared = requested.intersection(allowed).intersection(choices.map(\.id))
        // Revalidate projectless chats on every read. Keep admissions for
        // other still-shared folders until their own read or catalog refresh.
        admittedHistory = admittedHistory.filter {
            guard let id = $0.value.projectID else { return false }
            return allowed.contains(id) && !requested.contains(id)
        }
        guard let sources = await reads.sources(shared), isReady, sources.profile == owner else {
            admittedHistory = [:]
            return nil
        }
        let stillShared = shared.intersection(sharedProjectIDs())
        let groups = Dictionary(grouping: sources.projects.filter { $0.grant.ownerID == owner }, by: { $0.grant.id })
        let projects = sources.projects.filter { source in
            let grant = source.grant
            return grant.ownerID == owner && groups[grant.id]?.count == 1 && grant.mode == .readWrite && grant.allowsAgentReading &&
                stillShared.contains(grant.id.rawValue.uuidString.lowercased())
        }
        let byKey = Dictionary(grouping: projects, by: { $0.reference.key })
        let headsByID = Dictionary(grouping: sources.chatHeads.filter { $0.ownerID == owner }, by: \.id)
        var admissions: [UUID: Admission] = [:]
        let heads = sources.chatHeads.filter { head in
            guard headsByID[head.id]?.count == 1 else { return false }
            guard let reference = head.project else {
                let candidate = NativeLinkedLibraryCatalog.Sources(profile: owner,
                    projects: [], chatHeads: [head], activityByThreadID: [:])
                guard NativeLinkedLibraryCatalog.containsProjectlessHistoryChat(head.id, sources: candidate) else {
                    return false
                }
                admissions[head.id] = .projectless
                return true
            }
            guard let project = byKey[reference.key]?.sorted(by: {
                      $0.grant.id.rawValue.uuidString < $1.grant.id.rawValue.uuidString
                  }).first,
                  NativeLinkedLibraryCatalog.namedChat(head.id, inFolder: reference.key, profile: owner, heads: [head]) != nil else {
                return false
            }
            admissions[head.id] = .project(project.grant, folderKey: reference.key)
            return true
        }
        admittedHistory.merge(admissions, uniquingKeysWith: { _, current in current })
        return .init(profile: owner, projects: projects, chatHeads: heads,
            activityByThreadID: sources.activityByThreadID.filter { admissions[$0.key] != nil })
    }

    private func historyVersion(_ thread: UUID) -> NativeLinkedHistoryMessage.Version? {
        guard isReady, let admitted = admittedHistory[thread], admitted.isShared(in: sharedProjectIDs()) else { return nil }
        return reads.historyVersion(thread)
    }

    private func history(_ thread: UUID, version: NativeLinkedHistoryMessage.Version,
                         before: NativeChatLogicalHistoryPageCursor?) async throws -> NativeChatLogicalHistoryPage {
        guard historyVersion(thread) == version, let admitted = admittedHistory[thread],
              before.map({ $0.folderPosition.library == version.lifecycle && $0.folderPosition.threadID == thread &&
                  $0.folderPosition.revision == version.revision }) ?? true else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        let requestedFolders = Set(admitted.projectID.map { [$0] } ?? [])
        guard await load(requested: requestedFolders) != nil,
              admittedHistory[thread] == admitted, historyVersion(thread) == version else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        let page = try await reads.history(thread, version, before)
        guard isReady, admitted.isShared(in: sharedProjectIDs()),
              page.chunk.id == thread, page.chunk.revision == version.revision,
              page.chunk.project?.key == admitted.folderKey,
              await load(requested: requestedFolders) != nil,
              admittedHistory[thread] == admitted, historyVersion(thread) == version else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        return page
    }
}
#endif

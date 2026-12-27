import Foundation
import FusionCore

/// A local projection of the current shared library. The caller supplies one profile's current
/// chat metadata and already resolved project references.
struct NativeLinkedLibraryCatalog: Equatable, Sendable {
    struct ProjectSource: Sendable {
        let grant: ProjectGrantRecord
        let reference: NativeChatProjectReference
        /// A recorded use of the project, when available.
        let lastUsedAtMilliseconds: Int64?
    }

    struct ProjectRow: Equatable, Sendable {
        let projectID: String
        let legacyProjectID: String
        let name: String
    }

    enum Activity: String, Equatable, Sendable {
        case idle, running, needsApproval
    }

    /// One profile's current chats and folders, read together.
    struct Sources: Sendable {
        let profile: LocalProfileID
        let projects: [ProjectSource]
        let chatHeads: [NativeChatFolderMetadata]
        let activityByThreadID: [UUID: Activity]
    }

    struct ChatRow: Equatable, Sendable {
        let threadID: UUID
        let projectID: String?
        let title: String
        let updatedAtMilliseconds: Int64
        let activity: Activity
    }

    let hostID: String
    let projects: [ProjectRow]
    /// A nil project ID marks the separate projectless group.
    let chats: [ChatRow]
    /// A local indication that eligible shared folders exceeded the cap.
    let sharedProjectsTruncated: Bool

    private static let maximumProjects = 500
    private static let maximumChats = 300
    private static let maximumChatsPerProject = 20
    private static let maximumProjectlessChats = 50

    static func build(ids: NativeLinkedLibraryIDs, profile: LocalProfileID,
                      currentProjects: [ProjectSource], sharedProjectIDs: Set<String>,
                      chatHeads: [NativeChatFolderMetadata], activityByThreadID: [UUID: Activity])
        -> Self {
        let rankedProjects = eligibleProjects(ids: ids, profile: profile, currentProjects: currentProjects,
                                              sharedProjectIDs: sharedProjectIDs)
        let selectedProjects = rankedProjects.prefix(maximumProjects)
        let projectIDsByKey = Dictionary(uniqueKeysWithValues: selectedProjects.map {
            ($0.source.reference.key, $0.row.projectID)
        })

        var countsByProject: [String?: Int] = [:]
        var chats: [ChatRow] = []
        for chat in eligibleChats(chatHeads, profile: profile) {
            guard let projectID = placement(of: chat, projectIDsByKey: projectIDsByKey) else { continue }
            let limit = projectID == nil ? maximumProjectlessChats : maximumChatsPerProject
            guard countsByProject[projectID, default: 0] < limit else { continue }
            chats.append(row(chat, projectID: projectID, activityByThreadID: activityByThreadID))
            countsByProject[projectID, default: 0] += 1
            if chats.count == maximumChats { break }
        }

        return Self(hostID: ids.hostID, projects: selectedProjects.map { $0.row }, chats: chats,
                    sharedProjectsTruncated: rankedProjects.count > maximumProjects)
    }

    /// The chats of one project, or those without a project, newest first. Nil when the project is not shared:
    /// a position in the list never gives access.
    static func chats(in projectID: String?, before: Cursor?, limit: Int, ids: NativeLinkedLibraryIDs, sources: Sources,
                      sharedProjectIDs: Set<String>) -> (rows: [ChatRow], next: Cursor?)? {
        let projects = eligibleProjects(ids: ids, profile: sources.profile, currentProjects: sources.projects,
                                        sharedProjectIDs: sharedProjectIDs)
        let projectIDsByKey = Dictionary(uniqueKeysWithValues: projects.map { ($0.source.reference.key, $0.row.projectID) })
        if let projectID, !projectIDsByKey.values.contains(projectID) { return nil }
        let matching = eligibleChats(sources.chatHeads, profile: sources.profile).filter { chat in
            guard let place = placement(of: chat, projectIDsByKey: projectIDsByKey), place == projectID else { return false }
            return before.map { $0.precedes(chat) } ?? true
        }
        let selected = matching.prefix(limit)
        return (selected.map { row($0, projectID: projectID, activityByThreadID: sources.activityByThreadID) },
                matching.count > selected.count ? selected.last.map(Cursor.init(chat:)) : nil)
    }

    /// The last chat that a device has. It is checked in its exact form, because it comes back from the device.
    struct Cursor: Equatable, Sendable {
        let updatedAtMilliseconds: Int64
        let threadID: UUID

        init(chat: NativeChatFolderMetadata) {
            updatedAtMilliseconds = chat.updatedAtMilliseconds
            threadID = chat.id
        }

        init?(text: String) {
            let parts = text.split(separator: "_", omittingEmptySubsequences: false)
            guard parts.count == 2, let time = Int64(parts[0]), (0...NativeDeviceLinkWire.maximumSafeTimestamp).contains(time),
                  let id = UUID(uuidString: String(parts[1])) else { return nil }
            updatedAtMilliseconds = time
            threadID = id
            guard self.text == text else { return nil }
        }

        var text: String { "\(updatedAtMilliseconds)_\(threadID.uuidString.lowercased())" }

        fileprivate func precedes(_ chat: NativeChatFolderMetadata) -> Bool {
            if chat.updatedAtMilliseconds != updatedAtMilliseconds { return chat.updatedAtMilliseconds < updatedAtMilliseconds }
            return chat.id.uuidString > threadID.uuidString
        }
    }

    private static func eligibleProjects(ids: NativeLinkedLibraryIDs, profile: LocalProfileID, currentProjects: [ProjectSource],
                                         sharedProjectIDs: Set<String>) -> [(source: ProjectSource, row: ProjectRow)] {
        let ownGrants = Dictionary(grouping: currentProjects.filter { $0.grant.ownerID == profile },
                                  by: { $0.grant.id })
        let eligible = ownGrants.values.compactMap { sources -> (source: ProjectSource, row: ProjectRow)? in
            guard sources.count == 1, let source = sources.first else { return nil }
            let grant = source.grant
            let legacyID = grant.id.rawValue.uuidString.lowercased()
            guard sharedProjectIDs.contains(legacyID), grant.mode == .readWrite, grant.allowsAgentReading,
                  let name = projectName(grant.displayName) else { return nil }
            let row = ProjectRow(projectID: ids.projectID(source.reference, profile: profile),
                                 legacyProjectID: legacyID, name: name)
            return (source, row)
        }.sorted { left, right in
            let leftTime = left.source.lastUsedAtMilliseconds ?? Int64.min
            let rightTime = right.source.lastUsedAtMilliseconds ?? Int64.min
            if leftTime != rightTime { return leftTime > rightTime }
            return (left.row.projectID, left.row.legacyProjectID) < (right.row.projectID, right.row.legacyProjectID)
        }

        var folderKeys: Set<String> = []
        return eligible.filter { folderKeys.insert($0.source.reference.key).inserted }
    }

    static func historyGrant(projectID: String, threadID: UUID, ids: NativeLinkedLibraryIDs,
                             sources: Sources, sharedProjectIDs: Set<String>) -> ProjectRow? {
        guard let project = eligibleProjects(ids: ids, profile: sources.profile, currentProjects: sources.projects,
                                             sharedProjectIDs: sharedProjectIDs).first(where: { $0.row.projectID == projectID }),
              namedChat(threadID, inFolder: project.source.reference.key, profile: sources.profile,
                        heads: sources.chatHeads) != nil else { return nil }
        return project.row
    }

    /// A chat that a device names, by the same rule as the list: it must have a saved reference to this shared
    /// folder. That is enough for an older chat of unknown origin. A chat from sync is never listed or continued.
    static func namedChat(_ id: UUID, inFolder folderKey: String, profile: LocalProfileID,
                          heads: [NativeChatFolderMetadata]) -> NativeChatFolderMetadata? {
        eligibleChats(heads.filter { $0.id == id }, profile: profile).first { chat in
            placement(of: chat, projectIDsByKey: [folderKey: folderKey]) == .some(.some(folderKey))
        }
    }

    static func containsProjectlessHistoryChat(_ id: UUID, sources: Sources) -> Bool {
        eligibleChats(sources.chatHeads.filter { $0.id == id }, profile: sources.profile).contains {
            $0.project == nil && $0.madeElsewhere == false
        }
    }

    private static func eligibleChats(_ heads: [NativeChatFolderMetadata], profile: LocalProfileID) -> [NativeChatFolderMetadata] {
        Dictionary(grouping: heads.filter { $0.ownerID == profile }, by: \.id).values
            .compactMap { entries -> NativeChatFolderMetadata? in
                guard entries.count == 1, let chat = entries.first,
                      !chat.archived, chat.madeElsewhere != true else { return nil }
                return chat
            }.sorted { left, right in
                if left.updatedAtMilliseconds != right.updatedAtMilliseconds {
                    return left.updatedAtMilliseconds > right.updatedAtMilliseconds
                }
                return left.id.uuidString < right.id.uuidString
            }
    }

    /// The outer nil means that the chat is not listed, the inner one that it has no project.
    private static func placement(of chat: NativeChatFolderMetadata, projectIDsByKey: [String: String]) -> String?? {
        if let reference = chat.project {
            // Incoming sync never establishes a project reference. Older heads with a saved
            // reference can still be matched to a current local shared folder.
            guard let sharedID = projectIDsByKey[reference.key] else { return nil }
            return .some(sharedID)
        }
        // Without a saved project reference, only a positive local origin is sufficient.
        return chat.madeElsewhere == false ? .some(nil) : nil
    }

    private static func row(_ chat: NativeChatFolderMetadata, projectID: String?,
                            activityByThreadID: [UUID: Activity]) -> ChatRow {
        let clippedTitle = prefix(chat.displayTitle, fittingUTF8Bytes: 200)
        let title = clippedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled chat" : clippedTitle
        return ChatRow(threadID: chat.id, projectID: projectID, title: title,
                       updatedAtMilliseconds: chat.updatedAtMilliseconds, activity: activityByThreadID[chat.id] ?? .idle)
    }

    private static func projectName(_ label: String) -> String? {
        guard label != ".", label != "..", !label.contains("/"), !label.contains("\\") else { return nil }
        let name = prefix(label, fittingUTF8Bytes: 96)
        return name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : name
    }

    private static func prefix(_ value: String, fittingUTF8Bytes limit: Int) -> String {
        var remaining = limit
        var result = ""
        for character in value {
            let bytes = character.utf8.count
            guard bytes <= remaining else { break }
            result.append(character)
            remaining -= bytes
        }
        return result
    }
}

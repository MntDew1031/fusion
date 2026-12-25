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

    enum Activity: Equatable, Sendable {
        case idle, running, needsApproval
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
        let rankedProjects = eligible.filter { folderKeys.insert($0.source.reference.key).inserted }
        let selectedProjects = rankedProjects.prefix(maximumProjects)
        let projectIDsByKey = Dictionary(uniqueKeysWithValues: selectedProjects.map {
            ($0.source.reference.key, $0.row.projectID)
        })

        let ownChats = Dictionary(grouping: chatHeads.filter { $0.ownerID == profile }, by: \.id)
        let rankedChats = ownChats.values.compactMap { entries -> NativeChatFolderMetadata? in
            guard entries.count == 1, let chat = entries.first,
                  !chat.archived, chat.madeElsewhere != true else { return nil }
            return chat
        }.sorted { left, right in
            if left.updatedAtMilliseconds != right.updatedAtMilliseconds {
                return left.updatedAtMilliseconds > right.updatedAtMilliseconds
            }
            return left.id.uuidString < right.id.uuidString
        }

        var countsByProject: [String?: Int] = [:]
        var chats: [ChatRow] = []
        for chat in rankedChats {
            let projectID: String?
            let limit: Int
            if let reference = chat.project {
                // Incoming sync never establishes a project reference. Older heads with a saved
                // reference can still be matched to a current local shared folder.
                guard let sharedID = projectIDsByKey[reference.key] else { continue }
                projectID = sharedID
                limit = maximumChatsPerProject
            } else {
                // Without a saved project reference, only a positive local origin is sufficient.
                guard chat.madeElsewhere == false else { continue }
                projectID = nil
                limit = maximumProjectlessChats
            }

            guard countsByProject[projectID, default: 0] < limit else { continue }
            let clippedTitle = prefix(chat.displayTitle, fittingUTF8Bytes: 200)
            let title = clippedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Untitled chat" : clippedTitle
            chats.append(ChatRow(threadID: chat.id, projectID: projectID, title: title,
                                 updatedAtMilliseconds: chat.updatedAtMilliseconds,
                                 activity: activityByThreadID[chat.id] ?? .idle))
            countsByProject[projectID, default: 0] += 1
            if chats.count == maximumChats { break }
        }

        return Self(hostID: ids.hostID, projects: selectedProjects.map { $0.row }, chats: chats,
                    sharedProjectsTruncated: rankedProjects.count > maximumProjects)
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

import Foundation
import Observation
import FusionCore

@MainActor
extension WorkspaceStore {
    /// Output is only a lookup hint. The native project grant still admits every read.
    func toolSourceLocations(for record: NativeChatToolRecord, chatPaneID: UUID) -> [ChatToolSourceLocation] {
        guard record.toolName == "runCommand", let output = record.outcome?.output,
              let directory = record.relativePath,
              let project = associatedProject(for: chatPaneID), project.key == selectedChatProject?.key,
              projects?.selection != nil, let root = terminalStartDirectory else { return [] }
        return ChatToolSourceLocation.parse(output: output.excerpt, isTruncated: output.isTruncated,
                                            commandDirectory: directory, projectRootPath: root.path)
    }

    func openToolSourceLocation(_ location: ChatToolSourceLocation, record: NativeChatToolRecord,
                                chat: NativeChatPaneStore, chatPaneID: UUID,
                                threadID: UUID, selectionGeneration: UInt64) {
        let isCurrent = { [weak self, weak chat] in
            guard let self, let chat else { return false }
            return self.toolRecordIsCurrent(record, chat: chat, chatPaneID: chatPaneID,
                                            threadID: threadID, selectionGeneration: selectionGeneration) &&
                self.toolSourceLocations(for: record, chatPaneID: chatPaneID).contains(location)
        }
        guard isCurrent() else {
            errorMessage = "This result is no longer current. Open its chat and approved project again."
            return
        }
        openChatFileReference(location.reference, chat: chat, chatPaneID: chatPaneID,
                              threadID: threadID, selectionGeneration: selectionGeneration,
                              sourceLine: location.line, isOriginCurrent: isCurrent)
    }

    func toolMutationFileReference(for record: NativeChatToolRecord, chatPaneID: UUID) -> ChatFileReference? {
        guard let project = associatedProject(for: chatPaneID), project.key == selectedChatProject?.key,
              projects?.selection != nil else { return nil }
        return ChatToolMutationFileReference.parse(record)
    }

    func openToolMutationFile(_ reference: ChatFileReference, record: NativeChatToolRecord,
                              chat: NativeChatPaneStore, chatPaneID: UUID,
                              threadID: UUID, selectionGeneration: UInt64) {
        let isCurrent = { [weak self, weak chat] in
            guard let self, let chat else { return false }
            return self.toolRecordIsCurrent(record, chat: chat, chatPaneID: chatPaneID,
                                            threadID: threadID, selectionGeneration: selectionGeneration) &&
                self.toolMutationFileReference(for: record, chatPaneID: chatPaneID) == reference
        }
        guard isCurrent() else {
            errorMessage = "This result is no longer current. Open its chat and approved project again."
            return
        }
        openChatFileReference(reference, chat: chat, chatPaneID: chatPaneID,
                              threadID: threadID, selectionGeneration: selectionGeneration,
                              isOriginCurrent: isCurrent)
    }

    /// The transcript identifies a call. Only the local checkpoint supplies a path or bytes.
    struct ChatDeletion: Equatable {
        let id: UUID
        let path: ProjectRelativePath
        let isDirectory: Bool
        let isVerified: Bool
    }

    func chatDeletion(for record: NativeChatToolRecord, chat: NativeChatPaneStore, paneID: UUID,
                      threadID: UUID, generation: UInt64, selection: ProjectSelectionContext) async throws -> ChatDeletion? {
        guard record.toolName == "trashPath" || record.toolName == "runCommand",
              chatAgentProject(for: paneID)?.selection == selection,
              toolRecordIsCurrent(record, chat: chat, chatPaneID: paneID, threadID: threadID,
                                  selectionGeneration: generation) else { return nil }
        let key = NativeProjectCheckpointStore.ProjectKey(profileID: selection.profileID, rootIdentity: selection.rootIdentity)
        guard let saved = try await projectCheckpoints.lookupDeletion(project: key, chatID: threadID.uuidString,
            turnID: record.executionID, callID: record.callID),
              saved.files.count == 1, let entry = saved.files.first, entry.before.data != nil,
              !Task.isCancelled, chatAgentProject(for: paneID)?.selection == selection,
              toolRecordIsCurrent(record, chat: chat, chatPaneID: paneID, threadID: threadID,
                                  selectionGeneration: generation) else { return nil }
        return ChatDeletion(id: saved.id, path: entry.before.path, isDirectory: entry.before.isDirectory,
                            isVerified: saved.isVerified)
    }

    func undoChatDeletion(_ deletion: ChatDeletion, record: NativeChatToolRecord, chat: NativeChatPaneStore,
                          paneID: UUID, threadID: UUID, generation: UInt64, selection: ProjectSelectionContext,
                          services: NativeProjectServices) async throws {
        guard let owner = chatAgentProject(for: paneID) else { throw ProjectAccessError.staleSelection }
        func current() -> Bool {
            !Task.isCancelled && !isClosed && !isInputFrozen && !hasPendingConfirmation && !chat.isRunning &&
                isPaneVisible(paneID) && chatAgentProject(for: paneID) === owner && owner.selection == selection &&
                toolRecordIsCurrent(record, chat: chat, chatPaneID: paneID, threadID: threadID,
                                    selectionGeneration: generation)
        }
        guard current(), try await chatDeletion(for: record, chat: chat, paneID: paneID, threadID: threadID,
            generation: generation, selection: selection) == deletion, current() else {
            throw ProjectAccessError.staleSelection
        }
        let url = try await owner.reviewedFileWriteURL(for: selection)
        guard current() else { throw ProjectAccessError.staleSelection }
        let session = try NativeProjectCheckpointSession(url: url, selection: selection, store: projectCheckpoints)
        defer { session.fence.revoke() }
        // Directory recovery also affects descendants, beyond an exact-path editor hold.
        let lease = try deletion.isDirectory
            ? services.acquireAgentCommand(selection: selection)
            : services.acquireReviewedFileWrite(selection: selection, paths: [deletion.path])
        defer { lease.release() }
        let admitted = withObservationTracking {
            current()
        } onChange: { [fence = session.fence] in
            fence.revoke()
        }
        guard admitted else {
            lease.settle(.noCommit)
            throw ProjectAccessError.staleSelection
        }
        do {
            try await session.undoDeletion(id: deletion.id, chatID: threadID.uuidString,
                                           turnID: record.executionID, callID: record.callID)
        } catch {
            if case NativeProjectCheckpointFiles.Failure.publicationUnknown = error {
                lease.settle(.mayHaveChanged)
                NativeGitSession.workingTreeChanged(root: selection.rootIdentity)
            } else {
                lease.settle(.noCommit)
            }
            throw error
        }
        lease.settle(.mayHaveChanged)
        NativeGitSession.workingTreeChanged(root: selection.rootIdentity)
    }

    private func toolRecordIsCurrent(_ record: NativeChatToolRecord, chat: NativeChatPaneStore,
                                     chatPaneID: UUID, threadID: UUID, selectionGeneration: UInt64) -> Bool {
        chatStore(for: chatPaneID) === chat &&
            chat.selectedThreadID == threadID && chat.selectionGeneration == selectionGeneration &&
            chat.transcriptItems.contains { item in
                guard case .toolHistory(_, let rows) = item else { return false }
                return rows.contains { $0.record == record }
            }
    }
}

enum ChatToolMutationFileReference {
    enum Receipt {
        case created(ChatFileReference)
        case updated(ChatFileReference)
        case moved(source: ChatFileReference, destination: ChatFileReference)
        case trashed(ChatFileReference)

        var fileReference: ChatFileReference? {
            switch self {
            case .created(let file), .updated(let file), .moved(_, let file): file
            case .trashed: nil
            }
        }
    }

    static func parse(_ record: NativeChatToolRecord) -> ChatFileReference? {
        receipt(for: record)?.fileReference
    }

    static func receipt(for record: NativeChatToolRecord) -> Receipt? {
        guard let path = record.relativePath,
              record.outcome?.status == .completed,
              let output = record.outcome?.output, !output.isTruncated, !output.sourceTruncated else { return nil }
        let data = Data(output.excerpt.utf8)
        switch record.toolName {
        case "createFile", "replaceFile", "editFile":
            guard let reference = writtenFileReference(data, path: path) else { return nil }
            return record.toolName == "createFile" ? .created(reference) : .updated(reference)
        case "movePath", "trashPath":
            guard record.review.map({ $0.disposition == .acceptedForThisAttempt }) ?? true,
                  let source = ChatFileReference.fromGitPath(Data(path.utf8)),
                  let mutation = try? NativeSubscriptionMutationReceipt.recordedPathMutation(data,
                    toolName: record.toolName, path: path, reviewedDestination: record.review?.action.destination) else { return nil }
            switch mutation {
            case .move(let destination):
                guard NativeWorkspaceToolLimits.validPath(destination),
                      let file = ChatFileReference.fromGitPath(Data(destination.utf8)), file != source else { return nil }
                return .moved(source: source, destination: file)
            case .trash:
                return .trashed(source)
            }
        default: return nil
        }
    }

    private static func writtenFileReference(_ data: Data, path: String) -> ChatFileReference? {
        guard let receipt = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              receipt["status"] as? String == "written-and-verified",
              let receiptPath = receipt["path"] as? String,
              receiptPath.utf8.elementsEqual(path.utf8) else { return nil }

        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        let encoded = components.compactMap { $0.addingPercentEncoding(withAllowedCharacters: unreserved) }
        guard encoded.count == components.count, let url = URL(string: encoded.joined(separator: "/")),
              let reference = ChatFileReference.parse(url),
              reference.relativeComponents.joined(separator: "/").utf8.elementsEqual(path.utf8) else { return nil }
        return reference
    }
}

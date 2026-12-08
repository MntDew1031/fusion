import Foundation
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
    static func parse(_ record: NativeChatToolRecord) -> ChatFileReference? {
        guard ["createFile", "replaceFile", "editFile"].contains(record.toolName),
              let path = record.relativePath,
              record.outcome?.status == .completed,
              let output = record.outcome?.output, !output.isTruncated, !output.sourceTruncated,
              let data = output.excerpt.data(using: .utf8),
              let receipt = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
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

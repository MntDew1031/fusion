import Foundation
import FusionCore

/// Read position bound to one folder-store presentation.
struct NativeChatLogicalHistoryPageCursor: Equatable, Sendable {
    struct FolderPosition: Equatable, Sendable {
        let library: UUID
        let threadID: UUID
        let revision: UInt64
        let before: Int64
    }

    let folderPosition: FolderPosition

    init(folder position: FolderPosition) {
        folderPosition = position
    }
}

struct NativeChatLogicalHistoryPage: Equatable, Sendable {
    let chunk: NativeChatThreadRecord
    let earlier: NativeChatLogicalHistoryPageCursor?
    let hasNewerMessages: Bool
    var phoneOrigins: [UUID: NativeLinkedPhoneOrigin] = [:]
}

import Foundation

struct NativeGitWorktreeRequest: Equatable, Sendable {
    enum Action: Equatable, Sendable { case create, remove }
    let action: Action
    let branch: String?
    let entry: NativeGitWorktreeSnapshot.Entry?
    let destinationGrantID: UUID
}

import Foundation

/// Exact native request facts. It carries no file contents or reusable approval.
struct BrowserTransferRequest: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable { case download, upload }
    let id: UUID
    let kind: Kind
    let sourceURL: URL
    let suggestedFilename: String
    let sessionID: UUID
    let documentID: UUID
    let runID: UUID
    let agentRequestID: UUID
    let expiresAt: Date

    init(id: UUID = UUID(), kind: Kind, sourceURL: URL, suggestedFilename: String,
         sessionID: UUID, documentID: UUID, runID: UUID, agentRequestID: UUID,
         expiresAt: Date) {
        self.id = id
        self.kind = kind
        self.sourceURL = sourceURL
        self.suggestedFilename = suggestedFilename
        self.sessionID = sessionID
        self.documentID = documentID
        self.runID = runID
        self.agentRequestID = agentRequestID
        self.expiresAt = expiresAt
    }
}

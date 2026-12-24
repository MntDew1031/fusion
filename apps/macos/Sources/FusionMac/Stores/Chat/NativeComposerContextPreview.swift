import Foundation

/// An estimate for the current draft. It never prepares a provider request or
/// receives a project grant. A missing archive projection is explicit.
struct NativeComposerContextPreview: Equatable, Sendable {
    struct History: Equatable, Sendable {
        let bytes: Int
        let requiresPreparation: Bool

        init(_ history: [NativeChatHistoryMessage], requiresPreparation: Bool = false) {
            bytes = history.reduce(0) { $0 + $1.content.utf8.count }
            self.requiresPreparation = requiresPreparation
        }
    }

    let prompt: Int
    let attachments: Int
    let skills: Int
    let history: Int?
    let toolsAndFraming: Int?
    let toolDefinitionBytes: Int?
    let capacity: Int?
    let outputReserve: Int
    let needsCompaction: Bool

    init(prompt: String, attachments: [NativeComposerAttachment], skillBytes: Int = 0, history: History?,
         policy: NativeChatContextBudgetPolicy.Resolution?,
         toolDefinitions: NativeComposerToolDefinitions = .unknown) {
        self.prompt = Self.estimate(prompt.utf8.count)
        let (images, textBytes) = attachments.reduce(into: (0, 0)) { totals, item in
            if item.isImage { totals.0 += 1 } else { totals.1 += item.byteCount }
        }
        self.attachments = Self.attachmentTokens(imageCount: images, textBytes: textBytes)
        skills = Self.estimate(skillBytes)
        self.history = history.map { Self.estimate($0.bytes) }
        switch toolDefinitions {
        case .serializedBytes(let byteCount):
            toolDefinitionBytes = byteCount
            toolsAndFraming = Self.estimate(byteCount)
        case .unknown:
            toolDefinitionBytes = nil
            toolsAndFraming = policy?.framingReserve
        }
        capacity = policy?.capacity.limit
        outputReserve = policy?.outputReserve ?? 0
        if let policy, let history {
            needsCompaction = history.requiresPreparation ||
                Self.estimate(prompt.utf8.count + history.bytes) + self.attachments + skills +
                    max(0, (toolsAndFraming ?? 0) - policy.framingReserve) > policy.budget.maximumEstimatedInputTokens
        } else {
            needsCompaction = history?.requiresPreparation == true
        }
    }

    var estimatedInput: Int? { history.map { $0 + prompt + attachments + skills + (toolsAndFraming ?? 0) } }

    static func attachmentTokens(imageCount: Int, textBytes: Int) -> Int {
        estimate(textBytes) + imageCount * NativeComposerAttachment.Limits.imageVisionTokens
    }

    private static func estimate(_ bytes: Int) -> Int { (bytes + 3) / 4 }
}

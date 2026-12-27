import Foundation

/// Display only: raw history remains chronological and retains every attempt.
enum NativeChatAttemptProjection {
    static func items(from raw: [NativeChatTranscriptItem], links: [UUID: UUID]) -> [NativeChatTranscriptItem] {
        guard !links.isEmpty else { return raw }
        var leading: [NativeChatTranscriptItem] = []
        var turns: [Turn] = []
        for item in raw {
            if case .message(let user, _) = item, user.role == .user {
                turns.append(Turn(user: user, rows: [item]))
            } else if turns.isEmpty {
                // An archive page may start in the middle of an unloaded turn.
                leading.append(item)
            } else {
                turns[turns.count - 1].rows.append(item)
            }
        }
        let occurrences = Dictionary(grouping: turns.indices, by: { turns[$0].user.id })
        var anchors = Array(turns.indices)
        var groups: [Int: [Int]] = [:]
        for index in turns.indices {
            let current = turns[index].user
            if occurrences[current.id]?.count == 1, let sourceID = links[current.id],
               let matches = occurrences[sourceID], matches.count == 1, let source = matches.first,
               source < index, current.content.utf8.elementsEqual(turns[source].user.content.utf8) {
                anchors[index] = anchors[source]
            }
            groups[anchors[index], default: []].append(index)
        }
        var result = leading
        for anchor in turns.indices where anchors[anchor] == anchor {
            guard let group = groups[anchor], let latest = group.last else { continue }
            guard group.count > 1 else { result.append(contentsOf: turns[anchor].rows); continue }
            let current = turns[latest]
            result.append(current.rows[0])
            let attempts = group.dropLast().flatMap { previousAttempts(in: turns[$0]) }
            result.append(.previousAttempts(id: current.user.id, attempts: attempts))
            result.append(contentsOf: current.rows.dropFirst())
        }
        return result
    }

    private struct Turn {
        let user: NativeChatPaneMessage
        var rows: [NativeChatTranscriptItem]
    }

    private static func previousAttempts(in turn: Turn) -> [ChatPreviousAttemptPresentation] {
        var prior: [ChatPreviousAttemptPresentation] = []
        var text: [String] = [], reasoning: [String] = [], statuses: [String] = []
        var tools: [ChatToolRowPresentation] = []
        for row in turn.rows.dropFirst() {
            switch row {
            case .message(let message, let metadata):
                text.append(message.content)
                if let thought = message.reasoning { reasoning.append(thought) }
                if let metadata { statuses.append(metadata.accessibilityLabel) }
            case .unfinished(_, let presentation):
                text.append(presentation.content)
                if let thought = presentation.reasoning { reasoning.append(thought) }
                statuses.append([presentation.title, presentation.detail, presentation.failureDetails]
                    .compactMap { $0 }.joined(separator: "\n"))
            case .terminal(_, let presentation):
                statuses.append([presentation.title, presentation.detail, presentation.failureDetails]
                    .compactMap { $0 }.joined(separator: "\n"))
            case .toolHistory(_, let rows): tools.append(contentsOf: rows)
            case .skills(_, let uses): statuses.append(contentsOf: uses.map { "Skill: " + NativeSkillUseLine.label($0) })
            case .previousAttempts(_, let attempts): prior.append(contentsOf: attempts)
            }
        }
        // Never infer execution from a request, delivery, denial, or prose.
        // Failed/unknown/cancelled commands without exit evidence stay visible
        // in their unchanged tool rows, without claiming that they ran.
        let commandsRan = tools.contains { row in
            guard row.executionStatus != .complete, row.record.toolName == "runCommand", let outcome = row.record.outcome,
                  outcome.status != .denied else { return false }
            return outcome.status == .completed || outcome.exitCode != nil
        }
        prior.append(.init(id: turn.user.id,
            status: statuses.isEmpty ? "Previous attempt" : statuses.joined(separator: "\n"),
            text: text.isEmpty ? nil : text.joined(separator: "\n\n"),
            reasoning: reasoning.isEmpty ? nil : reasoning.joined(separator: "\n\n"),
            tools: tools, commandsRan: commandsRan))
        return prior
    }
}

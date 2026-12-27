import Foundation
import FusionCore

enum NativeChatStoredRunTransition {
    static func applyingRun(_ draft: NativeChatRunMutationDraft, to thread: NativeChatThreadRecord,
                            receipt: NativeChatMutationReceipt,
                            archivedRetryPrompt: NativeChatMessageRecord? = nil) throws -> NativeChatThreadRecord {
        try draft.validate()
        guard thread.id == draft.threadID, thread.revision < UInt64.max,
              thread.revision == runRevision(draft), receipt.kind == draft.kind,
              receipt.threadID == thread.id, receipt.resultingThreadRevision == thread.revision + 1 else {
            throw NativeChatLibraryError.staleThread
        }
        switch draft {
        case .tool(_, _, let record, let date, _):
            return try thread.recordingTool(record, updatedAt: date)
        case .checkpoint(_, let revision, let running, let snapshot, let updatedAt, _):
            let original = thread
            guard revision < UInt64.max, running.status == .running,
                  snapshot.sequence > 0,
                  let previous = original.responseStates.first(where: { $0.executionID == running.executionID }) else {
                throw NativeChatLibraryError.invalidExecution
            }
            try requireRunning(running, in: original)
            let proof = receipt
            let next = try state(snapshot, executionID: running.executionID, receipt: proof)
            try next.validateSuccessor(of: previous)
            return try rebuilding(original, revision: revision + 1, updatedAt: updatedAt,
                states: original.responseStates.map { $0.executionID == running.executionID ? next : $0 })

        case .terminal(let mutation, let snapshot):
            let revision: UInt64, running: NativeChatExecutionRecord
            let terminal: NativeChatExecutionRecord, updatedAt: Date
            switch mutation {
            case .terminalExecution(_, let valueRevision, let valueRunning, let valueTerminal, let date, _):
                guard valueTerminal.status == .cancelled || valueTerminal.status == .error else {
                    throw NativeChatLibraryError.invalidExecution
                }
                (revision, running, terminal, updatedAt) = (valueRevision, valueRunning, valueTerminal, date)
            case .interruptExecution(_, let valueRevision, let valueRunning, let valueTerminal, let date, _):
                guard valueTerminal.status == .interrupted else { throw NativeChatLibraryError.invalidExecution }
                (revision, running, terminal, updatedAt) = (valueRevision, valueRunning, valueTerminal, date)
            default: throw NativeChatLibraryError.invalidExecution
            }
            let original = thread
            guard revision < UInt64.max else { throw NativeChatLibraryError.revisionOverflow }
            try requireRunning(running, in: original)
            try requireTransition(terminal, from: running)
            let previous = original.responseStates.first { $0.executionID == running.executionID }
            let proof = receipt
            var states = original.responseStates.filter { $0.executionID != running.executionID }
            if let previous {
                guard let snapshot else { throw NativeChatLibraryError.invalidExecution }
                if snapshot.sequence == 0 {
                    guard previous.sequence == 0, snapshot.content.isEmpty, !snapshot.isTruncated else {
                        throw NativeChatLibraryError.corrupt
                    }
                } else {
                    let next = try state(snapshot, executionID: running.executionID, receipt: proof)
                    try next.validateSuccessor(of: previous)
                    states.append(next)
                }
            } else {
                // Historical runs were never funded. They cannot acquire a
                // response snapshot after starting or on terminalization.
                guard snapshot == nil else { throw NativeChatLibraryError.invalidExecution }
            }
            let withoutOwnedState = try rebuilding(original, revision: original.revision,
                states: original.responseStates.filter { $0.executionID != running.executionID })
            let ended = try withoutOwnedState.terminalizingExecution(expectedRunning: running,
                terminalExecution: terminal, updatedAt: updatedAt)
            return try rebuilding(ended, revision: ended.revision, states: states)

        case .ordinary(let mutation, _):
            switch mutation {
            case .beginExecution(_, _, let message, let execution, let date, _, _):
                let begun = try thread.beginningExecution(userMessage: message, execution: execution, updatedAt: date,
                    archivedRetryPrompt: archivedRetryPrompt)
                let marker = try NativeChatResponseState(executionID: execution.executionID, sequence: 0,
                    content: "", isTruncated: false)
                return try rebuilding(begun, revision: begun.revision, states: begun.responseStates + [marker])
            case .startExecution(_, _, let execution, let date, _):
                let begun = try thread.startingExecution(execution, updatedAt: date)
                let marker = try NativeChatResponseState(executionID: execution.executionID, sequence: 0,
                    content: "", isTruncated: false)
                return try rebuilding(begun, revision: begun.revision, states: begun.responseStates + [marker])
            case .completeExecution(_, _, let running, let message, let completed, let date, _):
                try requireRunning(running, in: thread)
                try requireTransition(completed, from: running)
                return try thread.completingExecution(expectedRunning: running,
                    assistantMessage: message, completedExecution: completed, updatedAt: date)
            default: throw NativeChatLibraryError.invalidExecution
            }
        }
    }

    static func runRevision(_ draft: NativeChatRunMutationDraft) -> UInt64? {
        switch draft {
        case .tool(_, let revision, _, _, _), .checkpoint(_, let revision, _, _, _, _): return revision
        case .ordinary(let mutation, _), .terminal(let mutation, _):
            switch mutation {
            case .beginExecution(_, let revision, _, _, _, _, _), .startExecution(_, let revision, _, _, _),
                 .completeExecution(_, let revision, _, _, _, _, _),
                 .terminalExecution(_, let revision, _, _, _, _),
                 .interruptExecution(_, let revision, _, _, _, _): return revision
            default: return nil
            }
        }
    }

    private static func state(_ snapshot: NativeChatResponseSnapshot, executionID: String,
                              receipt: NativeChatMutationReceipt) throws -> NativeChatResponseState {
        try .init(executionID: executionID, sequence: snapshot.sequence, content: snapshot.content,
                  isTruncated: snapshot.isTruncated, lastMutationReceipt: receipt)
    }

    private static func requireRunning(_ running: NativeChatExecutionRecord,
                                       in thread: NativeChatThreadRecord) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard running.status == .running,
              let current = thread.executions.first(where: { $0.executionID == running.executionID }),
              try encoder.encode(current) == encoder.encode(running) else { throw NativeChatLibraryError.staleThread }
    }

    private static func requireTransition(_ terminal: NativeChatExecutionRecord,
                                          from running: NativeChatExecutionRecord) throws {
        guard let completedAt = terminal.completedAtMilliseconds else { throw NativeChatLibraryError.invalidExecution }
        let expected = try running.transitioning(status: terminal.status,
            assistantMessageID: terminal.assistantMessageID,
            completedAtMilliseconds: completedAt, finishReason: terminal.finishReason,
            failureCode: terminal.failureCode, tokenUsage: terminal.tokenUsage, failureDiagnostic: terminal.failureDiagnostic,
            unfinishedReasoning: terminal.unfinishedReasoning)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard try encoder.encode(expected) == encoder.encode(terminal) else { throw NativeChatLibraryError.invalidExecution }
    }

    private static func rebuilding(_ thread: NativeChatThreadRecord, revision: UInt64, updatedAt: Date? = nil,
                                   states: [NativeChatResponseState]) throws -> NativeChatThreadRecord {
        try .init(id: thread.id, revision: revision, title: thread.title, titleIsUserDefined: thread.titleIsUserDefined,
                  createdAtMilliseconds: thread.createdAtMilliseconds,
                  updatedAtMilliseconds: max(thread.updatedAtMilliseconds, updatedAt.map { try NativeChatMessageRecord.milliseconds($0) } ?? thread.updatedAtMilliseconds),
                  messages: thread.messages, executions: thread.executions, lineage: thread.lineage,
                  project: thread.project, responseStates: states,
                  inheritedResponseContexts: thread.inheritedResponseContexts, toolHistory: thread.toolHistory)
    }
}

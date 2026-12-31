import CryptoKit
import Foundation

/// Binds one freshly admitted Local Worker task attempt to a live workspace
/// binding.  It is intentionally a narrow bridge, not a scheduler or a
/// worktree owner: project/worktree revalidation and model admission happen
/// before its `Task` snapshot is supplied, and the supervisor still owns the
/// final publication fence and physical pipe write.
actor NativeLocalWorkerExecution {
    enum Failure: Error, Equatable {
        case invalidActiveTask
        case invalidBinding
        case alreadyAttached
        case invalidNativeOutcome
        case staleReference
    }

    /// Exact, bounded result returned when the binding rejects a call before
    /// invoking its native handler.  It is intentionally not model prose.
    static let scopeDeniedOutput = "Local Worker task scope denied this tool, path, or command before native execution."

    private struct Admission: Sendable {
        let orderedToolNames: [String]
        let toolNames: Set<String>
        let allowedPaths: Set<String>
        let orderedValidationCommandIDs: [String]
        let validationCommandsByID: [String: NativeLocalWorkerTaskStore.ValidationCommand]

        init(task: NativeLocalWorkerTaskStore.Task) {
            orderedToolNames = task.scopeSnapshot.toolNames
            toolNames = Set(task.scopeSnapshot.toolNames)
            allowedPaths = Set(task.allowedPaths)
            orderedValidationCommandIDs = task.validationCommands.map(\.id)
            validationCommandsByID = Dictionary(uniqueKeysWithValues: task.validationCommands.map { ($0.id, $0) })
        }

        func validate(_ call: NativeWorkspaceToolCall) throws {
            guard NativeLocalWorkerTaskStore.supportedToolNames.contains(call.toolName),
                  toolNames.contains(call.toolName) else {
                throw Failure.invalidNativeOutcome
            }
            // Declared Local Worker commands use a separate configuration mode;
            // all other task tools retain their existing exact argument schema.
            if call.toolName == "runCommand" {
                guard let commandID = call.arguments.commandID,
                      let declaration = commandDeclaration(for: commandID),
                      call.arguments.path == declaration.workingDirectory,
                      call.arguments.command == nil,
                      call.arguments.timeoutSeconds == nil else {
                    throw Failure.invalidNativeOutcome
                }
            } else {
                try call.arguments.validate(tool: call.toolName)
            }
            switch call.toolName {
            case "readFile", "readFileRange", "createFile", "replaceFile", "editFile":
                guard permits(path: call.arguments.path) else {
                    throw Failure.invalidNativeOutcome
                }
            case "runCommand":
                break
            default:
                throw Failure.invalidNativeOutcome
            }
        }

        private func permits(path: String) -> Bool {
            allowedPaths.contains(".") || allowedPaths.contains(path)
        }

        func commandDeclaration(for id: String?) -> NativeLocalWorkerTaskStore.ValidationCommand? {
            guard let id else { return nil }
            return validationCommandsByID[id]
        }
    }

    private struct ReadEvidence: Decodable {
        let path: String
        let text: String
        let byteCount: Int
        let sha256: String
    }

    private struct MutationEvidence: Decodable {
        let path: String
        let byteCount: Int
        let sha256: String
        let recoveryPath: String
        let status: String
    }

    private struct CommandEvidence: Decodable {
        let status: String
        let output: String
        let exitCode: Int?
        let terminationSignal: Int?
        let truncated: Bool
        let timedOut: Bool
        let cancelled: Bool
        let launched: Bool
        let cleanupIncomplete: Bool
        let workspaceChanged: Bool
        let message: String
    }

    private let store: NativeLocalWorkerTaskStore
    private let taskID: UUID
    private let attempt: Int
    private let admission: Admission
    private var nextReceiptSequence: Int
    private var expectedFence: NativeWorkspacePublicationFence?
    private var appendedReferences: Set<String> = []

    /// `revalidatedSelection` must come from the live ProjectAccessService
    /// immediately before runtime admission. It is comparison material only:
    /// passing it here neither retains nor recreates its OS authority. The
    /// fresh workspace binding's grant ID is intentionally a separate,
    /// per-agent-run fence; this boundary deliberately makes no equality
    /// assumption between it and the project selection grant ID.
    init(
        store: NativeLocalWorkerTaskStore,
        activeTask: NativeLocalWorkerTaskStore.Task,
        revalidatedSelection: ProjectSelectionContext,
        projectRevalidation suppliedRevalidation: NativeLocalWorkerTaskStore.ProjectSnapshot.Revalidation? = nil
    ) throws {
        let projectRevalidation = try suppliedRevalidation
            ?? activeTask.project.exactRevalidation(taskID: activeTask.id, revalidatedSelection)
        guard NativeLiteLLMQwenFamily.matching(activeTask.model) == .qwen38,
              activeTask.phase == .running,
              activeTask.attempt > 0,
              !activeTask.requiresNativeSettlement,
              let projectRevalidation,
              try activeTask.project.matches(
                taskID: activeTask.id, revalidatedSelection,
                revalidation: projectRevalidation
              ) else {
            throw Failure.invalidActiveTask
        }
        self.store = store
        taskID = activeTask.id
        attempt = activeTask.attempt
        admission = .init(task: activeTask)
        nextReceiptSequence = activeTask.nextReceiptSequence
    }

    /// Attaches this task to one exact, fresh workspace binding.  Its tool list
    /// must match the durable scope snapshot exactly; a broader binding would
    /// make a post-result receipt check too late to prevent native work.
    func attaching(to binding: NativeWorkspaceRunBinding) throws -> NativeWorkspaceRunBinding {
        let expectedCommandIDs = admission.toolNames.contains("runCommand")
            ? admission.orderedValidationCommandIDs
            : nil
        guard expectedFence == nil, binding.publicationBridge == nil,
              binding.configuration.tools == admission.orderedToolNames,
              binding.configuration.declaredCommandIDs == expectedCommandIDs else {
            throw Failure.invalidBinding
        }
        expectedFence = binding.publicationFence
        let bridge = NativeWorkspaceToolPublicationBridge(
            commit: { [self] call, result, commandExecuted in
                try await commit(call: call, result: result, commandExecuted: commandExecuted)
            },
            resolve: { [self] reference, delivery in
                try await resolve(reference: reference, delivery: delivery)
            }
        )
        return binding.restrictingCalls(admission.validate).withPublicationBridge(bridge)
    }

    private func commit(
        call: NativeWorkspaceToolCall,
        result: NativeWorkspaceToolResult,
        commandExecuted: Bool
    ) async throws -> NativeLocalWorkerTaskStore.ReceiptReference {
        guard let expectedFence,
              result.publicationFence === expectedFence,
              call.grantID == expectedFence.grantID else {
            throw Failure.invalidNativeOutcome
        }

        let isPermitted = (try? admission.validate(call)) != nil
        let receipt: NativeLocalWorkerTaskStore.Receipt
        if !isPermitted {
            guard !result.success, result.output == Self.scopeDeniedOutput else {
                throw Failure.invalidNativeOutcome
            }
            receipt = try noMutationReceipt(for: call, detail: "Task scope denied this tool, path, or command before native execution.")
        } else {
            receipt = try verifiedReceipt(for: call, result: result, commandExecuted: commandExecuted)
        }

        guard receipt.taskID == taskID, receipt.attempt == attempt,
              receipt.sequence == nextReceiptSequence,
              !appendedReferences.contains(referenceKey(for: receipt)) else {
            throw Failure.staleReference
        }
        let reference = try await store.appendHostReceipt(receipt)
        nextReceiptSequence += 1
        appendedReferences.insert(referenceKey(for: reference))
        return reference
    }

    private func resolve(
        reference: NativeLocalWorkerTaskStore.ReceiptReference,
        delivery: NativeLocalWorkerTaskStore.Delivery
    ) async throws {
        guard reference.taskID == taskID, reference.attempt == attempt,
              appendedReferences.contains(referenceKey(for: reference)) else {
            throw Failure.staleReference
        }
        try await store.resolveDelivery(taskID: reference.taskID, attempt: reference.attempt,
                                        sequence: reference.sequence, callID: reference.callID,
                                        delivery: delivery)
    }

    private func verifiedReceipt(
        for call: NativeWorkspaceToolCall,
        result: NativeWorkspaceToolResult,
        commandExecuted: Bool
    ) throws -> NativeLocalWorkerTaskStore.Receipt {
        guard result.output.utf8.count <= NativeWorkspaceToolLimits.maximumResultBytes,
              !result.output.contains("\0") else {
            throw Failure.invalidNativeOutcome
        }
        switch call.toolName {
        case "readFile", "readFileRange":
            guard result.success else {
                return try noMutationReceipt(for: call, detail: "Native read did not return verified content.")
            }
            _ = try result.readContextBytes(for: call)
            let evidence = try JSONDecoder().decode(ReadEvidence.self, from: Data(result.output.utf8))
            guard evidence.path == call.arguments.path,
                  evidence.text.utf8.count == evidence.byteCount,
                  validDigest(evidence.sha256) else {
                throw Failure.invalidNativeOutcome
            }
            return try receipt(for: call, kind: .read, path: evidence.path,
                               byteCount: evidence.byteCount, sha256: evidence.sha256)

        case "createFile", "replaceFile", "editFile":
            guard result.success else {
                return try noMutationReceipt(for: call, detail: "Native mutation was not written and verified; inspect before retrying.")
            }
            let data = Data(result.output.utf8)
            try NativeSubscriptionMutationReceipt.validate(data, call: call, selected: result.selectedMutation)
            let evidence = try JSONDecoder().decode(MutationEvidence.self, from: data)
            guard evidence.status == "written-and-verified", evidence.path == call.arguments.path,
                  evidence.recoveryPath.hasPrefix(".fusion-agent-recovery-"),
                  evidence.byteCount >= 0, validDigest(evidence.sha256) else {
                throw Failure.invalidNativeOutcome
            }
            return try receipt(for: call, kind: .mutation, path: evidence.path,
                               byteCount: evidence.byteCount, sha256: evidence.sha256)

        case "runCommand":
            guard let declaration = admission.commandDeclaration(for: call.arguments.commandID) else {
                throw Failure.invalidNativeOutcome
            }
            let data = Data(result.output.utf8)
            let isStructured = result.output.first(where: { !$0.isWhitespace }) == "{"
            if !isStructured && !result.success && !commandExecuted {
                return try noMutationReceipt(for: call, detail: "Command was not launched by the native command host.")
            }
            try NativeSubscriptionCommandReceipt.validate(
                result: result,
                call: call,
                commandExecuted: commandExecuted,
                declaredCommandID: declaration.id
            )
            let evidence = try JSONDecoder().decode(CommandEvidence.self, from: data)
            let command = NativeLocalWorkerTaskStore.CommandOutcome(
                status: evidence.status,
                exitCode: evidence.exitCode ?? -1,
                terminationSignal: evidence.terminationSignal ?? 0,
                truncated: evidence.truncated,
                timedOut: evidence.timedOut,
                cancelled: evidence.cancelled,
                launched: evidence.launched,
                cleanupIncomplete: evidence.cleanupIncomplete,
                workspaceChanged: evidence.workspaceChanged,
                outputDigest: digest(Data(evidence.output.utf8)),
                outputExcerpt: commandOutputExcerpt(evidence.output),
                message: evidence.message
            )
            return try receipt(
                for: call,
                kind: .command,
                command: command,
                commandID: declaration.id,
                commandDefinitionDigest: declaration.definitionDigest
            )

        default:
            throw Failure.invalidNativeOutcome
        }
    }

    private func noMutationReceipt(
        for call: NativeWorkspaceToolCall,
        detail: String
    ) throws -> NativeLocalWorkerTaskStore.Receipt {
        try receipt(for: call, kind: .noMutation, detail: detail)
    }

    private func receipt(
        for call: NativeWorkspaceToolCall,
        kind: NativeLocalWorkerTaskStore.ReceiptKind,
        path: String = "",
        byteCount: Int = -1,
        sha256: String = "",
        command: NativeLocalWorkerTaskStore.CommandOutcome = .none,
        commandID: String = "",
        commandDefinitionDigest: String = "",
        detail: String = ""
    ) throws -> NativeLocalWorkerTaskStore.Receipt {
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        return try .init(taskID: taskID, attempt: attempt, sequence: nextReceiptSequence,
                         callID: call.callID, toolName: call.toolName,
                         argumentsDigest: try argumentsDigest(call.arguments),
                         commandID: commandID, commandDefinitionDigest: commandDefinitionDigest,
                         startedAtMilliseconds: now, finishedAtMilliseconds: now,
                         kind: kind, path: path, byteCount: byteCount, sha256: sha256,
                         command: command, detail: detail)
    }

    private func argumentsDigest(_ arguments: NativeWorkspaceToolArguments) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return digest(try encoder.encode(arguments))
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func commandOutputExcerpt(_ output: String) -> String? {
        guard !output.isEmpty else { return nil }
        // Command hosts may legitimately return CRLF or terminal control
        // sequences. Receipts must remain durable after the host has run, so
        // keep a display-safe excerpt instead of feeding raw terminal bytes
        // into the task-store text contract. Appending scalar-by-scalar keeps
        // UTF-8 boundaries intact. When it must truncate, keep the tail where
        // compilers and test runners normally report the actionable failure.
        let normalized = output
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let maximumBytes = NativeLocalWorkerTaskStore.maximumCommandOutputExcerptBytes
        let safeScalars = normalized.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || $0.properties.generalCategory != .control
        }
        let safeByteCount = safeScalars.reduce(into: 0) { count, scalar in
            count += String(scalar).utf8.count
        }

        guard safeByteCount > maximumBytes else {
            let excerpt = String(String.UnicodeScalarView(safeScalars))
            return excerpt.isEmpty ? nil : excerpt
        }

        let truncationMarker = "[... output truncated; tail retained ...]\n"
        var tailScalars: [UnicodeScalar] = []
        var remainingBytes = maximumBytes - truncationMarker.utf8.count
        for scalar in safeScalars.reversed() {
            let byteCount = String(scalar).utf8.count
            guard byteCount <= remainingBytes else { break }
            tailScalars.append(scalar)
            remainingBytes -= byteCount
        }
        return truncationMarker + String(String.UnicodeScalarView(tailScalars.reversed()))
    }

    private func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    private func referenceKey(for receipt: NativeLocalWorkerTaskStore.Receipt) -> String {
        "\(receipt.taskID.uuidString.lowercased()):\(receipt.attempt):\(receipt.sequence):\(receipt.callID)"
    }

    private func referenceKey(for reference: NativeLocalWorkerTaskStore.ReceiptReference) -> String {
        "\(reference.taskID.uuidString.lowercased()):\(reference.attempt):\(reference.sequence):\(reference.callID)"
    }
}

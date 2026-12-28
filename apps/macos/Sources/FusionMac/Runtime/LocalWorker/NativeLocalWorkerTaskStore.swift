import CryptoKit
import Darwin
import Foundation
import FusionCore

/// Durable, inert records for Fusion's first local coding worker.
actor NativeLocalWorkerTaskStore {
    struct DeviceRebindAuthorization: Equatable, Sendable {
        let priorDevice: dev_t
        let currentHomeVolumeUUID: UUID

        fileprivate init(priorDevice: dev_t, currentHomeVolumeUUID: UUID) {
            self.priorDevice = priorDevice
            self.currentHomeVolumeUUID = currentHomeVolumeUUID
        }
    }
    // Version 4 binds a terminal record to the exact receipt boundary and a
    // revalidated fixed-checkout Git observation. Earlier records could mark a
    // task complete from caller-shaped data, so they fail closed rather than
    // being silently promoted into fresh completion authority.
    static let currentVersion = 4
    static let maximumTasks = 64
    static let maximumDocumentBytes = 2 * 1_024 * 1_024
    static let maximumReceiptsPerTask = 256

    /// Command output is useful when a worker restarts, but retaining an
    /// unbounded transcript would let one declared check crowd the whole task
    /// journal out of its durability budget. The full result remains owned by
    /// the live native host; this is a local, reviewable excerpt only.
    static let maximumCommandOutputExcerptBytes = 2_048
    /// Command receipts bind the model-visible selector as canonical bytes,
    /// rather than accepting a digest shaped like one after a restart.
    static func declaredCommandArgumentsDigest(commandID: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(NativeWorkspaceToolArguments(path: ".", commandID: commandID))
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    static let maximumResumeCheckpointSummaryBytes = 16_384
    /// P0 deliberately admits only tools whose validated native outcomes map to
    /// an unambiguous durable receipt. Directory moves and listings gain typed
    /// evidence before they are admitted to Local Worker tasks.
    static let supportedToolNames: Set<String> = [
        "readFile", "readFileRange", "createFile", "replaceFile", "editFile", "runCommand",
    ]

    enum StoreError: Error, Equatable {
        case invalidTask, invalidTransition, staleReceipt, invalidCheckpoint, unsafeStorage
        case corrupt, unsupportedSchema, documentTooLarge, unavailable
    }

    enum Phase: String, Codable, Equatable, Sendable {
        case ready, running, finalizing, cancelling, cancelled, completed, failed
        case interrupted, pausedNeedsRevalidation
        var isActive: Bool { self == .running || self == .finalizing || self == .cancelling }
    }

    struct ProjectSnapshot: Codable, Equatable, Sendable {
        struct Revalidation: Equatable, Sendable {
            fileprivate let taskID: UUID
            fileprivate let project: ProjectSnapshot
            fileprivate let selection: ProjectSelectionContext
            fileprivate let recoveredDeviceIdentity: Bool
        }

        let profileID: String
        let grantID: String
        let grantRevision: Int
        let rootIdentity: String
        let displayName: String
        let persistence: String

        /// The explicit construction path keeps this inert record independent
        /// of the live `ProjectSelectionContext`. Defining the contextual
        /// initializer below suppresses Swift's memberwise initializer, so this
        /// remains the one canonical construction route for stored fields.
        init(profileID: String, grantID: String, grantRevision: Int,
             rootIdentity: String, displayName: String, persistence: String) {
            self.profileID = profileID
            self.grantID = grantID
            self.grantRevision = grantRevision
            self.rootIdentity = rootIdentity
            self.displayName = displayName
            self.persistence = persistence
        }

        /// Produces an inert, exact comparison record from the current project
        /// selection. The snapshot intentionally excludes the picker URL,
        /// bookmark, descriptor, and every live service/agent capability.
        /// Those remain owned by the project and workspace services.
        init(selection: ProjectSelectionContext) throws {
            guard selection.grantRevision <= UInt64(Int.max) else {
                throw StoreError.invalidTask
            }
            self.init(
                profileID: selection.profileID.rawValue.uuidString.lowercased(),
                grantID: selection.grantID.rawValue.uuidString.lowercased(),
                grantRevision: Int(selection.grantRevision),
                rootIdentity: Self.encodedRootIdentity(selection.rootIdentity),
                displayName: selection.displayName,
                persistence: selection.persistence.rawValue
            )
            try validate()
        }

        func matches(_ selection: ProjectSelectionContext) throws -> Bool {
            let current = try Self(selection: selection)
            return self == current
        }

        func matches(taskID: UUID, _ selection: ProjectSelectionContext,
                     revalidation: Revalidation) throws -> Bool {
            guard revalidation.taskID == taskID,
                  revalidation.project == self,
                  revalidation.selection == selection else { return false }
            if !revalidation.recoveredDeviceIdentity { return try matches(selection) }
            return try matchesExceptDevice(selection)
        }

        func exactRevalidation(taskID: UUID, _ selection: ProjectSelectionContext) throws -> Revalidation? {
            guard try matches(selection) else { return nil }
            return Revalidation(taskID: taskID, project: self, selection: selection,
                                recoveredDeviceIdentity: false)
        }

        /// Revalidates a freshly minted source-project capability after an
        /// explicitly authorized APFS device-number change. The descriptor is
        /// live authority owned by the current Start/Resume action; the stored
        /// task remains inert and is never rewritten. Recovery may relax only
        /// the transient device field. Profile/grant/revision, inode,
        /// generation, file type, display metadata, and the independently read
        /// home-volume UUID must still match.
        func revalidate(
            taskID: UUID,
            _ selection: ProjectSelectionContext,
            sourceDescriptor: Int32,
            recovery: DeviceRebindAuthorization?
        ) throws -> Revalidation? {
            let current = try Self(selection: selection)
            if self == current {
                return Revalidation(taskID: taskID, project: self, selection: selection,
                                    recoveredDeviceIdentity: false)
            }
            guard profileID == current.profileID,
                  grantID == current.grantID,
                  grantRevision == current.grantRevision,
                  displayName == current.displayName,
                  persistence == current.persistence,
                  let recovery,
                  Self.matchesRootIdentityExceptDevice(
                    rootIdentity, current.rootIdentity, priorDevice: recovery.priorDevice
                  ) else {
                return nil
            }
            let live = try ProjectDescriptorIdentity.read(sourceDescriptor)
            guard live.isDirectory,
                  live.fileIdentity == selection.rootIdentity,
                  try NativeLocalWorkerVolumeIdentity.read(from: sourceDescriptor)
                    == recovery.currentHomeVolumeUUID else {
                return nil
            }
            return Revalidation(taskID: taskID, project: self, selection: selection,
                                recoveredDeviceIdentity: true)
        }

        private func matchesExceptDevice(_ selection: ProjectSelectionContext) throws -> Bool {
            let current = try Self(selection: selection)
            return profileID == current.profileID && grantID == current.grantID &&
                grantRevision == current.grantRevision && displayName == current.displayName &&
                persistence == current.persistence &&
                Self.matchesRootIdentityExceptDevice(rootIdentity, current.rootIdentity)
        }

        func validate() throws {
            guard validIdentifier(profileID, maximum: 256),
                  validIdentifier(grantID, maximum: 256),
                  grantRevision >= 0,
                  validIdentifier(rootIdentity, maximum: 2_048),
                  validText(displayName, maximum: 256),
                  // `bookmark` was used by an early inert-store draft. It is
                  // retained only so a pre-release document can be read and
                  // forced through fresh revalidation; new snapshots use the
                  // ProjectGrantPersistence raw values.
                  ["sessionOnly", "remembered", "bookmark"].contains(persistence) else {
                throw StoreError.invalidTask
            }
        }

        private static func encodedRootIdentity(_ identity: ProjectFileIdentity) -> String {
            identity.bytes.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }

        private static func matchesRootIdentityExceptDevice(
            _ stored: String,
            _ current: String,
            priorDevice: dev_t? = nil
        ) -> Bool {
            guard let storedIdentity = decodedRootIdentity(stored),
                  let currentIdentity = decodedRootIdentity(current),
                  let expected = priorDevice ?? ProjectDescriptorIdentity.device(in: storedIdentity) else {
                return false
            }
            return ProjectDescriptorIdentity.matchesExceptDevice(
                persisted: storedIdentity,
                current: currentIdentity,
                expectedPriorDevice: expected
            )
        }

        private static func decodedRootIdentity(_ value: String) -> ProjectFileIdentity? {
            var base64 = value
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            let remainder = base64.count % 4
            if remainder != 0 { base64.append(String(repeating: "=", count: 4 - remainder)) }
            guard let bytes = Data(base64Encoded: base64) else { return nil }
            return try? ProjectFileIdentity(bytes: bytes)
        }

        func canonicalizingRootDevice(_ device: dev_t) throws -> Self {
            guard var identity = Self.decodedRootIdentity(rootIdentity),
                  ProjectDescriptorIdentity.device(in: identity) != nil else {
                throw StoreError.invalidTask
            }
            var bytes = identity.bytes
            var raw = UInt32(bitPattern: device).littleEndian
            let replacement = withUnsafeBytes(of: &raw) { Data($0) }
            bytes.replaceSubrange(1..<5, with: replacement)
            identity = try ProjectFileIdentity(bytes: bytes)
            let canonical = Self(
                profileID: profileID,
                grantID: grantID,
                grantRevision: grantRevision,
                rootIdentity: Self.encodedRootIdentity(identity),
                displayName: displayName,
                persistence: persistence
            )
            try canonical.validate()
            return canonical
        }
    }

    struct WorktreeSnapshot: Codable, Equatable, Sendable {
        /// Exact, task-private inode witnesses captured before this durable task
        /// record is committed. They are inert evidence until a later live
        /// Start/Resume action independently revalidates the selected project.
        struct CheckoutWitness: Codable, Equatable, Sendable {
            let root: NativeLocalWorkerTaskSnapshot.Identity
            let git: NativeLocalWorkerTaskSnapshot.Identity
            let initialHead: NativeLocalWorkerTaskSnapshot.Identity

            init(snapshot: NativeLocalWorkerTaskSnapshot.Snapshot) {
                root = snapshot.rootIdentity
                git = snapshot.gitIdentity
                initialHead = snapshot.headIdentity
            }

            func validate() throws {
                guard root.validatesPrivateDirectory(), git.validatesPrivateDirectory(),
                      initialHead.validatesPrivateRegularFile() else {
                    throw StoreError.invalidTask
                }
            }

            func matches(_ snapshot: NativeLocalWorkerTaskSnapshot.Snapshot) -> Bool {
                root == snapshot.rootIdentity && git == snapshot.gitIdentity &&
                    initialHead == snapshot.headIdentity
            }

            fileprivate func canonicalizingDevice(_ device: dev_t) -> Self {
                func canonical(_ identity: NativeLocalWorkerTaskSnapshot.Identity)
                    -> NativeLocalWorkerTaskSnapshot.Identity {
                    .init(device: device, inode: identity.inode,
                          generation: identity.generation, mode: identity.mode,
                          owner: identity.owner, links: identity.links, flags: identity.flags)
                }
                return Self(root: canonical(root), git: canonical(git),
                            initialHead: canonical(initialHead))
            }

            private init(root: NativeLocalWorkerTaskSnapshot.Identity,
                         git: NativeLocalWorkerTaskSnapshot.Identity,
                         initialHead: NativeLocalWorkerTaskSnapshot.Identity) {
                self.root = root
                self.git = git
                self.initialHead = initialHead
            }
        }

        let relativePath: String
        let repositoryIdentity: String
        let rootIdentity: String
        let baseHEAD: String
        let branch: String
        let statusDigest: String
        /// Missing only for pre-P0 inert records. Such records can be displayed
        /// but cannot be reopened as a Local Worker checkout.
        let checkoutWitness: CheckoutWitness?

        init(relativePath: String, repositoryIdentity: String, rootIdentity: String,
             baseHEAD: String, branch: String, statusDigest: String,
             checkoutWitness: CheckoutWitness? = nil) {
            self.relativePath = relativePath
            self.repositoryIdentity = repositoryIdentity
            self.rootIdentity = rootIdentity
            self.baseHEAD = baseHEAD
            self.branch = branch
            self.statusDigest = statusDigest
            self.checkoutWitness = checkoutWitness
        }

        func validate() throws {
            guard NativeWorkspaceToolLimits.validPath(relativePath, allowRoot: true),
                  validIdentifier(repositoryIdentity, maximum: 512),
                  validIdentifier(rootIdentity, maximum: 512),
                  validGitOID(baseHEAD),
                  branch.hasPrefix("codex/"), validText(branch, maximum: 256),
                  validDigest(statusDigest) else {
                throw StoreError.invalidTask
            }
            try checkoutWitness?.validate()
        }

        fileprivate func canonicalizingCheckoutDevice(_ device: dev_t) -> Self {
            Self(relativePath: relativePath, repositoryIdentity: repositoryIdentity,
                 rootIdentity: rootIdentity, baseHEAD: baseHEAD, branch: branch,
                 statusDigest: statusDigest,
                 checkoutWitness: checkoutWitness?.canonicalizingDevice(device))
        }
    }

    struct ScopeSnapshot: Codable, Equatable, Sendable {
        let toolNames: [String]
        let approvalMode: String

        func validate() throws {
            guard !toolNames.isEmpty,
                  toolNames.count <= NativeWorkspaceToolLimits.maximumCalls,
                  Set(toolNames).count == toolNames.count,
                  toolNames.allSatisfy(NativeLocalWorkerTaskStore.supportedToolNames.contains),
                  !toolNames.contains(where: { $0.hasPrefix("browser") }),
                  ["reviewed", "fullAccess"].contains(approvalMode) else {
                throw StoreError.invalidTask
            }
        }
    }

    /// A task-owned command definition. The model receives only `id`; its raw
    /// shell text, working directory and timeout remain durable host facts.
    /// This keeps a retry from changing what a previously reviewed task may
    /// execute.
    struct ValidationCommand: Codable, Equatable, Sendable {
        static let taskRoot = "."
        // A declared command is reviewed, fixed argv, and is how a task runs
        // the project's own build or test suite. 120s could not finish one.
        // There is no UI to set this per command, so the default is the
        // effective value. Widening the range keeps every stored command
        // valid; its digest still binds whatever timeout it was created with.
        static let maximumTimeoutSeconds = 600
        static let defaultTimeoutSeconds = maximumTimeoutSeconds

        let id: String
        let command: String
        let workingDirectory: String
        let timeoutSeconds: Int
        let definitionDigest: String

        init(id: String = UUID().uuidString.lowercased(), command: String,
             workingDirectory: String = taskRoot,
             timeoutSeconds: Int = defaultTimeoutSeconds) throws {
            guard NativeWorkspaceToolLimits.validID(id),
                  validText(command, maximum: 8_192),
                  workingDirectory == Self.taskRoot,
                  (1...Self.maximumTimeoutSeconds).contains(timeoutSeconds) else {
                throw StoreError.invalidTask
            }
            self.id = id
            self.command = command
            self.workingDirectory = workingDirectory
            self.timeoutSeconds = timeoutSeconds
            definitionDigest = try Self.digest(
                id: id,
                command: command,
                workingDirectory: workingDirectory,
                timeoutSeconds: timeoutSeconds
            )
        }

        func validate() throws {
            guard NativeWorkspaceToolLimits.validID(id),
                  validText(command, maximum: 8_192),
                  workingDirectory == Self.taskRoot,
                  (1...Self.maximumTimeoutSeconds).contains(timeoutSeconds),
                  validDigest(definitionDigest),
                  definitionDigest == (try Self.digest(
                    id: id,
                    command: command,
                    workingDirectory: workingDirectory,
                    timeoutSeconds: timeoutSeconds
                  )) else {
                throw StoreError.invalidTask
            }
        }

        private struct DigestPayload: Encodable {
            let domain: String
            let id: String
            let command: String
            let workingDirectory: String
            let timeoutSeconds: Int
        }

        private static func digest(id: String, command: String,
                                   workingDirectory: String,
                                   timeoutSeconds: Int) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let bytes = try encoder.encode(DigestPayload(
                domain: "fusion.local-worker.validation-command.v1",
                id: id,
                command: command,
                workingDirectory: workingDirectory,
                timeoutSeconds: timeoutSeconds
            ))
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
    }

    struct Draft: Equatable, Sendable {
        /// Provisioning needs this value before a private snapshot can be named
        /// and its fixed local Git branch created. The store persists exactly
        /// this caller-reserved identity; it never derives authority from it.
        let taskID: UUID
        let brief: String
        let compactPlan: String
        let allowedPaths: [String]
        let validationCommands: [String]
        /// Optional only for deterministic provisioning/tests. Production task
        /// creation leaves these absent and the store assigns fresh opaque IDs.
        let validationCommandIDs: [String]?
        let project: ProjectSnapshot
        let worktree: WorktreeSnapshot
        let scope: ScopeSnapshot

        init(taskID: UUID = UUID(), brief: String, compactPlan: String, allowedPaths: [String],
             validationCommands: [String], validationCommandIDs: [String]? = nil,
             project: ProjectSnapshot,
             worktree: WorktreeSnapshot, scope: ScopeSnapshot) throws {
            guard validText(brief, maximum: 12_288),
                  validText(compactPlan, maximum: 32_768),
                  !allowedPaths.isEmpty, allowedPaths.count <= 128,
                  Set(allowedPaths).count == allowedPaths.count,
                  allowedPaths.allSatisfy({ NativeWorkspaceToolLimits.validPath($0, allowRoot: true) }),
                  validationCommands.count <= 16,
                  Set(validationCommands).count == validationCommands.count,
                  validationCommands.allSatisfy({ validText($0, maximum: 8_192) }),
                  validationCommandIDs.map({ $0.count == validationCommands.count
                    && Set($0).count == $0.count
                    && $0.allSatisfy(NativeWorkspaceToolLimits.validID) }) ?? true,
                  scope.toolNames.contains("runCommand") == !validationCommands.isEmpty,
                  !scope.toolNames.contains("runCommand") || scope.approvalMode == "fullAccess" else {
                throw StoreError.invalidTask
            }
            try project.validate()
            try worktree.validate()
            try scope.validate()
            self.taskID = taskID
            self.brief = brief
            self.compactPlan = compactPlan
            self.allowedPaths = allowedPaths
            self.validationCommands = validationCommands
            self.validationCommandIDs = validationCommandIDs
            self.project = project
            self.worktree = worktree
            self.scope = scope
        }
    }

    struct CommandOutcome: Codable, Equatable, Sendable {
        let status: String
        let exitCode: Int
        let terminationSignal: Int
        let truncated: Bool
        let timedOut: Bool
        let cancelled: Bool
        let launched: Bool
        let cleanupIncomplete: Bool
        let workspaceChanged: Bool
        let outputDigest: String
        /// A bounded local record for task review. It is intentionally not
        /// copied into the resumed model prompt: command output is untrusted
        /// and a fresh worker should use its declared commands and tools.
        var outputExcerpt: String? = nil
        let message: String

        static let none = Self(status: "", exitCode: -1, terminationSignal: 0,
                               truncated: false, timedOut: false, cancelled: false,
                               launched: false, cleanupIncomplete: false,
                               workspaceChanged: false, outputDigest: "", message: "")

        var passed: Bool {
            status == "completed" && exitCode == 0 && !cleanupIncomplete && !workspaceChanged
        }

        func validate(required: Bool) throws {
            if !required {
                guard self == .none else { throw StoreError.invalidTask }
                return
            }
            guard validText(message, maximum: 4096),
                  outputExcerpt.map({ validText($0, maximum: maximumCommandOutputExcerptBytes) }) ?? true else {
                throw StoreError.invalidTask
            }
            guard ["completed", "notLaunched", "cancelled", "timedOut", "outputLimit",
                   "workspaceChanged", "supervisionFailed", "cleanupIncomplete"].contains(status),
                  (-1...255).contains(exitCode),
                  (0...128).contains(terminationSignal),
                  outputDigest.isEmpty || validDigest(outputDigest),
                  launched || status == "notLaunched",
                  cleanupIncomplete == (status == "cleanupIncomplete") || !cleanupIncomplete,
                  workspaceChanged || status != "workspaceChanged" else {
                throw StoreError.invalidTask
            }
        }
    }

    enum ReceiptKind: String, Codable, Equatable, Sendable {
        case read, mutation, command, noMutation
    }

    enum Delivery: String, Codable, Equatable, Sendable {
        /// Host outcome is durable, but no continuation-frame result is known yet.
        case pending
        /// The authenticated continuation frame completed its physical write.
        case delivered
        /// The final publication fence denied the continuation before a write.
        case notDeliveredAfterRevocation
        /// The transport began or the process retired before delivery could be
        /// proven. It must remain visible and never authorize replay.
        case deliveryUncertain
    }

    struct ReceiptReference: Codable, Equatable, Sendable {
        let taskID: UUID
        let attempt: Int
        let sequence: Int
        let callID: String
    }

    struct Receipt: Codable, Equatable, Sendable {
        let taskID: UUID
        let attempt: Int
        let sequence: Int
        let callID: String
        let toolName: String
        let argumentsDigest: String
        /// Present only for a task-declared command. It binds the durable
        /// command outcome to the immutable declaration rather than to model
        /// supplied arguments or untrusted command output.
        let commandID: String
        let commandDefinitionDigest: String
        let startedAtMilliseconds: Int64
        let finishedAtMilliseconds: Int64
        let kind: ReceiptKind
        var delivery: Delivery
        let path: String
        let byteCount: Int
        let sha256: String
        let command: CommandOutcome
        let detail: String

        init(taskID: UUID, attempt: Int, sequence: Int, callID: String,
             toolName: String, argumentsDigest: String,
             commandID: String = "", commandDefinitionDigest: String = "",
             startedAtMilliseconds: Int64 = 0, finishedAtMilliseconds: Int64,
             kind: ReceiptKind, delivery: Delivery = .pending,
             path: String = "", byteCount: Int = -1,
             sha256: String = "", command: CommandOutcome = .none,
             detail: String = "") throws {
            self.taskID = taskID
            self.attempt = attempt
            self.sequence = sequence
            self.callID = callID
            self.toolName = toolName
            self.argumentsDigest = argumentsDigest
            self.commandID = commandID
            self.commandDefinitionDigest = commandDefinitionDigest
            self.startedAtMilliseconds = startedAtMilliseconds
            self.finishedAtMilliseconds = finishedAtMilliseconds
            self.kind = kind
            self.delivery = delivery
            self.path = path
            self.byteCount = byteCount
            self.sha256 = sha256
            self.command = command
            self.detail = detail
            try validate()
        }

        func validate() throws {
            guard attempt > 0, sequence > 0,
                  NativeWorkspaceToolLimits.validID(callID),
                  NativeWorkspaceToolLimits.toolNames.contains(toolName),
                  validDigest(argumentsDigest),
                  startedAtMilliseconds >= 0,
                  finishedAtMilliseconds >= startedAtMilliseconds,
                  (detail.isEmpty || validText(detail, maximum: 4096)) else {
                throw StoreError.invalidTask
            }
            switch kind {
            case .read:
                guard ["readFile", "readFileRange"].contains(toolName),
                      NativeWorkspaceToolLimits.validPath(path),
                      byteCount >= 0, validDigest(sha256),
                      command == .none, detail.isEmpty,
                      commandID.isEmpty, commandDefinitionDigest.isEmpty else { throw StoreError.invalidTask }
            case .mutation:
                guard ["createFile", "replaceFile", "editFile"].contains(toolName),
                      NativeWorkspaceToolLimits.validPath(path),
                      byteCount >= 0, validDigest(sha256),
                      command == .none, detail.isEmpty,
                      commandID.isEmpty, commandDefinitionDigest.isEmpty else { throw StoreError.invalidTask }
            case .command:
                guard toolName == "runCommand", path.isEmpty, byteCount == -1,
                      sha256.isEmpty, detail.isEmpty,
                      NativeWorkspaceToolLimits.validID(commandID),
                      validDigest(commandDefinitionDigest) else { throw StoreError.invalidTask }
                try command.validate(required: true)
            case .noMutation:
                guard path.isEmpty, byteCount == -1, sha256.isEmpty,
                      command == .none, !detail.isEmpty,
                      commandID.isEmpty, commandDefinitionDigest.isEmpty else { throw StoreError.invalidTask }
            }
        }
    }

    /// Inert context evidence for a later, explicitly authorized attempt. The
    /// summary and stage are descriptive only: neither can select a tool,
    /// recreate a live binding, or cause a receipt to be replayed.
    ///
    /// Legacy v1 records bind one attempt-local delivered prefix. New v2 records
    /// bind a bounded task-wide prefix: every prior settled attempt plus the
    /// current attempt's contiguous delivered prefix. This lets a later retry
    /// retain factual history without treating a prior mutation as a new call.
    struct ResumeCheckpoint: Codable, Equatable, Sendable {
        enum EvidenceVersion: String, Codable, Equatable, Sendable {
            case currentAttemptV1
            case taskHistoryV2
        }

        let taskID: UUID
        let attempt: Int
        let stage: String
        let deliveredReceiptSequence: Int
        let sourceDigest: String
        let untrustedSummary: String
        let createdAtMilliseconds: Int64
        let evidenceVersion: EvidenceVersion
        /// Number of ordered task receipts bound by v2. Legacy v1 retains zero
        /// and omits this field from its canonical JSON wire.
        let receiptCount: Int

        init(
            taskID: UUID,
            attempt: Int,
            stage: String,
            deliveredReceiptSequence: Int,
            sourceDigest: String,
            untrustedSummary: String,
            createdAtMilliseconds: Int64,
            evidenceVersion: EvidenceVersion = .currentAttemptV1,
            receiptCount: Int = 0
        ) {
            self.taskID = taskID
            self.attempt = attempt
            self.stage = stage
            self.deliveredReceiptSequence = deliveredReceiptSequence
            self.sourceDigest = sourceDigest
            self.untrustedSummary = untrustedSummary
            self.createdAtMilliseconds = createdAtMilliseconds
            self.evidenceVersion = evidenceVersion
            self.receiptCount = receiptCount
        }

        private enum CodingKeys: String, CodingKey {
            case taskID, attempt, stage, deliveredReceiptSequence, sourceDigest
            case untrustedSummary, createdAtMilliseconds, evidenceVersion, receiptCount
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            taskID = try values.decode(UUID.self, forKey: .taskID)
            attempt = try values.decode(Int.self, forKey: .attempt)
            stage = try values.decode(String.self, forKey: .stage)
            deliveredReceiptSequence = try values.decode(Int.self, forKey: .deliveredReceiptSequence)
            sourceDigest = try values.decode(String.self, forKey: .sourceDigest)
            untrustedSummary = try values.decode(String.self, forKey: .untrustedSummary)
            createdAtMilliseconds = try values.decode(Int64.self, forKey: .createdAtMilliseconds)
            evidenceVersion = try values.decodeIfPresent(EvidenceVersion.self, forKey: .evidenceVersion)
                ?? .currentAttemptV1
            receiptCount = try values.decodeIfPresent(Int.self, forKey: .receiptCount) ?? 0
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(taskID, forKey: .taskID)
            try values.encode(attempt, forKey: .attempt)
            try values.encode(stage, forKey: .stage)
            try values.encode(deliveredReceiptSequence, forKey: .deliveredReceiptSequence)
            try values.encode(sourceDigest, forKey: .sourceDigest)
            try values.encode(untrustedSummary, forKey: .untrustedSummary)
            try values.encode(createdAtMilliseconds, forKey: .createdAtMilliseconds)
            // Strict journal reopening requires exact legacy canonical bytes.
            if evidenceVersion != .currentAttemptV1 || receiptCount != 0 {
                try values.encode(evidenceVersion, forKey: .evidenceVersion)
                try values.encode(receiptCount, forKey: .receiptCount)
            }
        }

        func validateShape() throws {
            guard attempt > 0,
                  validText(stage, maximum: 256),
                  deliveredReceiptSequence >= 0,
                  validDigest(sourceDigest),
                  validText(untrustedSummary, maximum: maximumResumeCheckpointSummaryBytes),
                  createdAtMilliseconds >= 0 else {
                throw StoreError.invalidCheckpoint
            }
            switch evidenceVersion {
            case .currentAttemptV1:
                guard receiptCount == 0 else { throw StoreError.invalidCheckpoint }
            case .taskHistoryV2:
                guard receiptCount >= deliveredReceiptSequence,
                      receiptCount <= maximumReceiptsPerTask else {
                    throw StoreError.invalidCheckpoint
                }
            }
        }
    }

    struct FileEvidence: Codable, Equatable, Sendable {
        let path: String
        let byteCount: Int
        let sha256: String
    }

    struct CommandEvidence: Codable, Equatable, Sendable {
        let sequence: Int
        let status: String
        let exitCode: Int
        let passed: Bool
        let outputDigest: String
    }

    struct Handoff: Codable, Equatable, Sendable {
        let changedFiles: [FileEvidence]
        let commandResults: [CommandEvidence]
        let unresolved: [String]
        let finalStatusDigest: String
        let untrustedNarrative: String

        static let empty = Self(changedFiles: [], commandResults: [], unresolved: [],
                                finalStatusDigest: "", untrustedNarrative: "")

        func validate() throws {
            guard changedFiles.count <= maximumReceiptsPerTask,
                  commandResults.count <= maximumReceiptsPerTask,
                  unresolved.count <= maximumReceiptsPerTask,
                  changedFiles.allSatisfy({ NativeWorkspaceToolLimits.validPath($0.path) && $0.byteCount >= 0 && validDigest($0.sha256) }),
                  commandResults.allSatisfy({ $0.sequence > 0 && (-1...255).contains($0.exitCode) && ($0.outputDigest.isEmpty || validDigest($0.outputDigest)) }),
                  unresolved.allSatisfy({ validText($0, maximum: 4096) }),
                  finalStatusDigest.isEmpty || validDigest(finalStatusDigest),
                  untrustedNarrative.isEmpty || validText(untrustedNarrative, maximum: 16_384) else {
                throw StoreError.invalidTask
            }
        }
    }

    /// Durable proof that the task has frozen receipt evidence while its native
    /// runtime, command owners, Git evidence and checkout are still retained.
    /// This is deliberately not a completion receipt: only the retained runtime
    /// owner can settle it after every native owner has stopped.
    ///
    /// `currentAttemptV1` is the original v4 journal contract. Its fields are
    /// decoded when absent so existing terminal evidence keeps its exact digest
    /// and outcome semantics. `taskHistoryV2` binds the entire ordered receipt
    /// history for the one-command Local Worker flow, allowing a resumed task to
    /// finish without treating an earlier delivered mutation as a new tool call.
    /// `taskHistoryCompletionV3` was emitted briefly by build 193. It remains a
    /// decode-only migration case so that build can repair its own journal. New
    /// writes use the established v2 wire; otherwise the preserved build 190
    /// rollback cannot decode the required nested enum even though the outer
    /// document still advertises schema four.
    struct Finalization: Codable, Equatable, Sendable {
        enum EvidenceVersion: String, Codable, Equatable, Sendable {
            case currentAttemptV1
            case taskHistoryV2
            case taskHistoryCompletionV3
        }

        let id: UUID
        let taskID: UUID
        let attempt: Int
        let deliveredReceiptSequence: Int
        let receiptBoundaryDigest: String
        let startedAtMilliseconds: Int64
        let evidenceVersion: EvidenceVersion
        /// The v2 boundary includes all task receipts. Legacy v1 records have
        /// no such field and retain zero here after decode.
        let receiptCount: Int

        init(
            id: UUID,
            taskID: UUID,
            attempt: Int,
            deliveredReceiptSequence: Int,
            receiptBoundaryDigest: String,
            startedAtMilliseconds: Int64,
            evidenceVersion: EvidenceVersion = .currentAttemptV1,
            receiptCount: Int = 0
        ) {
            self.id = id
            self.taskID = taskID
            self.attempt = attempt
            self.deliveredReceiptSequence = deliveredReceiptSequence
            self.receiptBoundaryDigest = receiptBoundaryDigest
            self.startedAtMilliseconds = startedAtMilliseconds
            self.evidenceVersion = evidenceVersion
            self.receiptCount = receiptCount
        }

        private enum CodingKeys: String, CodingKey {
            case id, taskID, attempt, deliveredReceiptSequence, receiptBoundaryDigest
            case startedAtMilliseconds, evidenceVersion, receiptCount
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(UUID.self, forKey: .id)
            taskID = try values.decode(UUID.self, forKey: .taskID)
            attempt = try values.decode(Int.self, forKey: .attempt)
            deliveredReceiptSequence = try values.decode(Int.self, forKey: .deliveredReceiptSequence)
            receiptBoundaryDigest = try values.decode(String.self, forKey: .receiptBoundaryDigest)
            startedAtMilliseconds = try values.decode(Int64.self, forKey: .startedAtMilliseconds)
            evidenceVersion = try values.decodeIfPresent(EvidenceVersion.self, forKey: .evidenceVersion) ?? .currentAttemptV1
            receiptCount = try values.decodeIfPresent(Int.self, forKey: .receiptCount) ?? 0
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(id, forKey: .id)
            try values.encode(taskID, forKey: .taskID)
            try values.encode(attempt, forKey: .attempt)
            try values.encode(deliveredReceiptSequence, forKey: .deliveredReceiptSequence)
            try values.encode(receiptBoundaryDigest, forKey: .receiptBoundaryDigest)
            try values.encode(startedAtMilliseconds, forKey: .startedAtMilliseconds)
            // Preserve the canonical v1 wire exactly: old journals did not
            // contain the v2 discriminator or task-history count. Emitting
            // defaults here would make valid pre-v2 frames fail their strict
            // canonical-reencode check on first reopen.
            if evidenceVersion != .currentAttemptV1 || receiptCount != 0 {
                try values.encode(evidenceVersion, forKey: .evidenceVersion)
                try values.encode(receiptCount, forKey: .receiptCount)
            }
        }

        func validate(for task: Task) throws {
            guard taskID == task.id,
                  attempt == task.attempt,
                  attempt > 0,
                  deliveredReceiptSequence == task.nextReceiptSequence - 1,
                  startedAtMilliseconds >= task.createdAtMilliseconds,
                  validDigest(receiptBoundaryDigest) else {
                throw StoreError.invalidTask
            }
            switch evidenceVersion {
            case .currentAttemptV1:
                guard receiptCount == 0,
                      receiptBoundaryDigest == (try NativeLocalWorkerTaskStore.finalizationReceiptDigest(
                        for: task,
                        attempt: attempt,
                        deliveredReceiptSequence: deliveredReceiptSequence,
                        finalizationID: id,
                        evidenceVersion: .currentAttemptV1,
                        receiptCount: 0
                      )) else {
                    throw StoreError.invalidTask
                }
            case .taskHistoryV2, .taskHistoryCompletionV3:
                guard receiptCount == task.receipts.count,
                      receiptBoundaryDigest == (try NativeLocalWorkerTaskStore.finalizationReceiptDigest(
                        for: task,
                        attempt: attempt,
                        deliveredReceiptSequence: deliveredReceiptSequence,
                        finalizationID: id,
                        evidenceVersion: evidenceVersion,
                        receiptCount: receiptCount
                      )) else {
                    throw StoreError.invalidTask
                }
            }
        }
    }

    /// Bounded, descriptive output from the fixed private-checkout Git
    /// observer. The observer retains the raw status and diff for review; the
    /// task journal records only stable digests so one large diff cannot crowd
    /// out the rest of a worker's durable receipts.
    struct FinalGitEvidence: Codable, Equatable, Sendable {
        let head: String
        let statusByteCount: Int
        let diffByteCount: Int
        let digest: String

        fileprivate init(head: String, statusByteCount: Int,
                         diffByteCount: Int, digest: String) throws {
            guard validGitOID(head),
                  (1...NativeLocalWorkerGitEvidence.maximumStatusBytes).contains(statusByteCount),
                  (0...NativeLocalWorkerGitEvidence.maximumDiffBytes).contains(diffByteCount),
                  validDigest(digest) else {
                throw StoreError.invalidTask
            }
            self.head = head
            self.statusByteCount = statusByteCount
            self.diffByteCount = diffByteCount
            self.digest = digest
        }

        func validate() throws {
            guard validGitOID(head),
                  (1...NativeLocalWorkerGitEvidence.maximumStatusBytes).contains(statusByteCount),
                  (0...NativeLocalWorkerGitEvidence.maximumDiffBytes).contains(diffByteCount),
                  validDigest(digest) else {
                throw StoreError.invalidTask
            }
        }
    }

    /// A terminal record is constructed only by `commitFinalization`. It binds
    /// the exact frozen receipt prefix to a fixed private-worktree Git
    /// observation. Model narration can accompany it for display, but cannot
    /// choose the terminal outcome or substitute either evidence digest.
    struct TerminalEvidence: Codable, Equatable, Sendable {
        let finalization: Finalization
        let git: FinalGitEvidence
        let committedAtMilliseconds: Int64
        let settlementDigest: String

        fileprivate init(task: Task, finalization: Finalization,
                         git: FinalGitEvidence, committedAtMilliseconds: Int64) throws {
            try finalization.validate(for: task)
            try git.validate()
            guard committedAtMilliseconds >= finalization.startedAtMilliseconds else {
                throw StoreError.invalidTask
            }
            self.finalization = finalization
            self.git = git
            self.committedAtMilliseconds = committedAtMilliseconds
            settlementDigest = try NativeLocalWorkerTaskStore.terminalSettlementDigest(
                for: task,
                finalization: finalization,
                git: git,
                committedAtMilliseconds: committedAtMilliseconds
            )
        }

        func validate(for task: Task) throws {
            try finalization.validate(for: task)
            try git.validate()
            guard committedAtMilliseconds >= finalization.startedAtMilliseconds,
                  validDigest(settlementDigest),
                  settlementDigest == (try NativeLocalWorkerTaskStore.terminalSettlementDigest(
                    for: task,
                    finalization: finalization,
                    git: git,
                    committedAtMilliseconds: committedAtMilliseconds
                  )) else {
                throw StoreError.invalidTask
            }
        }
    }

    struct Task: Codable, Equatable, Sendable {
        let id: UUID
        let createdAtMilliseconds: Int64
        var updatedAtMilliseconds: Int64
        let brief: String
        let compactPlan: String
        let allowedPaths: [String]
        let validationCommands: [ValidationCommand]
        let project: ProjectSnapshot
        let worktree: WorktreeSnapshot
        let scopeSnapshot: ScopeSnapshot
        let model: String
        let modelRoute: NativeLocalWorkerModelRoute?
        var phase: Phase
        var attempt: Int
        var nextReceiptSequence: Int
        var cancelRequestedAtMilliseconds: Int64
        var requiresNativeSettlement: Bool
        var terminalReason: String
        var receipts: [Receipt]
        var handoff: Handoff
        var resumeCheckpoint: ResumeCheckpoint?
        var finalization: Finalization?
        /// Absent on a pending or interrupted attempt. Every terminal
        /// transition in the version-four journal must carry this exact proof.
        var terminalEvidence: TerminalEvidence?

        /// An acknowledged native effect whose continuation delivery is
        /// uncertain must never be followed by another model attempt. Starting
        /// from the original brief alone could replay a mutation or declared
        /// command. The retained private checkout remains available for review.
        var hasUncertainDelivery: Bool {
            receipts.contains { $0.delivery != .delivered }
        }

        /// Build 194 and later present a narrowly proven, tool-free completion
        /// as successful while keeping its durable terminal row readable by the
        /// preserved v2 rollback. The old build conservatively shows this row as
        /// failed because it still records the historical read error; it never
        /// loses access to the rest of the queue.
        var completedFromTaskHistory: Bool {
            NativeLocalWorkerTaskStore.isSettledCompletionFromTaskHistory(self)
        }

        fileprivate static func make(draft: Draft, modelID: String, modelRoute: NativeLocalWorkerModelRoute?, now: Int64,
                                     canonicalDevice: dev_t? = nil) throws -> Task {
            let commands = try zip(draft.validationCommands, draft.validationCommandIDs ?? draft.validationCommands.map { _ in UUID().uuidString.lowercased() })
                .map { try ValidationCommand(id: $0.1, command: $0.0) }
            let worktree = canonicalDevice.map(draft.worktree.canonicalizingCheckoutDevice) ?? draft.worktree
            return Task(id: draft.taskID, createdAtMilliseconds: now, updatedAtMilliseconds: now,
                 brief: draft.brief, compactPlan: draft.compactPlan, allowedPaths: draft.allowedPaths,
                 validationCommands: commands, project: draft.project,
                 worktree: worktree, scopeSnapshot: draft.scope,
                 model: modelID, modelRoute: modelRoute, phase: .ready, attempt: 0, nextReceiptSequence: 1,
                 cancelRequestedAtMilliseconds: 0, requiresNativeSettlement: false,
                 terminalReason: "", receipts: [], handoff: .empty, resumeCheckpoint: nil,
                 finalization: nil, terminalEvidence: nil)
        }

        func validate() throws {
            guard createdAtMilliseconds >= 0, updatedAtMilliseconds >= createdAtMilliseconds,
                  validText(brief, maximum: 12_288),
                  validText(compactPlan, maximum: 32_768),
                  !allowedPaths.isEmpty, allowedPaths.count <= 128,
                  Set(allowedPaths).count == allowedPaths.count,
                  allowedPaths.allSatisfy({ NativeWorkspaceToolLimits.validPath($0, allowRoot: true) }),
                  validationCommands.count <= 16,
                  Set(validationCommands.map(\.id)).count == validationCommands.count,
                  scopeSnapshot.toolNames.contains("runCommand") == !validationCommands.isEmpty,
                  !scopeSnapshot.toolNames.contains("runCommand") || scopeSnapshot.approvalMode == "fullAccess",
                  NativeLiteLLMQwenFamily.matching(model) == .qwen38, modelRoute?.isValid ?? true,
                  attempt >= 0, nextReceiptSequence > 0,
                  cancelRequestedAtMilliseconds >= 0,
                  terminalReason.isEmpty || validText(terminalReason, maximum: 4096),
                  receipts.count <= maximumReceiptsPerTask else {
                throw StoreError.invalidTask
            }
            try project.validate()
            try worktree.validate()
            try scopeSnapshot.validate()
            try validationCommands.forEach { try $0.validate() }
            try handoff.validate()
            if let resumeCheckpoint {
                try NativeLocalWorkerTaskStore.validate(resumeCheckpoint, for: self)
            }
            if let finalization {
                try finalization.validate(for: self)
            }
            if let terminalEvidence {
                try terminalEvidence.validate(for: self)
            }

            var calls = Set<String>()
            var expectedByAttempt: [Int: Int] = [:]
            var lastReceiptAttempt = 0
            for receipt in receipts {
                try receipt.validate()
                guard receipt.taskID == id,
                  receipt.attempt <= attempt,
                      receipt.attempt >= lastReceiptAttempt,
                      calls.insert("\(receipt.attempt):\(receipt.callID)").inserted else {
                    throw StoreError.invalidTask
                }
                let expected = expectedByAttempt[receipt.attempt, default: 1]
                guard receipt.sequence == expected else { throw StoreError.invalidTask }
                if receipt.kind == .command {
                    guard let declaration = validationCommands.first(where: {
                        $0.id == receipt.commandID &&
                        $0.definitionDigest == receipt.commandDefinitionDigest
                    }), receipt.argumentsDigest == (try NativeLocalWorkerTaskStore.declaredCommandArgumentsDigest(
                        commandID: declaration.id
                    )) else {
                        throw StoreError.invalidTask
                    }
                }
                expectedByAttempt[receipt.attempt] = expected + 1
                lastReceiptAttempt = receipt.attempt
            }
            guard (attempt == 0 ? receipts.isEmpty : expectedByAttempt[attempt, default: 1] == nextReceiptSequence),
                  !phase.isActive || attempt > 0 else { throw StoreError.invalidTask }
            if requiresNativeSettlement {
                // A durable host receipt can reveal incomplete native cleanup
                // before the final delivery fence resolves. Keep the task active
                // until that fence either settles it or retires its attempt.
                guard phase == .running || phase == .finalizing || phase == .cancelling ||
                        phase == .interrupted || phase == .pausedNeedsRevalidation else {
                    throw StoreError.invalidTask
                }
            }
            if phase == .running || phase == .finalizing || phase == .cancelling {
                guard terminalReason.isEmpty else { throw StoreError.invalidTask }
            }
            switch phase {
            case .finalizing:
                guard finalization != nil,
                      terminalEvidence == nil,
                      requiresNativeSettlement,
                      handoff == .empty,
                      receipts.filter({ $0.attempt == attempt }).allSatisfy({ $0.delivery == .delivered }) else {
                    throw StoreError.invalidTask
                }
            case .completed:
                guard let finalization,
                      let terminalEvidence,
                      finalization == terminalEvidence.finalization,
                      !requiresNativeSettlement,
                      cancelRequestedAtMilliseconds == 0,
                      handoff == NativeLocalWorkerTaskStore.handoff(
                    for: self,
                    finalStatusDigest: terminalEvidence.settlementDigest,
                    untrustedNarrative: handoff.untrustedNarrative,
                    requireDeliveredPassingValidationCommands: true,
                    validationEvidence: finalization.evidenceVersion
                ), handoff.unresolved.isEmpty, attempt > 0 else { throw StoreError.invalidTask }
            case .failed:
                guard let finalization,
                      let terminalEvidence,
                      finalization == terminalEvidence.finalization,
                      !requiresNativeSettlement,
                      cancelRequestedAtMilliseconds == 0,
                      handoff == NativeLocalWorkerTaskStore.handoff(
                    for: self,
                    finalStatusDigest: terminalEvidence.settlementDigest,
                    untrustedNarrative: handoff.untrustedNarrative,
                    requireDeliveredPassingValidationCommands: true,
                    validationEvidence: finalization.evidenceVersion
                ), !handoff.unresolved.isEmpty, attempt > 0 else { throw StoreError.invalidTask }
            case .interrupted:
                guard attempt > 0, terminalEvidence == nil else { throw StoreError.invalidTask }
                if handoff != .empty {
                    guard handoff == NativeLocalWorkerTaskStore.handoff(
                        for: self,
                        finalStatusDigest: handoff.finalStatusDigest,
                        untrustedNarrative: handoff.untrustedNarrative
                    ) else { throw StoreError.invalidTask }
                }
            case .ready:
                guard attempt == 0, handoff == .empty, finalization == nil,
                      terminalEvidence == nil else { throw StoreError.invalidTask }
            case .cancelled:
                guard handoff == .empty, terminalEvidence == nil, finalization == nil,
                      !requiresNativeSettlement, cancelRequestedAtMilliseconds > 0,
                      !terminalReason.isEmpty else { throw StoreError.invalidTask }
                if attempt == 0 {
                    guard receipts.isEmpty, nextReceiptSequence == 1, resumeCheckpoint == nil else {
                        throw StoreError.invalidTask
                    }
                }
            case .running, .cancelling, .pausedNeedsRevalidation:
                guard attempt > 0, handoff == .empty, terminalEvidence == nil else { throw StoreError.invalidTask }
            }
        }
    }

    struct Document: Codable, Equatable, Sendable {
        let domain: String
        let version: Int
        var tasks: [Task]

        init(tasks: [Task] = []) {
            domain = "fusion.local-worker-tasks"
            version = currentVersion
            self.tasks = tasks
        }

        private enum CodingKeys: String, CodingKey { case domain, version, tasks }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let decodedDomain = try values.decode(String.self, forKey: .domain)
            let decodedVersion = try values.decode(Int.self, forKey: .version)
            guard decodedDomain == "fusion.local-worker-tasks" else {
                throw StoreError.corrupt
            }
            // Check the document version before asking Codable to decode an
            // old task's incompatible command-string array. A v1 document has
            // no immutable command declarations and cannot regain authority.
            guard decodedVersion == currentVersion else {
                throw StoreError.unsupportedSchema
            }
            domain = decodedDomain
            version = decodedVersion
            tasks = try values.decode([Task].self, forKey: .tasks)
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(domain, forKey: .domain)
            try values.encode(version, forKey: .version)
            try values.encode(tasks, forKey: .tasks)
        }

        func validate() throws {
            guard domain == "fusion.local-worker-tasks",
                  tasks.count <= maximumTasks,
                  Set(tasks.map(\.id)).count == tasks.count,
                  tasks.filter({ $0.phase.isActive }).count <= 1 else {
                throw StoreError.corrupt
            }
            guard version == currentVersion else { throw StoreError.unsupportedSchema }
            try tasks.forEach { try $0.validate() }
        }
    }

    private let rootURL: URL
    /// Present only after a user-authorized legacy device rebind. It anchors
    /// persisted checkout witnesses to the stable UUID of the user's home
    /// volume while live descriptor/name checks remain exact.
    nonisolated let authorizedDeviceRebind: DeviceRebindAuthorization?
    nonisolated var authorizedRecoveryVolumeUUID: UUID? {
        authorizedDeviceRebind?.currentHomeVolumeUUID
    }
    private var document: Document

    init(rootURL: URL) throws {
        self.rootURL = rootURL.standardizedFileURL
        let restored = try Files.transaction(rootURL: self.rootURL) { directory in
            try Files.discardInterruptedWrite(directory: directory)
            var restored = try Files.read(directory: directory)
            var changed = false
            for index in restored.tasks.indices where restored.tasks[index].phase.isActive {
                // A restart cannot prove that an authenticated continuation
                // reached the runtime after a durable receipt. Preserve the
                // factual receipt and make the uncertainty explicit; a resumed
                // attempt receives context instead of replaying a mutation.
                for receiptIndex in restored.tasks[index].receipts.indices
                    where restored.tasks[index].receipts[receiptIndex].delivery == .pending {
                    restored.tasks[index].receipts[receiptIndex].delivery = .deliveryUncertain
                }
                restored.tasks[index].phase = .interrupted
                restored.tasks[index].terminalReason = "Fusion stopped before this task settled. Resume requires fresh authorization."
                restored.tasks[index].updatedAtMilliseconds = Self.now()
                changed = true
            }
            for index in restored.tasks.indices {
                if try Self.migrateCompletionV3ToRollbackReadableV2(&restored.tasks[index]) {
                    changed = true
                }
            }
            if changed {
                try Files.write(restored, directory: directory)
            }
            return restored
        }
        authorizedDeviceRebind = try Files.authorizedDeviceRebind(rootURL: self.rootURL)
        document = restored
    }

    /// Creates an audited, inert proof for an already-drifted legacy journal.
    /// The action is explicit because a legacy binding did not record a stable
    /// volume UUID. Recovery is allowed only when the exact reserved inodes are
    /// still on the current user's home volume; journal/task bytes are not
    /// rewritten and no model or project authority is created here.
    static func authorizeLegacyDeviceRebind(rootURL: URL) throws {
        try Files.authorizeLegacyDeviceRebind(rootURL: rootURL.standardizedFileURL)
    }

    static func canAuthorizeLegacyDeviceRebind(rootURL: URL) -> Bool {
        Files.canAuthorizeLegacyDeviceRebind(rootURL: rootURL.standardizedFileURL)
    }

    /// Captures an inert project identity for a new task. A recovered journal
    /// canonicalizes the transient device field only when the freshly opened
    /// source descriptor is independently proven to be on that same home
    /// volume. External-volume projects retain their exact device identity.
    nonisolated func projectSnapshotForPersistence(
        selection: ProjectSelectionContext,
        sourceDescriptor: Int32
    ) throws -> ProjectSnapshot {
        let project = try ProjectSnapshot(selection: selection)
        guard let recovery = authorizedDeviceRebind,
              try NativeLocalWorkerVolumeIdentity.read(from: sourceDescriptor)
                == recovery.currentHomeVolumeUUID else {
            return project
        }
        return try project.canonicalizingRootDevice(recovery.priorDevice)
    }

    func tasks() throws -> [Task] {
        document = try Files.transaction(rootURL: rootURL) { directory in
            try Files.discardInterruptedWrite(directory: directory)
            return try Files.read(directory: directory)
        }
        return document.tasks
    }

    func create(_ draft: Draft, modelID: String, modelRoute: NativeLocalWorkerModelRoute? = nil,
                now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws -> Task {
        // Once a journal has been explicitly rebound, normalize every newly
        // persisted source/checkout device witness to the original reserved
        // device. Future APFS device renumberings can then relax exactly the
        // same field under the same stable-volume proof instead of needing an
        // unbounded or forgeable history of transient device numbers.
        let task = try Task.make(
            draft: draft,
            modelID: modelID,
            modelRoute: modelRoute,
            now: now,
            canonicalDevice: authorizedDeviceRebind?.priorDevice
        )
        try mutate(now: now) { document in
            guard document.tasks.count < Self.maximumTasks else { throw StoreError.documentTooLarge }
            guard !document.tasks.contains(where: { $0.id == task.id }) else {
                throw StoreError.invalidTask
            }
            document.tasks.append(task)
        }
        return task
    }

    /// Returns the exact provenance digest a summary producer must bind before
    /// it performs any untrusted summarization. A later save recomputes this
    /// digest inside the journal transaction, so caller-provided bytes cannot
    /// substitute a different task or receipt prefix.
    func resumeCheckpointDigest(taskID: UUID, attempt: Int,
                                deliveredReceiptSequence: Int) throws -> String {
        document = try Files.transaction(rootURL: rootURL) { directory in
            try Files.discardInterruptedWrite(directory: directory)
            return try Files.read(directory: directory)
        }
        guard let task = document.tasks.first(where: { $0.id == taskID }),
              task.attempt == attempt else {
            throw StoreError.invalidCheckpoint
        }
        return try Self.resumeCheckpointDigest(
            for: task,
            attempt: attempt,
            deliveredReceiptSequence: deliveredReceiptSequence
        )
    }

    /// Returns the v2 task-history digest for a safe, fully delivered task.
    /// This is test and summary-producer support only; callers cannot use a
    /// digest as authority to resume or execute a worker.
    func taskHistoryResumeCheckpointDigest(taskID: UUID, attempt: Int,
                                           deliveredReceiptSequence: Int) throws -> String {
        document = try Files.transaction(rootURL: rootURL) { directory in
            try Files.discardInterruptedWrite(directory: directory)
            return try Files.read(directory: directory)
        }
        guard let task = document.tasks.first(where: { $0.id == taskID }),
              task.attempt == attempt else {
            throw StoreError.invalidCheckpoint
        }
        return try Self.taskHistoryResumeCheckpointDigest(
            for: task,
            attempt: attempt,
            deliveredReceiptSequence: deliveredReceiptSequence,
            receiptCount: task.receipts.count
        )
    }

    /// Commits only descriptive evidence for the current attempt. This does
    /// not begin/resume a task and deliberately accepts no live authority.
    func saveResumeCheckpoint(_ checkpoint: ResumeCheckpoint,
                              now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws {
        try checkpoint.validateShape()
        try mutate(now: now) { document in
            guard let index = document.tasks.firstIndex(where: { $0.id == checkpoint.taskID }),
                  document.tasks[index].attempt == checkpoint.attempt,
                  [.running, .cancelling, .interrupted, .pausedNeedsRevalidation]
                    .contains(document.tasks[index].phase),
                  checkpoint.createdAtMilliseconds >= document.tasks[index].createdAtMilliseconds,
                  checkpoint.createdAtMilliseconds <= now else {
                throw StoreError.invalidCheckpoint
            }
            try Self.validate(checkpoint, for: document.tasks[index])
            document.tasks[index].resumeCheckpoint = checkpoint
        }
    }

    /// Caller-owned fresh project/model/worktree revalidation is required before
    /// this transition. Stored snapshots are display and invalidation facts only.
    func beginAfterFreshRevalidation(taskID: UUID, now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws -> Task {
        try mutate(now: now) { document in
            // A live retained owner belongs to the whole worker, not merely the
            // task it started from, so a second task must not race its drain.
            // A persisted task whose old owner could not settle is different:
            // retain its private checkout and keep that task quarantined, while
            // allowing another task to begin in its own private checkout.
            guard !document.tasks.contains(where: { $0.phase.isActive }),
                  let index = document.tasks.firstIndex(where: { $0.id == taskID }) else {
                throw StoreError.invalidTransition
            }
            guard [.ready, .interrupted, .pausedNeedsRevalidation].contains(document.tasks[index].phase) else {
                throw StoreError.invalidTransition
            }
            guard !document.tasks[index].requiresNativeSettlement else {
                throw StoreError.invalidTransition
            }
            guard !document.tasks[index].hasUncertainDelivery else {
                throw StoreError.invalidTransition
            }
            document.tasks[index].attempt += 1
            document.tasks[index].nextReceiptSequence = 1
            document.tasks[index].phase = .running
            document.tasks[index].terminalReason = ""
            document.tasks[index].cancelRequestedAtMilliseconds = 0
            // Rebind the durable history to this newly authorized attempt in
            // the same transaction. Sequence zero is meaningful when prior
            // attempts have fully delivered receipts: it says this attempt has
            // not used a tool yet, without turning prior mutations into calls.
            document.tasks[index].resumeCheckpoint = try Self.automaticResumeCheckpoint(
                for: document.tasks[index],
                attempt: document.tasks[index].attempt,
                now: now
            )
        }
        guard let result = document.tasks.first(where: { $0.id == taskID }) else {
            throw StoreError.corrupt
        }
        return result
    }

    @discardableResult
    func appendHostReceipt(_ receipt: Receipt, now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws -> ReceiptReference {
        try mutate(now: now) { document in
            guard let index = document.tasks.firstIndex(where: { $0.id == receipt.taskID }),
                  document.tasks[index].phase == .running || document.tasks[index].phase == .cancelling,
                  document.tasks[index].attempt == receipt.attempt,
                  document.tasks[index].nextReceiptSequence == receipt.sequence,
                  !document.tasks[index].receipts.contains(where: {
                      $0.attempt == receipt.attempt && $0.callID == receipt.callID
                  }), receipt.delivery == .pending else {
                throw StoreError.staleReceipt
            }
            try receipt.validate()
            if receipt.kind == .command {
                guard let declaration = document.tasks[index].validationCommands.first(where: {
                    $0.id == receipt.commandID && $0.definitionDigest == receipt.commandDefinitionDigest
                }), receipt.argumentsDigest == (try Self.declaredCommandArgumentsDigest(commandID: declaration.id)) else {
                    throw StoreError.staleReceipt
                }
            }
            // A pending receipt makes the task-wide history incomplete. Do
            // not leave a previously safe checkpoint available beside an
            // operation whose continuation delivery has not been proven.
            document.tasks[index].resumeCheckpoint = nil
            document.tasks[index].receipts.append(receipt)
            document.tasks[index].nextReceiptSequence += 1
            if receipt.kind == .command && receipt.command.cleanupIncomplete {
                // Keep the attempt active until the bridge records a
                // non-delivery result and drains its native owner. Moving to
                // interrupted here would make the durable receipt impossible
                // to resolve after the final fence decision.
                document.tasks[index].requiresNativeSettlement = true
            }
        }
        return .init(taskID: receipt.taskID, attempt: receipt.attempt,
                     sequence: receipt.sequence, callID: receipt.callID)
    }

    /// The runtime calls this only after its final publication-fence decision.
    /// A pending host outcome is durable before model continuation, while a
    /// rejected continuation remains a durable non-successful fact.
    func resolveDelivery(taskID: UUID, attempt: Int, sequence: Int, callID: String,
                         delivery: Delivery, now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws {
        guard delivery != .pending, NativeWorkspaceToolLimits.validID(callID) else {
            throw StoreError.invalidTask
        }
        try mutate(now: now) { document in
            guard let taskIndex = document.tasks.firstIndex(where: { $0.id == taskID }),
                  document.tasks[taskIndex].attempt == attempt,
                  document.tasks[taskIndex].phase == .running ||
                    document.tasks[taskIndex].phase == .cancelling,
                  let receiptIndex = document.tasks[taskIndex].receipts.firstIndex(where: {
                      $0.attempt == attempt && $0.sequence == sequence && $0.callID == callID
            }), document.tasks[taskIndex].receipts[receiptIndex].delivery == .pending else {
                throw StoreError.staleReceipt
            }
            document.tasks[taskIndex].receipts[receiptIndex].delivery = delivery
            // Any non-delivered outcome stays visible and makes automatic
            // history unavailable. A delivered outcome can rebuild v2 only
            // after every task receipt is settled and safe.
            document.tasks[taskIndex].resumeCheckpoint = try Self.automaticResumeCheckpoint(
                for: document.tasks[taskIndex],
                attempt: attempt,
                now: now
            )
        }
    }

    func requestCancellation(taskID: UUID, attempt: Int, now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws {
        try mutate(now: now) { document in
            guard let index = document.tasks.firstIndex(where: { $0.id == taskID }),
                  document.tasks[index].attempt == attempt,
                  document.tasks[index].phase == .running ||
                    document.tasks[index].phase == .finalizing else {
                throw StoreError.invalidTransition
            }
            document.tasks[index].resumeCheckpoint = nil
            document.tasks[index].phase = .cancelling
            document.tasks[index].cancelRequestedAtMilliseconds = now
        }
    }

    /// Cancels a prepared or paused task before a native runtime owns it. The
    /// terminal record is reviewable, while the private checkout is retained:
    /// task metadata can never acquire deletion authority.
    func cancelDormant(taskID: UUID, reason: String,
                       now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws {
        guard Self.validText(reason, maximum: 4_096) else { throw StoreError.invalidTask }
        try mutate(now: now) { document in
            guard let index = document.tasks.firstIndex(where: { $0.id == taskID }),
                  !document.tasks[index].requiresNativeSettlement,
                  [.ready, .interrupted, .pausedNeedsRevalidation].contains(document.tasks[index].phase) else {
                throw StoreError.invalidTransition
            }
            Self.retirePendingReceipts(of: &document.tasks[index], attempt: document.tasks[index].attempt)
            document.tasks[index].phase = .cancelled
            document.tasks[index].cancelRequestedAtMilliseconds = now
            document.tasks[index].terminalReason = reason
            document.tasks[index].handoff = .empty
            document.tasks[index].resumeCheckpoint = nil
            document.tasks[index].finalization = nil
            document.tasks[index].terminalEvidence = nil
        }
    }

    func settleCancellation(taskID: UUID, attempt: Int, reason: String, now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws {
        guard Self.validText(reason, maximum: 4096) else { throw StoreError.invalidTask }
        try mutate(now: now) { document in
            guard let index = document.tasks.firstIndex(where: { $0.id == taskID }),
                  document.tasks[index].attempt == attempt,
                  document.tasks[index].phase == .cancelling else {
                throw StoreError.invalidTransition
            }
            Self.retirePendingReceipts(of: &document.tasks[index], attempt: attempt)
            document.tasks[index].resumeCheckpoint = nil
            if document.tasks[index].requiresNativeSettlement {
                document.tasks[index].phase = .interrupted
                document.tasks[index].requiresNativeSettlement = true
                document.tasks[index].terminalReason = "Cancellation left an unresolved native settlement."
            } else {
                document.tasks[index].phase = .cancelled
                document.tasks[index].terminalReason = reason
                document.tasks[index].finalization = nil
            }
        }
    }

    /// Resolves the only task state that can survive a failed native drain.
    /// The caller still owns the original live checkout and may call this only
    /// after it has independently observed that exact owner settle. This is
    /// intentionally not a general transition: a copied journal or a fresh
    /// process cannot use it to acquire deletion authority.
    func confirmCancellationAfterNativeSettlement(
        taskID: UUID,
        attempt: Int,
        reason: String,
        now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)
    ) throws {
        guard Self.validText(reason, maximum: 4096) else { throw StoreError.invalidTask }
        try mutate(now: now) { document in
            guard let index = document.tasks.firstIndex(where: { $0.id == taskID }),
                  document.tasks[index].attempt == attempt,
                  document.tasks[index].phase == .interrupted,
                  document.tasks[index].requiresNativeSettlement else {
                throw StoreError.invalidTransition
            }
            Self.retirePendingReceipts(of: &document.tasks[index], attempt: attempt)
            document.tasks[index].resumeCheckpoint = nil
            document.tasks[index].requiresNativeSettlement = false
            document.tasks[index].phase = .cancelled
            document.tasks[index].terminalReason = reason
            document.tasks[index].finalization = nil
        }
    }

    func interrupt(taskID: UUID, attempt: Int, reason: String,
                   requiresNativeSettlement: Bool = false, now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws {
        guard Self.validText(reason, maximum: 4096) else { throw StoreError.invalidTask }
        try mutate(now: now) { document in
            guard let index = document.tasks.firstIndex(where: { $0.id == taskID }),
                  document.tasks[index].attempt == attempt,
                  document.tasks[index].phase.isActive else {
                throw StoreError.invalidTransition
            }
            Self.retirePendingReceipts(of: &document.tasks[index], attempt: attempt)
            document.tasks[index].requiresNativeSettlement =
                document.tasks[index].requiresNativeSettlement || requiresNativeSettlement
            document.tasks[index].phase = .interrupted
            document.tasks[index].terminalReason = reason
            // A finalization boundary belongs only to the attempt that can
            // commit its accompanying Git evidence. An interruption retires
            // that boundary before any later fresh-revalidation attempt.
            document.tasks[index].finalization = nil
            document.tasks[index].resumeCheckpoint = try Self.automaticResumeCheckpoint(
                for: document.tasks[index], attempt: attempt, now: now
            )
        }
    }

    func pauseNeedsRevalidation(taskID: UUID, attempt: Int, reason: String,
                                now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws {
        guard Self.validText(reason, maximum: 4096) else { throw StoreError.invalidTask }
        try mutate(now: now) { document in
            guard let index = document.tasks.firstIndex(where: { $0.id == taskID }),
                  document.tasks[index].attempt == attempt,
                  document.tasks[index].phase.isActive else {
                throw StoreError.invalidTransition
            }
            Self.retirePendingReceipts(of: &document.tasks[index], attempt: attempt)
            document.tasks[index].phase = .pausedNeedsRevalidation
            document.tasks[index].terminalReason = reason
            document.tasks[index].resumeCheckpoint = try Self.automaticResumeCheckpoint(
                for: document.tasks[index], attempt: attempt, now: now
            )
        }
    }

    /// Only a live native owner may call this after it proves the previously
    /// incomplete command or mutation has settled. Revalidation still occurs
    /// before a new attempt can begin.
    func confirmNativeSettlement(taskID: UUID, attempt: Int, reason: String,
                                 now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws {
        guard Self.validText(reason, maximum: 4096) else { throw StoreError.invalidTask }
        try mutate(now: now) { document in
            guard let index = document.tasks.firstIndex(where: { $0.id == taskID }),
                  document.tasks[index].attempt == attempt,
                  document.tasks[index].requiresNativeSettlement,
                  document.tasks[index].cancelRequestedAtMilliseconds == 0,
                  document.tasks[index].finalization == nil,
                  [.interrupted, .pausedNeedsRevalidation].contains(document.tasks[index].phase) else {
                throw StoreError.invalidTransition
            }
            document.tasks[index].requiresNativeSettlement = false
            document.tasks[index].phase = .pausedNeedsRevalidation
            document.tasks[index].terminalReason = reason
            document.tasks[index].resumeCheckpoint = try Self.automaticResumeCheckpoint(
                for: document.tasks[index], attempt: attempt, now: now
            )
        }
    }

    /// Free-form model narration and a digest-shaped value are never enough to
    /// commit task completion. Freezing the receipt boundary first prevents a
    /// late or replayed tool call from changing the evidence that the retained
    /// runtime will later reconcile with Git and checkout settlement.
    @discardableResult
    func beginFinalization(taskID: UUID, attempt: Int,
                           completionOnly: Bool = false,
                           now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws -> Finalization {
        try beginFinalizationPersistingEvidenceVersion(
            taskID: taskID,
            attempt: attempt,
            completionOnly: completionOnly,
            evidenceVersionOverride: nil,
            now: now
        )
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    /// Produces the short-lived build-193 wire value so migration behavior can
    /// be regression-tested without exposing that value in release builds.
    @discardableResult
    func beginCompletionV3FinalizationForMigrationTest(
        taskID: UUID,
        attempt: Int,
        now: Int64
    ) throws -> Finalization {
        try beginFinalizationPersistingEvidenceVersion(
            taskID: taskID,
            attempt: attempt,
            completionOnly: true,
            evidenceVersionOverride: .taskHistoryCompletionV3,
            now: now
        )
    }
#endif

    private func beginFinalizationPersistingEvidenceVersion(
        taskID: UUID,
        attempt: Int,
        completionOnly: Bool,
        evidenceVersionOverride: Finalization.EvidenceVersion?,
        now: Int64
    ) throws -> Finalization {
        var generated: Finalization?
        try mutate(now: now) { document in
            guard let index = document.tasks.firstIndex(where: { $0.id == taskID }),
                  document.tasks[index].attempt == attempt,
                  document.tasks[index].phase == .running,
                  !document.tasks[index].requiresNativeSettlement,
                  document.tasks[index].receipts.filter({ $0.attempt == attempt })
                    .allSatisfy({ $0.delivery == .delivered }) else {
                throw StoreError.invalidTransition
            }
            let finalizationID = UUID()
            let task = document.tasks[index]
            let evidenceVersion: Finalization.EvidenceVersion
            if completionOnly {
                guard Self.canFinalizeFromTaskHistory(task) else {
                    throw StoreError.invalidTransition
                }
                // Keep the persisted row readable by build 190. Its v2
                // settlement remains conservative (failed due to the historical
                // read), while the current app derives the successful
                // presentation from the same strict receipt predicate.
                evidenceVersion = evidenceVersionOverride ?? .taskHistoryV2
            } else {
                guard evidenceVersionOverride == nil else {
                    throw StoreError.invalidTransition
                }
                evidenceVersion = task.validationCommands.count <= 1
                    ? .taskHistoryV2
                    : .currentAttemptV1
            }
            let boundary = task.nextReceiptSequence - 1
            let receiptCount = evidenceVersion == .currentAttemptV1 ? 0 : task.receipts.count
            let finalization = try Finalization(
                id: finalizationID,
                taskID: taskID,
                attempt: attempt,
                deliveredReceiptSequence: boundary,
                receiptBoundaryDigest: Self.finalizationReceiptDigest(
                    for: task,
                    attempt: attempt,
                    deliveredReceiptSequence: boundary,
                    finalizationID: finalizationID,
                    evidenceVersion: evidenceVersion,
                    receiptCount: receiptCount
                ),
                startedAtMilliseconds: now,
                evidenceVersion: evidenceVersion,
                receiptCount: receiptCount
            )
            document.tasks[index].finalization = finalization
            document.tasks[index].requiresNativeSettlement = true
            document.tasks[index].phase = .finalizing
            document.tasks[index].resumeCheckpoint = nil
            generated = finalization
        }
        guard let generated else { throw StoreError.corrupt }
        return generated
    }

    /// Atomically records the only terminal success/failure transition for a
    /// Local Worker attempt. The retained runtime owner supplies the exact
    /// finalization token and fixed-checkout Git observation after its process
    /// and checkout are settled; this store derives the user-visible outcome
    /// solely from those facts and durable tool receipts.
    @discardableResult
    func commitFinalization(
        taskID: UUID,
        attempt: Int,
        finalization: Finalization,
        git: NativeLocalWorkerGitEvidence.Evidence,
        untrustedNarrative: String,
        now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)
    ) throws -> Task {
        guard Self.validText(untrustedNarrative, maximum: 16_384) else {
            throw StoreError.invalidTask
        }
        try mutate(now: now) { document in
            guard let index = document.tasks.firstIndex(where: { $0.id == taskID }),
                  document.tasks[index].attempt == attempt,
                  document.tasks[index].phase == .finalizing,
                  document.tasks[index].requiresNativeSettlement,
                  document.tasks[index].cancelRequestedAtMilliseconds == 0,
                  document.tasks[index].finalization == finalization,
                  document.tasks[index].receipts.filter({ $0.attempt == attempt })
                    .allSatisfy({ $0.delivery == .delivered }) else {
                throw StoreError.invalidTransition
            }

            let finalGit = try Self.finalGitEvidence(from: git, for: document.tasks[index])
            let evidence = try TerminalEvidence(
                task: document.tasks[index],
                finalization: finalization,
                git: finalGit,
                committedAtMilliseconds: now
            )
            let handoff = Self.handoff(
                for: document.tasks[index],
                finalStatusDigest: evidence.settlementDigest,
                untrustedNarrative: untrustedNarrative,
                requireDeliveredPassingValidationCommands: true,
                validationEvidence: finalization.evidenceVersion
            )
            document.tasks[index].handoff = handoff
            document.tasks[index].terminalEvidence = evidence
            document.tasks[index].requiresNativeSettlement = false
            document.tasks[index].resumeCheckpoint = nil
            if handoff.unresolved.isEmpty {
                document.tasks[index].phase = .completed
                document.tasks[index].terminalReason = ""
            } else {
                document.tasks[index].phase = .failed
                document.tasks[index].terminalReason =
                    "Trusted task receipts contain unresolved outcomes."
            }
        }
        guard let committed = document.tasks.first(where: { $0.id == taskID }) else {
            throw StoreError.corrupt
        }
        return committed
    }

    /// This is presentation-only and cannot persist a terminal task outcome.
    /// The eventual retained runtime owner will atomically commit a receipt-
    /// derived handoff only after its exact model, tools, Git and checkout
    /// owners have settled.
    func previewHandoff(taskID: UUID, attempt: Int, finalStatusDigest: String,
                        untrustedNarrative: String) throws -> Handoff {
        guard Self.validDigest(finalStatusDigest),
              Self.validText(untrustedNarrative, maximum: 16_384),
              let task = document.tasks.first(where: { $0.id == taskID }),
              task.attempt == attempt,
              [.running, .finalizing].contains(task.phase) else {
            throw StoreError.invalidTransition
        }
        return Self.handoff(for: task, finalStatusDigest: finalStatusDigest,
                            untrustedNarrative: untrustedNarrative)
    }

    /// Retiring a local attempt also retires its publication fence. A receipt is
    /// evidence that the native tool ran, while an unresolved continuation must
    /// remain uncertain so a resumed Qwen task never replays a mutation.
    private static func retirePendingReceipts(of task: inout Task, attempt: Int) {
        for receiptIndex in task.receipts.indices
            where task.receipts[receiptIndex].attempt == attempt &&
                    task.receipts[receiptIndex].delivery == .pending {
            task.receipts[receiptIndex].delivery = .deliveryUncertain
        }
    }

    private func mutate(now: Int64, _ body: (inout Document) throws -> Void) throws {
        let latest = try Files.transaction(rootURL: rootURL) { directory in
            try Files.discardInterruptedWrite(directory: directory)
            var latest = try Files.read(directory: directory)
            try body(&latest)
            for index in latest.tasks.indices {
                latest.tasks[index].updatedAtMilliseconds = now
            }
            try latest.validate()
            try Files.write(latest, directory: directory)
            return latest
        }
        document = latest
    }

    private static func handoff(
        for task: Task,
        finalStatusDigest: String,
        untrustedNarrative: String,
        requireDeliveredPassingValidationCommands: Bool = false,
        validationEvidence: Finalization.EvidenceVersion = .currentAttemptV1
    ) -> Handoff {
        var files: [FileEvidence] = []
        var commands: [CommandEvidence] = []
        var unresolved: [String] = []
        for receipt in task.receipts {
            switch receipt.kind {
            case .mutation:
                files.append(.init(path: receipt.path, byteCount: receipt.byteCount, sha256: receipt.sha256))
            case .command:
                commands.append(.init(sequence: receipt.sequence, status: receipt.command.status,
                                      exitCode: receipt.command.exitCode, passed: receipt.command.passed,
                                      outputDigest: receipt.command.outputDigest))
                if !receipt.command.passed {
                    unresolved.append("Command receipt \(receipt.sequence) did not pass.")
                }
            case .noMutation:
                // A delivered failed read is inert observation evidence. In the
                // narrowly admitted history-v2 completion path, later verified
                // mutations plus a fresh passing validation already establish
                // the terminal result, so the historical read failure must not
                // force that otherwise complete task back to failed. Other
                // no-mutation outcomes remain unresolved and fail closed.
                let isInertHistoricalRead = requireDeliveredPassingValidationCommands
                    && validationEvidence == .taskHistoryCompletionV3
                    && receipt.delivery == .delivered
                    && ["readFile", "readFileRange"].contains(receipt.toolName)
                if !isInertHistoricalRead {
                    unresolved.append(receipt.detail)
                }
            case .read:
                break
            }
            switch receipt.delivery {
            case .delivered:
                break
            case .pending:
                unresolved.append("Tool outcome \(receipt.sequence) is awaiting delivery confirmation.")
            case .notDeliveredAfterRevocation:
                unresolved.append("Tool outcome \(receipt.sequence) was not delivered after revocation.")
            case .deliveryUncertain:
                unresolved.append("Tool outcome \(receipt.sequence) has uncertain continuation delivery; inspect before retrying.")
            }
        }
        if requireDeliveredPassingValidationCommands {
            let deliveredPassingCommands = deliveredPassingValidationCommands(
                for: task,
                evidenceVersion: validationEvidence
            )
            for declaration in task.validationCommands where !deliveredPassingCommands.contains(declaration.id) {
                unresolved.append("Declared validation command \(declaration.id) has no delivered passing receipt.")
            }
        }
        let deduplicated = Dictionary(files.map { ($0.path, $0) },
                                      uniquingKeysWith: { _, newer in newer })
            .values.sorted { $0.path < $1.path }
        return .init(changedFiles: deduplicated, commandResults: commands,
                     unresolved: unresolved, finalStatusDigest: finalStatusDigest,
                     untrustedNarrative: untrustedNarrative)
    }

    /// A v2 task may carry one declared command across a restart only when all
    /// later receipts are verified reads. A mutation or any subsequent command
    /// could have changed the checkout with no whole-worktree revision witness,
    /// so it invalidates the carried pass. The legacy path preserves v1's
    /// current-attempt-only rule for already-created multi-command tasks.
    private static func deliveredPassingValidationCommands(
        for task: Task,
        evidenceVersion: Finalization.EvidenceVersion
    ) -> Set<String> {
        switch evidenceVersion {
        case .currentAttemptV1:
            return Set(task.receipts.compactMap { receipt -> String? in
                guard receipt.attempt == task.attempt,
                      receipt.kind == .command,
                      receipt.delivery == .delivered,
                      receipt.command.passed else {
                    return nil
                }
                return receipt.commandID
            })
        case .taskHistoryV2, .taskHistoryCompletionV3:
            return Set(task.receipts.enumerated().compactMap { offset, receipt -> String? in
                guard receipt.kind == .command,
                      receipt.delivery == .delivered,
                      receipt.command.passed,
                      task.receipts.dropFirst(offset + 1).allSatisfy({
                          $0.kind == .read && $0.delivery == .delivered
                      }) else {
                    return nil
                }
                return receipt.commandID
            })
        }
    }

    /// Returns true only for the narrow restart case where the atomically
    /// admitted task already carries all evidence required by the existing v2
    /// terminal-settlement contract. This is authority selection, not a model
    /// hint: callers may use it to omit project tools entirely, but must never
    /// use checkpoint prose or a partial receipt prefix to enter this mode.
    static func canFinalizeFromTaskHistory(_ task: Task) -> Bool {
        guard task.phase == .running,
              completionOnlyReceiptHistoryIsSafe(task),
              let checkpoint = task.resumeCheckpoint,
              checkpoint.evidenceVersion == .taskHistoryV2,
              checkpoint.attempt == task.attempt,
              checkpoint.deliveredReceiptSequence == 0,
              checkpoint.receiptCount == task.receipts.count,
              (try? validate(checkpoint, for: task)) != nil else {
            return false
        }
        return Set(task.validationCommands.map(\.id)).isSubset(
            of: deliveredPassingValidationCommands(for: task, evidenceVersion: .taskHistoryV2)
        )
    }

    private static func completionOnlyReceiptHistoryIsSafe(_ task: Task) -> Bool {
        guard task.attempt > 1,
              task.nextReceiptSequence == 1,
              task.validationCommands.count == 1,
              !task.receipts.isEmpty,
              task.receipts.allSatisfy({ $0.delivery == .delivered }),
              !task.receipts.contains(where: { $0.attempt == task.attempt }),
              task.receipts.contains(where: { $0.kind == .mutation }),
              !task.receipts.contains(where: {
                  $0.kind == .noMutation
                    && !["readFile", "readFileRange"].contains($0.toolName)
              }),
              task.receipts.filter({ $0.kind == .command })
                .allSatisfy({ $0.command.passed }) else { return false }
        return Set(task.validationCommands.map(\.id)).isSubset(
            of: deliveredPassingValidationCommands(for: task, evidenceVersion: .taskHistoryV2)
        )
    }

    private static func isSettledCompletionFromTaskHistory(_ task: Task) -> Bool {
        guard task.phase == .failed,
              !task.requiresNativeSettlement,
              task.cancelRequestedAtMilliseconds == 0,
              let finalization = task.finalization,
              finalization.evidenceVersion == .taskHistoryV2,
              let terminalEvidence = task.terminalEvidence,
              terminalEvidence.finalization == finalization,
              completionOnlyReceiptHistoryIsSafe(task) else { return false }
        let expected = handoff(
            for: task,
            finalStatusDigest: terminalEvidence.settlementDigest,
            untrustedNarrative: task.handoff.untrustedNarrative,
            requireDeliveredPassingValidationCommands: true,
            validationEvidence: .taskHistoryV2
        )
        return task.handoff == expected
            && !expected.unresolved.isEmpty
            && expected.unresolved.allSatisfy { unresolved in
                task.receipts.contains {
                    $0.kind == .noMutation
                        && $0.delivery == .delivered
                        && ["readFile", "readFileRange"].contains($0.toolName)
                        && $0.detail == unresolved
                }
            }
    }

    /// Repairs the one build-193 wire value before any subsequent write. The
    /// receipts, finalization identity, Git observation and timestamps remain
    /// intact; only v2-compatible boundary/settlement digests and the
    /// conservative failed outcome are derived again.
    private static func migrateCompletionV3ToRollbackReadableV2(_ task: inout Task) throws -> Bool {
        guard let prior = task.finalization,
              prior.evidenceVersion == .taskHistoryCompletionV3 else { return false }
        let replacement = Finalization(
            id: prior.id,
            taskID: prior.taskID,
            attempt: prior.attempt,
            deliveredReceiptSequence: prior.deliveredReceiptSequence,
            receiptBoundaryDigest: try finalizationReceiptDigest(
                for: task,
                attempt: prior.attempt,
                deliveredReceiptSequence: prior.deliveredReceiptSequence,
                finalizationID: prior.id,
                evidenceVersion: .taskHistoryV2,
                receiptCount: prior.receiptCount
            ),
            startedAtMilliseconds: prior.startedAtMilliseconds,
            evidenceVersion: .taskHistoryV2,
            receiptCount: prior.receiptCount
        )
        task.finalization = replacement

        guard let priorTerminal = task.terminalEvidence else {
            // A restart changes an in-flight finalization to interrupted before
            // this migration runs. Keep native settlement required and preserve
            // every other field while replacing only the rollback-incompatible
            // boundary marker and digest.
            guard task.phase == .interrupted,
                  task.requiresNativeSettlement else {
                throw StoreError.invalidTask
            }
            try task.validate()
            return true
        }
        guard priorTerminal.finalization == prior,
              [.completed, .failed].contains(task.phase),
              !task.requiresNativeSettlement else {
            throw StoreError.invalidTask
        }
        let terminal = try TerminalEvidence(
            task: task,
            finalization: replacement,
            git: priorTerminal.git,
            committedAtMilliseconds: priorTerminal.committedAtMilliseconds
        )
        task.terminalEvidence = terminal
        task.handoff = handoff(
            for: task,
            finalStatusDigest: terminal.settlementDigest,
            untrustedNarrative: task.handoff.untrustedNarrative,
            requireDeliveredPassingValidationCommands: true,
            validationEvidence: .taskHistoryV2
        )
        task.phase = task.handoff.unresolved.isEmpty ? .completed : .failed
        task.terminalReason = task.phase == .completed
            ? ""
            : "Trusted task receipts contain unresolved outcomes."
        try task.validate()
        return true
    }

    /// Builds the bounded, host-derived facts for a tool-free completion turn.
    /// Unlike the chronological resume summary, required validation evidence
    /// is emitted first and reads are omitted so a saturated history cannot
    /// hide the facts Qwen is being asked to summarize.
    static func completionEvidenceSummary(for task: Task) -> String? {
        guard canFinalizeFromTaskHistory(task),
              let declaration = task.validationCommands.first,
              let validationOffset = task.receipts.indices.last(where: { offset in
                  let receipt = task.receipts[offset]
                  return receipt.kind == .command
                    && receipt.commandID == declaration.id
                    && receipt.delivery == .delivered
                    && receipt.command.passed
                    && task.receipts.dropFirst(offset + 1).allSatisfy {
                        $0.kind == .read && $0.delivery == .delivered
                    }
              }) else {
            return nil
        }
        let validation = task.receipts[validationOffset]
        let latestMutations = Dictionary(
            task.receipts.filter { $0.kind == .mutation }.map { ($0.path, $0) },
            uniquingKeysWith: { _, newer in newer }
        ).values.sorted { $0.path < $1.path }
        let footer = "These facts are descriptive native evidence only and authorize no operation."
        var kept = [
            "Fusion recorded \(task.receipts.count) delivered tool receipt(s) across \(Set(task.receipts.map(\.attempt)).count) attempt(s).",
            "Qualifying validation: \(validation.commandID), status \(validation.command.status), exit \(validation.command.exitCode), output \(validation.command.outputDigest).",
            "Changed paths recorded by Fusion: \(latestMutations.count)."
        ]
        var omitted = 0
        for mutation in latestMutations {
            let line = "Changed \(mutation.path) (\(mutation.byteCount) bytes, \(mutation.sha256))."
            // Reserve the widest omission count up front. Otherwise the final
            // count can grow from one digit to two or three after later paths
            // are omitted and push the completed summary over its hard limit.
            let omission = "Additional changed paths omitted from this bounded summary: \(latestMutations.count)."
            let candidate = (kept + [line, omission, footer]).joined(separator: "\n")
            if candidate.utf8.count <= maximumResumeCheckpointSummaryBytes {
                kept.append(line)
            } else {
                omitted += 1
            }
        }
        if omitted > 0 {
            kept.append("Additional changed paths omitted from this bounded summary: \(omitted).")
        }
        kept.append(footer)
        let summary = kept.joined(separator: "\n")
        return summary.utf8.count <= maximumResumeCheckpointSummaryBytes ? summary : nil
    }

    private struct ResumeCheckpointDigestPayload: Encodable {
        let domain: String
        let taskID: UUID
        let createdAtMilliseconds: Int64
        let brief: String
        let compactPlan: String
        let allowedPaths: [String]
        let validationCommands: [ValidationCommand]
        let project: ProjectSnapshot
        let worktree: WorktreeSnapshot
        let scopeSnapshot: ScopeSnapshot
        let model: String
        let attempt: Int
        let deliveredReceiptSequence: Int
        let receipts: [Receipt]
    }

    /// Versioned separately from v1 so existing resume-checkpoint digests and
    /// journals keep their exact contract. The receipt prefix is bounded and
    /// ordered; it excludes current-attempt outcomes still awaiting delivery.
    private struct TaskHistoryResumeCheckpointDigestPayload: Encodable {
        let domain: String
        let taskID: UUID
        let createdAtMilliseconds: Int64
        let brief: String
        let compactPlan: String
        let allowedPaths: [String]
        let validationCommands: [ValidationCommand]
        let project: ProjectSnapshot
        let worktree: WorktreeSnapshot
        let scopeSnapshot: ScopeSnapshot
        let model: String
        let attempt: Int
        let deliveredReceiptSequence: Int
        let receiptCount: Int
        let receipts: [Receipt]
    }

    private struct FinalizationReceiptBoundaryPayload: Encodable {
        let domain: String
        let taskID: UUID
        let attempt: Int
        let finalizationID: UUID
        let deliveredReceiptSequence: Int
        let receipts: [Receipt]
    }

    /// The v2 boundary binds the complete durable history that a resumed worker
    /// may rely on, plus the immutable task declarations and private-checkout
    /// identity. It is intentionally separate from the v1 payload so old
    /// finalization tokens retain their original byte contract.
    private struct TaskHistoryFinalizationBoundaryPayload: Encodable {
        let domain: String
        let taskID: UUID
        let createdAtMilliseconds: Int64
        let brief: String
        let compactPlan: String
        let allowedPaths: [String]
        let validationCommands: [ValidationCommand]
        let project: ProjectSnapshot
        let worktree: WorktreeSnapshot
        let scopeSnapshot: ScopeSnapshot
        let model: String
        let attempt: Int
        let finalizationID: UUID
        let deliveredReceiptSequence: Int
        let receiptCount: Int
        let receipts: [Receipt]
    }

    /// Keep legacy settlement bytes stable even though Finalization now has a
    /// v2 discriminator. Existing v4 completed/failed tasks must validate with
    /// their historical digest after any later task-journal write.
    private struct LegacyFinalizationPayload: Encodable {
        let id: UUID
        let taskID: UUID
        let attempt: Int
        let deliveredReceiptSequence: Int
        let receiptBoundaryDigest: String
        let startedAtMilliseconds: Int64

        init(_ finalization: Finalization) {
            id = finalization.id
            taskID = finalization.taskID
            attempt = finalization.attempt
            deliveredReceiptSequence = finalization.deliveredReceiptSequence
            receiptBoundaryDigest = finalization.receiptBoundaryDigest
            startedAtMilliseconds = finalization.startedAtMilliseconds
        }
    }

    private struct LegacyTerminalSettlementPayload: Encodable {
        let domain: String
        let taskID: UUID
        let attempt: Int
        let finalization: LegacyFinalizationPayload
        let branch: String
        let baseHEAD: String
        let git: FinalGitEvidence
        let committedAtMilliseconds: Int64
    }

    private struct TaskHistoryTerminalSettlementPayload: Encodable {
        let domain: String
        let taskID: UUID
        let attempt: Int
        let finalization: Finalization
        let branch: String
        let baseHEAD: String
        let git: FinalGitEvidence
        let committedAtMilliseconds: Int64
    }

    private static func finalGitEvidence(
        from evidence: NativeLocalWorkerGitEvidence.Evidence,
        for task: Task
    ) throws -> FinalGitEvidence {
        guard evidence.statusBytes.count <= NativeLocalWorkerGitEvidence.maximumStatusBytes,
              evidence.diff.count <= NativeLocalWorkerGitEvidence.maximumDiffBytes,
              evidence.digest == NativeLocalWorkerGitEvidence.evidenceDigest(
                status: evidence.statusBytes,
                diff: evidence.diff
              ) else {
            throw StoreError.invalidTask
        }
        let parsed: GitStatusSnapshot
        do {
            parsed = try GitStatusParser.parse(evidence.statusBytes)
        } catch {
            throw StoreError.invalidTask
        }
        guard parsed == evidence.status,
              case .commit(let statusHead) = parsed.head,
              statusHead == evidence.head,
              parsed.branch == Data(task.worktree.branch.utf8) else {
            throw StoreError.invalidTask
        }
        return try .init(
            head: evidence.head,
            statusByteCount: evidence.statusBytes.count,
            diffByteCount: evidence.diff.count,
            digest: evidence.digest
        )
    }

    private static func validate(_ checkpoint: ResumeCheckpoint, for task: Task) throws {
        try checkpoint.validateShape()
        guard checkpoint.taskID == task.id,
              checkpoint.attempt == task.attempt,
              checkpoint.createdAtMilliseconds >= task.createdAtMilliseconds else {
            throw StoreError.invalidCheckpoint
        }
        switch checkpoint.evidenceVersion {
        case .currentAttemptV1:
            guard checkpoint.receiptCount == 0,
                  checkpoint.sourceDigest == (try resumeCheckpointDigest(
                    for: task,
                    attempt: checkpoint.attempt,
                    deliveredReceiptSequence: checkpoint.deliveredReceiptSequence
                  )) else {
                throw StoreError.invalidCheckpoint
            }
        case .taskHistoryV2:
            // A v2 checkpoint is usable only when it commits to every receipt
            // in the task. Do not omit an uncertain/revoked outcome merely to
            // provide a more convenient resume prompt.
            guard !task.requiresNativeSettlement,
                  [.running, .interrupted, .pausedNeedsRevalidation].contains(task.phase),
                  checkpoint.receiptCount == task.receipts.count,
                  !task.receipts.isEmpty,
                  task.receipts.allSatisfy({ $0.delivery == .delivered }),
                  checkpoint.sourceDigest == (try taskHistoryResumeCheckpointDigest(
                    for: task,
                    attempt: checkpoint.attempt,
                    deliveredReceiptSequence: checkpoint.deliveredReceiptSequence,
                    receiptCount: checkpoint.receiptCount
                  )) else {
                throw StoreError.invalidCheckpoint
            }
        }
    }

    /// Legacy v1 binds one current-attempt prefix. Preserve this exact payload
    /// and digest so existing journals remain valid after an unrelated write.
    private static func resumeCheckpointDigest(for task: Task, attempt: Int,
                                               deliveredReceiptSequence: Int) throws -> String {
        guard attempt > 0, attempt <= task.attempt, deliveredReceiptSequence >= 0 else {
            throw StoreError.invalidCheckpoint
        }
        let prefix = task.receipts.filter {
            $0.attempt == attempt && $0.sequence <= deliveredReceiptSequence
        }
        guard prefix.count == deliveredReceiptSequence else {
            throw StoreError.invalidCheckpoint
        }
        for (offset, receipt) in prefix.enumerated() {
            guard receipt.sequence == offset + 1, receipt.delivery == .delivered else {
                throw StoreError.invalidCheckpoint
            }
        }
        let payload = ResumeCheckpointDigestPayload(
            domain: "fusion.local-worker.resume-checkpoint.v1",
            taskID: task.id,
            createdAtMilliseconds: task.createdAtMilliseconds,
            brief: task.brief,
            compactPlan: task.compactPlan,
            allowedPaths: task.allowedPaths,
            validationCommands: task.validationCommands,
            project: task.project,
            worktree: task.worktree,
            scopeSnapshot: task.scopeSnapshot,
            model: task.model,
            attempt: attempt,
            deliveredReceiptSequence: deliveredReceiptSequence,
            receipts: prefix
        )
        return try digest(payload)
    }

    /// V2 binds the complete, ordered durable task history. Its current attempt
    /// boundary can be zero when an authorized retry has not yet called a tool.
    private static func taskHistoryResumeCheckpointDigest(
        for task: Task,
        attempt: Int,
        deliveredReceiptSequence: Int,
        receiptCount: Int
    ) throws -> String {
        guard attempt > 0, attempt == task.attempt,
              receiptCount == task.receipts.count,
              receiptCount > 0,
              deliveredReceiptSequence >= 0,
              task.receipts.allSatisfy({ $0.delivery == .delivered }) else {
            throw StoreError.invalidCheckpoint
        }
        let currentAttempt = task.receipts.filter { $0.attempt == attempt }
        guard currentAttempt.count == deliveredReceiptSequence else {
            throw StoreError.invalidCheckpoint
        }
        for (offset, receipt) in currentAttempt.enumerated() {
            guard receipt.sequence == offset + 1 else { throw StoreError.invalidCheckpoint }
        }
        let payload = TaskHistoryResumeCheckpointDigestPayload(
            domain: "fusion.local-worker.resume-checkpoint.v2",
            taskID: task.id,
            createdAtMilliseconds: task.createdAtMilliseconds,
            brief: task.brief,
            compactPlan: task.compactPlan,
            allowedPaths: task.allowedPaths,
            validationCommands: task.validationCommands,
            project: task.project,
            worktree: task.worktree,
            scopeSnapshot: task.scopeSnapshot,
            model: task.model,
            attempt: attempt,
            deliveredReceiptSequence: deliveredReceiptSequence,
            receiptCount: receiptCount,
            receipts: task.receipts
        )
        return try digest(payload)
    }

    private static func digest<T: Encodable>(_ payload: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(payload)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// Produces safe v2 evidence only when the complete task history is fully
    /// delivered and its native owner has settled. A nil return deliberately
    /// removes context rather than inviting a replay of an ambiguous write.
    private static func automaticResumeCheckpoint(
        for task: Task,
        attempt: Int,
        now: Int64
    ) throws -> ResumeCheckpoint? {
        guard attempt == task.attempt,
              !task.requiresNativeSettlement,
              [.running, .interrupted, .pausedNeedsRevalidation].contains(task.phase),
              !task.receipts.isEmpty,
              task.receipts.allSatisfy({ $0.delivery == .delivered }) else {
            return nil
        }
        let currentAttempt = task.receipts.filter { $0.attempt == attempt }
        for (offset, receipt) in currentAttempt.enumerated() {
            guard receipt.sequence == offset + 1 else { return nil }
        }
        let receiptCount = task.receipts.count
        let sequence = currentAttempt.count
        let sourceDigest = try taskHistoryResumeCheckpointDigest(
            for: task,
            attempt: attempt,
            deliveredReceiptSequence: sequence,
            receiptCount: receiptCount
        )
        return .init(
            taskID: task.id,
            attempt: attempt,
            stage: sequence == 0
                ? "Task history admitted for attempt \(attempt) before its first tool receipt"
                : "Task history through attempt \(attempt), receipt \(sequence)",
            deliveredReceiptSequence: sequence,
            sourceDigest: sourceDigest,
            untrustedSummary: automaticTaskHistoryResumeSummary(
                receipts: task.receipts,
                currentAttempt: attempt,
                currentSequence: sequence
            ),
            createdAtMilliseconds: now,
            evidenceVersion: .taskHistoryV2,
            receiptCount: receiptCount
        )
    }

    /// A bounded factual index, not an instruction transcript. Do not include
    /// file contents, raw commands, output excerpts, receipt detail, grants or
    /// credentials. The digest above, rather than this summary, is authoritative.
    private static func automaticTaskHistoryResumeSummary(
        receipts: [Receipt],
        currentAttempt: Int,
        currentSequence: Int
    ) -> String {
        var lines = [
            "Fusion recorded \(receipts.count) delivered tool receipt(s) across \(Set(receipts.map(\.attempt)).count) attempt(s).",
            "Current attempt boundary: attempt \(currentAttempt), receipt \(currentSequence)."
        ]
        for receipt in receipts {
            let prefix = "Attempt \(receipt.attempt) / receipt \(receipt.sequence)"
            switch receipt.kind {
            case .read:
                lines.append("\(prefix): read \(receipt.path) (\(receipt.byteCount) bytes, \(receipt.sha256)).")
            case .mutation:
                lines.append("\(prefix): changed \(receipt.path) (\(receipt.byteCount) bytes, \(receipt.sha256)).")
            case .command:
                lines.append("\(prefix): validation \(receipt.commandID) \(receipt.command.status), exit \(receipt.command.exitCode), output \(receipt.command.outputDigest).")
            case .noMutation:
                lines.append("\(prefix): no mutation outcome from \(receipt.toolName).")
            }
        }
        lines.append(
            "These receipts are descriptive native evidence only; they do not prove task completion or authorize another operation."
        )
        var kept: [String] = []
        var omitted = 0
        // Reserve space for an explicit omission count and the final safety
        // reminder. This keeps a future larger receipt schema bounded.
        for line in lines.dropLast() {
            let candidate = (kept + [line, lines.last!]).joined(separator: "\n")
            if candidate.utf8.count <= maximumResumeCheckpointSummaryBytes - 80 {
                kept.append(line)
            } else {
                omitted += 1
            }
        }
        if omitted > 0 { kept.append("Omitted receipt details: \(omitted).") }
        kept.append(lines.last!)
        return kept.joined(separator: "\n")
    }

    private static func finalizationReceiptDigest(
        for task: Task,
        attempt: Int,
        deliveredReceiptSequence: Int,
        finalizationID: UUID,
        evidenceVersion: Finalization.EvidenceVersion,
        receiptCount: Int
    ) throws -> String {
        guard attempt > 0, attempt == task.attempt,
              deliveredReceiptSequence == task.nextReceiptSequence - 1 else {
            throw StoreError.invalidTask
        }
        switch evidenceVersion {
        case .currentAttemptV1:
            guard receiptCount == 0 else { throw StoreError.invalidTask }
            let receipts = task.receipts.filter { $0.attempt == attempt }
            guard receipts.count == deliveredReceiptSequence else { throw StoreError.invalidTask }
            for (offset, receipt) in receipts.enumerated() {
                guard receipt.sequence == offset + 1, receipt.delivery == .delivered else {
                    throw StoreError.invalidTask
                }
            }
            let payload = FinalizationReceiptBoundaryPayload(
                domain: "fusion.local-worker.finalization-boundary.v1",
                taskID: task.id,
                attempt: attempt,
                finalizationID: finalizationID,
                deliveredReceiptSequence: deliveredReceiptSequence,
                receipts: receipts
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let bytes = try encoder.encode(payload)
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        case .taskHistoryV2, .taskHistoryCompletionV3:
            guard receiptCount == task.receipts.count else { throw StoreError.invalidTask }
            let currentAttemptReceipts = task.receipts.filter { $0.attempt == attempt }
            guard currentAttemptReceipts.count == deliveredReceiptSequence else {
                throw StoreError.invalidTask
            }
            for (offset, receipt) in currentAttemptReceipts.enumerated() {
                guard receipt.sequence == offset + 1, receipt.delivery == .delivered else {
                    throw StoreError.invalidTask
                }
            }
            let payload = TaskHistoryFinalizationBoundaryPayload(
                domain: evidenceVersion == .taskHistoryV2
                    ? "fusion.local-worker.finalization-boundary.v2"
                    : "fusion.local-worker.finalization-boundary.v3-completion",
                taskID: task.id,
                createdAtMilliseconds: task.createdAtMilliseconds,
                brief: task.brief,
                compactPlan: task.compactPlan,
                allowedPaths: task.allowedPaths,
                validationCommands: task.validationCommands,
                project: task.project,
                worktree: task.worktree,
                scopeSnapshot: task.scopeSnapshot,
                model: task.model,
                attempt: attempt,
                finalizationID: finalizationID,
                deliveredReceiptSequence: deliveredReceiptSequence,
                receiptCount: receiptCount,
                receipts: task.receipts
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let bytes = try encoder.encode(payload)
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
    }

    private static func terminalSettlementDigest(
        for task: Task,
        finalization: Finalization,
        git: FinalGitEvidence,
        committedAtMilliseconds: Int64
    ) throws -> String {
        try finalization.validate(for: task)
        try git.validate()
        guard committedAtMilliseconds >= finalization.startedAtMilliseconds else {
            throw StoreError.invalidTask
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes: Data
        switch finalization.evidenceVersion {
        case .currentAttemptV1:
            bytes = try encoder.encode(LegacyTerminalSettlementPayload(
                domain: "fusion.local-worker.terminal-settlement.v1",
                taskID: task.id,
                attempt: task.attempt,
                finalization: .init(finalization),
                branch: task.worktree.branch,
                baseHEAD: task.worktree.baseHEAD,
                git: git,
                committedAtMilliseconds: committedAtMilliseconds
            ))
        case .taskHistoryV2, .taskHistoryCompletionV3:
            bytes = try encoder.encode(TaskHistoryTerminalSettlementPayload(
                domain: finalization.evidenceVersion == .taskHistoryV2
                    ? "fusion.local-worker.terminal-settlement.v2"
                    : "fusion.local-worker.terminal-settlement.v3-completion",
                taskID: task.id,
                attempt: task.attempt,
                finalization: finalization,
                branch: task.worktree.branch,
                baseHEAD: task.worktree.baseHEAD,
                git: git,
                committedAtMilliseconds: committedAtMilliseconds
            ))
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func now() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000)
    }

    fileprivate static func validText(_ value: String, maximum: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= maximum && !value.contains("\u{0}")
            && !value.unicodeScalars.contains(where: {
                $0.properties.generalCategory == .control && $0 != "\n" && $0 != "\t"
            })
    }

    fileprivate static func validIdentifier(_ value: String, maximum: Int) -> Bool {
        validText(value, maximum: maximum) && !value.contains("://")
    }

    fileprivate static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    fileprivate static func validGitOID(_ value: String) -> Bool {
        (value.utf8.count == 40 || value.utf8.count == 64)
            && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private enum Files {
        private enum Slot: String, CaseIterable, Codable {
            case a, b
            var other: Slot { self == .a ? .b : .a }
        }

        private struct FileIdentity: Codable, Equatable {
            let device: Int64
            let inode: UInt64
            let owner: UInt32
            let permissions: UInt32

            init(_ info: stat) {
                device = Int64(info.st_dev)
                inode = UInt64(info.st_ino)
                owner = UInt32(info.st_uid)
                permissions = UInt32(info.st_mode & 0o7777)
            }

            func matchesPrivateRegular(_ info: stat) -> Bool {
                device == Int64(info.st_dev) && inode == UInt64(info.st_ino) &&
                    owner == UInt32(info.st_uid) && permissions == UInt32(info.st_mode & 0o7777) &&
                    (info.st_mode & S_IFMT) == S_IFREG && info.st_uid == geteuid() &&
                    info.st_nlink == 1 && info.st_mode & 0o7777 == privateFileMode
            }

            func matchesPrivateRegularExceptDevice(_ info: stat) -> Bool {
                inode == UInt64(info.st_ino) && owner == UInt32(info.st_uid) &&
                    permissions == UInt32(info.st_mode & 0o7777) &&
                    (info.st_mode & S_IFMT) == S_IFREG && info.st_uid == geteuid() &&
                    info.st_nlink == 1 && info.st_mode & 0o7777 == privateFileMode
            }
        }

        private struct DirectoryIdentity: Codable, Equatable {
            let device: Int64
            let inode: UInt64
            let owner: UInt32
            let permissions: UInt32

            init(_ info: stat) {
                device = Int64(info.st_dev)
                inode = UInt64(info.st_ino)
                owner = UInt32(info.st_uid)
                permissions = UInt32(info.st_mode & 0o7777)
            }

            func matchesPrivateDirectory(_ info: stat) -> Bool {
                device == Int64(info.st_dev) && inode == UInt64(info.st_ino) &&
                    owner == UInt32(info.st_uid) && permissions == UInt32(info.st_mode & 0o7777) &&
                    (info.st_mode & S_IFMT) == S_IFDIR && info.st_uid == geteuid() &&
                    info.st_mode & 0o7777 == privateDirectoryMode
            }

            func matchesPrivateDirectoryExceptDevice(_ info: stat) -> Bool {
                inode == UInt64(info.st_ino) && owner == UInt32(info.st_uid) &&
                    permissions == UInt32(info.st_mode & 0o7777) &&
                    (info.st_mode & S_IFMT) == S_IFDIR && info.st_uid == geteuid() &&
                    info.st_mode & 0o7777 == privateDirectoryMode
            }
        }

        /// This member is written only while a brand-new reservation is being
        /// created. It binds every mutable member to this exact directory and
        /// to the binding file's own inode. Decoded bytes are data, not cleanup
        /// authority: a copied/replaced binding fails this identity check.
        private struct Binding: Codable, Equatable {
            let domain: String
            let version: Int
            let storeID: UUID
            let directory: DirectoryIdentity
            let binding: FileIdentity
            let members: [String: FileIdentity]

            func validate() throws {
                guard domain == bindingDomain, version == bindingVersion,
                      Set(members.keys) == Set(reservationNames),
                      members.values.allSatisfy({ $0.permissions == UInt32(privateFileMode) }) else {
                    throw StoreError.corrupt
                }
            }
        }

        /// Stored in the already-reserved lock inode. It is separate from the
        /// task journal and therefore cannot change checkpoint, receipt or
        /// finalization bytes. A copied journal does not authorize itself: the
        /// proof is accepted only on the current user's independently opened
        /// home volume and only for the exact legacy binding bytes/store ID.
        private struct DeviceRebindProof: Codable, Equatable {
            let domain: String
            let version: Int
            let storeID: UUID
            let bindingSHA256: String
            let homeVolumeUUID: String
            let authorizedAtMilliseconds: Int64

            func validate(binding: Binding, bindingBytes: Data, currentVolumeUUID: UUID) throws {
                guard domain == rebindDomain, version == rebindVersion,
                      storeID == binding.storeID,
                      bindingSHA256 == digest(bindingBytes),
                      homeVolumeUUID == currentVolumeUUID.uuidString.lowercased(),
                      authorizedAtMilliseconds > 0 else {
                    throw StoreError.unsafeStorage
                }
            }
        }

        private struct LoadedBinding {
            let stored: Binding
            let recoveryVolumeUUID: UUID?
        }

        /// Alternating frame records make a torn metadata write recover to the
        /// last complete document. A frame cannot be accepted unless the bound
        /// document slot still has its recorded bytes and digest.
        private struct Frame: Codable, Equatable {
            let domain: String
            let version: Int
            let storeID: UUID
            let sequence: Int
            let slot: Slot
            let byteCount: Int
            let sha256: String
            let previousFrameSHA256: String

            func validate(binding: Binding) throws {
                guard domain == frameDomain, version == frameVersion,
                      storeID == binding.storeID, sequence > 0,
                      byteCount >= 0, byteCount <= maximumDocumentBytes,
                      NativeLocalWorkerTaskStore.validDigest(sha256),
                      (sequence == 1 && previousFrameSHA256.isEmpty) ||
                        (sequence > 1 && NativeLocalWorkerTaskStore.validDigest(previousFrameSHA256)) else {
                    throw StoreError.corrupt
                }
            }
        }

        private struct FrameCandidate {
            let frameSlot: Slot
            let frame: Frame
            let frameDigest: String
            let document: Document
        }

        private struct ParsedFrame {
            let frameSlot: Slot
            let frame: Frame
            let frameDigest: String
        }

        private static let bindingName = ".tasks-v1.binding"
        private static let lockName = ".tasks-v1.lock"
        private static let privateFileMode = mode_t(0o600)
        private static let privateDirectoryMode = mode_t(0o700)
        private static let bindingDomain = "fusion.local-worker.reservation"
        private static let bindingVersion = 1
        private static let frameDomain = "fusion.local-worker.frame"
        private static let frameVersion = 1
        private static let rebindDomain = "fusion.local-worker.device-rebind"
        private static let rebindVersion = 1
        private static let maximumBindingBytes = 32 * 1_024
        private static let maximumFrameBytes = 32 * 1_024
        private static let maximumRebindBytes = 4 * 1_024

        private static func payloadName(_ slot: Slot) -> String { ".tasks-v1.payload-\(slot.rawValue)" }
        private static func frameName(_ slot: Slot) -> String { ".tasks-v1.frame-\(slot.rawValue)" }
        private static var reservationNames: [String] {
            [bindingName, lockName] + Slot.allCases.flatMap { [payloadName($0), frameName($0)] }
        }

        static func transaction<T>(rootURL: URL, _ body: (Int32) throws -> T) throws -> T {
            let directory = try openPrivateRoot(rootURL)
            defer { Darwin.close(directory) }
            let binding = try openOrCreateBinding(directory: directory)
            let lock = try openVerified(directory: directory, name: lockName,
                                        expected: try member(lockName, in: binding.stored), writable: true,
                                        recoveryVolumeUUID: binding.recoveryVolumeUUID)
            defer { Darwin.close(lock) }
            guard flock(lock, LOCK_EX) == 0 else { throw StoreError.unavailable }
            defer { _ = flock(lock, LOCK_UN) }
            // Revalidate after acquisition so a name change while waiting for the
            // lock cannot be mistaken for the reserved member.
            _ = try loadBinding(directory: directory)
            return try body(directory)
        }

        static func discardInterruptedWrite(directory: Int32) throws {
            // There are no generated temporary names. Both payload slots and
            // both frame slots are fixed inodes recorded by Binding. A torn
            // inactive slot/frame is retained and the prior complete frame is
            // selected; recovery never unlinks a pathname.
            _ = try loadBinding(directory: directory)
        }

        static func read(directory: Int32) throws -> Document {
            let binding = try loadBinding(directory: directory)
            return try currentCandidate(directory: directory, binding: binding).document
        }

        static func write(_ document: Document, directory: Int32) throws {
            try document.validate()
            let bytes = try encode(document)
            guard bytes.count <= maximumDocumentBytes, try decode(bytes) == document else {
                throw StoreError.corrupt
            }
            let binding = try loadBinding(directory: directory)
            let current = try currentCandidate(directory: directory, binding: binding)
            let nextPayloadSlot = current.frame.slot.other
            let nextFrameSlot = current.frameSlot.other
            let payload = payloadName(nextPayloadSlot)
            let frameMember = frameName(nextFrameSlot)

            // The data inode is rewritten while its name and descriptor still
            // match Binding. If the name is substituted, the retained descriptor
            // may receive bytes but recovery rejects the mismatched namespace;
            // no foreign pathname is ever deleted or adopted.
            try replaceReserved(directory: directory, name: payload,
                                expected: try member(payload, in: binding.stored), bytes: bytes,
                                recoveryVolumeUUID: binding.recoveryVolumeUUID)
            let nextFrame = Frame(
                domain: frameDomain, version: frameVersion, storeID: binding.stored.storeID,
                sequence: current.frame.sequence + 1, slot: nextPayloadSlot,
                byteCount: bytes.count, sha256: digest(bytes), previousFrameSHA256: current.frameDigest
            )
            try nextFrame.validate(binding: binding.stored)
            try replaceReserved(directory: directory, name: frameMember,
                                expected: try member(frameMember, in: binding.stored),
                                bytes: try encodeMetadata(nextFrame),
                                recoveryVolumeUUID: binding.recoveryVolumeUUID)
            guard fsync(directory) == 0,
                  try currentCandidate(directory: directory, binding: binding).document == document else {
                throw StoreError.unavailable
            }
        }

        private static func openPrivateRoot(_ rootURL: URL) throws -> Int32 {
            let manager = FileManager.default
            var isDirectory: ObjCBool = false
            let existed = manager.fileExists(atPath: rootURL.path, isDirectory: &isDirectory)
            if existed {
                guard isDirectory.boolValue else { throw StoreError.unsafeStorage }
            } else {
                try manager.createDirectory(at: rootURL, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: NSNumber(value: 0o700)])
            }
            let directory = open(rootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { throw StoreError.unavailable }
            var root = stat()
            guard fstat(directory, &root) == 0, (root.st_mode & S_IFMT) == S_IFDIR,
                  root.st_uid == geteuid() else {
                Darwin.close(directory)
                throw StoreError.unsafeStorage
            }
            if !existed && fchmod(directory, privateDirectoryMode) != 0 {
                Darwin.close(directory)
                throw StoreError.unavailable
            }
            guard (root.st_mode & 0o7777) == privateDirectoryMode ||
                    (fstat(directory, &root) == 0 && root.st_mode & 0o7777 == privateDirectoryMode) else {
                Darwin.close(directory)
                throw StoreError.unsafeStorage
            }
            return directory
        }

        private static func openOrCreateBinding(directory: Int32) throws -> LoadedBinding {
            var named = stat()
            if fstatat(directory, bindingName, &named, AT_SYMLINK_NOFOLLOW) == 0 {
                return try inspectBinding(directory: directory)
            }
            guard errno == ENOENT else { throw StoreError.unavailable }
            // A partial bootstrap has no self-bound journal and must remain
            // inert. Do not repair, rename, or delete its names on restart.
            for name in reservationNames {
                var existing = stat()
                if fstatat(directory, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
                    throw StoreError.unsafeStorage
                }
                guard errno == ENOENT else { throw StoreError.unavailable }
            }

            var descriptors: [String: Int32] = [:]
            defer { descriptors.values.forEach { Darwin.close($0) } }
            for name in reservationNames {
                let descriptor = openat(directory, name,
                                        O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC,
                                        privateFileMode)
                guard descriptor >= 0 else { throw StoreError.unavailable }
                guard fchmod(descriptor, privateFileMode) == 0 else { throw StoreError.unavailable }
                descriptors[name] = descriptor
            }
            var identities: [String: FileIdentity] = [:]
            for name in reservationNames {
                guard let descriptor = descriptors[name] else { throw StoreError.corrupt }
                identities[name] = try captureReserved(directory: directory, name: name, descriptor: descriptor)
            }
            var root = stat()
            guard fstat(directory, &root) == 0 else { throw StoreError.unavailable }
            guard let bindingIdentity = identities[bindingName] else { throw StoreError.corrupt }
            let binding = Binding(domain: bindingDomain, version: bindingVersion, storeID: UUID(),
                                  directory: DirectoryIdentity(root),
                                  binding: bindingIdentity, members: identities)
            try binding.validate()
            let empty = try encode(Document())
            for slot in Slot.allCases {
                let name = payloadName(slot)
                try replaceReserved(directory: directory, name: name,
                                    expected: try member(name, in: binding), bytes: empty,
                                    recoveryVolumeUUID: nil)
            }
            try replaceReserved(directory: directory, name: bindingName,
                                expected: binding.binding, bytes: try encodeMetadata(binding),
                                recoveryVolumeUUID: nil)
            let initial = Frame(domain: frameDomain, version: frameVersion, storeID: binding.storeID,
                                sequence: 1, slot: .a, byteCount: empty.count, sha256: digest(empty),
                                previousFrameSHA256: "")
            try replaceReserved(directory: directory, name: frameName(.a),
                                expected: try member(frameName(.a), in: binding),
                                bytes: try encodeMetadata(initial), recoveryVolumeUUID: nil)
            guard fsync(directory) == 0 else { throw StoreError.unavailable }
            return LoadedBinding(stored: binding, recoveryVolumeUUID: nil)
        }

        /// Reads only immutable reservation metadata needed to locate the
        /// already-bound lock. Mutable recovery proof/frame/payload bytes are
        /// deliberately left for `loadBinding` after `transaction` holds it.
        private static func inspectBinding(directory: Int32) throws -> LoadedBinding {
            let (bytes, info) = try readUnboundPrivate(directory: directory, name: bindingName,
                                                       maximum: maximumBindingBytes)
            let binding: Binding = try decodeMetadata(bytes, as: Binding.self, maximum: maximumBindingBytes)
            try binding.validate()
            var root = stat()
            guard fstat(directory, &root) == 0 else { throw StoreError.unavailable }
            let recoveryVolumeUUID: UUID?
            if binding.binding.matchesPrivateRegular(info), binding.directory.matchesPrivateDirectory(root) {
                recoveryVolumeUUID = nil
            } else {
                let currentVolumeUUID = try currentHomeVolumeUUID(for: directory)
                guard binding.binding.matchesPrivateRegularExceptDevice(info),
                      binding.directory.matchesPrivateDirectoryExceptDevice(root) else {
                    throw StoreError.unsafeStorage
                }
                recoveryVolumeUUID = currentVolumeUUID
            }
            return LoadedBinding(stored: binding, recoveryVolumeUUID: recoveryVolumeUUID)
        }

        private static func loadBinding(directory: Int32) throws -> LoadedBinding {
            let loaded = try inspectBinding(directory: directory)
            let binding = loaded.stored
            if let currentVolumeUUID = loaded.recoveryVolumeUUID {
                let (bindingBytes, _) = try readUnboundPrivate(
                    directory: directory, name: bindingName, maximum: maximumBindingBytes
                )
                let proof = try readRebindProof(
                    directory: directory,
                    expected: try member(lockName, in: binding),
                    currentVolumeUUID: currentVolumeUUID
                )
                try proof.validate(binding: binding, bindingBytes: bindingBytes,
                                   currentVolumeUUID: currentVolumeUUID)
            }
            for name in reservationNames {
                let expected = try member(name, in: binding)
                let descriptor = try openVerified(
                    directory: directory,
                    name: name,
                    expected: expected,
                    writable: false,
                    recoveryVolumeUUID: loaded.recoveryVolumeUUID
                )
                Darwin.close(descriptor)
            }
            return loaded
        }

        private static func currentHomeVolumeUUID(for descriptor: Int32) throws -> UUID {
            let current = try NativeLocalWorkerVolumeIdentity.read(from: descriptor)
            let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
            let homeDescriptor = open(home.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard homeDescriptor >= 0 else { throw StoreError.unavailable }
            defer { Darwin.close(homeDescriptor) }
            guard try NativeLocalWorkerVolumeIdentity.read(from: homeDescriptor) == current else {
                throw StoreError.unsafeStorage
            }
            return current
        }

        static func authorizedDeviceRebind(rootURL: URL) throws -> DeviceRebindAuthorization? {
            try transaction(rootURL: rootURL) { directory in
                let loaded = try loadBinding(directory: directory)
                guard let volume = loaded.recoveryVolumeUUID else { return nil }
                guard let priorDevice = dev_t(exactly: loaded.stored.directory.device) else {
                    throw StoreError.unsafeStorage
                }
                return DeviceRebindAuthorization(
                    priorDevice: priorDevice,
                    currentHomeVolumeUUID: volume
                )
            }
        }

        static func authorizeLegacyDeviceRebind(rootURL: URL) throws {
            let directory = try openPrivateRoot(rootURL)
            defer { Darwin.close(directory) }
            let rebindCandidate = try legacyDeviceRebindCandidate(directory: directory)
            let currentVolumeUUID = rebindCandidate.volumeUUID
            let bindingBytes = rebindCandidate.bindingBytes
            let binding = rebindCandidate.binding

            let lock = try openVerified(
                directory: directory,
                name: lockName,
                expected: try member(lockName, in: binding),
                writable: true,
                recoveryVolumeUUID: currentVolumeUUID
            )
            defer { Darwin.close(lock) }
            guard flock(lock, LOCK_EX) == 0 else { throw StoreError.unavailable }
            defer { _ = flock(lock, LOCK_UN) }

            let (confirmedBytes, confirmedInfo) = try readUnboundPrivate(
                directory: directory,
                name: bindingName,
                maximum: maximumBindingBytes
            )
            var confirmedRoot = stat()
            guard confirmedBytes == bindingBytes,
                  fstat(directory, &confirmedRoot) == 0,
                  binding.binding.matchesPrivateRegularExceptDevice(confirmedInfo),
                  binding.directory.matchesPrivateDirectoryExceptDevice(confirmedRoot) else {
                throw StoreError.unsafeStorage
            }
            for name in reservationNames {
                let descriptor = try openVerified(
                    directory: directory,
                    name: name,
                    expected: try member(name, in: binding),
                    writable: false,
                    recoveryVolumeUUID: currentVolumeUUID
                )
                Darwin.close(descriptor)
            }
            let current = try currentCandidate(
                directory: directory,
                binding: LoadedBinding(stored: binding, recoveryVolumeUUID: currentVolumeUUID)
            )
            try current.document.validate()

            let proof = DeviceRebindProof(
                domain: rebindDomain,
                version: rebindVersion,
                storeID: binding.storeID,
                bindingSHA256: digest(bindingBytes),
                homeVolumeUUID: currentVolumeUUID.uuidString.lowercased(),
                authorizedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            let proofBytes = try encodeMetadata(proof)
            try proof.validate(binding: binding, bindingBytes: bindingBytes,
                               currentVolumeUUID: currentVolumeUUID)
            guard proofBytes.count <= maximumRebindBytes,
                  ftruncate(lock, 0) == 0,
                  lseek(lock, 0, SEEK_SET) == 0 else {
                throw StoreError.unavailable
            }
            try writeAll(proofBytes, fd: lock)
            guard fsync(lock) == 0, fsync(directory) == 0 else { throw StoreError.unavailable }
            _ = try loadBinding(directory: directory)
        }

        static func canAuthorizeLegacyDeviceRebind(rootURL: URL) -> Bool {
            do {
                let directory = try openPrivateRoot(rootURL)
                defer { Darwin.close(directory) }
                let candidate = try legacyDeviceRebindCandidate(directory: directory)
                let lock = try openVerified(
                    directory: directory,
                    name: lockName,
                    expected: try member(lockName, in: candidate.binding),
                    writable: true,
                    recoveryVolumeUUID: candidate.volumeUUID
                )
                defer { Darwin.close(lock) }
                guard flock(lock, LOCK_EX) == 0 else { throw StoreError.unavailable }
                defer { _ = flock(lock, LOCK_UN) }
                let confirmed = try legacyDeviceRebindCandidate(directory: directory)
                guard confirmed.bindingBytes == candidate.bindingBytes,
                      confirmed.binding == candidate.binding,
                      confirmed.volumeUUID == candidate.volumeUUID else {
                    throw StoreError.unsafeStorage
                }
                let current = try currentCandidate(
                    directory: directory,
                    binding: LoadedBinding(
                        stored: confirmed.binding,
                        recoveryVolumeUUID: confirmed.volumeUUID
                    )
                )
                try current.document.validate()
                return true
            } catch {
                return false
            }
        }

        private static func legacyDeviceRebindCandidate(
            directory: Int32
        ) throws -> (bindingBytes: Data, binding: Binding, volumeUUID: UUID) {
            let currentVolumeUUID = try currentHomeVolumeUUID(for: directory)
            let (bindingBytes, bindingInfo) = try readUnboundPrivate(
                directory: directory,
                name: bindingName,
                maximum: maximumBindingBytes
            )
            let binding: Binding = try decodeMetadata(
                bindingBytes,
                as: Binding.self,
                maximum: maximumBindingBytes
            )
            try binding.validate()
            var root = stat()
            guard fstat(directory, &root) == 0,
                  binding.binding.matchesPrivateRegularExceptDevice(bindingInfo),
                  binding.directory.matchesPrivateDirectoryExceptDevice(root) else {
                throw StoreError.unsafeStorage
            }
            for name in reservationNames {
                let descriptor = try openVerified(
                    directory: directory,
                    name: name,
                    expected: try member(name, in: binding),
                    writable: false,
                    recoveryVolumeUUID: currentVolumeUUID
                )
                Darwin.close(descriptor)
            }
            return (bindingBytes, binding, currentVolumeUUID)
        }

        private static func readRebindProof(directory: Int32, expected: FileIdentity,
                                            currentVolumeUUID: UUID) throws -> DeviceRebindProof {
            let bytes = try readVerified(
                directory: directory,
                name: lockName,
                expected: expected,
                maximum: maximumRebindBytes,
                recoveryVolumeUUID: currentVolumeUUID
            )
            guard !bytes.isEmpty else { throw StoreError.unsafeStorage }
            return try decodeMetadata(bytes, as: DeviceRebindProof.self, maximum: maximumRebindBytes)
        }

        private static func currentCandidate(directory: Int32, binding: LoadedBinding) throws -> FrameCandidate {
            // A frame is published only after its payload has been synchronised.
            // The inactive slot may therefore contain a valid *old* frame whose
            // payload was overwritten by an interrupted next write. Parse frames
            // before judging payloads so that state remains recoverable, but
            // never fall back from a newest published frame with invalid bytes.
            let frames = try Slot.allCases.compactMap {
                try parsedFrame(directory: directory, frameSlot: $0, binding: binding)
            }
            guard let selected = frames.max(by: { $0.frame.sequence < $1.frame.sequence }),
                  frames.filter({ $0.frame.sequence == selected.frame.sequence }).count == 1 else {
                throw StoreError.unsafeStorage
            }
            guard let document = try validatedDocument(for: selected.frame, directory: directory, binding: binding) else {
                // A newer complete frame with a missing/mismatched payload is
                // not a torn metadata write: it would otherwise erase durable
                // task evidence by selecting an older receipt journal.
                throw StoreError.corrupt
            }

            if frames.count == 2,
               let predecessor = frames.first(where: { $0.frameSlot != selected.frameSlot }) {
                guard selected.frame.sequence == predecessor.frame.sequence + 1,
                      selected.frame.previousFrameSHA256 == predecessor.frameDigest,
                      selected.frameSlot == predecessor.frameSlot.other,
                      selected.frame.slot == predecessor.frame.slot.other else {
                    throw StoreError.corrupt
                }
            }
            return .init(frameSlot: selected.frameSlot, frame: selected.frame,
                         frameDigest: selected.frameDigest, document: document)
        }

        /// Returns `nil` only for an incomplete metadata slot. Storage identity
        /// failures are never downgraded to a torn write.
        private static func parsedFrame(directory: Int32, frameSlot: Slot,
                                        binding: LoadedBinding) throws -> ParsedFrame? {
            let frameMember = frameName(frameSlot)
            let frameBytes = try readVerified(directory: directory, name: frameMember,
                                              expected: try member(frameMember, in: binding.stored),
                                              maximum: maximumFrameBytes,
                                              recoveryVolumeUUID: binding.recoveryVolumeUUID)
            guard !frameBytes.isEmpty else { return nil }
            // A malformed prefix can be an interrupted metadata write. Once
            // bytes decode canonically, however, a semantic mismatch is a
            // complete incompatible frame and must not permit a rollback.
            guard let frame = try? decodeMetadata(frameBytes, as: Frame.self,
                                                  maximum: maximumFrameBytes) else { return nil }
            try frame.validate(binding: binding.stored)
            return .init(frameSlot: frameSlot, frame: frame, frameDigest: digest(frameBytes))
        }

        /// `nil` denotes an incomplete or overwritten inactive slot. Callers
        /// decide whether that is acceptable from the frame ordering; failures
        /// that could change namespace identity still propagate.
        private static func validatedDocument(for frame: Frame, directory: Int32,
                                              binding: LoadedBinding) throws -> Document? {
            let payloadBytes = try readVerified(directory: directory, name: payloadName(frame.slot),
                                                expected: try member(payloadName(frame.slot), in: binding.stored),
                                                maximum: maximumDocumentBytes,
                                                recoveryVolumeUUID: binding.recoveryVolumeUUID)
            guard payloadBytes.count == frame.byteCount,
                  digest(payloadBytes) == frame.sha256,
                  let document = try? decode(payloadBytes) else { return nil }
            return document
        }

        private static func member(_ name: String, in binding: Binding) throws -> FileIdentity {
            guard let result = binding.members[name] else { throw StoreError.corrupt }
            return result
        }

        private static func captureReserved(directory: Int32, name: String, descriptor: Int32) throws -> FileIdentity {
            var opened = stat(), named = stat()
            guard fstat(descriptor, &opened) == 0,
                  FileIdentity(opened).matchesPrivateRegular(opened),
                  fstatat(directory, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  FileIdentity(opened).matchesPrivateRegular(named),
                  sameIdentity(opened, named) else {
                throw StoreError.unsafeStorage
            }
            return FileIdentity(opened)
        }

        private static func openVerified(directory: Int32, name: String, expected: FileIdentity,
                                         writable: Bool, recoveryVolumeUUID: UUID? = nil) throws -> Int32 {
            let descriptor = openat(directory, name,
                                    (writable ? O_RDWR : O_RDONLY) | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { throw StoreError.unavailable }
            do {
                var opened = stat(), named = stat()
                guard fstat(descriptor, &opened) == 0,
                      fstatat(directory, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                      sameIdentity(opened, named),
                      try matches(expected: expected, current: opened,
                                  descriptor: descriptor, recoveryVolumeUUID: recoveryVolumeUUID),
                      try matches(expected: expected, current: named,
                                  descriptor: descriptor, recoveryVolumeUUID: recoveryVolumeUUID) else {
                    throw StoreError.unsafeStorage
                }
                return descriptor
            } catch {
                Darwin.close(descriptor)
                throw error
            }
        }

        private static func readUnboundPrivate(directory: Int32, name: String, maximum: Int) throws -> (Data, stat) {
            let descriptor = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { throw StoreError.unavailable }
            defer { Darwin.close(descriptor) }
            var opened = stat(), named = stat()
            guard fstat(descriptor, &opened) == 0,
                  FileIdentity(opened).matchesPrivateRegular(opened),
                  fstatat(directory, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  FileIdentity(opened).matchesPrivateRegular(named), sameIdentity(opened, named) else {
                throw StoreError.unsafeStorage
            }
            let bytes = try readAll(fd: descriptor, maximum: maximum)
            var after = stat(), namedAfter = stat()
            guard fstat(descriptor, &after) == 0, sameIdentity(after, opened),
                  fstatat(directory, name, &namedAfter, AT_SYMLINK_NOFOLLOW) == 0,
                  sameIdentity(namedAfter, opened) else { throw StoreError.unsafeStorage }
            return (bytes, opened)
        }

        private static func readVerified(directory: Int32, name: String, expected: FileIdentity,
                                         maximum: Int, recoveryVolumeUUID: UUID? = nil) throws -> Data {
            let descriptor = try openVerified(directory: directory, name: name, expected: expected,
                                              writable: false, recoveryVolumeUUID: recoveryVolumeUUID)
            defer { Darwin.close(descriptor) }
            let bytes = try readAll(fd: descriptor, maximum: maximum)
            var after = stat(), named = stat()
            guard fstat(descriptor, &after) == 0,
                  fstatat(directory, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  sameIdentity(after, named),
                  try matches(expected: expected, current: after,
                              descriptor: descriptor, recoveryVolumeUUID: recoveryVolumeUUID),
                  try matches(expected: expected, current: named,
                              descriptor: descriptor, recoveryVolumeUUID: recoveryVolumeUUID) else {
                throw StoreError.unsafeStorage
            }
            return bytes
        }

        private static func replaceReserved(directory: Int32, name: String, expected: FileIdentity,
                                            bytes: Data, recoveryVolumeUUID: UUID? = nil) throws {
            let descriptor = try openVerified(directory: directory, name: name, expected: expected,
                                              writable: true, recoveryVolumeUUID: recoveryVolumeUUID)
            defer { Darwin.close(descriptor) }
            guard ftruncate(descriptor, 0) == 0, lseek(descriptor, 0, SEEK_SET) == 0 else {
                throw StoreError.unavailable
            }
            try writeAll(bytes, fd: descriptor)
            guard fsync(descriptor) == 0 else { throw StoreError.unavailable }
            var after = stat(), named = stat()
            guard fstat(descriptor, &after) == 0,
                  fstatat(directory, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  sameIdentity(after, named),
                  try matches(expected: expected, current: after,
                              descriptor: descriptor, recoveryVolumeUUID: recoveryVolumeUUID),
                  try matches(expected: expected, current: named,
                              descriptor: descriptor, recoveryVolumeUUID: recoveryVolumeUUID) else {
                throw StoreError.unsafeStorage
            }
        }

        private static func matches(expected: FileIdentity, current: stat, descriptor: Int32,
                                    recoveryVolumeUUID: UUID?) throws -> Bool {
            if expected.matchesPrivateRegular(current) { return true }
            guard let recoveryVolumeUUID,
                  expected.matchesPrivateRegularExceptDevice(current) else { return false }
            return try NativeLocalWorkerVolumeIdentity.read(from: descriptor) == recoveryVolumeUUID
        }

        private static func readAll(fd: Int32, maximum: Int) throws -> Data {
            var bytes = Data()
            var buffer = [UInt8](repeating: 0, count: 8_192)
            while true {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                guard count >= 0 else { throw StoreError.unavailable }
                if count == 0 { break }
                guard count <= maximum - bytes.count else { throw StoreError.documentTooLarge }
                bytes.append(contentsOf: buffer.prefix(count))
            }
            return bytes
        }

        private static func writeAll(_ bytes: Data, fd: Int32) throws {
            try bytes.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    guard let base = raw.baseAddress else { throw StoreError.unavailable }
                    let count = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw StoreError.unavailable }
                    offset += count
                }
            }
        }

        private static func sameIdentity(_ lhs: stat, _ rhs: stat) -> Bool {
            lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
        }

        private static func digest(_ bytes: Data) -> String {
            SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }

        private static func encode(_ document: Document) throws -> Data {
            var bytes = try canonicalJSON(document)
            bytes.append(10)
            return bytes
        }

        private static func decode(_ bytes: Data) throws -> Document {
            do {
                try StrictLocalJSONDocument.validate(bytes)
                let document = try JSONDecoder().decode(Document.self, from: bytes)
                try document.validate()
                guard try encode(document) == bytes else { throw StoreError.corrupt }
                return document
            } catch let error as StoreError {
                throw error
            } catch {
                throw StoreError.corrupt
            }
        }

        private static func encodeMetadata<T: Encodable>(_ value: T) throws -> Data {
            var bytes = try canonicalJSON(value)
            bytes.append(10)
            return bytes
        }

        private static func decodeMetadata<T: Decodable & Encodable>(_ bytes: Data, as type: T.Type,
                                                                      maximum: Int) throws -> T {
            guard bytes.count <= maximum else { throw StoreError.documentTooLarge }
            do {
                try StrictLocalJSONDocument.validate(bytes)
                let value = try JSONDecoder().decode(T.self, from: bytes)
                guard try encodeMetadata(value) == bytes else { throw StoreError.corrupt }
                return value
            } catch let error as StoreError {
                throw error
            } catch {
                throw StoreError.corrupt
            }
        }

        private static func canonicalJSON<T: Encodable>(_ value: T) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(value)
        }
    }
}

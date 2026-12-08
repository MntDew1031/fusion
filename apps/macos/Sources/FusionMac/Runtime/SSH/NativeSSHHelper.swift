import CryptoKit
import Foundation
import FusionCore

struct NativeSSHHelperRelease {
    private struct Manifest: Decodable {
        let version: String
        let artifacts: [String: Artifact]
    }
    private struct Artifact: Decodable {
        let bytes: Int
        let sha256: String
    }

    let directory: URL

    init(directory: URL? = Bundle.main.resourceURL?.appendingPathComponent("RemoteHelper")) throws {
        guard let directory else { throw NativeSSHHelperError.releaseUnavailable }
        self.directory = directory
    }

    func pin(for architecture: NativeSSHHelperArchitecture) throws -> NativeSSHHelperPin {
        do {
            let data = try Self.read(directory.appendingPathComponent("pins.json"), limit: 4096)
            let manifest = try JSONDecoder().decode(Manifest.self, from: data)
            guard manifest.version == NativeSSHHelperPin.version,
                  Set(manifest.artifacts.keys) == Set(NativeSSHHelperArchitecture.allCases.map(\.rawValue)),
                  let record = manifest.artifacts[architecture.rawValue] else {
                throw NativeSSHHelperError.releaseUnavailable
            }
            return try NativeSSHHelperPin(architecture: architecture, bytes: record.bytes, digest: record.sha256)
        } catch { throw NativeSSHHelperError.releaseUnavailable }
    }

    func bytes(for pin: NativeSSHHelperPin) throws -> Data {
        do {
            guard pin == (try self.pin(for: pin.architecture)) else { throw NativeSSHHelperError.releaseUnavailable }
            let data = try Self.read(directory.appendingPathComponent("fusion-remote-helper-\(pin.architecture.rawValue)"),
                                     limit: pin.bytes)
            guard data.count == pin.bytes, Self.digest(data) == pin.digest else { throw NativeSSHHelperError.releaseUnavailable }
            return data
        } catch { throw NativeSSHHelperError.releaseUnavailable }
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func read(_ url: URL, limit: Int) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, (1...limit).contains(size) else { throw NativeSSHHelperError.releaseUnavailable }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else {
            throw NativeSSHHelperError.releaseUnavailable
        }
        return data
    }
}

struct NativeSSHHelper: Sendable {
    enum Status: Equatable, Sendable {
        case missing, mismatch, updateRequired, installed

        var label: String {
            switch self {
            case .missing: "Fusion helper: not installed"
            case .mismatch: "Fusion helper: mismatch"
            case .updateRequired: "Fusion helper: update required"
            case .installed: "Fusion helper: installed v\(NativeSSHHelperPin.version)"
            }
        }
    }

    private let host: NativeSSHHost?
    private let container: (workspace: NativeContainerWorkspace, transport: NativeContainerTransport)?
    let agentSocket: String?
    let sessionsDirectory: URL?
    let releaseDirectory: URL?

    init(host: NativeSSHHost, agentSocket: String?, sessionsDirectory: URL? = nil,
         releaseDirectory: URL? = Bundle.main.resourceURL?.appendingPathComponent("RemoteHelper")) {
        self.host = host
        self.agentSocket = agentSocket
        self.sessionsDirectory = sessionsDirectory
        self.releaseDirectory = releaseDirectory
        container = nil
    }

    init(container workspace: NativeContainerWorkspace, transport: NativeContainerTransport,
         releaseDirectory: URL? = Bundle.main.resourceURL?.appendingPathComponent("RemoteHelper")) {
        host = nil
        agentSocket = nil
        sessionsDirectory = nil
        self.releaseDirectory = releaseDirectory
        container = (workspace, transport)
    }

    func pin() async throws -> NativeSSHHelperPin {
        if let container {
            let launch = try await container.transport.prepareVerifiedLaunch(container.workspace)
            let architecture: NativeSSHHelperArchitecture
            if let known = launch.architecture {
                architecture = known
            } else {
                architecture = try await Self.withVerifiedContainer(launch, root: container.workspace.root) { _, _, observed in observed }
            }
            return try NativeSSHHelperRelease(directory: releaseDirectory).pin(for: architecture)
        }
        let capture = try await control(.probe)
        try requireSuccess(capture, otherwise: .unsupportedArchitecture)
        return try NativeSSHHelperRelease(directory: releaseDirectory).pin(for: NativeSSHHelperArchitecture.detected(in: capture.stdout))
    }

    func status(pin: NativeSSHHelperPin) async throws -> Status {
        let capture = try await control(.status(pin))
        switch capture.exitCode {
        case 40, 41, 48:
            guard capture.stdout.isEmpty, Self.didBootstrap(capture.stderr) else {
                throw NativeSSHHelperError.invalidResponse
            }
            if capture.exitCode == 40 { return .missing }
            return capture.exitCode == 41 ? .mismatch : .updateRequired
        default:
            try requireSuccess(capture, otherwise: .unsafeInstall)
            guard capture.stdout.isEmpty else { throw NativeSSHHelperError.invalidResponse }
            return .installed
        }
    }

    func install(pin: NativeSSHHelperPin, replacing: Bool) async throws {
        let bytes = try NativeSSHHelperRelease(directory: releaseDirectory).bytes(for: pin)
        try await withDuplex(.install(pin, replacing: replacing), sendLimit: pin.bytes, seconds: 120) { process, deadline in
            try process.send(bytes)
            while process.snapshot.cleanup != .settled {
                try await Self.poll(until: deadline)
            }
            let result = process.snapshot
            guard result.termination == .exited, result.stdoutEOF, result.stderrEOF,
                  result.readersClosed, result.queuedOutputFrames == 0 else {
                throw NativeSSHHelperError.installFailed
            }
            try Self.requireSuccess(exit: result.exitCode, stderr: result.stderr, otherwise: .installFailed, bootstrap: true)
        }
        guard try await status(pin: pin) == .installed else { throw NativeSSHHelperError.installFailed }
    }

    @discardableResult
    func uninstall(pin: NativeSSHHelperPin) async throws -> Status {
        let capture = try await control(.uninstall(pin))
        try requireSuccess(capture, otherwise: .installFailed)
        guard capture.stdout.isEmpty else { throw NativeSSHHelperError.invalidResponse }
        let status = try await status(pin: pin)
        guard status == .missing || status == .updateRequired else { throw NativeSSHHelperError.installFailed }
        return status
    }

    func list(pin: NativeSSHHelperPin, root: String, path: String) async throws -> NativeSSHHelperWire.List {
        guard NativeSSHHelperWire.validRelative(path, allowEmpty: true) else { throw NativeSSHHelperError.pathRefused }
        return try await withVerifiedHelper(pin, root: root) { session in
            var entries: [NativeSSHHelperWire.Entry] = []
            var seenNames = Set<Data>()
            var cursor: String?
            for _ in 0..<32 {
                let response: NativeSSHHelperWire.List = try await session.exchange(.list,
                    NativeSSHHelperWire.Path(path: path, cursor: cursor))
                guard response.entries.count <= 32, response.entries.allSatisfy({ $0.valid && seenNames.insert($0.id).inserted }),
                      response.nextCursor.map({ NativeSSHHelperWire.validCursor($0) && $0 != cursor }) ?? true else {
                    throw NativeSSHHelperError.invalidResponse
                }
                entries.append(contentsOf: response.entries)
                guard let next = response.nextCursor else { return .init(entries: entries, nextCursor: nil) }
                cursor = next
            }
            throw NativeSSHHelperError.limit
        }
    }

    func read(pin: NativeSSHHelperPin, root: String, path: String) async throws -> NativeSSHHelperWire.Read {
        guard NativeSSHHelperWire.validRelative(path, allowEmpty: false), let filename = path.split(separator: "/").last else {
            throw NativeSSHHelperError.pathRefused
        }
        return try await withVerifiedHelper(pin, root: root, seconds: 120) { session in
            try await NativeSSHHelperWire.collectRead(filename: filename) { offset in
                try await session.exchange(.read, ReadRequest(path: path, id: nil, offset: offset))
            }
        }
    }

    func readRecovery(pin: NativeSSHHelperPin, root: String, id: String) async throws -> NativeSSHHelperWire.Read {
        guard NativeSSHHelperWire.validCursor(id) else { throw NativeSSHHelperError.pathRefused }
        return try await withVerifiedHelper(pin, root: root, seconds: 120) { session in
            try await NativeSSHHelperWire.collectRead { offset in
                try await session.exchange(.readRecovery, ReadRequest(path: nil, id: id, offset: offset))
            }
        }
    }

    func write(pin: NativeSSHHelperPin, root: String, path: String, expected: String,
               data: Data) async throws -> NativeSSHHelperWire.WriteReceipt {
        try Self.requirePath(path)
        guard NativeSSHHelperWire.validDigest(expected) else { throw NativeSSHHelperError.invalidResponse }
        guard data.count <= NativeSSHHelperWire.maxFile else { throw NativeSSHHelperError.limit }
        let operationID = Self.operationID()
        let begin = BeginWrite(path: path, size: data.count, sha256: NativeSSHHelperRelease.digest(data),
                               expected: expected, operationId: operationID)
        return try await withVerifiedHelper(pin, root: root, seconds: 120) { session in
            let _: NativeSSHHelperWire.Empty = try await session.exchange(.beginWrite, begin)
            for offset in stride(from: 0, to: data.count, by: NativeSSHHelperWire.maxRead) {
                let end = min(offset + NativeSSHHelperWire.maxRead, data.count)
                let startIndex = data.index(data.startIndex, offsetBy: offset)
                let endIndex = data.index(data.startIndex, offsetBy: end)
                let chunk = WriteChunk(offset: offset, data: data.subdata(in: startIndex..<endIndex))
                let _: NativeSSHHelperWire.Empty = try await session.exchange(.writeChunk, chunk)
            }
            let receipt: NativeSSHHelperWire.WriteReceipt = try await session.exchange(.commit,
                NativeSSHHelperWire.Empty(), operationID: operationID)
            do { try receipt.validate(expected: expected) }
            catch { throw NativeSSHHelperError.checkpointUncertain(operationID: operationID, recoveryId: nil) }
            return receipt
        }
    }

    func create(pin: NativeSSHHelperPin, root: String, path: String, kind: NativeSSHHelperWire.Entry.Kind) async throws {
        try Self.requirePath(path)
        guard kind == .file || kind == .directory else { throw NativeSSHHelperError.pathRefused }
        let operationID = Self.operationID()
        try await mutate(pin, root: root, opcode: .create,
                         payload: ["path": path, "kind": kind.rawValue, "operationId": operationID],
                         operationID: operationID)
    }

    func rename(pin: NativeSSHHelperPin, root: String, path: String, destination: String) async throws {
        try Self.requirePath(path)
        try Self.requirePath(destination)
        let operationID = Self.operationID()
        try await mutate(pin, root: root, opcode: .rename,
                         payload: ["path": path, "destination": destination, "operationId": operationID],
                         operationID: operationID)
    }

    func moveToTrash(pin: NativeSSHHelperPin, root: String, path: String) async throws -> String {
        try Self.requirePath(path)
        let operationID = Self.operationID()
        return try await withVerifiedHelper(pin, root: root) { session in
            let receipt: NativeSSHHelperWire.TrashReceipt = try await session.exchange(.moveToTrash,
                ["path": path, "operationId": operationID], operationID: operationID)
            guard NativeSSHHelperWire.validCursor(receipt.recoveryId) else {
                throw NativeSSHHelperError.checkpointUncertain(operationID: operationID, recoveryId: nil)
            }
            return receipt.recoveryId
        }
    }

    func trash(pin: NativeSSHHelperPin, root: String) async throws -> [NativeSSHHelperWire.TrashEntry] {
        try await withVerifiedHelper(pin, root: root) { session in
            let listing: NativeSSHHelperWire.TrashList = try await session.exchange(.trash, NativeSSHHelperWire.Empty())
            guard listing.entries.count <= NativeSSHHelperWire.maxTrashEntries, listing.entries.allSatisfy(\.valid),
                  Set(listing.entries.map(\.id)).count == listing.entries.count else {
                throw NativeSSHHelperError.invalidResponse
            }
            return listing.entries
        }
    }

    func restore(pin: NativeSSHHelperPin, root: String, id: String) async throws {
        guard NativeSSHHelperWire.validCursor(id) else { throw NativeSSHHelperError.pathRefused }
        let operationID = Self.operationID()
        try await mutate(pin, root: root, opcode: .restore,
                         payload: ["id": id, "operationId": operationID], operationID: operationID)
    }

    func emptyTrash(pin: NativeSSHHelperPin, root: String, ids: [String]) async throws -> Int {
        guard (1...NativeSSHHelperWire.maxTrashEntries).contains(ids.count),
              ids.allSatisfy(NativeSSHHelperWire.validCursor), Set(ids).count == ids.count else {
            throw NativeSSHHelperError.invalidResponse
        }
        return try await withVerifiedHelper(pin, root: root, seconds: 120) { session in
            let receipt: NativeSSHHelperWire.EmptyTrashReceipt = try await session.exchange(.emptyTrash,
                ["ids": ids], publishing: true)
            guard receipt.count == ids.count else { throw NativeSSHHelperError.uncertain(recoveryId: nil) }
            return receipt.count
        }
    }

    func checkpoints(pin: NativeSSHHelperPin, root: String) async throws -> NativeSSHHelperWire.CheckpointList {
        try await withVerifiedHelper(pin, root: root) { session in
            let list: NativeSSHHelperWire.CheckpointList = try await session.exchange(.checkpoints, NativeSSHHelperWire.Empty())
            guard list.valid else { throw NativeSSHHelperError.invalidResponse }
            return list
        }
    }

    func checkpointPreview(pin: NativeSSHHelperPin, root: String, id: String) async throws -> NativeSSHHelperWire.CheckpointPreview {
        try Self.requireCheckpointID(id)
        return try await withVerifiedHelper(pin, root: root, seconds: 120) { session in
            let meta: NativeSSHHelperWire.CheckpointMetadata = try await session.exchange(.checkpointPreview, ["id": id])
            try meta.validate(id: id)
            let contentsAreAvailable = meta.entry.kind == .file
            let before = contentsAreAvailable && meta.beforeExists
                ? try await session.checkpointImage(id: id, image: "before", revision: meta.beforeRevision) : nil
            let current = contentsAreAvailable && meta.currentExists
                ? try await session.checkpointImage(id: id, image: "current", revision: meta.currentRevision) : nil
            return .init(entry: meta.entry, beforeRevision: meta.beforeRevision,
                         postRevision: meta.postRevision, currentRevision: meta.currentRevision,
                         beforeExists: meta.beforeExists, currentExists: meta.currentExists,
                         conflict: meta.conflict, before: before, current: current)
        }
    }

    @discardableResult
    func rollbackCheckpoint(pin: NativeSSHHelperPin, root: String,
                            preview: NativeSSHHelperWire.CheckpointPreview) async throws -> String {
        try Self.requireCheckpointID(preview.entry.id)
        guard preview.entry.valid, preview.entry.canRollback, !preview.conflict,
              NativeSSHHelperWire.validDigest(preview.beforeRevision) else { throw NativeSSHHelperError.conflict }
        let operationID = Self.operationID()
        return try await withVerifiedHelper(pin, root: root, seconds: 120) { session in
            let receipt: NativeSSHHelperWire.RollbackReceipt = try await session.exchange(.rollbackCheckpoint,
                ["id": preview.entry.id, "operationId": operationID, "expectedBefore": preview.beforeRevision],
                operationID: operationID)
            guard receipt.checkpointId == operationID else {
                throw NativeSSHHelperError.checkpointUncertain(operationID: operationID, recoveryId: nil)
            }
            return operationID
        }
    }

    func purgeCheckpoint(pin: NativeSSHHelperPin, root: String, id: String) async throws {
        try Self.requireCheckpointID(id)
        try await mutate(pin, root: root, opcode: .purgeCheckpoint, payload: ["id": id])
    }

    private struct TransactionChange: Encodable {
        let path: String
        let kind: String
        let expectedSHA256: String
        let size: Int
        let sha256: String
    }

    private struct TransactionUpload: Encodable {
        let operationId: String
        let changes: [TransactionChange]
    }

    private struct TransactionChunk: Encodable {
        let index: Int
        let offset: Int
        let data: Data
    }

    struct TransactionReceipt: Decodable, Sendable {
        enum State: String, Decodable, Sendable {
            case committed, undone, uncertain
            case rolledBack = "rolled-back"
        }
        struct File: Decodable, Sendable {
            let path: String
            let kind: String
            let sha256: String
        }
        let id: String
        let state: State
        let undoAvailable: Bool
        let files: [File]?
    }

    func applyTransaction(pin: NativeSSHHelperPin, root: String,
                          changes: [NativeReviewedFileTransactionSession.Change],
                          isCurrent: () -> Bool) async throws -> String {
        guard pin.supportsGroupedEdits else { throw NativeSSHHelperError.groupedUpdateRequired }
        guard (1...32).contains(changes.count), Set(changes.map(\.path)).count == changes.count else {
            throw NativeSSHHelperError.limit
        }
        let upload = try changes.map { change -> TransactionChange in
            let path = change.path.checkpointDisplayPath
            try Self.requirePath(path)
            guard !path.split(separator: "/").contains(where: { $0.lowercased() == ".git" }),
                  (change.expected?.count ?? 0) <= NativeSSHHelperWire.maxFile,
                  (change.replacement?.count ?? 0) <= NativeSSHHelperWire.maxFile else {
                throw NativeSSHHelperError.pathRefused
            }
            let kind: String
            switch (change.operation, change.expected, change.replacement) {
            case (.create, nil, .some): kind = "create"
            case (.modify, .some, .some): kind = "modify"
            case (.delete, .some, nil): kind = "delete"
            default: throw NativeSSHHelperError.invalidResponse
            }
            return TransactionChange(path: path, kind: kind,
                expectedSHA256: change.expected.map(NativeSSHHelperRelease.digest) ?? "",
                size: change.replacement?.count ?? 0, sha256: change.replacement.map(NativeSSHHelperRelease.digest) ?? "")
        }
        guard upload.reduce(0, { $0 + $1.size }) <= 16 * 1024 * 1024,
              upload.reduce(0, { $0 + $1.path.utf8.count }) <= 24 * 1024 else {
            throw NativeSSHHelperError.limit
        }
        let id = Self.operationID()
        return try await withVerifiedHelper(pin, root: root, seconds: 120) { session in
            let _: NativeSSHHelperWire.Empty = try await session.exchange(.beginTransaction,
                TransactionUpload(operationId: id, changes: upload))
            for (index, change) in changes.enumerated() {
                guard let bytes = change.replacement else { continue }
                for offset in stride(from: 0, to: bytes.count, by: NativeSSHHelperWire.maxRead) {
                    let end = min(offset + NativeSSHHelperWire.maxRead, bytes.count)
                    let _: NativeSSHHelperWire.Empty = try await session.exchange(.transactionChunk,
                        TransactionChunk(index: index, offset: offset, data: bytes.subdata(in: offset..<end)))
                }
            }
            guard isCurrent() else { throw ProjectAccessError.staleSelection }
            let reply: TransactionReceipt = try await session.exchange(.commitTransaction,
                [String: String](), publishing: true)
            switch reply.state {
            case .rolledBack: throw NativeSSHHelperError.transactionRolledBack
            case .committed: break
            default: throw NativeSSHHelperError.transactionUncertain
            }
            guard reply.id == id, reply.undoAvailable, let files = reply.files,
                  files.count == upload.count,
                  zip(files, upload).allSatisfy({ $0.path.utf8.elementsEqual($1.path.utf8) &&
                      $0.kind == $1.kind && $0.sha256 == $1.sha256 }) else {
                throw NativeSSHHelperError.transactionUncertain
            }
            return id
        }
    }

    func undoTransaction(pin: NativeSSHHelperPin, root: String, id: String,
                         isCurrent: () -> Bool) async throws {
        guard pin.supportsGroupedEdits else { throw NativeSSHHelperError.groupedUpdateRequired }
        try Self.requireCheckpointID(id)
        try await withVerifiedHelper(pin, root: root, seconds: 120) { session in
            guard isCurrent() else { throw ProjectAccessError.staleSelection }
            let reply: TransactionReceipt = try await session.exchange(.undoTransaction,
                ["id": id, "operationId": Self.operationID()], publishing: true)
            if reply.state == .rolledBack { throw NativeSSHHelperError.transactionRolledBack }
            guard reply.id == id, reply.state == .undone, !reply.undoAvailable else {
                throw NativeSSHHelperError.transactionUncertain
            }
        }
    }

    func recoverTransactions(pin: NativeSSHHelperPin, root: String) async throws -> [TransactionReceipt] {
        struct Recovery: Decodable { let entries: [TransactionReceipt] }
        guard pin.supportsGroupedEdits else { return [] }
        return try await withVerifiedHelper(pin, root: root) { session in
            let reply: Recovery = try await session.exchange(.recoverTransactions, [String: String]())
            guard reply.entries.count <= 256, Set(reply.entries.map(\.id)).count == reply.entries.count,
                  reply.entries.allSatisfy({ NativeSSHHelperWire.validCursor($0.id) && $0.files == nil }) else {
                throw NativeSSHHelperError.invalidResponse
            }
            return reply.entries
        }
    }

    func gitConflict(pin: NativeSSHHelperPin, root: String, path: String) async throws -> Bool {
        struct Observation: Decodable { let conflict: Bool }
        guard host != nil, pin.supportsGroupedEdits else { return false }
        try Self.requirePath(path)
        return try await withVerifiedHelper(pin, root: root) { session in
            let reply: Observation = try await session.exchange(.gitConflict, ["path": path])
            return reply.conflict
        }
    }

    func gitResolve(pin: NativeSSHHelperPin, root: String, path: String, expected: String) async throws {
        guard host != nil, pin.supportsGroupedEdits else { throw NativeSSHHelperError.updateRequired }
        try Self.requirePath(path)
        guard NativeSSHHelperWire.validDigest(expected), expected != NativeSSHHelperWire.missingRevision else {
            throw NativeSSHHelperError.invalidResponse
        }
        try await mutate(pin, root: root, opcode: .gitResolve, payload: ["path": path, "expected": expected])
    }

    private static func operationID() -> String {
        UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }

    private static func requireCheckpointID(_ id: String) throws {
        guard NativeSSHHelperWire.validCursor(id) else { throw NativeSSHHelperError.pathRefused }
    }

    private static func requirePath(_ path: String) throws {
        guard NativeSSHHelperWire.validRelative(path, allowEmpty: false) else { throw NativeSSHHelperError.pathRefused }
    }

    private func mutate(_ pin: NativeSSHHelperPin, root: String, opcode: NativeSSHHelperWire.Opcode,
                        payload: [String: String], operationID: String? = nil, seconds: Int = 15) async throws {
        try await withVerifiedHelper(pin, root: root, seconds: seconds) { session in
            let _: NativeSSHHelperWire.Empty = try await session.exchange(opcode, payload,
                publishing: true, operationID: operationID)
        }
    }

    private struct ReadRequest: Encodable {
        let path: String?
        let id: String?
        let offset: Int
    }

    private struct BeginWrite: Encodable {
        let path: String
        let size: Int
        let sha256: String
        let expected: String
        let operationId: String
    }

    private struct CheckpointReadRequest: Encodable {
        let id: String
        let image: String
        let offset: Int
    }

    private struct WriteChunk: Encodable {
        let offset: Int
        let data: Data
    }

    private func withVerifiedHelper<Value>(_ pin: NativeSSHHelperPin, root: String, seconds: Int = 15,
        operation: (Session) async throws -> Value) async throws -> Value {
        guard NativeSSHHelperWire.validRoot(root) else { throw NativeSSHHelperError.invalidRoot }
        if let container {
            guard root.utf8.elementsEqual(container.workspace.root.utf8) else { throw NativeSSHHelperError.invalidRoot }
            let launch = try await container.transport.prepareVerifiedLaunch(container.workspace)
            return try await Self.withVerifiedContainer(launch, root: root, expected: pin.architecture, seconds: seconds) { process, deadline, _ in
                try await operation(Session(process: process, deadline: deadline, viaSSH: false))
            }
        }
        return try await withDuplex(.launch(pin, root: root), sendLimit: NativeSSHHelperWire.maxFrame,
                                    seconds: seconds) { process, deadline in
            _ = try await Self.hello(process, deadline: deadline, root: root, architecture: pin.architecture, viaSSH: true, build: pin.releaseVersion)
            return try await operation(Session(process: process, deadline: deadline, viaSSH: true))
        }
    }

    private static func withVerifiedContainer<Value>(_ launch: NativeContainerLaunch, root: String,
        expected: NativeSSHHelperArchitecture? = nil, seconds: Int = 15,
        operation: (NativeOwnedDuplexProcess, ContinuousClock.Instant, NativeSSHHelperArchitecture) async throws -> Value) async throws -> Value {
        if let known = launch.architecture, let expected, known != expected { throw NativeSSHHelperError.mismatch }
        return try await withOwnedDuplex(executable: launch.executable, arguments: launch.arguments,
            cwdDescriptor: launch.lifetime.home.descriptor, environment: launch.environment, lifetime: launch.lifetime,
            sendLimit: NativeSSHHelperWire.maxFrame, seconds: seconds) { process, deadline in
                let architecture = try await hello(process, deadline: deadline, root: root,
                                                   architecture: expected ?? launch.architecture, viaSSH: false)
                if let verifyAfterHello = launch.verifyAfterHello {
                    try await verifyAfterHello(deadline)
                    guard ContinuousClock.now < deadline else { throw NativeContainerError.identityRecheckFailed }
                }
                return try await operation(process, deadline, architecture)
            }
    }

    private static func hello(_ process: NativeOwnedDuplexProcess, deadline: ContinuousClock.Instant, root: String,
                              architecture: NativeSSHHelperArchitecture?, viaSSH: Bool,
                              build: String = NativeSSHHelperPin.version) async throws -> NativeSSHHelperArchitecture {
        try process.send(NativeSSHHelperWire.frame(.hello, id: 1, payload: ["version": NativeSSHHelperWire.version]))
        let response = try await receive(process, until: deadline, beforeHandshake: true, viaSSH: viaSSH)
        return try NativeSSHHelperWire.validateHello(response, root: root, architecture: architecture, build: build)
    }

    private final class Session {
        private let process: NativeOwnedDuplexProcess
        private let deadline: ContinuousClock.Instant
        private let viaSSH: Bool
        private var nextID: UInt32 = 2

        init(process: NativeOwnedDuplexProcess, deadline: ContinuousClock.Instant, viaSSH: Bool) {
            self.process = process
            self.deadline = deadline
            self.viaSSH = viaSSH
        }

        func exchange<Payload: Encodable, Response: Decodable>(_ opcode: NativeSSHHelperWire.Opcode, _ payload: Payload,
                                                               publishing: Bool = false,
                                                               operationID: String? = nil) async throws -> Response {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw NativeSSHFailure.timeout }
            let canPublish = publishing || operationID != nil
            let id = nextID
            nextID += 1
            try process.send(NativeSSHHelperWire.frame(opcode, id: id, payload: payload))
            let reply: Data
            do { reply = try await NativeSSHHelper.receive(process, until: deadline, beforeHandshake: false, viaSSH: viaSSH) }
            catch where canPublish { throw Self.uncertain(operationID, recoveryID: nil) }
            do { return try NativeSSHHelperWire.decode(Response.self, frame: reply, id: id) }
            catch NativeSSHHelperError.invalidResponse where canPublish {
                throw Self.uncertain(operationID, recoveryID: nil)
            } catch NativeSSHHelperError.uncertain(let recoveryID) where operationID != nil {
                throw Self.uncertain(operationID, recoveryID: recoveryID)
            }
        }

        func checkpointImage(id: String, image: String, revision: String) async throws -> NativeSSHHelperWire.Read {
            let read = try await NativeSSHHelperWire.collectRead { offset in
                try await exchange(.readCheckpoint, CheckpointReadRequest(id: id, image: image, offset: offset))
            }
            guard read.revision == revision else { throw NativeSSHHelperError.conflict }
            return read
        }

        private static func uncertain(_ operationID: String?, recoveryID: String?) -> NativeSSHHelperError {
            guard let operationID else { return .uncertain(recoveryId: recoveryID) }
            return .checkpointUncertain(operationID: operationID, recoveryId: recoveryID)
        }
    }

    private func control(_ command: NativeSSHHelperCommand) async throws -> NativeOwnedReadProcess.Capture {
        guard let host else { throw NativeSSHHelperError.invalidResponse }
        let launch = try NativeSSHTransport.prepareHelperLaunch(host: host, agentSocket: agentSocket, command: command,
                                                                 sessionsDirectory: sessionsDirectory)
        return try await NativeSSHTransport.runHelperControl(launch)
    }

    private func requireSuccess(_ capture: NativeOwnedReadProcess.Capture, otherwise: NativeSSHHelperError) throws {
        try Self.requireSuccess(exit: capture.exitCode, stderr: capture.stderr, otherwise: otherwise, bootstrap: true)
    }

    static func requireSuccess(exit: Int32?, stderr: Data, otherwise fallback: NativeSSHHelperError,
                               bootstrap: Bool) throws {
        if exit == 255 { throw NativeSSHFailure.classify(stderr: String(decoding: stderr, as: UTF8.self)) }
        if bootstrap, let exit, exit != 47, !didBootstrap(stderr) {
            throw NativeSSHHelperError.loginShellUnsupported
        }
        guard exit != 0 else { return }
        throw NativeSSHHelperError.remoteExit(exit, default: fallback)
    }

    private static func didBootstrap(_ stderr: Data) -> Bool {
        String(decoding: stderr, as: UTF8.self).split(whereSeparator: \.isNewline)
            .contains(Substring(NativeSSHHelperCommand.bootstrapMarker))
    }

    private func withDuplex<Value>(_ command: NativeSSHHelperCommand, sendLimit: Int, seconds: Int,
                                  operation: (NativeOwnedDuplexProcess, ContinuousClock.Instant) async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        guard let host else { throw NativeSSHHelperError.invalidResponse }
        let launch = try NativeSSHTransport.prepareHelperLaunch(host: host, agentSocket: agentSocket, command: command,
                                                                 sessionsDirectory: sessionsDirectory)
        return try await Self.withDuplex(launch: launch, sendLimit: sendLimit, seconds: seconds, operation: operation)
    }

    static func withDuplex<Value>(launch: NativeSSHLaunch, sendLimit: Int, seconds: Int,
                                  operation: (NativeOwnedDuplexProcess, ContinuousClock.Instant) async throws -> Value) async throws -> Value {
        try await withOwnedDuplex(executable: URL(fileURLWithPath: "/usr/bin/ssh"), arguments: launch.arguments,
            cwdDescriptor: launch.lifetime.home.descriptor, environment: NativeSSHTransport.environment(agentSocket: launch.agentSocket),
            lifetime: launch.lifetime, sendLimit: sendLimit, seconds: seconds, operation: operation)
    }

    private static func withOwnedDuplex<Value>(executable: URL, arguments: [String], cwdDescriptor: Int32,
            environment: [String: String], lifetime: any Sendable, sendLimit: Int, seconds: Int,
            operation: (NativeOwnedDuplexProcess, ContinuousClock.Instant) async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let deadline = ContinuousClock.now + .seconds(seconds)
        let admission = NativeOwnedDuplexProcess.Admission(deadline: deadline)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let process = try NativeOwnedDuplexProcess.launch(executable: executable, arguments: arguments,
                cwdDescriptor: cwdDescriptor, environment: environment, lifetime: lifetime,
                admission: admission, limits: .init(queuedFrames: 2, queuedBytes: sendLimit + 2 * 65_536 + 8,
                    stderrBytes: 16_384, maximumPayloadBytes: 65_536, maximumSendPayloadBytes: sendLimit))
            let result: Result<Value, Error>
            do { result = .success(try await operation(process, deadline)) }
            catch { result = .failure(error) }
            if process.snapshot.cleanup != .settled { process.cancel() }
            while process.snapshot.cleanup != .settled {
                // Ownership stays with the terminal window until physical settlement.
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { continuation.resume() }
                }
            }
            try Task.checkCancellation()
            return try result.get()
        } onCancel: { admission.cancel() }
    }

    static func receive(_ process: NativeOwnedDuplexProcess, until deadline: ContinuousClock.Instant,
                                beforeHandshake: Bool, viaSSH: Bool = true) async throws -> Data {
        while true {
            try Task.checkCancellation()
            if let frame = process.takeNextFrame() { return frame }
            let snapshot = process.snapshot
            if snapshot.cleanup == .settled {
                let failure: NativeSSHHelperError = beforeHandshake ? .handshake : .invalidResponse
                if viaSSH {
                    try requireSuccess(exit: snapshot.exitCode, stderr: snapshot.stderr, otherwise: failure,
                                       bootstrap: beforeHandshake)
                }
                throw failure
            }
            try await poll(until: deadline, timeout: beforeHandshake ? NativeSSHHelperError.handshake : NativeSSHFailure.timeout)
        }
    }

    private static func poll(until deadline: ContinuousClock.Instant,
                             timeout: Error = NativeSSHFailure.timeout) async throws {
        guard ContinuousClock.now < deadline else { throw timeout }
        try await Task.sleep(for: .milliseconds(20))
    }
}

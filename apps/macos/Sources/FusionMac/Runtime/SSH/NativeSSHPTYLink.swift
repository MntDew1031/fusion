import CryptoKit
import Darwin
import Foundation
import FusionCore

struct NativeSSHPTYRecord: Codable, Equatable, Sendable {
    let hostID: UUID
    let sessionID: String
    let secret: String

    static func file(_ paneID: UUID) -> String { paneID.uuidString + ".json" }

}

struct NativeSSHPTYRecordStore: Sendable {
    static let service = "com.obsidian-raven.fusion.mac.dev.ssh-pty"
    static var live: Self {
        Self(directory: NativeSSHPrivateStorage.applicationRoot.appendingPathComponent("PersistentTerminals"),
             backend: SystemNativeKeychainBackend(serviceName: service))
    }

    let directory: URL
    let backend: any NativeKeychainBackend

    func migrateLegacyRecords() throws -> (migrated: Int, refused: Int) {
        var info = stat()
        if lstat(directory.path, &info) != 0, errno == ENOENT { return (0, 0) }
        return try locked(create: false) { storage in
            var migrated = 0, refused = 0
            for name in try NativeChatFolderIO.names(storage.descriptor).sorted() where name.hasSuffix(".json") {
                guard let paneID = UUID(uuidString: String(name.dropLast(5))),
                      NativeSSHPTYRecord.file(paneID) == name else { continue }
                do {
                    if try loadLocked(paneID, storage: storage, account: keychainAccount(for: paneID)) != nil {
                        migrated += 1
                    }
                } catch { refused += 1 }
            }
            return (migrated, refused)
        }
    }

    func keychainAccount(for paneID: UUID) -> String {
        let key = directory.standardizedFileURL.path + "\u{0}" + paneID.uuidString
        return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func load(_ paneID: UUID) throws -> NativeSSHPTYRecord? {
        try locked { storage in
            let account = keychainAccount(for: paneID)
            return try loadLocked(paneID, storage: storage, account: account)
        }
    }

    func save(_ record: NativeSSHPTYRecord, paneID: UUID) throws {
        try locked { storage in
            let account = keychainAccount(for: paneID)
            _ = try loadLocked(paneID, storage: storage, account: account)
            let bytes = try JSONEncoder().encode(record)
            _ = try decode(bytes)
            try backend.write(bytes, account: account)
        }
    }

    func remove(_ record: NativeSSHPTYRecord, paneID: UUID) throws {
        try locked { storage in
            let account = keychainAccount(for: paneID)
            guard try loadLocked(paneID, storage: storage, account: account) == record else { return }
            try backend.remove(account: account)
        }
    }

    private func locked<T>(create: Bool = true, _ operation: (NativeSSHPrivateStorage) throws -> T) throws -> T {
        let storage = try NativeSSHPrivateStorage(directory: directory, create: create)
        guard flock(storage.descriptor, LOCK_EX) == 0 else { throw NativeSSHFailure.storageUnavailable }
        defer { _ = flock(storage.descriptor, LOCK_UN) }
        do { return try operation(storage) }
        catch { throw NativeSSHFailure.storageUnavailable }
    }

    private func loadLocked(_ paneID: UUID, storage: NativeSSHPrivateStorage,
                            account: String) throws -> NativeSSHPTYRecord? {
        let name = NativeSSHPTYRecord.file(paneID)
        let saved = try backend.read(account: account)
        guard let legacy = try storage.read(name, maximumBytes: 1_024) else { return try saved.map(decode) }
        let record = try decode(legacy)
        if saved == nil { try backend.write(legacy, account: account) }
        // A crash after the write can leave both copies. Never erase a disagreement.
        guard let confirmed = try backend.read(account: account), try decode(confirmed) == record,
              try storage.read(name, maximumBytes: 1_024) == legacy, unlinkat(storage.descriptor, name, 0) == 0,
              fsync(storage.descriptor) == 0 else { throw NativeSSHFailure.storageUnavailable }
        return record
    }

    private func decode(_ data: Data) throws -> NativeSSHPTYRecord {
        guard data.count <= 1_024 else { throw NativeSSHFailure.storageUnavailable }
        let record = try JSONDecoder().decode(NativeSSHPTYRecord.self, from: data)
        guard NativeSSHPTYCursor.validID(record.sessionID), NativeSSHPTYCursor.validSecret(record.secret) else {
            throw NativeSSHFailure.storageUnavailable
        }
        return record
    }
}

enum NativeSSHPTYOperation: Sendable {
    case start, attach(String, UInt64), list, close(String), root

    var argument: String {
        switch self {
        case .start: "pty-start"
        case .attach(let id, let offset):
            NativeSSHPTYCursor.validID(id) ? "pty-attach \(id) \(offset)" : "pty-invalid"
        case .list: "pty-list"
        case .root: "pty-root"
        case .close(let id):
            NativeSSHPTYCursor.validID(id) ? "pty-close \(id)" : "pty-invalid"
        }
    }
}

struct NativeSSHPTYRoot: Equatable, Sendable {
    let path: String
    let device: UInt64
    let inode: UInt64

    static func inspect(host: NativeSSHHost, agentSocket: String?, pin: NativeSSHHelperPin,
                        path: String) async throws -> Self {
        let launch = try NativeSSHTransport.prepareHelperLaunch(host: host, agentSocket: agentSocket,
            command: .terminal(pin, .root))
        return try await NativeSSHHelper.withDuplex(launch: launch, sendLimit: 8192, seconds: 12) { process, deadline in
            try process.send(NativeSSHPTYCursor.request(1, id: 1, fields: ["root": path]))
            let payload = try await NativeSSHHelper.receive(process, until: deadline, beforeHandshake: false)
            if payload.count > 5, payload[0] == 7,
               let value = try? JSONSerialization.jsonObject(with: payload.dropFirst(5)) as? [String: Any],
               value["type"] as? String == "refused" {
                throw NativeSSHPTYCursor.Failure.rootChanged
            }
            guard payload.count > 5, payload[0] == 0, Data(payload[1..<5]) == Data([0, 0, 0, 1]),
                  let value = try? JSONSerialization.jsonObject(with: payload.dropFirst(5)) as? [String: Any],
                  value["type"] as? String == "root", value["root"] as? String == path,
                  let device = value["dev"] as? UInt64,
                  let inode = value["ino"] as? UInt64, inode > 0 else {
                throw NativeSSHHelperError.invalidResponse
            }
            return Self(path: path, device: device, inode: inode)
        }
    }
}

struct NativeSSHPTYPlan: Sendable {
    let hostID: UUID
    let paneID: UUID
    let recordStore: NativeSSHPTYRecordStore
    let prior: NativeSSHPTYRecord?
    let reviewedRoot: NativeSSHPTYRoot?
    let spawn: @Sendable (NativeSSHPTYOperation, ContinuousClock.Instant) throws -> NativeOwnedDuplexProcess

    init(hostID: UUID, paneID: UUID, recordStore: NativeSSHPTYRecordStore, prior: NativeSSHPTYRecord? = nil,
         reviewedRoot: NativeSSHPTYRoot? = nil,
         spawn: @escaping @Sendable (NativeSSHPTYOperation, ContinuousClock.Instant) throws -> NativeOwnedDuplexProcess) {
        self.hostID = hostID
        self.paneID = paneID
        self.recordStore = recordStore
        self.prior = prior
        self.reviewedRoot = reviewedRoot
        self.spawn = spawn
    }

    init(host: NativeSSHHost, agentSocket: String?, pin: NativeSSHHelperPin, paneID: UUID,
         reviewedRoot: NativeSSHPTYRoot? = nil) throws {
        self.hostID = host.id
        self.paneID = paneID
        recordStore = .live
        prior = try recordStore.load(paneID)
        self.reviewedRoot = reviewedRoot
        guard reviewedRoot == nil || prior == nil else { throw NativeSSHFailure.storageUnavailable }
        guard prior.map({ $0.hostID == host.id }) != false else { throw NativeSSHFailure.storageUnavailable }
        spawn = { operation, deadline in
            let launch = try NativeSSHTransport.prepareHelperLaunch(host: host, agentSocket: agentSocket,
                command: .terminal(pin, operation))
            return try NativeOwnedDuplexProcess.launch(executable: URL(fileURLWithPath: "/usr/bin/ssh"),
                arguments: launch.arguments, cwdDescriptor: launch.lifetime.home.descriptor,
                environment: NativeSSHTransport.environment(agentSocket: launch.agentSocket),
                lifetime: launch.lifetime, admission: .init(deadline: deadline),
                limits: .init(queuedFrames: 256, queuedBytes: 2 * 1024 * 1024, stderrBytes: 16 * 1024,
                    maximumPayloadBytes: 65_536, maximumSendPayloadBytes: 65_536))
        }
    }
}

/// State belongs to the terminal actor. A new connection is admitted only
/// after the previous owned local SSH process has physically settled.
struct NativeSSHPTYLink {
    enum Presentation: String, Sendable { case connecting, attached, reconnecting, disconnected, ended }
    let plan: NativeSSHPTYPlan
    private let secret: String
    private(set) var cursor: NativeSSHPTYCursor
    private var process: NativeOwnedDuplexProcess?
    private var closeProcess: NativeOwnedDuplexProcess?
    private var closing = false
    private var detachOnly = false
    private var acknowledgedClose = false
    private var closePaused = false
    private var closeRecheck = false
    private var schedule: NativeReconnectSchedule?
    private var nextAttempt: ContinuousClock.Instant?
    private var attemptDeadline: ContinuousClock.Instant?
    private var requestID: UInt32 = 1
    private var started = false
    private var listed = false
    private var listing = false
    private var dimensions: (UInt32, UInt32)
    private(set) var presentation: Presentation = .connecting
    private(set) var gap = false
    var canReconnect: Bool { cursor.id != nil && !closing }
    var ownershipIsUnknown: Bool {
        process?.snapshot.cleanup == .ownershipUnknown || closeProcess?.snapshot.cleanup == .ownershipUnknown
    }
    var isSettled: Bool { presentation == .ended && process == nil && closeProcess == nil }

    init(plan: NativeSSHPTYPlan, columns: UInt32, rows: UInt32) {
        self.plan = plan
        secret = plan.prior?.secret ?? SymmetricKey(size: .bits256).withUnsafeBytes {
            $0.map { String(format: "%02x", $0) }.joined()
        }
        cursor = NativeSSHPTYCursor(id: plan.prior?.sessionID)
        dimensions = (columns, rows)
    }

    private var record: NativeSSHPTYRecord? {
        cursor.id.map { .init(hostID: plan.hostID, sessionID: $0, secret: secret) }
    }

    static func isListed(host: NativeSSHHost, agentSocket: String?, record: NativeSSHPTYRecord) async throws -> Bool {
        guard host.id == record.hostID else { return false }
        let helper = NativeSSHHelper(host: host, agentSocket: agentSocket)
        let pin = try await helper.pin()
        guard try await helper.status(pin: pin) == .installed else { throw NativeSSHHelperError.updateRequired }
        let launch = try NativeSSHTransport.prepareHelperLaunch(host: host, agentSocket: agentSocket,
            command: .terminal(pin, .list))
        return try await NativeSSHHelper.withDuplex(launch: launch, sendLimit: 1024, seconds: 12) { process, deadline in
            try process.send(NativeSSHPTYCursor.request(1, id: 1, fields: [:]))
            let payload = try await NativeSSHHelper.receive(process, until: deadline, beforeHandshake: false)
            var cursor = NativeSSHPTYCursor()
            guard case .sessions(let ids) = try cursor.consume(payload) else { throw NativeSSHPTYCursor.Failure.invalidFrame }
            return ids.contains(record.sessionID)
        }
    }

    mutating func retry(immediate: Bool = false) {
        guard !closing, cursor.id != nil, presentation == .reconnecting || presentation == .disconnected else { return }
        let now = ContinuousClock.now
        if !immediate, presentation == .disconnected { schedule = .init(disconnectedAt: now) }
        guard schedule?.immediateDelay(at: now) != nil else { return }
        presentation = .reconnecting
        nextAttempt = now
    }

    mutating func startClosing(detach: Bool) {
        closing = true
        detachOnly = detach
        if closePaused { closeRecheck = false }
        closePaused = false
        process?.cancel()
    }

    mutating func suspendClose() { closePaused = true; closeProcess?.cancel() }

    mutating func sendInput(_ bytes: Data) throws {
        guard presentation == .attached, !closing, (1...16_384).contains(bytes.count) else {
            throw NativeTerminalSession.Failure.inputClosed
        }
        try send(2, fields: ["data": bytes.base64EncodedString()])
    }

    mutating func resize(_ columns: UInt32, _ rows: UInt32) throws {
        dimensions = (columns, rows)
        if presentation == .attached, !closing { try send(3, fields: ["cols": columns, "rows": rows]) }
    }

    // The caller admits at most one bounded frame at a time. A replay offset
    // advances only after a decoded chunk fits the retained terminal buffer.
    mutating func tick(admitsOutput: Bool) throws -> Data? {
        let now = ContinuousClock.now
        if closing {
            try tickClose(now)
            return nil
        }
        if let process {
            if admitsOutput, let payload = process.takeNextFrame() {
                do {
                    if listing {
                        guard case .sessions(let ids) = try cursor.consume(payload) else { throw NativeSSHPTYCursor.Failure.invalidFrame }
                        listed = true
                        if let id = cursor.id, !ids.contains(id) {
                            if let record { try plan.recordStore.remove(record, paneID: plan.paneID) }
                            presentation = .ended
                        }
                        process.cancel()
                        return nil
                    }
                    switch try cursor.consume(payload) {
                    case .ready:
                        if let record { try plan.recordStore.save(record, paneID: plan.paneID) }
                        presentation = .attached; schedule = nil; nextAttempt = nil; attemptDeadline = nil
                    case .output(let bytes): return bytes
                    case .gap: gap = true
                    case .exited:
                        if let record { try plan.recordStore.remove(record, paneID: plan.paneID) }
                        presentation = .ended; process.cancel()
                    case .closed, .sessions: throw NativeSSHPTYCursor.Failure.invalidFrame
                    }
                } catch {
                    process.cancel()
                    throw error
                }
                return nil
            }
            if let deadline = attemptDeadline, now >= deadline { process.cancel() }
            if process.snapshot.cleanup == .settled, process.snapshot.queuedOutputFrames == 0 {
                self.process = nil
                if presentation != .ended, !listing || !listed { lost(now) }
                listing = false
            }
            return nil
        }
        if presentation == .ended || presentation == .disconnected { return nil }
        if let nextAttempt, now < nextAttempt { return nil }
        if let schedule, !schedule.canAttempt(at: now) {
            presentation = .disconnected
            return nil
        }
        if started, cursor.id == nil {
            // The remote shell may have started before the response was lost.
            // Do not spawn a replacement automatically.
            presentation = .disconnected
            return nil
        }
        let operation: NativeSSHPTYOperation
        if let id = cursor.id {
            listing = plan.prior != nil && !listed
            operation = listing ? .list : .attach(id, cursor.offset)
        } else {
            operation = .start
        }
        let deadline = min(now + .seconds(12), schedule?.deadline ?? now + .seconds(12))
        do {
            let owned = try plan.spawn(operation, deadline)
            process = owned
            started = true
            requestID = 1
            cursor.beginAttachment()
            attemptDeadline = deadline
            var fields: [String: Any] = listing ? [:] :
                ["secret": secret, "cols": dimensions.0, "rows": dimensions.1]
            if case .start = operation, let root = plan.reviewedRoot {
                fields["root"] = root.path
                fields["rootDev"] = root.device
                fields["rootIno"] = root.inode
            }
            try owned.send(NativeSSHPTYCursor.request(1, id: 1, fields: fields))
        } catch {
            if let process { process.cancel() }
            else { lost(now) }
        }
        return nil
    }

    private mutating func lost(_ now: ContinuousClock.Instant) {
        if cursor.id == nil { presentation = .disconnected; return }
        if schedule == nil { schedule = .init(disconnectedAt: now) }
        if let delay = schedule?.delayAfterFailure(at: now) {
            presentation = .reconnecting
            nextAttempt = now + delay
        } else {
            presentation = .disconnected
        }
    }

    private mutating func send(_ opcode: UInt8, fields: [String: Any]) throws {
        guard let process, requestID < UInt32.max else { throw NativeTerminalSession.Failure.inputClosed }
        do { try process.send(NativeSSHPTYCursor.request(opcode, id: requestID + 1, fields: fields)) }
        catch NativeOwnedDuplexProcess.SendError.backpressure { throw TerminalByteFlow.Rejection.inputCapacity }
        requestID += 1
    }

    private mutating func tickClose(_ now: ContinuousClock.Instant) throws {
        if let process {
            if process.snapshot.cleanup != .settled { return }
            self.process = nil
        }
        if let closeProcess {
            if let payload = closeProcess.takeNextFrame() {
                var response = NativeSSHPTYCursor(id: record?.sessionID)
                if let result = try? response.consume(payload) {
                    switch result {
                    case .closed:
                        acknowledgedClose = !closeRecheck
                    case .sessions(let ids):
                        acknowledgedClose = closeRecheck && record.map { !ids.contains($0.sessionID) } == true
                    default: break
                    }
                }
            }
            if closeProcess.snapshot.cleanup != .settled {
                if let deadline = attemptDeadline, now >= deadline { closeProcess.cancel() }
                return
            }
            self.closeProcess = nil
            if closePaused { return }
            if acknowledgedClose {
                if let record { try plan.recordStore.remove(record, paneID: plan.paneID) }
                presentation = .ended
                return
            }
            guard !closeRecheck else { throw NativeSSHFailure.disconnected }
            // A close acknowledgment can be lost with the SSH connection.
            // The verified holder remains listed until its owned group settles.
            closeRecheck = true
        }
        guard !closePaused else { return }
        if detachOnly || presentation == .ended || record == nil { presentation = .ended; return }
        guard let record else { return }
        let deadline = now + .seconds(8)
        attemptDeadline = deadline
        let owned = try plan.spawn(closeRecheck ? .list : .close(record.sessionID), deadline)
        closeProcess = owned
        acknowledgedClose = false
        try owned.send(NativeSSHPTYCursor.request(1, id: 1, fields: closeRecheck ? [:] : ["secret": secret]))
    }
}

import CryptoKit
import Darwin
import Foundation
import XCTest

final class SourceSaveRecoveryProbeTests: XCTestCase {
    // Real process-exit observation only: no repair, machine-crash durability,
    // signed-sandbox permission, or production recovery guarantee is inferred.
    // This probe does not interrupt inside its in-place record rewrite or inside
    // the kernel exchange; an earlier failure may retain a closed, unknown fixture.
    func testFourProcessExitBoundariesHaveFreshReadOnlyRecoveryEvidence() throws {
        for boundary in RecoveryBoundary.allCases {
            try XCTContext.runActivity(named: "S0d boundary: \(boundary.rawValue)") { _ in
                let fixture = try RecoveryProbeParentFixture(boundary: boundary)
                addTeardownBlock { try fixture.cleanupIfNeeded() }

                let writer = try runExactChild(
                    test: "testRecoveryProbeWorker",
                    role: .worker,
                    fixture: fixture
                )
                guard writer.terminationReason == .exit,
                      writer.terminationStatus == RecoveryProbeConstants.intentionalExitStatus,
                      !writer.outputOverflow,
                      constantOutcomeCount(in: writer.output) == 0 else {
                    XCTFail("The exact worker did not reach the intentional process-exit boundary")
                    throw RecoveryProbeError.unexpectedChildResult
                }

                let reader = try runExactChild(
                    test: "testRecoveryProbeReader",
                    role: .reader,
                    fixture: fixture
                )
                guard reader.terminationReason == .exit, reader.terminationStatus == 0 else {
                    XCTFail("The separately launched readback test did not verify the disk state")
                    throw RecoveryProbeError.unexpectedChildResult
                }
                guard !reader.outputOverflow,
                      constantOutcomeCount(in: reader.output) == 1 else {
                    XCTFail("The bounded readback pipe did not contain exactly one constant outcome")
                    throw RecoveryProbeError.invalidChildOutput
                }
                recordVerifiedBoundary(boundary)

                try fixture.cleanupIfNeeded()
            }
        }
    }

    func testRecoveryProbeWorker() throws {
        guard let selection = try RecoveryProbeSelection.load(expectedRole: .worker) else { return }
        let fixture = try RecoveryProbeChildFixture(selection: selection)
        try fixture.runWorkerAndExit()
        XCTFail("Selected recovery worker returned without the intentional exit")
    }

    func testRecoveryProbeReader() throws {
        guard let selection = try RecoveryProbeSelection.load(expectedRole: .reader) else { return }
        let fixture = try RecoveryProbeChildFixture(selection: selection)
        try fixture.verifyFreshReadback()
        FileHandle.standardOutput.write(Data((RecoveryProbeConstants.readbackOutcome + "\n").utf8))
    }

    private func runExactChild(
        test: String,
        role: RecoveryProbeRole,
        fixture: RecoveryProbeParentFixture
    ) throws -> ChildResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = [
            "xctest",
            "-XCTest",
            "FusionMacTests.SourceSaveRecoveryProbeTests/\(test)",
            Bundle(for: Self.self).bundleURL.path,
        ]

        var environment = ProcessInfo.processInfo.environment
        environment[RecoveryProbeConstants.selectedEnvironmentKey] = "1"
        environment[RecoveryProbeConstants.markerEnvironmentKey] = fixture.markerURL.path
        environment[RecoveryProbeConstants.tokenEnvironmentKey] = fixture.runToken
        environment[RecoveryProbeConstants.roleEnvironmentKey] = role.rawValue
        environment[RecoveryProbeConstants.phaseEnvironmentKey] = fixture.boundary.rawValue
        process.environment = environment

        let output = BoundedChildOutput(limit: RecoveryProbeConstants.maximumChildOutputBytes)
        output.attach(to: process)
        let didExit = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in didExit.signal() }

        do {
            try process.run()
        } catch {
            output.cancelBeforeLaunch()
            throw error
        }
        let registered = fixture.noteChildLaunched(process)
        output.closeParentWriter()

        var delayedError: Error?
        if didExit.wait(timeout: .now() + RecoveryProbeConstants.childTimeout) == .timedOut {
            process.terminate()
            if didExit.wait(timeout: .now() + RecoveryProbeConstants.terminationGrace) == .timedOut,
               process.isRunning {
                let ownedPID = process.processIdentifier
                if ownedPID <= 0 || (Darwin.kill(ownedPID, SIGKILL) != 0 && errno != ESRCH) {
                    delayedError = RecoveryProbeError.childCouldNotBeKilled
                }
                if didExit.wait(timeout: .now() + RecoveryProbeConstants.terminationGrace) == .timedOut,
                   process.isRunning {
                    // The exact retained child must actually die before this function can
                    // return and before the fixture can authorize any cleanup.
                    process.waitUntilExit()
                }
            }
        }

        process.waitUntilExit()
        let unregistered = fixture.noteChildJoined(process)
        let captured = try output.finish()
        guard registered, unregistered else { throw RecoveryProbeError.unexpectedChildResult }
        if let delayedError { throw delayedError }
        return ChildResult(
            terminationReason: process.terminationReason,
            terminationStatus: process.terminationStatus,
            output: captured.data,
            outputOverflow: captured.overflow
        )
    }

    private func constantOutcomeCount(in output: Data) -> Int {
        String(decoding: output, as: UTF8.self)
            .split { $0 == "\n" || $0 == "\r" }
            .filter { String($0) == RecoveryProbeConstants.readbackOutcome }
            .count
    }

    private func recordVerifiedBoundary(_ boundary: RecoveryBoundary) {
        switch boundary {
        case .recoverySynced:
            print("S0D_RECOVERY_SYNCED_READBACK_VERIFIED")
        case .stageSynced:
            print("S0D_STAGE_SYNCED_READBACK_VERIFIED")
        case .exchangeReturned:
            print("S0D_EXCHANGE_RETURNED_READBACK_VERIFIED")
        case .verifiedBeforeCleanup:
            print("S0D_VERIFIED_BEFORE_CLEANUP_READBACK_VERIFIED")
        }
    }
}

private enum RecoveryBoundary: String, Codable, CaseIterable {
    case recoverySynced
    case stageSynced
    case exchangeReturned
    case verifiedBeforeCleanup
}

private enum RecoveryProbeRole: String, Codable {
    case worker
    case reader
}

private enum RecoveryMutationRisk: String, Codable {
    case mutationMayFollowOrHaveOccurred
}

private enum RecoveryVerificationState: String, Codable {
    case notPersisted
}

private enum RecoveryRecordProgress {
    case recoverySynced
    case stageSynced
}

private enum RecoveryProbeConstants {
    static let schemaVersion = 1
    static let intentionalExitStatus: Int32 = 73
    static let childTimeout: TimeInterval = 20
    static let terminationGrace: TimeInterval = 3
    static let maximumPayloadBytes = 1_048_576
    static let maximumRecordBytes = 8_192
    static let maximumChildOutputBytes = 65_536
    static let maximumDirectoryEntries = 16
    static let readbackOutcome = "FUSION_SOURCE_SAVE_RECOVERY_READBACK_OK"

    static let selectedEnvironmentKey = "FUSION_SOURCE_SAVE_RECOVERY_SELECTED"
    static let markerEnvironmentKey = "FUSION_SOURCE_SAVE_RECOVERY_MARKER"
    static let tokenEnvironmentKey = "FUSION_SOURCE_SAVE_RECOVERY_TOKEN"
    static let roleEnvironmentKey = "FUSION_SOURCE_SAVE_RECOVERY_ROLE"
    static let phaseEnvironmentKey = "FUSION_SOURCE_SAVE_RECOVERY_PHASE"

    static let sourceName = Data("source.txt".utf8)
    static let sentinelName = Data("unrelated.bin".utf8)
    static let recoveryName = Data("recovery".utf8)
    static let markerName = Data("run-marker.json".utf8)
    static let stageName = Data("prepared.stage".utf8)
    static let baselineCopyName = Data("baseline.copy".utf8)
    static let proposalCopyName = Data("proposal.copy".utf8)
    static let recordName = Data("transaction.json".utf8)

    static let baselineBytes = Data([0xEF, 0xBB, 0xBF]) + Data("old\r\nline\nlast\r".utf8)
    static let proposalBytes = Data([0xEF, 0xBB, 0xBF]) + Data("new\nline\r\nlast".utf8)
    static let sentinelBytes = Data("unrelated-synthetic-sentinel".utf8)
    static let swapFlags = UInt32(RENAME_SWAP | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)
}

private struct ProbeIdentity: Codable, Equatable, Hashable {
    let device: UInt64
    let inode: UInt64
}

private enum ProbeKind: String, Codable {
    case regular
    case directory
    case symlink
    case other
}

private struct ProbeObservation {
    let identity: ProbeIdentity
    let kind: ProbeKind
    let permissions: mode_t
    let owner: uid_t
    let linkCount: UInt64
    let byteCount: Int64
}

private struct RecoveryRunMarker: Codable, Equatable {
    let schemaVersion: Int
    let runToken: String
    let phase: RecoveryBoundary
    let workerRole: RecoveryProbeRole
    let readerRole: RecoveryProbeRole
    let rootPath: String
    let replacementPath: String
    let effectiveUserID: UInt32
    let rootIdentity: ProbeIdentity
    let replacementIdentity: ProbeIdentity
    let recoveryIdentity: ProbeIdentity
    let markerIdentity: ProbeIdentity
    let sourceIdentity: ProbeIdentity
    let sentinelIdentity: ProbeIdentity
    let baselineByteCount: Int
    let baselineHash: String
    let proposalByteCount: Int
    let proposalHash: String
    let sentinelByteCount: Int
    let sentinelHash: String
}

private struct RecoverySyncEvidence: Codable, Equatable {
    let baselineCopyFile: Bool
    let proposalCopyFile: Bool
    let recordFile: Bool
    let recoveryDirectory: Bool
    let stageFile: Bool
    let stageDirectory: Bool
}

private struct RecoveryTransactionRecord: Codable, Equatable {
    let schemaVersion: Int
    let runToken: String
    let targetBoundary: RecoveryBoundary
    let baselineByteCount: Int
    let baselineHash: String
    let proposalByteCount: Int
    let proposalHash: String
    let originalSourceIdentity: ProbeIdentity
    let baselineCopyIdentity: ProbeIdentity
    let proposalCopyIdentity: ProbeIdentity
    let recordIdentity: ProbeIdentity
    let preparedStageIdentity: ProbeIdentity?
    let mutationRisk: RecoveryMutationRisk
    let verificationState: RecoveryVerificationState
    let syncEvidence: RecoverySyncEvidence
}

private struct ChildResult {
    let terminationReason: Process.TerminationReason
    let terminationStatus: Int32
    let output: Data
    let outputOverflow: Bool
}

private final class BoundedChildOutput {
    private let pipe = Pipe()
    private let lock = NSLock()
    private let reachedEOF = DispatchSemaphore(value: 0)
    private let limit: Int
    private var bytes = Data()
    private var overflow = false
    private var eofSignalled = false

    init(limit: Int) {
        precondition(limit > 0)
        self.limit = limit
    }

    func attach(to process: Process) {
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            let chunk = handle.availableData
            if chunk.isEmpty {
                lock.lock()
                let shouldSignal = !eofSignalled
                eofSignalled = true
                lock.unlock()
                if shouldSignal { reachedEOF.signal() }
                return
            }

            lock.lock()
            let available = max(0, limit - bytes.count)
            if chunk.count > available { overflow = true }
            if available > 0 { bytes.append(contentsOf: chunk.prefix(available)) }
            lock.unlock()
        }
    }

    func closeParentWriter() {
        try? pipe.fileHandleForWriting.close()
    }

    func cancelBeforeLaunch() {
        pipe.fileHandleForReading.readabilityHandler = nil
        try? pipe.fileHandleForWriting.close()
        try? pipe.fileHandleForReading.close()
    }

    func finish() throws -> (data: Data, overflow: Bool) {
        guard reachedEOF.wait(timeout: .now() + RecoveryProbeConstants.terminationGrace) == .success else {
            pipe.fileHandleForReading.readabilityHandler = nil
            try? pipe.fileHandleForReading.close()
            throw RecoveryProbeError.childOutputDidNotClose
        }
        pipe.fileHandleForReading.readabilityHandler = nil
        try? pipe.fileHandleForReading.close()
        lock.lock()
        let result = (bytes, overflow)
        lock.unlock()
        return result
    }
}

private struct RecoveryProbeSelection {
    let markerURL: URL
    let runToken: String
    let role: RecoveryProbeRole
    let phase: RecoveryBoundary

    static func load(expectedRole: RecoveryProbeRole) throws -> RecoveryProbeSelection? {
        let environment = ProcessInfo.processInfo.environment
        guard let selected = environment[RecoveryProbeConstants.selectedEnvironmentKey] else { return nil }
        guard selected == "1",
              let markerPath = environment[RecoveryProbeConstants.markerEnvironmentKey],
              !markerPath.isEmpty,
              markerPath.utf8.count < Int(PATH_MAX),
              let runToken = environment[RecoveryProbeConstants.tokenEnvironmentKey],
              let canonicalToken = UUID(uuidString: runToken)?.uuidString.lowercased(),
              canonicalToken == runToken,
              let roleValue = environment[RecoveryProbeConstants.roleEnvironmentKey],
              let role = RecoveryProbeRole(rawValue: roleValue), role == expectedRole,
              let phaseValue = environment[RecoveryProbeConstants.phaseEnvironmentKey],
              let phase = RecoveryBoundary(rawValue: phaseValue) else {
            throw RecoveryProbeError.invalidSelection
        }
        return RecoveryProbeSelection(
            markerURL: URL(fileURLWithPath: markerPath),
            runToken: runToken,
            role: role,
            phase: phase
        )
    }
}

private enum RecoveryProbeError: Error {
    case accessorNotInvoked
    case accessorTargetChanged
    case childCouldNotBeKilled
    case childDidNotJoin
    case childOutputDidNotClose
    case invalidChildOutput
    case invalidDirectory
    case invalidFile
    case invalidName
    case invalidRecord
    case invalidSelection
    case missingObject
    case sourceChanged
    case unexpectedChildResult
    case unexpectedObject
    case unsupportedVolume
}

private extension POSIXError {
    static var recoveryProbeCurrent: POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

private final class RecoveryProbeParentFixture {
    let boundary: RecoveryBoundary
    let runToken: String
    private(set) var markerURL: URL!

    private var rootURL: URL!
    private var replacementURL: URL?
    private var rootFD: Int32 = -1
    private var replacementFD: Int32 = -1
    private var rootIdentity: ProbeIdentity?
    private var replacementIdentity: ProbeIdentity?
    private var recoveryIdentity: ProbeIdentity?
    private var sourceIdentity: ProbeIdentity?
    private var sentinelIdentity: ProbeIdentity?
    private var markerIdentity: ProbeIdentity?
    private var runMarker: RecoveryRunMarker?
    private var activeChildren: [Int32: Process] = [:]
    private var cleaned = false

    init(boundary: RecoveryBoundary) throws {
        self.boundary = boundary
        self.runToken = UUID().uuidString.lowercased()

        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        var template = Array(base.appendingPathComponent("fusion-source-recovery-probe.XXXXXX").path.utf8CString)
        guard let created = Darwin.mkdtemp(&template) else { throw POSIXError.recoveryProbeCurrent }
        rootURL = URL(fileURLWithPath: String(cString: created), isDirectory: true)

        do {
            rootFD = Darwin.open(rootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard rootFD >= 0, Darwin.fchmod(rootFD, 0o700) == 0 else {
                throw POSIXError.recoveryProbeCurrent
            }
            let root = try checkedPrivateDirectory(rootFD)
            rootIdentity = root.identity
            do { try requireLocalAPFS(rootURL) }
            catch RecoveryProbeError.unsupportedVolume {
                throw XCTSkip("S0d real process-exit evidence requires a local APFS fixture")
            }

            let source = try createSyncedFile(
                parentFD: rootFD,
                name: RecoveryProbeConstants.sourceName,
                bytes: RecoveryProbeConstants.baselineBytes
            )
            sourceIdentity = source.identity
            let sentinel = try createSyncedFile(
                parentFD: rootFD,
                name: RecoveryProbeConstants.sentinelName,
                bytes: RecoveryProbeConstants.sentinelBytes
            )
            sentinelIdentity = sentinel.identity

            guard withProbeName(RecoveryProbeConstants.recoveryName, {
                Darwin.mkdirat(rootFD, $0, 0o700)
            }) == 0 else { throw POSIXError.recoveryProbeCurrent }
            let recoveryFD = try openDirectoryAt(rootFD, RecoveryProbeConstants.recoveryName)
            defer { Darwin.close(recoveryFD) }
            guard Darwin.fchmod(recoveryFD, 0o700) == 0 else { throw POSIXError.recoveryProbeCurrent }
            let recovery = try checkedPrivateDirectory(recoveryFD)
            recoveryIdentity = recovery.identity

            let replacement = try FileManager.default.url(
                for: .itemReplacementDirectory,
                in: .userDomainMask,
                appropriateFor: rootURL.appendingPathComponent("source.txt"),
                create: true
            )
            replacementURL = replacement
            replacementFD = Darwin.open(replacement.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard replacementFD >= 0 else { throw POSIXError.recoveryProbeCurrent }
            let replacementDirectory = try checkedPrivateDirectory(replacementFD)
            replacementIdentity = replacementDirectory.identity
            guard replacementDirectory.identity.device == root.identity.device,
                  replacementDirectory.identity != root.identity,
                  replacementDirectory.identity != recovery.identity,
                  try probeDirectoryNames(replacementFD).isEmpty else {
                throw RecoveryProbeError.invalidDirectory
            }

            let markerFD = try createOpenFileAt(rootFD, RecoveryProbeConstants.markerName)
            defer { Darwin.close(markerFD) }
            let markerObject = try checkedRegularFile(markerFD)
            markerIdentity = markerObject.identity
            markerURL = rootURL.appendingPathComponent("run-marker.json")

            let marker = RecoveryRunMarker(
                schemaVersion: RecoveryProbeConstants.schemaVersion,
                runToken: runToken,
                phase: boundary,
                workerRole: .worker,
                readerRole: .reader,
                rootPath: rootURL.path,
                replacementPath: replacement.path,
                effectiveUserID: UInt32(Darwin.geteuid()),
                rootIdentity: root.identity,
                replacementIdentity: replacementDirectory.identity,
                recoveryIdentity: recovery.identity,
                markerIdentity: markerObject.identity,
                sourceIdentity: source.identity,
                sentinelIdentity: sentinel.identity,
                baselineByteCount: RecoveryProbeConstants.baselineBytes.count,
                baselineHash: probeHash(RecoveryProbeConstants.baselineBytes),
                proposalByteCount: RecoveryProbeConstants.proposalBytes.count,
                proposalHash: probeHash(RecoveryProbeConstants.proposalBytes),
                sentinelByteCount: RecoveryProbeConstants.sentinelBytes.count,
                sentinelHash: probeHash(RecoveryProbeConstants.sentinelBytes)
            )
            try validateRunMarker(marker)
            let markerBytes = try canonicalProbeEncoding(marker)
            try writeAll(markerBytes, to: markerFD)
            guard Darwin.fsync(markerFD) == 0, Darwin.fsync(rootFD) == 0 else {
                throw POSIXError.recoveryProbeCurrent
            }
            runMarker = marker

            guard try probeDirectoryNames(rootFD) == Set([
                RecoveryProbeConstants.sourceName,
                RecoveryProbeConstants.sentinelName,
                RecoveryProbeConstants.recoveryName,
                RecoveryProbeConstants.markerName,
            ]) else { throw RecoveryProbeError.unexpectedObject }
        } catch {
            let originalError = error
            do { try cleanupSetupOnly() }
            catch { throw error }
            throw originalError
        }
    }

    deinit {
        closeParentDescriptors()
    }

    func cleanupIfNeeded() throws {
        guard !cleaned else { return }
        defer {
            if !cleaned { closeParentDescriptors() }
        }
        guard activeChildren.isEmpty else { throw RecoveryProbeError.childDidNotJoin }
        guard let marker = runMarker,
              let expectedRootIdentity = rootIdentity,
              let expectedReplacementIdentity = replacementIdentity,
              let expectedRecoveryIdentity = recoveryIdentity,
              let expectedSourceIdentity = sourceIdentity,
              let expectedSentinelIdentity = sentinelIdentity,
              let expectedMarkerIdentity = markerIdentity,
              rootFD >= 0, replacementFD >= 0 else {
            throw RecoveryProbeError.invalidDirectory
        }

        let liveRoot = try checkedPrivateDirectory(rootFD)
        let liveReplacement = try checkedPrivateDirectory(replacementFD)
        guard liveRoot.identity == expectedRootIdentity,
              liveReplacement.identity == expectedReplacementIdentity,
              marker.runToken == runToken,
              marker.phase == boundary else { throw RecoveryProbeError.unexpectedObject }
        try validateRunMarker(marker)
        guard try loadRunMarker(rootFD) == marker else { throw RecoveryProbeError.invalidRecord }

        let record: RecoveryTransactionRecord
        do {
            let recoveryFD = try openDirectoryAt(rootFD, RecoveryProbeConstants.recoveryName)
            defer { Darwin.close(recoveryFD) }
            guard try checkedPrivateDirectory(recoveryFD).identity == expectedRecoveryIdentity else {
                throw RecoveryProbeError.unexpectedObject
            }

            record = try loadTransactionRecord(recoveryFD)
            try validateRecord(
                record,
                marker: marker,
                boundary: boundary,
                progress: expectedRecordProgress(for: boundary)
            )

            let expectedRootNames = Set([
                RecoveryProbeConstants.sourceName,
                RecoveryProbeConstants.sentinelName,
                RecoveryProbeConstants.recoveryName,
                RecoveryProbeConstants.markerName,
            ])
            let expectedRecoveryNames = Set([
                RecoveryProbeConstants.baselineCopyName,
                RecoveryProbeConstants.proposalCopyName,
                RecoveryProbeConstants.recordName,
            ])
            let expectedReplacementNames: Set<Data> = boundary == .recoverySynced
                ? [] : [RecoveryProbeConstants.stageName]
            guard try probeDirectoryNames(rootFD) == expectedRootNames,
                  try probeDirectoryNames(recoveryFD) == expectedRecoveryNames,
                  try probeDirectoryNames(replacementFD) == expectedReplacementNames else {
                throw RecoveryProbeError.unexpectedObject
            }

            try validateRecoveryFiles(recoveryFD, record: record)
            try validateSentinel(rootFD, marker: marker)

            switch boundary {
            case .recoverySynced:
                try validateExactFile(
                    parentFD: rootFD,
                    name: RecoveryProbeConstants.sourceName,
                    identity: expectedSourceIdentity,
                    bytes: RecoveryProbeConstants.baselineBytes
                )
                guard try probeObjectAt(replacementFD, RecoveryProbeConstants.stageName) == nil else {
                    throw RecoveryProbeError.unexpectedObject
                }
            case .stageSynced:
                try validateExactFile(
                    parentFD: rootFD,
                    name: RecoveryProbeConstants.sourceName,
                    identity: expectedSourceIdentity,
                    bytes: RecoveryProbeConstants.baselineBytes
                )
                try validateExactFile(
                    parentFD: replacementFD,
                    name: RecoveryProbeConstants.stageName,
                    identity: try requiredStageIdentity(record),
                    bytes: RecoveryProbeConstants.proposalBytes
                )
            case .exchangeReturned, .verifiedBeforeCleanup:
                try validateExactFile(
                    parentFD: rootFD,
                    name: RecoveryProbeConstants.sourceName,
                    identity: try requiredStageIdentity(record),
                    bytes: RecoveryProbeConstants.proposalBytes
                )
                try validateExactFile(
                    parentFD: replacementFD,
                    name: RecoveryProbeConstants.stageName,
                    identity: expectedSourceIdentity,
                    bytes: RecoveryProbeConstants.baselineBytes
                )
            }

            try removeExactFile(recoveryFD, RecoveryProbeConstants.baselineCopyName, record.baselineCopyIdentity)
            try removeExactFile(recoveryFD, RecoveryProbeConstants.proposalCopyName, record.proposalCopyIdentity)
            try removeExactFile(recoveryFD, RecoveryProbeConstants.recordName, record.recordIdentity)
            guard try probeDirectoryNames(recoveryFD).isEmpty else { throw RecoveryProbeError.unexpectedObject }
        }
        guard withProbeName(RecoveryProbeConstants.recoveryName, {
            Darwin.unlinkat(rootFD, $0, AT_REMOVEDIR)
        }) == 0 else { throw POSIXError.recoveryProbeCurrent }

        let expectedLiveSourceIdentity: ProbeIdentity
        switch boundary {
        case .recoverySynced, .stageSynced:
            expectedLiveSourceIdentity = expectedSourceIdentity
        case .exchangeReturned, .verifiedBeforeCleanup:
            expectedLiveSourceIdentity = try requiredStageIdentity(record)
        }
        try removeExactFile(rootFD, RecoveryProbeConstants.sourceName, expectedLiveSourceIdentity)
        try removeExactFile(rootFD, RecoveryProbeConstants.sentinelName, expectedSentinelIdentity)
        try removeExactFile(rootFD, RecoveryProbeConstants.markerName, expectedMarkerIdentity)

        switch boundary {
        case .recoverySynced:
            guard try probeObjectAt(replacementFD, RecoveryProbeConstants.stageName) == nil else {
                throw RecoveryProbeError.unexpectedObject
            }
        case .stageSynced:
            try removeExactFile(
                replacementFD,
                RecoveryProbeConstants.stageName,
                try requiredStageIdentity(record)
            )
        case .exchangeReturned, .verifiedBeforeCleanup:
            try removeExactFile(
                replacementFD,
                RecoveryProbeConstants.stageName,
                expectedSourceIdentity
            )
        }
        guard try probeDirectoryNames(rootFD).isEmpty,
              try probeDirectoryNames(replacementFD).isEmpty else {
            throw RecoveryProbeError.unexpectedObject
        }

        let rootPathIdentity = try pathIdentity(rootURL.path, expectedKind: .directory)
        guard let replacementURL else { throw RecoveryProbeError.invalidDirectory }
        let replacementPath = replacementURL.path
        let replacementPathIdentity = try pathIdentity(replacementPath, expectedKind: .directory)
        guard rootPathIdentity == expectedRootIdentity,
              replacementPathIdentity == expectedReplacementIdentity else {
            throw RecoveryProbeError.unexpectedObject
        }

        closeParentDescriptors()
        guard Darwin.rmdir(rootURL.path) == 0,
              Darwin.rmdir(replacementPath) == 0 else {
            throw POSIXError.recoveryProbeCurrent
        }
        cleaned = true
    }

    private func cleanupSetupOnly() throws {
        defer { closeParentDescriptors() }
        if rootFD >= 0 {
            if let expectedRecovery = recoveryIdentity,
               let recovery = try probeObjectAt(rootFD, RecoveryProbeConstants.recoveryName) {
                guard recovery.identity == expectedRecovery else { throw RecoveryProbeError.unexpectedObject }
                let recoveryFD = try openDirectoryAt(rootFD, RecoveryProbeConstants.recoveryName)
                defer { Darwin.close(recoveryFD) }
                guard try probeDirectoryNames(recoveryFD).isEmpty else { throw RecoveryProbeError.unexpectedObject }
                guard withProbeName(RecoveryProbeConstants.recoveryName, {
                    Darwin.unlinkat(rootFD, $0, AT_REMOVEDIR)
                }) == 0 else { throw POSIXError.recoveryProbeCurrent }
            }
            for (name, identity) in [
                (RecoveryProbeConstants.markerName, markerIdentity),
                (RecoveryProbeConstants.sentinelName, sentinelIdentity),
                (RecoveryProbeConstants.sourceName, sourceIdentity),
            ] {
                if let identity, try probeObjectAt(rootFD, name) != nil {
                    try removeExactFile(rootFD, name, identity)
                }
            }
            guard try probeDirectoryNames(rootFD).isEmpty else { throw RecoveryProbeError.unexpectedObject }
        }
        if replacementFD >= 0 {
            guard try probeDirectoryNames(replacementFD).isEmpty else { throw RecoveryProbeError.unexpectedObject }
        }
        if replacementFD >= 0 { Darwin.close(replacementFD); replacementFD = -1 }
        if let replacementURL, let replacementIdentity {
            guard try pathIdentity(replacementURL.path, expectedKind: .directory) == replacementIdentity,
                  Darwin.rmdir(replacementURL.path) == 0 else {
                throw RecoveryProbeError.unexpectedObject
            }
        }
        if rootFD >= 0 { Darwin.close(rootFD); rootFD = -1 }
        if let rootIdentity {
            guard try pathIdentity(rootURL.path, expectedKind: .directory) == rootIdentity,
                  Darwin.rmdir(rootURL.path) == 0 else {
                throw RecoveryProbeError.unexpectedObject
            }
        }
        cleaned = true
    }

    private func closeParentDescriptors() {
        if rootFD >= 0 {
            Darwin.close(rootFD)
            rootFD = -1
        }
        if replacementFD >= 0 {
            Darwin.close(replacementFD)
            replacementFD = -1
        }
    }

    func noteChildLaunched(_ process: Process) -> Bool {
        let pid = process.processIdentifier
        guard pid > 0, activeChildren[pid] == nil else { return false }
        activeChildren[pid] = process
        return true
    }

    func noteChildJoined(_ process: Process) -> Bool {
        let pid = process.processIdentifier
        guard let retained = activeChildren[pid], retained === process else { return false }
        activeChildren.removeValue(forKey: pid)
        return true
    }
}

private final class RecoveryProbeChildFixture {
    private let selection: RecoveryProbeSelection
    private let marker: RecoveryRunMarker
    private let rootURL: URL
    private let rootFD: Int32
    private let replacementFD: Int32
    private let recoveryFD: Int32

    init(selection: RecoveryProbeSelection) throws {
        self.selection = selection

        let markerFD = Darwin.open(
            selection.markerURL.path,
            O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        )
        guard markerFD >= 0 else { throw POSIXError.recoveryProbeCurrent }
        defer { Darwin.close(markerFD) }
        let markerObject = try checkedRegularFile(markerFD)
        let markerBytes = try readBounded(markerFD, maximum: RecoveryProbeConstants.maximumRecordBytes)
        let decoded: RecoveryRunMarker = try canonicalProbeDecoding(markerBytes)
        try validateRunMarker(decoded)

        guard decoded.schemaVersion == RecoveryProbeConstants.schemaVersion,
              decoded.runToken == selection.runToken,
              decoded.phase == selection.phase,
              decoded.workerRole == .worker,
              decoded.readerRole == .reader,
              decoded.effectiveUserID == UInt32(Darwin.geteuid()),
              markerObject.identity == decoded.markerIdentity,
              decoded.baselineByteCount == RecoveryProbeConstants.baselineBytes.count,
              decoded.baselineHash == probeHash(RecoveryProbeConstants.baselineBytes),
              decoded.proposalByteCount == RecoveryProbeConstants.proposalBytes.count,
              decoded.proposalHash == probeHash(RecoveryProbeConstants.proposalBytes),
              decoded.sentinelByteCount == RecoveryProbeConstants.sentinelBytes.count,
              decoded.sentinelHash == probeHash(RecoveryProbeConstants.sentinelBytes) else {
            throw RecoveryProbeError.invalidRecord
        }

        let expectedRole = selection.role == .worker ? decoded.workerRole : decoded.readerRole
        guard expectedRole == selection.role,
              selection.markerURL.lastPathComponent.data(using: .utf8) == RecoveryProbeConstants.markerName,
              selection.markerURL.deletingLastPathComponent().path == decoded.rootPath,
              selection.markerURL.path == URL(fileURLWithPath: decoded.rootPath)
                .appendingPathComponent("run-marker.json").path else {
            throw RecoveryProbeError.invalidSelection
        }

        let openedRoot = Darwin.open(decoded.rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard openedRoot >= 0 else { throw POSIXError.recoveryProbeCurrent }
        var openedReplacement: Int32 = -1
        var openedRecovery: Int32 = -1
        do {
            openedReplacement = Darwin.open(
                decoded.replacementPath,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            guard openedReplacement >= 0 else { throw POSIXError.recoveryProbeCurrent }
            openedRecovery = try openDirectoryAt(openedRoot, RecoveryProbeConstants.recoveryName)

            let root = try checkedPrivateDirectory(openedRoot)
            let replacement = try checkedPrivateDirectory(openedReplacement)
            let recovery = try checkedPrivateDirectory(openedRecovery)
            guard root.identity == decoded.rootIdentity,
                  replacement.identity == decoded.replacementIdentity,
                  recovery.identity == decoded.recoveryIdentity,
                  root.identity.device == replacement.identity.device,
                  root.identity.device == recovery.identity.device,
                  try requiredProbeObject(openedRoot, RecoveryProbeConstants.recoveryName).identity == recovery.identity,
                  try requiredProbeObject(openedRoot, RecoveryProbeConstants.markerName).identity == markerObject.identity else {
                throw RecoveryProbeError.invalidDirectory
            }
            try requireLocalAPFS(URL(fileURLWithPath: decoded.rootPath, isDirectory: true))
            try validateSentinel(openedRoot, marker: decoded)
        } catch {
            if openedRecovery >= 0 { Darwin.close(openedRecovery) }
            if openedReplacement >= 0 { Darwin.close(openedReplacement) }
            Darwin.close(openedRoot)
            throw error
        }

        marker = decoded
        rootURL = URL(fileURLWithPath: decoded.rootPath, isDirectory: true)
        rootFD = openedRoot
        replacementFD = openedReplacement
        recoveryFD = openedRecovery
    }

    deinit {
        Darwin.close(recoveryFD)
        Darwin.close(replacementFD)
        Darwin.close(rootFD)
    }

    func runWorkerAndExit() throws {
        guard try probeDirectoryNames(recoveryFD).isEmpty,
              try probeDirectoryNames(replacementFD).isEmpty,
              try probeDirectoryNames(rootFD) == Set([
                RecoveryProbeConstants.sourceName,
                RecoveryProbeConstants.sentinelName,
                RecoveryProbeConstants.recoveryName,
                RecoveryProbeConstants.markerName,
              ]) else { throw RecoveryProbeError.unexpectedObject }

        let baseline = try openAndReadExactFile(
            parentFD: rootFD,
            name: RecoveryProbeConstants.sourceName,
            expectedIdentity: marker.sourceIdentity,
            expectedBytes: RecoveryProbeConstants.baselineBytes
        )
        guard baseline.bytes.count <= RecoveryProbeConstants.maximumPayloadBytes else {
            throw RecoveryProbeError.invalidFile
        }

        let baselineCopy = try createSyncedFile(
            parentFD: recoveryFD,
            name: RecoveryProbeConstants.baselineCopyName,
            bytes: baseline.bytes
        )
        let proposalCopy = try createSyncedFile(
            parentFD: recoveryFD,
            name: RecoveryProbeConstants.proposalCopyName,
            bytes: RecoveryProbeConstants.proposalBytes
        )
        let recordFD = try createOpenFileAt(recoveryFD, RecoveryProbeConstants.recordName)
        defer { Darwin.close(recordFD) }
        let recordObject = try checkedRegularFile(recordFD)

        var record = RecoveryTransactionRecord(
            schemaVersion: RecoveryProbeConstants.schemaVersion,
            runToken: marker.runToken,
            targetBoundary: selection.phase,
            baselineByteCount: baseline.bytes.count,
            baselineHash: probeHash(baseline.bytes),
            proposalByteCount: RecoveryProbeConstants.proposalBytes.count,
            proposalHash: probeHash(RecoveryProbeConstants.proposalBytes),
            originalSourceIdentity: baseline.observation.identity,
            baselineCopyIdentity: baselineCopy.identity,
            proposalCopyIdentity: proposalCopy.identity,
            recordIdentity: recordObject.identity,
            preparedStageIdentity: nil,
            mutationRisk: .mutationMayFollowOrHaveOccurred,
            verificationState: .notPersisted,
            syncEvidence: RecoverySyncEvidence(
                baselineCopyFile: true,
                proposalCopyFile: true,
                recordFile: true,
                recoveryDirectory: true,
                stageFile: false,
                stageDirectory: false
            )
        )
        try rewriteAndSyncRecord(record, descriptor: recordFD)
        guard Darwin.fsync(recoveryFD) == 0 else { throw POSIXError.recoveryProbeCurrent }
        try validateRecord(
            record,
            marker: marker,
            boundary: selection.phase,
            progress: .recoverySynced
        )
        try validateRecoveryFiles(recoveryFD, record: record)

        if selection.phase == .recoverySynced { Darwin._exit(RecoveryProbeConstants.intentionalExitStatus) }

        let stage = try createSyncedFile(
            parentFD: replacementFD,
            name: RecoveryProbeConstants.stageName,
            bytes: RecoveryProbeConstants.proposalBytes
        )
        guard Darwin.fsync(replacementFD) == 0 else { throw POSIXError.recoveryProbeCurrent }
        record = RecoveryTransactionRecord(
            schemaVersion: record.schemaVersion,
            runToken: record.runToken,
            targetBoundary: record.targetBoundary,
            baselineByteCount: record.baselineByteCount,
            baselineHash: record.baselineHash,
            proposalByteCount: record.proposalByteCount,
            proposalHash: record.proposalHash,
            originalSourceIdentity: record.originalSourceIdentity,
            baselineCopyIdentity: record.baselineCopyIdentity,
            proposalCopyIdentity: record.proposalCopyIdentity,
            recordIdentity: record.recordIdentity,
            preparedStageIdentity: stage.identity,
            mutationRisk: record.mutationRisk,
            verificationState: record.verificationState,
            syncEvidence: RecoverySyncEvidence(
                baselineCopyFile: true,
                proposalCopyFile: true,
                recordFile: true,
                recoveryDirectory: true,
                stageFile: true,
                stageDirectory: true
            )
        )
        try rewriteAndSyncRecord(record, descriptor: recordFD)
        guard Darwin.fsync(recoveryFD) == 0 else { throw POSIXError.recoveryProbeCurrent }
        try validateRecord(
            record,
            marker: marker,
            boundary: selection.phase,
            progress: .stageSynced
        )

        if selection.phase == .stageSynced { Darwin._exit(RecoveryProbeConstants.intentionalExitStatus) }

        try coordinatedExchange(preparedStageIdentity: stage.identity)
        if selection.phase == .exchangeReturned { Darwin._exit(RecoveryProbeConstants.intentionalExitStatus) }

        try validateExactFile(
            parentFD: rootFD,
            name: RecoveryProbeConstants.sourceName,
            identity: stage.identity,
            bytes: RecoveryProbeConstants.proposalBytes
        )
        try validateExactFile(
            parentFD: replacementFD,
            name: RecoveryProbeConstants.stageName,
            identity: marker.sourceIdentity,
            bytes: RecoveryProbeConstants.baselineBytes
        )
        try validateSentinel(rootFD, marker: marker)
        guard selection.phase == .verifiedBeforeCleanup else {
            throw RecoveryProbeError.invalidSelection
        }
        Darwin._exit(RecoveryProbeConstants.intentionalExitStatus)
    }

    func verifyFreshReadback() throws {
        let record = try loadTransactionRecord(recoveryFD)
        try validateRecord(
            record,
            marker: marker,
            boundary: selection.phase,
            progress: expectedRecordProgress(for: selection.phase)
        )
        try validateRecoveryFiles(recoveryFD, record: record)
        try validateSentinel(rootFD, marker: marker)

        guard try probeDirectoryNames(rootFD) == Set([
            RecoveryProbeConstants.sourceName,
            RecoveryProbeConstants.sentinelName,
            RecoveryProbeConstants.recoveryName,
            RecoveryProbeConstants.markerName,
        ]), try probeDirectoryNames(recoveryFD) == Set([
            RecoveryProbeConstants.baselineCopyName,
            RecoveryProbeConstants.proposalCopyName,
            RecoveryProbeConstants.recordName,
        ]) else { throw RecoveryProbeError.unexpectedObject }

        switch selection.phase {
        case .recoverySynced:
            guard record.preparedStageIdentity == nil,
                  try probeDirectoryNames(replacementFD).isEmpty else {
                throw RecoveryProbeError.unexpectedObject
            }
            try validateExactFile(
                parentFD: rootFD,
                name: RecoveryProbeConstants.sourceName,
                identity: marker.sourceIdentity,
                bytes: RecoveryProbeConstants.baselineBytes
            )
        case .stageSynced:
            guard try probeDirectoryNames(replacementFD) == Set([RecoveryProbeConstants.stageName]) else {
                throw RecoveryProbeError.unexpectedObject
            }
            try validateExactFile(
                parentFD: rootFD,
                name: RecoveryProbeConstants.sourceName,
                identity: marker.sourceIdentity,
                bytes: RecoveryProbeConstants.baselineBytes
            )
            try validateExactFile(
                parentFD: replacementFD,
                name: RecoveryProbeConstants.stageName,
                identity: try requiredStageIdentity(record),
                bytes: RecoveryProbeConstants.proposalBytes
            )
        case .exchangeReturned, .verifiedBeforeCleanup:
            guard try probeDirectoryNames(replacementFD) == Set([RecoveryProbeConstants.stageName]) else {
                throw RecoveryProbeError.unexpectedObject
            }
            try validateExactFile(
                parentFD: rootFD,
                name: RecoveryProbeConstants.sourceName,
                identity: try requiredStageIdentity(record),
                bytes: RecoveryProbeConstants.proposalBytes
            )
            try validateExactFile(
                parentFD: replacementFD,
                name: RecoveryProbeConstants.stageName,
                identity: marker.sourceIdentity,
                bytes: RecoveryProbeConstants.baselineBytes
            )
        }
    }

    private func coordinatedExchange(preparedStageIdentity: ProbeIdentity) throws {
        let sourceURL = rootURL.appendingPathComponent("source.txt")
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinatorError: NSError?
        var result: Result<Void, Error>?
        coordinator.coordinate(writingItemAt: sourceURL, options: [], error: &coordinatorError) { accessorURL in
            result = Result {
                guard accessorURL.lastPathComponent.data(using: .utf8) == RecoveryProbeConstants.sourceName else {
                    throw RecoveryProbeError.accessorTargetChanged
                }
                let accessorParent = Darwin.open(
                    accessorURL.deletingLastPathComponent().path,
                    O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
                )
                guard accessorParent >= 0 else { throw POSIXError.recoveryProbeCurrent }
                defer { Darwin.close(accessorParent) }
                guard try checkedPrivateDirectory(accessorParent).identity == marker.rootIdentity else {
                    throw RecoveryProbeError.accessorTargetChanged
                }

                let source = try openAndReadExactFile(
                    parentFD: accessorParent,
                    name: RecoveryProbeConstants.sourceName,
                    expectedIdentity: marker.sourceIdentity,
                    expectedBytes: RecoveryProbeConstants.baselineBytes
                )
                let stage = try openAndReadExactFile(
                    parentFD: replacementFD,
                    name: RecoveryProbeConstants.stageName,
                    expectedIdentity: preparedStageIdentity,
                    expectedBytes: RecoveryProbeConstants.proposalBytes
                )
                guard try requiredProbeObject(accessorParent, RecoveryProbeConstants.sourceName).identity == source.observation.identity,
                      try requiredProbeObject(replacementFD, RecoveryProbeConstants.stageName).identity == stage.observation.identity else {
                    throw RecoveryProbeError.sourceChanged
                }

                let returned = withTwoProbeNames(
                    RecoveryProbeConstants.sourceName,
                    RecoveryProbeConstants.stageName
                ) { sourceName, stageName in
                    Darwin.renameatx_np(
                        accessorParent,
                        sourceName,
                        replacementFD,
                        stageName,
                        RecoveryProbeConstants.swapFlags
                    )
                }
                guard returned == 0 else { throw POSIXError.recoveryProbeCurrent }
            }
        }
        if let coordinatorError { throw coordinatorError }
        guard let result else { throw RecoveryProbeError.accessorNotInvoked }
        try result.get()
    }
}

private func canonicalProbeEncoding<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(value)
    guard data.count <= RecoveryProbeConstants.maximumRecordBytes else {
        throw RecoveryProbeError.invalidRecord
    }
    return data
}

private func canonicalProbeDecoding<T: Codable & Equatable>(_ data: Data) throws -> T {
    guard data.count <= RecoveryProbeConstants.maximumRecordBytes else {
        throw RecoveryProbeError.invalidRecord
    }
    let value = try JSONDecoder().decode(T.self, from: data)
    guard try canonicalProbeEncoding(value) == data else { throw RecoveryProbeError.invalidRecord }
    return value
}

private func validateRunMarker(_ marker: RecoveryRunMarker) throws {
    guard marker.schemaVersion == RecoveryProbeConstants.schemaVersion,
          UUID(uuidString: marker.runToken)?.uuidString.lowercased() == marker.runToken,
          marker.workerRole == .worker,
          marker.readerRole == .reader,
          !marker.rootPath.isEmpty,
          !marker.replacementPath.isEmpty,
          marker.rootPath.utf8.count < Int(PATH_MAX),
          marker.replacementPath.utf8.count < Int(PATH_MAX),
          marker.rootPath != marker.replacementPath,
          marker.effectiveUserID == UInt32(Darwin.geteuid()),
          marker.baselineByteCount == RecoveryProbeConstants.baselineBytes.count,
          marker.baselineHash == probeHash(RecoveryProbeConstants.baselineBytes),
          marker.proposalByteCount == RecoveryProbeConstants.proposalBytes.count,
          marker.proposalHash == probeHash(RecoveryProbeConstants.proposalBytes),
          marker.sentinelByteCount == RecoveryProbeConstants.sentinelBytes.count,
          marker.sentinelHash == probeHash(RecoveryProbeConstants.sentinelBytes) else {
        throw RecoveryProbeError.invalidRecord
    }
    let identities = [
        marker.rootIdentity,
        marker.replacementIdentity,
        marker.recoveryIdentity,
        marker.markerIdentity,
        marker.sourceIdentity,
        marker.sentinelIdentity,
    ]
    guard Set(identities).count == identities.count,
          identities.allSatisfy({ $0.device == marker.rootIdentity.device }) else {
        throw RecoveryProbeError.invalidRecord
    }
}

private func loadRunMarker(_ rootFD: Int32) throws -> RecoveryRunMarker {
    let descriptor = withProbeName(RecoveryProbeConstants.markerName) {
        Darwin.openat(rootFD, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    }
    guard descriptor >= 0 else { throw POSIXError.recoveryProbeCurrent }
    defer { Darwin.close(descriptor) }
    let observation = try checkedRegularFile(descriptor)
    let bytes = try readBounded(descriptor, maximum: RecoveryProbeConstants.maximumRecordBytes)
    let marker: RecoveryRunMarker = try canonicalProbeDecoding(bytes)
    try validateRunMarker(marker)
    guard observation.identity == marker.markerIdentity,
          try requiredProbeObject(rootFD, RecoveryProbeConstants.markerName).identity == observation.identity else {
        throw RecoveryProbeError.invalidRecord
    }
    return marker
}

private func validateRecord(
    _ record: RecoveryTransactionRecord,
    marker: RecoveryRunMarker,
    boundary: RecoveryBoundary,
    progress: RecoveryRecordProgress
) throws {
    guard record.schemaVersion == RecoveryProbeConstants.schemaVersion,
          record.runToken == marker.runToken,
          record.targetBoundary == boundary,
          record.baselineByteCount == marker.baselineByteCount,
          record.baselineHash == marker.baselineHash,
          record.proposalByteCount == marker.proposalByteCount,
          record.proposalHash == marker.proposalHash,
          record.originalSourceIdentity == marker.sourceIdentity,
          record.mutationRisk == .mutationMayFollowOrHaveOccurred,
          record.verificationState == .notPersisted,
          record.syncEvidence.baselineCopyFile,
          record.syncEvidence.proposalCopyFile,
          record.syncEvidence.recordFile,
          record.syncEvidence.recoveryDirectory else {
        throw RecoveryProbeError.invalidRecord
    }

    let alwaysDistinct = [
        record.originalSourceIdentity,
        record.baselineCopyIdentity,
        record.proposalCopyIdentity,
        record.recordIdentity,
    ]
    let parentOwned = Set([
        marker.rootIdentity,
        marker.replacementIdentity,
        marker.recoveryIdentity,
        marker.markerIdentity,
        marker.sentinelIdentity,
    ])
    guard Set(alwaysDistinct).count == alwaysDistinct.count,
          alwaysDistinct.allSatisfy({ $0.device == marker.rootIdentity.device }),
          parentOwned.isDisjoint(with: Set(alwaysDistinct)) else {
        throw RecoveryProbeError.invalidRecord
    }

    switch progress {
    case .recoverySynced:
        guard record.preparedStageIdentity == nil,
              !record.syncEvidence.stageFile,
              !record.syncEvidence.stageDirectory else {
            throw RecoveryProbeError.invalidRecord
        }
    case .stageSynced:
        guard let stage = record.preparedStageIdentity,
              stage.device == marker.rootIdentity.device,
              !alwaysDistinct.contains(stage),
              !parentOwned.contains(stage),
              record.syncEvidence.stageFile,
              record.syncEvidence.stageDirectory else {
            throw RecoveryProbeError.invalidRecord
        }
    }
}

private func expectedRecordProgress(for boundary: RecoveryBoundary) -> RecoveryRecordProgress {
    boundary == .recoverySynced ? .recoverySynced : .stageSynced
}

private func loadTransactionRecord(_ recoveryFD: Int32) throws -> RecoveryTransactionRecord {
    let descriptor = withProbeName(RecoveryProbeConstants.recordName) {
        Darwin.openat(recoveryFD, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    }
    guard descriptor >= 0 else { throw POSIXError.recoveryProbeCurrent }
    defer { Darwin.close(descriptor) }
    let observation = try checkedRegularFile(descriptor)
    let data = try readBounded(descriptor, maximum: RecoveryProbeConstants.maximumRecordBytes)
    let record: RecoveryTransactionRecord = try canonicalProbeDecoding(data)
    guard record.recordIdentity == observation.identity,
          try requiredProbeObject(recoveryFD, RecoveryProbeConstants.recordName).identity == observation.identity else {
        throw RecoveryProbeError.invalidRecord
    }
    return record
}

private func rewriteAndSyncRecord(_ record: RecoveryTransactionRecord, descriptor: Int32) throws {
    // S0d observes only the durable boundary after this bounded in-place rewrite.
    // It does not claim a process-exit-safe record migration primitive.
    let before = try checkedRegularFile(descriptor)
    guard before.identity == record.recordIdentity,
          Darwin.ftruncate(descriptor, 0) == 0,
          Darwin.lseek(descriptor, 0, SEEK_SET) == 0 else {
        throw POSIXError.recoveryProbeCurrent
    }
    try writeAll(try canonicalProbeEncoding(record), to: descriptor)
    guard Darwin.fsync(descriptor) == 0,
          try checkedRegularFile(descriptor).identity == record.recordIdentity else {
        throw POSIXError.recoveryProbeCurrent
    }
}

private func validateRecoveryFiles(_ recoveryFD: Int32, record: RecoveryTransactionRecord) throws {
    try validateExactFile(
        parentFD: recoveryFD,
        name: RecoveryProbeConstants.baselineCopyName,
        identity: record.baselineCopyIdentity,
        bytes: RecoveryProbeConstants.baselineBytes
    )
    try validateExactFile(
        parentFD: recoveryFD,
        name: RecoveryProbeConstants.proposalCopyName,
        identity: record.proposalCopyIdentity,
        bytes: RecoveryProbeConstants.proposalBytes
    )
    let recordObject = try requiredProbeObject(recoveryFD, RecoveryProbeConstants.recordName)
    guard recordObject.kind == .regular,
          recordObject.identity == record.recordIdentity,
          recordObject.linkCount == 1,
          recordObject.owner == Darwin.geteuid(),
          recordObject.permissions == 0o600,
          recordObject.byteCount <= Int64(RecoveryProbeConstants.maximumRecordBytes) else {
        throw RecoveryProbeError.invalidRecord
    }
}

private func validateSentinel(_ rootFD: Int32, marker: RecoveryRunMarker) throws {
    guard marker.sentinelHash == probeHash(RecoveryProbeConstants.sentinelBytes),
          marker.sentinelByteCount == RecoveryProbeConstants.sentinelBytes.count else {
        throw RecoveryProbeError.invalidRecord
    }
    try validateExactFile(
        parentFD: rootFD,
        name: RecoveryProbeConstants.sentinelName,
        identity: marker.sentinelIdentity,
        bytes: RecoveryProbeConstants.sentinelBytes
    )
}

private func requiredStageIdentity(_ record: RecoveryTransactionRecord) throws -> ProbeIdentity {
    guard let identity = record.preparedStageIdentity else { throw RecoveryProbeError.invalidRecord }
    return identity
}

private func probeHash(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func validateProbeName(_ name: Data) throws {
    guard !name.isEmpty,
          name.count <= Int(NAME_MAX),
          name != Data(".".utf8),
          name != Data("..".utf8),
          !name.contains(0),
          !name.contains(UInt8(ascii: "/")) else {
        throw RecoveryProbeError.invalidName
    }
}

private func withProbeName<T>(
    _ name: Data,
    _ body: (UnsafePointer<CChar>) throws -> T
) rethrows -> T {
    var bytes = name.map { CChar(bitPattern: $0) }
    bytes.append(0)
    return try bytes.withUnsafeBufferPointer { buffer in
        try body(buffer.baseAddress!)
    }
}

private func withTwoProbeNames<T>(
    _ first: Data,
    _ second: Data,
    _ body: (UnsafePointer<CChar>, UnsafePointer<CChar>) throws -> T
) rethrows -> T {
    try withProbeName(first) { firstName in
        try withProbeName(second) { secondName in
            try body(firstName, secondName)
        }
    }
}

private func probeObservation(_ status: Darwin.stat) -> ProbeObservation {
    let fileType = status.st_mode & S_IFMT
    let kind: ProbeKind
    switch fileType {
    case S_IFREG: kind = .regular
    case S_IFDIR: kind = .directory
    case S_IFLNK: kind = .symlink
    default: kind = .other
    }
    return ProbeObservation(
        identity: ProbeIdentity(device: UInt64(status.st_dev), inode: UInt64(status.st_ino)),
        kind: kind,
        permissions: status.st_mode & 0o7777,
        owner: status.st_uid,
        linkCount: UInt64(status.st_nlink),
        byteCount: Int64(status.st_size)
    )
}

private func probeFDObservation(_ descriptor: Int32) throws -> ProbeObservation {
    var status = Darwin.stat()
    guard Darwin.fstat(descriptor, &status) == 0 else { throw POSIXError.recoveryProbeCurrent }
    return probeObservation(status)
}

private func checkedPrivateDirectory(_ descriptor: Int32) throws -> ProbeObservation {
    let observation = try probeFDObservation(descriptor)
    guard observation.kind == .directory,
          observation.owner == Darwin.geteuid(),
          observation.permissions == 0o700 else {
        throw RecoveryProbeError.invalidDirectory
    }
    return observation
}

private func checkedRegularFile(_ descriptor: Int32) throws -> ProbeObservation {
    let observation = try probeFDObservation(descriptor)
    guard observation.kind == .regular,
          observation.owner == Darwin.geteuid(),
          observation.permissions == 0o600,
          observation.linkCount == 1,
          observation.byteCount >= 0,
          observation.byteCount <= Int64(RecoveryProbeConstants.maximumPayloadBytes) else {
        throw RecoveryProbeError.invalidFile
    }
    return observation
}

private func probeObjectAt(_ parentFD: Int32, _ name: Data) throws -> ProbeObservation? {
    try validateProbeName(name)
    var status = Darwin.stat()
    let result = withProbeName(name) {
        Darwin.fstatat(parentFD, $0, &status, AT_SYMLINK_NOFOLLOW)
    }
    if result == -1, errno == ENOENT { return nil }
    guard result == 0 else { throw POSIXError.recoveryProbeCurrent }
    return probeObservation(status)
}

private func requiredProbeObject(_ parentFD: Int32, _ name: Data) throws -> ProbeObservation {
    guard let observation = try probeObjectAt(parentFD, name) else {
        throw RecoveryProbeError.missingObject
    }
    return observation
}

private func pathIdentity(_ path: String, expectedKind: ProbeKind) throws -> ProbeIdentity {
    var status = Darwin.stat()
    guard Darwin.lstat(path, &status) == 0 else { throw POSIXError.recoveryProbeCurrent }
    let observation = probeObservation(status)
    guard observation.kind == expectedKind else { throw RecoveryProbeError.unexpectedObject }
    return observation.identity
}

private func openDirectoryAt(_ parentFD: Int32, _ name: Data) throws -> Int32 {
    try validateProbeName(name)
    let descriptor = withProbeName(name) {
        Darwin.openat(parentFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    }
    guard descriptor >= 0 else { throw POSIXError.recoveryProbeCurrent }
    return descriptor
}

private func createOpenFileAt(_ parentFD: Int32, _ name: Data) throws -> Int32 {
    try validateProbeName(name)
    let descriptor = withProbeName(name) {
        Darwin.openat(
            parentFD,
            $0,
            O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
    }
    guard descriptor >= 0 else { throw POSIXError.recoveryProbeCurrent }
    do {
        guard Darwin.fchmod(descriptor, 0o600) == 0 else { throw POSIXError.recoveryProbeCurrent }
        _ = try checkedRegularFile(descriptor)
        return descriptor
    } catch {
        let createdIdentity = try? probeFDObservation(descriptor).identity
        Darwin.close(descriptor)
        if let createdIdentity,
           (try? probeObjectAt(parentFD, name)?.identity) == createdIdentity {
            _ = withProbeName(name) { Darwin.unlinkat(parentFD, $0, 0) }
        }
        throw error
    }
}

private func createSyncedFile(parentFD: Int32, name: Data, bytes: Data) throws -> ProbeObservation {
    guard bytes.count <= RecoveryProbeConstants.maximumPayloadBytes else {
        throw RecoveryProbeError.invalidFile
    }
    let descriptor = try createOpenFileAt(parentFD, name)
    var createdIdentity: ProbeIdentity?
    do {
        let created = try checkedRegularFile(descriptor)
        createdIdentity = created.identity
        try writeAll(bytes, to: descriptor)
        guard Darwin.fsync(descriptor) == 0 else { throw POSIXError.recoveryProbeCurrent }
        let final = try checkedRegularFile(descriptor)
        guard final.identity == created.identity,
              final.byteCount == Int64(bytes.count),
              try requiredProbeObject(parentFD, name).identity == final.identity else {
            throw RecoveryProbeError.sourceChanged
        }
        Darwin.close(descriptor)
        return final
    } catch {
        if createdIdentity == nil { createdIdentity = try? probeFDObservation(descriptor).identity }
        Darwin.close(descriptor)
        if let createdIdentity,
           (try? probeObjectAt(parentFD, name)?.identity) == createdIdentity {
            _ = withProbeName(name) { Darwin.unlinkat(parentFD, $0, 0) }
        }
        throw error
    }
}

private func writeAll(_ bytes: Data, to descriptor: Int32) throws {
    try bytes.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            let written = Darwin.write(
                descriptor,
                raw.baseAddress!.advanced(by: offset),
                raw.count - offset
            )
            if written == -1, errno == EINTR { continue }
            guard written > 0 else { throw POSIXError.recoveryProbeCurrent }
            offset += written
        }
    }
}

private func readBounded(_ descriptor: Int32, maximum: Int) throws -> Data {
    guard maximum >= 0, Darwin.lseek(descriptor, 0, SEEK_SET) == 0 else {
        throw POSIXError.recoveryProbeCurrent
    }
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 16_384)
    while true {
        let count = buffer.withUnsafeMutableBytes { raw in
            Darwin.read(descriptor, raw.baseAddress, raw.count)
        }
        if count == -1, errno == EINTR { continue }
        guard count >= 0 else { throw POSIXError.recoveryProbeCurrent }
        if count == 0 { return result }
        guard result.count <= maximum - count else { throw RecoveryProbeError.invalidFile }
        result.append(contentsOf: buffer.prefix(count))
    }
}

private func openAndReadExactFile(
    parentFD: Int32,
    name: Data,
    expectedIdentity: ProbeIdentity,
    expectedBytes: Data
) throws -> (observation: ProbeObservation, bytes: Data) {
    try validateProbeName(name)
    let descriptor = withProbeName(name) {
        Darwin.openat(parentFD, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    }
    guard descriptor >= 0 else { throw POSIXError.recoveryProbeCurrent }
    defer { Darwin.close(descriptor) }
    let observation = try checkedRegularFile(descriptor)
    guard observation.identity == expectedIdentity,
          try requiredProbeObject(parentFD, name).identity == observation.identity else {
        throw RecoveryProbeError.sourceChanged
    }
    let bytes = try readBounded(descriptor, maximum: RecoveryProbeConstants.maximumPayloadBytes)
    guard bytes == expectedBytes,
          bytes.count <= RecoveryProbeConstants.maximumPayloadBytes,
          try probeFDObservation(descriptor).identity == observation.identity,
          try requiredProbeObject(parentFD, name).identity == observation.identity else {
        throw RecoveryProbeError.sourceChanged
    }
    return (observation, bytes)
}

private func validateExactFile(
    parentFD: Int32,
    name: Data,
    identity: ProbeIdentity,
    bytes: Data
) throws {
    _ = try openAndReadExactFile(
        parentFD: parentFD,
        name: name,
        expectedIdentity: identity,
        expectedBytes: bytes
    )
}

private func removeExactFile(_ parentFD: Int32, _ name: Data, _ identity: ProbeIdentity) throws {
    let object = try requiredProbeObject(parentFD, name)
    guard object.kind == .regular,
          object.identity == identity,
          object.owner == Darwin.geteuid(),
          object.permissions == 0o600,
          object.linkCount == 1 else {
        throw RecoveryProbeError.unexpectedObject
    }
    guard withProbeName(name, { Darwin.unlinkat(parentFD, $0, 0) }) == 0 else {
        throw POSIXError.recoveryProbeCurrent
    }
}

private func probeDirectoryNames(_ descriptor: Int32) throws -> Set<Data> {
    let duplicate = Darwin.dup(descriptor)
    guard duplicate >= 0, let directory = Darwin.fdopendir(duplicate) else {
        if duplicate >= 0 { Darwin.close(duplicate) }
        throw POSIXError.recoveryProbeCurrent
    }
    defer { Darwin.closedir(directory) }
    Darwin.rewinddir(directory)
    var names: Set<Data> = []
    while true {
        errno = 0
        guard let entry = Darwin.readdir(directory) else {
            guard errno == 0 else { throw POSIXError.recoveryProbeCurrent }
            break
        }
        let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
            pointer.withMemoryRebound(to: UInt8.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                Data(bytes: $0, count: Int(entry.pointee.d_namlen))
            }
        }
        if name != Data(".".utf8), name != Data("..".utf8) {
            guard names.count < RecoveryProbeConstants.maximumDirectoryEntries else {
                throw RecoveryProbeError.unexpectedObject
            }
            names.insert(name)
        }
    }
    return names
}

private func requireLocalAPFS(_ url: URL) throws {
    let values = try url.resourceValues(forKeys: [.volumeIsLocalKey, .volumeLocalizedFormatDescriptionKey])
    guard values.volumeIsLocal == true,
          values.volumeLocalizedFormatDescription?.lowercased().contains("apfs") == true else {
        throw RecoveryProbeError.unsupportedVolume
    }
}

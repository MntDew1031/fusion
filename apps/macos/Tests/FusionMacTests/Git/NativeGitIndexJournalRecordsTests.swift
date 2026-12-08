import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeGitIndexJournalRecordsTests: XCTestCase {
    typealias R = NativeGitIndexJournalRecord
    typealias C = NativeGitIndexJournalCodec
    typealias G = NativeGitIndexJournalGraph
    private let operation = UUID(), generation = UUID(), profile = UUID(), project = UUID()

    func testActualDescriptorIdentityEncodingMatchesRecordContract() throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-journal-identity-" + UUID().uuidString)
        let git = root.appendingPathComponent(".git"), index = git.appendingPathComponent("index")
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data(repeating: 1, count: 32); try bytes.write(to: index)
        let rootFD = open(root.path, O_RDONLY | O_DIRECTORY), gitFD = open(git.path, O_RDONLY | O_DIRECTORY)
        let fileFD = open(index.path, O_RDONLY)
        defer { _ = close(fileFD); _ = close(gitFD); _ = close(rootFD) }
        let value = intent(root: try ProjectDescriptorIdentity.read(rootFD).fileIdentity.bytes,
            git: try ProjectDescriptorIdentity.read(gitFD).fileIdentity.bytes,
            original: .init(identity: try ProjectDescriptorIdentity.read(fileFD).fileIdentity.bytes,
                payload: .init(byteCount: bytes.count, sha256: C.digest(bytes))))
        XCTAssertEqual(try C.decode(C.encode(.intent(value))), .intent(value))
    }

    func testCanonicalRecordRoundTripIncludingSlicedWireAndRawPath() throws {
        let raw = Data("dir/\u{feff}e\u{301},\t\n-file".utf8)
        let value = intent(path: raw), wire = try C.encode(.intent(value))
        XCTAssertEqual(try C.decode(wire), .intent(value))
        var prefix = Data([9,8,7]); prefix.append(wire)
        XCTAssertEqual(try C.decode(prefix.dropFirst(3)), .intent(value))
        XCTAssertEqual(try C.encode(C.decode(wire)), wire)
        XCTAssertLessThan(wire.count, C.maximumRecordBytes)
    }
    func testPreparedRecordAlwaysMeansUnknownUntilLinkedTerminalEvidence() throws {
        let graph = try preparedGraph()
        XCTAssertEqual(try G.inspect(records: ["intent.bin": graph["intent.bin"]!]).state, .allocated)
        XCTAssertEqual(try G.inspect(records: graph).state, .preparedUnknown)
        // Repository bytes are intentionally not accepted by inspect(): current
        // old/candidate bytes cannot resolve whether an earlier rename happened.
        for synced in [false, true] {
            var records = graph
            records["committed.bin"] = try C.encode(.committed(.init(operationID: operation,
                preparedSHA256: C.digest(graph["prepared.bin"]!), installedIdentity: identity(directory: false),
                namespaceSynchronized: synced)))
            XCTAssertEqual(try G.inspect(records: records).state, .committed(namespaceSynchronized: synced))
        }
    }
    func testAbortRequiresExactIntentAndOptionalPreparedLinkAndCompletedCleanup() throws {
        for prepared in [false, true] {
            var records = try preparedGraph()
            if !prepared { records.removeValue(forKey: "prepared.bin") }
            records["aborted.bin"] = try C.encode(.aborted(.init(operationID: operation,
                intentSHA256: C.digest(records["intent.bin"]!),
                preparedSHA256: records["prepared.bin"].map(C.digest), cleanupCompleted: true)))
            XCTAssertEqual(try G.inspect(records: records).state, .aborted)
        }
        XCTAssertThrowsError(try C.encode(.aborted(.init(operationID: operation,
            intentSHA256: digest, preparedSHA256: nil, cleanupCompleted: false))))
    }
    func testConflictingTerminalsForeignOperationAndBrokenHashLinksRefuse() throws {
        let original = try preparedGraph()
        for mismatch in 0..<4 {
            var records = original
            records["committed.bin"] = try C.encode(.committed(.init(
                operationID: mismatch == 0 ? UUID() : operation,
                preparedSHA256: mismatch == 1 ? digest : C.digest(records["prepared.bin"]!),
                installedIdentity: identity(directory: false, inode: mismatch == 2 ? 2 : 1), namespaceSynchronized: true)))
            if mismatch == 3 {
                records["aborted.bin"] = try C.encode(.aborted(.init(operationID: operation,
                    intentSHA256: C.digest(records["intent.bin"]!),
                    preparedSHA256: C.digest(records["prepared.bin"]!), cleanupCompleted: true)))
            }
            XCTAssertThrowsError(try G.inspect(records: records))
        }
        var missingPrepared = original; missingPrepared.removeValue(forKey: "prepared.bin")
        missingPrepared["committed.bin"] = try C.encode(.committed(.init(operationID: operation,
            preparedSHA256: digest, installedIdentity: identity(directory: false), namespaceSynchronized: true)))
        XCTAssertThrowsError(try G.inspect(records: missingPrepared))
    }
    func testPreparedLinksBindOperationBlobAndRepositoryDevice() throws {
        for mismatch in 0..<4 {
            let input = try C.encode(.intent(intent()))
            let prep = R.Prepared(operationID: mismatch == 0 ? UUID() : operation,
                intentSHA256: mismatch == 1 ? digest : C.digest(input),
                lockIdentity: identity(directory: false, device: mismatch == 2 ? 2 : 1),
                verifiedBlob: mismatch == 3 ? .init(objectID: Data(repeating: 1, count: 20), disposition: .installedNew) : nil)
            XCTAssertThrowsError(try G.inspect(records: ["intent.bin":input,"prepared.bin":C.encode(.prepared(prep))]))
        }
    }
    func testPreparedRecordPreservesNewVersusReusedBlobOutcome() throws {
        let oid = Data(repeating: 3, count: 20)
        let blob = R.Blob(objectID: oid, content: .init(byteCount: 0, sha256: C.digest(Data())))
        let rawIntent = try C.encode(.intent(intent(blob: blob)))
        for disposition in [R.VerifiedBlob.Disposition.installedNew, .reusedExisting] {
            let record = R.prepared(.init(operationID: operation, intentSHA256: C.digest(rawIntent),
                lockIdentity: identity(directory: false), verifiedBlob: .init(objectID: oid, disposition: disposition)))
            let encoded = try C.encode(record)
            XCTAssertEqual(try C.decode(encoded), record)
            let inspection = try G.inspect(records: ["intent.bin":rawIntent, "prepared.bin":encoded])
            XCTAssertEqual(inspection.state, .preparedUnknown)
            XCTAssertEqual(inspection.verifiedBlob?.disposition, disposition)
        }
        let missing = try C.encode(R.prepared(.init(operationID: operation, intentSHA256: C.digest(rawIntent),
            lockIdentity: identity(directory: false), verifiedBlob: nil)))
        XCTAssertThrowsError(try G.inspect(records: ["intent.bin":rawIntent, "prepared.bin":missing]))
    }

    func testPartialUnstageRecordsVerifiedBlobWithCapturedHeadAndOriginalIndex() throws {
        let oid = Data(repeating: 3, count: 20)
        let blob = R.Blob(objectID: oid, content: .init(byteCount: 0, sha256: C.digest(Data())))
        let original = R.Original(identity: identity(directory: false), payload: .init(byteCount: 32, sha256: digest))
        let value = intent(action: .unstageHunk, head: oid, original: original, blob: blob)
        XCTAssertThrowsError(try C.encode(.intent(intent(action: .unstage, head: oid, original: original, blob: blob))))
        XCTAssertThrowsError(try C.encode(.intent(intent(action: .unstageHunk, head: oid, original: original))))
        let wire = try C.encode(.intent(value))
        XCTAssertEqual(try C.decode(wire), .intent(value))
        for disposition in [R.VerifiedBlob.Disposition.installedNew, .reusedExisting] {
            let prepared = try C.encode(.prepared(.init(operationID: operation, intentSHA256: C.digest(wire),
                lockIdentity: identity(directory: false), verifiedBlob: .init(objectID: oid, disposition: disposition))))
            XCTAssertEqual(try G.inspect(records: ["intent.bin": wire, "prepared.bin": prepared]).state, .preparedUnknown)
        }
        let missing = try C.encode(.prepared(.init(operationID: operation, intentSHA256: C.digest(wire),
            lockIdentity: identity(directory: false), verifiedBlob: nil)))
        XCTAssertThrowsError(try G.inspect(records: ["intent.bin": wire, "prepared.bin": missing]))
        XCTAssertThrowsError(try C.encode(.intent(intent(action: .unstageHunk, head: oid, blob: blob))))
        XCTAssertThrowsError(try C.encode(.intent(intent(action: .unstageHunk, original: original, blob: blob))))
    }

    func testExactPayloadChecksAndExpectedNames() throws {
        let old = Data(repeating: 1, count: 32), next = Data(repeating: 2, count: 33)
        let original = R.Original(identity: identity(directory: false), payload: .init(byteCount: old.count, sha256: C.digest(old)))
        let value = intent(original: original, candidate: .init(byteCount: next.count, sha256: C.digest(next)))
        let inspection = try G.inspect(records: ["intent.bin": C.encode(.intent(value))])
        XCTAssertEqual(inspection.payloadNames, ["original.index", "candidate.index"])
        try inspection.verifyPayload(named: "original.index", bytes: old)
        try inspection.verifyPayload(named: "candidate.index", bytes: next)
        XCTAssertThrowsError(try inspection.verifyPayload(named: "candidate.index", bytes: old))
        XCTAssertThrowsError(try inspection.verifyPayload(named: "../candidate.index", bytes: next))
        let absent = try G.inspect(records: ["intent.bin":C.encode(.intent(intent()))])
        XCTAssertEqual(absent.payloadNames, ["candidate.index"])
        XCTAssertThrowsError(try absent.verifyPayload(named: "original.index", bytes: old))
    }
    func testTruncationCorruptionExtraBytesWrongSchemaAndOversizeRefuse() throws {
        let good = try C.encode(.intent(intent()))
        for end in [0, 7, 11, 43, good.count - 1] { XCTAssertThrowsError(try C.decode(good.prefix(end))) }
        var corrupt = good; corrupt[15] ^= 1
        XCTAssertThrowsError(try C.decode(corrupt))
        var extra = good; extra.append(0); XCTAssertThrowsError(try C.decode(extra))
        var schema = good; schema[7] = 50; XCTAssertThrowsError(try C.decode(schema))
        XCTAssertThrowsError(try C.decode(Data(repeating: 0, count: C.maximumRecordBytes + 1)))
    }
    func testUnknownDuplicateKeysAndWhitespaceFailEvenWithRecomputedChecksum() throws {
        let good = try C.encode(.intent(intent()))
        let body = String(decoding: good.dropFirst(12).dropLast(32), as: UTF8.self)
        let variants = [" " + body, "{\"unknown\":1," + body.dropFirst(), "{\"intent\":{}," + body.dropFirst()]
        for text in variants { XCTAssertThrowsError(try C.decode(envelope(Data(text.utf8)))) }
    }
    func testInvalidPathsSizesIdentitiesAndBlobSemanticsRefuse() throws {
        for path in [Data("../outside".utf8), Data(".git/config".utf8), Data("/absolute".utf8), Data([255]), Data()] {
            XCTAssertThrowsError(try C.encode(.intent(intent(path: path))))
        }
        for count in [-1, 0, 31, 64 * 1_048_576 + 1] {
            XCTAssertThrowsError(try C.encode(.intent(intent(candidate: .init(byteCount: count, sha256: digest)))))
        }
        XCTAssertThrowsError(try C.encode(.intent(intent(root: identity(directory: false)))))
        XCTAssertThrowsError(try C.encode(.intent(intent(git: identity(directory: true, device: 2)))))
        XCTAssertThrowsError(try C.encode(.intent(intent(root: Data([1])))))
        XCTAssertThrowsError(try C.encode(.intent(intent(head: Data(repeating: 0, count: 20)))))
        let blob = R.Blob(objectID: Data(repeating: 1, count: 20), content: .init(byteCount: 0, sha256: C.digest(Data())))
        _ = try C.encode(.intent(intent(blob: blob)))
        XCTAssertThrowsError(try C.encode(.intent(intent(action: .unstage, blob: blob))))
    }
    func testUnknownFilesAndWrongRecordFilenameAreNotIgnored() throws {
        let graph = try preparedGraph()
        var wrongName = graph; wrongName["../prepared.bin"] = wrongName.removeValue(forKey: "prepared.bin")
        XCTAssertThrowsError(try G.inspect(records: wrongName))
        var extra = graph; extra["future.bin"] = graph["prepared.bin"]
        XCTAssertThrowsError(try G.inspect(records: extra))
        XCTAssertThrowsError(try G.inspect(records: [:]))
    }
    private var digest: Data { Data(repeating: 7, count: 32) }
    private func intent(path: Data = Data("file.txt".utf8), action: R.Intent.Action = .stage,
                        root: Data? = nil, git: Data? = nil, head: Data? = nil,
                        original: R.Original? = nil, candidate: R.Payload? = nil, blob: R.Blob? = nil) -> R.Intent {
        .init(operationID: operation, generation: generation, profileID: profile, projectID: project,
            rootIdentity: root ?? identity(directory: true), gitIdentity: git ?? identity(directory: true, inode: 2),
            action: action, rawPath: path, capturedHead: head, original: original,
            candidate: candidate ?? .init(byteCount: 32, sha256: digest), plannedBlob: blob)
    }
    private func identity(directory: Bool, device: UInt8 = 1, inode: UInt8 = 1) -> Data {
        var bytes = Data(repeating: 0, count: 19); bytes[0] = 1; bytes[1] = device; bytes[5] = inode
        let type = UInt16(directory ? S_IFDIR : S_IFREG)
        bytes[17] = UInt8(truncatingIfNeeded: type); bytes[18] = UInt8(truncatingIfNeeded: type >> 8)
        return bytes
    }
    private func preparedGraph() throws -> [String: Data] {
        let first = try C.encode(.intent(intent()))
        return ["intent.bin":first, "prepared.bin":try C.encode(.prepared(.init(operationID: operation,
            intentSHA256: C.digest(first), lockIdentity: identity(directory: false), verifiedBlob: nil)))]
    }
    private func envelope(_ body: Data) -> Data {
        var wire = Data("FUSGI001".utf8)
        for shift in stride(from: 0, to: 32, by: 8) { wire.append(UInt8(truncatingIfNeeded: UInt32(body.count) >> shift)) }
        wire.append(body); wire.append(C.digest(wire)); return wire
    }
}

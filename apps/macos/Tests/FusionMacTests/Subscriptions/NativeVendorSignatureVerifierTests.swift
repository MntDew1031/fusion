import Darwin
import Foundation
import Security
import XCTest
@testable import FusionMac

final class NativeVendorSignatureVerifierTests: XCTestCase {
    private let team = "2DC432GLL2"

    @MainActor
    func test74XMainThreadVerificationFailsClosedBeforeEvaluatorRuns() throws {
        var phases: [NativeVendorSignatureVerifier.Phase] = []
        let verifier = NativeVendorSignatureVerifier { _, _, _, phase in
            phases.append(phase)
            return errSecSuccess
        }
        try fixture(onMainThread: true) { image in
            XCTAssertThrowsError(try verifier.verify(image, team: self.team)) {
                XCTAssertEqual($0 as? NativeVendorSignatureVerifier.ExecutionError, .mainThread)
            }
        }
        XCTAssertTrue(phases.isEmpty)
    }

    func testUnstapledValidVendorUsesAppleNotarizationThenCachesExactBytes() throws {
        try fixture { image in
            var phases: [NativeVendorSignatureVerifier.Phase] = []
            var online = true
            let verifier = NativeVendorSignatureVerifier { _, _, _, phase in
                phases.append(phase)
                return phase == .signature || (phase == .notarizationOnline && online) ? errSecSuccess : errSecCSReqFailed
            }
            XCTAssertTrue(try verifier.verify(image, team: self.team))
            XCTAssertEqual(phases, [.signature, .notarizationOffline, .notarizationOnline])
            online = false
            phases = []
            XCTAssertTrue(try verifier.verify(image, team: self.team))
            XCTAssertEqual(phases, [.signature, .notarizationOffline], "Cached bytes still require current publisher/runtime and local revocation checks")
        }
    }

    func testOfflineWithoutVerifiedBytesFailsWithSpecificReasonAndNoDiskTrust() throws {
        try fixture { image in
            let verifier = NativeVendorSignatureVerifier { _, _, _, phase in
                phase == .signature ? errSecSuccess : errSecCSReqFailed
            }
            try Data(#"{"trusted":true}"#.utf8).write(to: image.appendingPathExtension("trust.json"))
            XCTAssertThrowsError(try verifier.verify(image, team: self.team)) {
                XCTAssertEqual($0 as? NativeVendorPrograms.VerificationReason, .notarizationUnavailable)
            }
        }
    }

    func testCacheFollowsExactCopiedBytesButNotAnotherVendorOrAnotherVerifier() throws {
        try fixture { image in
            var online = true
            let evaluator: NativeVendorSignatureVerifier.Evaluator = { _, _, _, phase in
                phase == .signature || (phase == .notarizationOnline && online) ? errSecSuccess : errSecCSReqFailed
            }
            let verifier = NativeVendorSignatureVerifier(evaluate: evaluator)
            XCTAssertTrue(try verifier.verify(image, team: self.team))
            online = false
            let copy = image.deletingLastPathComponent().appendingPathComponent("private-copy")
            try FileManager.default.copyItem(at: image, to: copy)
            XCTAssertTrue(try verifier.verify(copy, team: self.team))
            XCTAssertThrowsError(try verifier.verify(copy, team: "Q6L2SF6YDW"), "A cache entry cannot cross vendor identity")
            XCTAssertThrowsError(try NativeVendorSignatureVerifier(evaluate: evaluator).verify(copy, team: self.team),
                "A fresh process needs Apple's local ticket or a new successful Apple lookup")
        }
    }

    func testNotarizationFailureKeepsRelativePathAndActionableOfflineReason() throws {
        try fixture { image in
            let verifier = NativeVendorSignatureVerifier { _, _, _, phase in
                phase == .signature ? errSecSuccess : errSecCSReqFailed
            }
            let template = NativeVendorPackage(name: "Codex", version: "0.174.0", team: self.team,
                executable: image.lastPathComponent, installCommand: "brew upgrade --cask codex", singleFileSource: true, files: [])
            XCTAssertThrowsError(try NativeVendorPrograms.verifyingCandidate(version: "0.174.0") {
                try template.inspect(from: image, version: "0.174.0", signature: verifier.verify)
            }) { error in
                guard let rejection = error as? NativeVendorPrograms.CandidateRejection else {
                    return XCTFail("Expected candidate diagnostic")
                }
                XCTAssertEqual(rejection.relativePath, "vendor")
                XCTAssertEqual(rejection.reason, .notarizationUnavailable)
                XCTAssertEqual(rejection.status.reason, "vendor: " + NativeVendorPrograms.VerificationReason.notarizationUnavailable.rawValue)
                XCTAssertFalse(rejection.errorDescription?.contains(image.path) == true)
            }
        }
    }

    func testCacheCannotAuthorizeChangedBytesOtherTeamOrCurrentInvalidSignature() throws {
        try fixture { image in
            var signatureValid = true, online = true, lookups = 0
            let verifier = NativeVendorSignatureVerifier { _, _, _, phase in
                switch phase {
                case .signature: return signatureValid ? errSecSuccess : errSecCSUnsigned
                case .notarizationOffline: return errSecCSReqFailed
                case .notarizationOnline: lookups += 1; return online ? errSecSuccess : errSecCSReqFailed
                }
            }
            XCTAssertTrue(try verifier.verify(image, team: self.team))
            signatureValid = false
            XCTAssertThrowsError(try verifier.verify(image, team: self.team)) {
                XCTAssertEqual($0 as? NativeVendorPrograms.VerificationReason, .signatureRejected)
            }
            XCTAssertEqual(lookups, 1)
            signatureValid = true
            XCTAssertThrowsError(try verifier.verify(image, team: "OTHERTEAM0"))
            XCTAssertEqual(lookups, 1)
            online = false
            try self.bytes(suffix: 2).write(to: image)
            XCTAssertThrowsError(try verifier.verify(image, team: self.team)) {
                XCTAssertEqual($0 as? NativeVendorPrograms.VerificationReason, .notarizationUnavailable)
            }
            XCTAssertEqual(lookups, 2, "Full-file SHA256, including non-code bytes, keys trust")
        }
    }

    func testExplicitRevocationRejectsAndInvalidatesPreviouslyVerifiedBytes() throws {
        try fixture { image in
            var revoked = false, online = true
            let verifier = NativeVendorSignatureVerifier { _, _, _, phase in
                switch phase {
                case .signature: return errSecSuccess
                case .notarizationOffline: return revoked ? errSecCSRevokedNotarization : errSecCSReqFailed
                case .notarizationOnline: return online ? errSecSuccess : errSecCSReqFailed
                }
            }
            XCTAssertTrue(try verifier.verify(image, team: self.team))
            revoked = true
            XCTAssertThrowsError(try verifier.verify(image, team: self.team))
            revoked = false
            online = false
            XCTAssertThrowsError(try verifier.verify(image, team: self.team), "Revocation must evict process trust")
        }
    }

    func testCachedNotarizationExpiresWithoutExtensionFromCacheHits() throws {
        try fixture { image in
            let start = ContinuousClock.now
            var now = start
            var online = true
            let verifier = NativeVendorSignatureVerifier(now: { now }) { _, _, _, phase in
                phase == .signature || (phase == .notarizationOnline && online) ? errSecSuccess : errSecCSReqFailed
            }
            XCTAssertTrue(try verifier.verify(image, team: self.team))
            online = false
            now = start.advanced(by: .seconds(23 * 60 * 60))
            XCTAssertTrue(try verifier.verify(image, team: self.team))
            now = start.advanced(by: .seconds(24 * 60 * 60))
            XCTAssertThrowsError(try verifier.verify(image, team: self.team)) {
                XCTAssertEqual($0 as? NativeVendorPrograms.VerificationReason, .notarizationUnavailable)
            }
        }
    }

    func testMutationDuringAppleLookupNeverSeedsCache() throws {
        try fixture { image in
            var online = true
            let verifier = NativeVendorSignatureVerifier { _, _, _, phase in
                if phase == .signature { return errSecSuccess }
                if phase == .notarizationOnline && online {
                    try? self.bytes(suffix: 2).write(to: image)
                    return errSecSuccess
                }
                return errSecCSReqFailed
            }
            XCTAssertThrowsError(try verifier.verify(image, team: self.team)) {
                XCTAssertEqual($0 as? NativeVendorPrograms.VerificationReason, .contentChanged)
            }
            try self.bytes().write(to: image)
            online = false
            XCTAssertThrowsError(try verifier.verify(image, team: self.team))
        }
    }

    func testRestoredAncestorMoveDuringAppleLookupNeverSeedsCache() throws {
        try fixture { image in
            let parent = image.deletingLastPathComponent()
            let directory = parent.appendingPathComponent("package", isDirectory: true)
            let moved = parent.appendingPathComponent("moved", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let candidate = directory.appendingPathComponent(image.lastPathComponent)
            try FileManager.default.moveItem(at: image, to: candidate)
            var online = true
            var mutationError: Error?
            let verifier = NativeVendorSignatureVerifier { _, _, _, phase in
                if phase == .signature { return errSecSuccess }
                if phase == .notarizationOnline && online {
                    do {
                        try FileManager.default.moveItem(at: directory, to: moved)
                        try FileManager.default.moveItem(at: moved, to: directory)
                    } catch { mutationError = error }
                    return errSecSuccess
                }
                return errSecCSReqFailed
            }
            XCTAssertThrowsError(try verifier.verify(candidate, team: self.team)) {
                XCTAssertEqual($0 as? NativeVendorPrograms.VerificationReason, .contentChanged)
            }
            XCTAssertNil(mutationError)
            online = false
            XCTAssertThrowsError(try verifier.verify(candidate, team: self.team)) {
                XCTAssertEqual($0 as? NativeVendorPrograms.VerificationReason, .notarizationUnavailable)
            }
        }
    }

    func testClaudeKeepsItsOfflineNotarizationRequirement() throws {
        try fixture { image in
            var phases: [NativeVendorSignatureVerifier.Phase] = []
            let verifier = NativeVendorSignatureVerifier { _, _, _, phase in
                phases.append(phase)
                return phase == .notarizationOffline ? errSecCSReqFailed : errSecSuccess
            }
            XCTAssertThrowsError(try verifier.verify(image, team: "Q6L2SF6YDW"))
            XCTAssertEqual(phases, [.signature, .notarizationOffline])
        }
    }

    func testInvalidPublisherPreventsAllNotarizationLookupAndFlagsKeepCertificateNetworkOff() throws {
        try fixture { image in
            var phases: [NativeVendorSignatureVerifier.Phase] = []
            let verifier = NativeVendorSignatureVerifier { _, _, _, phase in
                phases.append(phase)
                return errSecCSReqFailed
            }
            XCTAssertThrowsError(try verifier.verify(image, team: self.team))
            XCTAssertEqual(phases, [.signature])
        }
        let flags = NativeVendorSignatureVerifier.offlineFlags.rawValue
        XCTAssertEqual(flags & kSecCSAllowNetworkAccess, 0)
        XCTAssertNotEqual(flags & kSecCSStrictValidate, 0)
        XCTAssertNotEqual(flags & kSecCSCheckAllArchitectures, 0)
        XCTAssertNotEqual(flags & (1 << 29), 0)
    }

    private func bytes(suffix: UInt8 = 1) -> Data {
        let header: [UInt32] = [0xfeedfacf, 0x0100000c, 0, 2, 0, 0, 0, 0]
        return Data(header.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> ($0 * 8)) } } + [suffix])
    }

    private func fixture(onMainThread: Bool = false, _ body: @escaping (URL) throws -> Void) throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-vendor-trust-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let image = root.appendingPathComponent("vendor")
        try bytes().write(to: image)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: image.path)
        if onMainThread { try body(image) }
        else {
            let invocation = VerifierFixtureInvocation(image: image, body: body)
            DispatchQueue.global(qos: .utility).async { invocation.run() }
            invocation.finished.wait()
            try XCTUnwrap(invocation.result).get()
        }
    }
}

private final class VerifierFixtureInvocation: @unchecked Sendable {
    let image: URL
    let body: (URL) throws -> Void
    let finished = DispatchSemaphore(value: 0)
    var result: Result<Void, Error>?

    init(image: URL, body: @escaping (URL) throws -> Void) {
        self.image = image; self.body = body
    }

    func run() {
        result = Result { try body(image) }
        finished.signal()
    }
}

enum NativeVendorSignatureTestWorker {
    static func check(_ executable: URL, team: String) -> Bool {
        let invocation = CheckInvocation(executable: executable, team: team)
        DispatchQueue.global(qos: .utility).async { invocation.run() }
        invocation.finished.wait()
        return invocation.result
    }

    private final class CheckInvocation: @unchecked Sendable {
        let executable: URL
        let team: String
        let finished = DispatchSemaphore(value: 0)
        var result = false

        init(executable: URL, team: String) { self.executable = executable; self.team = team }
        func run() {
            result = NativeVendorPrograms.checkSignature(executable, team: team)
            finished.signal()
        }
    }
}

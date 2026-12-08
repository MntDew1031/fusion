import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeGitIndexMutationScratchTests: XCTestCase {
    typealias Scratch = NativeGitIndexMutationScratch
    private struct Lifetime: Sendable {}
    private func emptyIndex() -> Data {
        let header = Data([68,73,82,67,0,0,0,2,0,0,0,0])
        return header + Data(Insecure.SHA1.hash(data: header))
    }
    private final class Harness {
        let budget = ProjectResourceBudget()
        let owner: Scratch
        let locations: Scratch.Locations
        init() throws {
            owner = Scratch(budget: budget)
            locations = try owner.allocate()
        }
        func remove() {
            _ = owner.closeAfterDrain()
            XCTAssertEqual(budget.snapshot().reservations, 0)
            try? FileManager.default.removeItem(at: locations.root)
        }
    }
    func testNativeWritesSlicesExclusiveAdmissionAndCompleteCleanup() throws {
        let h = try Harness(); defer { h.remove() }
        let bytes = emptyIndex(), padded = Data([99]) + bytes
        try h.owner.writeCandidateIndex(padded.dropFirst())
        try h.owner.writeSealedInput(Data([99,0,10,255]).dropFirst())
        XCTAssertEqual(try h.owner.readCandidateIndex().bytes, bytes)
        XCTAssertThrowsError(try h.owner.writeCandidateIndex(bytes))
        var value = stat()
        XCTAssertEqual(lstat(h.locations.home.appendingPathComponent("sealed-input").path, &value), 0)
        XCTAssertEqual(value.st_mode & 0o777, 0o400)
        XCTAssertEqual(h.owner.closeAfterDrain(), .removed)
        XCTAssertEqual(h.owner.closeAfterDrain(), .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.locations.root.path))
        XCTAssertEqual(fcntl(h.locations.homeDescriptor, F_GETFD), -1)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
        XCTAssertThrowsError(try h.owner.allocate())
    }
    func testInitializationAndCancellationBeforeOrAfterRootCreationRetainTruthfulOwnership() throws {
        enum Stop: Error { case now }
        let budget = ProjectResourceBudget(), owner = Scratch(budget: budget)
        XCTAssertNil(owner.rootForInspection); XCTAssertEqual(budget.snapshot().reservations, 0)
        XCTAssertThrowsError(try owner.allocate { throw Stop.now })
        XCTAssertEqual(owner.closeAfterDrain(), .removed)
        let partial = Scratch(budget: budget)
        XCTAssertThrowsError(try partial.allocate { if partial.rootForInspection != nil { throw Stop.now } })
        let path = try XCTUnwrap(partial.rootForInspection)
        defer { try? FileManager.default.removeItem(at: path) }
        XCTAssertEqual(partial.closeAfterDrain(), .retainedForInspection)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }
    func testPartialWriteIsRetainedWithDescriptorUntilDrain() throws {
        enum Stop: Error { case now }
        let h = try Harness(); defer { h.remove() }
        let file = h.locations.home.appendingPathComponent("sealed-input")
        let count = h.budget.snapshot().count(.fileDescriptor)
        XCTAssertThrowsError(try h.owner.writeSealedInput(Data("a".utf8)) {
            if FileManager.default.fileExists(atPath: file.path) { throw Stop.now }
        })
        XCTAssertGreaterThan(h.budget.snapshot().count(.fileDescriptor), count)
        XCTAssertEqual(h.owner.closeAfterDrain(), .retainedForInspection)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }
    func testMalformedAndOversizedGeneratedCandidateNeverAuthorizesDeletion() throws {
        for oversized in [false, true] {
            let h = try Harness(); defer { h.remove() }
            let path = h.locations.home.appendingPathComponent("candidate.index")
            let fd = open(path.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            XCTAssertGreaterThanOrEqual(fd, 0)
            XCTAssertEqual(ftruncate(fd, oversized ? off_t(GitIndexValidation.maximumBytes + 1) : 32), 0)
            Darwin.close(fd)
            XCTAssertThrowsError(try h.owner.readCandidateIndex())
            XCTAssertEqual(h.owner.closeAfterDrain(), .retainedForInspection)
            XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
        }
    }
    func testGeneratedValidCandidateReplacesOldBindingButLaterChangeIsRetained() throws {
        for capture in [false, true] {
            let h = try Harness(); defer { h.remove() }
            try h.owner.writeCandidateIndex(emptyIndex())
            let path = h.locations.home.appendingPathComponent("candidate.index")
            try emptyIndex().write(to: path, options: .atomic)
            if capture { _ = try h.owner.readCandidateIndex() }
            XCTAssertEqual(h.owner.closeAfterDrain(), capture ? .removed : .retainedForInspection)
        }
        let h = try Harness(); defer { h.remove() }
        try h.owner.writeCandidateIndex(emptyIndex())
        _ = try h.owner.readCandidateIndex()
        try Data(repeating: 1, count: 32).write(to: h.locations.home.appendingPathComponent("candidate.index"))
        XCTAssertEqual(h.owner.closeAfterDrain(), .retainedForInspection)
    }
    func testUnknownLockAndRetargetedRootAreNotRemoved() throws {
        let h = try Harness(); defer { h.remove() }
        let lock = h.locations.home.appendingPathComponent("candidate.index.lock")
        try Data("unclassified".utf8).write(to: lock)
        XCTAssertEqual(h.owner.closeAfterDrain(), .retainedForInspection)
        XCTAssertEqual(try Data(contentsOf: lock), Data("unclassified".utf8))
        let other = try Harness(); defer { other.remove() }
        let moved = other.locations.root.appendingPathExtension("held")
        try FileManager.default.moveItem(at: other.locations.root, to: moved)
        defer { try? FileManager.default.removeItem(at: moved) }
        try FileManager.default.createDirectory(at: other.locations.root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let sentinel = other.locations.root.appendingPathComponent("foreign")
        try Data("keep".utf8).write(to: sentinel)
        XCTAssertEqual(other.owner.closeAfterDrain(), .retainedForInspection)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
    }
    func testSymlinkHardlinkAndFIFOReadsFailWithoutFollowingOrBlocking() throws {
        for kind in 0..<3 {
            let h = try Harness(); defer { h.remove() }
            let source = h.locations.root.appendingPathComponent("foreign-source")
            try emptyIndex().write(to: source)
            let target = h.locations.home.appendingPathComponent("candidate.index")
            if kind == 0 { try FileManager.default.createSymbolicLink(at: target, withDestinationURL: source) }
            if kind == 1 { try FileManager.default.linkItem(at: source, to: target) }
            if kind == 2 { XCTAssertEqual(mkfifo(target.path, 0o600), 0) }
            XCTAssertThrowsError(try h.owner.readCandidateIndex())
            XCTAssertEqual(h.owner.closeAfterDrain(), .retainedForInspection)
            XCTAssertEqual(try Data(contentsOf: source), emptyIndex())
        }
    }
    func testReadGrowthAndFDQuotaRefuseWithoutLosingOwner() throws {
        let h = try Harness(); defer { h.remove() }
        let path = h.locations.home.appendingPathComponent("candidate.index")
        try emptyIndex().write(to: path)
        var checks = 0
        XCTAssertThrowsError(try h.owner.readCandidateIndex {
            checks += 1
            if checks == 2 { try Data(repeating: 1, count: 48).write(to: path) }
        })
        var reservations: [ProjectResourceBudget.Reservation] = []
        while let reservation = try? h.budget.reserve([.init(.fileDescriptor)]) { reservations.append(reservation) }
        XCTAssertThrowsError(try h.owner.readCandidateIndex())
        reservations.forEach { $0.release() }
        XCTAssertEqual(h.owner.closeAfterDrain(), .retainedForInspection)
    }
    func testUnverifiedObjectAndAlteredLocatorPayloadRemain() throws {
        let h = try Harness(); defer { h.remove() }
        let fanout = h.locations.home.appendingPathComponent("objects/01")
        try FileManager.default.createDirectory(at: fanout, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        let blob = fanout.appendingPathComponent(String(repeating: "01", count: 19))
        let unknown = Data("unverified compressed bytes".utf8)
        try unknown.write(to: blob)
        XCTAssertEqual(try h.owner.readLooseObject(objectID: Data(repeating: 1, count: 20)).bytes, unknown)
        XCTAssertEqual(h.owner.closeAfterDrain(), .retainedForInspection)
        XCTAssertEqual(try Data(contentsOf: blob), unknown)
        let other = try Harness(); defer { other.remove() }
        let repository = other.locations.locator.appendingPathComponent("capability-repository")
        let git = repository.appendingPathComponent(".git")
        for path in [repository, git] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let config = git.appendingPathComponent("config")
        try Data("foreign".utf8).write(to: config)
        XCTAssertEqual(other.owner.closeAfterDrain(), .retainedForInspection)
        XCTAssertEqual(try Data(contentsOf: config), Data("foreign".utf8))
    }

    func testDeinitClosesDescriptorsWithoutDeletingFiles() throws {
        let budget = ProjectResourceBudget()
        var owner: Scratch? = Scratch(budget: budget)
        let locations = try XCTUnwrap(owner).allocate()
        defer { try? FileManager.default.removeItem(at: locations.root) }
        owner = nil
        XCTAssertEqual(budget.snapshot().reservations, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: locations.root.path))
        XCTAssertEqual(fcntl(locations.locatorDescriptor, F_GETFD), -1)
    }
    func testActualLocatorAndScratchBlobNeedExactVerificationBeforeCleanup() async throws {
        let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
        let budget = ProjectResourceBudget(), owner = Scratch(budget: budget)
        let locations = try owner.allocate()
        let locator = try NativeGitToolLocator.Operation(scratch: locations.locator, cwdDescriptor: locations.locatorDescriptor,
            lifetime: Lifetime(), deadline: .now.advanced(by: .seconds(20)))
        guard case .ready(let tool) = await locator.result(), locator.isSettled else {
            XCTFail("Locator unresolved; scratch retained"); return
        }
        try await fixture.setupRepository(tool)
        let sandbox = try NativeGitIndexMutationSandbox.prepare(tool: tool, repository: fixture.repo, scratch: locations.home)
        let bytes = Data("scratch captured bytes\n".utf8)
        try owner.writeSealedInput(bytes)
        for command in [NativeGitIndexMutationSandbox.Command.emptyIndex, .hashCapturedBlob] {
            let invocation = try sandbox.invocation(for: command); try invocation.revalidate()
            let capture = try await fixture.run(invocation.executable, invocation.arguments, environment: invocation.environment)
            XCTAssertTrue(fixture.isComplete(capture), String(decoding: capture.stderr, as: UTF8.self))
        }
        _ = try owner.readCandidateIndex()
        let oid = Data(Insecure.SHA1.hash(data: Data("blob \(bytes.count)\0".utf8) + bytes))
        let object = try owner.readLooseObject(objectID: oid)
        let verified = try NativeGitLooseBlobVerification.verify(compressed: object.bytes, capturedBytes: bytes,
            expectedGitSHA1: oid, expectedNativeSHA256: Data(SHA256.hash(data: bytes)))
        let foreign = try Harness(); defer { foreign.remove() }
        XCTAssertThrowsError(try foreign.owner.acceptVerifiedLooseObject(object, verification: verified))
        try owner.acceptVerifiedLooseObject(object, verification: verified)
        XCTAssertThrowsError(try owner.readLooseObject(objectID: Data(repeating: 0, count: 20)))
        XCTAssertEqual(owner.closeAfterDrain(), .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: locations.root.path))
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }
}

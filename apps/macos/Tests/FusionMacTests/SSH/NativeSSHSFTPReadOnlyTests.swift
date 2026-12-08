import Foundation
import XCTest
@testable import FusionMac

final class NativeSSHSFTPReadOnlyTests: XCTestCase {
    func testFallbackAcceptsOnlyBoundedRelativePaths() {
        for path in ["../escape", "folder/../escape", "/escape", "folder//note", "note\\name", "note\u{0000}",
                     ".fusion-trash/retained", String(repeating: "folder/", count: 33) + "note"] {
            XCTAssertFalse(NativeSSHSFTPReadOnly.validPath(path, allowEmpty: true))
        }
        XCTAssertTrue(NativeSSHSFTPReadOnly.validPath("folder/note.txt", allowEmpty: false))
        XCTAssertTrue(NativeSSHSFTPReadOnly.validPath("", allowEmpty: true))
        XCTAssertFalse(NativeSSHSFTPReadOnly.validPath("", allowEmpty: false))
    }

    func testSFTPReadUsesOnlyPinnedV3ReadOpcodesAndClosesHandle() async throws {
        let peer = Peer()
        let session = NativeSSHSFTPReadOnly.Session(exchange: peer.reply)
        try await session.initialize()
        let read = try await session.read(root: "/approved", path: "note.txt")
        XCTAssertEqual(read.entry.name, "note.txt")
        XCTAssertEqual(read.entry.kind, .file)
        XCTAssertEqual(read.entry.mode, 0o644)
        XCTAssertEqual(read.entry.mtime, 52)
        XCTAssertEqual(read.entry.size, 4)
        XCTAssertEqual(read.data, Data("note".utf8))
        XCTAssertEqual(read.sha256, NativeSSHHelperRelease.digest(read.data))
        XCTAssertEqual(peer.requests, [1, 7, 16, 7, 16, 3, 5, 5, 4, 7, 16, 7, 16])
    }

    func testSFTPDirectoryListsOnlySafeNamesAndDoesNotResolveDisplayedSymlink() async throws {
        let peer = Peer()
        let session = NativeSSHSFTPReadOnly.Session(exchange: peer.reply)
        try await session.initialize()
        let listed = try await session.list(root: "/approved", path: "")
        XCTAssertNil(listed.nextCursor)
        XCTAssertEqual(listed.entries.map(\.name), ["note.txt", "link"])
        XCTAssertEqual(listed.entries.map(\.kind), [.file, .symlink])
        XCTAssertEqual(peer.requests, [1, 7, 16, 11, 12, 12, 4, 7, 16])
    }

    func testSFTPRefusesSymlinksAndNoncanonicalPathsBeforeOpening() async throws {
        let peer = Peer()
        let session = NativeSSHSFTPReadOnly.Session(exchange: peer.reply)
        try await session.initialize()
        do {
            _ = try await session.read(root: "/approved", path: "link/note.txt")
            XCTFail("An intermediate symlink reached SFTP OPEN")
        } catch NativeSSHHelperError.pathRefused {}
        XCTAssertEqual(peer.requests, [1, 7, 16, 7])

        peer.noncanonical = "/approved/note.txt"
        do {
            _ = try await session.read(root: "/approved", path: "note.txt")
            XCTFail("A changed canonical path reached SFTP OPEN")
        } catch NativeSSHHelperError.pathRefused {}
        XCTAssertFalse(peer.requests.contains(3))
    }

    func testSFTPRejectsWrongCorrelationAndOversizedDirectory() async throws {
        let peer = Peer()
        let session = NativeSSHSFTPReadOnly.Session(exchange: peer.reply)
        try await session.initialize()
        peer.wrongID = true
        do {
            _ = try await session.read(root: "/approved", path: "note.txt")
            XCTFail("Accepted an unmatched reply")
        } catch NativeSSHHelperError.invalidResponse {}
        peer.wrongID = false
        peer.overflow = true
        do {
            _ = try await session.list(root: "/approved", path: "")
            XCTFail("Accepted an oversized listing")
        } catch NativeSSHHelperError.limit {}
    }

    private final class Peer {
        private static let handle = Data([0x0A, 0x00, 0xFF])
        var requests: [UInt8] = []
        var noncanonical: String?
        var wrongID = false
        var overflow = false
        private var readServed = false
        private var directoryServed = false

        func reply(_ packet: Data) throws -> Data {
            guard let operation = packet.first, packet.count >= 5 else {
                throw NativeSSHHelperError.invalidResponse
            }
            requests.append(operation)
            if operation == 1 {
                XCTAssertEqual(packet, Data([1, 0, 0, 0, 3]))
                return Data([2, 0, 0, 0, 3])
            }
            let identifier = wrongID ? Data(repeating: 0, count: 4) : Data(packet.dropFirst().prefix(4))
            func response(_ type: UInt8, _ body: Data) -> Data { Data([type]) + identifier + body }
            func status(_ code: UInt32) -> Data { response(101, Self.u32(code) + Data(repeating: 0, count: 8)) }
            let length = packet.dropFirst(5).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard packet.count >= 9 + length else { throw NativeSSHHelperError.invalidResponse }
            let argument = Data(packet.dropFirst(9).prefix(length))
            let path = String(decoding: argument, as: UTF8.self)
            switch operation {
            case 7:
                let mode: UInt32 = path.hasSuffix(".txt") ? 0o100644 : (path.hasSuffix("/link") ? 0o120777 : 0o040755)
                return response(105, Self.attributes(mode: mode))
            case 16:
                let resolved = path == noncanonical ? "/different/root.txt" : path
                return response(104, Self.u32(1) + Self.string(Data(resolved.utf8)) + Data(repeating: 0, count: 8))
            case 3:
                XCTAssertEqual(Data(packet.dropFirst(9 + length)), Data([0, 0, 0, 1, 0, 0, 0, 0]))
                return response(102, Self.string(Self.handle))
            case 5:
                XCTAssertEqual(argument, Self.handle)
                let expectedRead = Data(repeating: 0, count: 7) + Data([readServed ? 4 : 0]) + Self.u32(16_384)
                XCTAssertEqual(Data(packet.dropFirst(9 + length)), expectedRead)
                if readServed { return status(1) }
                readServed = true
                return response(103, Self.string(Data("note".utf8)))
            case 4:
                XCTAssertEqual(argument, Self.handle)
                return status(0)
            case 11:
                XCTAssertEqual(path, "/approved")
                return response(102, Self.string(Self.handle))
            case 12:
                XCTAssertEqual(argument, Self.handle)
                if directoryServed { return status(1) }
                directoryServed = true
                if overflow { return response(104, Self.u32(257)) }
                let page = [(".", 0o040755), ("..", 0o040755), ("note.txt", 0o100644),
                            (".fusion-private", 0o100644), ("a/b", 0o100644), ("link", 0o120777)]
                return response(104, Self.u32(UInt32(page.count)) + page.reduce(Data()) {
                    $0 + Self.string(Data($1.0.utf8)) + Self.u32(0) + Self.attributes(mode: UInt32($1.1))
                })
            default:
                XCTFail("Unexpected SFTP opcode \(operation)")
                throw NativeSSHHelperError.invalidResponse
            }
        }

        private static func u32(_ value: UInt32) -> Data {
            withUnsafeBytes(of: value.bigEndian) { Data($0) }
        }

        private static func string(_ bytes: Data) -> Data { u32(UInt32(bytes.count)) + bytes }

        private static func attributes(mode: UInt32) -> Data {
            u32(0xD) + u32(0) + u32(4) + u32(mode) + u32(51) + u32(52)
        }
    }
}

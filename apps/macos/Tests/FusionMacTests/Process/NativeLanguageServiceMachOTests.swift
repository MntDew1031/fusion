import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeLanguageServiceMachOTests: XCTestCase {
    typealias MachO = NativeLanguageServiceMachO

    func testThinImageReportsSupportedImportsAndRpathsInLoadCommandOrder() throws {
        let fixture = try MachOFixture(); defer { fixture.remove() }
        let commands = [
            dylibCommand(0x0c, "/usr/lib/libSystem.B.dylib", stringOffset: 32),
            dylibCommand(0x8000_0018, "@rpath/libOptional.dylib"),
            dylibCommand(0x8000_001f, "@loader_path/libExported.dylib"),
            dylibCommand(0x8000_0023, "/usr/lib/libUpward.dylib"),
            dylibCommand(0x0d, "@rpath/this-image.dylib"),
            rpathCommand("@loader_path/Frameworks", stringOffset: 16),
            rpathCommand("/usr/lib/swift"),
        ]
        let image = try MachO.read(try fixture.write(thin(commands: commands)))

        XCTAssertEqual(image.dependencies, [
            .init(path: "/usr/lib/libSystem.B.dylib", weak: false),
            .init(path: "@rpath/libOptional.dylib", weak: true),
            .init(path: "@loader_path/libExported.dylib", weak: false),
            .init(path: "/usr/lib/libUpward.dylib", weak: false),
        ])
        XCTAssertEqual(image.rpaths, ["@loader_path/Frameworks", "/usr/lib/swift"])
    }

    func testFat32AndFat64SelectTheSingleHostSliceAtNonzeroOffsets() throws {
        let fixture = try MachOFixture(); defer { fixture.remove() }
        let host = thin(commands: [dylibCommand(0x0c, "@rpath/libHost.dylib")])
        let other = Data(repeating: 0xa5, count: 64)

        let fat32URL = try fixture.write(fat32(slices: [
            (otherCPUType, 0, 256, other),
            (hostCPUType, genericHostCPUSubtype, 512, host),
        ]))
        let fat64URL = try fixture.write(fat64(slices: [
            (otherCPUType, 0, 1_024, other),
            (hostCPUType, genericHostCPUSubtype, 2_048, host),
        ]))

        for url in [fat32URL, fat64URL] {
            XCTAssertEqual(try MachO.read(url).dependencies, [
                .init(path: "@rpath/libHost.dylib", weak: false),
            ])
        }
    }

    func testFatImageRejectsAmbiguousAndSpecializedHostSlices() throws {
        let fixture = try MachOFixture(); defer { fixture.remove() }
        let generic = thin(
            commands: [dylibCommand(0x0c, "@rpath/libGeneric.dylib")],
            cpuSubtype: genericHostCPUSubtype
        )
        let specialized = thin(
            commands: [dylibCommand(0x0c, "@rpath/libSpecialized.dylib")],
            cpuSubtype: specializedHostCPUSubtype
        )
        let ambiguous = try fixture.write(fat32(slices: [
            (hostCPUType, genericHostCPUSubtype, 256, generic),
            (hostCPUType, specializedHostCPUSubtype, 512, specialized),
        ]))
        XCTAssertThrowsError(try MachO.read(ambiguous)) {
            XCTAssertEqual($0 as? MachO.Failure, .malformedImage)
        }

        let specializedOnly = try fixture.write(fat32(slices: [
            (hostCPUType, specializedHostCPUSubtype, 256, specialized),
        ]))
        XCTAssertThrowsError(try MachO.read(specializedOnly)) {
            XCTAssertEqual($0 as? MachO.Failure, .unsupportedImage)
        }

        let capabilitySubtype = genericHostCPUSubtype | cpuSubtypeCapability
        let capabilityOnly = try fixture.write(fat32(slices: [
            (hostCPUType, capabilitySubtype, 256, thin(commands: [], cpuSubtype: capabilitySubtype)),
        ]))
        XCTAssertThrowsError(try MachO.read(capabilityOnly)) {
            XCTAssertEqual($0 as? MachO.Failure, .unsupportedImage)
        }

        let thinSpecialized = try fixture.write(thin(commands: [], cpuSubtype: specializedHostCPUSubtype))
        XCTAssertThrowsError(try MachO.read(thinSpecialized)) {
            XCTAssertEqual($0 as? MachO.Failure, .unsupportedImage)
        }
    }

    func testMalformedHeadersCommandsAndStringsAreRejected() throws {
        let fixture = try MachOFixture(); defer { fixture.remove() }

        assertRejected(try fixture.write(thinHeader(commandCount: 4_097, commandBytes: 0)))
        assertRejected(try fixture.write(thinHeader(commandCount: 1, commandBytes: 8) + rawCommand(0x0c, size: 7, bytes: 8)))
        assertRejected(try fixture.write(thinHeader(commandCount: 1, commandBytes: 8) + rawCommand(0x0c, size: 16, bytes: 8)))
        assertRejected(try fixture.write(thinHeader(commandCount: 1, commandBytes: 32)
            + rawStringCommand(0x0c, stringOffset: 4, payload: Data([0x61, 0]))))
        assertRejected(try fixture.write(thinHeader(commandCount: 1, commandBytes: 32)
            + rawStringCommand(0x0c, stringOffset: 24, payload: Data(repeating: 0x61, count: 8))))
        assertRejected(try fixture.write(thinHeader(commandCount: 1, commandBytes: 32)
            + rawStringCommand(0x0c, stringOffset: 24, payload: Data([0xff, 0]))))

        let oversized = thinHeader(commandCount: 0, commandBytes: 1_048_577)
        XCTAssertEqual(oversized.count, 32)
        assertRejected(try fixture.write(oversized))
    }

    func testMalformedFatTablesAndHostSelectionAreRejected() throws {
        let fixture = try MachOFixture(); defer { fixture.remove() }
        let host = thin(commands: [])

        var tooMany = Data()
        tooMany.appendBigEndian(0xcafe_babe as UInt32)
        tooMany.appendBigEndian(17 as UInt32)
        assertRejected(try fixture.write(tooMany))

        let duplicate = fat32(slices: [
            (hostCPUType, genericHostCPUSubtype, 256, host),
            (hostCPUType, genericHostCPUSubtype, 512, host),
        ])
        assertRejected(try fixture.write(duplicate))

        let duplicateExact = fat32(slices: [
            (hostCPUType, genericHostCPUSubtype, 256,
             thin(commands: [], cpuSubtype: genericHostCPUSubtype)),
            (hostCPUType, genericHostCPUSubtype | cpuSubtypeCapability, 512,
             thin(commands: [], cpuSubtype: genericHostCPUSubtype | cpuSubtypeCapability)),
        ])
        assertRejected(try fixture.write(duplicateExact))

        let mismatchedTableAndHeader = fat32(slices: [
            (hostCPUType, genericHostCPUSubtype, 256,
             thin(commands: [], cpuSubtype: specializedHostCPUSubtype)),
        ])
        assertRejected(try fixture.write(mismatchedTableAndHeader))

        var overlapping = Data()
        overlapping.appendBigEndian(0xcafe_babe as UInt32)
        overlapping.appendBigEndian(2 as UInt32)
        for (cpu, offset) in [(otherCPUType, UInt32(256)), (hostCPUType, UInt32(272))] {
            overlapping.appendBigEndian(cpu)
            overlapping.appendBigEndian(0 as UInt32)
            overlapping.appendBigEndian(offset)
            overlapping.appendBigEndian(64 as UInt32)
            overlapping.appendBigEndian(0 as UInt32)
        }
        overlapping.append(Data(repeating: 0, count: 336 - overlapping.count))
        assertRejected(try fixture.write(overlapping))

        var outOfRange = Data()
        outOfRange.appendBigEndian(0xcafe_babe as UInt32)
        outOfRange.appendBigEndian(1 as UInt32)
        outOfRange.appendBigEndian(hostCPUType)
        outOfRange.appendBigEndian(0 as UInt32)
        outOfRange.appendBigEndian(4_096 as UInt32)
        outOfRange.appendBigEndian(512 as UInt32)
        outOfRange.appendBigEndian(0 as UInt32)
        assertRejected(try fixture.write(outOfRange))

        assertRejected(try fixture.write(fat32(slices: [
            (otherCPUType, 0, 256, Data(repeating: 0, count: 64)),
        ])))
    }

    func testSymlinkAndDirectoryInputsAreRejected() throws {
        let fixture = try MachOFixture(); defer { fixture.remove() }
        let image = try fixture.write(thin(commands: []))
        let alias = fixture.root.appendingPathComponent("image-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: image)

        assertRejected(alias)
        assertRejected(fixture.root)
    }

    func testFIFOInputIsRejectedWithoutBlocking() throws {
        let fixture = try MachOFixture(); defer { fixture.remove() }
        let fifo = fixture.root.appendingPathComponent("image-fifo")
        XCTAssertEqual(fifo.path.withCString { Darwin.mkfifo($0, 0o600) }, 0)

        assertRejected(fifo)
    }

    func testUnsupportedResolutionCommandsAreRejected() throws {
        let fixture = try MachOFixture(); defer { fixture.remove() }
        for command in [UInt32(0x20), UInt32(0x27)] {
            assertRejected(try fixture.write(thin(commands: [rawCommand(command, size: 8, bytes: 8)])))
        }
    }

    func testMarkerBasedDylibUseCommandsRejectMismatchedLegacyWeakSemantics() throws {
        let fixture = try MachOFixture(); defer { fixture.remove() }

        // A regular load opcode carrying the new weak flag and a legacy weak
        // opcode with no weak flag would both be misclassified by opcode alone.
        assertRejected(try fixture.write(thin(commands: [dylibUseCommand(0x0c, flags: 0x01)])))
        assertRejected(try fixture.write(thin(commands: [dylibUseCommand(0x8000_0018, flags: 0)])))
    }

    func testLazyLoadDylibInfoCommandIsRejected() throws {
        let fixture = try MachOFixture(); defer { fixture.remove() }
        assertRejected(try fixture.write(thin(commands: [rawCommand(0x3a, size: 8, bytes: 8)])))
    }

    func testReadsInstalledSourceKitMachOMetadata() throws {
        let installedAlias = URL(fileURLWithPath:
            "/Library/Developer/CommandLineTools/usr/lib/sourcekitdInProc.framework/sourcekitdInProc")
        guard FileManager.default.fileExists(atPath: installedAlias.path) else {
            throw XCTSkip("Command Line Tools SourceKit is not installed")
        }
        let installed = installedAlias.resolvingSymlinksInPath()
        let image = try MachO.read(installed)

        XCTAssertFalse(image.dependencies.isEmpty)
        XCTAssertTrue(image.dependencies.allSatisfy { !$0.path.isEmpty })
        XCTAssertTrue(image.rpaths.allSatisfy { !$0.isEmpty })
    }

    private func assertRejected(_ url: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try MachO.read(url), file: file, line: line)
    }
}

private final class MachOFixture {
    let root: URL
    private var nextFile = 0

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/fusion-language-service-macho-\(UUID().uuidString)",
                   isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    func write(_ data: Data) throws -> URL {
        nextFile += 1
        let url = root.appendingPathComponent("image-\(nextFile)")
        try data.write(to: url, options: .withoutOverwriting)
        return url
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
    deinit { remove() }
}

#if arch(arm64)
private let hostCPUType: UInt32 = 0x0100_000c
private let otherCPUType: UInt32 = 0x0100_0007
private let genericHostCPUSubtype: UInt32 = 0
private let specializedHostCPUSubtype: UInt32 = 2
#elseif arch(x86_64)
private let hostCPUType: UInt32 = 0x0100_0007
private let otherCPUType: UInt32 = 0x0100_000c
private let genericHostCPUSubtype: UInt32 = 3
private let specializedHostCPUSubtype: UInt32 = 8
#endif

private let cpuSubtypeCapability: UInt32 = 0x8000_0000

private func thin(commands: [Data], cpuSubtype: UInt32 = genericHostCPUSubtype) -> Data {
    let payload = commands.reduce(into: Data()) { $0.append($1) }
    return thinHeader(
        commandCount: UInt32(commands.count),
        commandBytes: UInt32(payload.count),
        cpuSubtype: cpuSubtype
    ) + payload
}

private func thinHeader(
    commandCount: UInt32,
    commandBytes: UInt32,
    cpuSubtype: UInt32 = genericHostCPUSubtype
) -> Data {
    var result = Data()
    result.appendLittleEndian(0xfeed_facf as UInt32)
    result.appendLittleEndian(hostCPUType)
    result.appendLittleEndian(cpuSubtype)
    result.appendLittleEndian(6 as UInt32)
    result.appendLittleEndian(commandCount)
    result.appendLittleEndian(commandBytes)
    result.appendLittleEndian(0 as UInt32)
    result.appendLittleEndian(0 as UInt32)
    return result
}

private func dylibCommand(_ command: UInt32, _ path: String, stringOffset: Int = 24) -> Data {
    stringCommand(command, path: path, stringOffset: stringOffset, minimumHeaderBytes: 24)
}

private func rpathCommand(_ path: String, stringOffset: Int = 12) -> Data {
    stringCommand(0x8000_001c, path: path, stringOffset: stringOffset, minimumHeaderBytes: 12)
}

private func stringCommand(_ command: UInt32, path: String, stringOffset: Int, minimumHeaderBytes: Int) -> Data {
    precondition(stringOffset >= minimumHeaderBytes)
    let pathBytes = Data(path.utf8)
    let size = aligned(stringOffset + pathBytes.count + 1, to: 8)
    var result = Data()
    result.appendLittleEndian(command)
    result.appendLittleEndian(UInt32(size))
    result.appendLittleEndian(UInt32(stringOffset))
    result.append(Data(repeating: 0, count: stringOffset - result.count))
    result.append(pathBytes)
    result.append(0)
    result.append(Data(repeating: 0, count: size - result.count))
    return result
}

private func rawCommand(_ command: UInt32, size: UInt32, bytes: Int) -> Data {
    precondition(bytes >= 8)
    var result = Data()
    result.appendLittleEndian(command)
    result.appendLittleEndian(size)
    result.append(Data(repeating: 0, count: bytes - result.count))
    return result
}

private func rawStringCommand(_ command: UInt32, stringOffset: UInt32, payload: Data) -> Data {
    var result = Data()
    result.appendLittleEndian(command)
    result.appendLittleEndian(32 as UInt32)
    result.appendLittleEndian(stringOffset)
    result.append(Data(repeating: 0, count: 24 - result.count))
    result.append(payload)
    if result.count < 32 { result.append(Data(repeating: 0, count: 32 - result.count)) }
    return result
}

private func dylibUseCommand(_ command: UInt32, flags: UInt32) -> Data {
    var result = Data()
    result.appendLittleEndian(command)
    result.appendLittleEndian(32 as UInt32)
    result.appendLittleEndian(28 as UInt32)
    result.appendLittleEndian(0x1a74_1800 as UInt32)
    result.appendLittleEndian(0 as UInt32)
    result.appendLittleEndian(0 as UInt32)
    result.appendLittleEndian(flags)
    result.append(Data([0x78, 0, 0, 0]))
    return result
}

private func fat32(slices: [(cpu: UInt32, subtype: UInt32, offset: Int, image: Data)]) -> Data {
    var result = Data()
    result.appendBigEndian(0xcafe_babe as UInt32)
    result.appendBigEndian(UInt32(slices.count))
    for slice in slices {
        result.appendBigEndian(slice.cpu)
        result.appendBigEndian(slice.subtype)
        result.appendBigEndian(UInt32(slice.offset))
        result.appendBigEndian(UInt32(slice.image.count))
        result.appendBigEndian(0 as UInt32)
    }
    for slice in slices.sorted(by: { $0.offset < $1.offset }) {
        precondition(result.count <= slice.offset)
        result.append(Data(repeating: 0, count: slice.offset - result.count))
        result.append(slice.image)
    }
    return result
}

private func fat64(slices: [(cpu: UInt32, subtype: UInt32, offset: Int, image: Data)]) -> Data {
    var result = Data()
    result.appendBigEndian(0xcafe_babf as UInt32)
    result.appendBigEndian(UInt32(slices.count))
    for slice in slices {
        result.appendBigEndian(slice.cpu)
        result.appendBigEndian(slice.subtype)
        result.appendBigEndian(UInt64(slice.offset))
        result.appendBigEndian(UInt64(slice.image.count))
        result.appendBigEndian(0 as UInt32)
        result.appendBigEndian(0 as UInt32)
    }
    for slice in slices.sorted(by: { $0.offset < $1.offset }) {
        precondition(result.count <= slice.offset)
        result.append(Data(repeating: 0, count: slice.offset - result.count))
        result.append(slice.image)
    }
    return result
}

private func aligned(_ value: Int, to alignment: Int) -> Int {
    (value + alignment - 1) / alignment * alignment
}

private extension Data {
    mutating func appendLittleEndian(_ value: UInt32) {
        append(UInt8(truncatingIfNeeded: value))
        append(UInt8(truncatingIfNeeded: value >> 8))
        append(UInt8(truncatingIfNeeded: value >> 16))
        append(UInt8(truncatingIfNeeded: value >> 24))
    }

    mutating func appendBigEndian(_ value: UInt32) {
        append(UInt8(truncatingIfNeeded: value >> 24))
        append(UInt8(truncatingIfNeeded: value >> 16))
        append(UInt8(truncatingIfNeeded: value >> 8))
        append(UInt8(truncatingIfNeeded: value))
    }

    mutating func appendBigEndian(_ value: UInt64) {
        appendBigEndian(UInt32(truncatingIfNeeded: value >> 32))
        appendBigEndian(UInt32(truncatingIfNeeded: value))
    }
}

import Darwin
import Foundation

/// Reads only the bounded Mach-O metadata needed to validate a native language
/// service dependency graph. It does not map or load the inspected image and
/// grants no authority to use any dependency it reports.
enum NativeLanguageServiceMachO {
    enum Failure: Error, Equatable {
        case invalidPath
        case notRegularFile
        case system(Int32)
        case changedFile
        case unsupportedImage
        case malformedImage
        case resourceLimitExceeded
    }

    struct Image: Sendable, Equatable {
        let cpuSubtype: UInt32
        let dependencies: [Dependency]
        let rpaths: [String]
    }

    struct Dependency: Sendable, Equatable {
        let path: String
        let weak: Bool
    }

    static func read(_ url: URL) throws -> Image {
        let pathBytes = url.path.utf8
        guard url.isFileURL, url.host == nil || url.host == "", url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/"), !pathBytes.contains(0), pathBytes.count <= maximumPathBytes else {
            throw Failure.invalidPath
        }

        let descriptor = url.path.withCString { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else { throw Failure.system(errno) }
        defer { Darwin.close(descriptor) }

        let before = try FileIdentity.read(descriptor)
        guard before.mode & S_IFMT == S_IFREG else { throw Failure.notRegularFile }
        guard before.size > 0 else { throw Failure.malformedImage }

        let reader = DescriptorReader(descriptor: descriptor, size: UInt64(before.size))
        let image = try Parser(reader: reader).parse()

        guard try FileIdentity.read(descriptor) == before else { throw Failure.changedFile }
        return image
    }

    private static let maximumPathBytes = 4_096

    #if arch(arm64)
    private static let hostCPUType: UInt32 = 0x0100_000c
    private static let genericHostCPUSubtype: UInt32 = 0
    #elseif arch(x86_64)
    private static let hostCPUType: UInt32 = 0x0100_0007
    private static let genericHostCPUSubtype: UInt32 = 3
    #else
    #error("NativeLanguageServiceMachO supports only arm64 and x86_64 hosts")
    #endif

    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let generation: UInt32
        let size: off_t
        let owner: uid_t
        let mode: mode_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        static func read(_ descriptor: Int32) throws -> Self {
            var value = stat()
            guard Darwin.fstat(descriptor, &value) == 0 else { throw Failure.system(errno) }
            return Self(
                device: value.st_dev,
                inode: value.st_ino,
                generation: value.st_gen,
                size: value.st_size,
                owner: value.st_uid,
                mode: value.st_mode,
                modifiedSeconds: value.st_mtimespec.tv_sec,
                modifiedNanoseconds: value.st_mtimespec.tv_nsec,
                changedSeconds: value.st_ctimespec.tv_sec,
                changedNanoseconds: value.st_ctimespec.tv_nsec
            )
        }
    }

    private struct DescriptorReader {
        let descriptor: Int32
        let size: UInt64

        func read(count: Int, at offset: UInt64) throws -> Data {
            guard count >= 0, offset <= size, UInt64(count) <= size - offset,
                  offset <= UInt64(Int64.max), UInt64(count) <= UInt64(Int.max) else {
                throw Failure.malformedImage
            }
            if count == 0 { return Data() }

            var result = Data(count: count)
            try result.withUnsafeMutableBytes { bytes in
                guard let base = bytes.baseAddress else { throw Failure.system(ENOMEM) }
                var completed = 0
                while completed < count {
                    let position = offset + UInt64(completed)
                    let amount = Darwin.pread(
                        descriptor,
                        base.advanced(by: completed),
                        count - completed,
                        off_t(position)
                    )
                    if amount > 0 {
                        completed += amount
                    } else if amount == 0 {
                        throw Failure.malformedImage
                    } else if errno != EINTR {
                        throw Failure.system(errno)
                    }
                }
            }
            return result
        }
    }

    private struct Parser {
        private static let machMagic64: UInt32 = 0xfeed_facf
        private static let fatMagic: UInt32 = 0xcafe_babe
        private static let fatMagic64: UInt32 = 0xcafe_babf
        private static let machHeader64Size = 32
        private static let maximumFatSlices: UInt32 = 16
        private static let maximumCommands: UInt32 = 4_096
        private static let maximumCommandBytes: UInt32 = 1_048_576
        private static let maximumStringBytes = 4_096

        private static let loadDylib: UInt32 = 0x0c
        private static let idDylib: UInt32 = 0x0d
        private static let loadWeakDylib: UInt32 = 0x8000_0018
        private static let rpath: UInt32 = 0x8000_001c
        private static let reexportDylib: UInt32 = 0x8000_001f
        private static let lazyLoadDylib: UInt32 = 0x20
        private static let loadUpwardDylib: UInt32 = 0x8000_0023
        private static let dyldEnvironment: UInt32 = 0x27
        private static let lazyLoadDylibInfo: UInt32 = 0x3a
        private static let dylibUseMarker: UInt32 = 0x1a74_1800

        let reader: DescriptorReader

        func parse() throws -> Image {
            let magic = try reader.read(count: 4, at: 0)
            if magic.uint32LittleEndian(at: 0) == Self.machMagic64 {
                return try parseThin(at: 0, size: reader.size)
            }

            switch magic.uint32BigEndian(at: 0) {
            case Self.fatMagic:
                return try parseFat(is64Bit: false)
            case Self.fatMagic64:
                return try parseFat(is64Bit: true)
            default:
                throw Failure.unsupportedImage
            }
        }

        private func parseFat(is64Bit: Bool) throws -> Image {
            let header = try reader.read(count: 8, at: 0)
            let sliceCount = header.uint32BigEndian(at: 4)
            guard sliceCount > 0 else { throw Failure.malformedImage }
            guard sliceCount <= Self.maximumFatSlices else { throw Failure.resourceLimitExceeded }

            let entrySize = is64Bit ? 32 : 20
            let tableSize = Int(sliceCount) * entrySize
            let table = try reader.read(count: tableSize, at: 8)
            let tableEnd = UInt64(8 + tableSize)
            var hostSlice: (offset: UInt64, size: UInt64, cpuSubtype: UInt32)?
            var sawHostCPU = false
            var sawUnsupportedHostSubtype = false
            var sliceRanges: [(offset: UInt64, end: UInt64)] = []

            for index in 0..<Int(sliceCount) {
                let entry = index * entrySize
                let cpuType = table.uint32BigEndian(at: entry)
                let cpuSubtype = table.uint32BigEndian(at: entry + 4)
                let offset: UInt64
                let size: UInt64
                if is64Bit {
                    offset = table.uint64BigEndian(at: entry + 8)
                    size = table.uint64BigEndian(at: entry + 16)
                } else {
                    offset = UInt64(table.uint32BigEndian(at: entry + 8))
                    size = UInt64(table.uint32BigEndian(at: entry + 12))
                }
                guard size > 0, offset >= tableEnd, offset <= reader.size, size <= reader.size - offset else {
                    throw Failure.malformedImage
                }
                sliceRanges.append((offset, offset + size))

                if cpuType == NativeLanguageServiceMachO.hostCPUType {
                    // The helper and both supported SourceKit installations use
                    // one generic host slice. Refuse to emulate dyld's evolving
                    // subtype grading: a second host slice could otherwise make
                    // us authorize dependencies from a different image than the
                    // one dyld chooses to load.
                    guard !sawHostCPU else { throw Failure.malformedImage }
                    sawHostCPU = true
                    if cpuSubtype == NativeLanguageServiceMachO.genericHostCPUSubtype {
                        hostSlice = (offset, size, cpuSubtype)
                    } else {
                        sawUnsupportedHostSubtype = true
                    }
                }
            }

            sliceRanges.sort { $0.offset < $1.offset }
            for index in 1..<sliceRanges.count where sliceRanges[index].offset < sliceRanges[index - 1].end {
                throw Failure.malformedImage
            }

            guard !sawUnsupportedHostSubtype, let hostSlice else { throw Failure.unsupportedImage }
            return try parseThin(
                at: hostSlice.offset,
                size: hostSlice.size,
                expectedCPUSubtype: hostSlice.cpuSubtype
            )
        }

        private func parseThin(
            at sliceOffset: UInt64,
            size sliceSize: UInt64,
            expectedCPUSubtype: UInt32? = nil
        ) throws -> Image {
            guard sliceSize >= UInt64(Self.machHeader64Size),
                  sliceOffset <= reader.size, sliceSize <= reader.size - sliceOffset else {
                throw Failure.malformedImage
            }
            let header = try reader.read(count: Self.machHeader64Size, at: sliceOffset)
            guard header.uint32LittleEndian(at: 0) == Self.machMagic64 else {
                throw Failure.unsupportedImage
            }
            guard header.uint32LittleEndian(at: 4) == NativeLanguageServiceMachO.hostCPUType else {
                throw Failure.unsupportedImage
            }
            let cpuSubtype = header.uint32LittleEndian(at: 8)
            guard cpuSubtype == NativeLanguageServiceMachO.genericHostCPUSubtype else {
                throw Failure.unsupportedImage
            }
            if let expectedCPUSubtype,
               cpuSubtype != expectedCPUSubtype {
                throw Failure.malformedImage
            }

            let commandCount = header.uint32LittleEndian(at: 16)
            let commandBytes = header.uint32LittleEndian(at: 20)
            guard commandCount <= Self.maximumCommands, commandBytes <= Self.maximumCommandBytes else {
                throw Failure.resourceLimitExceeded
            }
            let payloadOffset = UInt64(Self.machHeader64Size)
            guard payloadOffset <= sliceSize, UInt64(commandBytes) <= sliceSize - payloadOffset,
                  sliceOffset <= UInt64.max - payloadOffset else {
                throw Failure.malformedImage
            }
            let commands = try reader.read(count: Int(commandBytes), at: sliceOffset + payloadOffset)

            var dependencies: [Dependency] = []
            var rpaths: [String] = []
            var cursor = 0
            for _ in 0..<Int(commandCount) {
                guard cursor <= commands.count, commands.count - cursor >= 8 else {
                    throw Failure.malformedImage
                }
                let command = commands.uint32LittleEndian(at: cursor)
                let commandSize = Int(commands.uint32LittleEndian(at: cursor + 4))
                guard commandSize >= 8, commandSize.isMultiple(of: 8), commandSize <= commands.count - cursor else {
                    throw Failure.malformedImage
                }

                switch command {
                case Self.loadDylib, Self.loadWeakDylib, Self.reexportDylib, Self.loadUpwardDylib:
                    guard commandSize >= 24 else { throw Failure.malformedImage }
                    // The marker-based dylib_use_command reuses legacy command
                    // opcodes but moves weak/re-export/upward semantics into a
                    // flags field. This reader intentionally models only the
                    // legacy encoding, so it must not misclassify those records.
                    if commands.uint32LittleEndian(at: cursor + 12) == Self.dylibUseMarker {
                        throw Failure.unsupportedImage
                    }
                    let stringOffset = Int(commands.uint32LittleEndian(at: cursor + 8))
                    let path = try string(in: commands, commandStart: cursor, commandSize: commandSize,
                                          stringOffset: stringOffset, minimumOffset: 24)
                    dependencies.append(Dependency(path: path, weak: command == Self.loadWeakDylib))
                case Self.rpath:
                    guard commandSize >= 12 else { throw Failure.malformedImage }
                    let stringOffset = Int(commands.uint32LittleEndian(at: cursor + 8))
                    rpaths.append(try string(in: commands, commandStart: cursor, commandSize: commandSize,
                                             stringOffset: stringOffset, minimumOffset: 12))
                case Self.idDylib:
                    break
                case Self.lazyLoadDylib, Self.dyldEnvironment, Self.lazyLoadDylibInfo:
                    throw Failure.unsupportedImage
                default:
                    break
                }
                cursor += commandSize
            }
            guard cursor == commands.count else { throw Failure.malformedImage }
            return Image(
                cpuSubtype: cpuSubtype,
                dependencies: dependencies,
                rpaths: rpaths
            )
        }

        private func string(in commands: Data, commandStart: Int, commandSize: Int,
                            stringOffset: Int, minimumOffset: Int) throws -> String {
            guard stringOffset >= minimumOffset, stringOffset < commandSize else {
                throw Failure.malformedImage
            }
            let start = commandStart + stringOffset
            let end = commandStart + commandSize
            let scanEnd = min(end, start + Self.maximumStringBytes + 1)
            var terminator: Int?
            var position = start
            while position < scanEnd {
                if commands.byte(at: position) == 0 {
                    terminator = position
                    break
                }
                position += 1
            }
            guard let terminator else {
                if end - start > Self.maximumStringBytes { throw Failure.resourceLimitExceeded }
                throw Failure.malformedImage
            }
            let length = terminator - start
            guard length > 0 else { throw Failure.malformedImage }
            guard length <= Self.maximumStringBytes else { throw Failure.resourceLimitExceeded }
            guard let value = String(data: commands.subdata(in: start..<terminator), encoding: .utf8) else {
                throw Failure.malformedImage
            }
            return value
        }
    }
}

private extension Data {
    func byte(at offset: Int) -> UInt8 {
        self[index(startIndex, offsetBy: offset)]
    }

    func uint32LittleEndian(at offset: Int) -> UInt32 {
        UInt32(byte(at: offset))
            | UInt32(byte(at: offset + 1)) << 8
            | UInt32(byte(at: offset + 2)) << 16
            | UInt32(byte(at: offset + 3)) << 24
    }

    func uint32BigEndian(at offset: Int) -> UInt32 {
        UInt32(byte(at: offset)) << 24
            | UInt32(byte(at: offset + 1)) << 16
            | UInt32(byte(at: offset + 2)) << 8
            | UInt32(byte(at: offset + 3))
    }

    func uint64BigEndian(at offset: Int) -> UInt64 {
        UInt64(uint32BigEndian(at: offset)) << 32 | UInt64(uint32BigEndian(at: offset + 4))
    }
}

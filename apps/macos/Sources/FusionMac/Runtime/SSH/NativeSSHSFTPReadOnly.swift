import Foundation

/// SFTP v3 fallback for servers without a verified helper. A concurrent namespace
/// change on the remote server can race checks against a subsequent SFTP OPEN.
struct NativeSSHSFTPReadOnly {
    let host: NativeSSHHost
    let agentSocket: String?
    var sessionsDirectory: URL?

    func list(root: String, path: String, cursor: String?) async throws -> NativeSSHHelperWire.List {
        guard cursor == nil else { throw NativeSSHHelperError.invalidResponse }
        return try await withSession(root: root, path: path, allowEmpty: true) { session in
            try await session.list(root: root, path: path)
        }
    }

    func read(root: String, path: String) async throws -> NativeSSHHelperWire.Read {
        try await withSession(root: root, path: path, allowEmpty: false) { session in
            try await session.read(root: root, path: path)
        }
    }

    private func withSession<Result>(root: String, path: String, allowEmpty: Bool,
                                     operation: (Session) async throws -> Result) async throws -> Result {
        guard NativeSSHHelperWire.validRoot(root), Self.validPath(String(root.dropFirst()), allowEmpty: false) else {
            throw NativeSSHHelperError.invalidRoot
        }
        guard Self.validPath(path, allowEmpty: allowEmpty) else { throw NativeSSHHelperError.pathRefused }
        let launch = try NativeSSHTransport.prepareSFTPReadLaunch(host: host, agentSocket: agentSocket,
                                                                   sessionsDirectory: sessionsDirectory)
        return try await NativeSSHHelper.withDuplex(launch: launch, sendLimit: 4096, seconds: 15) { process, deadline in
            let session = Session { packet in
                try process.send(packet)
                return try await NativeSSHHelper.receive(process, until: deadline, beforeHandshake: false)
            }
            try await session.initialize()
            return try await operation(session)
        }
    }

    static func validPath(_ path: String, allowEmpty: Bool) -> Bool {
        NativeSSHHelperWire.validRelative(path, allowEmpty: allowEmpty) &&
        path.split(separator: "/").count <= 32 &&
        path.split(separator: "/").allSatisfy { validName(String($0)) }
    }

    private static func validName(_ name: String) -> Bool {
        NativeSSHHelperWire.validComponent(name) && !name.hasPrefix(".fusion-") &&
        !name.contains("\\") && !name.unicodeScalars.contains("\u{FFFD}")
    }

    final class Session {
        private let exchange: (Data) async throws -> Data
        private var lastID: UInt32 = 0

        init(exchange: @escaping (Data) async throws -> Data) { self.exchange = exchange }

        func initialize() async throws {
            var response = Reader(try await exchange(Data([Packet.initialize.rawValue, 0, 0, 0, 3])))
            guard try response.byte() == Packet.version.rawValue, try response.u32() == 3 else {
                throw NativeSSHHelperError.handshake
            }
            for _ in 0..<32 {
                if response.isEmpty { return }
                _ = try response.string(maximum: 256)
                _ = try response.string(maximum: 4096)
            }
            try response.finish()
        }

        func list(root: String, path: String) async throws -> NativeSSHHelperWire.List {
            let target = path.isEmpty ? root : root + "/" + path
            let before = try await validatePath(target, kind: .directory)
            let handle = try await open(.openDirectory, target: target)
            var entries: [NativeSSHHelperWire.Entry] = []
            var names = Set<String>()
            var remaining = 256
            while let response = try await request(.readDirectory, parameters: Self.string(handle),
                                                    accepting: .name, acceptsEOF: true) {
                var page = response
                let count = Int(try page.u32())
                guard count > 0 else { throw NativeSSHHelperError.invalidResponse }
                guard count <= remaining else { throw NativeSSHHelperError.limit }
                remaining -= count
                for _ in 0..<count {
                    let nameBytes = try page.string(maximum: 255)
                    _ = try page.string(maximum: 2048)
                    let attributes = try Attributes(&page)
                    guard let name = String(data: nameBytes, encoding: .utf8), Self.isDisplayable(name) else { continue }
                    guard names.insert(name).inserted else { throw NativeSSHHelperError.invalidResponse }
                    entries.append(try attributes.entry(name: name))
                }
                try page.finish()
            }
            try await close(handle)
            guard try await validatePath(target, kind: .directory) == before else {
                throw NativeSSHHelperError.pathRefused
            }
            return NativeSSHHelperWire.List(entries: entries, nextCursor: nil)
        }

        func read(root: String, path: String) async throws -> NativeSSHHelperWire.Read {
            let target = root + "/" + path
            let before = try await validatePath(target, kind: .file)
            guard let name = path.split(separator: "/").last.map(String.init) else {
                throw NativeSSHHelperError.pathRefused
            }
            let entry = try before.entry(name: name)
            guard entry.size <= NativeSSHHelperWire.maxRead else { throw NativeSSHHelperError.limit }
            let handle = try await open(.openFile, target: target)
            var bytes = Data()
            while true {
                let count = min(16_384, NativeSSHHelperWire.maxRead - bytes.count + 1)
                let parameters = Self.string(handle) + Self.integer(UInt64(bytes.count), width: 8)
                    + Self.integer(UInt64(count), width: 4)
                guard var response = try await request(.readFile, parameters: parameters, accepting: .data,
                                                       acceptsEOF: true) else { break }
                let chunk = try response.string(maximum: count)
                try response.finish()
                guard !chunk.isEmpty else { throw NativeSSHHelperError.invalidResponse }
                bytes.append(chunk)
                guard bytes.count <= NativeSSHHelperWire.maxRead else { throw NativeSSHHelperError.limit }
            }
            try await close(handle)
            guard bytes.count == entry.size, try await validatePath(target, kind: .file) == before else {
                throw NativeSSHHelperError.pathRefused
            }
            return NativeSSHHelperWire.Read(entry: entry, data: bytes, sha256: NativeSSHHelperRelease.digest(bytes))
        }

        private func validatePath(_ path: String, kind: NativeSSHHelperWire.Entry.Kind) async throws -> Attributes {
            var prefix = ""
            for segment in path.split(separator: "/") {
                prefix += "/" + segment
                let parameters = Self.string(Data(prefix.utf8))
                guard var stat = try await request(.lstat, parameters: parameters, accepting: .attributes) else {
                    throw NativeSSHHelperError.invalidResponse
                }
                let attributes = try Attributes(&stat)
                try stat.finish()
                guard attributes.kind == (prefix == path ? kind : .directory) else {
                    throw NativeSSHHelperError.pathRefused
                }
                guard var canonical = try await request(.realpath, parameters: parameters, accepting: .name),
                      try canonical.u32() == 1 else { throw NativeSSHHelperError.invalidResponse }
                guard try canonical.string(maximum: 2048) == Data(prefix.utf8) else {
                    throw NativeSSHHelperError.pathRefused
                }
                _ = try canonical.string(maximum: 2048)
                _ = try Attributes(&canonical)
                try canonical.finish()
                if prefix == path { return attributes }
            }
            throw NativeSSHHelperError.pathRefused
        }

        private func open(_ packet: Packet, target: String) async throws -> Data {
            var parameters = Self.string(Data(target.utf8))
            // SSH_FXF_READ and an empty attributes block. No write flags are emitted.
            if packet == .openFile { parameters.append(contentsOf: [0, 0, 0, 1, 0, 0, 0, 0]) }
            guard var response = try await request(packet, parameters: parameters, accepting: .handle) else {
                throw NativeSSHHelperError.invalidResponse
            }
            let handle = try response.string(maximum: 256)
            try response.finish()
            guard !handle.isEmpty else { throw NativeSSHHelperError.invalidResponse }
            return handle
        }

        private func close(_ handle: Data) async throws {
            _ = try await request(.close, parameters: Self.string(handle), accepting: .status)
        }

        private func request(_ packet: Packet, parameters: Data, accepting expected: Packet,
                             acceptsEOF: Bool = false) async throws -> Reader? {
            try Task.checkCancellation()
            lastID += 1
            var response = Reader(try await exchange(Data([packet.rawValue]) + Self.integer(UInt64(lastID), width: 4)
                                                     + parameters))
            let type = try response.byte()
            guard try response.u32() == lastID else { throw NativeSSHHelperError.invalidResponse }
            if type == Packet.status.rawValue {
                let status = try response.u32()
                _ = try response.string(maximum: 4096)
                _ = try response.string(maximum: 128)
                try response.finish()
                switch status {
                case 0 where expected == .status, 1 where acceptsEOF: return nil
                case 2: throw NativeSSHHelperError.pathMissing
                case 3: throw NativeSSHHelperError.pathRefused
                case 4: throw NativeSSHHelperError.remoteIO
                default: throw NativeSSHHelperError.invalidResponse
                }
            }
            guard type == expected.rawValue, expected != .status else { throw NativeSSHHelperError.invalidResponse }
            return response
        }

        private static func isDisplayable(_ name: String) -> Bool { NativeSSHSFTPReadOnly.validName(name) }

        private static func integer(_ value: UInt64, width: Int) -> Data {
            Data((0..<width).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
        }

        private static func string(_ bytes: Data) -> Data { integer(UInt64(bytes.count), width: 4) + bytes }
    }

    private enum Packet: UInt8 {
        case initialize = 1, version, openFile, close, readFile
        case lstat = 7, openDirectory = 11, readDirectory, realpath = 16
        case status = 101, handle, data, name, attributes
    }

    private struct Reader {
        private let bytes: [UInt8]
        private var index = 0
        var isEmpty: Bool { index == bytes.count }

        init(_ data: Data) { bytes = Array(data) }

        mutating func byte() throws -> UInt8 { UInt8(try integer(width: 1)) }
        mutating func u32() throws -> UInt32 { UInt32(try integer(width: 4)) }
        mutating func u64() throws -> UInt64 { try integer(width: 8) }

        mutating func string(maximum: Int) throws -> Data {
            let size = Int(try u32())
            guard size <= maximum, size <= bytes.count - index else { throw NativeSSHHelperError.invalidResponse }
            defer { index += size }
            return Data(bytes[index..<(index + size)])
        }

        func finish() throws {
            guard isEmpty else { throw NativeSSHHelperError.invalidResponse }
        }

        private mutating func integer(width: Int) throws -> UInt64 {
            guard width <= bytes.count - index else { throw NativeSSHHelperError.invalidResponse }
            defer { index += width }
            return bytes[index..<(index + width)].reduce(0) { ($0 << 8) | UInt64($1) }
        }
    }

    private struct Attributes: Equatable {
        let size: UInt64?
        let mode: UInt32?
        let mtime: UInt32?

        init(_ reader: inout Reader) throws {
            let flags = try reader.u32()
            guard flags & ~0x8000_000F == 0 else { throw NativeSSHHelperError.invalidResponse }
            size = flags & 1 == 0 ? nil : try reader.u64()
            if flags & 2 != 0 {
                _ = try reader.u32()
                _ = try reader.u32()
            }
            mode = flags & 4 == 0 ? nil : try reader.u32()
            if flags & 8 != 0 {
                _ = try reader.u32()
                mtime = try reader.u32()
            } else { mtime = nil }
            if flags & 0x8000_0000 != 0 {
                let count = Int(try reader.u32())
                guard count <= 16 else { throw NativeSSHHelperError.invalidResponse }
                for _ in 0..<count {
                    _ = try reader.string(maximum: 256)
                    _ = try reader.string(maximum: 4096)
                }
            }
        }

        var kind: NativeSSHHelperWire.Entry.Kind? {
            guard let mode else { return nil }
            switch mode & 0o170000 {
            case 0o100000: return .file
            case 0o040000: return .directory
            case 0o120000: return .symlink
            default: return .other
            }
        }

        func entry(name: String) throws -> NativeSSHHelperWire.Entry {
            guard let kind, let size, let mode, let mtime, let size = Int64(exactly: size) else {
                throw NativeSSHHelperError.invalidResponse
            }
            return NativeSSHHelperWire.Entry(name: name, kind: kind, size: size,
                                             mode: Int(mode & 0o7777), mtime: Int64(mtime))
        }
    }
}

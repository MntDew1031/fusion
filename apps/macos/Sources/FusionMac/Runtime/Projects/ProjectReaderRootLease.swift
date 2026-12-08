import Darwin
import Foundation
import FusionCore

/// Only ProjectAccessService creates production leases. Models, cursors and
/// arbitrary URLs do not grant access. Tests may inject synthetic owned roots.
///
/// Each reader gets its own child lease. Revocation invalidates validate(), but
/// the descriptor and security scope stay alive until actual reader work ends
/// and close() releases this child. The reader must not close, seek or enumerate
/// the shared descriptor; openat(descriptor, ".", ...) creates its own stream.
protocol ProjectReaderRootLease: Sendable {
    var profileID: LocalProfileID { get }
    var grantID: ProjectGrantID { get }
    var grantRevision: UInt64 { get }
    var windowID: UUID { get }
    var rootIdentity: ProjectFileIdentity { get }
    var descriptor: Int32 { get }

    /// Rechecks live ownership/revocation and current remembered metadata. Call
    /// before and after each bounded page; failure discards the page.
    func validate() async throws
    /// Idempotent; call only when no actual filesystem work uses this child.
    func close() async
}

/// Shared C/D interpretation of fstat/fstatat metadata. This is an in-process
/// object-comparison value, NOT a persisted or reboot-stable continuity proof.
/// Permission bits, timestamps and size are not object identity; directory
/// mutation stamps are a separate reader concern.
struct ProjectDescriptorIdentity: Equatable, Sendable, CustomStringConvertible {
    let device: dev_t
    let fileType: mode_t
    let fileIdentity: ProjectFileIdentity
    var isDirectory: Bool { fileType == mode_t(S_IFDIR) }
    var description: String { "ProjectDescriptorIdentity([redacted])" }

    init(metadata: Darwin.stat) throws {
        device = metadata.st_dev
        fileType = metadata.st_mode & mode_t(S_IFMT)
        // Fixed-width little-endian representation, versioned within the runtime
        // only. Never serialize stat memory/padding or convert names to strings.
        var bytes = Data([1])
        Self.append(UInt32(bitPattern: metadata.st_dev), to: &bytes)
        Self.append(UInt64(metadata.st_ino), to: &bytes)
        Self.append(UInt32(metadata.st_gen), to: &bytes)
        Self.append(UInt16(fileType), to: &bytes)
        fileIdentity = try ProjectFileIdentity(bytes: bytes)
    }

    /// Does not open or duplicate a descriptor. Its owner reserves the global
    /// descriptor budget before the original open and keeps it through close.
    static func read(_ descriptor: Int32) throws -> Self {
        var metadata = Darwin.stat()
        guard Darwin.fstat(descriptor, &metadata) == 0 else {
            throw ProjectError.permissionLost
        }
        return try Self(metadata: metadata)
    }

    /// Decodes only this type's canonical v1 identity layout. This is used by
    /// explicit APFS device-rebind recovery; ordinary live identity checks
    /// remain full byte equality.
    static func device(in identity: ProjectFileIdentity) -> dev_t? {
        let bytes = identity.bytes
        guard bytes.count == 19, bytes[bytes.startIndex] == 1 else { return nil }
        let raw = bytes[1..<5].enumerated().reduce(UInt32(0)) { result, pair in
            result | (UInt32(pair.element) << UInt32(pair.offset * 8))
        }
        return dev_t(bitPattern: raw)
    }

    static func matchesExceptDevice(
        persisted: ProjectFileIdentity,
        current: ProjectFileIdentity,
        expectedPriorDevice: dev_t
    ) -> Bool {
        let left = persisted.bytes, right = current.bytes
        guard device(in: persisted) == expectedPriorDevice,
              left.count == 19, right.count == 19,
              left[left.startIndex] == 1, right[right.startIndex] == 1 else { return false }
        return left.prefix(1) == right.prefix(1) && left.dropFirst(5) == right.dropFirst(5)
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }
}

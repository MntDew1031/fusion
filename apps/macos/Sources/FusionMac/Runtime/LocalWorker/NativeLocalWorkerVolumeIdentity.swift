import Darwin
import Foundation

/// Reads the filesystem volume identity from an already-open descriptor. APFS
/// can change `st_dev` across a reboot or remount, while `ATTR_VOL_UUID`
/// remains stable for the volume. This is an additional persisted anchor; it
/// never replaces the exact descriptor/name checks used within a live process.
enum NativeLocalWorkerVolumeIdentity {
    enum Failure: Error, Equatable {
        case unavailable(Int32)
        case malformed
    }

    static func read(from descriptor: Int32) throws -> UUID {
        let headerBytes = MemoryLayout<UInt32>.size
        let uuidBytes = MemoryLayout<uuid_t>.size
        let expectedBytes = headerBytes + uuidBytes
        var request = attrlist(
            bitmapcount: UInt16(ATTR_BIT_MAP_COUNT),
            reserved: 0,
            commonattr: 0,
            volattr: UInt32(ATTR_VOL_INFO) | UInt32(ATTR_VOL_UUID),
            dirattr: 0,
            fileattr: 0,
            forkattr: 0
        )
        var response = [UInt8](repeating: 0, count: expectedBytes)
        let result = response.withUnsafeMutableBytes { bytes in
            fgetattrlist(
                descriptor,
                &request,
                bytes.baseAddress!,
                bytes.count,
                UInt32(FSOPT_REPORT_FULLSIZE)
            )
        }
        guard result == 0 else { throw Failure.unavailable(errno) }
        let returnedBytes = response.withUnsafeBytes { bytes in
            bytes.loadUnaligned(as: UInt32.self)
        }
        guard returnedBytes == UInt32(expectedBytes) else { throw Failure.malformed }
        let value = response.withUnsafeBytes { bytes in
            bytes.load(fromByteOffset: headerBytes, as: uuid_t.self)
        }
        return UUID(uuid: value)
    }
}

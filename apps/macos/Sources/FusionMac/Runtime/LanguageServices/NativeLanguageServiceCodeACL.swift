import Darwin
import Foundation

/// Conservative code-installation policy. An allow ACE with mutation rights is
/// rejected regardless of principal, inheritance or earlier deny entries. This
/// avoids treating safe mode bits or current-user access() as the full ACL policy.
enum NativeLanguageServiceCodeACL {
    static func inspect(descriptor: Int32) throws -> ProjectFileWriteACLObservation {
        // Reuse the existing bounded, descriptor-only ACL decoder. It performs
        // no write and returns inert canonical metadata, not a file capability.
        let observation = try ProjectFileWriteObservationPOSIXFileSystem().acl(
            descriptor, maximumBytes: 16 * 1024, maximumEntries: 64)
        if case .present(_, let entries, _) = observation {
            for entry in entries {
                guard entry.tag == UInt32(ACL_EXTENDED_ALLOW.rawValue)
                        || entry.tag == UInt32(ACL_EXTENDED_DENY.rawValue),
                      entry.permissions & ~knownPermissions == 0 else {
                    throw NativeLanguageServiceToolchain.Failure.invalidOwnership
                }
                if entry.tag == UInt32(ACL_EXTENDED_ALLOW.rawValue),
                   entry.permissions & mutationPermissions != 0 {
                    throw NativeLanguageServiceToolchain.Failure.invalidOwnership
                }
            }
        }
        return observation
    }

    private static let mutationPermissions = mask([
        ACL_WRITE_DATA, ACL_APPEND_DATA, ACL_DELETE, ACL_DELETE_CHILD,
        ACL_WRITE_ATTRIBUTES, ACL_WRITE_EXTATTRIBUTES, ACL_WRITE_SECURITY, ACL_CHANGE_OWNER,
    ])
    private static let knownPermissions = mutationPermissions | mask([
        ACL_READ_DATA, ACL_EXECUTE, ACL_READ_ATTRIBUTES, ACL_READ_EXTATTRIBUTES,
        ACL_READ_SECURITY, ACL_SYNCHRONIZE,
    ])
    private static func mask(_ values: [acl_perm_t]) -> UInt64 {
        values.reduce(0) { $0 | UInt64($1.rawValue) }
    }
}

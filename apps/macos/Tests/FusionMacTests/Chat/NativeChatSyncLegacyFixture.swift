import Foundation
import FusionCore
import XCTest

enum NativeChatSyncLegacyFixture {
    static let name = ".legacy-detached.json"

    // The 69C writer encoded Owner with sorted keys and no slash escaping.
    private struct Owner: Encodable {
        let schemaVersion = 1
        let ownerID: LocalProfileID
    }

    @discardableResult
    static func write(in root: URL, owner: LocalProfileID) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(Owner(ownerID: owner))
        XCTAssertEqual(bytes.count, 68)
        let marker = root.appendingPathComponent("chats-v2").appendingPathComponent(name)
        try bytes.write(to: marker, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
        return bytes
    }
}

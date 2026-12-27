import CryptoKit
import FusionCore
import XCTest
@testable import FusionMac

final class NativeLinkedLibraryIDsTests: XCTestCase {
    private let profile = LocalProfileID()

    func testAFolderThatIsPickedAgainKeepsItsID() throws {
        let identity = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let first = try NativeLinkedLibraryIDs(installIdentity: identity)
        let afterRestart = try NativeLinkedLibraryIDs(installIdentity: identity)
        let project = try folder("/Users/example/Work/fusion")
        // The picker may add a slash, and the person may have given the row another name.
        let again = try folder("/Users/example/Work/fusion/", name: "Fusion app")
        XCTAssertEqual(first.hostID, afterRestart.hostID)
        XCTAssertEqual(first.projectID(project, profile: profile), afterRestart.projectID(again, profile: profile))
    }

    func testFoldersWithTheSameNameStayApart() throws {
        let ids = try makeIDs()
        XCTAssertNotEqual(ids.projectID(try folder("/Users/example/Work/fusion"), profile: profile),
                          ids.projectID(try folder("/Users/example/Old/fusion"), profile: profile))
    }

    func testAMovedOrRenamedFolderIsAnotherProject() throws {
        let ids = try makeIDs(), before = ids.projectID(try folder("/Users/example/Work/fusion"), profile: profile)
        XCTAssertNotEqual(before, ids.projectID(try folder("/Volumes/Disk/fusion"), profile: profile))
        XCTAssertNotEqual(before, ids.projectID(try folder("/Users/example/Work/fusion-app"), profile: profile))
    }

    func testTheSameFolderOnAnotherComputerOrProfileIsAnotherProject() throws {
        let one = try makeIDs(), two = try makeIDs(), project = try folder("/Users/example/Work/fusion")
        XCTAssertNotEqual(one.hostID, two.hostID)
        XCTAssertNotEqual(one.projectID(project, profile: profile), two.projectID(project, profile: profile))
        XCTAssertNotEqual(one.projectID(project, profile: profile), one.projectID(project, profile: LocalProfileID()))
    }

    func testIDsDoNotContainTheFolderKeyOrThePublicKey() throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let ids = try NativeLinkedLibraryIDs(installIdentity: key.rawRepresentation)
        let project = try folder("/Users/example/Work/fusion"), id = ids.projectID(project, profile: profile)
        let folderKey = Data(SHA256.hash(data: Data("/Users/example/Work/fusion".utf8)))
        XCTAssertNotEqual(id, project.key)
        XCTAssertNotEqual(id, NativeDeviceLinkCrypto.base64url(folderKey))
        XCTAssertNotEqual(ids.hostID, NativeDeviceLinkCrypto.base64url(key.publicKey.rawRepresentation))
        XCTAssertEqual([id.utf8.count, ids.hostID.utf8.count], [43, 43])
    }

    /// These values must never change, or linked devices would show every project twice.
    func testKnownValues() throws {
        let ids = try NativeLinkedLibraryIDs(installIdentity: Data(repeating: 7, count: 32))
        let fixed = LocalProfileID(try XCTUnwrap(UUID(uuidString: "12345678-9ABC-4DEF-8123-123456789ABC")))
        XCTAssertEqual(ids.hostID, "ATNshukZ5ox96BnlF4Zl3Y6T6Ye7NHM7UXI0ov_cg-o")
        // Keep the stored key of the historical folder fixture for compatibility.
        let historical = try NativeChatProjectReference(
            key: "e54ce70f7f13950b5994270ce8414a631f08477ee1d3f1a944d8d447346152ee", displayName: "fusion")
        XCTAssertEqual(ids.projectID(historical, profile: fixed), "bXXjwHukWMGugyUH8WxJhwT4INENjXqBKmEtTWnQw8c")
        XCTAssertEqual(ids.projectID(try folder("/Users/example/Work/fusion"), profile: fixed),
                       "k_p-oAA5S-kGjtKVyf-kF7tr_4W8ezmnP2UI-oQF1Ps")
    }

    private func makeIDs() throws -> NativeLinkedLibraryIDs {
        try .init(installIdentity: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
    }

    private func folder(_ path: String, name: String = "fusion") throws -> NativeChatProjectReference {
        try XCTUnwrap(.forFolder(URL(fileURLWithPath: path, isDirectory: true), displayName: name))
    }
}

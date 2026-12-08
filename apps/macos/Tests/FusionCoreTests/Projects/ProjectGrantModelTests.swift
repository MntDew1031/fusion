import Foundation
import XCTest
@testable import FusionCore

final class ProjectGrantModelTests: XCTestCase {
    private let profile = LocalProfileID(UUID(uuidString: "11111111-1111-4111-8111-111111111111")!)
    private let time = Date(timeIntervalSince1970: 1_700_000_000)

    func testRememberedRecordRoundtripNeverRestoresAuthorityOrHostedIdentity() throws {
        let grant = try record()
        let document = try ProjectGrantDocument(profileID: profile, revision: 1, grants: [grant])
        let data = try document.encoded(), decoded = try ProjectGrantDocument.decode(data)
        XCTAssertEqual(decoded, document)
        XCTAssertEqual(decoded.grants[0].initialState, .needsReselection)
        XCTAssertEqual(ProjectGrantPersistence.defaultChoice, .sessionOnly)
        XCTAssertEqual(ProjectGrantState.initial, .sessionOnly)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["schemaVersion", "profileID", "revision", "grants"])
        let fields = try XCTUnwrap((object["grants"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(fields.keys), ["id", "ownerID", "revision", "mode", "bookmark", "displayName", "allowsAgentReading", "createdAt", "updatedAt"])
        XCTAssertEqual(fields["mode"] as? String, "readOnly")
        XCTAssertEqual(fields["allowsAgentReading"] as? Bool, false)
        XCTAssertFalse(String(reflecting: grant).contains("sensitive-project"))
        XCTAssertFalse(String(reflecting: document).contains("sensitive-project"))
    }

    func testBookmarkAndDisplayExactLimitsRejectOverflowWithoutTruncation() throws {
        let exact = try record(bookmark: Data(repeating: 65, count: 65_536), display: String(repeating: "a", count: 4096))
        XCTAssertEqual(exact.bookmark.count, 65_536)
        XCTAssertEqual(exact.displayName.utf8.count, 4096)
        _ = try record(display: String(repeating: "😀", count: 1024))
        XCTAssertThrowsError(try record(bookmark: Data(repeating: 65, count: 65_537))) { XCTAssertEqual($0 as? ProjectError, .bookmarkByteLimit) }
        XCTAssertThrowsError(try record(display: String(repeating: "a", count: 4097))) { XCTAssertEqual($0 as? ProjectError, .displayNameByteLimit) }
        XCTAssertThrowsError(try record(bookmark: Data()))
        for display in ["", "raw\nname", "raw\u{202E}name"] { XCTAssertThrowsError(try record(display: display)) }
    }

    func testGrantCountOwnerAndDuplicateIdentityBoundaries() throws {
        let maximum = try (0..<128).map { _ in try record() }
        XCTAssertEqual(try ProjectGrantDocument(profileID: profile, revision: 1, grants: maximum).grants.count, 128)
        XCTAssertThrowsError(try ProjectGrantDocument(profileID: profile, revision: 1, grants: maximum + [record()])) {
            XCTAssertEqual($0 as? ProjectError, .rememberedGrantLimit)
        }
        let original = try record()
        XCTAssertThrowsError(try ProjectGrantDocument(profileID: profile, revision: 1, grants: [original, original])) {
            XCTAssertEqual($0 as? ProjectError, .duplicateGrantID)
        }
        XCTAssertThrowsError(try ProjectGrantDocument(profileID: LocalProfileID(), revision: 1, grants: [original])) {
            XCTAssertEqual($0 as? ProjectError, .wrongOwner)
        }
        XCTAssertTrue(try ProjectGrantDocument(profileID: profile, revision: 2, grants: []).grants.isEmpty,
                      "Forgetting the last remembered grant can retain the stable local profile")
    }

    func testStrictDecodingRejectsUnknownSchemaFieldsModesIDsAndWrongOwner() throws {
        for version in [0, 4, -1] {
            try assertMutation(.unsupportedMetadataSchema) { $0["schemaVersion"] = version }
        }
        try assertMutation(.metadataCorrupt) { $0["schemaVersion"] = true }
        try assertMutation(.metadataCorrupt) { $0["sessionOnlyRoots"] = [] }
        try assertMutation(.metadataCorrupt) { $0.removeValue(forKey: "profileID") }
        try assertMutation(.metadataCorrupt) { $0["profileID"] = "not-an-id" }
        try assertMutation(.wrongOwner) { $0["profileID"] = UUID().uuidString }
        try assertMutation(.duplicateGrantID) { object in
            let grants = object["grants"] as! [[String: Any]]; object["grants"] = grants + grants
        }
        for field in ["state", "rootURL", "fileResourceIdentifier", "hostedOwnerID", "accessToken"] {
            try assertRecordMutation(.metadataCorrupt) { $0[field] = "not-authority" }
        }
        try assertRecordMutation(.readOnlyRequired) { $0["mode"] = "unrestricted" }
        try assertRecordMutation(.metadataCorrupt) { $0["id"] = "bad-id" }
        try assertRecordMutation(.invalidRevision) { $0["revision"] = 0 }
        try assertRecordMutation(.bookmarkByteLimit) { $0["bookmark"] = Data(repeating: 65, count: 65_537).base64EncodedString() }
        try assertRecordMutation(.metadataCorrupt) { $0["bookmark"] = "not-base64!" }
        try assertRecordMutation(.invalidTimestamp) { $0["updatedAt"] = 0 }
    }

    func testEncodedDocumentAndInputByteCeilingsAreIndependent() throws {
        let document = try ProjectGrantDocument(profileID: profile, revision: 1, grants: [record()])
        let bytes = try document.encoded()
        let exact = bytes + Data(repeating: 32, count: ProjectLimits.maximumDocumentBytes - bytes.count)
        XCTAssertEqual(try ProjectGrantDocument.decode(exact), document)
        XCTAssertThrowsError(try ProjectGrantDocument.decode(exact + Data([32]))) { XCTAssertEqual($0 as? ProjectError, .documentByteLimit) }
        let rawMaximum = try (0..<128).map { _ in try record(bookmark: Data(repeating: 65, count: 65_536)) }
        XCTAssertThrowsError(try ProjectGrantDocument(profileID: profile, revision: 1, grants: rawMaximum)) {
            XCTAssertEqual($0 as? ProjectError, .documentByteLimit, "Base64 and JSON overhead count toward the encoded document ceiling")
        }
    }

    func testRevisionAndTimestampValidationCannotBeBypassed() throws {
        XCTAssertEqual(try ProjectGrantDocument.nextRevision(after: 1), 2)
        for revision: UInt64 in [0, .max] { XCTAssertThrowsError(try ProjectGrantDocument.nextRevision(after: revision)) }
        XCTAssertThrowsError(try ProjectGrantDocument(profileID: profile, revision: 0, grants: []))
        XCTAssertThrowsError(try ProjectGrantRecord(ownerID: profile, revision: 0, bookmark: Data([1]), displayName: "name", createdAt: time, updatedAt: time))
        for date in [Date(timeIntervalSince1970: -1), Date(timeIntervalSince1970: .infinity), Date(timeIntervalSince1970: .nan)] {
            XCTAssertThrowsError(try ProjectGrantRecord(ownerID: profile, revision: 1, bookmark: Data([1]), displayName: "name", createdAt: date, updatedAt: date))
        }
    }

    func testFractionalDateInputsNormalizeOnceAndExactRecordCASRoundtripsStayStable() throws {
        for fractional in [0.000001, 0.0004999, 0.0005001, 0.1234567, 0.9999999] {
            let date = Date(timeIntervalSince1970: 1_700_000_000 + fractional)
            let original = try ProjectGrantRecord(ownerID: profile, revision: 1, bookmark: Data([1]), displayName: "fixture",
                createdAt: date, updatedAt: date.addingTimeInterval(0.1234567))
            var document = try ProjectGrantDocument(profileID: profile, revision: 1, grants: [original])
            for _ in 0..<20 {
                document = try ProjectGrantDocument.decode(document.encoded())
                XCTAssertEqual(document.grants[0], original, "An unchanged persisted record must remain a valid exact CAS expectation")
            }
            let canonical = try JSONSerialization.jsonObject(with: document.encoded()) as! [String: Any]
            let record = (canonical["grants"] as! [[String: Any]])[0]
            let milliseconds = record["createdAt"] as! NSNumber
            XCTAssertEqual(milliseconds.doubleValue.rounded(), milliseconds.doubleValue)
            XCTAssertEqual(original.createdAt, Date(timeIntervalSince1970: milliseconds.doubleValue / 1000))
        }
        try assertRecordMutation(.metadataCorrupt) { $0["createdAt"] = 1_700_000_000_000.25 }
    }

    func testOfficialCodecRejectsDuplicateDocumentAndGrantKeysIncludingEscapedAliases() throws {
        let document = try ProjectGrantDocument(profileID: profile, revision: 1, grants: [record()])
        let original = String(decoding: try document.encoded(), as: UTF8.self)
        let replacements = [
            ("\"schemaVersion\":3", "\"schemaVersion\":3,\"schemaVersion\":4"),
            ("\"schemaVersion\":3", "\"schemaVersion\":3,\"schema\\u0056ersion\":4"),
            ("\"revision\":1", "\"revision\":1,\"revision\":2"),
            ("\"profileID\":", "\"profileID\":\"\(profile.rawValue.uuidString)\",\"profileID\":"),
            ("\"ownerID\":", "\"ownerID\":\"\(profile.rawValue.uuidString)\",\"ownerID\":"),
            ("\"bookmark\":", "\"bookmark\":\"AQ==\",\"bookmark\":"),
            ("\"mode\":\"readOnly\"", "\"mode\":\"readOnly\",\"mode\":\"readWrite\""),
            ("\"displayName\":", "\"displayName\":\"other\",\"displayName\":"),
            ("\"createdAt\":", "\"createdAt\":0,\"createdAt\":")
        ]
        for (needle, replacement) in replacements {
            XCTAssertTrue(original.contains(needle))
            let malformed = Data(original.replacingOccurrences(of: needle, with: replacement).utf8)
            let preserved = malformed
            XCTAssertThrowsError(try ProjectGrantDocument.decode(malformed)) { XCTAssertEqual($0 as? ProjectError, .metadataCorrupt) }
            XCTAssertEqual(malformed, preserved, "Rejected metadata remains unchanged for storage to preserve/report")
        }
    }

    func testStructuralValidationHandlesStringSyntaxAndRejectsExcessiveNesting() throws {
        let document = try ProjectGrantDocument(profileID: profile, revision: 1,
            grants: [record(display: "braces {} [], quoted \"key\": and slash \\ stay text")])
        XCTAssertEqual(try ProjectGrantDocument.decode(document.encoded()), document)
        for source in ["", "{", "[}", "{\"key\":}", "{\"key\":1,}", "[1,]",
                       String(repeating: "[", count: 1000) + "0" + String(repeating: "]", count: 1000)] {
            XCTAssertThrowsError(try ProjectGrantDocument.decode(Data(source.utf8))) { XCTAssertEqual($0 as? ProjectError, .metadataCorrupt) }
        }
    }

    private func record(bookmark: Data = Data("opaque-bookmark".utf8), display: String = "sensitive-project") throws -> ProjectGrantRecord {
        try ProjectGrantRecord(ownerID: profile, revision: 1, bookmark: bookmark, displayName: display, createdAt: time, updatedAt: time)
    }

    private func assertMutation(_ expected: ProjectError, file: StaticString = #filePath, line: UInt = #line,
                                _ mutate: (inout [String: Any]) -> Void) throws {
        let original = try ProjectGrantDocument(profileID: profile, revision: 1, grants: [record()]).encoded()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        mutate(&object)
        let malformed = try JSONSerialization.data(withJSONObject: object)
        XCTAssertThrowsError(try ProjectGrantDocument.decode(malformed), file: file, line: line) {
            XCTAssertEqual($0 as? ProjectError, expected, file: file, line: line)
        }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        XCTAssertThrowsError(try decoder.decode(ProjectGrantDocument.self, from: malformed), file: file, line: line)
    }

    private func assertRecordMutation(_ expected: ProjectError, file: StaticString = #filePath, line: UInt = #line,
                                      _ mutate: (inout [String: Any]) -> Void) throws {
        try assertMutation(expected, file: file, line: line) { object in
            var grants = object["grants"] as! [[String: Any]]; mutate(&grants[0]); object["grants"] = grants
        }
    }
}

extension ProjectGrantModelTests {
    func testSchemaThreePreservesReadWriteAndMigratesLegacyRecordsWithoutAgentReading() throws {
        let grant = try ProjectGrantRecord(ownerID: profile, revision: 1, mode: .readWrite,
            bookmark: Data([2]), displayName: "project", allowsAgentReading: true,
            createdAt: time, updatedAt: time)
        let document = try ProjectGrantDocument(profileID: profile, revision: 1, grants: [grant])
        let current = try ProjectGrantDocument.decode(document.encoded())
        XCTAssertEqual(current.schemaVersion, 3)
        XCTAssertEqual(current.grants[0].mode, .readWrite)
        XCTAssertTrue(current.grants[0].allowsAgentReading)

        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: document.encoded()) as? [String: Any])
        var legacyGrants = legacy["grants"] as! [[String: Any]]
        legacyGrants[0].removeValue(forKey: "allowsAgentReading")
        legacy["grants"] = legacyGrants
        legacy["schemaVersion"] = 2
        let schemaTwo = try ProjectGrantDocument.decode(JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(schemaTwo.schemaVersion, 3)
        XCTAssertEqual(schemaTwo.grants[0].mode, .readWrite)
        XCTAssertFalse(schemaTwo.grants[0].allowsAgentReading,
                       "A legacy remembered bookmark must never silently become model-readable")

        legacyGrants[0]["allowsAgentReading"] = true; legacy["grants"] = legacyGrants
        XCTAssertThrowsError(try ProjectGrantDocument.decode(JSONSerialization.data(withJSONObject: legacy))) {
            XCTAssertEqual($0 as? ProjectError, .metadataCorrupt)
        }
        legacy["schemaVersion"] = 1
        legacy["grants"] = legacyGrants
        XCTAssertThrowsError(try ProjectGrantDocument.decode(JSONSerialization.data(withJSONObject: legacy))) {
            XCTAssertEqual($0 as? ProjectError, .metadataCorrupt)
        }
        legacyGrants[0].removeValue(forKey: "allowsAgentReading"); legacy["grants"] = legacyGrants
        XCTAssertThrowsError(try ProjectGrantDocument.decode(JSONSerialization.data(withJSONObject: legacy))) {
            XCTAssertEqual($0 as? ProjectError, .readOnlyRequired)
        }
        legacyGrants[0]["mode"] = "readOnly"; legacy["grants"] = legacyGrants
        let decoded = try ProjectGrantDocument.decode(JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(decoded.schemaVersion, 3)
        XCTAssertEqual(decoded.grants[0].mode, .readOnly)
        XCTAssertEqual(decoded.grants[0].bookmark, grant.bookmark)
        XCTAssertFalse(decoded.grants[0].allowsAgentReading)
    }
}

import Foundation
import XCTest
@testable import FusionCore

final class GitRepositoryConfigurationTests: XCTestCase {
    private let base = "core.repositoryformatversion\n0\0core.bare\nfalse\0"

    func testCapturedGitWirePreservesValuelessEmptyMultilineAndRepeatedValues() throws {
        // Captured with installed Apple Git 2.50.1 config --file <synthetic>
        // --no-includes --null --list. No user configuration was read.
        let wire = try XCTUnwrap(Data(base64Encoded: "Y29yZS5yZXBvc2l0b3J5Zm9ybWF0dmVyc2lvbgowAGNvcmUuYmFyZQpmYWxzZQBjb3JlLmZpbGVtb2RlCnRydWUAcmVtb3RlLm9yaWdpbi51cmwKaHR0cHM6Ly9leGFtcGxlLmludmFsaWQvcmVwby5naXQAcmVtb3RlLm9yaWdpbi5mZXRjaAorcmVmcy9oZWFkcy8qOnJlZnMvcmVtb3Rlcy9vcmlnaW4vKgByZW1vdGUub3JpZ2luLmZldGNoCityZWZzL3RhZ3MvKjpyZWZzL3RhZ3MvKgBmaXh0dXJlLkNhc2UuU2Vuc2l0aXZlLmZsYWcAZml4dHVyZS5DYXNlLlNlbnNpdGl2ZS5lbXB0eQoAZml4dHVyZS5DYXNlLlNlbnNpdGl2ZS50ZXh0CmxpbmUgb25lCmxpbmUgdHdvAA=="))
        XCTAssertEqual(try GitRepositoryConfiguration.validate(wire), 9)
    }

    func testCaseInsensitiveSectionAndVariableButOpaqueSubsection() throws {
        XCTAssertEqual(try GitRepositoryConfiguration.validate(Data("CoRe.RePoSiToRyFoRmAtVeRsIoN\n0\0CORE.BARE\nOFF\0core.Sub.bare\ntrue\0".utf8)), 3)
        var wire = Data(base.utf8)
        wire.append(Data("fixture.".utf8)); wire.append(0xff)
        wire.append(Data(".key\nprivate\nvalue\0".utf8))
        XCTAssertEqual(try GitRepositoryConfiguration.validate(wire), 3)
    }

    func testRejectsIncludesEvenWhenConditionalOrOverridden() {
        rejects("include.path\nelsewhere\0", .includes)
        rejects("InClUdEiF.gitdir:/repo/.PaTh\nelsewhere\0", .includes)
        rejects("includeIf.gitdir:/repo/.path\0", .includes)
        rejects("include.path\n\0include.path\n\0", .includes)
    }

    func testRejectsAllExternalFilterFormsIncludingDottedOrEmptySubsections() {
        for key in ["filter.fixture.clean", "filter.a.b.smudge", "FiLtEr.X.PrOcEsS", "filter..clean"] {
            rejects(key + "\n\0", .filters)
        }
        XCTAssertNoThrow(try GitRepositoryConfiguration.validate(Data((base + "filter.fixture.required\ntrue\0").utf8)))
    }

    func testRejectsUnsupportedFormatsAndAllExtensions() {
        for value in ["1", "2", "-1", "00", "0x0", "0k", "", "sha256"] {
            assertReject(Data(("core.repositoryformatversion\n" + value + "\0").utf8), .unsupportedFormat)
        }
        assertReject(Data(), .unsupportedFormat)
        assertReject(Data("core.bare\nfalse\0".utf8), .unsupportedFormat)
        rejects("extensions.objectFormat\nsha1\0", .unsupportedFormat)
        rejects("extensions.worktreeConfig\nfalse\0", .unsupportedFormat)
        rejects("extensions.future\0", .unsupportedFormat)
    }

    func testBareSparseAndSplitFlagsUseExplicitBooleanSemantics() throws {
        for value in ["", "0", "false", "NO", "Off"] {
            XCTAssertNoThrow(try GitRepositoryConfiguration.validate(Data(("core.repositoryformatversion\n0\0core.bare\n" + value + "\0core.sparsecheckout\n" + value + "\0core.splitindex\n" + value + "\0").utf8)))
        }
        for (key, error) in [("core.bare", GitRepositoryConfiguration.Rejection.bareRepository),
                             ("core.sparseCheckout", .sparseIndexOrCheckout),
                             ("core.sparseCheckoutCone", .sparseIndexOrCheckout),
                             ("index.sparse", .sparseIndexOrCheckout), ("core.splitIndex", .splitIndex)] {
            for suffix in ["\0", "\nyes\0", "\nON\0", "\ntrue\0", "\n1\0"] {
                assertReject(Data(("core.repositoryformatversion\n0\0" + key + suffix).utf8), error)
            }
            assertReject(Data(("core.repositoryformatversion\n0\0" + key + "\nmaybe\0").utf8), .malformed)
        }
    }

    func testRejectsRedirectedPartialAndSubmoduleConfiguration() {
        rejects("core.worktree\n.\0", .redirectedWorktree)
        rejects("remote.origin.promisor\nfalse\0", .partialClone)
        rejects("remote.a.b.partialCloneFilter\nblob:none\0", .partialClone)
        rejects("submodule.name.url\nhttps://example.invalid\0", .submodules)
    }

    func testDuplicateControlCannotUseLastValueToHideUnsupportedEarlierState() {
        rejects("CORE.REPOSITORYFORMATVERSION\n0\0", .duplicateControl)
        rejects("core.bare\nfalse\0", .duplicateControl)
        rejects("core.splitindex\nfalse\0CORE.splitindex\nfalse\0", .duplicateControl)
        rejects("core.sparsecheckout\nfalse\0core.sparsecheckout\ntrue\0", .duplicateControl)
    }

    func testRejectsTruncatedEmptyAndMalformedKeyRecords() {
        for suffix in ["a.b\nvalue", "\0", "no-section\0", ".name\0", "core.\0", "core.1bad\0", "co re.flag\0", "core.bad_flag\0"] {
            assertReject(Data((base + suffix).utf8), .malformed)
        }
    }

    func testOnlyKeyBytesDrivePolicy() throws {
        XCTAssertEqual(try GitRepositoryConfiguration.validate(Data((base + "fixture.text\ninclude.path\nfilter.x.process\ncore.bare\ntrue\0").utf8)), 3)
        XCTAssertEqual(try GitRepositoryConfiguration.validate(Data((base + "fixture.include.path\nanything\0remote.origin.fetch\nanything\0").utf8)), 4)
    }

    func testExactByteAndEntryLimits() throws {
        let limit = GitRepositoryConfiguration.maximumBytes
        let prefix = Data((base + "fixture.value\n").utf8)
        var wire = prefix
        wire.append(Data(repeating: 97, count: limit - prefix.count - 1)); wire.append(0)
        XCTAssertEqual(try GitRepositoryConfiguration.validate(wire), 3)
        wire.append(0)
        assertReject(wire, .tooLarge)
        let repeated = Data("fixture.multi\nx\0".utf8)
        var entries = Data(base.utf8)
        for _ in 0..<(GitRepositoryConfiguration.maximumEntries - 2) { entries.append(repeated) }
        XCTAssertEqual(try GitRepositoryConfiguration.validate(entries), GitRepositoryConfiguration.maximumEntries)
        entries.append(repeated)
        assertReject(entries, .tooLarge)
    }

    private func rejects(_ suffix: String, _ expected: GitRepositoryConfiguration.Rejection, file: StaticString = #filePath, line: UInt = #line) {
        assertReject(Data((base + suffix).utf8), expected, file: file, line: line)
    }
    private func assertReject(_ wire: Data, _ expected: GitRepositoryConfiguration.Rejection, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try GitRepositoryConfiguration.validate(wire), file: file, line: line) {
            XCTAssertEqual($0 as? GitRepositoryConfiguration.Rejection, expected, file: file, line: line)
        }
    }
}

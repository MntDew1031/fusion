import Foundation
import XCTest
@testable import FusionCore

final class GitRepositoryMutationConfigurationTests: XCTestCase {
    private let base = Data("core.repositoryformatversion\n0\0core.bare\nfalse\0".utf8)

    func testAbsentControlsUseSupportedDefaultsAndReturnOnlyCount() throws {
        XCTAssertEqual(try GitRepositoryConfiguration.validateForIndexMutation(base), 2)
        let wire = data("core.filemode\ntrue\0core.autocrlf\nfalse\0core.ignorestat\nfalse\0")
        XCTAssertEqual(try GitRepositoryConfiguration.validateForIndexMutation(wire), 5)
    }

    func testAutocrlfAndIgnoreStatRequireBooleanFalseIncludingExplicitEmpty() throws {
        for key in ["core.autocrlf", "core.ignorestat"] {
            for value in ["", "false", "NO", "Off", "0"] {
                XCTAssertNoThrow(try GitRepositoryConfiguration.validateForIndexMutation(data(key + "\n" + value + "\0")))
            }
            let rejection: GitRepositoryConfiguration.Rejection = key == "core.autocrlf" ? .contentConversion : .incompatibleIndexFlags
            for suffix in ["\0", "\ntrue\0", "\nYES\0", "\non\0", "\n1\0"] {
                rejects(key + suffix, rejection)
            }
            for value in ["maybe", "false\ntrue", "-1", "2"] {
                rejects(key + "\n" + value + "\0", .malformed)
            }
        }
        rejects("core.autocrlf\ninput\0", .contentConversion)
    }

    func testFileModeRequiresTrueIncludingValuelessAndRefusesFalse() throws {
        for suffix in ["\0", "\ntrue\0", "\nYES\0", "\non\0", "\n1\0"] {
            XCTAssertNoThrow(try GitRepositoryConfiguration.validateForIndexMutation(data("core.filemode" + suffix)))
        }
        for value in ["", "false", "NO", "off", "0"] {
            rejects("core.filemode\n" + value + "\0", .incompatibleFileMode)
        }
        rejects("core.filemode\nmaybe\0", .malformed)
    }

    func testKnownEOLPoliciesAreAdmittedOnlyAsConfigurationNotAttributeProof() throws {
        // git-config(1): eol applies only to text/text=auto files. Separate
        // attribute admission is mandatory even when this call succeeds.
        for value in ["lf", "crlf", "native"] {
            XCTAssertEqual(try GitRepositoryConfiguration.validateForIndexMutation(data("core.eol\n" + value + "\0")), 3)
        }
        for suffix in ["\0", "\n\0", "\nauto\0", "\nlf\ncrlf\0"] {
            rejects("core.eol" + suffix, .malformed)
        }
    }

    func testSafeCRLFSafetyCheckDoesNotEnableConversion() throws {
        for suffix in ["\0", "\n\0", "\ntrue\0", "\nfalse\0", "\nYES\0", "\nOFF\0", "\n1\0", "\n0\0", "\nwarn\0"] {
            XCTAssertNoThrow(try GitRepositoryConfiguration.validateForIndexMutation(data("core.safecrlf" + suffix)))
        }
        rejects("core.safecrlf\nmaybe\0", .malformed)
        rejects("core.safecrlf\nwarn\0core.autocrlf\ninput\0", .contentConversion)
    }

    func testEncodingListIsOpaqueAssignedDataButValuelessIsMalformed() throws {
        // The list checks only a working-tree-encoding attribute, which must
        // separately be excluded. No encoding decoder or execution is admitted.
        for value in ["", "SHIFT-JIS", "UTF-16, SHIFT-JIS", "UTF-8\tISO-8859-1\nUTF-16", "future-encoding"] {
            XCTAssertEqual(try GitRepositoryConfiguration.validateForIndexMutation(data("core.checkRoundtripEncoding\n" + value + "\0")), 3)
        }
        var opaque = data("core.checkRoundtripEncoding\n")
        opaque.append(0xff); opaque.append(0)
        XCTAssertEqual(try GitRepositoryConfiguration.validateForIndexMutation(opaque), 3)
        rejects("core.checkRoundtripEncoding\0", .malformed)
    }

    func testDuplicateMutationControlsRefuseEvenIdenticalBenignOverrides() throws {
        for (key, value) in [("core.autocrlf", "false"), ("core.filemode", "true"),
                             ("core.ignorestat", "false"), ("core.eol", "lf"),
                             ("core.safecrlf", "warn"), ("core.checkroundtripencoding", "")] {
            let suffix = key + "\n" + value + "\0" + key.uppercased() + "\n" + value + "\0"
            rejects(suffix, .duplicateControl)
            // Read-only configuration admission retains its original behavior.
            XCTAssertEqual(try GitRepositoryConfiguration.validate(data(suffix)), 4)
        }
        rejects("core.autocrlf\nfalse\0CORE.AUTOCRLF\ntrue\0", .duplicateControl)
        // Any redirect is refused at its first occurrence; no last-value escape.
        rejects("core.attributesFile\n\0core.attributesFile\nelsewhere\0", .attributesSource)
    }

    func testAttributesSourceRedirectsRefuseAndReadModeRemainsUnchanged() throws {
        for suffix in ["\0", "\n\0", "\n/dev/null\0", "\n../attrs\0"] {
            rejects("core.attributesFile" + suffix, .attributesSource)
        }
        for suffix in ["core.autocrlf\ninput\0", "core.filemode\nfalse\0", "core.ignorestat\ntrue\0",
                       "core.eol\nunknown\0", "core.safecrlf\nunknown\0",
                       "core.checkRoundtripEncoding\0", "core.attributesFile\nelsewhere\0"] {
            XCTAssertEqual(try GitRepositoryConfiguration.validate(data(suffix)), 3)
        }
    }

    func testOnlyExactKeysDriveMutationPolicyWithoutSubsectionOrValueLookalikes() throws {
        let suffix = "CoRe.FiLeMoDe\nON\0core.Sub.filemode\nfalse\0core.Sub.autocrlf\ntrue\0" +
            "core.Sub.attributesfile\nelsewhere\0fixture.text\ncore.autocrlf\ntrue\0"
        XCTAssertEqual(try GitRepositoryConfiguration.validateForIndexMutation(data(suffix)), 7)
        var wire = data("core.")
        wire.append(0xff)
        wire.append(Data(".autocrlf\ntrue\0".utf8))
        XCTAssertEqual(try GitRepositoryConfiguration.validateForIndexMutation(wire), 3)
    }

    func testSharedReadRejectionsRemainMandatoryForMutationAdmission() {
        for (suffix, rejection) in [("include.path\nelsewhere\0", GitRepositoryConfiguration.Rejection.includes),
                                    ("includeIf.gitdir:/repo/.path\nelsewhere\0", .includes),
                                    ("filter.a.b.clean\ncommand\0", .filters),
                                    ("filter..smudge\0", .filters),
                                    ("filter.fixture.process\ncommand\0", .filters),
                                    ("core.worktree\n.\0", .redirectedWorktree),
                                    ("core.splitindex\ntrue\0", .splitIndex),
                                    ("index.sparse\ntrue\0", .sparseIndexOrCheckout),
                                    ("extensions.objectFormat\nsha1\0", .unsupportedFormat),
                                    ("remote.origin.promisor\nfalse\0", .partialClone),
                                    ("submodule.fixture.url\nignored\0", .submodules)] {
            rejects(suffix, rejection)
        }
        assertReject(Data(), .unsupportedFormat)
        assertReject(Data("core.repositoryformatversion\n1\0".utf8), .unsupportedFormat)
        assertReject(Data("core.repositoryformatversion\n0\0core.bare\ntrue\0".utf8), .bareRepository)
    }

    func testSharedFramingRefusesMalformedMutationWire() {
        for suffix in ["core.autocrlf\nfalse", "\0", "core.\0", "co re.filemode\ntrue\0", "core.bad_flag\0"] {
            rejects(suffix, .malformed)
        }
    }

    func testMutationAdmissionUsesSameExactByteAndEntryBounds() throws {
        var bytes = data("core.checkRoundtripEncoding\n")
        bytes.append(Data(repeating: 97, count: GitRepositoryConfiguration.maximumBytes - bytes.count - 1))
        bytes.append(0)
        XCTAssertEqual(try GitRepositoryConfiguration.validateForIndexMutation(bytes), 3)
        bytes.append(0)
        assertReject(bytes, .tooLarge)
        var entries = base
        let record = Data("fixture.multi\nx\0".utf8)
        for _ in 0..<(GitRepositoryConfiguration.maximumEntries - 2) { entries.append(record) }
        XCTAssertEqual(try GitRepositoryConfiguration.validateForIndexMutation(entries), GitRepositoryConfiguration.maximumEntries)
        entries.append(record)
        assertReject(entries, .tooLarge)
    }

    private func data(_ suffix: String) -> Data { base + Data(suffix.utf8) }
    private func rejects(_ suffix: String, _ expected: GitRepositoryConfiguration.Rejection, file: StaticString = #filePath, line: UInt = #line) {
        assertReject(data(suffix), expected, file: file, line: line)
    }
    private func assertReject(_ wire: Data, _ expected: GitRepositoryConfiguration.Rejection, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try GitRepositoryConfiguration.validateForIndexMutation(wire), file: file, line: line) {
            XCTAssertEqual($0 as? GitRepositoryConfiguration.Rejection, expected, file: file, line: line)
        }
    }
}

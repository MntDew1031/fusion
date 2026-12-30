import os
import CryptoKit
import Darwin
import Foundation
import Security
import XCTest
@testable import FusionMac

final class NativeVendorPackageTests: XCTestCase {
    private let bytes = Data("synthetic package file".utf8)

    func testCopiesDeclaredPackageAndKeepsUsingItAfterSourceDisappears() throws {
        try fixture { root, source, pins in
            let selected = try pins.prepare(from: source, under: root, signature: accept)
            XCTAssertEqual(selected.path, root.appendingPathComponent("1.2.3/bin/tool").path)
            XCTAssertEqual(try Data(contentsOf: selected), bytes)
            try FileManager.default.removeItem(at: source)
            let retained = try pins.prepare(from: source, under: root, signature: accept)
            XCTAssertEqual(retained, selected)
            XCTAssertEqual(try Data(contentsOf: retained), bytes)
        }
    }

    func testWrongChecksumAndWrongTeamNeverPublish() throws {
        try fixture { root, source, pins in
            XCTAssertThrowsError(try pins.prepare(from: source, under: root, signature: { _, team in team == "WRONGTEAM1" }))
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("1.2.3").path))
            try Data(repeating: 65, count: bytes.count).write(to: source.appendingPathComponent("bin/tool"))
            XCTAssertThrowsError(try pins.prepare(from: source, under: root, signature: accept))
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("1.2.3").path))
        }
    }

    func testMissingDeclaredSourceHasAnActionableCommandAndInvokesNoSignatureVerifier() throws {
        try fixture { root, source, pins in
            try FileManager.default.removeItem(at: source)
            XCTAssertThrowsError(try pins.prepare(from: source, under: root, signature: { _, _ in
                XCTFail("Missing source must never be opened as executable")
                return true
            })) { XCTAssertEqual($0 as? NativeVendorPrograms.Failure, .missing) }
            XCTAssertEqual(pins.missingMessage, "Fusion needs Tool 1.2.3. Run: install tool 1.2.3")
        }
    }

    func testRetainsOlderPrivateVersionsWhileAdmittedClientsMayStillUseThem() throws {
        try fixture { root, source, pins in
            let obsolete = root.appendingPathComponent("1.2.2", isDirectory: true)
            let unrelated = root.appendingPathComponent("Keep", isDirectory: true)
            for url in [obsolete, unrelated] {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }
            _ = try pins.prepare(from: source, under: root, signature: accept)
            XCTAssertTrue(FileManager.default.fileExists(atPath: obsolete.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        }
    }

    func testRefusesSymlinksAndUnexpectedPackageFiles() throws {
        try fixture { root, source, pins in
            let executable = source.appendingPathComponent("bin/tool")
            let spare = source.appendingPathComponent("spare")
            try FileManager.default.moveItem(at: executable, to: spare)
            try FileManager.default.createSymbolicLink(at: executable, withDestinationURL: spare)
            XCTAssertThrowsError(try pins.prepare(from: source, under: root, signature: accept))
            try FileManager.default.removeItem(at: executable)
            try FileManager.default.moveItem(at: spare, to: executable)
            try bytes.write(to: source.appendingPathComponent("unexpected"))
            XCTAssertThrowsError(try pins.prepare(from: source, under: root, signature: accept))
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("1.2.3").path))
        }
    }

    func testReplacingPrivateDirectoryDuringVerificationCannotPublishIntoReplacement() throws {
        try fixture { root, source, pins in
            let moved = root.deletingLastPathComponent().appendingPathComponent("moved")
            var swapped = false
            XCTAssertThrowsError(try pins.prepare(from: source, under: root, signature: { _, _ in
                guard !swapped else { return true }
                do {
                    try FileManager.default.moveItem(at: root, to: moved)
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
                    try bytes.write(to: root.appendingPathComponent("keep"))
                    swapped = true
                    return true
                } catch {
                    XCTFail("Fixture could not replace private directory")
                    return false
                }
            }))
            XCTAssertTrue(swapped)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["keep"])
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: moved.path).isEmpty)
        }
    }

    func testBootstrapUsesWitnessedHomeAndOnlyTheExactPrivatePins() throws {
        try withSyntheticHome { home in
            let witness = { home.path }
            let otherOwner = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            var directory = stat()
            XCTAssertEqual(lstat(otherOwner.path, &directory), 0)
            XCTAssertNotEqual(directory.st_uid, getuid(), "The owner guard requires a differently owned control directory")
            for vendor in [NativeVendorExec.Vendor.codex, .claude] {
                let executable = NativeVendorPrograms.privateExecutable(for: vendor, home: home)
                XCTAssertTrue(NativeVendorExec.bootstrapTarget(home: home.path, path: executable.path,
                    accountHomeLookup: witness))
                XCTAssertFalse(NativeVendorExec.bootstrapTarget(home: home.path, path: executable.path + ".other",
                    accountHomeLookup: witness))
                XCTAssertFalse(NativeVendorExec.bootstrapTarget(home: home.path + "/..", path: executable.path,
                    accountHomeLookup: witness))
                XCTAssertFalse(NativeVendorExec.bootstrapTarget(home: otherOwner.path, path: executable.path,
                    accountHomeLookup: witness))
                let otherPath = NativeVendorPrograms.privateExecutable(for: vendor, home: otherOwner).path
                XCTAssertFalse(NativeVendorExec.bootstrapTarget(home: otherOwner.path, path: otherPath,
                    accountHomeLookup: { otherOwner.path }), "Matching witness and pin do not grant another owner's directory")
                XCTAssertFalse(NativeVendorExec.bootstrapTarget(home: home.path, path: executable.path,
                    accountHomeLookup: { otherOwner.path }), "The witness must match the supplied directory")
            }
        }
    }

    func testBootstrapDefaultLookupRefusesSyntheticHome() throws {
        try withSyntheticHome { home in
            XCTAssertNotNil(getpwuid(getuid()), "An actual account record is required to prove default witness rejection")
            for vendor in [NativeVendorExec.Vendor.codex, .claude] {
                let executable = NativeVendorPrograms.privateExecutable(for: vendor, home: home)
                XCTAssertFalse(NativeVendorExec.bootstrapTarget(home: home.path, path: executable.path))
            }
        }
    }

    func testExecutableUnsignedResourceCannotBeCopied() throws {
        try fixture { root, source, pins in
            let unsigned = NativeVendorPackage(name: pins.name, version: pins.version, team: pins.team,
                executable: pins.executable, installCommand: pins.installCommand, singleFileSource: false,
                files: pins.files.map { .init(path: $0.path, byteCount: $0.byteCount, digest: $0.digest, signed: false) })
            XCTAssertThrowsError(try unsigned.prepare(from: source, under: root, signature: accept))
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("1.2.3").path))
        }
    }

    func testInvalidVersionCannotBecomePrivateDirectoryName() throws {
        try fixture { root, source, pins in
            let invalid = NativeVendorPackage(name: pins.name, version: "not-a-version", team: pins.team,
                executable: pins.executable, installCommand: pins.installCommand,
                singleFileSource: false, files: pins.files)
            XCTAssertThrowsError(try invalid.prepare(from: source, under: root, signature: accept))
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("not-a-version").path))
        }
    }

    func testHardlinkedSourceCannotBeCopied() throws {
        try fixture { root, source, pins in
            let alias = root.deletingLastPathComponent().appendingPathComponent("hardlink")
            XCTAssertEqual(link(source.appendingPathComponent("bin/tool").path, alias.path), 0)
            XCTAssertThrowsError(try pins.prepare(from: source, under: root, signature: accept))
        }
    }

    func testSourceTamperDuringSignatureVerificationCannotPublish() throws {
        try fixture { root, source, pins in
            var changed = false
            XCTAssertThrowsError(try pins.prepare(from: source, under: root, signature: { url, _ in
                if !changed {
                    changed = true
                    try? Data(repeating: 90, count: self.bytes.count).write(to: url)
                }
                return true
            }))
            XCTAssertTrue(changed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("1.2.3").path))
        }
    }

    func testUnsignedSyntheticFileCannotPassRealVendorSignatureVerification() throws {
        try fixture { _, source, _ in
            let file = source.appendingPathComponent("bin/tool")
            for team in ["2DC432GLL2", "Q6L2SF6YDW", "WRONGTEAM1"] {
                XCTAssertFalse(signatureOffMain(file, team: team))
            }
        }
    }

    func testRuntimeSnapshotCopiesMultipleVersionsWithoutReleaseDigests() throws {
        try fixture { root, source, template in
            let executable = source.appendingPathComponent("bin/tool")
            let image = syntheticMachO()
            try image.write(to: executable)
            let resource = source.appendingPathComponent("resource.json")
            try Data("{\"version\":\"1.2.3\"}".utf8).write(to: resource)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: resource.path)
            for version in ["1.2.3", "1.3.0"] {
                let snapshot = try template.inspect(from: source, version: version, signature: accept)
                XCTAssertEqual(snapshot.files.count, 2)
                let copied = try snapshot.prepare(from: source, under: root, signature: accept)
                XCTAssertEqual(try Data(contentsOf: copied), image)
                let copiedResource = root.appendingPathComponent(version + "/resource.json")
                var info = stat()
                XCTAssertEqual(lstat(copiedResource.path, &info), 0)
                XCTAssertEqual(info.st_mode & 0o777, 0o400)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("1.2.3/bin/tool").path))
        }
    }

    func testExecutableModeJSONSourceInspectionCopiesAsPrivateReadOnlyResource() throws {
        try fixture { root, source, template in
            try syntheticMachO().write(to: source.appendingPathComponent("bin/tool"))
            let resource = source.appendingPathComponent("codex-resources/voice/runtime.json")
            try FileManager.default.createDirectory(at: resource.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o755])
            let json = Data("{\"synthetic\":true}".utf8)
            try json.write(to: resource)
            XCTAssertEqual(chmod(resource.path, 0o755), 0)
            let snapshot = try template.inspect(from: source, version: "0.174.0", signature: accept)
            let resourcePin = try XCTUnwrap(snapshot.files.first { $0.path == "codex-resources/voice/runtime.json" })
            XCTAssertFalse(resourcePin.signed, "Resource mode never grants map-exec authority")
            let selected = try snapshot.prepare(from: source, under: root, signature: accept)
            let program = NativeVendorProgram(executable: selected, version: snapshot.version,
                origin: "Synthetic", packageSnapshot: snapshot)
            XCTAssertEqual(program.signedRelativePaths, ["bin/tool"])
            let copied = root.appendingPathComponent("0.174.0/codex-resources/voice/runtime.json")
            var info = stat()
            XCTAssertEqual(lstat(copied.path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o777, 0o400)
            XCTAssertEqual(try Data(contentsOf: copied), json)
        }
    }

    func testExecutableModeSourceCopyIsAllowedButPrivateResourceModeRemainsStrict() throws {
        try fixture { root, source, template in
            try syntheticMachO().write(to: source.appendingPathComponent("bin/tool"))
            let resource = source.appendingPathComponent("runtime.json")
            let json = Data("{\"synthetic\":true}".utf8)
            try json.write(to: resource)
            XCTAssertEqual(chmod(resource.path, 0o600), 0)
            let snapshot = try template.inspect(from: source, version: "0.174.0", signature: accept)
            XCTAssertEqual(chmod(resource.path, 0o755), 0)
            let selected = try snapshot.prepare(from: source, under: root, signature: accept)
            let copied = root.appendingPathComponent("0.174.0/runtime.json")
            XCTAssertEqual(try snapshot.resource("runtime.json", beside: selected, maximum: 1024), json)
            XCTAssertEqual(chmod(copied.path, 0o500), 0)
            XCTAssertThrowsError(try snapshot.prepare(from: source, under: root, signature: accept))
            XCTAssertThrowsError(try snapshot.resource("runtime.json", beside: selected, maximum: 1024))
            XCTAssertEqual(try Data(contentsOf: copied), json, "Never replace a rejected occupied private snapshot")
        }
    }

    func testExecutableModeShebangResourceRemainsRejectedWithSafeCandidateDiagnostic() throws {
        try fixture { root, source, template in
            try syntheticMachO().write(to: source.appendingPathComponent("bin/tool"))
            let relative = "codex-resources/voice/runtime.json"
            let resource = source.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: resource.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o755])
            try Data("#!/bin/sh\nprintf forbidden\n".utf8).write(to: resource)
            XCTAssertEqual(chmod(resource.path, 0o755), 0)
            XCTAssertThrowsError(try NativeVendorPrograms.verifyingCandidate(version: "0.174.0") {
                try template.inspect(from: source, version: "0.174.0", signature: accept)
            }) { error in
                guard let rejection = error as? NativeVendorPrograms.CandidateRejection else {
                    return XCTFail("The newest candidate must report typed safe package diagnostics")
                }
                XCTAssertEqual(rejection.version, "0.174.0")
                XCTAssertEqual(rejection.relativePath, relative)
                XCTAssertEqual(rejection.reason, .unsignedExecutableContent)
                XCTAssertEqual(rejection.status.installedVersion, "0.174.0")
                XCTAssertEqual(rejection.status.reason, relative + ": Unsigned executable content is not permitted.")
                XCTAssertFalse(rejection.status.reason?.contains(source.path) == true)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("0.174.0").path))
        }
    }

    func testUnsignedResourcesCannotSmuggleScriptsLibrariesOrMachOIntoSourceCopy() throws {
        for (name, contents, mode) in [
            ("runtime.json", Data("#!/bin/sh\nprintf forbidden\n".utf8), mode_t(0o755)),
            ("helper.DYLIB", Data("unsigned library-shaped resource".utf8), mode_t(0o755)),
            ("runtime.json", syntheticMachO(), mode_t(0o600))
        ] {
            try fixture { root, source, template in
                let image = syntheticMachO()
                try image.write(to: source.appendingPathComponent("bin/tool"))
                let resource = source.appendingPathComponent(name)
                try contents.write(to: resource)
                XCTAssertEqual(chmod(resource.path, mode), 0)
                let snapshot = NativeVendorPackage(name: template.name, version: "0.174.0", team: template.team,
                    executable: template.executable, installCommand: template.installCommand, singleFileSource: false,
                    files: [("bin/tool", image, true), (name, contents, false)].map { path, data, signed in
                        .init(path: path, byteCount: data.count,
                            digest: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), signed: signed)
                    })
                XCTAssertThrowsError(try snapshot.prepare(from: source, under: root, signature: accept))
                XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("0.174.0").path))
            }
        }
    }

    func testNonExecutableShebangResourceKeepsPreviousAdmissionAndCopiesAsReadOnlyData() throws {
        try fixture { root, source, template in
            try syntheticMachO().write(to: source.appendingPathComponent("bin/tool"))
            let resource = source.appendingPathComponent("script-data.txt")
            let data = Data("#!/bin/sh\nsynthetic data, never executed\n".utf8)
            try data.write(to: resource)
            XCTAssertEqual(chmod(resource.path, 0o644), 0)
            let snapshot = try template.inspect(from: source, version: "0.174.0", signature: accept)
            XCTAssertFalse(try XCTUnwrap(snapshot.files.first { $0.path == "script-data.txt" }).signed)
            let selected = try snapshot.prepare(from: source, under: root, signature: accept)
            let copied = root.appendingPathComponent("0.174.0/script-data.txt")
            var info = stat()
            XCTAssertEqual(lstat(copied.path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o777, 0o400)
            XCTAssertEqual(try snapshot.resource("script-data.txt", beside: selected, maximum: 1024), data)
        }
    }

    func testSourceLinksAndUnsafeMetadataReportOnlySafeRelativeCandidatePaths() throws {
        for kind in ["file-link", "directory-link", "file-mode", "directory-mode", "copy-link"] {
            try fixture { root, source, template in
                try syntheticMachO().write(to: source.appendingPathComponent("bin/tool"))
                let directory = source.appendingPathComponent("resources", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
                let resource = directory.appendingPathComponent("runtime.json")
                let data = Data("{\"synthetic\":true}".utf8)
                try data.write(to: resource)
                XCTAssertEqual(chmod(resource.path, 0o600), 0)
                let snapshot = try template.inspect(from: source, version: "0.174.0", signature: accept)
                let expected = kind.hasPrefix("directory") ? "resources" : "resources/runtime.json"
                if kind == "file-mode" { XCTAssertEqual(chmod(resource.path, 0o666), 0) }
                else if kind == "directory-mode" { XCTAssertEqual(chmod(directory.path, 0o777), 0) }
                else {
                    let linked = kind == "directory-link" ? directory : resource
                    let outside = root.appendingPathComponent("synthetic-link-target")
                    try FileManager.default.moveItem(at: linked, to: outside)
                    try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: outside)
                }
                XCTAssertThrowsError(try NativeVendorPrograms.verifyingCandidate(version: "0.174.0") {
                    if kind == "copy-link" {
                        _ = try snapshot.prepare(from: source, under: root, signature: accept)
                    } else {
                        _ = try template.inspect(from: source, version: "0.174.0", signature: accept)
                    }
                }) { error in
                    guard let rejection = error as? NativeVendorPrograms.CandidateRejection else {
                        return XCTFail("Expected safe newest-candidate rejection")
                    }
                    XCTAssertEqual(rejection.version, "0.174.0")
                    XCTAssertEqual(rejection.relativePath, expected)
                    XCTAssertEqual(rejection.reason, .unsafeMetadata)
                    XCTAssertEqual(rejection.status.reason, expected + ": The package file has unsafe metadata.")
                    XCTAssertFalse(rejection.errorDescription?.contains(source.path) == true)
                    XCTAssertFalse(rejection.errorDescription?.contains(root.path) == true)
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("0.174.0").path))
            }
        }
    }

    func testStagedResourceExecuteModeIsRejectedBeforePublication() throws {
        try fixture { root, source, template in
            try syntheticMachO().write(to: source.appendingPathComponent("bin/tool"))
            let resource = source.appendingPathComponent("runtime.json")
            try Data("{\"synthetic\":true}".utf8).write(to: resource)
            XCTAssertEqual(chmod(resource.path, 0o600), 0)
            let snapshot = try template.inspect(from: source, version: "0.174.0", signature: accept)
            var changedStage = false
            XCTAssertThrowsError(try snapshot.prepare(from: source, under: root, signature: { url, team in
                if url.path.contains("/.stage-"), url.lastPathComponent == "tool" {
                    let staged = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("runtime.json")
                    XCTAssertEqual(chmod(staged.path, 0o755), 0)
                    changedStage = true
                }
                return team == "SYNTHETIC0"
            }))
            XCTAssertTrue(changedStage)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("0.174.0").path))
        }
    }

    func testEveryMachOSliceAndHelperRequiresVendorSignature() throws {
        try fixture { root, source, template in
            try syntheticMachO().write(to: source.appendingPathComponent("bin/tool"))
            let helper = source.appendingPathComponent("helper.dylib")
            try syntheticMachO(type: 6).write(to: helper)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: helper.path)
            var observed = Set<String>()
            XCTAssertThrowsError(try template.inspect(from: source, version: "1.2.3", signature: { url, team in
                XCTAssertEqual(team, "SYNTHETIC0")
                observed.insert(url.lastPathComponent)
                return url.lastPathComponent != "helper.dylib"
            }))
            XCTAssertEqual(observed, ["tool", "helper.dylib"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("1.2.3").path))
            try Data("not a Mach-O library".utf8).write(to: helper)
            XCTAssertThrowsError(try template.inspect(from: source, version: "1.2.3", signature: accept))
        }
    }

    func testModifiedPrivateHelperFailsClosedWithoutReplacingActiveSnapshot() throws {
        try fixture { root, source, template in
            try syntheticMachO().write(to: source.appendingPathComponent("bin/tool"))
            let helper = source.appendingPathComponent("helper.dylib")
            try syntheticMachO(type: 6).write(to: helper)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: helper.path)
            let snapshot = try template.inspect(from: source, version: "1.2.3", signature: accept)
            _ = try snapshot.prepare(from: source, under: root, signature: accept)
            let copied = root.appendingPathComponent("1.2.3/helper.dylib")
            XCTAssertEqual(chmod(copied.path, 0o700), 0)
            let tampered = Data("modified private helper".utf8)
            try tampered.write(to: copied)
            XCTAssertThrowsError(try snapshot.prepare(from: source, under: root, signature: accept))
            XCTAssertEqual(try Data(contentsOf: copied), tampered)
        }
    }

    func testSnapshotRejectsMalformedMachOAndOversizedSource() throws {
        try fixture { _, source, template in
            let executable = source.appendingPathComponent("bin/tool")
            try Data([0xcf, 0xfa, 0xed, 0xfe]).write(to: executable)
            XCTAssertThrowsError(try template.inspect(from: source, version: "1.2.3", signature: accept))
            try syntheticMachO().write(to: executable)
            XCTAssertEqual(truncate(executable.path, 512 * 1024 * 1024 + 1), 0)
            XCTAssertThrowsError(try template.inspect(from: source, version: "1.2.3", signature: accept))
        }
    }

    func testManifestRejectsTraversalAndControlCharacters() throws {
        try fixture { root, source, template in
            for path in ["../tool", "/tool", "bin/../tool", "bin/too\nl", "bin/tool\"", "bin//tool"] {
                let invalid = NativeVendorPackage(name: template.name, version: template.version, team: template.team,
                    executable: path, installCommand: template.installCommand, singleFileSource: false,
                    files: [.init(path: path, byteCount: bytes.count, digest: template.files[0].digest, signed: true)])
                XCTAssertThrowsError(try invalid.prepare(from: source, under: root, signature: accept))
            }
        }
    }

    func testDiscoveryUsesBoundedCanonicalVersionsAndRejectsSymlinkEntries() throws {
        try withSyntheticHome { home in
            for version in ["0.9.0", "0.10.0", "01.2.3", "latest"] {
                try FileManager.default.createDirectory(at: home.appendingPathComponent(version), withIntermediateDirectories: false,
                                                       attributes: [.posixPermissions: 0o700])
            }
            XCTAssertEqual(try NativeVendorPrograms.installedCandidates(in: [home], singleFile: false).map(\.version),
                           ["0.10.0", "0.9.0"])
            try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("0.11.0"),
                                                       withDestinationURL: home.appendingPathComponent("0.10.0"))
            XCTAssertThrowsError(try NativeVendorPrograms.installedCandidates(in: [home], singleFile: false))
        }
    }

    func testVersionOutputCannotSmuggleHintsOrMultipleVersions() {
        XCTAssertEqual(NativeVendorPrograms.verifiedVersion("codex-cli 0.170.0\n", vendor: .codex), "0.170.0")
        XCTAssertEqual(NativeVendorPrograms.verifiedVersion("2.1.319 (Claude Code)\n", vendor: .claude), "2.1.319")
        for output in ["0.170.0", "codex-cli 00.170.0", "codex-cli 0.170.0\ncodex-cli 0.169.0", "codex-cli 0.170.0 extra"] {
            XCTAssertNil(NativeVendorPrograms.verifiedVersion(output, vendor: .codex))
        }
    }

    func testProbeAdmissionCannotOverlapAndRecoversAfterOwnedCompletion() async throws {
        let state = PackageProbeFixtureState()
        let program = NativeVendorProgram(executable: URL(fileURLWithPath: "/bin/bash"), version: "1.2.3", origin: "Fixture")
        let first = Task.detached {
            try NativeVendorPrograms.probeForTesting(program,
                arguments: ["-c", "printf ready > \"$TMPDIR/ready\"; while [ ! -f \"$TMPDIR/release\" ]; do :; done; printf ok"],
                observeRoot: { state.root = $0 })
        }
        var root: URL?
        for _ in 0..<200 {
            if let observed = state.root { root = observed; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let root else {
            first.cancel()
            _ = try? await first.value
            XCTFail("Probe did not publish its controlled scratch root")
            return
        }
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("ready").path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("ready").path))
        XCTAssertNoThrow(try NativeVendorPrograms.requireKnownProbeOwnership(),
                         "An ordinary owned background probe must not reject an already-selected runtime launch")
        XCTAssertThrowsError(try NativeVendorPrograms.probeForTesting(program,
            arguments: ["-c", "printf unexpected"], observeRoot: { _ in XCTFail("An active probe must retain admission") })) {
            XCTAssertEqual($0 as? NativeVendorPrograms.Failure, .probeUnsettled)
        }
        try Data().write(to: root.appendingPathComponent("release"))
        let result = try await first.value
        XCTAssertEqual(result, "ok")
        XCTAssertEqual(try NativeVendorPrograms.probeForTesting(program,
            arguments: ["-c", "printf settled"], observeRoot: { _ in }), "settled")
    }

    func testActualAdHocSignedDisposableImageCannotImpersonateEitherVendor() throws {
        try withSyntheticHome { home in
            let image = home.appendingPathComponent("ad-hoc-fixture")
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: image)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: image.path)
            let signing = Process()
            signing.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            signing.arguments = ["--force", "--sign", "-", "--timestamp=none", image.path]
            signing.standardOutput = FileHandle.nullDevice
            signing.standardError = FileHandle.nullDevice
            try signing.run()
            signing.waitUntilExit()
            XCTAssertEqual(signing.terminationStatus, 0)
            var code: SecStaticCode?, information: CFDictionary?
            XCTAssertEqual(SecStaticCodeCreateWithPath(image as CFURL, [], &code), errSecSuccess)
            let staticCode = try XCTUnwrap(code)
            XCTAssertEqual(SecCodeCopySigningInformation(staticCode,
                SecCSFlags(rawValue: kSecCSSigningInformation), &information), errSecSuccess)
            let dictionary = try XCTUnwrap(information) as NSDictionary
            let flags = try XCTUnwrap(dictionary[kSecCodeInfoFlags] as? NSNumber)
            XCTAssertNotEqual(flags.uint32Value & 0x0002, 0, "CS_ADHOC must be set on the disposable fixture")
            XCTAssertFalse(signatureOffMain(image, team: "2DC432GLL2"))
            XCTAssertFalse(signatureOffMain(image, team: "Q6L2SF6YDW"))
        }
    }

    func testUniversalPreflightEnumeratesEverySliceAndRejectsOverlappingSlices() throws {
        try withSyntheticHome { home in
            let image = home.appendingPathComponent("universal-fixture")
            func universal(secondOffset: UInt32) -> Data {
                let table: [UInt32] = [0xcafebabe, 2,
                    0x0100000c, 0, 48, 32, 0,
                    0x01000007, 3, secondOffset, 32, 0]
                var data = Data(table.flatMap { word in (0..<4).reversed().map { UInt8(truncatingIfNeeded: word >> ($0 * 8)) } })
                data.append(syntheticMachO())
                data.append(syntheticMachO(cpu: 0x01000007, subtype: 3))
                return data
            }
            try universal(secondOffset: 80).write(to: image)
            let descriptor = try AgentWorkspaceDescriptor(open(image.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC))
            let slices = try XCTUnwrap(NativeVendorPackage.machArchitectures(descriptor))
            XCTAssertEqual(slices.map(\.cpu), [0x0100000c, 0x01000007])
            XCTAssertTrue(slices.allSatisfy(\.executable))
            try universal(secondOffset: 48).write(to: image)
            XCTAssertThrowsError(try NativeVendorPackage.machArchitectures(descriptor))
            XCTAssertFalse(signatureOffMain(image, team: "2DC432GLL2"))
        }
    }

    private func syntheticMachO(type: UInt32 = 2, cpu: UInt32 = 0x0100000c, subtype: UInt32 = 0) -> Data {
        let words: [UInt32] = [0xfeedfacf, cpu, subtype, type, 0, 0, 0, 0]
        return Data(words.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> ($0 * 8)) } })
    }

    private func signatureOffMain(_ executable: URL, team: String) -> Bool {
        NativeVendorSignatureTestWorker.check(executable, team: team)
    }

    private func withSyntheticHome(_ check: (URL) throws -> Void) throws {
        let home = URL(fileURLWithPath: "/private/tmp/fusion-bootstrap-home-" + UUID().uuidString,
                       isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.trashItem(at: home, resultingItemURL: nil) }
        try check(home)
    }

    func testLargePackageVerificationKeepsMemoryPeakBoundedAndStillRefusesTamper() async throws {
        let fileBytes = 350 * 1024 * 1024
        let parent = URL(fileURLWithPath: "/private/tmp/fusion-vendor-mem-" + UUID().uuidString, isDirectory: true)
        let source = parent.appendingPathComponent("source", isDirectory: true)
        let bin = source.appendingPathComponent("bin", isDirectory: true)
        let root = parent.appendingPathComponent("private", isDirectory: true)
        for dir in [parent, source, bin, root] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        defer { try? FileManager.default.removeItem(at: parent) }

        let executable = bin.appendingPathComponent("tool")
        let fd = open(executable.path, O_CREAT | O_EXCL | O_RDWR, 0o700)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var hash = SHA256()
        var chunk = [UInt8](repeating: 0x5A, count: 1_048_576)
        var written = 0
        while written < fileBytes {
            let count = min(chunk.count, fileBytes - written)
            chunk[0] = UInt8(truncatingIfNeeded: written >> 20)
            let n = chunk.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, count) }
            XCTAssertEqual(n, count)
            chunk.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(start: $0.baseAddress, count: count)) }
            written += count
        }
        Darwin.close(fd)
        let expectedDigest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        let pins = NativeVendorPackage(name: "Tool", version: "1.2.3", team: "SYNTHETIC0",
                                       executable: "bin/tool", installCommand: "install tool 1.2.3",
                                       singleFileSource: false, files: [
                                           .init(path: "bin/tool", byteCount: fileBytes, digest: expectedDigest, signed: true)
                                       ])

        func physFootprintBytes() -> UInt64 {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return kr == KERN_SUCCESS ? info.phys_footprint : 0
        }

        let startBytes = physFootprintBytes()
        let result = try await Task.detached(priority: .utility) { () -> (UInt64, URL) in
            var peak = startBytes
            let prepared = try pins.prepare(from: source, under: root, signature: { _, team in team == "SYNTHETIC0" })
            peak = max(peak, physFootprintBytes())
            return (peak, prepared)
        }.value
        let deltaMB = Double(result.0 > startBytes ? result.0 - startBytes : 0) / (1024.0 * 1024.0)
        print(String(format: "VENDOR_MEM_PEAK start=%.1fMB peak=%.1fMB delta=%.1fMB",
                     Double(startBytes) / (1024.0 * 1024.0), Double(result.0) / (1024.0 * 1024.0), deltaMB))
        XCTAssertLessThan(deltaMB, 300.0, "Memory peak during vendor check exceeded 300 MB: \(deltaMB) MB")

        // Strictness check: flipping 1 byte in the source must still be refused.
        let tamperFD = open(executable.path, O_RDWR)
        XCTAssertGreaterThanOrEqual(tamperFD, 0)
        var flipped: UInt8 = 0xAA
        XCTAssertEqual(pwrite(tamperFD, &flipped, 1, 1024), 1)
        Darwin.close(tamperFD)
        let root2 = parent.appendingPathComponent("private2", isDirectory: true)
        try FileManager.default.createDirectory(at: root2, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try pins.prepare(from: source, under: root2, signature: { _, team in team == "SYNTHETIC0" }))
    }

    @MainActor func testOpeningChatFiveTimesStartsNoNewVendorCheck() async {
        let counter = OSAllocatedUnfairLock(initialState: 0)
        let settings = NativeVendorProgramSettings(statusLookup: { vendor in
            counter.withLock { $0 += 1 }
            return NativeVendorProgramStatus(installedVersion: nil, state: .unavailable, reason: "missing")
        })
        await settings.prepareOnce()
        XCTAssertEqual(counter.withLock { $0 }, 2, "Initial check inspects both vendors once")
        for _ in 0..<5 {
            await settings.prepareOnce()
        }
        XCTAssertEqual(counter.withLock { $0 }, 2, "Opening a chat 5 times must start no new check")
        await settings.refresh()
        XCTAssertEqual(counter.withLock { $0 }, 4, "Explicit Settings refresh still re-checks both vendors")
    }

    private func accept(_ url: URL, _ team: String) -> Bool { team == "SYNTHETIC0" }

    private func fixture(_ check: (URL, URL, NativeVendorPackage) throws -> Void) throws {
        let parent = URL(fileURLWithPath: "/private/tmp/fusion-package-test-" + UUID().uuidString,
                         isDirectory: true)
        defer { try? FileManager.default.trashItem(at: parent, resultingItemURL: nil) }
        let source = parent.appendingPathComponent("source", isDirectory: true)
        let root = parent.appendingPathComponent("private", isDirectory: true)
        for url in [parent, source, source.appendingPathComponent("bin", isDirectory: true), root] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let executable = source.appendingPathComponent("bin/tool")
        try bytes.write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let pins = NativeVendorPackage(name: "Tool", version: "1.2.3", team: "SYNTHETIC0",
                                      executable: "bin/tool", installCommand: "install tool 1.2.3",
                                      singleFileSource: false, files: [
                                        .init(path: "bin/tool", byteCount: bytes.count, digest: digest, signed: true)
                                      ])
        try check(root, source, pins)
    }
}

private final class PackageProbeFixtureState: @unchecked Sendable {
    private let lock = NSLock()
    private var storedRoot: URL?
    var root: URL? {
        get { lock.withLock { storedRoot } }
        set { lock.withLock { storedRoot = newValue } }
    }
}

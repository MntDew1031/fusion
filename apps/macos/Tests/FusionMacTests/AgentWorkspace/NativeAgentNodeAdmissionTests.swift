import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeAgentNodeAdmissionTests: XCTestCase {
    func testBundledNodeCommandIsTheOnlyDedicatedScriptForm() throws {
        #if DEBUG && !FUSION_RELEASE_BUILD && !FUSION_BUNDLED_NODE_QA
        let parse: (String) throws -> String? = NativeAgentNodeAdmission.bundledScriptArgumentForTest
        #else
        XCTAssertEqual(NativeAgentNodeAdmission.requestedExecutable, "node")
        let parse: (String) throws -> String? = NativeAgentNodeAdmission.scriptArgument
        #endif
        for command in ["node check.cjs", "'node' 'folder with spaces/check.cjs'",
                        "  node  \"folder with spaces/check.cjs\"  "] {
            XCTAssertNotNil(try parse(command), command)
        }
        for command in ["/opt/homebrew/bin/node check.cjs", "/usr/local/bin/node check.cjs",
                        "/usr/bin/node check.cjs", "/Applications/Fusion.app/Contents/Resources/Updater/fusion-node check.cjs",
                        "node --eval code", "node check.cjs extra",
                        "node check.cjs; true", "node ../check.cjs", "node check.js"] {
            XCTAssertThrowsError(try parse(command), command)
        }
    }

    func testBundledNodeUsesOnlySupportedHardeningFlags() {
        #if FUSION_RELEASE_BUILD || FUSION_BUNDLED_NODE_QA || !DEBUG
        XCTAssertEqual(NativeAgentNodeAdmission.fixedArguments,
                       ["--no-addons", "--no-global-search-paths", "--"])
        #else
        XCTAssertEqual(NativeAgentNodeAdmission.fixedArguments,
                       ["--no-addons", "--no-global-search-paths", "--no-experimental-ffi", "--"])
        #endif
    }

    #if DEBUG && !FUSION_RELEASE_BUILD && !FUSION_BUNDLED_NODE_QA
    func testExactTwoTokenGrammarAndQuotedSpaces() throws {
        for command in ["/opt/homebrew/bin/node check.cjs", "'/opt/homebrew/bin/node' 'folder with spaces/check.cjs'",
                        "  /opt/homebrew/bin/node  \"folder with spaces/check.cjs\"  "] {
            XCTAssertNotNil(try NativeAgentNodeAdmission.scriptArgument(command))
        }
        XCTAssertEqual(try NativeAgentNodeAdmission.scriptArgument("/opt/homebrew/bin/node 'folder with spaces/check.cjs'"),
                       "folder with spaces/check.cjs")
        XCTAssertNil(try NativeAgentNodeAdmission.scriptArgument("printf 'ordinary command'"))
        XCTAssertNil(try NativeAgentNodeAdmission.scriptArgument("python3 check.py"))
        for ordinary in ["printf 'node'", "grep node file", "echo /opt/homebrew/bin/node",
                         "env /opt/homebrew/bin/node check.cjs", "NODE_OPTIONS=x /opt/homebrew/bin/node check.cjs"] {
            XCTAssertNil(try NativeAgentNodeAdmission.scriptArgument(ordinary), ordinary)
        }
    }

    func testShellOptionsSubstitutionAndAmbiguousPathsRefused() {
        for command in ["node check.cjs", "/usr/bin/node check.cjs", "/opt/homebrew/bin/node", "/opt/homebrew/bin/node --eval code",
                        "/opt/homebrew/bin/node check.cjs extra", "/opt/homebrew/bin/node check.cjs; true",
                        "/opt/homebrew/bin/node $(echo check.cjs)", "/opt/homebrew/bin/node `echo check.cjs`",
                        "/opt/homebrew/bin/node check.cjs\n", "/opt/homebrew/bin/node check\\ file.cjs",
                        "/opt/homebrew/bin/node 'check.cjs", "/opt/homebrew/bin/node 'check'.cjs",
                        "/opt/homebrew/bin/node '/absolute.cjs'", "/opt/homebrew/bin/node ../check.cjs",
                        "/opt/homebrew/bin/node nested/../check.cjs", "/opt/homebrew/bin/node ./check.cjs",
                        "/opt/homebrew/bin/node check.js", "/opt/homebrew/bin/node -check.cjs",
                        "/opt/homebrew/bin/node check.cjs && /bin/sh", "/opt/homebrew/bin/node check.cjs\0"] {
            XCTAssertThrowsError(try NativeAgentNodeAdmission.scriptArgument(command), command)
        }
    }

    func testFrozenManifestHasOnlyTheReviewedImagesAndParents() {
        let manifest = NativeAgentNodeManifest.images
        XCTAssertEqual(manifest.count, 97)
        XCTAssertEqual(Set(manifest.map(\.path)).count, 97)
        XCTAssertEqual(manifest.reduce(Int64(0)) { $0 + $1.size }, 115_314_672)
        XCTAssertEqual(NativeAgentNodeManifest.nodes.count, 200)
        XCTAssertEqual(Set(NativeAgentNodeManifest.nodes.map(\.path)).count, 200)
        XCTAssertEqual(NativeAgentNodeManifest.systemLeaves.count, 6)
        XCTAssertTrue(manifest.allSatisfy { $0.path.hasPrefix("/opt/homebrew/Cellar/") && $0.sha256.count == 64 })
        XCTAssertEqual(NativeAgentNodeManifest.sourceDigest, "c25b08d128fdf8a2aee87afe97f3c449f0a8181f136a04001efad859cb75a799")
        XCTAssertEqual(NativeAgentNodeManifest.graphDigest, "e87364b5db99f884c82e09689e18080f3db8662b96be033110eed14ad6012a98")
        XCTAssertEqual(Set(NativeAgentNodeManifest.nodes.filter { $0.mode & 0o020 != 0 }.map(\.path)),
                       ["/opt/homebrew/bin", "/opt/homebrew/opt", "/opt/homebrew/Cellar"])
    }
    #endif

    func testBoundedHashDetectsMutationCancellationAndExpiredBudget() throws {
        let directory = URL(fileURLWithPath: "/private/tmp/FusionNodeIdentity-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("fixture")
        let bytes = Data("reviewed bytes".utf8)
        try bytes.write(to: path)
        let file = try AgentWorkspaceDescriptor(Darwin.open(path.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC))
        let before = try NativeAgentNodeAdmission.Identity.read(file.value)
        let budget = NativeAgentNodeAdmission.Budget(deadline: DispatchTime.now().uptimeNanoseconds + 5_000_000_000, cancelled: { false })
        var hashed: Int64 = 0
        XCTAssertEqual(try NativeAgentNodeAdmission.hash(file.value, expected: before, budget: budget, hashed: &hashed),
                       SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(hashed, Int64(bytes.count))
        XCTAssertThrowsError(try NativeAgentNodeAdmission.hash(file.value, expected: before,
            budget: .init(deadline: UInt64.max, cancelled: { true }), hashed: &hashed))
        XCTAssertThrowsError(try NativeAgentNodeAdmission.hash(file.value, expected: before,
            budget: .init(deadline: 0, cancelled: { false }), hashed: &hashed))
        var exhausted: Int64 = 1_073_741_824
        XCTAssertThrowsError(try NativeAgentNodeAdmission.hash(file.value, expected: before, budget: budget, hashed: &exhausted))
        try Data("replaced bytes".utf8).write(to: path)
        XCTAssertNotEqual(try NativeAgentNodeAdmission.Identity.read(path: path.path), before)
        XCTAssertThrowsError(try NativeAgentNodeAdmission.hash(file.value, expected: before, budget: budget, hashed: &hashed))
    }

    func testReplacementAndNewEarlierSearchCandidateAreObserved() throws {
        let directory = URL(fileURLWithPath: "/private/tmp/FusionNodeSearch-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let candidate = directory.appendingPathComponent("libnode.dylib")
        try NativeAgentNodeAdmission.requireAbsent(candidate.path)
        try Data("first".utf8).write(to: candidate)
        XCTAssertThrowsError(try NativeAgentNodeAdmission.requireAbsent(candidate.path))
        let old = try NativeAgentNodeAdmission.Identity.read(path: candidate.path)
        try Data("second".utf8).write(to: candidate, options: .atomic)
        XCTAssertNotEqual(try NativeAgentNodeAdmission.Identity.read(path: candidate.path), old)
    }

    #if DEBUG && !FUSION_RELEASE_BUILD && !FUSION_BUNDLED_NODE_QA
    func testEntrySymlinkHardlinkAndParentEscapeRefuseBeforeRuntimeInspection() throws {
        let directory = URL(fileURLWithPath: "/private/tmp/FusionNodeEntry-" + UUID().uuidString)
        let workspace = directory.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let outside = directory.appendingPathComponent("outside.cjs")
        try Data("outside".utf8).write(to: outside)
        let link = workspace.appendingPathComponent("check.cjs")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let root = try AgentWorkspaceRoot(url: workspace)
        XCTAssertThrowsError(try NativeAgentNodeAdmission.prepare(command: "/opt/homebrew/bin/node check.cjs", root: root, workingDirectory: "."))
        try FileManager.default.removeItem(at: link)
        try FileManager.default.linkItem(at: outside, to: link)
        XCTAssertThrowsError(try NativeAgentNodeAdmission.prepare(command: "/opt/homebrew/bin/node check.cjs", root: root, workingDirectory: "."))
        XCTAssertThrowsError(try NativeAgentNodeAdmission.prepare(command: "/opt/homebrew/bin/node ../outside.cjs", root: root, workingDirectory: "."))
        XCTAssertThrowsError(try NativeAgentNodeAdmission.prepare(command: "/opt/homebrew/bin/node check.cjs", root: root, workingDirectory: "../"))
    }

    func testRunpathExpansionHasNoFallbackOrExternalRoot() throws {
        let loader = NativeAgentNodeManifest.executable
        XCTAssertEqual(try NativeAgentNodeAdmission.expand("@loader_path/../lib", loader: loader),
                       URL(fileURLWithPath: loader).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("lib").path)
        for path in ["@rpath/libx.dylib", "@executable_path/libx.dylib", "relative", "/tmp/libx.dylib",
                     "@loader_path/../../../../../../tmp"] {
            XCTAssertThrowsError(try NativeAgentNodeAdmission.expand(path, loader: loader))
        }
    }

    func testReviewedExecutableMatchesTheActiveHomebrewAlias() throws {
        guard ProcessInfo.processInfo.environment["FUSION_TEST_EXACT_NODE_ADMISSION"] == "1" else {
            throw XCTSkip("Requires the exact reviewed Homebrew Node inventory.")
        }
        let active = URL(fileURLWithPath: "/opt/homebrew/bin/node").resolvingSymlinksInPath().path
        XCTAssertEqual(active, NativeAgentNodeManifest.executable)
    }

    /// Read-only, opt-in because this is the exact reviewed machine inventory,
    /// not portable fixture evidence. It does not execute Node or grant access.
    func testReviewedRuntimeAndEntryStayPinnedWithoutPinningImports() throws {
        guard ProcessInfo.processInfo.environment["FUSION_TEST_EXACT_NODE_ADMISSION"] == "1" else {
            throw XCTSkip("Requires the exact reviewed Homebrew Node inventory for read-only inspection.")
        }
        let directory = URL(fileURLWithPath: "/private/tmp/FusionNodeReview-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("check.cjs")
        try Data("require('./app.js')".utf8).write(to: script)
        let root = try AgentWorkspaceRoot(url: directory)
        let admission = try XCTUnwrap(NativeAgentNodeAdmission.prepare(command: "/opt/homebrew/bin/node check.cjs", root: root, workingDirectory: "."))
        XCTAssertEqual(admission.imagePaths.count, 97)
        XCTAssertEqual(admission.effectiveArguments, [NativeAgentNodeManifest.executable] + NativeAgentNodeAdmission.fixedArguments + [script.path])
        try Data("module.exports = 42".utf8).write(to: directory.appendingPathComponent("app.js"))
        try admission.validateMetadata()
        try admission.revalidate(deadline: DispatchTime.now().uptimeNanoseconds + 5_000_000_000, cancelled: { false })
        try Data("changed".utf8).write(to: script)
        XCTAssertThrowsError(try admission.validateMetadata())
    }
    #endif
}

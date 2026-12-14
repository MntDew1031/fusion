import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeMemoryGalaxyIntegrationTests: XCTestCase {
    @MainActor
    func testWritableGalaxyWithCompletelyEmptyRoot() async throws {
        try await assertWritableGalaxyWithoutNotes()
    }

    @MainActor
    func testWritableGalaxyWithOnlyEmptyFolders() async throws {
        try await assertWritableGalaxyWithoutNotes { root in
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Unscoped/Nested"),
                                                    withIntermediateDirectories: true)
        }
    }

    @MainActor
    func testWritableGalaxyWithOnlyNonNoteFiles() async throws {
        try await assertWritableGalaxyWithoutNotes { root in
            try Data("synthetic".utf8).write(to: root.appendingPathComponent("sample.csv"))
        }
    }

    @MainActor
    private func assertWritableGalaxyWithoutNotes(prepare: (URL) throws -> Void = { _ in }) async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-galaxy-empty-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try prepare(root)
        var repository = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { repository.deleteLastPathComponent() }
        let locator = StaticNativeRuntimeExecutableLocator(location: .init(
            executableURL: NativeMemoryFixtureNode.executableURL,
            arguments: ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types",
                        "--import=./scripts/register-ts-test-loader.mjs", "apps/macos/Runtime/cli.ts"],
            currentDirectoryURL: repository))
        let session = NativeMemoryGalaxySession(profileID: LocalProfileID(), windowID: UUID(),
            runtime: NativeMemoryGalaxyRuntime(locator: locator))
        try await session.select(root, vaultTypes: true)
        let store = NativeMemoryGalaxyStore(loader: session)
        store.beginSelection()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.phase == .loading, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.phase, .ready)
        let result = try XCTUnwrap(store.result)
        XCTAssertEqual(result.layout, .fusion)
        XCTAssertEqual(result.noteCount, 0)
        XCTAssertTrue(result.nodes.isEmpty)
        XCTAssertTrue(result.edges.isEmpty)
        await session.clearSelection()
        let settled = await session.cleanup()
        XCTAssertTrue(settled)
    }

    @MainActor
    func testNativeSessionThroughActualSourceCLIAuthenticatesBuildsGraphAndSettlesReadOnly() async throws {
        // Default qualification uses source; the bound packaged proof uses the
        // production locator and Resources cwd without changing fixture assertions.
        var repository = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { repository.deleteLastPathComponent() }
        let locator: any NativeRuntimeExecutableLocating
        if let selected = ProcessInfo.processInfo.environment["FUSION_TEST_NATIVE_CLI_BUNDLE"] {
            let bundle = URL(fileURLWithPath: selected)
            guard !selected.isEmpty, selected.hasPrefix("/"),
                  selected == bundle.standardizedFileURL.path,
                  selected.hasSuffix("/Fusion.app/Contents/Resources/fusion-native-runtime.cjs") else {
                XCTFail("Packaged Galaxy CLI selection is invalid.")
                return
            }
            locator = BundledNativeRuntimeExecutableLocator(
                resourcesURL: bundle.deletingLastPathComponent(),
                nodeCandidates: [NativeMemoryFixtureNode.executableURL])
            let location = try locator.locate()
            XCTAssertEqual(location.arguments, [selected])
            XCTAssertEqual(location.currentDirectoryURL?.standardizedFileURL,
                           bundle.deletingLastPathComponent().standardizedFileURL)
            print("GALAXY-INTEGRATION-MODE: packaged")
        } else {
            locator = StaticNativeRuntimeExecutableLocator(location: .init(
                executableURL: NativeMemoryFixtureNode.executableURL,
                arguments: ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types",
                            "--import=./scripts/register-ts-test-loader.mjs", "apps/macos/Runtime/cli.ts"],
                currentDirectoryURL: repository))
            print("GALAXY-INTEGRATION-MODE: source")
        }
        let root = URL(fileURLWithPath: "/private/tmp/fusion-galaxy-source-e2e-\(UUID().uuidString.lowercased())", isDirectory: true)
        let first = Data("# A\n[[b]]\n".utf8), second = Data("# B\nA real note.\n".utf8)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("shared/empty"), withIntermediateDirectories: true)
        try first.write(to: root.appendingPathComponent("shared/a.md"))
        try second.write(to: root.appendingPathComponent("shared/b.md"))
        var expectedBodies = ["shared/a.md": first, "shared/b.md": second]
        for index in 2..<501 {
            let path = "shared/n\(String(format: "%04d", index)).md"
            let body = Data("# Fixture \(index)\n".utf8)
            expectedBodies[path] = body
            try body.write(to: root.appendingPathComponent(path))
        }
        let runtime = GalaxySizedSourceRuntime(NativeMemoryGalaxyRuntime(locator: locator))
        let session = NativeMemoryGalaxySession(profileID: LocalProfileID(), windowID: UUID(), runtime: runtime)
        var cleanupConfirmed = false
        defer { if cleanupConfirmed { try? FileManager.default.removeItem(at: root) } }
        do {
            try await session.select(root)
            let result = try await session.load(selectionGeneration: 1)
            XCTAssertEqual(result.status, .complete)
            XCTAssertTrue(result.inventoryComplete)
            XCTAssertEqual(result.noteCount, 501)
            XCTAssertEqual(result.folderCount, 2)
            XCTAssertEqual(result.parse.parsedDocuments, 501)
            XCTAssertEqual(result.parse.omitted.documentLimit, 0)
            let parsedPaths = expectedBodies.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.prefix(501)
            XCTAssertEqual(result.parse.readUTF8Bytes, parsedPaths.reduce(0) { $0 + expectedBodies[$1]!.count })
            XCTAssertEqual(Set(result.nodes.map(\.path)), Set(expectedBodies.keys).union(["shared", "shared/empty"]))
            let wireSizes = await runtime.wireSizes
            XCTAssertGreaterThan(wireSizes.input, 32_768, "The fixture must upload more than one chunk")
            XCTAssertGreaterThan(wireSizes.output, 98_304, "The fixture must download more than one chunk")
            let reference = try XCTUnwrap(result.edges.first { $0.kind == .reference })
            XCTAssertEqual(reference.source, "note:shared/a.md")
            XCTAssertEqual(reference.target, "note:shared/b.md")
            XCTAssertEqual(result.edges.filter { $0.kind == .reference }.count, 1)
            XCTAssertEqual(result.edges.filter { $0.kind == .hierarchy }.count, 502)
            for (path, body) in expectedBodies {
                XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), body)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["shared"])
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("shared").path)),
                Set(expectedBodies.keys.map { ($0 as NSString).lastPathComponent }).union(["empty"]))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("shared/empty").path).isEmpty)
            await session.clearSelection()
            cleanupConfirmed = await session.cleanup()
            XCTAssertTrue(cleanupConfirmed)
            XCTAssertFalse(session.isBusy)
        } catch {
            await session.clearSelection()
            cleanupConfirmed = await session.cleanup()
            throw error
        }
    }

    @MainActor
    func testOrdinaryMarkdownFixtureThroughActualCLI() async throws {
        let fixture = try MarkdownGalaxyFixture()
        defer { fixture.remove() }
        var repository = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { repository.deleteLastPathComponent() }
        let locator: any NativeRuntimeExecutableLocating
        if let selected = ProcessInfo.processInfo.environment["FUSION_TEST_NATIVE_CLI_BUNDLE"] {
            let bundle = URL(fileURLWithPath: selected)
            guard !selected.isEmpty, selected.hasPrefix("/"),
                  selected == bundle.standardizedFileURL.path,
                  selected.hasSuffix("/Fusion.app/Contents/Resources/fusion-native-runtime.cjs") else {
                XCTFail("Packaged Galaxy CLI selection is invalid.")
                return
            }
            locator = BundledNativeRuntimeExecutableLocator(
                resourcesURL: bundle.deletingLastPathComponent(),
                nodeCandidates: [NativeMemoryFixtureNode.executableURL])
        } else {
            locator = StaticNativeRuntimeExecutableLocator(location: .init(
                executableURL: NativeMemoryFixtureNode.executableURL,
                arguments: ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types",
                            "--import=./scripts/register-ts-test-loader.mjs", "apps/macos/Runtime/cli.ts"],
                currentDirectoryURL: repository))
        }
        let session = NativeMemoryGalaxySession(profileID: LocalProfileID(), windowID: UUID(),
            runtime: NativeMemoryGalaxyRuntime(locator: locator))
        do {
            try await session.select(fixture.root)
            let result = try await session.load(selectionGeneration: 1)
            XCTAssertEqual(result.layout, .markdown)
            XCTAssertEqual(result.status, .partial)
            XCTAssertEqual(result.noteCount, 8)
            XCTAssertEqual(result.folderCount, 6)
            XCTAssertEqual(result.parse.parsedDocuments, 7)
            XCTAssertEqual(result.parse.omitted.fileTooLarge, 1)
            XCTAssertEqual(result.edges.filter { $0.kind == .reference }.count, 5)
            XCTAssertEqual(result.unresolvedLinks, 1)
            XCTAssertEqual(result.skipped.hiddenEntries, 3)
            XCTAssertEqual(result.skipped.nodeModules, 1)
            XCTAssertEqual(result.skipped.symlinks, 1)
            XCTAssertEqual(result.skipped.hardLinkedMarkdown, 2)
            XCTAssertEqual(result.skipped.nonMarkdownFiles, 3)
            await session.clearSelection()
            let settled = await session.cleanup()
            XCTAssertTrue(settled)
        } catch {
            await session.clearSelection()
            _ = await session.cleanup()
            throw error
        }
    }

    @MainActor
    func testOptInSyntheticVaultThroughPackagedGalaxyServiceOnly() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let selectedRoot = environment["FUSION_GALAXY_PACKAGED_FIXTURE"] else {
            throw XCTSkip("Synthetic-vault proof requires the explicit packaged root selector.")
        }
        var repository = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { repository.deleteLastPathComponent() }
        let sourceInfo = try Data(contentsOf: repository.appendingPathComponent("apps/macos/Support/Info.plist"))
        let expectedBundle = PackagedVaultFixtureSelector.expectedBundle(repository: repository, sourceInfo: sourceInfo)
        guard let selectedBundle = environment["FUSION_TEST_NATIVE_CLI_BUNDLE"],
              PackagedVaultFixtureSelector.accepts(selectedRoot: selectedRoot, selectedBundle: selectedBundle,
                                                expectedBundle: expectedBundle),
              let expectedNotesText = environment["FUSION_GALAXY_EXPECTED_NOTES"],
              let expectedFoldersText = environment["FUSION_GALAXY_EXPECTED_FOLDERS"],
              let expectedNotes = Int(expectedNotesText), (0...10_000).contains(expectedNotes),
              let expectedFolders = Int(expectedFoldersText), (0...32_768).contains(expectedFolders) else {
            XCTFail("Synthetic-vault proof selectors or independent counts are invalid.")
            return
        }
        let bundle = URL(fileURLWithPath: selectedBundle)
        let locator = BundledNativeRuntimeExecutableLocator(
            resourcesURL: bundle.deletingLastPathComponent(),
            nodeCandidates: [NativeMemoryFixtureNode.executableURL])
        let location = try locator.locate()
        XCTAssertEqual(location.arguments, [selectedBundle])
        let helperPath = repository.appendingPathComponent("apps/macos/Tests/Fixtures/count-causes.cjs").path
        guard environment["FUSION_GALAXY261_CAUSE_HELPER"] == helperPath,
              (try FileManager.default.attributesOfItem(atPath: helperPath)[.type] as? FileAttributeType) == .typeRegular,
              SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: helperPath))).map({ String(format: "%02x", $0) }).joined()
                == "a5826345de212a363c090a20e6adb02ef49add08a147bc9abd7d50a2dc4e33ba" else {
            XCTFail("Synthetic-vault aggregate diagnostic selector or immutable helper does not match")
            return
        }
        let probe = Galaxy261CauseProbeRuntime(base: NativeMemoryGalaxyRuntime(locator: locator),
            nodeURL: URL(fileURLWithPath: NativeAgentNodeManifest.executable), helperURL: URL(fileURLWithPath: helperPath))
        let session = NativeMemoryGalaxySession(profileID: LocalProfileID(), windowID: UUID(),
            runtime: probe)
        let start = ContinuousClock.now
        do {
            try await session.select(URL(fileURLWithPath: PackagedVaultFixtureSelector.expectedRoot, isDirectory: true))
            let result = try await session.load(selectionGeneration: 1)
            XCTAssertEqual(result.layout, .markdown)
            XCTAssertEqual(result.noteCount, expectedNotes)
            XCTAssertEqual(result.folderCount, expectedFolders)
            XCTAssertEqual(result.parse.parsedDocuments, expectedNotes)
            let elapsed = start.duration(to: ContinuousClock.now).components
            let milliseconds = Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
            let aggregate: [String: Any] = [
                "notes": result.noteCount, "folders": result.folderCount,
                "references": result.edges.filter { $0.kind == .reference }.count,
                "unresolvedLinks": result.unresolvedLinks, "parsed": result.parse.parsedDocuments,
                "oversize": result.parse.omitted.fileTooLarge, "invalidUTF8": result.parse.omitted.invalidUTF8,
                "skippedHidden": result.skipped.hiddenEntries, "skippedNodeModules": result.skipped.nodeModules,
                "skippedSymlinks": result.skipped.symlinks, "skippedHardLinkedMarkdown": result.skipped.hardLinkedMarkdown,
                "skippedNonMarkdown": result.skipped.nonMarkdownFiles,
                "skippedUnsupported": result.skipped.unsupportedEntries,
                "wallTimeMs": milliseconds]
            let encoded = try JSONSerialization.data(withJSONObject: aggregate, options: [.sortedKeys])
            print("GALAXY-FIXTURE-AGGREGATE: " + String(decoding: encoded, as: UTF8.self))
            let causes = await probe.aggregate
            let actualCauses = try XCTUnwrap(causes, "Packaged proof succeeded but the separate cause diagnostic is unavailable")
            print("GALAXY-FIXTURE-CAUSES: " + (try actualCauses.json()))
            let metricTask = Task.detached(priority: .userInitiated) { () throws -> Galaxy262MetricOracle.Report in
                let clock = ContinuousClock()
                let baselineStart = clock.now
                let baseline = try Galaxy261BaselineLayout.compute(nodes: result.nodes, edges: result.edges)
                let baselineSeconds = galaxy262LayoutSeconds(baselineStart.duration(to: clock.now))
                let candidateStart = clock.now
                let candidate = try NativeMemoryGalaxy3DLayout.compute(nodes: result.nodes, edges: result.edges,
                    includePreviews: false)
                let candidateSeconds = galaxy262LayoutSeconds(candidateStart.duration(to: clock.now))
                return try Galaxy262MetricOracle.report(result: result, baseline: baseline,
                    candidate: candidate, baselineSeconds: baselineSeconds, candidateSeconds: candidateSeconds)
            }
            let metricReport = try await withTaskCancellationHandler {
                try await metricTask.value
            } onCancel: { metricTask.cancel() }
            print("GALAXY262-FIXTURE-METRICS: " + metricReport.json)
            XCTAssertNotNil(metricReport.baselineRatio, "Shared community metric is undefined")
            XCTAssertNotNil(metricReport.candidateRatio, "Shared community metric is undefined")
            if let baselineRatio = metricReport.baselineRatio, let candidateRatio = metricReport.candidateRatio {
                XCTAssertLessThan(candidateRatio, baselineRatio, "262 must lower the same-cohort spatial ratio")
            }
            if environment["FUSION_GALAXY261_CAPTURES"] != nil {
                _ = try await Galaxy261HostedProof.observe(result, name: "synthetic-vault")
            }
            await session.clearSelection()
            let settled = await session.cleanup()
            XCTAssertTrue(settled)
        } catch {
            await session.clearSelection()
            _ = await session.cleanup()
            throw error
        }
    }

    func testPackagedVaultFixtureSelectorTracksSourceIdentityAndRepositoryRoot() throws {
        let firstRoot = URL(fileURLWithPath: "/tmp/selector-source-a", isDirectory: true)
        let secondRoot = URL(fileURLWithPath: "/tmp/selector-source-b", isDirectory: true)
        let first = try selectorInfo(version: "0.1.257", build: "272")
        let second = try selectorInfo(version: "0.1.258", build: "273")
        let firstBundle = try XCTUnwrap(PackagedVaultFixtureSelector.expectedBundle(repository: firstRoot, sourceInfo: first))
        let secondBundle = try XCTUnwrap(PackagedVaultFixtureSelector.expectedBundle(repository: secondRoot, sourceInfo: second))
        XCTAssertEqual(firstBundle, "/tmp/selector-source-a/apps/macos/dist/candidates.noindex/0.1.257-272/Fusion.app/Contents/Resources/fusion-native-runtime.cjs")
        XCTAssertEqual(secondBundle, "/tmp/selector-source-b/apps/macos/dist/candidates.noindex/0.1.258-273/Fusion.app/Contents/Resources/fusion-native-runtime.cjs")
        XCTAssertTrue(PackagedVaultFixtureSelector.accepts(selectedRoot: PackagedVaultFixtureSelector.expectedRoot,
                                                       selectedBundle: firstBundle, expectedBundle: firstBundle))
        XCTAssertFalse(PackagedVaultFixtureSelector.accepts(selectedRoot: PackagedVaultFixtureSelector.expectedRoot,
                                                        selectedBundle: secondBundle, expectedBundle: firstBundle))
    }

    func testPackagedVaultFixtureSelectorRejectsForeignAndMalformedInputs() throws {
        let repository = URL(fileURLWithPath: "/tmp/selector-source-a", isDirectory: true)
        let expected = try XCTUnwrap(PackagedVaultFixtureSelector.expectedBundle(
            repository: repository, sourceInfo: selectorInfo(version: "0.1.257", build: "272")))
        let legacy = expected.replacingOccurrences(of: "0.1.257-272", with: "0.1.255-270")
        XCTAssertFalse(PackagedVaultFixtureSelector.accepts(selectedRoot: PackagedVaultFixtureSelector.expectedRoot,
                                                        selectedBundle: legacy, expectedBundle: expected))
        XCTAssertFalse(PackagedVaultFixtureSelector.accepts(selectedRoot: "/tmp/foreign-vault",
                                                        selectedBundle: expected, expectedBundle: expected))
        XCTAssertFalse(PackagedVaultFixtureSelector.accepts(selectedRoot: PackagedVaultFixtureSelector.expectedRoot,
                                                        selectedBundle: expected + "/../fusion-native-runtime.cjs",
                                                        expectedBundle: expected))
        XCTAssertFalse(PackagedVaultFixtureSelector.accepts(selectedRoot: PackagedVaultFixtureSelector.expectedRoot,
                                                        selectedBundle: nil, expectedBundle: expected))
        for (version, build) in [("0.1.257/..", "272"), ("0.1.257", "272/other"),
                                 ("0.1.", "272"), ("0.1.257", "") ] {
            XCTAssertNil(PackagedVaultFixtureSelector.expectedBundle(
                repository: repository, sourceInfo: try selectorInfo(version: version, build: build)))
        }
        XCTAssertNil(PackagedVaultFixtureSelector.expectedBundle(repository: repository, sourceInfo: Data("bad plist".utf8)))
        XCTAssertNil(PackagedVaultFixtureSelector.expectedBundle(repository: repository,
            sourceInfo: try selectorInfo(version: "0.1.257", build: "272", bundleID: "other.app")))
    }

    private func selectorInfo(version: String, build: String,
                              bundleID: String = "com.obsidian-raven.fusion.mac.app") throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": bundleID,
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build
        ], format: .xml, options: 0)
    }
}

private enum PackagedVaultFixtureSelector {
    static let expectedRoot = "/private/tmp/fusion-packaged-vault-fixture"

    static func expectedBundle(repository: URL, sourceInfo: Data) -> String? {
        guard repository.isFileURL, repository.path.hasPrefix("/"),
              repository.standardizedFileURL.path == repository.path,
              let propertyList = try? PropertyListSerialization.propertyList(from: sourceInfo, format: nil),
              let info = propertyList as? [String: Any],
              info["CFBundleIdentifier"] as? String == "com.obsidian-raven.fusion.mac.app",
              let version = info["CFBundleShortVersionString"] as? String,
              let build = info["CFBundleVersion"] as? String else { return nil }
        let components = version.split(separator: ".", omittingEmptySubsequences: false)
        func decimal(_ value: Substring) -> Bool {
            !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
        }
        guard components.count == 3, components.allSatisfy(decimal), decimal(build[...]) else { return nil }
        return repository.appendingPathComponent("apps/macos/dist/candidates.noindex/\(version)-\(build)/Fusion.app/Contents/Resources/fusion-native-runtime.cjs").path
    }

    static func accepts(selectedRoot: String, selectedBundle: String?, expectedBundle: String?) -> Bool {
        selectedRoot == expectedRoot && selectedBundle != nil && selectedBundle == expectedBundle
    }
}

private actor GalaxySizedSourceRuntime: NativeMemoryGalaxyBuilding {
    private let base: NativeMemoryGalaxyRuntime
    private(set) var wireSizes = (input: 0, output: 0)
    init(_ base: NativeMemoryGalaxyRuntime) { self.base = base }
    func build(_ input: MemoryGalaxySnapshotV2, operation: NativeMemoryGalaxyOperation) async throws -> Data {
        wireSizes.input = try input.encoded().count
        let output = try await base.build(input, operation: operation)
        wireSizes.output = output.count
        return output
    }
}

private actor Galaxy261CauseProbeRuntime: NativeMemoryGalaxyBuilding {
    struct Aggregate: Sendable {
        let notes: Int
        let parsed: Int
        let references: Int
        let unresolvedLinks: Int
        let missing: Int
        let ambiguous: Int
        let unsafe: Int

        func json() throws -> String {
            let object: [String: Any] = ["notes": notes, "parsed": parsed, "references": references,
                "unresolvedLinks": unresolvedLinks,
                "reasons": ["missing": missing, "ambiguous": ambiguous, "unsafe": unsafe]]
            let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    private struct Lifetime: Sendable {}
    private let base: NativeMemoryGalaxyRuntime
    private let nodeURL: URL
    private let helperURL: URL
    private(set) var aggregate: Aggregate?

    init(base: NativeMemoryGalaxyRuntime, nodeURL: URL, helperURL: URL) {
        self.base = base; self.nodeURL = nodeURL; self.helperURL = helperURL
    }

    func build(_ input: MemoryGalaxySnapshotV2, operation: NativeMemoryGalaxyOperation) async throws -> Data {
        aggregate = nil
        let packagedOutput = try await base.build(input, operation: operation)
        let packaged = try MemoryGalaxyResultV2.decode(packagedOutput)
        do {
            let settleBy = min(operation.deadline, ContinuousClock.now.advanced(by: .seconds(5)))
            while !operation.physicallySettled && ContinuousClock.now < settleBy {
                try operation.check()
                try await Task.sleep(for: .milliseconds(10))
            }
            guard operation.physicallySettled else { throw NativeMemoryGalaxyError.unavailable }
            let summary = try await count(input, operation: operation)
            guard summary.notes == packaged.noteCount,
                  summary.parsed == packaged.parse.parsedDocuments,
                  summary.references == packaged.edges.filter({ $0.kind == .reference }).count,
                  summary.unresolvedLinks == packaged.unresolvedLinks,
                  summary.missing + summary.ambiguous + summary.unsafe == summary.unresolvedLinks else {
                throw NativeMemoryGalaxyError.invalidSnapshot
            }
            aggregate = summary
        } catch {
            // Preserve the packaged result so the test can report it separately.
            try operation.check()
        }
        return packagedOutput
    }

    private func count(_ input: MemoryGalaxySnapshotV2, operation: NativeMemoryGalaxyOperation) async throws -> Aggregate {
        try operation.check()
        let bytes = try input.encoded()
        guard !bytes.isEmpty, bytes.count <= 134_217_728 else { throw NativeMemoryGalaxyError.tooLarge }
        let folder = helperURL.deletingLastPathComponent()
        let directory = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw NativeMemoryGalaxyError.unavailable }
        defer { Darwin.close(directory) }
        let admission = NativeOwnedDuplexProcess.Admission(deadline: operation.deadline)
        operation.attachAdmission(admission)
        let child = try NativeOwnedDuplexProcess.launch(executable: nodeURL, arguments: [helperURL.path],
            cwdDescriptor: directory, environment: [:], lifetime: Lifetime(), admission: admission,
            limits: .init(queuedFrames: 2, queuedBytes: 262_144, stderrBytes: 128,
                          maximumPayloadBytes: 4_096, maximumSendPayloadBytes: 32_768))
        operation.attach(child)
        defer { child.cancel() }
        let chunks = (bytes.count + 32_767) / 32_768
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let header = try JSONSerialization.data(withJSONObject: ["v": 1, "bytes": bytes.count,
            "chunks": chunks, "sha256": digest], options: [.sortedKeys])
        try child.send(header)
        try await expectAck(0, child: child, operation: operation)
        for index in 0..<chunks {
            try operation.check()
            let lower = index * 32_768, upper = min(bytes.count, lower + 32_768)
            try child.send(bytes.subdata(in: lower..<upper))
            try await expectAck(index + 1, child: child, operation: operation)
        }
        let response = try await receive(child, operation: operation)
        let summary = try Self.decodeAggregate(response)
        child.cancel()
        let settleBy = ContinuousClock.now.advanced(by: .seconds(5))
        while !NativeMemoryGalaxyOperation.isPhysicallySettled(child.snapshot) && ContinuousClock.now < settleBy {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard NativeMemoryGalaxyOperation.isPhysicallySettled(child.snapshot) else { throw NativeMemoryGalaxyError.unavailable }
        try operation.check()
        return summary
    }

    private func receive(_ child: NativeOwnedDuplexProcess, operation: NativeMemoryGalaxyOperation) async throws -> Data {
        while true {
            try operation.check()
            if let frame = child.takeNextFrame() { return frame }
            guard child.snapshot.termination == nil else { throw NativeMemoryGalaxyError.unavailable }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func expectAck(_ expected: Int, child: NativeOwnedDuplexProcess,
                           operation: NativeMemoryGalaxyOperation) async throws {
        let frame = try await receive(child, operation: operation)
        try StrictLocalJSONDocument.validate(frame)
        guard let value = try JSONSerialization.jsonObject(with: frame) as? [String: Any],
              Set(value.keys) == Set(["ack"]), try Self.integer(value["ack"], maximum: 4_096) == expected else {
            throw NativeMemoryGalaxyError.invalidSnapshot
        }
    }

    private static func integer(_ value: Any?, maximum: Int) throws -> Int {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0, number.doubleValue <= Double(maximum),
              number.doubleValue.rounded() == number.doubleValue else { throw NativeMemoryGalaxyError.invalidSnapshot }
        return Int(number.doubleValue)
    }

    static func decodeAggregate(_ frame: Data) throws -> Aggregate {
        try StrictLocalJSONDocument.validate(frame)
        guard let value = try JSONSerialization.jsonObject(with: frame) as? [String: Any],
              Set(value.keys) == Set(["version", "notes", "parsed", "references", "unresolvedLinks", "reasons"]),
              try integer(value["version"], maximum: 1) == 1,
              let reasons = value["reasons"] as? [String: Any],
              Set(reasons.keys) == Set(["missing", "ambiguous", "unsafe"]) else {
            throw NativeMemoryGalaxyError.invalidSnapshot
        }
        let notes = try integer(value["notes"], maximum: 10_000)
        let parsed = try integer(value["parsed"], maximum: 10_000)
        let references = try integer(value["references"], maximum: 131_072)
        let unresolvedLinks = try integer(value["unresolvedLinks"], maximum: NativeMemoryGalaxyLimits.maximumReadBytes)
        let missing = try integer(reasons["missing"], maximum: NativeMemoryGalaxyLimits.maximumReadBytes)
        let ambiguous = try integer(reasons["ambiguous"], maximum: NativeMemoryGalaxyLimits.maximumReadBytes)
        let unsafe = try integer(reasons["unsafe"], maximum: NativeMemoryGalaxyLimits.maximumReadBytes)
        guard parsed <= notes, missing + ambiguous + unsafe == unresolvedLinks else { throw NativeMemoryGalaxyError.invalidSnapshot }
        return .init(notes: notes, parsed: parsed, references: references,
            unresolvedLinks: unresolvedLinks, missing: missing, ambiguous: ambiguous, unsafe: unsafe)
    }
}


final class Galaxy261CauseProbeDecoderTests: XCTestCase {
    func testAggregateAllowsOnlyBoundedConsistentCounts() throws {
        let valid = Data(#"{"version":1,"notes":3,"parsed":3,"references":2,"unresolvedLinks":2,"reasons":{"missing":1,"ambiguous":1,"unsafe":0}}"#.utf8)
        XCTAssertEqual(try Galaxy261CauseProbeRuntime.decodeAggregate(valid).unresolvedLinks, 2)
        let inconsistent = Data(#"{"version":1,"notes":3,"parsed":3,"references":2,"unresolvedLinks":1,"reasons":{"missing":1,"ambiguous":1,"unsafe":0}}"#.utf8)
        XCTAssertThrowsError(try Galaxy261CauseProbeRuntime.decodeAggregate(inconsistent))
    }
    func testAggregateRejectsBooleanAndOverflowingIntegers() {
        for number in ["true", "-1", "1.5", "1e308", "9223372036854775807"] {
            let raw = "{\"version\":1,\"notes\":3,\"parsed\":3,\"references\":2,\"unresolvedLinks\":2,\"reasons\":{\"missing\":\(number),\"ambiguous\":1,\"unsafe\":0}}"
            XCTAssertThrowsError(try Galaxy261CauseProbeRuntime.decodeAggregate(Data(raw.utf8)))
        }
    }
    func testAggregateRejectsDuplicateFields() {
        let raw = Data(#"{"version":1,"version":1,"notes":0,"parsed":0,"references":0,"unresolvedLinks":0,"reasons":{"missing":0,"ambiguous":0,"unsafe":0}}"#.utf8)
        XCTAssertThrowsError(try Galaxy261CauseProbeRuntime.decodeAggregate(raw))
    }
}

private func galaxy262LayoutSeconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
}

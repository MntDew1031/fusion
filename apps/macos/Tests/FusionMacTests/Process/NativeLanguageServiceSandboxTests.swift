import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeLanguageServiceSandboxTests: XCTestCase {
    typealias Sandbox = NativeLanguageServiceSandbox

    func testMaximumManifestPolicyFitsOwnedProcessArgumentLimit() throws {
        // The duplex owner rejects any argument larger than 4096 UTF-8 bytes.
        // A maximum-size manifest must not become unlaunchable at that boundary.
        XCTAssertLessThanOrEqual(try Sandbox.profile(imageCount: 64).utf8.count, 4096)
        XCTAssertThrowsError(try Sandbox.profile(imageCount: 0))
        XCTAssertThrowsError(try Sandbox.profile(imageCount: 65))
    }

    func testPrepareBuildsFixedArgumentsAndSanitizedEnvironmentForLiteralSpecialPaths() throws {
        let fixture = try SandboxFixture()
        let description = try fixture.prepare()

        XCTAssertEqual(description.executable.path, fixture.toolchain.sandboxExecutable.path)
        let imageArguments = fixture.toolchain.executableLibraries.enumerated().map {
            "-DIMAGE_\($0.offset)=" + $0.element.path
        }
        XCTAssertEqual(try description.arguments(), [
            "-D", "HELPER=" + fixture.helper.path,
            "-D", "PROJECT=" + fixture.project.path,
            "-D", "CACHE=" + fixture.cache.path,
            "-D", "LIBRARIES=" + fixture.toolchain.libraryDirectory.path,
            "-D", "SDK=" + fixture.toolchain.sdkDirectory.path,
        ] + imageArguments + [
            "-p", try Sandbox.profile(imageCount: fixture.toolchain.executableLibraries.count),
            fixture.helper.path, "--stdio", fixture.toolchain.library.path,
            fixture.project.path, fixture.toolchain.sdkDirectory.path,
            fixture.toolchain.resourceDirectory.path, fixture.cache.path
        ])
        XCTAssertEqual(Data(("PROJECT=" + fixture.project.path).utf8),
                       Data(("PROJECT=" + fixture.root.path + "/Project ;$() []\"\nline").utf8))
        XCTAssertEqual(description.environment, [
            "PATH": "/usr/bin:/bin",
            "HOME": fixture.cache.path,
            "CFFIXED_USER_HOME": fixture.cache.path,
            "TMPDIR": fixture.cache.path + "/",
            "XDG_CACHE_HOME": fixture.cache.path,
            "XDG_CONFIG_HOME": fixture.cache.path,
            "LANG": "C",
            "LC_ALL": "C"
        ])
    }

    func testOrdinaryProjectAndCacheFileEditsDoNotInvalidateDescriptorBoundDescription() throws {
        let fixture = try SandboxFixture()
        let description = try fixture.prepare()
        try Data("project edit".utf8).write(to: fixture.project.appendingPathComponent("Main.swift"), options: .withoutOverwriting)
        try Data("cache edit".utf8).write(to: fixture.cache.appendingPathComponent("state"), options: .withoutOverwriting)

        try description.revalidate()
        XCTAssertEqual(try description.arguments().last, fixture.cache.path)
    }

    func testPrepareRejectsMismatchedAndClosedDescriptors() throws {
        let fixture = try SandboxFixture()

        assertFailure(.descriptorMismatch) {
            _ = try Sandbox.prepare(toolchain: fixture.toolchain, helper: fixture.helper,
                                    project: fixture.project, projectDescriptor: fixture.cacheDescriptor,
                                    cache: fixture.cache, cacheDescriptor: fixture.cacheDescriptor)
        }
        let closed = Darwin.dup(fixture.projectDescriptor)
        XCTAssertGreaterThanOrEqual(closed, 0)
        XCTAssertEqual(Darwin.close(closed), 0)
        assertFailure(.descriptorMismatch) {
            _ = try Sandbox.prepare(toolchain: fixture.toolchain, helper: fixture.helper,
                                    project: fixture.project, projectDescriptor: closed,
                                    cache: fixture.cache, cacheDescriptor: fixture.cacheDescriptor)
        }
    }

    func testRevalidateRejectsReplacedProjectAndCacheNamesDespiteRetainedDescriptors() throws {
        let fixture = try SandboxFixture()
        let description = try fixture.prepare()
        try fixture.replaceNamedDirectory(fixture.project, retainedName: "retained-project")
        assertFailure(.descriptorMismatch) { try description.revalidate() }

        let cacheFixture = try SandboxFixture()
        let cacheDescription = try cacheFixture.prepare()
        try cacheFixture.replaceNamedDirectory(cacheFixture.cache, retainedName: "retained-cache")
        assertFailure(.descriptorMismatch) { try cacheDescription.revalidate() }
    }

    func testPrepareRejectsSymbolicInputsAndNonPrivateCache() throws {
        let fixture = try SandboxFixture()
        let projectLink = fixture.root.appendingPathComponent("project-link", isDirectory: true)
        let cacheLink = fixture.root.appendingPathComponent("cache-link", isDirectory: true)
        let helperLink = fixture.root.appendingPathComponent("helper-link")
        try FileManager.default.createSymbolicLink(at: projectLink, withDestinationURL: fixture.project)
        try FileManager.default.createSymbolicLink(at: cacheLink, withDestinationURL: fixture.cache)
        try FileManager.default.createSymbolicLink(at: helperLink, withDestinationURL: fixture.helper)

        assertFailure(.invalidPath) { _ = try fixture.prepare(project: projectLink) }
        assertFailure(.invalidPath) { _ = try fixture.prepare(cache: cacheLink) }
        assertFailure(.invalidPath) { _ = try fixture.prepare(helper: helperLink) }

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.cache.path)
        assertFailure(.invalidDirectory) { _ = try fixture.prepare() }
    }

    func testPrepareRejectsOverlappingDirectoriesIncludingCaseAliasWhenAvailable() throws {
        let fixture = try SandboxFixture()
        assertFailure(.overlappingCache) {
            _ = try fixture.prepare(cache: fixture.project, cacheDescriptor: fixture.projectDescriptor)
        }

        let alias = fixture.project.deletingLastPathComponent()
            .appendingPathComponent(fixture.project.lastPathComponent.lowercased(), isDirectory: true)
        if alias.path != fixture.project.path, FileManager.default.fileExists(atPath: alias.path) {
            let aliasDescriptor = Darwin.open(alias.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            XCTAssertGreaterThanOrEqual(aliasDescriptor, 0)
            defer { Darwin.close(aliasDescriptor) }
            assertFailure(.overlappingCache) {
                _ = try fixture.prepare(cache: alias, cacheDescriptor: aliasDescriptor)
            }
        }
    }

    func testRevalidateRejectsChangedHelperAndPrepareRejectsCacheContainingHelper() throws {
        let fixture = try SandboxFixture()
        let description = try fixture.prepare()
        try fixture.replaceHelper(with: URL(fileURLWithPath: "/usr/bin/false"))
        assertFailure(.changedHelper) { try description.revalidate() }

        let cacheFixture = try SandboxFixture()
        let helperInCache = cacheFixture.cache.appendingPathComponent("Helper")
        try cacheFixture.copyExecutable(from: supportedLanguageServiceHelper(), to: helperInCache)
        assertFailure(.overlappingCache) { _ = try cacheFixture.prepare(helper: helperInCache) }
    }

    private func assertFailure(_ expected: Sandbox.Failure, _ operation: () throws -> Void,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try operation(), file: file, line: line) {
            XCTAssertEqual($0 as? Sandbox.Failure, expected, file: file, line: line)
        }
    }
}

private final class SandboxFixture {
    let root: URL
    let project: URL
    let cache: URL
    let helper: URL
    let toolchain: NativeLanguageServiceToolchain.Selection
    let projectDescriptor: Int32
    let cacheDescriptor: Int32

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/fusion-language-service-sandbox-\(UUID().uuidString)", isDirectory: true)
        project = root.appendingPathComponent("Project ;$() []\"\nline", isDirectory: true)
        cache = root.appendingPathComponent("Cache fixture", isDirectory: true)
        helper = root.appendingPathComponent("fixture-helper")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.copyItem(at: supportedLanguageServiceHelper(), to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        toolchain = try NativeLanguageServiceToolchain.inspect(
            developerDirectory: URL(fileURLWithPath: "/Library/Developer/CommandLineTools", isDirectory: true))
        projectDescriptor = Darwin.open(project.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        cacheDescriptor = Darwin.open(cache.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard projectDescriptor >= 0, cacheDescriptor >= 0 else {
            if projectDescriptor >= 0 { Darwin.close(projectDescriptor) }
            if cacheDescriptor >= 0 { Darwin.close(cacheDescriptor) }
            throw FixtureFailure.descriptor
        }
    }

    deinit {
        Darwin.close(projectDescriptor)
        Darwin.close(cacheDescriptor)
        remove()
    }

    func prepare(helper: URL? = nil, project: URL? = nil, projectDescriptor: Int32? = nil,
                 cache: URL? = nil, cacheDescriptor: Int32? = nil) throws -> NativeLanguageServiceSandbox.Description {
        try NativeLanguageServiceSandbox.prepare(toolchain: toolchain, helper: helper ?? self.helper,
            project: project ?? self.project, projectDescriptor: projectDescriptor ?? self.projectDescriptor,
            cache: cache ?? self.cache, cacheDescriptor: cacheDescriptor ?? self.cacheDescriptor)
    }

    func replaceNamedDirectory(_ directory: URL, retainedName: String) throws {
        let retained = root.appendingPathComponent(retainedName, isDirectory: true)
        try FileManager.default.moveItem(at: directory, to: retained)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    func replaceHelper(with replacement: URL) throws {
        let retained = root.appendingPathComponent("retained-helper")
        try FileManager.default.moveItem(at: helper, to: retained)
        try copyExecutable(from: replacement, to: helper)
    }

    func copyExecutable(from source: URL, to destination: URL) throws {
        try FileManager.default.copyItem(at: source, to: destination)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    private enum FixtureFailure: Error { case descriptor }
}

private func supportedLanguageServiceHelper() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent(".build/debug/FusionLanguageServiceHelper")
}

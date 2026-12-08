import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeLanguageServiceDependencyGraphTests: XCTestCase {
    typealias Graph = NativeLanguageServiceDependencyGraph

    func testInheritedRunpathsTryMissingSystemCandidateAndTraverseXcodeDefaultParent() throws {
        let fixture = try DependencyGraphFixture(); defer { fixture.remove() }
        let compiler = fixture.libraries.appendingPathComponent("compiler", isDirectory: true)
        let xcodeDefault = compiler.appendingPathComponent("XcodeDefault", isDirectory: true)
        try FileManager.default.createDirectory(at: xcodeDefault, withIntermediateDirectories: true)
        let child = try fixture.write("compiler/Child.dylib", dependencies: [
            ("@rpath/XcodeDefault/../Sibling.dylib", false),
        ])
        let sibling = try fixture.write("compiler/Sibling.dylib")
        let root = try fixture.write("sourcekitdInProc", dependencies: [
            ("@rpath/Child.dylib", false),
        ], rpaths: ["/usr/lib/swift", "@loader_path/compiler"])
        var cacheQueries: [String] = []

        let snapshot = try Graph.inspectForTesting(library: root, libraries: fixture.libraries) {
            cacheQueries.append($0)
            return false
        }

        XCTAssertEqual(snapshot.images, try [root, child, sibling].map(posixCanonical))
        XCTAssertTrue(cacheQueries.contains("/usr/lib/swift/Child.dylib"))
        let searchDirectoryPaths = Set(snapshot.searchDirectories.map { Data($0.path.utf8) })
        XCTAssertTrue(searchDirectoryPaths.contains(Data(try posixCanonical(compiler).path.utf8)))
        XCTAssertTrue(searchDirectoryPaths.contains(Data(try posixCanonical(xcodeDefault).path.utf8)))
    }

    func testExactSharedCacheMembershipTerminatesAbsentSystemImage() throws {
        let fixture = try DependencyGraphFixture(); defer { fixture.remove() }
        let cachedPath = "/usr/lib/libFusionSharedCacheFixture.dylib"
        let root = try fixture.write("sourcekitdInProc", dependencies: [(cachedPath, false)])

        let snapshot = try Graph.inspectForTesting(library: root, libraries: fixture.libraries) {
            $0 == cachedPath
        }

        XCTAssertEqual(snapshot.images, [try posixCanonical(root)])
        XCTAssertEqual(snapshot.resolutionIdentity.sharedCacheObservations, [
            .init(path: Data(cachedPath.utf8), containsImage: true),
        ])
    }

    func testMissingWeakImportIsRecordedButMissingRequiredImportFails() throws {
        let fixture = try DependencyGraphFixture(); defer { fixture.remove() }
        let weak = try fixture.write("weak-root", dependencies: [("@loader_path/Missing.dylib", true)])
        let required = try fixture.write("required-root", dependencies: [("@loader_path/Missing.dylib", false)])

        let snapshot = try Graph.inspectForTesting(library: weak, libraries: fixture.libraries) { _ in false }
        XCTAssertEqual(snapshot.resolutionIdentity.missingWeakImports, [Data("@loader_path/Missing.dylib".utf8)])
        XCTAssertThrowsError(try Graph.inspectForTesting(library: required, libraries: fixture.libraries) { _ in false }) {
            XCTAssertEqual($0 as? Graph.Failure, .unresolvedRequiredDependency)
        }
    }

    func testCycleProducesEachCanonicalImageOnce() throws {
        let fixture = try DependencyGraphFixture(); defer { fixture.remove() }
        let root = try fixture.write("A.dylib", dependencies: [("@loader_path/B.dylib", false)])
        let child = try fixture.write("B.dylib", dependencies: [("@loader_path/A.dylib", false)])

        let snapshot = try Graph.inspectForTesting(library: root, libraries: fixture.libraries) { _ in false }

        XCTAssertEqual(snapshot.images, try [root, child].map(posixCanonical))
    }

    func testResolvedAndMissingParentTraversalCannotEscapeLibraryRoot() throws {
        let fixture = try DependencyGraphFixture(); defer { fixture.remove() }
        let outside = try fixture.writeOutside("Outside.dylib")
        let alias = fixture.libraries.appendingPathComponent("escape.dylib")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
        let resolvedEscape = try fixture.write("resolved-root", dependencies: [("@loader_path/escape.dylib", false)])
        let missingEscape = try fixture.write("missing-root", dependencies: [("@loader_path/../../Missing.dylib", true)])

        XCTAssertThrowsError(try Graph.inspectForTesting(
            library: resolvedEscape, libraries: fixture.libraries
        ) { _ in false }) {
            XCTAssertEqual($0 as? Graph.Failure, .escapedLibraryRoot)
        }
        XCTAssertThrowsError(try Graph.inspectForTesting(
            library: missingEscape, libraries: fixture.libraries
        ) { _ in false }) {
            XCTAssertEqual($0 as? Graph.Failure, .unresolvedRequiredDependency)
        }
    }

    func testMissingSystemRunpathCannotTextuallyEscapeAfterAbsentComponent() throws {
        let fixture = try DependencyGraphFixture(); defer { fixture.remove() }
        for (name, runpath) in [
            ("runpath-escape-root", "/usr/lib/FusionMissing/../../../private/tmp"),
            ("runpath-trailing-parent-root", "/usr/lib/FusionMissing/.."),
        ] {
            let root = try fixture.write(
                name,
                dependencies: [("@rpath/Missing.dylib", true)],
                rpaths: [runpath]
            )
            XCTAssertThrowsError(try Graph.inspectForTesting(
                library: root, libraries: fixture.libraries
            ) { _ in false }) {
                XCTAssertEqual($0 as? Graph.Failure, .unresolvedRequiredDependency)
            }
        }
    }

    func testWhollyUnresolvedWeakImportRequiresEveryAttemptedContextToBePermitted() throws {
        let fixture = try DependencyGraphFixture(); defer { fixture.remove() }
        let unsafe = fixture.libraries.appendingPathComponent("unsafe", isDirectory: true)
        let safe = fixture.libraries.appendingPathComponent("safe", isDirectory: true)
        try FileManager.default.createDirectory(at: unsafe, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: safe.appendingPathComponent("Missing"), withIntermediateDirectories: true)
        let root = try fixture.write(
            "weak-context-root",
            dependencies: [("@rpath/Missing/../Absent.dylib", true)],
            rpaths: ["@loader_path/unsafe", "@loader_path/safe"]
        )

        XCTAssertThrowsError(try Graph.inspectForTesting(library: root, libraries: fixture.libraries) { _ in false }) {
            XCTAssertEqual($0 as? Graph.Failure, .unresolvedRequiredDependency)
        }
    }

    func testUnsafeMissingCandidateStillPermitsLaterResolvedFallback() throws {
        let fixture = try DependencyGraphFixture(); defer { fixture.remove() }
        let unsafe = fixture.libraries.appendingPathComponent("unsafe", isDirectory: true)
        let safeMissing = fixture.libraries.appendingPathComponent("safe/Missing", isDirectory: true)
        try FileManager.default.createDirectory(at: unsafe, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: safeMissing, withIntermediateDirectories: true)
        let child = try fixture.write("safe/Present.dylib")
        let root = try fixture.write(
            "fallback-root",
            dependencies: [("@rpath/Missing/../Present.dylib", false)],
            rpaths: ["@loader_path/unsafe", "@loader_path/safe"]
        )

        let snapshot = try Graph.inspectForTesting(library: root, libraries: fixture.libraries) { _ in false }
        XCTAssertEqual(snapshot.images, try [root, child].map(posixCanonical))
    }

    func testReinspectionDetectsChangedLibraryAlias() throws {
        let fixture = try DependencyGraphFixture(createDefaultLibraries: false); defer { fixture.remove() }
        let first = fixture.root.appendingPathComponent("Libraries-A", isDirectory: true)
        let second = fixture.root.appendingPathComponent("Libraries-B", isDirectory: true)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
        try graphThin().write(to: first.appendingPathComponent("sourcekitdInProc"))
        try graphThin().write(to: second.appendingPathComponent("sourcekitdInProc"))
        let alias = fixture.root.appendingPathComponent("Libraries", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)
        let library = alias.appendingPathComponent("sourcekitdInProc")

        let before = try Graph.inspectForTesting(library: library, libraries: alias) { _ in false }
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: second)
        let after = try Graph.inspectForTesting(library: library, libraries: alias) { _ in false }

        XCTAssertNotEqual(before, after)
    }

    func testResolutionIdentityUsesExactUnicodeInputBytes() throws {
        let fixture = try DependencyGraphFixture(); defer { fixture.remove() }
        _ = try fixture.write("sourcekitdInProc")
        let composed = "Caf\u{00e9}"
        let decomposed = "Cafe\u{0301}"
        let composedAlias = try exactFileURL(fixture.root.path + "/" + composed)
        let decomposedAlias = try exactFileURL(fixture.root.path + "/" + decomposed)
        XCTAssertNotEqual(Data(composedAlias.path.utf8), Data(decomposedAlias.path.utf8))
        try FileManager.default.createSymbolicLink(at: composedAlias, withDestinationURL: fixture.libraries)
        XCTAssertTrue(FileManager.default.fileExists(atPath: decomposedAlias.path))

        let composedLibrary = try exactFileURL(composedAlias.path + "/sourcekitdInProc")
        let decomposedLibrary = try exactFileURL(decomposedAlias.path + "/sourcekitdInProc")

        let first = try Graph.inspectForTesting(
            library: composedLibrary, libraries: composedAlias
        ) { _ in false }
        let second = try Graph.inspectForTesting(
            library: decomposedLibrary, libraries: decomposedAlias
        ) { _ in false }

        XCTAssertEqual(first.images, second.images)
        XCTAssertNotEqual(first.resolutionIdentity, second.resolutionIdentity)
    }

    func testRealCommandLineToolsAndXcodeDependencyGraphs() throws {
        let requiredImageNames: Set<String> = [
            "sourcekitdInProc",
            "lib_CompilerSwiftIDEUtils.dylib",
            "lib_CompilerSwiftCompilerPluginMessageHandling.dylib",
            "lib_CompilerSwiftSyntaxMacroExpansion.dylib",
            "lib_CompilerSwiftSyntaxMacros.dylib",
            "lib_CompilerSwiftLexicalLookup.dylib",
            "lib_CompilerSwiftIfConfig.dylib",
            "lib_CompilerSwiftOperators.dylib",
            "lib_CompilerSwiftSyntaxBuilder.dylib",
            "lib_CompilerSwiftParserDiagnostics.dylib",
            "lib_CompilerSwiftParser.dylib",
            "lib_CompilerSwiftBasicFormat.dylib",
            "lib_CompilerSwiftDiagnostics.dylib",
            "lib_CompilerSwiftSyntax.dylib",
        ]
        let recognizedVersionedImages: Set<String> = [
            "lib_CompilerSwiftWarningControl.dylib",
        ]
        let installations = [
            "/Library/Developer/CommandLineTools/usr/lib",
            "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib",
        ]
        var inspected = 0
        for path in installations {
            let libraries = try posixCanonical(URL(fileURLWithPath: path, isDirectory: true))
            let libraryAlias = libraries.appendingPathComponent("sourcekitdInProc.framework/sourcekitdInProc")
            guard FileManager.default.fileExists(atPath: libraryAlias.path) else { continue }
            let library = try posixCanonical(libraryAlias)
            let snapshot = try Graph.inspect(library: library, libraries: libraries)
            let imageNames = snapshot.images.map(\.lastPathComponent)
            let directDependencyNames = Set(try NativeLanguageServiceMachO.read(library).dependencies.map {
                ($0.path as NSString).lastPathComponent
            })
            let expectedImageNames = requiredImageNames.union(
                recognizedVersionedImages.intersection(directDependencyNames)
            )

            XCTAssertEqual(snapshot.images.first, library, path)
            XCTAssertEqual(Set(imageNames), expectedImageNames, path)
            XCTAssertEqual(imageNames.count, expectedImageNames.count, path)
            XCTAssertTrue(snapshot.images.allSatisfy {
                $0.path.hasPrefix(libraries.path + "/")
            }, path)
            XCTAssertFalse(snapshot.searchDirectories.isEmpty, path)
            inspected += 1
        }
        if inspected == 0 { throw XCTSkip("No supported SourceKit installation is present") }
    }
}

private func posixCanonical(_ url: URL) throws -> URL {
    guard let resolved = Darwin.realpath(url.path, nil) else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    defer { Darwin.free(resolved) }
    guard let path = String(validatingUTF8: resolved) else { throw POSIXError(.EILSEQ) }
    return URL(fileURLWithPath: path, isDirectory: false)
}

/// Builds a file URL through percent-encoded bytes so Foundation does not
/// normalize canonically equivalent Unicode spellings before graph inspection.
private func exactFileURL(_ path: String) throws -> URL {
    var encoded = ""
    for byte in path.utf8 {
        switch byte {
        case 0x2f, 0x2d, 0x2e, 0x5f, 0x7e, 0x30...0x39, 0x41...0x5a, 0x61...0x7a:
            encoded.append(Character(UnicodeScalar(byte)))
        default:
            encoded += String(format: "%%%02X", byte)
        }
    }
    guard let url = URL(string: "file://" + encoded), url.isFileURL else {
        throw POSIXError(.EINVAL)
    }
    return url
}

private final class DependencyGraphFixture {
    let root: URL
    let libraries: URL

    init(createDefaultLibraries: Bool = true) throws {
        root = URL(fileURLWithPath: "/private/tmp/fusion-language-service-graph-\(UUID().uuidString)",
                   isDirectory: true)
        libraries = root.appendingPathComponent("Libraries", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        if createDefaultLibraries {
            try FileManager.default.createDirectory(at: libraries, withIntermediateDirectories: false)
        }
    }

    func write(
        _ relativePath: String,
        dependencies: [(String, Bool)] = [],
        rpaths: [String] = []
    ) throws -> URL {
        let url = libraries.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try graphThin(dependencies: dependencies, rpaths: rpaths).write(to: url, options: .withoutOverwriting)
        return url
    }

    func writeOutside(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try graphThin().write(to: url, options: .withoutOverwriting)
        return url
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
    deinit { remove() }
}

#if arch(arm64)
private let graphHostCPUType: UInt32 = 0x0100_000c
#elseif arch(x86_64)
private let graphHostCPUType: UInt32 = 0x0100_0007
#endif

private func graphThin(
    dependencies: [(String, Bool)] = [],
    rpaths: [String] = []
) -> Data {
    let commands = dependencies.map { graphStringCommand($0.1 ? 0x8000_0018 : 0x0c, path: $0.0, headerSize: 24) }
        + rpaths.map { graphStringCommand(0x8000_001c, path: $0, headerSize: 12) }
    let payload = commands.reduce(into: Data()) { $0.append($1) }
    var result = Data()
    result.graphAppendLittleEndian(0xfeed_facf)
    result.graphAppendLittleEndian(graphHostCPUType)
    result.graphAppendLittleEndian(0)
    result.graphAppendLittleEndian(6)
    result.graphAppendLittleEndian(UInt32(commands.count))
    result.graphAppendLittleEndian(UInt32(payload.count))
    result.graphAppendLittleEndian(0)
    result.graphAppendLittleEndian(0)
    result.append(payload)
    return result
}

private func graphStringCommand(_ command: UInt32, path: String, headerSize: Int) -> Data {
    let pathData = Data(path.utf8)
    let size = ((headerSize + pathData.count + 1 + 7) / 8) * 8
    var result = Data()
    result.graphAppendLittleEndian(command)
    result.graphAppendLittleEndian(UInt32(size))
    result.graphAppendLittleEndian(UInt32(headerSize))
    result.append(Data(repeating: 0, count: headerSize - result.count))
    result.append(pathData)
    result.append(0)
    result.append(Data(repeating: 0, count: size - result.count))
    return result
}

private extension Data {
    mutating func graphAppendLittleEndian(_ value: UInt32) {
        append(UInt8(truncatingIfNeeded: value))
        append(UInt8(truncatingIfNeeded: value >> 8))
        append(UInt8(truncatingIfNeeded: value >> 16))
        append(UInt8(truncatingIfNeeded: value >> 24))
    }
}

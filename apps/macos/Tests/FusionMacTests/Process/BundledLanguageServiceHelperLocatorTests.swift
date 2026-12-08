import Foundation
import XCTest
@testable import FusionMac

final class BundledLanguageServiceHelperLocatorTests: XCTestCase {
    typealias Language = BundledLanguageServiceHelperLocator
    typealias Terminal = BundledTerminalHelperLocator

    func testAdHocSealedBundleReturnsOnlyLanguageHelperAndRunnerCannotProductionLocate() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.sign()
        try assertLanguageAccepted(fixture)
        XCTAssertTrue(fixture.bundle.path.hasPrefix("/private/tmp/"))
        XCTAssertTrue(fixture.bundle.path.contains("/payload.noindex/Fusion.app"))
        XCTAssertThrowsError(try Language().locate()) {
            XCTAssertEqual($0 as? Language.Failure, .invalidBundlePath)
        }
    }

    func testWrongLanguageHelperAndOuterIdentifiersAreRefused() throws {
        for wrongHelper in [true, false] {
            let fixture = try Fixture(); defer { fixture.remove() }
            try fixture.sign(languageID: wrongHelper ? "foreign.language-helper" : Fixture.languageID,
                             appID: wrongHelper ? Fixture.appID : "foreign.app")
            assertLanguageRefused(fixture, reason: .wrongSigningIdentity)
        }
    }

    func testUnsignedAndResignedReplacementLanguageHelperInvalidateOuterSeal() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.sign(); try assertLanguageAccepted(fixture)
        try fixture.command(["--remove-signature", fixture.languageHelper.path])
        assertLanguageRefused(fixture, reason: .invalidSignature)

        try fixture.sign(); try assertLanguageAccepted(fixture)
        try FileManager.default.removeItem(at: fixture.languageHelper)
        try FileManager.default.copyItem(atPath: "/usr/bin/false", toPath: fixture.languageHelper.path)
        try fixture.command(["--force", "--sign", "-", "--identifier", Fixture.languageID, fixture.languageHelper.path])
        try fixture.command(["--verify", "--strict", fixture.languageHelper.path])
        assertLanguageRefused(fixture, reason: .invalidSignature)
    }

    func testMissingNonexecutingAndSymbolicLanguageHelpersAreRefused() throws {
        enum Fault { case missing, nonexecuting, symbolic }
        for fault in [Fault.missing, .nonexecuting, .symbolic] {
            let fixture = try Fixture(); defer { fixture.remove() }
            try fixture.sign()
            switch fault {
            case .missing:
                try FileManager.default.removeItem(at: fixture.languageHelper)
            case .nonexecuting:
                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.languageHelper.path)
            case .symbolic:
                try FileManager.default.removeItem(at: fixture.languageHelper)
                try FileManager.default.createSymbolicLink(atPath: fixture.languageHelper.path, withDestinationPath: "/usr/bin/true")
            }
            assertLanguageRefused(fixture, reason: .invalidHelper)
        }
    }

    func testBothSealedHelpersResolveDistinctPathsAndSwappedIdentifiersFailBothRoles() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.sign()
        try assertLanguageAccepted(fixture)
        try assertTerminalAccepted(fixture)
        XCTAssertNotEqual(fixture.languageHelper, fixture.terminalHelper)

        try fixture.sign(languageID: Fixture.terminalID, terminalID: Fixture.languageID)
        assertLanguageRefused(fixture, reason: .wrongSigningIdentity)
        assertTerminalRefused(fixture, reason: .wrongSigningIdentity)
    }

    private func assertLanguageAccepted(_ fixture: Fixture, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try Language.locateInFixtureBundle(fixture.bundle), fixture.languageHelper, file: file, line: line)
    }

    private func assertTerminalAccepted(_ fixture: Fixture, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try Terminal.locateInFixtureBundle(fixture.bundle), fixture.terminalHelper, file: file, line: line)
    }

    private func assertLanguageRefused(_ fixture: Fixture, reason: Language.Failure,
                                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try Language.locateInFixtureBundle(fixture.bundle), file: file, line: line) {
            XCTAssertEqual($0 as? Language.Failure, reason, file: file, line: line)
        }
    }

    private func assertTerminalRefused(_ fixture: Fixture, reason: Terminal.Failure,
                                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try Terminal.locateInFixtureBundle(fixture.bundle), file: file, line: line) {
            XCTAssertEqual($0 as? Terminal.Failure, reason, file: file, line: line)
        }
    }
}

private struct Fixture {
    static let appID = "com.obsidian-raven.fusion.mac.app"
    static let languageID = appID + ".language-service"
    static let terminalID = appID + ".terminal-bootstrap"

    let root: URL
    let bundle: URL
    let languageHelper: URL
    let terminalHelper: URL

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/FusionLanguageHelperLocator-\(UUID().uuidString)", isDirectory: true)
        bundle = root.appendingPathComponent("payload.noindex/Fusion.app", isDirectory: true)
        languageHelper = bundle.appendingPathComponent("Contents/Helpers/FusionLanguageServiceHelper")
        terminalHelper = bundle.appendingPathComponent("Contents/Helpers/FusionTerminalBootstrap")
        let executable = bundle.appendingPathComponent("Contents/MacOS/FusionMac")
        try FileManager.default.createDirectory(at: languageHelper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: languageHelper.path)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: terminalHelper.path)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: executable.path)
        let plist: [String: String] = ["CFBundlePackageType": "APPL", "CFBundleExecutable": "FusionMac", "CFBundleIdentifier": Self.appID]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
    }

    func sign(languageID: String = Fixture.languageID, terminalID: String = Fixture.terminalID,
              appID: String = Fixture.appID) throws {
        try command(["--force", "--sign", "-", "--identifier", languageID, languageHelper.path])
        try command(["--force", "--sign", "-", "--identifier", terminalID, terminalHelper.path])
        try command(["--force", "--sign", "-", "--identifier", appID, bundle.path])
    }

    func command(_ arguments: [String]) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw CocoaError(.executableRuntimeMismatch) }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

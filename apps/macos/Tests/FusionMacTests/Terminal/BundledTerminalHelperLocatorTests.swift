import Foundation
import XCTest
@testable import FusionMac

final class BundledTerminalHelperLocatorTests: XCTestCase {
    func testAdHocBundleReturnsOnlySealedFixedHelper() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.sign()
        try assertAccepted(fixture)
        // Canonical /private/tmp must remain accepted even though Foundation
        // standardization rewrites the existing fixture path through /tmp.
        XCTAssertTrue(fixture.bundle.path.hasPrefix("/private/tmp/"))
        XCTAssertTrue(fixture.bundle.path.contains("/payload.noindex/Fusion.app"))
        // A fixture does not authorize the test runner as the production app.
        XCTAssertThrowsError(try BundledTerminalHelperLocator().locate()) { error in
            XCTAssertEqual(error as? BundledTerminalHelperLocator.Failure, .invalidBundlePath)
        }
    }

    func testUnsignedHelperAndUnsignedOuterBundleAreRefused() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.sign()
        try assertAccepted(fixture)
        try fixture.command(["--remove-signature", fixture.helper.path])
        assertRefused(fixture.bundle, reason: .invalidSignature)
        try fixture.sign()
        try assertAccepted(fixture)
        try fixture.command(["--remove-signature", fixture.bundle.path])
        assertRefused(fixture.bundle, reason: .invalidSignature)
    }

    func testWrongHelperAndParentSigningIdentifiersAreRefused() throws {
        for wrongHelper in [true, false] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            try fixture.sign()
            try assertAccepted(fixture)
            try fixture.sign(helperID: wrongHelper ? "foreign.helper" : Fixture.helperID,
                             appID: wrongHelper ? Fixture.appID : "foreign.app")
            assertRefused(fixture.bundle, reason: .wrongSigningIdentity)
        }
    }

    func testReplacingIndividuallyValidHelperInvalidatesOuterSeal() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.sign()
        try assertAccepted(fixture)
        try FileManager.default.removeItem(at: fixture.helper)
        try FileManager.default.copyItem(atPath: "/usr/bin/false", toPath: fixture.helper.path)
        try fixture.command(["--force", "--sign", "-", "--identifier", Fixture.helperID, fixture.helper.path])
        try fixture.command(["--verify", "--strict", fixture.helper.path])
        assertRefused(fixture.bundle, reason: .invalidSignature)
    }

    func testSymbolicHelperAndSymbolicBundleAncestorAreRefused() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.sign()
        try assertAccepted(fixture)
        let alias = fixture.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.root)
        let aliasedBundle = alias.appendingPathComponent("payload.noindex/Fusion.app")
        XCTAssertEqual(aliasedBundle.resolvingSymlinksInPath(), fixture.bundle.resolvingSymlinksInPath())
        assertRefused(aliasedBundle, reason: .invalidBundlePath)
        try assertAccepted(fixture)
        try FileManager.default.removeItem(at: fixture.helper)
        try FileManager.default.createSymbolicLink(atPath: fixture.helper.path, withDestinationPath: "/usr/bin/true")
        assertRefused(fixture.bundle, reason: .invalidHelper)
    }

    func testNonExecutableHelperAndMisnamedBundleAreRefused() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.sign()
        try assertAccepted(fixture)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.helper.path)
        assertRefused(fixture.bundle, reason: .invalidHelper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.helper.path)
        try assertAccepted(fixture)
        let renamed = fixture.root.appendingPathComponent("Other.app")
        try FileManager.default.moveItem(at: fixture.bundle, to: renamed)
        assertRefused(renamed, reason: .invalidBundlePath)
    }

    private func assertAccepted(_ fixture: Fixture, file: StaticString = #filePath, line: UInt = #line) throws {
        // Throw on control failure so the subsequent negative cannot pass for
        // an unrelated earlier rejection.
        let actual = try BundledTerminalHelperLocator.locateInFixtureBundle(fixture.bundle)
        XCTAssertEqual(actual, fixture.helper, file: file, line: line)
    }

    private func assertRefused(_ bundle: URL, reason: BundledTerminalHelperLocator.Failure,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try BundledTerminalHelperLocator.locateInFixtureBundle(bundle), file: file, line: line) { error in
            XCTAssertEqual(error as? BundledTerminalHelperLocator.Failure, reason, file: file, line: line)
        }
    }

    private struct Fixture {
        static let appID = "com.obsidian-raven.fusion.mac.app"
        static let helperID = appID + ".terminal-bootstrap"
        let root: URL
        let bundle: URL
        let helper: URL

        init() throws {
            root = URL(fileURLWithPath: "/private/tmp/FusionTerminalLocator-\(UUID().uuidString)", isDirectory: true)
            bundle = root.appendingPathComponent("payload.noindex/Fusion.app", isDirectory: true)
            helper = bundle.appendingPathComponent("Contents/Helpers/FusionTerminalBootstrap")
            let executable = bundle.appendingPathComponent("Contents/MacOS/FusionMac")
            try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: helper.path)
            try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: executable.path)
            let plist: [String: String] = ["CFBundlePackageType": "APPL", "CFBundleExecutable": "FusionMac", "CFBundleIdentifier": Self.appID]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        }

        func sign(helperID: String = Fixture.helperID, appID: String = Fixture.appID) throws {
            try command(["--force", "--sign", "-", "--identifier", helperID, helper.path])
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
}

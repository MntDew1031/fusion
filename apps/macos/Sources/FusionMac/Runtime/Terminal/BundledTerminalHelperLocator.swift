import Foundation

/// The terminal remains restricted to its fixed helper role and signing ID.
struct BundledTerminalHelperLocator {
    typealias Failure = BundledNativeHelperLocator.Failure

    func locate() throws -> URL {
        try BundledNativeHelperLocator(kind: .terminalBootstrap).locate()
    }

    static func locateInFixtureBundle(_ bundle: URL) throws -> URL {
        try BundledNativeHelperLocator.locateInFixtureBundle(bundle, kind: .terminalBootstrap)
    }
}

import Foundation

/// Finds only the language-service helper sealed into the current Fusion app.
/// Call again immediately before launch. This does not grant project access,
/// choose a toolchain or permit an unrestricted helper process.
struct BundledLanguageServiceHelperLocator {
    typealias Failure = BundledNativeHelperLocator.Failure

    func locate() throws -> URL {
        try BundledNativeHelperLocator(kind: .languageService).locate()
    }

    static func locateInFixtureBundle(_ bundle: URL) throws -> URL {
        try BundledNativeHelperLocator.locateInFixtureBundle(bundle, kind: .languageService)
    }
}

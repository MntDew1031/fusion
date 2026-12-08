import Darwin
import Foundation
import Security

/// Closed native helper roles, sealed into the live Fusion app. There is no
/// arbitrary filename/identifier, PATH search, or developer executable fallback.
/// The caller still owns project authority, launch admission and process cleanup.
struct BundledNativeHelperLocator {
    enum Kind {
        case terminalBootstrap, languageService, runtimeNode
        fileprivate var filename: String {
            switch self {
            case .terminalBootstrap: return "FusionTerminalBootstrap"
            case .languageService: return "FusionLanguageServiceHelper"
            case .runtimeNode: return "fusion-node"
            }
        }
        fileprivate var identifier: String {
            switch self {
            case .terminalBootstrap: return "com.obsidian-raven.fusion.mac.app.terminal-bootstrap"
            case .languageService: return "com.obsidian-raven.fusion.mac.app.language-service"
            case .runtimeNode: return "com.obsidian-raven.fusion.mac.app.runtime-node"
            }
        }
    }
    let kind: Kind
    enum Failure: Error, Equatable {
        case invalidBundlePath
        case invalidHelper
        case invalidSignature
        case wrongSigningIdentity
        case currentProcessMismatch
    }

    private static let appIdentifier = "com.obsidian-raven.fusion.mac.app"

    func locate() throws -> URL {
        let bundle = Bundle.main.bundleURL
        let helper = try Self.validatedHelper(in: bundle, kind: kind, bundleName: "Fusion.app",
                                              appIdentifier: Self.appIdentifier, helperIdentifier: kind.identifier)
        try Self.validateCurrentProcess(in: bundle)
        return helper
    }

    static func locateRuntimeNode() throws -> URL {
        let bundle = Bundle.main.bundleURL
#if FUSION_QA_PROFILE && !FUSION_RELEASE_BUILD
        guard let identifier = Bundle.main.bundleIdentifier,
              identifier.hasPrefix("com.obsidian-raven.fusion.mac.qa.") else {
            throw Failure.wrongSigningIdentity
        }
        let name = "Fusion Chat QA.app"
#else
        let identifier = appIdentifier
        let name = "Fusion.app"
#endif
        let helper = try validatedHelper(in: bundle, kind: .runtimeNode, bundleName: name,
                                         appIdentifier: identifier, helperIdentifier: identifier + ".runtime-node")
        try validateCurrentProcess(in: bundle)
        return helper
    }

#if DEBUG && !FUSION_RELEASE_BUILD && !FUSION_BUNDLED_NODE_QA
    static func locateRuntimeNodeInFixture(_ bundle: URL) throws -> URL {
        try validatedHelper(in: bundle, kind: .runtimeNode, bundleName: "Fusion.app",
                            appIdentifier: appIdentifier, helperIdentifier: Kind.runtimeNode.identifier,
                            allowAdHocRuntime: true)
    }
#endif

    private static func validateCurrentProcess(in bundle: URL) throws {
        // Static validation alone could authorize a replacement app on disk.
        // Validate the live process against its backing code, then require its
        // CodeDirectory hash to equal the app we just validated.
        var current: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &current) == errSecSuccess,
              let current,
              SecCodeCheckValidity(current, SecCSFlags(), nil) == errSecSuccess else {
            throw Failure.currentProcessMismatch
        }
        var currentStatic: SecStaticCode?
        var currentPath: CFURL?
        guard SecCodeCopyStaticCode(current, SecCSFlags(), &currentStatic) == errSecSuccess,
              let currentStatic,
              SecCodeCopyPath(currentStatic, SecCSFlags(), &currentPath) == errSecSuccess,
              let currentPath,
              (currentPath as URL).standardizedFileURL.path.utf8.elementsEqual(bundle.standardizedFileURL.path.utf8) else {
            throw Failure.currentProcessMismatch
        }
        let liveInformation = try Self.signingInformation(currentStatic)
        let diskInformation = try Self.signingInformation(Self.staticCode(at: bundle))
        guard let liveHash = liveInformation[kSecCodeInfoUnique] as? Data,
              let diskHash = diskInformation[kSecCodeInfoUnique] as? Data,
              liveHash == diskHash else { throw Failure.currentProcessMismatch }
    }

    /// Internal fixture boundary: validates a disposable signed bundle without
    /// pretending that XCTest itself is Fusion. Production calls only locate().
    static func locateInFixtureBundle(_ bundle: URL, kind: Kind) throws -> URL {
        try validatedHelper(in: bundle, kind: kind, bundleName: "Fusion.app",
                            appIdentifier: appIdentifier, helperIdentifier: kind.identifier)
    }

#if FUSION_CHATSTORE_69E_QA_PROFILE
    @MainActor static func locateChatstoreQATerminal() throws -> URL {
        let bundle = Bundle.main.bundleURL
        let identifier = "com.obsidian-raven.fusion.mac.qa." + NativeQAProfile.configuration.candidateID.lowercased()
        let helper = try validatedHelper(in: bundle, kind: .terminalBootstrap, bundleName: "Fusion Chat QA.app",
                                         appIdentifier: identifier, helperIdentifier: identifier + ".terminal-bootstrap")
        let appInfo = try signingInformation(staticCode(at: bundle))
        let helperInfo = try signingInformation(staticCode(at: helper))
        guard let appCertificate = (appInfo[kSecCodeInfoCertificates] as? [SecCertificate])?.first,
              let helperCertificate = (helperInfo[kSecCodeInfoCertificates] as? [SecCertificate])?.first,
              SecCertificateCopyData(appCertificate) as Data == SecCertificateCopyData(helperCertificate) as Data else {
            throw Failure.wrongSigningIdentity
        }
        try validateCurrentProcess(in: bundle)
        return helper
    }
#endif

    private static func validatedHelper(in bundle: URL, kind: Kind, bundleName: String,
                                        appIdentifier: String, helperIdentifier: String,
                                        allowAdHocRuntime: Bool = false) throws -> URL {
        guard bundle.isFileURL, bundle.path.hasPrefix("/"),
              bundle.lastPathComponent == bundleName,
              !bundle.path.utf8.contains(0) else {
            throw Failure.invalidBundlePath
        }
        // Foundation rewrites an existing /private/tmp path to /tmp while
        // standardizing it. Check actual path components with lstat instead;
        // a standardized-string equality check rejects a real canonical tree.
        try validateDirectoryChain(bundle)
        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
        let helpers = contents.appendingPathComponent(
            kind == .runtimeNode ? "Resources/Updater" : "Helpers", isDirectory: true
        )
        try validateDirectoryChain(helpers)
        let helper = helpers.appendingPathComponent(kind.filename)
        var helperStatus = stat()
        guard lstat(helper.path, &helperStatus) == 0,
              helperStatus.st_mode & S_IFMT == S_IFREG,
              helperStatus.st_mode & 0o111 != 0,
              helperStatus.st_size > 0,
              access(helper.path, X_OK) == 0 else { throw Failure.invalidHelper }
        let app = try staticCode(at: bundle)
        let executable = try staticCode(at: helper)
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCheckValidity(app, flags, nil) == errSecSuccess,
              SecStaticCodeCheckValidity(executable, flags, nil) == errSecSuccess else {
            throw Failure.invalidSignature
        }
        let appInfo = try signingInformation(app)
        let helperInfo = try signingInformation(executable)
        guard appInfo[kSecCodeInfoIdentifier] as? String == appIdentifier,
              helperInfo[kSecCodeInfoIdentifier] as? String == helperIdentifier,
              let appFlags = appInfo[kSecCodeInfoFlags] as? NSNumber,
              let helperFlags = helperInfo[kSecCodeInfoFlags] as? NSNumber else {
            throw Failure.wrongSigningIdentity
        }
        let appAdHoc = appFlags.uint32Value & 0x2 != 0 // CS_ADHOC
        let helperAdHoc = helperFlags.uint32Value & 0x2 != 0
        guard kind != .runtimeNode || allowAdHocRuntime || !appAdHoc else {
            throw Failure.wrongSigningIdentity
        }
#if FUSION_CHATSTORE_69E_QA_PROFILE
        // The signed local QA bundle can use a private certificate without a team.
        // Its caller checks the exact leaf certificate in addition to this resource seal.
        if kind != .runtimeNode, appIdentifier != Self.appIdentifier, !appAdHoc, !helperAdHoc {
            return helper
        }
#endif
        if appAdHoc {
            // The validated outer resource seal binds this exact nested helper;
            // "both ad hoc" alone would not establish common ownership.
            guard helperAdHoc else { throw Failure.wrongSigningIdentity }
        } else {
            guard !helperAdHoc,
                  let team = appInfo[kSecCodeInfoTeamIdentifier] as? String,
                  !team.isEmpty,
                  kind != .runtimeNode || team == "TEAMIDTODO",
                  helperInfo[kSecCodeInfoTeamIdentifier] as? String == team else {
                throw Failure.wrongSigningIdentity
            }
        }
        return helper
    }

    private static func validateDirectoryChain(_ url: URL) throws {
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        for component in url.pathComponents.dropFirst() {
            guard component != ".", component != ".." else { throw Failure.invalidBundlePath }
            current.appendPathComponent(component, isDirectory: true)
            var status = stat()
            guard lstat(current.path, &status) == 0,
                  status.st_mode & S_IFMT == S_IFDIR else { throw Failure.invalidBundlePath }
        }
    }

    private static func staticCode(at url: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &code) == errSecSuccess,
              let code else { throw Failure.invalidSignature }
        return code
    }

    private static func signingInformation(_ code: SecStaticCode) throws -> NSDictionary {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let information else { throw Failure.invalidSignature }
        return information as NSDictionary
    }
}

import Darwin
import Foundation

/// Resolves the app's sealed Node runtime and its JavaScript entry point.
struct BundledNativeRuntimeExecutableLocator: NativeRuntimeExecutableLocating {
#if DEBUG && !FUSION_RELEASE_BUILD && !FUSION_BUNDLED_NODE_QA
    private let resourcesURL: URL
    private let nodeCandidates: [URL]

    init(
        resourcesURL: URL? = Bundle.main.resourceURL,
        nodeCandidates: [URL] = [
            URL(fileURLWithPath: "/opt/homebrew/bin/node"),
            URL(fileURLWithPath: "/usr/local/bin/node"),
        ]
    ) {
        self.resourcesURL = resourcesURL ?? URL(fileURLWithPath: "/nonexistent-fusion-resources")
        self.nodeCandidates = nodeCandidates
    }
#else
    private let resourcesURL = Bundle.main.resourceURL ?? URL(fileURLWithPath: "/nonexistent-fusion-resources")
#endif

    func locate() throws -> NativeRuntimeExecutableLocation {
        let canonicalResources = resourcesURL.standardizedFileURL
        let helper = canonicalResources
            .appendingPathComponent("fusion-native-runtime.cjs", isDirectory: false)
            .standardizedFileURL
        let prefix = canonicalResources.path.hasSuffix("/")
            ? canonicalResources.path
            : canonicalResources.path + "/"
        guard helper.path.hasPrefix(prefix), isRegularNonSymbolicFile(helper) else {
            throw NativeRuntimeError.runtimeUnavailable
        }
        return NativeRuntimeExecutableLocation(
            executableURL: try locateNode(in: canonicalResources),
            arguments: [helper.path],
            currentDirectoryURL: canonicalResources
        )
    }

    private func locateNode(in resources: URL) throws -> URL {
#if DEBUG && !FUSION_RELEASE_BUILD && !FUSION_BUNDLED_NODE_QA
        var status = stat()
        let bundled = resources.appendingPathComponent("Updater/fusion-node")
        if lstat(bundled.path, &status) != 0, errno == ENOENT {
            guard let node = nodeCandidates.first(where: {
                $0.isFileURL && $0.path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0.path)
            }) else { throw NativeRuntimeError.runtimeUnavailable }
            return node
        }
#endif
        do {
#if DEBUG && !FUSION_RELEASE_BUILD && !FUSION_BUNDLED_NODE_QA
            if resources != Bundle.main.resourceURL?.standardizedFileURL {
                // Foundation can rewrite /private/var to its /var symlink
                // when standardizing URLs. Signature verification needs the
                // original physical fixture path for its directory checks.
                let bundle = resourcesURL.deletingLastPathComponent().deletingLastPathComponent()
                return try BundledNativeHelperLocator.locateRuntimeNodeInFixture(bundle)
            }
#endif
            return try BundledNativeHelperLocator.locateRuntimeNode()
        } catch {
            throw NativeRuntimeError.runtimeUnavailable
        }
    }

    private func isRegularNonSymbolicFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            return false
        }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }
}

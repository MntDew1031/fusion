import Foundation

/// One app-owned directory directly below Application Support. The journal's
/// existing descriptor bootstrap creates/validates this single private suffix;
/// no other feature's recovery graph or prior folder creation is assumed.
enum NativeGitIndexRecoveryLocation {
#if FUSION_QA_PROFILE
    @MainActor
#endif
    static var rootURL: URL {
#if FUSION_QA_PROFILE
        NativeQAProfile.configuration.root.appendingPathComponent("git-index", isDirectory: true)
#else
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.obsidian-raven.fusion.mac.dev.git-index", isDirectory: true)
#endif
    }
}

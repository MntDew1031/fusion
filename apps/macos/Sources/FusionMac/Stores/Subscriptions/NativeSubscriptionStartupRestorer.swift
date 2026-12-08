import Darwin
import Foundation

/// Shared by the app's windows. Opening another window must not undo Disconnect.
@MainActor
final class NativeSubscriptionStartupRestorer {
    private var attempted = false

    func restoreOnce(codex: () -> Void, claude: () -> Void) {
        guard !attempted else { return }
        attempted = true
        codex()
        claude()
    }

    static func accountDirectory(_ name: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Fusion/Subscriptions/" + name, isDirectory: true)
    }

    /// Restore only has work when the app has created an account namespace.
    /// Unexpected filesystem errors still go through the existing verifier.
    static func mayHaveSavedAccount(in directory: URL?) -> Bool {
        guard let directory else { return true }
        var information = stat()
        return lstat(directory.path, &information) == 0 || errno != ENOENT
    }
}

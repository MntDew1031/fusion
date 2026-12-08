import Darwin
import Foundation
import FusionCore

enum NativeGitMutationHookPolicy {
    enum Refusal: Error {
        case customPath, conventionalHook(String), unavailable
        var message: String {
            switch self {
            case .customPath: "This Git action cannot run the custom hooks selected by core.hooksPath."
            case .conventionalHook(let name): "This Git action cannot run the repository’s \(name) hook."
            case .unavailable: "Fusion could not verify the repository hooks for this action."
            }
        }
    }

    static func validate(_ keys: Data, exitCode: Int32?, stderr: Data) throws {
        guard stderr.isEmpty else { throw Refusal.unavailable }
        if exitCode == 0, !keys.isEmpty { throw Refusal.customPath }
        guard exitCode == 1, keys.isEmpty else { throw Refusal.unavailable }
    }

    static func refuseActiveHooks(in git: Int32, checkout: Bool, budget: ProjectResourceBudget) throws {
        let slot = try budget.reserve([.init(.fileDescriptor)])
        defer { slot.release() }
        let hooks = openat(git, "hooks", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard hooks >= 0 else {
            if errno == ENOENT { return }
            throw Refusal.unavailable
        }
        defer { close(hooks) }
        let names = checkout ? ["reference-transaction", "post-checkout"] : ["reference-transaction"]
        for name in names {
            var info = stat()
            if fstatat(hooks, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o111 == 0 else {
                    throw Refusal.conventionalHook(name)
                }
            } else if errno != ENOENT { throw Refusal.unavailable }
        }
    }
}

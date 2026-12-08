import Foundation

/// Selected explicitly from an already verified remote folder in SSH Hosts.
struct NativeSSHReviewedProject: Equatable, Sendable {
    let host: NativeSSHHost
    let pin: NativeSSHHelperPin
    let root: String

    @MainActor var isEnrolled: Bool {
        host.matchesEnrollment(NativeSSHStore.shared.hosts.first { $0.id == host.id })
    }

    var client: NativeSSHHelper {
        let socket: String?
        if case .agent = host.authentication {
            socket = getenv("SSH_AUTH_SOCK").flatMap { String(validatingCString: $0) }
        } else { socket = nil }
        return NativeSSHHelper(host: host, agentSocket: socket)
    }
}

extension WorkspaceStore {
    var currentSSHReviewedProject: NativeSSHReviewedProject? {
        guard !isClosed, !isInputFrozen, let sshReviewedProject, sshReviewedProject.isEnrolled else { return nil }
        return sshReviewedProject
    }
}

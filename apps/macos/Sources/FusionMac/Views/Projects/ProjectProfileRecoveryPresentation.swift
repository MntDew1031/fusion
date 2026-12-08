import Foundation

/// Presentation routing only. The service still validates every exact token.
@MainActor
enum ProjectProfileRecoveryPresentation {
    static let actionTitle = "Close Local Roots and Reload Profile…"

    enum Banner: Equatable {
        case none
        case conflict
        case awaitingConfirmation(isOwner: Bool)
        case recovering
        case failed(retryID: UUID, message: String)
    }

    static func canRequest(state: NativeProjectServices.ProfileRecoveryState,
                           windowPhase: ProjectWindowStore.Phase?, hasPendingDialog: Bool = false) -> Bool {
        state == .idle && windowPhase == .idle && !hasPendingDialog
    }

    static func confirmation(state: NativeProjectServices.ProfileRecoveryState,
                             windowID: UUID?) -> NativeProjectServices.ProfileRecoveryConfirmation? {
        guard case .awaitingConfirmation(let confirmation) = state,
              confirmation.ownerWindowID == windowID else { return nil }
        return confirmation
    }

    static func banner(state: NativeProjectServices.ProfileRecoveryState,
                       hasConflict: Bool, windowID: UUID?) -> Banner {
        switch state {
        case .idle: hasConflict ? .conflict : .none
        case .awaitingConfirmation(let confirmation):
            .awaitingConfirmation(isOwner: confirmation.ownerWindowID == windowID)
        case .recovering: .recovering
        case .failed(let failure): .failed(retryID: failure.retryID, message: failure.message)
        }
    }
}

import Foundation
import FusionCore

/// Native window adapter; no hosted session or provider participates in consent.
protocol ProjectAccessServing: Sendable {
    func loadProfile() async throws -> LocalProfileID
    func rememberedGrants() async throws -> [ProjectGrantRecord]
    func rememberedGrants(for project: NativeChatProjectReference) async throws -> [ProjectGrantRecord]
    func prepareSelection(pickerURL: URL, windowID: UUID, requestID: UUID,
                          persistence: ProjectGrantPersistence) async throws -> ProjectSelectionContext
    func prepareRememberedSelection(project: NativeChatProjectReference, grantID: ProjectGrantID?, windowID: UUID,
                                   requestID: UUID) async throws -> ProjectSelectionContext
    func rememberAgentReading(pickerURL: URL, current selection: ProjectSelectionContext) async throws
    func projectURL(for selection: ProjectSelectionContext) async throws -> URL
    func publishSelection(_ selection: ProjectSelectionContext) async throws -> ProjectSelectionContext
    func acknowledgeSelection(_ selection: ProjectSelectionContext) async throws
    func cancelSelection(requestID: UUID, windowID: UUID) async throws
    func childLease(grantID: ProjectGrantID, windowID: UUID) async throws -> any ProjectReaderRootLease
    func closeWindow(_ windowID: UUID) async throws
    func forget(_ prior: ProjectGrantRecord) async throws
}

extension ProjectAccessServing {
    func rememberedGrants(for project: NativeChatProjectReference) async throws -> [ProjectGrantRecord] { [] }
    func prepareRememberedSelection(project: NativeChatProjectReference, grantID: ProjectGrantID?, windowID: UUID,
                                   requestID: UUID) async throws -> ProjectSelectionContext {
        throw ProjectAccessError.grantUnavailable
    }
    func projectURL(for selection: ProjectSelectionContext) async throws -> URL {
        throw ProjectAccessError.grantUnavailable
    }
    func rememberAgentReading(pickerURL: URL, current selection: ProjectSelectionContext) async throws {
        throw ProjectAccessError.grantUnavailable
    }
}

extension ProjectAccessService: ProjectAccessServing {}

struct ProjectProfileSnapshot: Equatable, Sendable {
    let profileID: LocalProfileID
    let remembered: [ProjectGrantRecord]
}

struct ProjectProfileDrainOutcome: Equatable, Sendable {
    let nonLanguageCleanupWarning: Bool
    let languageServiceCleanupPending: Bool
    var cleanupWarning: Bool { nonLanguageCleanupWarning || languageServiceCleanupPending }

    init(cleanupWarning: Bool = false, languageServiceCleanupPending: Bool = false) {
        nonLanguageCleanupWarning = cleanupWarning
        self.languageServiceCleanupPending = languageServiceCleanupPending
    }
}

enum ProjectProfileRecoveryError: Error, Sendable { case invalidRecovery, notQuiescent }

/// Only the app-wide coordinator owns this admission barrier. Ordinary windows
/// cannot reload an owner through their narrower ProjectAccessServing interface.
protocol ProjectProfileRecovering: ProjectAccessServing {
    func beginProfileRecovery(recoveryID: UUID) async throws
    func drainProfileRecovery(recoveryID: UUID) async throws -> ProjectProfileDrainOutcome
    func reloadProfileAfterClosingRoots(recoveryID: UUID) async throws -> ProjectProfileSnapshot
    func completeProfileRecovery(recoveryID: UUID) async throws
}

extension ProjectAccessService: ProjectProfileRecovering {}

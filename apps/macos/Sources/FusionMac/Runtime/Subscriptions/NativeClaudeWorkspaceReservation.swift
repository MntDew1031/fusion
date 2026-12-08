import Foundation

/// Exact one-turn account reservation. Closures capture the original operation;
/// neither cleanup nor acknowledgment looks up a later request-ID successor.
final class NativeClaudeWorkspaceReservation: Sendable {
    typealias EventSink = @Sendable (NativeRuntimeEvent) throws -> Void
    private let generate: @Sendable (@escaping EventSink) async throws -> Void
    private let observe: @Sendable (NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState
    private let acknowledgeBody: @Sendable () async -> Bool

    init(run: @escaping @Sendable (@escaping EventSink) async throws -> Void,
         cleanup: @escaping @Sendable (NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState,
         acknowledge: @escaping @Sendable () async -> Bool) {
        generate = run; observe = cleanup; acknowledgeBody = acknowledge
    }
    func run(onEvent: @escaping EventSink) async throws { try await generate(onEvent) }
    /// Outside callers only: drives exact lower cancellation/finish and joins.
    func cleanup(_ mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState { await observe(mode) }
    /// The enclosing delivery observer calls this only after its producer joins.
    func acknowledge() async -> Bool { await acknowledgeBody() }
}

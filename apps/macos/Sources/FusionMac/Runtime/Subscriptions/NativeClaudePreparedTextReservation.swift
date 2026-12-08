import Foundation

/// One exact text operation. Cleanup and acknowledgment never rediscover a
/// current account turn by request ID, including after this ticket is returned.
final class NativeClaudePreparedTextReservation: Sendable {
    typealias EventSink = @Sendable (NativeRuntimeEvent) async throws -> Void
    private let generate: @Sendable (@escaping EventSink) async throws -> Void
    private let observe: @Sendable (NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState
    private let acknowledgeBody: @Sendable () async -> Bool
    init(run: @escaping @Sendable (@escaping EventSink) async throws -> Void,
         cleanup: @escaping @Sendable (NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState,
         acknowledge: @escaping @Sendable () async -> Bool) {
        generate = run; observe = cleanup; acknowledgeBody = acknowledge
    }
    func run(onEvent: @escaping EventSink) async throws { try await generate(onEvent) }
    func cleanup(_ mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState { await observe(mode) }
    func acknowledge() async -> Bool { await acknowledgeBody() }
}

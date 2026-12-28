import CryptoKit
import Foundation

/// Send-time scope only. It is never encoded, and its credential fingerprint stays in memory.
struct NativeModelContextProofScope: Hashable, Sendable {
    let kind: NativeLocalProviderKind
    let baseURL: String
    let modelID: String
    let manualTarget: Int?
    let targetLimit: Int?
    let requestedOutputTokens: Int
    let credentialFingerprint: Data
    let viaTailscale: Bool
    var namedConnectionID: UUID? = nil
    var credentialRevision: UUID? = nil
}

/// Nonsecret evidence; its exact encoded contents and credential are bound in Keychain.
struct NativePersistedContextProof: Codable, Equatable, Sendable {
    let version: Int
    let id: UUID
    let kind: NativeLocalProviderKind
    let canonicalBaseURL: String
    let modelID: String
    let manualTarget: Int?
    let targetLimit: Int
    let serverObservedInputTokens: Int
    let requestedOutputTokens: Int
    let markerEvidenceVersion: Int
    let namedConnectionID: UUID?
    let credentialRevision: UUID?

    init(connection: NativeModelConnection, proof: NativeModelContextLiveProof,
         namedConnectionID: UUID? = nil, credentialRevision: UUID? = nil) throws {
        guard !proof.viaTailscale,
              let target = NativeQwenContextNegotiation.localWorkerTargetLimit(for: connection),
              proof.matches(kind: connection.kind, baseURL: connection.baseURL, modelID: connection.modelID) else {
            throw NativeModelContextLiveProofError.invalidScope
        }
        version = 1; id = UUID(); kind = connection.kind
        canonicalBaseURL = connection.baseURL; modelID = connection.modelID
        manualTarget = connection.customContextLimit; targetLimit = target
        serverObservedInputTokens = proof.serverObservedInputTokens
        requestedOutputTokens = proof.requestedOutputTokens
        markerEvidenceVersion = 1
        self.namedConnectionID = namedConnectionID
        self.credentialRevision = credentialRevision
    }

    func matches(_ connection: NativeModelConnection) -> Bool {
        version == 1 && markerEvidenceVersion == 1 && kind == .litellm &&
            NativeQwenContextNegotiation.supportsModel(modelID) && connection.kind == kind &&
            connection.baseURL == canonicalBaseURL &&
            connection.modelID.utf8.elementsEqual(modelID.utf8) &&
            connection.customContextLimit == manualTarget &&
            NativeQwenContextNegotiation.supportsLocalWorkerProbeTarget(targetLimit) &&
            (manualTarget == nil || manualTarget == targetLimit) &&
            (connection.advertisedContextLimit == nil || manualTarget != nil ||
                connection.advertisedContextLimit == targetLimit)
    }

    func proof() throws -> NativeModelContextLiveProof {
        guard version == 1, markerEvidenceVersion == 1,
              try NativeModelEndpoint.canonicalBaseURL(canonicalBaseURL, kind: kind) == canonicalBaseURL else {
            throw NativeModelContextLiveProofError.invalidScope
        }
        return try NativeModelContextLiveProof(kind: kind, baseURL: canonicalBaseURL, modelID: modelID,
            serverObservedInputTokens: serverObservedInputTokens, requestedOutputTokens: requestedOutputTokens,
            preservedBoundaryMarkers: true)
    }

    func digest() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return Data(SHA256.hash(data: try encoder.encode(self)))
    }
}

struct NativeSavedContextProof: Codable {
    var version = 1
    let proof: NativePersistedContextProof?
}

@MainActor struct UserDefaultsNativeContextProofPreferences: NativeModelPreferences {
    static let key = "nativeModelContextProofs.v1"
    let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    func read() throws -> Data? {
        guard let value = defaults.object(forKey: Self.key) else { return nil }
        guard let data = value as? Data else { throw NativeModelConnectionError.preferencesUnavailable }
        return data
    }
    func write(_ value: Data) throws {
        defaults.set(value, forKey: Self.key)
        guard defaults.synchronize(), defaults.data(forKey: Self.key) == value else {
            throw NativeModelConnectionError.preferencesUnavailable
        }
    }
}

@MainActor final class EphemeralNativeContextProofPreferences: NativeModelPreferences {
    private var data: Data?
    func read() -> Data? { data }
    func write(_ value: Data) { data = value }
}

protocol NativeContextProofBindingVault: Sendable {
    func contains(_ record: NativePersistedContextProof, credentialFingerprint: Data) async throws -> Bool
    func save(_ record: NativePersistedContextProof, credentialFingerprint: Data) async throws
    func remove(id: UUID) async throws
}

/// Uses separate accounts in the existing model Keychain service. The secret-derived
/// fingerprint never enters the nonsecret preference or any runtime wire envelope.
actor KeychainNativeContextProofBindingVault: NativeContextProofBindingVault {
    static let accountPrefix = "context-proof."
    private let backend: any NativeKeychainBackend
    private struct Binding: Codable, Equatable {
        let credentialFingerprint: Data
        let recordDigest: Data
    }
    init(backend: any NativeKeychainBackend = SystemNativeModelKeychainBackend()) { self.backend = backend }
    func contains(_ record: NativePersistedContextProof, credentialFingerprint: Data) throws -> Bool {
        guard let data = try backend.read(account: Self.accountPrefix + record.id.uuidString) else { return false }
        guard data.count <= 1_000 else { return false }
        return try JSONDecoder().decode(Binding.self, from: data) == Binding(
            credentialFingerprint: credentialFingerprint, recordDigest: record.digest())
    }
    func save(_ record: NativePersistedContextProof, credentialFingerprint: Data) throws {
        let binding = try Binding(credentialFingerprint: credentialFingerprint, recordDigest: record.digest())
        try backend.write(JSONEncoder().encode(binding), account: Self.accountPrefix + record.id.uuidString)
    }
    func remove(id: UUID) throws { try backend.remove(account: Self.accountPrefix + id.uuidString) }
}

actor EphemeralNativeContextProofBindingVault: NativeContextProofBindingVault {
    private var bindings: [UUID: (Data, Data)] = [:]
    func contains(_ record: NativePersistedContextProof, credentialFingerprint: Data) throws -> Bool {
        guard let binding = bindings[record.id] else { return false }
        return try binding.0 == credentialFingerprint && binding.1 == record.digest()
    }
    func save(_ record: NativePersistedContextProof, credentialFingerprint: Data) throws {
        bindings[record.id] = (credentialFingerprint, try record.digest())
    }
    func remove(id: UUID) { bindings.removeValue(forKey: id) }
}

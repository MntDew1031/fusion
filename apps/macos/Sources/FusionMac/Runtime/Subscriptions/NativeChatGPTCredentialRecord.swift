import Foundation

enum NativeChatGPTCredentialRecordError: Error, Equatable {
    case invalidRecord, pendingOperation, storageUnavailable
}

/// Historical identity evidence is protected with the tokens, never accepted from preferences.
/// Decoding this value grants no authority: restore re-verifies both signatures and claims.
struct NativeChatGPTIdentityEvidence: Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private struct Proof: Codable, Sendable {
        let idToken: String
        let jwks: Data
        let receivedAt: Date
        let refreshStartedAt: Date?
    }
    private let original: Proof
    private let nonce: String
    private var latestRefresh: Proof?
    var idToken: String { latestRefresh?.idToken ?? original.idToken }
    var description: String { "NativeChatGPTIdentityEvidence([redacted])" }
    var debugDescription: String { description }

    init(idToken: String, jwks: Data, nonce: String, receivedAt: Date) {
        original = Proof(idToken: idToken, jwks: jwks, receivedAt: receivedAt, refreshStartedAt: nil)
        self.nonce = nonce
    }

    func refreshed(idToken: String, jwks: Data, startedAt: Date, receivedAt: Date) -> Self {
        var value = self
        value.latestRefresh = Proof(idToken: idToken, jwks: jwks, receivedAt: receivedAt, refreshStartedAt: startedAt)
        return value
    }

    func verify(expectedIdentity: NativeChatGPTAccountIdentity, credentialReceipt: Date) throws -> NativeChatGPTVerifiedIDToken {
        guard original.refreshStartedAt == nil, Self.valid(original, before: credentialReceipt),
              NativeChatGPTAccountIdentity.valid(nonce, maximum: 256) else {
            throw NativeChatGPTCredentialRecordError.invalidRecord
        }
        let initial = try NativeChatGPTTokenValidation.verifyClaims(original.idToken, jwks: original.jwks,
            clientID: expectedIdentity.clientID, nonce: nonce, now: original.receivedAt, expectedIdentity: expectedIdentity)
        guard let latestRefresh else { return initial }
        guard Self.valid(latestRefresh, before: credentialReceipt),
              latestRefresh.receivedAt >= original.receivedAt, let started = latestRefresh.refreshStartedAt,
              started.timeIntervalSince1970.isFinite, started >= original.receivedAt,
              started <= latestRefresh.receivedAt else { throw NativeChatGPTCredentialRecordError.invalidRecord }
        return try NativeChatGPTTokenValidation.verifyRefresh(latestRefresh.idToken, jwks: latestRefresh.jwks,
            original: initial, refreshStartedAt: started, now: latestRefresh.receivedAt)
    }

    private static func valid(_ proof: Proof, before receipt: Date) -> Bool {
        !proof.idToken.isEmpty && proof.idToken.utf8.count <= 32_768 &&
            !proof.jwks.isEmpty && proof.jwks.count <= 65_536 &&
            proof.receivedAt.timeIntervalSince1970.isFinite && proof.receivedAt.timeIntervalSince1970 >= 0 &&
            proof.receivedAt <= receipt
    }
}

/// One opaque registration and one atomic credential epoch. Pending records never restore ready authority.
struct NativeChatGPTCredentialRecord: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Phase: String, Codable, Sendable {
        case ready, authorizationPending, rotationPending, revocationPending, authorizationRequired, reauthorizationPending
    }
    // Two 64 KiB bearer strings + two 32 KiB JWTs + base64(two 64 KiB JWKS documents)
    // total 371,376 bytes; 512 KiB also bounds scope arrays, escaped identity and structural metadata.
    static let maximumBytes = 512 * 1024
    let registrationID: UUID
    let hostID: String
    let epoch: UUID
    let phase: Phase
    let operationID: UUID?
    private let credentials: NativeChatGPTCredentials?
    var identity: NativeChatGPTAccountIdentity? { credentials?.identity }
    var description: String { "NativeChatGPTCredentialRecord([redacted])" }
    var debugDescription: String { description }

    init(registrationID: UUID, hostID: String, credentials: NativeChatGPTCredentials, epoch: UUID = UUID()) throws {
        guard Self.validHost(hostID) else { throw NativeChatGPTCredentialRecordError.invalidRecord }
        let checked = try NativeChatGPTCredentials.restoring(accessToken: credentials.accessToken,
            refreshToken: credentials.refreshToken, scopes: credentials.scopes, receivedAt: credentials.receivedAt,
            expiresAt: credentials.expiresAt, hasUnqualifiedRefreshTiming: credentials.hasUnqualifiedRefreshTiming,
            identityEvidence: credentials.identityEvidence, expectedIdentity: credentials.identity)
        self.init(registrationID: registrationID, hostID: hostID, epoch: epoch, phase: .ready,
                  operationID: nil, credentials: checked)
    }

    /// Persist before the initial exchange. On restart this means an incomplete/uncertain sign-in.
    init(authorizationPending registrationID: UUID, hostID: String, operationID: UUID = UUID()) throws {
        guard Self.validHost(hostID) else { throw NativeChatGPTCredentialRecordError.invalidRecord }
        self.init(registrationID: registrationID, hostID: hostID, epoch: UUID(), phase: .authorizationPending,
                  operationID: operationID, credentials: nil)
    }

    private init(registrationID: UUID, hostID: String, epoch: UUID, phase: Phase,
                 operationID: UUID?, credentials: NativeChatGPTCredentials?) {
        self.registrationID = registrationID; self.hostID = hostID; self.epoch = epoch
        self.phase = phase; self.operationID = operationID; self.credentials = credentials
    }

    func markPending(_ phase: Phase, operationID: UUID = UUID()) throws -> Self {
        guard self.phase == .ready, credentials != nil, phase == .rotationPending || phase == .revocationPending || phase == .authorizationRequired || phase == .reauthorizationPending else {
            throw NativeChatGPTCredentialRecordError.pendingOperation
        }
        return Self(registrationID: registrationID, hostID: hostID, epoch: epoch, phase: phase,
                    operationID: operationID, credentials: credentials)
    }

    /// Access-token lifetime must still be checked by the account actor before catalog/run admission.
    func restoreReadyCredentials() throws -> NativeChatGPTCredentials {
        guard phase == .ready, let credentials else { throw NativeChatGPTCredentialRecordError.pendingOperation }
        return credentials
    }

    /// Only known, identity-bearing state can seed an explicit authorization. Pending outcomes cannot.
    func credentialsForReauthorization() throws -> NativeChatGPTCredentials {
        guard phase == .ready || phase == .authorizationRequired, let credentials else {
            throw NativeChatGPTCredentialRecordError.pendingOperation
        }
        return credentials
    }

    /// An unknown rotation cannot safely reuse the old refresh token even for a presumed-current revoke.
    func credentialsForRevocation() throws -> NativeChatGPTCredentials {
        guard phase == .ready || phase == .revocationPending || phase == .authorizationRequired, let credentials else {
            throw NativeChatGPTCredentialRecordError.pendingOperation
        }
        return credentials
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let value = Envelope(version: 1, issuer: NativeChatGPTAuthorizationAttempt.issuer,
            registrationID: registrationID, hostID: hostID, epoch: epoch, phase: phase, operationID: operationID,
            material: credentials.map(Material.init))
        do {
            let data = try encoder.encode(value)
            guard data.count <= Self.maximumBytes else { throw NativeChatGPTCredentialRecordError.invalidRecord }
            return data
        } catch { throw NativeChatGPTCredentialRecordError.invalidRecord }
    }

    static func decode(_ data: Data, registrationID: UUID, expectedHostID: String,
                       expectedIdentity: NativeChatGPTAccountIdentity? = nil, now: Date = Date()) throws -> Self {
        do {
            guard data.count <= maximumBytes, validHost(expectedHostID), now.timeIntervalSince1970.isFinite else {
                throw NativeChatGPTCredentialRecordError.invalidRecord
            }
            try NativeSubscriptionStrictJSON.validate(data, maximumBytes: maximumBytes)
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
            let value = try decoder.decode(Envelope.self, from: data)
            guard value.version == 1, value.issuer == NativeChatGPTAuthorizationAttempt.issuer,
                  value.registrationID == registrationID, value.hostID.utf8.elementsEqual(expectedHostID.utf8),
                  (value.phase == .ready) == (value.operationID == nil) else {
                throw NativeChatGPTCredentialRecordError.invalidRecord
            }
            let credentials: NativeChatGPTCredentials?
            if let material = value.material {
                guard value.phase != .authorizationPending, material.receivedAt <= now.addingTimeInterval(5),
                      Set(material.scopes).count == material.scopes.count else { throw NativeChatGPTCredentialRecordError.invalidRecord }
                let identity = try NativeChatGPTAccountIdentity(clientID: material.clientID, subject: material.subject)
                guard expectedIdentity == nil || expectedIdentity == identity else { throw NativeChatGPTCredentialRecordError.invalidRecord }
                credentials = try NativeChatGPTCredentials.restoring(accessToken: material.accessToken,
                    refreshToken: material.refreshToken, scopes: Set(material.scopes), receivedAt: material.receivedAt,
                    expiresAt: material.expiresAt, hasUnqualifiedRefreshTiming: material.hasUnqualifiedRefreshTiming,
                    identityEvidence: material.identityEvidence, expectedIdentity: identity)
            } else {
                guard value.phase == .authorizationPending, expectedIdentity == nil else {
                    throw NativeChatGPTCredentialRecordError.invalidRecord
                }
                credentials = nil
            }
            return Self(registrationID: value.registrationID, hostID: value.hostID, epoch: value.epoch,
                        phase: value.phase, operationID: value.operationID, credentials: credentials)
        } catch { throw NativeChatGPTCredentialRecordError.invalidRecord }
    }

    private static func validHost(_ value: String) -> Bool {
        guard value.hasPrefix("urn:uuid:"), value.utf8.count == 45,
              let uuid = UUID(uuidString: String(value.dropFirst(9))) else { return false }
        return uuid.uuid.6 >> 4 == 4 && uuid.uuid.8 >> 6 == 2
    }

    private struct Envelope: Codable {
        let version: Int
        let issuer: String
        let registrationID: UUID
        let hostID: String
        let epoch: UUID
        let phase: Phase
        let operationID: UUID?
        let material: Material?
    }
    private struct Material: Codable {
        let clientID: String
        let subject: String
        let accessToken: String
        let refreshToken: String
        let scopes: [String]
        let receivedAt: Date
        let expiresAt: Date
        let hasUnqualifiedRefreshTiming: Bool
        let identityEvidence: NativeChatGPTIdentityEvidence
        init(_ credentials: NativeChatGPTCredentials) {
            clientID = credentials.identity.clientID; subject = credentials.identity.subject
            accessToken = credentials.accessToken; refreshToken = credentials.refreshToken
            scopes = credentials.scopes.sorted(); receivedAt = credentials.receivedAt; expiresAt = credentials.expiresAt
            hasUnqualifiedRefreshTiming = credentials.hasUnqualifiedRefreshTiming; identityEvidence = credentials.identityEvidence
        }
    }
}

import Foundation
import Observation

enum NativeNamedModelTestResult: Equatable {
    case untested, testing, succeeded, failed(NativeModelConnectionError)
}

enum NativeNamedModelEditError: Error, LocalizedError, Equatable {
    case invalidName, chooseCredential

    var errorDescription: String? {
        switch self {
        case .invalidName: "Enter a connection name of up to 256 UTF-8 bytes."
        case .chooseCredential: "Choose None or enter a key for this address."
        }
    }
}

@MainActor @Observable final class NativeNamedModelConnectionStore {
    private enum CachedKey {
        case present(String), unavailable
    }

    private struct PendingKey {
        let scope: NativeNamedModelKeyScope
        let value: String
    }

    private struct TestAttempt {
        let id: UUID
        let record: NativeNamedModelConnection
    }

    private(set) var document = NativeNamedModelDocument()
    private(set) var isLoaded = false
    private(set) var isChanging = false
    private var attempts: [UUID: TestAttempt] = [:]
    @ObservationIgnored var onRouteChange: ((UUID) -> Void)?
    @ObservationIgnored var onReportedLimitScopeChange: ((UUID) -> Void)?
    @ObservationIgnored private var keys: [NativeNamedModelKeyScope: CachedKey] = [:]
    @ObservationIgnored private var durable: NativeNamedModelDocument?
    @ObservationIgnored private let persistence: any NativeNamedModelPersisting
    @ObservationIgnored private let vault: any NativeNamedModelCredentialVault

    init(persistence: any NativeNamedModelPersisting, vault: any NativeNamedModelCredentialVault) {
        self.persistence = persistence
        self.vault = vault
    }

    var records: [NativeNamedModelConnection] { document.records }
    var defaultConnectionID: UUID? { document.defaultConnectionID }
    var defaultModelID: String? { document.defaultModelID }

    func connection(_ id: UUID) -> NativeNamedModelConnection? {
        records.first { $0.id == id }
    }

    func load() async throws {
        try startChange()
        defer { isChanging = false }
        do {
            try await publish(persistence.load(), keepKeys: false)
        } catch {
            invalidate()
            throw error
        }
    }

    /// An importer and the ordinary store share the same durable compare-and-swap.
    func adopt(_ committed: NativeNamedModelDocument) async throws {
        try startChange()
        defer { isChanging = false }
        do {
            guard try await persistence.load() == committed else {
                throw NativeModelConnectionError.preferencesUnavailable
            }
            try await publish(committed, keepKeys: false)
        } catch {
            invalidate()
            throw error
        }
    }

    func credential(for id: UUID, endpoint: String) throws -> String? {
        try requireLoaded()
        guard let record = connection(id) else { throw NativeNamedModelRouteError.missing }
        guard record.isEnabled else { throw NativeNamedModelRouteError.disabled }
        let revision: UUID?
        if record.baseURL.utf8.elementsEqual(endpoint.utf8) {
            revision = record.credentialRevision
        } else if let alternate = record.alternateCredential,
                  alternate.endpoint.utf8.elementsEqual(endpoint.utf8) {
            revision = alternate.revision
        } else {
            throw NativeModelConnectionError.invalidEndpoint
        }
        guard let revision else { return nil }
        let scope = NativeNamedModelKeyScope(connectionID: id, endpoint: endpoint, revision: revision)
        guard case .present(let value)? = keys[scope] else {
            throw NativeModelConnectionError.keychainUnavailable
        }
        return value
    }

    @discardableResult
    func add(name: String, type: NativeNamedModelConnectionType, baseURL: String,
             models: [NativeNamedModelOption] = [], keyUpdate: NativeModelAPIKeyUpdate = .remove) async throws -> UUID {
        try requireLoaded()
        let id = UUID()
        let endpoint = try NativeNamedModelEndpoint.canonical(baseURL, type: type)
        var record = NativeNamedModelConnection(id: id, name: try Self.validatedName(name), type: type,
            baseURL: endpoint, models: models)
        record.selectedModelID = models.first(where: \.isVisible)?.id
        let key = try Self.updateCredential(&record, with: keyUpdate)
        var next = document
        next.records.append(record)
        try await commit(next, pendingKey: key)
        return id
    }

    func edit(id: UUID, name: String, type: NativeNamedModelConnectionType, baseURL: String,
              models: [NativeNamedModelOption], keyUpdate: NativeModelAPIKeyUpdate = .unchanged) async throws {
        try requireLoaded()
        guard let index = index(of: id) else { throw NativeNamedModelRouteError.missing }
        var next = document
        var record = next.records[index]
        let endpoint = try NativeNamedModelEndpoint.canonical(baseURL, type: type)
        if type != record.type || !endpoint.utf8.elementsEqual(record.baseURL.utf8) {
            if case .unchanged = keyUpdate {
                throw NativeNamedModelEditError.chooseCredential
            }
            record.credentialRevision = nil
            record.alternateCredential = nil
            record.awaySettings = nil
            record.legacyKind = nil
            record.legacyEndpoint = nil
            record.legacyProofCredential = nil
            record.namedContextProof = nil
            record.customContextLimit = nil
        }
        record.name = try Self.validatedName(name)
        record.type = type
        record.baseURL = endpoint
        record.models = models
        if let modelID = record.selectedModelID, record.option(modelID) == nil {
            record.selectedModelID = nil
        }
        if next.defaultConnectionID == id, let modelID = next.defaultModelID, record.option(modelID) == nil {
            next.defaultModelID = nil
        }
        let key = try Self.updateCredential(&record, with: keyUpdate)
        next.records[index] = record
        try await commit(next, pendingKey: key)
    }

    @discardableResult
    func duplicate(_ id: UUID) async throws -> UUID {
        try requireLoaded()
        guard let source = connection(id) else { throw NativeNamedModelRouteError.missing }
        let newID = UUID()
        // A duplicate is available for editing. It cannot send until opted in.
        let prefix = source.name.utf8.prefix(250)
        let name = String(decoding: prefix, as: UTF8.self) + " copy"
        let record = NativeNamedModelConnection(id: newID, name: name, type: source.type, baseURL: source.baseURL,
            isEnabled: false, models: source.models, selectedModelID: source.selectedModelID,
            customContextLimit: source.customContextLimit)
        var next = document
        next.records.append(record)
        try await commit(next)
        return record.id
    }

    func setEnabled(_ enabled: Bool, for id: UUID) async throws {
        try requireLoaded()
        guard let index = index(of: id) else { throw NativeNamedModelRouteError.missing }
        var next = document
        next.records[index].isEnabled = enabled
        try await commit(next)
    }

    func remove(_ id: UUID) async throws {
        try requireLoaded()
        guard let index = index(of: id) else { throw NativeNamedModelRouteError.missing }
        var next = document
        next.records.remove(at: index)
        if next.defaultConnectionID == id {
            next.defaultConnectionID = nil
            next.defaultModelID = nil
        }
        try await commit(next)
    }

    func select(_ id: UUID, modelID: String) async throws {
        try requireLoaded()
        guard let index = index(of: id) else { throw NativeNamedModelRouteError.missing }
        let record = document.records[index]
        guard record.isEnabled else { throw NativeNamedModelRouteError.disabled }
        guard record.option(modelID) != nil else { throw NativeNamedModelRouteError.modelMissing }
        var next = document
        next.defaultConnectionID = id
        next.defaultModelID = modelID
        next.records[index].selectedModelID = modelID
        try await commit(next)
    }

    func saveNamedContextProof(_ proof: NativePersistedContextProof,
                               expecting expected: NativeNamedModelConnection) async throws {
        try requireLoaded()
        guard let index = index(of: expected.id), document.records[index] == expected else {
            throw NativeModelConnectionError.preferencesUnavailable
        }
        var next = document
        next.records[index].namedContextProof = proof
        next.records[index].legacyProofCredential = nil
        try await commit(next)
    }

    func retireNamedContextProof(_ proofID: UUID, for id: UUID) async throws {
        try requireLoaded()
        guard let index = index(of: id), document.records[index].namedContextProof?.id == proofID else { return }
        var next = document
        next.records[index].namedContextProof = nil
        try await commit(next)
    }

    func setAwaySettings(_ settings: NativeAwaySettings?, for id: UUID,
                         keyUpdate: NativeModelAPIKeyUpdate = .unchanged) async throws {
        try requireLoaded()
        guard let index = index(of: id) else { throw NativeNamedModelRouteError.missing }
        var next = document
        var record = next.records[index]
        if let settings {
            guard NativeAwayRouting.isHomeAddress(record.baseURL) else { throw NativeModelConnectionError.invalidEndpoint }
            let address = try settings.tailscaleAddress.map { try Self.canonicalAlternate($0, for: record) }
            record.awaySettings = .init(tailscaleAddress: address, mode: settings.mode)
        } else {
            record.awaySettings = nil
        }
        let address = record.awaySettings?.tailscaleAddress
        if record.alternateCredential?.endpoint != address {
            record.alternateCredential = nil
        }

        var pending: PendingKey?
        switch keyUpdate {
        case .unchanged:
            break
        case .remove:
            record.alternateCredential = address.map { .init(endpoint: $0, revision: nil) }
        case .replace(let value):
            guard let address else { throw NativeModelConnectionError.invalidEndpoint }
            guard NativeModelEndpoint.validAPIKey(value) else { throw NativeModelConnectionError.invalidKey }
            let revision = UUID()
            record.alternateCredential = .init(endpoint: address, revision: revision)
            pending = PendingKey(scope: .init(connectionID: id, endpoint: address, revision: revision), value: value)
        }
        next.records[index] = record
        try await commit(next, pendingKey: pending)
    }

    func testResult(for id: UUID) -> NativeNamedModelTestResult {
        if attempts[id] != nil { return .testing }
        switch connection(id)?.lastTest?.outcome {
        case .passed: return .succeeded
        case .modelListUnavailable: return .failed(.unsupportedDiscovery)
        case .failed: return .failed(.unreachable)
        case nil: return .untested
        }
    }

    func beginTest(for id: UUID) throws -> UUID {
        try requireLoaded()
        guard let record = connection(id) else { throw NativeNamedModelRouteError.missing }
        let token = UUID()
        attempts[id] = .init(id: token, record: record)
        return token
    }

    func cancelTest(for id: UUID, attempt token: UUID) {
        if attempts[id]?.id == token { attempts[id] = nil }
    }

    @discardableResult
    func finishTest(for id: UUID, attempt token: UUID, error: NativeModelConnectionError? = nil,
                    completedAt: Date = Date()) async throws -> Bool {
        guard let attempt = attempts[id], attempt.id == token else { return false }
        defer { cancelTest(for: id, attempt: token) }
        guard !Task.isCancelled, error != .cancelled, let index = index(of: id) else { return false }
        let record = document.records[index]
        guard attempt.record.isEnabled == record.isEnabled,
              attempt.record.hasSameTestRoute(as: record) else { return false }
        try requireLoaded()
        let outcome: NativeNamedModelTestRecord.Outcome
        switch error {
        case nil: outcome = .passed
        case .unsupportedDiscovery: outcome = .modelListUnavailable
        case .some: outcome = .failed
        }
        var next = document
        next.records[index].lastTest = .init(outcome: outcome, completedAt: completedAt)
        try await commit(next)
        return true
    }

    private func index(of id: UUID) -> Int? { records.firstIndex { $0.id == id } }

    private func requireLoaded() throws {
        guard isLoaded, !document.migrationPending else { throw NativeModelConnectionError.notLoaded }
        guard !isChanging else { throw NativeModelConnectionError.busy }
    }

    private func startChange() throws {
        guard !isChanging else { throw NativeModelConnectionError.busy }
        isChanging = true
    }

    private func commit(_ proposed: NativeNamedModelDocument, pendingKey: PendingKey? = nil) async throws {
        var next = proposed
        let previous = Dictionary(uniqueKeysWithValues: document.records.map { ($0.id, $0) })
        for index in next.records.indices {
            let record = next.records[index]
            if let old = previous[record.id], !old.hasSameTestRoute(as: record) {
                next.records[index].lastTest = nil
            }
        }
        try Self.validate(next)
        if next == document { return }
        try startChange()
        defer { isChanging = false }
        withdrawChangedRoutes(next)
        let retired = Self.scopes(in: document.records).subtracting(Self.scopes(in: next.records))
        if let pendingKey { try await vault.save(pendingKey.value, for: pendingKey.scope) }
        do {
            guard try await persistence.replace(next, expecting: durable) else {
                throw NativeModelConnectionError.preferencesUnavailable
            }
        } catch {
            // A failed return is not proof the commit did not reach disk. Leave
            // the new slot in place for recovery and stop using cached routes.
            invalidate()
            throw error
        }
        if let pendingKey { keys[pendingKey.scope] = .present(pendingKey.value) }
        try await publish(next, keepKeys: true)
        for scope in retired { try? await vault.save(nil, for: scope) }
    }

    private func withdrawChangedRoutes(_ next: NativeNamedModelDocument) {
        guard let onRouteChange else { return }
        let replacement = Dictionary(uniqueKeysWithValues: next.records.map { ($0.id, $0) })
        for old in records {
            if let current = replacement[old.id], Self.hasSameRunRoute(old, current) { continue }
            onRouteChange(old.id)
        }
    }

    private static func hasSameRunRoute(_ first: NativeNamedModelConnection, _ second: NativeNamedModelConnection) -> Bool {
        func visibleLimits(_ record: NativeNamedModelConnection) -> [Data: NativeNamedModelLimits?] {
            Dictionary(uniqueKeysWithValues: record.models.filter(\.isVisible).map { ($0.wireID, $0.limits) })
        }
        return first.hasSameTestRoute(as: second) && first.isEnabled == second.isEnabled &&
            first.customContextLimit == second.customContextLimit &&
            visibleLimits(first) == visibleLimits(second) &&
            first.namedContextProof == second.namedContextProof &&
            first.legacyProofCredential == second.legacyProofCredential
    }

    private func publish(_ saved: NativeNamedModelDocument?, keepKeys: Bool) async throws {
        let next = saved ?? NativeNamedModelDocument()
        try Self.validate(next)
        guard !next.migrationPending else { throw NativeModelConnectionError.notLoaded }
        let active = Self.scopes(in: next.records.filter(\.isEnabled))
        var hydrated = keepKeys ? keys.filter { active.contains($0.key) } : [:]
        for scope in active where hydrated[scope] == nil {
            if let key = try? await vault.load(scope), NativeModelEndpoint.validAPIKey(key) {
                hydrated[scope] = .present(key)
            } else {
                hydrated[scope] = .unavailable
            }
        }
        let after = Dictionary(uniqueKeysWithValues: next.records.map { ($0.id, $0) })
        attempts = attempts.filter { id, attempt in
            guard let current = after[id], current.isEnabled == attempt.record.isEnabled else { return false }
            return attempt.record.hasSameTestRoute(as: current)
        }
        let previous = document.records
        keys = hydrated
        durable = saved
        document = next
        isLoaded = true
        for old in previous where after[old.id].map({ !old.hasSameTestRoute(as: $0) }) ?? true {
            onReportedLimitScopeChange?(old.id)
        }
    }

    private func invalidate() {
        isLoaded = false
        keys = [:]
        attempts = [:]
    }

    private static func updateCredential(_ record: inout NativeNamedModelConnection,
                                         with update: NativeModelAPIKeyUpdate) throws -> PendingKey? {
        switch update {
        case .unchanged:
            return nil
        case .remove:
            guard record.credentialRevision != nil else { return nil }
            record.legacyProofCredential = nil
            record.namedContextProof = nil
            record.credentialRevision = nil
            return nil
        case .replace(let key):
            guard NativeModelEndpoint.validAPIKey(key) else { throw NativeModelConnectionError.invalidKey }
            let revision = UUID()
            record.legacyProofCredential = nil
            record.namedContextProof = nil
            record.credentialRevision = revision
            return .init(scope: .init(connectionID: record.id, endpoint: record.baseURL, revision: revision), value: key)
        }
    }

    private static func scopes(in records: [NativeNamedModelConnection]) -> Set<NativeNamedModelKeyScope> {
        var result: Set<NativeNamedModelKeyScope> = []
        for record in records {
            if let revision = record.credentialRevision {
                result.insert(.init(connectionID: record.id, endpoint: record.baseURL, revision: revision))
            }
            if let alternate = record.alternateCredential, let revision = alternate.revision {
                result.insert(.init(connectionID: record.id, endpoint: alternate.endpoint, revision: revision))
            }
        }
        return result
    }

    private static func validatedName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...256).contains(trimmed.utf8.count), !trimmed.unicodeScalars.contains(where: {
            [.control, .format].contains($0.properties.generalCategory)
        }) else { throw NativeNamedModelEditError.invalidName }
        return trimmed
    }

    private static func canonicalAlternate(_ address: String, for record: NativeNamedModelConnection) throws -> String {
        let kind = record.type == .ollama ? NativeLocalProviderKind.ollama : .custom
        return try NativeAwayRouting.canonicalTailscaleAddress(address,
            homeAddress: record.baseURL, kind: kind)
    }

    private static func validate(_ value: NativeNamedModelDocument) throws {
        guard value.version == 2, Set(value.records.map(\.id)).count == value.records.count else {
            throw NativeModelConnectionError.preferencesUnavailable
        }
        for record in value.records {
            let endpoint = try NativeNamedModelEndpoint.canonical(record.baseURL, type: record.type)
            guard record.name == (try validatedName(record.name)), endpoint == record.baseURL,
                  record.lastTest?.isValid ?? true,
                  record.customContextLimit.map(NativeModelEndpoint.validContextLimit) ?? true,
                  Set(record.models.map { Data($0.id.utf8) }).count == record.models.count,
                  record.models.allSatisfy({
                      NativeModelEndpoint.validModelID($0.id) && (try? validatedName($0.name)) == $0.name &&
                          ($0.limits?.isValid ?? true)
                  }),
                  record.selectedModelID.map({ record.option($0) != nil }) ?? true else {
                throw NativeModelConnectionError.preferencesUnavailable
            }
            if let settings = record.awaySettings {
                guard NativeAwayRouting.isHomeAddress(endpoint) else {
                    throw NativeModelConnectionError.preferencesUnavailable
                }
                if let address = settings.tailscaleAddress {
                    guard try canonicalAlternate(address, for: record) == address, address != endpoint else {
                        throw NativeModelConnectionError.preferencesUnavailable
                    }
                }
            }
            if let alternate = record.alternateCredential,
               alternate.endpoint != record.awaySettings?.tailscaleAddress {
                throw NativeModelConnectionError.preferencesUnavailable
            }
        }
        if let id = value.defaultConnectionID {
            guard let record = value.records.first(where: { $0.id == id }),
                  value.defaultModelID.map({ record.option($0) != nil }) ?? true else {
                throw NativeModelConnectionError.preferencesUnavailable
            }
        } else if value.defaultModelID != nil {
            throw NativeModelConnectionError.preferencesUnavailable
        }
    }
}

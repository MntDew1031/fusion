import Foundation
import FusionCore

/// Imports the four legacy preference records and the exact old Keychain
/// partitions. A pending document owns its IDs before any secret is copied.
actor NativeNamedModelMigration {
    enum Checkpoint: Equatable, Sendable {
        case prepared, primaryVerified(UUID), alternateVerified(UUID), beforeCommit, committed
    }

    private let persistence: any NativeNamedModelPersisting
    private let legacyVault: any NativeModelCredentialVault
    private let newVault: any NativeNamedModelCredentialVault
    private let checkpoint: @Sendable (Checkpoint) throws -> Void
    private var migrating = false

    init(persistence: any NativeNamedModelPersisting, legacyVault: any NativeModelCredentialVault,
         newVault: any NativeNamedModelCredentialVault,
         checkpoint: @escaping @Sendable (Checkpoint) throws -> Void = { _ in }) {
        self.persistence = persistence
        self.legacyVault = legacyVault
        self.newVault = newVault
        self.checkpoint = checkpoint
    }

    func migrate(_ snapshot: NativeNamedModelLegacySnapshot) async throws -> NativeNamedModelDocument {
        guard !migrating else { throw NativeModelConnectionError.busy }
        migrating = true
        defer { migrating = false }

        let saved = try await persistence.load()
        if let saved, !saved.migrationPending { return saved }
        let legacy = try Legacy(snapshot)
        let pending: NativeNamedModelDocument
        if let saved {
            guard saved.legacy == snapshot else { throw NativeModelConnectionError.preferencesUnavailable }
            try legacy.validatePending(saved)
            pending = saved
        } else {
            let prepared = legacy.prepare(snapshot)
            guard try await persistence.replace(prepared, expecting: nil) else {
                throw NativeModelConnectionError.busy
            }
            pending = prepared
            try checkpoint(.prepared)
        }

        var committed = pending
        for index in committed.records.indices {
            try Task.checkCancellation()
            var record = committed.records[index]
            guard let kind = record.legacyKind, let address = record.legacyEndpoint,
                  let revision = record.credentialRevision else {
                throw NativeModelConnectionError.preferencesUnavailable
            }
            let value = try await readLegacy(kind: kind, endpoint: address)
            let primary = NativeNamedModelKeyScope(connectionID: record.id, endpoint: address, revision: revision)
            try await install(value, into: primary, pending: pending)
            try checkpoint(.primaryVerified(record.id))
            if let alternate = record.alternateCredential, let revision = alternate.revision {
                let scope = NativeNamedModelKeyScope(connectionID: record.id,
                                                     endpoint: alternate.endpoint, revision: revision)
                try await install(value, into: scope, pending: pending)
                try checkpoint(.alternateVerified(record.id))
            }
            if value == nil {
                record.credentialRevision = nil
                if let alternate = record.alternateCredential {
                    record.alternateCredential = .init(endpoint: alternate.endpoint, revision: nil)
                }
            }
            if kind == .litellm {
                record.legacyProofCredential = .init(revision: record.credentialRevision)
            }
            committed.records[index] = record
        }
        try checkpoint(.beforeCommit)
        // A second pass observes any key that changed after an earlier copy.
        // Existing installed copies are never overwritten on a conflict.
        for (record, verified) in zip(pending.records, committed.records) {
            guard let kind = record.legacyKind, let endpoint = record.legacyEndpoint,
                  let revision = record.credentialRevision else {
                throw NativeModelConnectionError.preferencesUnavailable
            }
            let value = try await readLegacy(kind: kind, endpoint: endpoint)
            guard (value != nil) == (verified.credentialRevision != nil) else {
                throw NativeModelConnectionError.keychainUnavailable
            }
            try await verify(value, at: .init(connectionID: record.id, endpoint: endpoint, revision: revision))
            if let alternate = record.alternateCredential, let revision = alternate.revision {
                try await verify(value, at: .init(connectionID: record.id, endpoint: alternate.endpoint,
                                                  revision: revision))
            }
        }
        committed.migrationPending = false
        try Task.checkCancellation()
        guard try await persistence.replace(committed, expecting: pending) else {
            throw NativeModelConnectionError.busy
        }
        try checkpoint(.committed)
        return committed
    }

    private func readLegacy(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? {
        do {
            let value = try await legacyVault.load(kind: kind, endpoint: endpoint)
            guard value.map(NativeModelEndpoint.validAPIKey) ?? true else {
                throw NativeModelConnectionError.keychainUnavailable
            }
            return value
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw NativeModelConnectionError.keychainUnavailable
        }
    }

    private func install(_ value: String?, into scope: NativeNamedModelKeyScope,
                         pending: NativeNamedModelDocument) async throws {
        do {
            let existing = try await newVault.load(scope)
            if existing == nil, let value {
                guard try await persistence.load() == pending else { throw NativeModelConnectionError.busy }
                try Task.checkCancellation()
                try await newVault.save(value, for: scope)
            } else if !sameKey(existing, value) {
                throw NativeModelConnectionError.keychainUnavailable
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as NativeModelConnectionError {
            throw error
        } catch {
            throw NativeModelConnectionError.keychainUnavailable
        }
        try await verify(value, at: scope)
    }

    private func verify(_ value: String?, at scope: NativeNamedModelKeyScope) async throws {
        do {
            guard sameKey(try await newVault.load(scope), value) else {
                throw NativeModelConnectionError.keychainUnavailable
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw NativeModelConnectionError.keychainUnavailable
        }
    }

    private func sameKey(_ lhs: String?, _ rhs: String?) -> Bool {
        lhs.map { Data($0.utf8) } == rhs.map { Data($0.utf8) }
    }
}

private struct Legacy {
    struct Connections: Decodable {
        let version: Int
        let selectedKind: NativeLocalProviderKind
        let connections: [NativeModelConnection]
    }

    struct Selection: Decodable {
        let version: Int
        let provider: NativeLocalProviderKind
        let models: [String: String]
    }

    struct Choices: Decodable {
        let version: Int
        let defaults: NativeChatModelChoices
        let owners: [String: [String: NativeChatModelChoices]]
        let customCatalogMemory: [String: CatalogMemory]?
        let modelLimitOverrides: [NativeModelLimitOverride]?
    }

    struct CatalogMemory: Decodable {
        let seen: [Data]
        let lastListed: [Data]
    }

    struct Away: Decodable {
        struct Alternate: Decodable {
            let homeAddress: String
            let settings: NativeAwaySettings
        }

        let location: NativeNetworkLocation?
        let homes: [NativeHomeNetwork]
        let providers: [String: Alternate]
    }

    let connections: Connections?
    let selection: Selection?
    let choices: Choices?
    let away: Away?

    init(_ snapshot: NativeNamedModelLegacySnapshot) throws {
        do {
            connections = try Self.decode(snapshot.connections, maximum: 16_384, keys: ["version", "selectedKind", "connections"]) {
                try Self.validateObjects($0["connections"], keys: ["kind", "baseURL", "modelID", "customContextLimit", "advertisedContextLimit"])
            }
            selection = try Self.decode(snapshot.selection, maximum: 4_096, keys: ["version", "provider", "models"])
            choices = try Self.decode(snapshot.chatChoices, maximum: 16_777_216,
                                      keys: ["version", "defaults", "owners", "customCatalogMemory", "modelLimitOverrides"],
                                      check: Self.validateChoiceObjects)
            away = try Self.decode(snapshot.away, maximum: 16_384, keys: ["location", "homes", "providers"],
                                   check: Self.validateAwayObjects)
            try validate()
        } catch {
            throw NativeModelConnectionError.preferencesUnavailable
        }
    }

    func prepare(_ snapshot: NativeNamedModelLegacySnapshot) -> NativeNamedModelDocument {
        let records = (connections?.connections ?? []).map { prior in
            let modelIDs = models(for: prior)
            var record = NativeNamedModelConnection(
                id: UUID(), name: prior.displayName, type: .init(legacyKind: prior.kind), baseURL: prior.baseURL,
                isEnabled: true, models: modelIDs.map { id in
                    .init(id: id, name: id, isManual: true)
                }, selectedModelID: prior.modelID, credentialRevision: UUID(),
                legacyKind: prior.kind, legacyEndpoint: prior.baseURL, customContextLimit: prior.customContextLimit,
                alternateCredential: authorizedAlternate(prior).map { .init(endpoint: $0, revision: UUID()) })
            record.awaySettings = matchedAwaySettings(prior)
            return record
        }
        let (connection, model) = defaultChoice(in: records)
        return .init(records: records, defaultConnectionID: connection, defaultModelID: model,
                     legacy: snapshot, migrationPending: true)
    }

    func validatePending(_ document: NativeNamedModelDocument) throws {
        let priorRecords = connections?.connections ?? []
        let identities = Set(document.records.map(\.id))
        guard document.version == 2, document.migrationPending,
              document.records.count == priorRecords.count,
              identities.count == document.records.count else {
            throw NativeModelConnectionError.preferencesUnavailable
        }
        for (record, prior) in zip(document.records, priorRecords) {
            guard record.legacyKind == prior.kind, record.legacyEndpoint == prior.baseURL,
                  record.baseURL == prior.baseURL, record.type == .init(legacyKind: prior.kind),
                  record.name == prior.displayName, record.selectedModelID == prior.modelID, record.isEnabled,
                  record.customContextLimit == prior.customContextLimit, record.credentialRevision != nil,
                  record.awaySettings == matchedAwaySettings(prior),
                  record.models.map({ Data($0.id.utf8) }) == models(for: prior).map({ Data($0.utf8) }),
                  record.alternateCredential?.endpoint == authorizedAlternate(prior),
                  record.alternateCredential.map({ $0.revision != nil }) ?? true else {
                throw NativeModelConnectionError.preferencesUnavailable
            }
        }
        let (connection, model) = defaultChoice(in: document.records)
        guard document.defaultConnectionID == connection, document.defaultModelID == model else {
            throw NativeModelConnectionError.preferencesUnavailable
        }
    }

    private func models(for prior: NativeModelConnection) -> [String] {
        var found = Set<Data>()
        var values: [String] = []
        func add(_ model: String?) {
            guard let model, found.insert(Data(model.utf8)).inserted else { return }
            values.append(model)
        }
        func add(_ choices: NativeChatModelChoices) {
            let route = choices.choices[prior.kind.rawValue]
            if route?.endpoint == prior.baseURL { add(route?.modelID) }
        }
        add(prior.modelID)
        if let choices {
            add(choices.defaults)
            for owner in choices.owners.keys.sorted() {
                for chat in (choices.owners[owner] ?? [:]).sorted(by: { $0.key < $1.key }) {
                    add(chat.value)
                }
            }
            if prior.kind == .custom,
               let memory = choices.customCatalogMemory?[Data(prior.baseURL.utf8).base64EncodedString()] {
                for model in memory.lastListed { add(String(data: model, encoding: .utf8)) }
            }
        }
        return values
    }

    private func defaultChoice(in records: [NativeNamedModelConnection]) -> (UUID?, String?) {
        if let choices {
            guard let selected = choices.defaults.selected,
                  let record = records.first(where: { $0.legacyKind == selected.provider && $0.baseURL == selected.endpoint }),
                  let model = selected.modelID else { return (nil, nil) }
            return (record.id, model)
        }
        guard let kind = selection?.provider ?? connections?.selectedKind,
              let record = records.first(where: { $0.legacyKind == kind }) else {
            return (nil, nil)
        }
        return (record.id, record.selectedModelID)
    }

    private func matchedAwaySettings(_ prior: NativeModelConnection) -> NativeAwaySettings? {
        guard let entry = away?.providers[prior.kind.rawValue], entry.homeAddress == prior.baseURL,
              NativeAwayRouting.isHomeAddress(prior.baseURL) else { return nil }
        return entry.settings
    }

    private func authorizedAlternate(_ prior: NativeModelConnection) -> String? {
        guard let away, away.providers.count <= 4, // The archived reader verifies this before authorizing routes.
              let settings = matchedAwaySettings(prior), settings.mode == .automatic,
              let endpoint = NativeAwayRouting.tailscaleEndpoint(homeAddress: prior.baseURL, settings: settings, kind: prior.kind),
              endpoint != prior.baseURL else { return nil }
        return endpoint
    }

    private func validate() throws {
        if let connections {
            let kinds = Set(connections.connections.map(\.kind))
            guard connections.version == 1, !connections.connections.isEmpty,
                  kinds.count == connections.connections.count, kinds.contains(connections.selectedKind),
                  kinds.isSubset(of: Set(NativeLocalProviderKind.localCases)),
                  connections.connections.allSatisfy({ connection in
                      Self.isCanonical(connection.baseURL, kind: connection.kind) &&
                          NativeModelEndpoint.validModelID(connection.modelID)
                  }) else { throw NativeModelConnectionError.preferencesUnavailable }
        }
        if let selection {
            guard selection.version == 1, selection.models.count <= 2,
                  selection.models.allSatisfy({ key, model in
                      NativeLocalProviderKind(rawValue: key)?.isSubscription == true &&
                          NativeModelEndpoint.validModelID(model)
                  }) else { throw NativeModelConnectionError.preferencesUnavailable }
        }
        if let choices {
            guard (2...4).contains(choices.version), choices.owners.count <= 128,
                  choices.owners.values.reduce(0, { $0 + $1.count }) <= 20_000 else {
                throw NativeModelConnectionError.preferencesUnavailable
            }
            try validate(choices.defaults, version: choices.version)
            for (owner, chats) in choices.owners {
                guard UUID(uuidString: owner)?.uuidString == owner else {
                    throw NativeModelConnectionError.preferencesUnavailable
                }
                for (chat, value) in chats {
                    guard UUID(uuidString: chat)?.uuidString == chat else {
                        throw NativeModelConnectionError.preferencesUnavailable
                    }
                    try validate(value, version: choices.version)
                }
            }
            try validateCatalogs(choices.customCatalogMemory ?? [:])
            try validateLimits(choices.modelLimitOverrides ?? [])
        }
        if let away {
            guard away.homes.count <= 16, away.providers.count <= NativeLocalProviderKind.localCases.count,
                  away.providers.allSatisfy({ key, alternative in
                      guard let kind = NativeLocalProviderKind(rawValue: key),
                            Self.isCanonical(alternative.homeAddress, kind: kind) else { return false }
                      return alternative.settings.tailscaleAddress.map {
                          $0.utf8.count <= 500 && !$0.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
                      } ?? true
                  }) else { throw NativeModelConnectionError.preferencesUnavailable }
        }
    }

    private func validate(_ choices: NativeChatModelChoices, version: Int) throws {
        var checked = choices
        if version < 4, checked.choices.values.contains(where: { $0.maximumTurnOutputTokens != nil }) {
            throw NativeModelConnectionError.preferencesUnavailable
        }
        if version == 2, var route = checked.choices[NativeLocalProviderKind.codex.rawValue] {
            guard route.codexConnection == nil else { throw NativeModelConnectionError.preferencesUnavailable }
            route.codexConnection = .managedCodex
            checked.choices[NativeLocalProviderKind.codex.rawValue] = route
        }
        try checked.validate()
    }

    private func validateCatalogs(_ catalogs: [String: CatalogMemory]) throws {
        guard catalogs.count <= 128 else { throw NativeModelConnectionError.preferencesUnavailable }
        for (key, memory) in catalogs {
            let seen = Set(memory.seen)
            let listed = Set(memory.lastListed)
            guard let data = Data(base64Encoded: key), data.base64EncodedString() == key,
                  let endpoint = String(data: data, encoding: .utf8), Self.isCanonical(endpoint, kind: .custom),
                  memory.seen.count <= 20_000, seen.count == memory.seen.count,
                  listed.count == memory.lastListed.count, listed.isSubset(of: seen),
                  seen.allSatisfy({ String(data: $0, encoding: .utf8).map(NativeModelEndpoint.validModelID) ?? false }) else {
                throw NativeModelConnectionError.preferencesUnavailable
            }
        }
    }

    private func validateLimits(_ limits: [NativeModelLimitOverride]) throws {
        guard limits.count <= 128 else { throw NativeModelConnectionError.preferencesUnavailable }
        var seen = Set<Data>()
        for limit in limits {
            guard Self.isCanonical(limit.endpoint, kind: limit.kind), NativeModelEndpoint.validModelID(limit.modelID),
                  limit.contextLimit.map(NativeModelEndpoint.validContextLimit) ?? true,
                  limit.requestedReplyLimitTokens.map({ (64...32_768).contains($0) }) ?? true,
                  limit.contextLimit != nil || limit.requestedReplyLimitTokens != nil,
                  seen.insert(Data("\(limit.kind.rawValue)\u{0}\(limit.endpoint)\u{0}\(limit.modelID)".utf8)).inserted else {
                throw NativeModelConnectionError.preferencesUnavailable
            }
        }
    }

    private static func isCanonical(_ address: String, kind: NativeLocalProviderKind) -> Bool {
        (try? NativeModelEndpoint.canonicalBaseURL(address, kind: kind)) == address
    }

    private static func decode<Value: Decodable>(_ bytes: Data?, maximum: Int, keys: Set<String>,
                                                check: ([String: Any]) throws -> Void = { _ in }) throws -> Value? {
        guard let bytes else { return nil }
        guard bytes.count <= maximum else { throw NativeModelConnectionError.preferencesUnavailable }
        try StrictLocalJSONDocument.validate(bytes)
        let object = try validateObject(JSONSerialization.jsonObject(with: bytes), keys: keys)
        try check(object)
        return try JSONDecoder().decode(Value.self, from: bytes)
    }

    @discardableResult
    private static func validateObject(_ value: Any?, keys: Set<String>) throws -> [String: Any] {
        guard let fields = value as? [String: Any], Set(fields.keys).isSubset(of: keys) else {
            throw NativeModelConnectionError.preferencesUnavailable
        }
        return fields
    }

    private static func validateObjects(_ value: Any?, keys: Set<String>) throws {
        guard let rows = value as? [Any] else { throw NativeModelConnectionError.preferencesUnavailable }
        for row in rows { try validateObject(row, keys: keys) }
    }

    private static func validateChoiceObjects(_ object: [String: Any]) throws {
        func check(_ input: Any?) throws {
            let value = try validateObject(input, keys: ["provider", "choices", "revision"])
            guard let routes = value["choices"] as? [String: Any] else { throw NativeModelConnectionError.preferencesUnavailable }
            for route in routes.values {
                let fields = try validateObject(route, keys: ["provider", "endpoint", "modelID", "manualContextLimit",
                    "lastReportedContextLimit", "maximumTurnOutputTokens", "reasoningEffort", "codexConnection"])
                if let codex = fields["codexConnection"], !(codex is NSNull) {
                    try validateObject(codex, keys: ["kind", "registrationID"])
                }
            }
        }
        try check(object["defaults"])
        if let owners = object["owners"] as? [String: [String: Any]] {
            for chats in owners.values { for chat in chats.values { try check(chat) } }
        }
        if let catalogs = object["customCatalogMemory"] as? [String: Any] {
            for value in catalogs.values { try validateObject(value, keys: ["seen", "lastListed"]) }
        }
        if let limits = object["modelLimitOverrides"], !(limits is NSNull) {
            try validateObjects(limits, keys: ["kind", "endpoint", "modelID", "contextLimit", "requestedReplyLimitTokens"])
        }
    }

    private static func validateAwayObjects(_ object: [String: Any]) throws {
        try validateObjects(object["homes"], keys: ["id", "label", "gatewayMAC"])
        guard let providers = object["providers"] as? [String: Any] else { throw NativeModelConnectionError.preferencesUnavailable }
        for candidate in providers.values {
            let values = try validateObject(candidate, keys: ["homeAddress", "settings"])
            try validateObject(values["settings"], keys: ["tailscaleAddress", "mode"])
        }
    }
}

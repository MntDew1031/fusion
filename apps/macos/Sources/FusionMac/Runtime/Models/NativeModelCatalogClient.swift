import Foundation
import OSLog

enum NativeModelContextAdvertisement: Equatable, Hashable, Sendable {
    /// The model row carried no recognized context-capacity field.
    case absent
    /// Every recognized value was valid. Duplicate rows use the conservative minimum.
    case advertised(Int)
    /// At least one recognized field was malformed or conflicted with trustworthy parsing.
    case ambiguous

    var limit: Int? {
        guard case .advertised(let limit) = self else { return nil }
        return limit
    }
}

struct NativeDiscoveredModel: Equatable, Hashable, Sendable {
    let id: String
    let contextAdvertisement: NativeModelContextAdvertisement
    let displayName: String?
    let maxOutputTokens: Int?
    let supportsReasoning: Bool?
    let supportsFunctionCalling: Bool?
    let supportsVision: Bool?

    var contextLimit: Int? { contextAdvertisement.limit }

    init(id: String, contextLimit: Int?, displayName: String? = nil, maxOutputTokens: Int? = nil,
         supportsReasoning: Bool? = nil, supportsFunctionCalling: Bool? = nil, supportsVision: Bool? = nil) {
        self.init(id: id, contextAdvertisement: contextLimit.map(NativeModelContextAdvertisement.advertised) ?? .absent,
                  displayName: displayName, maxOutputTokens: maxOutputTokens, supportsReasoning: supportsReasoning,
                  supportsFunctionCalling: supportsFunctionCalling, supportsVision: supportsVision)
    }

    init(id: String, contextAdvertisement: NativeModelContextAdvertisement, displayName: String? = nil,
         maxOutputTokens: Int? = nil, supportsReasoning: Bool? = nil,
         supportsFunctionCalling: Bool? = nil, supportsVision: Bool? = nil) {
        self.id = id
        self.contextAdvertisement = contextAdvertisement
        self.displayName = displayName
        self.maxOutputTokens = maxOutputTokens
        self.supportsReasoning = supportsReasoning
        self.supportsFunctionCalling = supportsFunctionCalling
        self.supportsVision = supportsVision
    }
}

protocol NativeModelCatalog: Sendable {
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String]
    func discoveredModels(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [NativeDiscoveredModel]
    func modelDetails(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?, modelID: String) async throws -> NativeDiscoveredModel?
}

extension NativeModelCatalog {
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] {
        try await discoveredModels(kind: kind, baseURL: baseURL, apiKey: apiKey).map(\.id)
    }

    func discoveredModels(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [NativeDiscoveredModel] {
        try await models(kind: kind, baseURL: baseURL, apiKey: apiKey).map { NativeDiscoveredModel(id: $0, contextLimit: nil) }
    }

    func modelDetails(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?, modelID: String) async throws -> NativeDiscoveredModel? {
        nil
    }
}

struct NativeModelCatalogClient: NativeModelCatalog {
    static let maximumBytes = 1_048_576
    static let maximumPublicBytes = 4_194_304
    // Inject transport boundaries for deterministic, network-free tests.
    private let configuration: @Sendable () -> URLSessionConfiguration
    private let localNetworkProbe: NativeLocalNetworkProbe
    private let localNetworkRetryDelay: Duration
    private let localNetworkSecondRetryDelay: Duration
    private let sleeper: @Sendable (Duration) async throws -> Void
    private let admitted: NativeAdmittedHTTPTransport

    init(configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral },
         admitted: NativeAdmittedHTTPTransport = .init(),
         localNetworkProbe: NativeLocalNetworkProbe = .init(),
         localNetworkRetryDelay: Duration = .milliseconds(250),
         localNetworkSecondRetryDelay: Duration = .seconds(1),
         sleeper: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.configuration = configuration
        self.localNetworkProbe = localNetworkProbe
        self.localNetworkRetryDelay = localNetworkRetryDelay
        self.localNetworkSecondRetryDelay = localNetworkSecondRetryDelay
        self.sleeper = sleeper
        self.admitted = admitted
    }

    func discoveredModels(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [NativeDiscoveredModel] {
        try await discoveredModels(kind: kind, baseURL: baseURL, apiKey: apiKey, gate: nil)
    }

    func discoveredModels(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?,
                          admit: @escaping @Sendable () -> Bool) async throws -> [NativeDiscoveredModel] {
        try await discoveredModels(kind: kind, baseURL: baseURL, apiKey: apiKey, gate: { _ in admit() })
    }

    /// With a gate, the request uses the admitted transport: the gate runs on the open
    /// connection before the key is written. Without one, the provider is not routed.
    func discoveredModels(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?,
                          gate: NativeRouteGate?, viaTailscale: Bool = false,
                          namedType: NativeNamedModelConnectionType? = nil) async throws -> [NativeDiscoveredModel] {
        guard !viaTailscale || gate != nil else { throw NativeAwayStateError.unavailable }
        let responseLimit = Self.isPublic(kind) ? Self.maximumPublicBytes : Self.maximumBytes
        let canonical = if let namedType { try NativeNamedModelEndpoint.canonical(baseURL, type: namedType) }
            else { try NativeModelEndpoint.canonicalBaseURL(baseURL, kind: kind, allowTailscaleName: viaTailscale) }
        guard let url = URL(string: canonical + (kind == .ollama ? "/api/tags" : "/models")) else {
            throw NativeModelConnectionError.invalidEndpoint
        }
        if let apiKey, !NativeModelEndpoint.validAPIKey(apiKey) { throw NativeModelConnectionError.invalidKey }
        if kind == .anthropic && namedType == nil && apiKey == nil { throw NativeModelConnectionError.authentication }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if namedType == .anthropicCompatible {
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else {
            if let apiKey { request.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization") }
            if kind == .anthropic { request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version") }
        }
        let config = configuredSession()
        let admit: @Sendable () -> Bool = { gate?(nil) ?? true }
        let load: @Sendable (URLRequest) async throws -> Data = { [admitted] request in
            guard let gate else {
                return try await NativeModelCatalogLoad(configuration: config, maximumBytes: responseLimit).run(request)
            }
            do {
                let result = try await admitted.send(request, maximumResponseBytes: responseLimit, gate: gate,
                                                     viaTailscale: viaTailscale)
                if let failure = Self.statusFailure(result.statusCode) { throw failure }
                return result.data
            } catch is CancellationError {
                throw NativeModelConnectionError.cancelled
            } catch NativeModelConnectionError.localNetworkDenied {
                throw NativeModelCatalogTransportFailure.notConnected
            }
        }
        let data: Data
        do {
            guard admit() else { throw NativeAwayStateError.unavailable }
            data = try await load(request)
        }
        catch NativeModelCatalogTransportFailure.notConnected {
            guard !viaTailscale else { throw NativeModelConnectionError.unreachable }
            // Only explicit model discovery reaches here. The canonical endpoint
            // already excludes public hosts, credentials and ambiguous URLs.
            guard admit() else { throw NativeAwayStateError.unavailable }
            let result = await localNetworkProbe.check(url: url)
            if Task.isCancelled || result == .cancelled { throw NativeModelConnectionError.cancelled }
            if result == .denied {
                // Network.framework can briefly surface localNetworkDenied while
                // URLSession is starting, even after TCC has granted Fusion. A
                // fresh, bounded discovery is required before showing a user a
                // permission-denied warning. If the first retry also sees
                // notConnected, one additional recovery attempt is performed after
                // a second longer delay (appropriate for TCC startup) and a fresh
                // payload-free probe. No response, credential, or URL is retained
                // by this recovery path.
                do {
                    try await sleeper(localNetworkRetryDelay)
                    guard admit() else { throw NativeAwayStateError.unavailable }
                    data = try await load(request)
                } catch is CancellationError {
                    throw NativeModelConnectionError.cancelled
                } catch NativeModelCatalogTransportFailure.notConnected {
                    guard admit() else { throw NativeAwayStateError.unavailable }
                    let secondResult = await localNetworkProbe.check(url: url)
                    if Task.isCancelled || secondResult == .cancelled { throw NativeModelConnectionError.cancelled }
                    if secondResult == .denied {
                        do {
                            try await sleeper(localNetworkSecondRetryDelay)
                            guard admit() else { throw NativeAwayStateError.unavailable }
                            data = try await load(request)
                        } catch is CancellationError {
                            throw NativeModelConnectionError.cancelled
                        } catch NativeModelCatalogTransportFailure.notConnected {
                            // Do not settle a durable permission verdict on
                            // `secondResult`: it was observed before this wait
                            // and before this attempt, so by now it is stale.
                            // Local-network authorization commonly settles while
                            // the app is launching. Confirm with one fresh,
                            // payload-free probe before warning that permission
                            // is missing. A probe that is no longer denied is
                            // reported as a transient unreachable endpoint,
                            // exactly as the second-probe branch above does.
                            // This adds no discovery request and no new delay.
                            guard admit() else { throw NativeAwayStateError.unavailable }
                            let finalResult = await localNetworkProbe.check(url: url)
                            if Task.isCancelled || finalResult == .cancelled {
                                throw NativeModelConnectionError.cancelled
                            }
                            if finalResult == .denied {
                                throw NativeModelConnectionError.localNetworkDenied
                            }
                            throw NativeModelConnectionError.unreachable
                        }
                    } else {
                        throw NativeModelConnectionError.unreachable
                    }
                }
            } else {
                // A TCP connection is not an authenticated model discovery result.
                throw NativeModelConnectionError.unreachable
            }
        }
        var models = try Self.parseEntries(data, kind: kind)
        if kind == .litellm {
            var infoRequest = request
            infoRequest.url = URL(string: canonical + "/model/info")
            do {
                guard admit() else { throw NativeAwayStateError.unavailable }
                let info = try await load(infoRequest)
                models = try Self.enrichLiteLLM(models, with: info)
            } catch {
                if Task.isCancelled || (error as? NativeModelConnectionError) == .cancelled { throw NativeModelConnectionError.cancelled }
                if error is NativeAwayStateError { throw error }
                // Optional metadata cannot make a successful model list unusable.
            }
        } else if kind == .ollama {
            var psRequest = request
            psRequest.url = URL(string: canonical + "/api/ps")
            do {
                guard admit() else { throw NativeAwayStateError.unavailable }
                let psData = try await load(psRequest)
                models = try Self.enrichOllamaPs(models, with: psData)
            } catch {
                if Task.isCancelled || (error as? NativeModelConnectionError) == .cancelled { throw NativeModelConnectionError.cancelled }
                if error is NativeAwayStateError { throw error }
                // Active loaded-model metadata is optional; keep the successful model list.
            }
        } else if (kind == .llamacpp || (kind == .custom && namedType == .openAICompatible)),
                  !models.contains(where: { $0.contextLimit != nil }),
                  canonical.hasSuffix("/v1") {
            var propsRequest = request
            propsRequest.url = URL(string: String(canonical.dropLast(3)) + "/props")
            do {
                guard admit() else { throw NativeAwayStateError.unavailable }
                let props = try await load(propsRequest)
                models = try Self.enrichLlama(models, with: props)
            } catch {
                if Task.isCancelled || (error as? NativeModelConnectionError) == .cancelled { throw NativeModelConnectionError.cancelled }
                if error is NativeAwayStateError { throw error }
                // Properties are optional; keep the successful model list.
            }
        }
        if let apiKey, models.contains(where: { $0.id.contains(apiKey) || $0.displayName?.contains(apiKey) == true }) {
            throw NativeModelConnectionError.invalidResponse
        }
        return models
    }

    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] {
        try await discoveredModels(kind: kind, baseURL: baseURL, apiKey: apiKey).map(\.id)
    }

    func modelDetails(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?, modelID: String) async throws -> NativeDiscoveredModel? {
        try await modelDetails(kind: kind, baseURL: baseURL, apiKey: apiKey, modelID: modelID, gate: nil)
    }

    /// Learns the context size Ollama uses by itself for one model:
    /// reads /api/ps; if the model is not loaded, loads it once via /api/chat
    /// without options and reads /api/ps again. Returns nil if unavailable.
    func learnOllamaOwnContext(
        baseURL: String,
        apiKey: String?,
        modelID: String,
        gate: NativeRouteGate? = nil,
        viaTailscale: Bool = false
    ) async -> Int? {
        guard !viaTailscale || gate != nil else { return nil }
        guard var canonical = try? NativeModelEndpoint.canonicalBaseURL(baseURL, kind: .ollama) else { return nil }
        while canonical.hasSuffix("/") { canonical.removeLast() }
        if canonical.hasSuffix("/v1") { canonical = String(canonical.dropLast(3)) }
        guard let psURL = URL(string: canonical + "/api/ps"),
              let chatURL = URL(string: canonical + "/api/chat") else { return nil }
        let session = URLSession(configuration: configuration())
        defer { session.invalidateAndCancel() }
        func readPs() async -> Int? {
            if let gate, !gate(nil) { return nil }
            var req = URLRequest(url: psURL)
            req.httpMethod = "GET"
            req.timeoutInterval = 5
            if let apiKey, !apiKey.isEmpty { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
            guard let (data, response) = try? await session.data(for: req),
                  let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  data.count <= Self.maximumBytes,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entries = root["models"] as? [[String: Any]] else { return nil }
            for entry in entries {
                let name = entry["name"] as? String
                let model = entry["model"] as? String
                guard name?.utf8.elementsEqual(modelID.utf8) == true || model?.utf8.elementsEqual(modelID.utf8) == true else { continue }
                if let raw = entry["context_length"], let limit = Self.parseAdvertisedContextLimit(raw) {
                    return limit
                }
            }
            return nil
        }
        if let active = await readPs() { return active }
        if let gate, !gate(nil) { return nil }
        var loadReq = URLRequest(url: chatURL)
        loadReq.httpMethod = "POST"
        loadReq.timeoutInterval = 15
        loadReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty { loadReq.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        let payload: [String: Any] = ["model": modelID, "messages": [], "stream": false]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        loadReq.httpBody = body
        guard let (_, response) = try? await session.data(for: loadReq),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
        return await readPs()
    }

    /// Ollama detail is explicit for one selected model; catalog refresh never fans out `/api/show`.
    func modelDetails(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?, modelID: String,
                      gate: NativeRouteGate?, viaTailscale: Bool = false) async throws -> NativeDiscoveredModel? {
        guard !viaTailscale || gate != nil else { throw NativeAwayStateError.unavailable }
        guard kind == .ollama else { return nil }
        let canonical = try NativeModelEndpoint.canonicalBaseURL(baseURL, kind: kind, allowTailscaleName: viaTailscale)
        guard NativeModelEndpoint.validModelID(modelID),
              let url = URL(string: canonical + "/api/show") else { throw NativeModelConnectionError.invalidResponse }
        if let apiKey, !NativeModelEndpoint.validAPIKey(apiKey) { throw NativeModelConnectionError.invalidKey }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": modelID])
        if let apiKey { request.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization") }
        guard gate?(nil) ?? true else { throw NativeAwayStateError.unavailable }
        let data: Data
        if let gate {
            do {
                let response = try await admitted.send(request, maximumResponseBytes: Self.maximumBytes, gate: gate,
                                                       viaTailscale: viaTailscale)
                if let failure = Self.statusFailure(response.statusCode) { throw failure }
                data = response.data
            } catch is CancellationError {
                throw NativeModelConnectionError.cancelled
            }
        } else {
            data = try await NativeModelCatalogLoad(configuration: configuredSession()).run(request)
        }
        if Task.isCancelled { throw NativeModelConnectionError.cancelled }
        let details = try Self.parseOllamaDetails(data, modelID: modelID)
        if let apiKey, details.displayName?.contains(apiKey) == true { throw NativeModelConnectionError.invalidResponse }
        return details
    }

    private func configuredSession() -> URLSessionConfiguration {
        let config = configuration()
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.urlCache = nil; config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil; config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        return config
    }

    private enum ModelContextRowResult {
        case absent
        case valid(Int)
        case malformed
    }

    private enum DiscoveredModelStatus {
        case valid(Int)
        case absent
        case invalidated
    }

    private static func isPublic(_ kind: NativeLocalProviderKind) -> Bool {
        kind == .openai || kind == .openrouter || kind == .anthropic
    }

    static func statusFailure(_ status: Int) -> NativeModelConnectionError? {
        switch status {
        case 200...299: nil
        case 300...399: .redirect
        case 401, 403: .authentication
        case 404, 405, 501: .unsupportedDiscovery
        case 429: .rateLimited
        case 400...499: .requestRejected
        case 500...599: .serverFailure
        default: .invalidResponse
        }
    }

    static func parseEntries(_ data: Data, kind: NativeLocalProviderKind) throws -> [NativeDiscoveredModel] {
        guard data.count <= (isPublic(kind) ? maximumPublicBytes : maximumBytes) else {
            throw NativeModelConnectionError.invalidResponse
        }
        do {
            let object = try JSONSerialization.jsonObject(with: data)
            guard let dictionary = object as? [String: Any],
                  let entries = dictionary[kind == .ollama ? "models" : "data"] as? [[String: Any]],
                  entries.count <= (isPublic(kind) ? 1_000 : 256) else { throw NativeModelConnectionError.invalidResponse }
            var modelStatus = [String: DiscoveredModelStatus]()
            var modelMetadata = [String: NativeDiscoveredModel]()
            for entry in entries {
                guard let id = entry[kind == .ollama ? "name" : "id"] as? String,
                      NativeModelEndpoint.validModelID(id) else { throw NativeModelConnectionError.invalidResponse }
                if let index = modelStatus.index(forKey: id),
                   !modelStatus[index].key.utf8.elementsEqual(id.utf8) {
                    throw NativeModelConnectionError.invalidResponse
                }
                let rowResult = kind == .llamacpp ? extractLlamaActiveContext(from: entry)
                    : kind == .ollama || kind == .openai || kind == .anthropic ? .absent : extractRowContextLimit(
                    from: entry,
                    kind: kind,
                    modelID: id
                )
                let rowMetadata = extractRowMetadata(from: entry, kind: kind, id: id)
                modelMetadata[id] = modelMetadata[id].map { mergeMetadata($0, rowMetadata) } ?? rowMetadata
                let previous = modelStatus[id] ?? .absent
                let next: DiscoveredModelStatus
                switch previous {
                case .invalidated:
                    next = .invalidated
                case .absent:
                    switch rowResult {
                    case .malformed:
                        next = .invalidated
                    case .valid(let v):
                        next = .valid(v)
                    case .absent:
                        next = .absent
                    }
                case .valid(let current):
                    switch rowResult {
                    case .malformed:
                        next = .invalidated
                    case .valid(let v):
                        // Conflicting active llama.cpp contexts cannot describe
                        // one exact serving configuration. Other catalogs retain
                        // their existing conservative minimum reconciliation.
                        next = kind == .llamacpp && current != v ? .invalidated : .valid(min(current, v))
                    case .absent:
                        next = .valid(current)
                    }
                }
                modelStatus[id] = next
            }
            return modelStatus.map { (id, status) in
                let advertisement: NativeModelContextAdvertisement
                switch status {
                case .valid(let v):
                    advertisement = .advertised(v)
                case .absent:
                    advertisement = .absent
                case .invalidated:
                    advertisement = .ambiguous
                }
                let metadata = modelMetadata[id]!
                return NativeDiscoveredModel(id: id, contextAdvertisement: advertisement,
                    displayName: metadata.displayName, maxOutputTokens: metadata.maxOutputTokens,
                    supportsReasoning: metadata.supportsReasoning,
                    supportsFunctionCalling: metadata.supportsFunctionCalling,
                    supportsVision: metadata.supportsVision)
            }.sorted { $0.id < $1.id }
        } catch { throw NativeModelConnectionError.invalidResponse }
    }

    static func parse(_ data: Data, kind: NativeLocalProviderKind) throws -> [String] {
        try parseEntries(data, kind: kind).map(\.id)
    }

    private static func extractRowMetadata(from row: [String: Any], kind: NativeLocalProviderKind,
                                           id: String) -> NativeDiscoveredModel {
        if kind == .openrouter {
            let parameters = row["supported_parameters"] as? [String]
            let modalities = (row["architecture"] as? [String: Any])?["input_modalities"] as? [String]
            let topProvider = row["top_provider"] as? [String: Any]
            return NativeDiscoveredModel(id: id, contextLimit: nil,
                displayName: safeLabel(row["name"]),
                maxOutputTokens: positiveTokenCount(topProvider?["max_completion_tokens"]),
                supportsReasoning: parameters.map { $0.contains("reasoning") },
                supportsFunctionCalling: parameters.map { $0.contains("tools") },
                supportsVision: modalities.map { $0.contains("image") })
        }
        guard kind == .litellm || kind == .llamacpp || kind == .custom else {
            return NativeDiscoveredModel(id: id, contextLimit: nil)
        }
        return NativeDiscoveredModel(id: id, contextLimit: nil,
            displayName: safeLabel(row["name"]),
            maxOutputTokens: positiveTokenCount(row["max_output_tokens"]),
            supportsReasoning: explicitBoolean(row["supports_reasoning"]),
            supportsFunctionCalling: explicitBoolean(row["supports_function_calling"]),
            supportsVision: explicitBoolean(row["supports_vision"]))
    }

    private static func safeLabel(_ raw: Any?) -> String? {
        guard let label = raw as? String, NativeModelEndpoint.validModelID(label) else { return nil }
        return label
    }

    private static func positiveTokenCount(_ raw: Any?) -> Int? {
        guard let raw, let number = raw as? NSNumber,
              CFGetTypeID(number as CFTypeRef) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        guard value.isFinite, value == floor(value), value >= 1,
              value <= Double(NativeModelEndpoint.maximumContextLimit) else { return nil }
        return Int(value)
    }

    private static func explicitBoolean(_ raw: Any?) -> Bool? {
        guard let raw, let number = raw as? NSNumber,
              CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func commonAbility(_ lhs: Bool?, _ rhs: Bool?) -> Bool? {
        if lhs == false || rhs == false { return false }
        return lhs ?? rhs
    }

    private static func mergeMetadata(_ lhs: NativeDiscoveredModel, _ rhs: NativeDiscoveredModel) -> NativeDiscoveredModel {
        let output: Int?
        switch (lhs.maxOutputTokens, rhs.maxOutputTokens) {
        case (.some(let a), .some(let b)): output = min(a, b)
        case (.some(let a), .none), (.none, .some(let a)): output = a
        case (.none, .none): output = nil
        }
        let context: NativeModelContextAdvertisement
        switch (lhs.contextAdvertisement, rhs.contextAdvertisement) {
        case (.ambiguous, _), (_, .ambiguous): context = .ambiguous
        case (.advertised(let a), .advertised(let b)): context = .advertised(min(a, b))
        case (.advertised, .absent): context = lhs.contextAdvertisement
        case (.absent, .advertised): context = rhs.contextAdvertisement
        case (.absent, .absent): context = .absent
        }
        return NativeDiscoveredModel(id: lhs.id, contextAdvertisement: context,
            displayName: lhs.displayName == rhs.displayName ? lhs.displayName : nil,
            maxOutputTokens: output,
            supportsReasoning: commonAbility(lhs.supportsReasoning, rhs.supportsReasoning),
            supportsFunctionCalling: commonAbility(lhs.supportsFunctionCalling, rhs.supportsFunctionCalling),
            supportsVision: commonAbility(lhs.supportsVision, rhs.supportsVision))
    }

    private static func enrichLiteLLM(_ models: [NativeDiscoveredModel], with data: Data) throws -> [NativeDiscoveredModel] {
        guard data.count <= maximumBytes,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["data"] as? [[String: Any]], rows.count <= 256 else {
            throw NativeModelConnectionError.invalidResponse
        }
        let listed = Set(models.map { Data($0.id.utf8) })
        var details = [Data: NativeDiscoveredModel]()
        for row in rows {
            guard let id = row["model_name"] as? String, listed.contains(Data(id.utf8)),
                  let info = row["model_info"] as? [String: Any] else { continue }
            let context = detailContext(info)
            let model = NativeDiscoveredModel(id: id, contextAdvertisement: context,
                displayName: safeLabel(info["display_name"]) ?? safeLabel(row["display_name"]),
                maxOutputTokens: positiveTokenCount(info["max_output_tokens"]),
                supportsReasoning: explicitBoolean(info["supports_reasoning"]),
                supportsFunctionCalling: explicitBoolean(info["supports_function_calling"]),
                supportsVision: explicitBoolean(info["supports_vision"]))
            let key = Data(id.utf8)
            details[key] = details[key].map { mergeMetadata($0, model) } ?? model
        }
        return models.map { model in
            guard let detail = details[Data(model.id.utf8)] else { return model }
            let context: NativeModelContextAdvertisement
            switch (model.contextAdvertisement, detail.contextAdvertisement) {
            case (.ambiguous, _), (_, .ambiguous): context = .ambiguous
            case (.advertised(let a), .advertised(let b)):
                context = a == b ? .advertised(a) : .ambiguous
            case (.advertised, .absent): context = model.contextAdvertisement
            case (.absent, .advertised): context = detail.contextAdvertisement
            case (.absent, .absent): context = .absent
            }
            let merged = mergeMetadata(model, detail)
            return NativeDiscoveredModel(id: model.id, contextAdvertisement: context,
                displayName: detail.displayName ?? model.displayName,
                maxOutputTokens: merged.maxOutputTokens,
                supportsReasoning: merged.supportsReasoning,
                supportsFunctionCalling: merged.supportsFunctionCalling,
                supportsVision: merged.supportsVision)
        }
    }

    private static func detailContext(_ info: [String: Any]) -> NativeModelContextAdvertisement {
        let fields = ["max_input_tokens", "context_length"].compactMap { info[$0] }
        guard !fields.isEmpty else { return .absent }
        let values = fields.compactMap(parseAdvertisedContextLimit)
        guard values.count == fields.count, Set(values).count == 1, let value = values.first else { return .ambiguous }
        return .advertised(value)
    }

    private static func enrichOllamaPs(_ models: [NativeDiscoveredModel], with data: Data) throws -> [NativeDiscoveredModel] {
        guard data.count <= maximumBytes,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["models"] as? [[String: Any]] else {
            throw NativeModelConnectionError.invalidResponse
        }
        var activeContexts: [(id: String, limit: Int)] = []
        for entry in entries {
            guard let rawContext = entry["context_length"],
                  let limit = parseAdvertisedContextLimit(rawContext) else { continue }
            if let modelName = entry["model"] as? String {
                activeContexts.append((modelName, limit))
            }
            if let name = entry["name"] as? String, name != (entry["model"] as? String) {
                activeContexts.append((name, limit))
            }
        }
        guard !activeContexts.isEmpty else { return models }
        return models.map { model in
            guard model.contextAdvertisement == .absent,
                  let matched = activeContexts.first(where: { $0.id.utf8.elementsEqual(model.id.utf8) }) else {
                return model
            }
            return NativeDiscoveredModel(
                id: model.id,
                contextAdvertisement: .advertised(matched.limit),
                displayName: model.displayName,
                maxOutputTokens: model.maxOutputTokens,
                supportsReasoning: model.supportsReasoning,
                supportsFunctionCalling: model.supportsFunctionCalling,
                supportsVision: model.supportsVision
            )
        }
    }

    private static func enrichLlama(_ models: [NativeDiscoveredModel], with data: Data) throws -> [NativeDiscoveredModel] {
        guard data.count <= maximumBytes,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NativeModelConnectionError.invalidResponse
        }
        // `/props` names the active model and its configured `n_ctx`; `n_ctx_train` is not an active limit.
        guard let alias = root["model_alias"] as? String,
              let settings = root["default_generation_settings"] as? [String: Any],
              let nCtxRaw = settings["n_ctx"],
              let nCtx = parseAdvertisedContextLimit(nCtxRaw) else { return models }
        return models.map { model in
            guard model.id.utf8.elementsEqual(alias.utf8), model.contextAdvertisement == .absent else { return model }
            return NativeDiscoveredModel(id: model.id, contextAdvertisement: .advertised(nCtx),
                displayName: model.displayName, maxOutputTokens: model.maxOutputTokens,
                supportsReasoning: model.supportsReasoning,
                supportsFunctionCalling: model.supportsFunctionCalling,
                supportsVision: model.supportsVision)
        }
    }

    private static func parseOllamaDetails(_ data: Data, modelID: String) throws -> NativeDiscoveredModel {
        guard data.count <= maximumBytes,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NativeModelConnectionError.invalidResponse
        }
        // `model_info.*.context_length` is training capacity, not the active server context.
        let capabilities = root["capabilities"] as? [String]
        if let capabilities, capabilities.count > 32 { throw NativeModelConnectionError.invalidResponse }
        return NativeDiscoveredModel(id: modelID, contextLimit: nil,
            supportsReasoning: capabilities.map { $0.contains("thinking") },
            supportsFunctionCalling: capabilities.map { $0.contains("tools") },
            supportsVision: capabilities.map { $0.contains("vision") })
    }

    /// Only the active serving window is authoritative for llama.cpp discovery.
    /// Training capacity and generic top-level fields cannot substitute for it.
    private static func extractLlamaActiveContext(from entry: [String: Any]) -> ModelContextRowResult {
        guard let rawMeta = entry["meta"] else { return .absent }
        guard let meta = rawMeta as? [String: Any] else { return .malformed }
        guard let rawContext = meta["n_ctx"] else { return .absent }
        guard let context = parseAdvertisedContextLimit(rawContext) else { return .malformed }
        return .valid(context)
    }

    private static func extractRowContextLimit(
        from entry: [String: Any],
        kind: NativeLocalProviderKind,
        modelID: String
    ) -> ModelContextRowResult {
        let topLevel = extractTopLevelRowContextLimit(from: entry)
        guard kind == .litellm,
              NativeQwenContextNegotiation.supportsModel(modelID),
              let modelInfo = entry["model_info"] as? [String: Any] else {
            return topLevel
        }
        let rawContextLength = modelInfo["context_length"]
        let rawMaxInputTokens = modelInfo["max_input_tokens"]
        guard rawContextLength != nil || rawMaxInputTokens != nil else {
            return topLevel
        }
        let parsedContextLength: Int?
        if let rawContextLength {
            guard let parsed = parseAdvertisedContextLimit(rawContextLength) else {
                return .malformed
            }
            parsedContextLength = parsed
        } else {
            parsedContextLength = nil
        }
        let parsedMaxInputTokens: Int?
        if let rawMaxInputTokens {
            guard let parsed = parseAdvertisedContextLimit(rawMaxInputTokens) else {
                return .malformed
            }
            parsedMaxInputTokens = parsed
        } else {
            parsedMaxInputTokens = nil
        }
        let nestedValue: Int
        switch (parsedContextLength, parsedMaxInputTokens) {
        case (.some(let cl), .some(let mit)):
            guard cl == mit else { return .malformed }
            nestedValue = cl
        case (.some(let cl), .none):
            nestedValue = cl
        case (.none, .some(let mit)):
            nestedValue = mit
        case (.none, .none):
            return topLevel
        }
        switch topLevel {
        case .absent:
            return .valid(nestedValue)
        case .valid(let topLevelValue) where topLevelValue == nestedValue:
            return .valid(topLevelValue)
        case .valid, .malformed:
            return .malformed
        }
    }

    private static func extractTopLevelRowContextLimit(from entry: [String: Any]) -> ModelContextRowResult {
        let allowlistedKeys = ["context_length", "context_window", "max_model_len", "max_input_tokens"]
        var recognizedValues: [Int] = []
        var foundAllowlistedKey = false
        for key in allowlistedKeys {
            guard let rawValue = entry[key] else { continue }
            foundAllowlistedKey = true
            guard let parsed = parseAdvertisedContextLimit(rawValue) else {
                // An allowlisted context key is present but carries malformed, non-integral,
                // boolean, negative, zero, or out-of-bounds data.
                return .malformed
            }
            recognizedValues.append(parsed)
        }
        if !foundAllowlistedKey {
            return .absent
        }
        guard let minVal = recognizedValues.min() else {
            return .malformed
        }
        return .valid(minVal)
    }

    static func extractContextLimit(from entry: [String: Any]) -> Int? {
        switch extractTopLevelRowContextLimit(from: entry) {
        case .valid(let v): v
        case .absent, .malformed: nil
        }
    }

    static func parseAdvertisedContextLimit(_ raw: Any) -> Int? {
        guard let number = raw as? NSNumber else { return nil }
        // Reject booleans (CFBoolean is an NSNumber subclass)
        if CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID() { return nil }
        let d = number.doubleValue
        guard !d.isNaN, !d.isInfinite else { return nil }
        // Strictly bound the floating-point value before integer conversion.
        // This ensures the value fits safely into Int without wrapping or invoking undefined behavior through NSNumber.int64Value.
        guard d >= Double(NativeModelEndpoint.minimumContextLimit) && d <= Double(NativeModelEndpoint.maximumContextLimit) else {
            return nil
        }
        guard d == floor(d) else { return nil }
        let intVal = Int(d)
        guard (NativeModelEndpoint.minimumContextLimit...NativeModelEndpoint.maximumContextLimit).contains(intVal) else {
            return nil
        }
        return intVal
    }
}

private enum NativeModelCatalogTransportFailure: Error { case notConnected }

/// One bounded session per explicit discovery. A lock joins cancellation,
/// delegate completion, redirect refusal, and size refusal exactly once.
private final class NativeModelCatalogLoad: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "ModelDiscovery")
    private let lock = NSLock()
    private let configuration: URLSessionConfiguration
    private let maximumBytes: Int
    private var session: URLSession?
    private var continuation: CheckedContinuation<Data, Error>?
    private var data = Data()
    private var finished = false
    private var cancelled = false
    init(configuration: URLSessionConfiguration, maximumBytes: Int = NativeModelCatalogClient.maximumBytes) {
        self.configuration = configuration
        self.maximumBytes = maximumBytes
    }
    func run(_ request: URLRequest) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if cancelled {
                    lock.unlock(); continuation.resume(throwing: NativeModelConnectionError.cancelled); return
                }
                self.continuation = continuation
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                self.session = session
                let task = session.dataTask(with: request)
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.lock.lock(); self.cancelled = true; self.lock.unlock()
            self.finish(.failure(NativeModelConnectionError.cancelled))
        }
    }
    private func finish(_ result: Result<Data, Error>, transportDiagnostic: (domain: String, code: Int)? = nil) {
        lock.lock()
        // Cancellation before installation is remembered by run().
        guard !finished, let continuation else { lock.unlock(); return }
        finished = true
        self.continuation = nil
        let session = self.session; self.session = nil
        data.removeAll(keepingCapacity: false)
        lock.unlock()
        // Only the winning terminal transport failure logs. In particular,
        // cancellation after a refused HTTP response cannot replace it with -999.
        if let diagnostic = transportDiagnostic {
            Self.logger.error("Model discovery transport failed; domain=\(diagnostic.domain, privacy: .public) code=\(diagnostic.code, privacy: .public)")
        }
        session?.invalidateAndCancel()
        continuation.resume(with: result)
    }
    private func failBeforeCancelling(_ failure: NativeModelConnectionError, cancellation: () -> Void) {
        // Claim the terminal result before URLSession is cancelled. Its delegate
        // may synchronously receive didCompleteWithError(-999) from cancellation.
        lock.lock()
        guard !finished, let continuation else {
            lock.unlock()
            cancellation()
            return
        }
        finished = true
        self.continuation = nil
        let session = self.session
        self.session = nil
        data.removeAll(keepingCapacity: false)
        lock.unlock()
        cancellation()
        session?.invalidateAndCancel()
        continuation.resume(throwing: failure)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        failBeforeCancelling(.redirect) { completionHandler(nil) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // Permit system TLS trust evaluation, never credential-store HTTP auth.
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            failBeforeCancelling(.authentication) {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let failure: NativeModelConnectionError?
        if let response = response as? HTTPURLResponse {
            failure = NativeModelCatalogClient.statusFailure(response.statusCode)
                ?? (response.expectedContentLength > maximumBytes ? .invalidResponse : nil)
        } else { failure = .invalidResponse }
        if let failure { failBeforeCancelling(failure) { completionHandler(.cancel) } }
        else { completionHandler(.allow) }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        let oversized = chunk.count > maximumBytes - data.count
        if !oversized { data.append(chunk) }
        lock.unlock()
        if oversized { finish(.failure(NativeModelConnectionError.invalidResponse)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            let native = error as NSError
            let failure: Error
            switch native.domain == NSURLErrorDomain ? native.code : nil {
            case NSURLErrorNotConnectedToInternet:
                failure = NativeModelCatalogTransportFailure.notConnected
            case NSURLErrorTimedOut:
                failure = NativeModelConnectionError.timedOut
            case NSURLErrorUserCancelledAuthentication, NSURLErrorUserAuthenticationRequired:
                failure = NativeModelConnectionError.authentication
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
                 NSURLErrorClientCertificateRequired:
                failure = NativeModelConnectionError.secureConnection
            default:
                failure = NativeModelConnectionError.unreachable
            }
            let domain: String
            switch native.domain {
            case NSURLErrorDomain: domain = "NSURLErrorDomain"
            case NSPOSIXErrorDomain: domain = "NSPOSIXErrorDomain"
            case NSCocoaErrorDomain: domain = "NSCocoaErrorDomain"
            case "kCFErrorDomainCFNetwork": domain = "CFNetwork"
            default: domain = "other"
            }
            finish(.failure(failure), transportDiagnostic: (domain, native.code))
        } else {
            lock.lock(); let bytes = data; lock.unlock()
            finish(.success(bytes))
        }
    }
}

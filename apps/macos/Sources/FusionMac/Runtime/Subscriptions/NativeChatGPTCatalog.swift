import Foundation
import FusionCore

/// Fixed categories only: never retain server bodies, headers, tokens or underlying error text.
enum NativeChatGPTCatalogFailure: Error, Equatable {
    case transport, redirect, responseLimit, httpStatus(Int), contentType, json, envelope, catalogLimit, row

    var message: String {
        let detail: String
        switch self {
        case .transport: detail = "could not be reached"
        case .redirect: detail = "returned a refused redirect or unexpected destination"
        case .responseLimit: detail = "exceeded the response-size limit"
        case .httpStatus(let status): detail = "request failed (HTTP \(status))"
        case .contentType: detail = "returned an unsupported content type"
        case .json: detail = "returned invalid or ambiguous JSON"
        case .envelope: detail = "returned an unsupported catalog structure"
        case .catalogLimit: detail = "exceeded the model-count limit"
        case .row: detail = "returned invalid or ambiguous model entries"
        }
        return "ChatGPT model catalog \(detail). Account state was retained."
    }
}

/// Account-specific SIWC catalog. This is deliberately separate from the CLI's cached model/list.
struct NativeChatGPTCatalogClient: Sendable {
    static let endpoint = URL(string: "https://api.openai.com/v1/models")!
    // Catalog metadata can exceed 256 KiB; retain the strict parser's bounded 4 MiB budget.
    static let maximumBytes = 4 * 1024 * 1024
    private let transport: any NativeHTTPTransport

    init(transport: any NativeHTTPTransport) { self.transport = transport }

    func models(accessToken: String) async throws -> [NativeCodexModel] {
        guard Self.validBearer(accessToken) else { throw NativeIdentityError.invalidSecret }
        try Task.checkCancellation()
        var request = URLRequest(url: Self.endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: CookieFreeNativeHTTPTransport.requestTimeout)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer " + accessToken, forHTTPHeaderField: "Authorization")
        let result: NativeHTTPResult
        do { result = try await transport.send(request, maximumResponseBytes: Self.maximumBytes) }
        catch is CancellationError { throw CancellationError() }
        catch NativeIdentityError.redirectRejected { throw NativeChatGPTCatalogFailure.redirect }
        catch NativeIdentityError.responseTooLarge { throw NativeChatGPTCatalogFailure.responseLimit }
        catch NativeIdentityError.invalidResponse { throw NativeChatGPTCatalogFailure.envelope }
        catch { throw NativeChatGPTCatalogFailure.transport }
        try Task.checkCancellation()
        guard result.url == Self.endpoint, !(300...399).contains(result.statusCode) else {
            throw NativeChatGPTCatalogFailure.redirect
        }
        guard result.statusCode == 200 else { throw NativeChatGPTCatalogFailure.httpStatus(result.statusCode) }
        guard result.mimeType?.lowercased() == "application/json" else { throw NativeChatGPTCatalogFailure.contentType }
        return try Self.parse(result.data)
    }

    static func parse(_ data: Data) throws -> [NativeCodexModel] {
        guard data.count <= maximumBytes else { throw NativeChatGPTCatalogFailure.responseLimit }
        do {
            try NativeSubscriptionStrictJSON.validate(data, maximumBytes: maximumBytes)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = object["models"] as? [[String: Any]] else {
                throw NativeChatGPTCatalogFailure.envelope
            }
            guard rows.count <= 1000 else { throw NativeChatGPTCatalogFailure.catalogLimit }
            var identifiers = Set<String>()
            return try rows.compactMap { row in
                guard let slug = row["slug"] as? String, let label = row["display_name"] as? String,
                      let visibility = row["visibility"] as? String,
                      [slug, label, visibility].allSatisfy(NativeModelReasoningEffort.isValid),
                      identifiers.insert(slug).inserted else { throw NativeChatGPTCatalogFailure.row }
                // Optional OpenAI ModelInfo fields are evidence only when this account returns them.
                var efforts: [NativeModelReasoningEffort]?
                if let raw = row["supported_reasoning_levels"] {
                    guard let options = raw as? [[String: Any]], options.count <= 32 else {
                        throw NativeChatGPTCatalogFailure.row
                    }
                    var seen = Set<Data>()
                    efforts = try options.map { option in
                        guard let effort = option["effort"] as? String, NativeModelReasoningEffort.isValid(effort),
                              seen.insert(Data(effort.utf8)).inserted,
                              let description = option["description"] as? String, description.utf8.count <= 1024,
                              !description.unicodeScalars.contains(where: {
                                  CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
                              }) else { throw NativeChatGPTCatalogFailure.row }
                        return NativeModelReasoningEffort(effort: effort, description: description)
                    }
                }
                var defaultEffort: String?
                if let raw = row["default_reasoning_level"], !(raw is NSNull) {
                    guard let effort = raw as? String, NativeModelReasoningEffort.isValid(effort),
                          efforts.map({ $0.contains { $0.effort.utf8.elementsEqual(effort.utf8) } }) ?? true else {
                        throw NativeChatGPTCatalogFailure.row
                    }
                    defaultEffort = effort
                }
                let modalities: [String]
                do { modalities = try NativeCodexModel.inputModalities(row["input_modalities"]) }
                catch { throw NativeChatGPTCatalogFailure.row }
                guard visibility == "list", modalities.contains("text") else { return nil }
                return NativeCodexModel(id: slug, displayName: label, model: slug,
                    reasoningEfforts: efforts, defaultReasoningEffort: defaultEffort,
                    supportsImageInput: modalities.contains("image"))
            }
        } catch let failure as NativeChatGPTCatalogFailure { throw failure }
        catch { throw NativeChatGPTCatalogFailure.json }
    }

    static func validBearer(_ token: String) -> Bool {
        !token.isEmpty && token.utf8.count <= 65_536 && token.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) ||
                [45, 46, 95, 126, 43, 47, 61].contains($0)
        }
    }
}

import Foundation

/// Counts the UTF-8 JSON we can project before sending. The provider still
/// owns model tokenization. Unknown tool sets keep the existing reserve.
enum NativeComposerToolDefinitions: Equatable {
    case serializedBytes(Int)
    case unknown

    static func workspace(provider: NativeLocalProviderKind, configuration: NativeWorkspaceConfiguration,
                          capability: NativeSubscriptionWorkspaceCapability?) -> Self {
        if !provider.isSubscription {
            guard configuration.version == 1 else { return .unknown }
            let sizes = configuration.allowsOutsidePaths == true ? fullAccess : standard
            let lengths = configuration.tools.compactMap { tool in
                (configuration.allowsOutsideEdits == true ? outsideEdit[tool] : nil) ?? sizes[tool]
            }
            guard lengths.count == configuration.tools.count else { return .unknown }
            // Compact JSON array delimiters and the comma between each pair.
            return .serializedBytes(lengths.reduce(0, +) + lengths.count + 1)
        }
        guard let capability else { return .serializedBytes(0) }
        do {
            let catalog = try NativeSubscriptionToolCatalog(configuration: configuration, capability: capability)
            let definitions = if provider == .codex {
                NativeCodexWorkspaceToolSpecifications.specifications(catalog: catalog, namespace: "fusion")
            } else {
                try NativeClaudeWorkspaceToolSpecifications.wireSpecifications(catalog: catalog)
            }
            return .serializedBytes(try JSONSerialization.data(withJSONObject: definitions, options: [.sortedKeys]).count)
        } catch { return .unknown }
    }

    // These sizes are checked against the pinned SDK's actual outgoing
    // request through the synthetic fetch in composer-tool-definition-sizes.test.mts.
    private static let standard = [
        "listDirectory": 384,
        "readFile": 367,
        "readFileRange": 610,
        "searchFiles": 476,
        "createFile": 444,
        "replaceFile": 539,
        "editFile": 753,
        "createDirectory": 457,
        "movePath": 631,
        "trashPath": 365,
        "runCommand": 1234,
    ]

    private static let outsideEdit = [
        "createFile": 596,
        "replaceFile": 691,
        "editFile": 905,
        "createDirectory": 609,
        "movePath": 844,
    ]

    private static let fullAccess = [
        "listDirectory": 511,
        "readFile": 467,
        "readFileRange": 711,
        "searchFiles": 622,
        "createFile": 511,
        "replaceFile": 610,
        "editFile": 785,
        "createDirectory": 479,
        "movePath": 694,
        "trashPath": 444,
        "runCommand": 829,
    ]
}

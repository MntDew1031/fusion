import Foundation

/// Fixed MCP schemas for the native Claude workspace bridge.
/// Mutation and command schemas require their explicit provider capability.
enum NativeClaudeWorkspaceToolSpecifications {
    private static let fixedReadNames = ["listDirectory", "readFile", "readFileRange", "searchFiles"]

    private static let fixedMutationNames = ["createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath"]

    private static let fixedCommandNames = ["runCommand"]

    static func wireSpecifications(catalog: NativeSubscriptionToolCatalog) throws -> [[String: Any]] {
        var tools = try specifications(catalog: catalog)
        for index in tools.indices { tools[index]["_meta"] = ["anthropic/maxResultSizeChars": 500_000] }
        return tools
    }

    static func specifications(catalog: NativeSubscriptionToolCatalog) throws -> [[String: Any]] {
        guard catalog.capability == .reads || catalog.capability == .reviewedMutations || catalog.capability == .reviewedCommands else {
            throw NativeSubscriptionToolError.unsupported
        }
        let admitted = fixedReadNames + (catalog.capability.allowsReviewedMutations ? fixedMutationNames : [])
            + (catalog.capability.allowsReviewedCommands ? fixedCommandNames : []) + catalog.browserNames
        guard catalog.names.allSatisfy(admitted.contains) else {
            throw NativeSubscriptionToolError.unsupported
        }
        return try admitted.compactMap { name in
            guard catalog.names.contains(name) else { return nil }
            if catalog.browserNames.contains(name) { return NativeSubscriptionBrowserTools.specification(name) }
            var properties: [String: Any] = [
                "path": [
                    "type": "string",
                    "maxLength": 1024,
                    "description": catalog.allowsOutsidePaths && name != "runCommand" && name != "trashPath"
                        ? "Path relative to the selected project (use '.' for its root directory), or an accessible absolute path under Full access."
                        : (catalog.allowsOutsideEdits && name != "trashPath" && NativeSubscriptionToolCatalog.mutationNames.contains(name)
                        ? "Path relative to the selected project, or an exact absolute edit target proposed for native single-use authorization."
                        : "Path relative to the selected project. Use '.' for its root directory.")
                ]
            ]
            var required = ["path"]
            let description: String
            switch name {
            case "listDirectory":
                description = catalog.allowsOutsidePaths
                    ? "List files and folders in the selected project or an accessible absolute directory. The result reports hasMore, totalEntries and limits."
                    : "List files and folders in the selected project. The result reports hasMore, totalEntries and limits."
            case "readFile":
                description = "Read a complete UTF-8 file of at most 256 KiB, with exact byte count and SHA-256."
            case "readFileRange":
                description = "Read a bounded line range, at most 16 KiB. Inspect truncated and nextStartLine to continue; hash describes the full file."
                properties["startLine"] = ["type": "integer", "minimum": 1, "maximum": 262145]
                properties["maxLines"] = ["type": "integer", "minimum": 1, "maximum": 200]
                required += ["startLine", "maxLines"]
            case "searchFiles":
                description = "Search relative paths and bounded UTF-8 file contents for a literal case-insensitive query. Results report skipped files and scan limits."
                properties["query"] = ["type": "string", "minLength": 1, "maxLength": 256]
                required += ["query"]
            case "createFile", "replaceFile":
                description = "Propose a complete UTF-8 file under Fusion's native approval policy, at most 256 KiB. Fusion applies the user's Ask for approval, Approve for me, or Full access mode. Creation never replaces an existing path."
                properties["text"] = ["type": "string", "maxLength": 262144]
                required += ["text"]
                if name == "replaceFile" {
                    properties["expectedHash"] = hashSchema
                    required += ["expectedHash"]
                }
            case "editFile":
                description = "Propose one exact unique text replacement under Fusion's native approval policy. Read the current file first; expectedHash must match its full SHA-256. Each fragment is at most 16 KiB."
                properties["expectedHash"] = hashSchema
                properties["oldText"] = ["type": "string", "minLength": 1, "maxLength": 16384]
                properties["newText"] = ["type": "string", "maxLength": 16384]
                required += ["expectedHash", "oldText", "newText"]
            case "createDirectory":
                description = "Propose creation of one empty folder under Fusion's native approval policy. Its parent must exist and its destination must be unused."
            case "movePath":
                description = "Propose moving or renaming one regular UTF-8 file, at most 256 KiB, under Fusion's native approval policy. The destination must be unused with an existing parent. Directory moves and case-only renames are unavailable."
                properties["destination"] = properties["path"]
                required += ["destination"]
            case "trashPath":
                description = "Propose moving one project file or folder to Trash. Fusion shows every file name and its complete contents, including all files in a folder, before an explicit Apply or Decline. Nothing moves before Apply; changed contents require a new review. This tool never permanently deletes files."
            case "runCommand":
                description = (catalog.allowsOutsidePaths
                    ? "Run one command starting in the selected relative project directory under Full access. Runs directly as your Mac account without review, with internet access and user-account reach except Fusion recovery and checkpoint data. Command is at most 8192 UTF-8 bytes; timeout includes inspection and execution, defaults to 30 seconds, and is at most 120 seconds. Combined output is bounded and files may change even on failure."
                    : "Request one command in the selected relative project directory under Fusion's native approval policy. Fusion applies the user's Ask for approval, Approve for me, or Full access mode. Uses Fusion's strict offline sandbox with no personal configuration by default; requestsNetwork true proposes one sandboxed command with outbound networking for native authorization. Command is at most 8192 UTF-8 bytes; timeout includes inspection and execution, defaults to 30 seconds, and is at most 120 seconds. Direct `node relative.cjs` admits only Fusion's signed bundled Node; one relative .cjs script, no extra options, wrappers, npm/npx, addons, FFI or child commands, at most 115 seconds. Combined output is bounded and project files may change even on failure.")
                    + (catalog.dockerApprovalMode.map { " " + $0.dockerToolGuidance } ?? "")
                properties["command"] = ["type": "string", "minLength": 1, "maxLength": 8192]
                properties["timeoutSeconds"] = ["type": "integer", "minimum": 1, "maximum": 120]
                properties["requestsNetwork"] = ["type": "boolean", "enum": [true],
                    "description": "Set true to request one sandboxed command with outbound networking through Fusion native approval. Omit for the offline sandbox. This does not change vendor-native permissions; Full access retains its existing direct execution policy."]
                required += ["command"]
            default:
                throw NativeSubscriptionToolError.unsupported
            }
            return [
                "name": name,
                "description": description,
                "inputSchema": [
                    "type": "object",
                    "properties": properties,
                    "required": required,
                    "additionalProperties": false
                ]
            ]
        }
    }

    private static var hashSchema: [String: Any] {
        ["type": "string", "minLength": 64, "maxLength": 64, "pattern": "^[0-9a-f]{64}$"]
    }

    /// Decode only after the original representation has passed the common
    /// duplicate-key, UTF-8, structure and per-call byte checks.
    static func argumentKey(_ originalJSON: Data, tool: String, allowAbsolutePaths: Bool = false) throws -> NativeClaudeWorkspaceArgumentKey {
        if NativeBrowserToolLimits.names.contains(tool) {
            do {
                try NativeSubscriptionBrowserTools.validateArguments(originalJSON, tool: tool)
                let object = try JSONSerialization.jsonObject(with: originalJSON)
                var result = NativeClaudeWorkspaceArgumentKey(pathUTF8: Data(), queryUTF8: nil,
                    startLine: nil, maxLines: nil, textUTF8: nil, expectedHashUTF8: nil,
                    oldTextUTF8: nil, newTextUTF8: nil, destinationUTF8: nil, commandUTF8: nil, timeoutSeconds: nil, requestsNetwork: nil)
                // Sorted encoding preserves decoded scalar bytes and optional-field presence.
                result.browserJSON = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
                return result
            } catch let error as NativeSubscriptionToolError { throw error }
            catch { throw NativeSubscriptionToolError.invalidJSON }
        }
        guard fixedReadNames.contains(tool) || fixedMutationNames.contains(tool) || fixedCommandNames.contains(tool) else {
            throw NativeSubscriptionToolError.unsupported
        }
        _ = try NativeSubscriptionStrictJSON.objectFields(
            originalJSON,
            maximumBytes: NativeSubscriptionToolArgumentLimits.perCallUTF8Bytes
        )
        do {
            let arguments = try JSONDecoder().decode(NativeWorkspaceToolArguments.self, from: originalJSON)
            try arguments.validate(tool: tool, allowAbsolutePaths: allowAbsolutePaths)
            return NativeClaudeWorkspaceArgumentKey(
                pathUTF8: Data(arguments.path.utf8),
                queryUTF8: arguments.query.map { Data($0.utf8) },
                startLine: arguments.startLine,
                maxLines: arguments.maxLines,
                textUTF8: arguments.text.map { Data($0.utf8) },
                expectedHashUTF8: arguments.expectedHash.map { Data($0.utf8) },
                oldTextUTF8: arguments.oldText.map { Data($0.utf8) },
                newTextUTF8: arguments.newText.map { Data($0.utf8) },
                destinationUTF8: arguments.destination.map { Data($0.utf8) },
                commandUTF8: arguments.command.map { Data($0.utf8) },
                timeoutSeconds: arguments.timeoutSeconds,
                requestsNetwork: arguments.requestsNetwork
            )
        } catch {
            throw NativeSubscriptionToolError.invalidJSON
        }
    }
}

/// Text identity across all ten catalog tools uses decoded UTF-8 bytes.
/// This deliberately avoids Swift String's normalization-insensitive equality.
struct NativeClaudeWorkspaceArgumentKey: Sendable, Equatable {
    var browserJSON: Data? = nil
    let pathUTF8: Data
    let queryUTF8: Data?
    let startLine: Int?
    let maxLines: Int?
    let textUTF8: Data?
    let expectedHashUTF8: Data?
    let oldTextUTF8: Data?
    let newTextUTF8: Data?
    let destinationUTF8: Data?
    let commandUTF8: Data?
    // Preserve optional-field presence: only the native command host resolves
    // an omitted timeout to 30. Sources may not insert or remove an explicit value.
    let timeoutSeconds: Int?
    var requestsNetwork: Bool? = nil
}

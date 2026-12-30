import Foundation

/// Fixed schemas for Fusion's native host. Configuration selects only from
/// this catalogue; vendor names or model-provided schemas never add capabilities.
enum NativeCodexWorkspaceToolSpecifications {
    static func specifications(catalog: NativeSubscriptionToolCatalog, namespace: String? = nil) -> [[String: Any]] {
        precondition(namespace == nil || namespace == "fusion")
        let functions: [[String: Any]] = catalog.names.map { name in
            if catalog.browserNames.contains(name) {
                var specification = NativeSubscriptionBrowserTools.specification(name)
                specification["name"] = "fusion_" + name
                specification["type"] = "function"
                specification["deferLoading"] = false
                return specification
            }
            var properties: [String: Any] = ["path": ["type": "string", "maxLength": 1024,
                "description": catalog.allowsOutsidePaths && name != "runCommand" && name != "trashPath"
                    ? "Path relative to the selected project (use '.' for its root directory), or an accessible absolute path under Full access."
                    : (catalog.allowsOutsideEdits && name != "trashPath" && NativeSubscriptionToolCatalog.mutationNames.contains(name)
                        ? "Path relative to the selected project, or an exact absolute edit target proposed for native single-use authorization."
                        : "Path relative to the selected project. Use '.' for its root directory.")]]
            var required = ["path"]
            let description: String
            switch name {
            case "listDirectory":
                description = "List files and folders in the selected project. The result reports hasMore, totalEntries and limits."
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
            default: preconditionFailure("NativeSubscriptionToolCatalog contains only fixed admitted names")
            }
            return ["type": "function", "name": "fusion_" + name, "description": description, "deferLoading": false,
                    "inputSchema": ["type": "object", "properties": properties,
                                    "required": required, "additionalProperties": false]]
        }
        if let namespace {
            return [["type": "namespace", "name": namespace,
                     "description": "Fusion's authorized native project tools. Call these tools directly. Fusion enforces the user-selected native approval policy.", "tools": functions]]
        }
        return functions
    }

    private static var hashSchema: [String: Any] {
        ["type": "string", "minLength": 64, "maxLength": 64, "pattern": "^[0-9a-f]{64}$"]
    }

    static func validateArguments(_ value: Any?, tool: String, allowAbsolutePaths: Bool = false) throws {
        guard let value = value as? [String: Any], JSONSerialization.isValidJSONObject(value) else {
            throw NativeSubscriptionToolError.invalidJSON
        }
        let bytes = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        try NativeSubscriptionBrowserTools.validateArguments(bytes, tool: tool, allowAbsolutePaths: allowAbsolutePaths)
    }
}

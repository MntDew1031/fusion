import Foundation

/// Parses a deliberately finite Docker CLI grammar. Tokens are argv, never shell
/// text. This policy is mode independent: approval cannot override its denials.
enum NativeAgentDockerCommandPolicy {
    enum Operation: Sendable, Equatable { case readOnly, lifecycle, compose, direct }
    struct ComposeRequest: Sendable, Equatable {
        let filePaths: [String]
        let action: String
        let serviceTargets: [String]
        let arguments: [String]
    }
    struct Request: Sendable, Equatable {
        let arguments: [String]
        let operation: Operation
        let containerTargets: [String]
        let compose: ComposeRequest?
        /// Index in `arguments`, not in the original command text. The host
        /// replaces only this operand with the verified immutable container ID.
        let execTargetArgumentIndex: Int?

        init(arguments: [String], operation: Operation, containerTargets: [String],
             compose: ComposeRequest?, execTargetArgumentIndex: Int? = nil) {
            self.arguments = arguments
            self.operation = operation
            self.containerTargets = containerTargets
            self.compose = compose
            self.execTargetArgumentIndex = execTargetArgumentIndex
        }
    }
    struct ComposeValidation: Sendable {
        let data: Data
        let automaticallyApprovable: Bool
    }

    static func recognizes(command: String) -> Bool {
        let first = (try? tokenize(command).first)
            ?? command.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
            ?? ""
        return first == "docker" || first.hasSuffix("/docker") || first == "docker-compose"
    }

    static func parse(command: String) throws -> Request? {
        guard recognizes(command: command) else { return nil }
        let tokens = try tokenize(command)
        guard tokens.first == "docker", tokens.count > 1 else { throw NativeAgentDockerActionFailure.unsupported }
        let arguments = Array(tokens.dropFirst())
        guard let verb = arguments.first, !verb.hasPrefix("-") else { throw NativeAgentDockerActionFailure.unsupported }
        if verb == "compose" { return try parseCompose(arguments) }
        if verb == "exec" { return try parseExec(arguments) }
        if ["volume", "network", "system"].contains(verb) { return try parsePrune(arguments) }
        // Only known built-in families are admitted. No CLI plugins, contexts,
        // auth/config commands or daemon endpoint/TLS overrides can be selected.
        var operation: Operation = .direct
        var options: Set<String> = []
        var values: Set<String> = []
        var minimum = 0
        var maximum = 0
        switch verb {
        case "ps":
            operation = .readOnly
            options = ["-a", "--all", "-q", "--quiet", "-s", "--size", "--no-trunc", "-l", "--latest"]
            values = ["-f", "--filter", "--format", "-n", "--last"]
        case "images":
            operation = .readOnly; maximum = 1
            options = ["-a", "--all", "-q", "--quiet", "--digests", "--no-trunc"]
            values = ["-f", "--filter", "--format"]
        case "logs":
            operation = .readOnly; minimum = 1; maximum = 1
            options = ["--details", "-f", "--follow", "-t", "--timestamps"]
            values = ["--since", "--until", "-n", "--tail"]
        case "inspect":
            operation = .readOnly; minimum = 1; maximum = 64
            options = ["-s", "--size"]; values = ["-f", "--format", "--type"]
        case "stats":
            operation = .readOnly; maximum = 64
            options = ["-a", "--all", "--no-stream", "--no-trunc"]; values = ["--format"]
        case "port":
            operation = .readOnly; minimum = 1; maximum = 2
        case "start":
            operation = .lifecycle; minimum = 1; maximum = 64
            options = ["-a", "--attach", "-i", "--interactive"]
        case "stop", "restart":
            operation = .lifecycle; minimum = 1; maximum = 64
            values = ["-s", "--signal", "-t", "--time", "--timeout"]
        case "rm":
            operation = .lifecycle; minimum = 1; maximum = 64
            options = ["-f", "--force", "-v", "--volumes"]
        case "kill":
            operation = .lifecycle; minimum = 1; maximum = 64
            values = ["-s", "--signal"]
        case "info", "version": values = ["-f", "--format"]
        case "events": values = ["-f", "--filter", "--format", "--since", "--until"]
        case "pull":
            minimum = 1; maximum = 1; options = ["-a", "--all-tags", "-q", "--quiet"]
            values = ["--platform"]
        case "push": minimum = 1; maximum = 1
        case "tag": minimum = 2; maximum = 2
        case "rmi":
            minimum = 1; maximum = 64; options = ["-f", "--force", "--no-prune"]
        case "history":
            minimum = 1; maximum = 1; options = ["-q", "--quiet", "--no-trunc", "-H", "--human"]
            values = ["--format"]
        case "top": minimum = 1; maximum = 1
        case "diff", "wait": minimum = 1; maximum = 64
        case "run":
            minimum = 1; maximum = 1
            options = ["-d", "--detach", "--rm", "--init", "--read-only", "-t", "--tty", "-i", "--interactive"]
            values = ["--name", "-p", "--publish", "-e", "--env", "--user", "-u", "--workdir", "-w", "--memory", "-m", "--cpus", "--pids-limit", "--platform", "--restart", "--pull"]
        default: throw NativeAgentDockerActionFailure.unsupported
        }
        let parsed = try operands(Array(arguments.dropFirst()), switches: options, values: values)
        guard (minimum...maximum).contains(parsed.count), parsed.allSatisfy(validOperand) else {
            throw NativeAgentDockerActionFailure.unsupported
        }
        if verb == "run" {
            // Host inserts an ownership label before the image. No option or
            // command may follow it, nor can a caller overwrite that label.
            guard arguments.last == parsed.first else { throw NativeAgentDockerActionFailure.unsupported }
            var named = false
            for (key, value) in try optionPairs(Array(arguments.dropFirst()), switches: options, values: values) {
                if key == "--name" {
                    guard !named, validContainerName(value) else { throw NativeAgentDockerActionFailure.unsupported }
                    named = true
                }
                if key == "--env" || key == "-e" {
                    guard safeEnvironmentAssignment(value) else { throw NativeAgentDockerActionFailure.unsupported }
                }
                if key == "--publish" || key == "-p" {
                    guard validPublication(value) else { throw NativeAgentDockerActionFailure.unsupported }
                }
            }
        }
        let targets = operation == .lifecycle ? parsed : []
        if operation == .lifecycle, !targets.allSatisfy(validName) { throw NativeAgentDockerActionFailure.unsupported }
        return Request(arguments: arguments, operation: operation, containerTargets: targets, compose: nil)
    }

    private static func parsePrune(_ arguments: [String]) throws -> Request {
        guard arguments.count >= 2, arguments[1] == "prune" else {
            throw NativeAgentDockerActionFailure.unsupported
        }
        var switches: Set<String> = ["--force", "-f"]
        if arguments[0] != "network" { switches.formUnion(["--all", "-a"]) }
        if arguments[0] == "system" { switches.insert("--volumes") }
        let tail = Array(arguments.dropFirst(2))
        let parsed = try scan(tail, switches: switches, values: ["--filter"])
        guard parsed.operands.isEmpty,
              parsed.pairs.allSatisfy({ pair in
                  pair.1.utf8.count <= 256 && ["label=", "label!=", "until="].contains(where: pair.1.hasPrefix)
              }) else { throw NativeAgentDockerActionFailure.unsupported }
        // The approval sheet shows this final, noninteractive argv before the
        // daemon can delete anything. These operations are never auto-approved.
        let argv = tail.contains("--force") || tail.contains("-f") ? arguments : arguments + ["--force"]
        return Request(arguments: argv, operation: .direct, containerTargets: [], compose: nil)
    }

    private static func parseExec(_ arguments: [String]) throws -> Request {
        let switches: Set<String> = ["--detach", "-d", "--interactive", "-i"]
        let values: Set<String> = ["--user", "-u", "--workdir", "-w", "--env", "-e"]
        var index = 1
        while index < arguments.count, arguments[index].hasPrefix("-") {
            let token = arguments[index]
            let pieces = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let key = pieces[0]
            if switches.contains(key), pieces.count == 1 { index += 1; continue }
            guard values.contains(key) else { throw NativeAgentDockerActionFailure.unsupported }
            let value: String
            if pieces.count == 2 { value = pieces[1]; index += 1
            } else {
                guard index + 1 < arguments.count else { throw NativeAgentDockerActionFailure.unsupported }
                value = arguments[index + 1]; index += 2
            }
            guard !value.isEmpty, !value.hasPrefix("-") else { throw NativeAgentDockerActionFailure.unsupported }
            if key == "--env" || key == "-e" {
                let pair = value.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard safeEnvironmentAssignment(value), pair.count == 2, let name = pair.first, !name.isEmpty,
                      name.unicodeScalars.enumerated().allSatisfy({ offset, scalar in
                          scalar == "_" || (65...90).contains(scalar.value) || (97...122).contains(scalar.value)
                              || (offset > 0 && (48...57).contains(scalar.value))
                      }) else { throw NativeAgentDockerActionFailure.unsupported }
            }
        }
        guard index + 1 < arguments.count, validName(arguments[index]),
              !arguments[index + 1].hasPrefix("-") else { throw NativeAgentDockerActionFailure.unsupported }
        // Docker stops option parsing at the container operand. The suffix is
        // an executable plus its literal argv inside that container, never a
        // second round of host CLI flags or a host shell command.
        return Request(arguments: arguments, operation: .direct, containerTargets: [arguments[index]],
                       compose: nil, execTargetArgumentIndex: index)
    }

    static func validate(request: Request, projectRoot: URL, workingDirectory: URL,
                         protectedPaths: NativeAgentProtectedPaths) throws {
        try protectedPaths.validateGrantRoot(projectRoot)
        let root = NativeAgentProtectedPaths.resolveCanonicalPath(projectRoot)
        let working = NativeAgentProtectedPaths.resolveCanonicalPath(workingDirectory)
        guard isWithin(working, root: root) else { throw NativeAgentDockerActionFailure.unsafeContext }
        try protectedPaths.validateGrantRoot(working)
        try protectedPaths.validateApplicationWrite(working)
        for file in request.compose?.filePaths ?? [] {
            guard NativeWorkspaceToolLimits.validPath(file) else { throw NativeAgentDockerActionFailure.unsafeContext }
            let resolved = NativeAgentProtectedPaths.resolveCanonicalPath(working.appendingPathComponent(file))
            guard isWithin(resolved, root: root) else { throw NativeAgentDockerActionFailure.unsafeContext }
            try protectedPaths.validateUnprotectedPath(resolved)
            try protectedPaths.validateApplicationWrite(resolved)
        }
    }

    private static func parseCompose(_ arguments: [String]) throws -> Request {
        var index = 1
        var files: [String] = []
        while index < arguments.count, arguments[index].hasPrefix("-") {
            let token = arguments[index]
            if token == "-f" || token == "--file" {
                guard index + 1 < arguments.count else { throw NativeAgentDockerActionFailure.unsupported }
                files.append(arguments[index + 1]); index += 2
            } else if token.hasPrefix("--file=") {
                files.append(String(token.dropFirst(7))); index += 1
            } else { throw NativeAgentDockerActionFailure.unsupported }
        }
        guard files.count <= 4, files.allSatisfy({ !$0.hasPrefix("-") && NativeWorkspaceToolLimits.validPath($0) }), index < arguments.count else {
            throw NativeAgentDockerActionFailure.unsupported
        }
        let action = arguments[index]
        let tail = Array(arguments.dropFirst(index + 1))
        let switches: Set<String>
        let values: Set<String>
        switch action {
        case "up":
            switches = ["-d", "--detach", "--no-build", "--no-deps", "--force-recreate", "--no-recreate", "--wait"]
            values = ["--wait-timeout", "--timeout", "-t", "--pull"]
        case "down": switches = []; values = ["--timeout", "-t"]
        case "ps": switches = ["-a", "--all", "-q", "--quiet", "--no-trunc", "--services"]; values = ["--format", "--status"]
        case "logs": switches = ["-f", "--follow", "-t", "--timestamps", "--no-color", "--no-log-prefix"]; values = ["--since", "--until", "--tail"]
        default: throw NativeAgentDockerActionFailure.unsupported
        }
        let targets = try operands(tail, switches: switches, values: values)
        guard targets.count <= 64, targets.allSatisfy(validName), action != "down" || targets.isEmpty else {
            throw NativeAgentDockerActionFailure.unsupported
        }
        return Request(arguments: arguments, operation: .compose, containerTargets: [],
            compose: ComposeRequest(filePaths: files, action: action, serviceTargets: targets, arguments: [action] + tail))
    }

    /// Called only on bounded JSON emitted by an offline, filesystem-isolated
    /// Compose normalizer. This does not make parsing arbitrary YAML safe.
    /// The host must force its own project/resource names and inject ownership
    /// labels after validation, then freeze the exact normalized data.
    static func validateComposeConfiguration(_ data: Data, projectRoot: URL, workingDirectory: URL,
                                             protectedPaths: NativeAgentProtectedPaths) throws -> ComposeValidation {
        guard data.count <= 1_048_576,
              let configuration = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(configuration.keys).isSubset(of: ["name", "version", "services", "networks"]),
              let services = configuration["services"] as? [String: Any], !services.isEmpty, services.count <= 32 else {
            throw NativeAgentDockerActionFailure.unsafeContext
        }
        try rejectInterpolation(configuration, depth: 0)
        try protectedPaths.validateGrantRoot(projectRoot)
        guard isWithin(NativeAgentProtectedPaths.resolveCanonicalPath(workingDirectory),
                       root: NativeAgentProtectedPaths.resolveCanonicalPath(projectRoot)) else {
            throw NativeAgentDockerActionFailure.unsafeContext
        }
        var automaticallyApprovable = true
        let allowed: Set<String> = ["image", "command", "entrypoint", "environment", "ports", "expose", "depends_on", "networks", "restart", "init", "read_only", "user", "working_dir", "hostname", "domainname", "tty", "stdin_open", "healthcheck", "stop_grace_period", "stop_signal", "labels", "cpus", "mem_limit", "mem_reservation", "pids_limit", "tmpfs"]
        for (name, value) in services {
            guard validName(name), let service = value as? [String: Any], Set(service.keys).isSubset(of: allowed),
                  let image = service["image"] as? String, validOperand(image) else { throw NativeAgentDockerActionFailure.unsafeContext }
            if let labels = service["labels"] {
                guard let dictionary = labels as? [String: Any], dictionary.keys.allSatisfy({ !$0.lowercased().contains("fusion") && !$0.hasPrefix("com.docker.compose.") }) else {
                    throw NativeAgentDockerActionFailure.unsafeContext
                }
            }
            if let environment = service["environment"] {
                guard let dictionary = environment as? [String: Any], dictionary.values.allSatisfy({
                    guard let value = $0 as? String else { return false }
                    return safeEnvironmentValue(value)
                }) else {
                    throw NativeAgentDockerActionFailure.unsafeContext
                }
            }
            if let networks = service["networks"] {
                guard let dictionary = networks as? [String: Any], dictionary.keys.allSatisfy(validName) else { throw NativeAgentDockerActionFailure.unsafeContext }
                for value in dictionary.values where !(value is NSNull) {
                    guard let options = value as? [String: Any], Set(options.keys).isSubset(of: ["aliases"]),
                          options["aliases"] == nil || (options["aliases"] as? [String]) != nil else { throw NativeAgentDockerActionFailure.unsafeContext }
                }
            }
            if let ports = service["ports"] {
                guard let entries = ports as? [[String: Any]], entries.count <= 64 else { throw NativeAgentDockerActionFailure.unsafeContext }
                for port in entries {
                    guard Set(port.keys).isSubset(of: ["name", "target", "published", "host_ip", "protocol", "mode", "app_protocol"]),
                          let target = port["target"] as? Int, (1...65535).contains(target),
                          port["protocol"] == nil || ["tcp", "udp"].contains(port["protocol"] as? String ?? ""),
                          port["mode"] == nil || port["mode"] as? String == "ingress" else { throw NativeAgentDockerActionFailure.unsafeContext }
                    if let published = port["published"] {
                        guard let text = published as? String, let value = Int(text), (1...65535).contains(value) else { throw NativeAgentDockerActionFailure.unsafeContext }
                    }
                    if port["host_ip"] as? String != "127.0.0.1" { automaticallyApprovable = false }
                }
            }
            if let health = service["healthcheck"] {
                guard let object = health as? [String: Any], Set(object.keys).isSubset(of: ["test", "interval", "timeout", "retries", "start_period", "start_interval", "disable"]) else { throw NativeAgentDockerActionFailure.unsafeContext }
            }
            if let dependencies = service["depends_on"] {
                guard let dictionary = dependencies as? [String: Any], Set(dictionary.keys).isSubset(of: Set(services.keys)) else { throw NativeAgentDockerActionFailure.unsafeContext }
                for value in dictionary.values {
                    guard let options = value as? [String: Any], Set(options.keys).isSubset(of: ["condition", "required", "restart"]) else { throw NativeAgentDockerActionFailure.unsafeContext }
                }
            }
        }
        if let value = configuration["networks"] {
            guard let networks = value as? [String: Any], networks.count <= 32 else { throw NativeAgentDockerActionFailure.unsafeContext }
            for (name, value) in networks {
                guard validName(name), let network = value as? [String: Any],
                      Set(network.keys).isSubset(of: ["name", "driver", "internal", "attachable", "enable_ipv6", "enable_ipv4", "external"]),
                      network["driver"] == nil || network["driver"] as? String == "bridge",
                      network["external"] == nil || network["external"] as? Bool == false else { throw NativeAgentDockerActionFailure.unsafeContext }
            }
        }
        return ComposeValidation(data: data, automaticallyApprovable: automaticallyApprovable)
    }

    private static func rejectInterpolation(_ value: Any, depth: Int) throws {
        guard depth <= 24 else { throw NativeAgentDockerActionFailure.unsafeContext }
        if let string = value as? String {
            guard string.utf8.count <= 16_384, !string.contains("$"), !string.contains("\0") else { throw NativeAgentDockerActionFailure.unsafeContext }
        } else if let dictionary = value as? [String: Any] {
            for (key, child) in dictionary { try rejectInterpolation(key, depth: depth + 1); try rejectInterpolation(child, depth: depth + 1) }
        } else if let array = value as? [Any] {
            guard array.count <= 256 else { throw NativeAgentDockerActionFailure.unsafeContext }
            for child in array { try rejectInterpolation(child, depth: depth + 1) }
        }
    }

    private static func tokenize(_ command: String) throws -> [String] {
        guard command.utf8.count <= 16_384,
              command.rangeOfCharacter(from: CharacterSet(charactersIn: "\0\n\r\t`$;|&<>\\")) == nil else {
            throw NativeAgentDockerActionFailure.unsupported
        }
        var result: [String] = []
        var token = ""
        var quote: Character?
        var started = false
        for character in command {
            if let active = quote {
                if character == active { quote = nil } else { token.append(character) }
            } else if character == "\"" || character == "'" { quote = character; started = true
            } else if character == " " {
                if started { result.append(token); token = ""; started = false }
            } else { token.append(character); started = true }
        }
        guard quote == nil else { throw NativeAgentDockerActionFailure.unsupported }
        if started { result.append(token) }
        guard result.count <= 256, result.allSatisfy({ !$0.isEmpty }) else { throw NativeAgentDockerActionFailure.unsupported }
        return result
    }

    private static func operands(_ tokens: [String], switches: Set<String>, values: Set<String>) throws -> [String] {
        try scan(tokens, switches: switches, values: values).operands
    }
    private static func optionPairs(_ tokens: [String], switches: Set<String>, values: Set<String>) throws -> [(String, String)] {
        try scan(tokens, switches: switches, values: values).pairs
    }
    private static func scan(_ tokens: [String], switches: Set<String>, values: Set<String>) throws -> (operands: [String], pairs: [(String, String)]) {
        var operands: [String] = []; var pairs: [(String, String)] = []; var index = 0
        while index < tokens.count {
            let token = tokens[index]
            if !token.hasPrefix("-") { operands.append(token); index += 1; continue }
            let pieces = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let key = pieces[0]
            if switches.contains(key), pieces.count == 1 { index += 1; continue }
            guard values.contains(key) else { throw NativeAgentDockerActionFailure.unsupported }
            let value: String
            if pieces.count == 2 { value = pieces[1]; index += 1
            } else {
                guard index + 1 < tokens.count else { throw NativeAgentDockerActionFailure.unsupported }
                value = tokens[index + 1]; index += 2
            }
            guard !value.isEmpty, !value.hasPrefix("-") else { throw NativeAgentDockerActionFailure.unsupported }
            pairs.append((key, value))
        }
        return (operands, pairs)
    }

    private static func validName(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && value.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || "_.-".unicodeScalars.contains($0)
        } && !value.hasPrefix("-")
    }
    static func validContainerName(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...128).contains(bytes.count),
              let first = bytes.first, (48...57).contains(first) || (65...90).contains(first) || (97...122).contains(first) else { return false }
        return bytes.dropFirst().allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                || byte == 95 || byte == 46 || byte == 45
        }
    }
    /// Docker's secrets engine can resolve special environment references (and
    /// empty values) against host credential stores. Scrubbing CLI HOME alone
    /// does not make these literal values safe to forward to the daemon.
    static func safeEnvironmentAssignment(_ assignment: String) -> Bool {
        let pair = assignment.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        return pair.count == 2 && !pair[0].isEmpty && safeEnvironmentValue(String(pair[1]))
    }

    private static func safeEnvironmentValue(_ value: String) -> Bool {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !normalized.isEmpty && !normalized.contains("se://") && !normalized.contains("op://")
    }
    private static func validOperand(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && !value.hasPrefix("-") && !value.contains(" ")
            && value.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "_.-/:@".unicodeScalars.contains($0) }
    }
    private static func validPublication(_ value: String) -> Bool {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 2, parts.count == 1 || ["tcp", "udp"].contains(String(parts[1])) else { return false }
        let ports = parts[0].split(separator: ":", omittingEmptySubsequences: false)
        guard ports.count == 2 || ports.count == 3 else { return false }
        if ports.count == 3, ports[0] != "127.0.0.1", ports[0] != "0.0.0.0" { return false }
        return ports.suffix(2).allSatisfy { text in
            guard text.allSatisfy(\.isNumber), let port = Int(text) else { return false }; return (1...65535).contains(port)
        }
    }
    private static func isWithin(_ candidate: URL, root: URL) -> Bool {
        candidate.path == root.path || candidate.path.hasPrefix(root.path + "/")
    }
}

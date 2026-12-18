import Darwin
import Foundation
import FusionCore
import Observation

enum NativeExtensionsError: Error, LocalizedError {
    case unavailable, changed, invalid, capacity, disabled
    var errorDescription: String? {
        switch self {
        case .unavailable: "The private Extensions library is unavailable."
        case .changed: "Extensions changed. Reopen the editor and try again."
        case .invalid: "Review the extension’s settings and try again."
        case .capacity: "This project exceeds the extension tool or context limits."
        case .disabled: "This runbook is no longer enabled for the chat’s project."
        }
    }
}

struct NativeExtensionsCatalog: Codable, Equatable, Sendable {
    let version: Int
    let owner: LocalProfileID
    var revision: UInt64
    var servers: [NativeMCPServer]
    var skills: [NativeExtensionSkill]
    var runbooks: [NativeExtensionRunbook]

    init(owner: LocalProfileID) {
        version = 1; self.owner = owner; revision = 0
        servers = []; skills = []; runbooks = []
    }

    func validate() throws {
        guard version == 1, servers.count <= 8,
              Set(servers.map(\.id)).count == servers.count,
              Set(servers.map(\.name)).count == servers.count,
              Set(skills.map(\.id)).count == skills.count,
              Set(runbooks.map(\.id)).count == runbooks.count
        else { throw NativeExtensionsError.invalid }
        for server in servers { try NativeMCPValidation.validate(server) }
        for skill in skills {
            guard try NativeExtensionValidation.normalizedSkill(skill, in: skills) == skill else { throw NativeExtensionsError.invalid }
        }
        for runbook in runbooks {
            guard try NativeExtensionValidation.normalizedRunbook(runbook, in: runbooks) == runbook else { throw NativeExtensionsError.invalid }
        }
    }
}

private actor NativeExtensionsDisk {
    private let root: URL
    private let owner: LocalProfileID
    private typealias IO = NativeChatFolderIO

    init(root: URL, owner: LocalProfileID) { self.root = root; self.owner = owner }

    func load() throws -> NativeExtensionsCatalog { try coordinated { _, catalog in catalog } }

    func write(_ next: NativeExtensionsCatalog, replacing prior: NativeExtensionsCatalog) throws {
        try next.validate()
        guard next.owner == owner, prior.revision < UInt64.max, next.revision == prior.revision + 1
        else { throw NativeExtensionsError.invalid }
        try coordinated { directory, current in
            guard current == prior else { throw NativeExtensionsError.changed }
            let data = try JSONEncoder().encode(next)
            guard data.count <= 8_388_608 else { throw NativeExtensionsError.capacity }
            try IO.atomic(directory, name: "extensions.json", data: data)
        }
    }

    private func coordinated<Value>(_ body: (Int32, NativeExtensionsCatalog) throws -> Value) throws -> Value {
        let parent = try IO.parent(root)
        defer { close(parent) }
        let directory = try IO.directory(parent, "extensions", create: true)
        defer { close(directory) }
        let lock = try IO.file(directory, ".lock", create: true)
        defer { close(lock) }
        try IO.lock(lock)
        defer { _ = flock(lock, LOCK_UN) }
        try IO.matches(lock, directory, ".lock")
        let result = try body(directory, read(directory))
        try IO.matches(lock, directory, ".lock")
        return result
    }

    private func read(_ directory: Int32) throws -> NativeExtensionsCatalog {
        var status = stat()
        if fstatat(directory, "extensions.json", &status, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw IO.fail() }
            return .init(owner: owner)
        }
        let file = try IO.file(directory, "extensions.json")
        defer { close(file) }
        let size = try IO.info(file).st_size
        guard size > 0, size <= 8_388_608 else { throw NativeExtensionsError.invalid }
        let data = try IO.read(file, offset: 0, count: Int(size))
        try StrictLocalJSONDocument.validate(data)
        let result = try JSONDecoder().decode(NativeExtensionsCatalog.self, from: data)
        guard result.owner == owner else { throw NativeExtensionsError.invalid }
        try result.validate()
        return result
    }
}

@MainActor @Observable final class NativeExtensionsStore {
    private(set) var catalog: NativeExtensionsCatalog
    private(set) var isReady = false
    private(set) var isSaving = false
    private(set) var errorMessage: String?
    @ObservationIgnored private let disk: NativeExtensionsDisk
    @ObservationIgnored private let mcp: NativeMCPClient
    @ObservationIgnored private let credentials: any NativeMCPCredentialVault

    init(root: URL, owner: LocalProfileID, client: NativeMCPClient = .init(),
         credentials: any NativeMCPCredentialVault = KeychainNativeMCPCredentialVault()) {
        catalog = .init(owner: owner)
        disk = .init(root: root, owner: owner)
        mcp = client; self.credentials = credentials
    }

    func load() async {
        guard !isSaving else { return }
        do { catalog = try await disk.load(); isReady = true; errorMessage = nil }
        catch { isReady = false; errorMessage = NativeExtensionsError.unavailable.localizedDescription }
    }

    private func update(_ mutation: (inout NativeExtensionsCatalog) throws -> Void) async throws {
        guard isReady, !isSaving, catalog.revision < UInt64.max else { throw NativeExtensionsError.unavailable }
        isSaving = true
        defer { isSaving = false }
        var next = catalog
        try mutation(&next)
        next.revision += 1
        try await disk.write(next, replacing: catalog)
        catalog = next
    }

    private static func upsert<Item: Identifiable>(_ item: Item, in items: inout [Item]) {
        if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = item }
        else { items.append(item) }
    }

    func save(_ skill: NativeExtensionSkill) async throws {
        try await update { next in
            Self.upsert(try NativeExtensionValidation.normalizedSkill(skill, in: next.skills), in: &next.skills)
        }
    }

    func save(_ runbook: NativeExtensionRunbook) async throws {
        try await update { next in
            Self.upsert(try NativeExtensionValidation.normalizedRunbook(runbook, in: next.runbooks), in: &next.runbooks)
        }
    }

    enum Deletion: Equatable {
        case server(NativeMCPServer), skill(NativeExtensionSkill), runbook(NativeExtensionRunbook)

        var name: String {
            switch self {
            case .server(let value): value.name
            case .skill(let value): value.name
            case .runbook(let value): value.name
            }
        }
    }

    func delete(_ reviewed: Deletion) async throws {
        try await update { next in
            switch reviewed {
            case .server(let server):
                guard next.servers.contains(server) else { throw NativeExtensionsError.changed }
                next.servers.removeAll { $0.id == server.id }
            case .skill(let skill):
                guard next.skills.contains(skill) else { throw NativeExtensionsError.changed }
                next.skills.removeAll { $0.id == skill.id }
            case .runbook(let runbook):
                guard next.runbooks.contains(runbook) else { throw NativeExtensionsError.changed }
                next.runbooks.removeAll { $0.id == runbook.id }
            }
        }
        if case .server(let server) = reviewed, server.hasCredential { try await credentials.save(nil, for: server) }
    }

    func save(_ proposed: NativeMCPServer, replacing original: NativeMCPServer?, secret: String?) async throws {
        guard isReady, !isSaving else { throw NativeExtensionsError.unavailable }
        guard catalog.servers.first(where: { $0.id == proposed.id }) == original else { throw NativeExtensionsError.changed }
        var next = proposed
        let sameTarget = original?.url == next.url && original?.authType == next.authType && original?.headerName == next.headerName
        if !sameTarget {
            next.discoveredTools = []
            next.allowedToolNames = []
        }
        next.hasCredential = next.authType != .none && (secret != nil || (sameTarget && original?.hasCredential == true))
        next.credentialRevision = next.hasCredential
            ? (secret == nil ? original?.credentialRevision : UUID()) : nil
        if let secret, [next.url, next.name, next.description, next.headerName ?? ""].contains(where: { $0.contains(secret) }) {
            throw NativeMCPError.invalidCredential
        }
        try NativeMCPValidation.validate(next)
        guard next.authType == .none || next.hasCredential else { throw NativeMCPError.invalidCredential }
        guard catalog.servers.allSatisfy({ $0.id == next.id || $0.name != next.name }) else {
            throw NativeMCPError.duplicateName
        }
        guard original != nil || catalog.servers.count < NativeMCPValidation.serverLimit else {
            throw NativeMCPError.serverLimit
        }

        isSaving = true
        defer { isSaving = false }
        var updated = catalog
        Self.upsert(next, in: &updated.servers)
        guard updated.revision < UInt64.max else { throw NativeExtensionsError.capacity }
        updated.revision += 1
        try updated.validate()
        if let secret, next.hasCredential { try await credentials.save(secret, for: next) }
        do {
            try await disk.write(updated, replacing: catalog)
            catalog = updated
        } catch {
            if secret != nil, next.hasCredential { try? await credentials.save(nil, for: next) }
            throw error
        }
        if let original, original.hasCredential && original.credentialRevision != next.credentialRevision {
            try await credentials.save(nil, for: original)
        }
    }

    func discover(_ server: NativeMCPServer) async throws {
        guard isReady, catalog.servers.contains(server) else { throw NativeExtensionsError.changed }
        let secret = try await credentials.load(for: server)
        guard catalog.servers.contains(server) else { throw NativeExtensionsError.changed }
        let tools = try await mcp.discover(server: server, credential: secret)
        try await editServer(server) { $0 = try NativeMCPValidation.merging(tools, into: $0) }
    }

    func editServer(_ original: NativeMCPServer, _ mutation: (inout NativeMCPServer) throws -> Void) async throws {
        try await update { next in
            guard let index = next.servers.firstIndex(of: original) else { throw NativeExtensionsError.changed }
            try mutation(&next.servers[index])
        }
    }

    /// A disconnected/live extension set cannot be priced as an empty list.
    func composerToolSetIsDynamic(for project: NativeChatProjectReference?) -> Bool {
        guard let project else { return false }
        guard isReady else { return true }
        return catalog.servers.contains { server in
            server.enabledWorkspaceKeys.contains(project.key) &&
            server.discoveredTools.contains { $0.available && server.allowedToolNames.contains($0.name) }
        }
    }

    func runbooks(for project: NativeChatProjectReference?) -> [NativeExtensionRunbook] {
        guard isReady, let project else { return [] }
        return catalog.runbooks.filter { $0.enabledProjectKeys.contains(project.key) }
    }

    func compile(_ reviewed: NativeExtensionRunbook, project: NativeChatProjectReference, objective: String) throws -> String {
        guard runbooks(for: project).contains(reviewed) else { throw NativeExtensionsError.disabled }
        return try NativeExtensionValidation.compiledPrompt(for: reviewed, workspaceLabel: project.displayName, objective: objective)
    }

    func binding(project: NativeChatProjectReference?, provider: NativeLocalProviderKind, allowsTools: Bool,
                 approvalMode: NativeAgentApprovalMode? = nil,
                 library: NativeChatLibraryService? = nil, owner: NativeChatRunOwner? = nil,
                 observeStandaloneOutcome: (@MainActor @Sendable (NativeExtensionToolCall, NativeChatToolOutcome?) -> Void)? = nil,
                 approve: @escaping @MainActor @Sendable (NativeExtensionReview) async -> Bool = { _ in false },
                 isCurrent: @escaping @MainActor @Sendable () -> Bool) throws -> NativeExtensionRunBinding? {
        guard isReady, let project, !provider.isSubscription else { return nil }
        let revision = catalog.revision
        let skills = catalog.skills.filter { $0.enabledProjectKeys.contains(project.key) }.map {
            NativeExtensionConfiguration.Skill(id: $0.id, name: $0.name, description: $0.description, instructions: $0.instructions)
        }
        let servers = allowsTools ? catalog.servers.filter { $0.enabledWorkspaceKeys.contains(project.key) } : []
        let tools = try servers.flatMap { server in
            try server.discoveredTools.filter { $0.available && server.allowedToolNames.contains($0.name) }.map { tool in
                try NativeExtensionConfiguration.Tool(serverId: server.id, serverName: server.name,
                    toolName: tool.name, description: tool.description,
                    inputSchema: JSONDecoder().decode([String: NativeExtensionJSON].self, from: tool.inputSchema))
            }
        }
        guard tools.count <= 32 else { throw NativeExtensionsError.capacity }
        guard !skills.isEmpty || !tools.isEmpty else { return nil }
        let configuration = NativeExtensionConfiguration(grantId: UUID(), skills: skills, tools: tools)
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            self?.catalog.revision == revision && isCurrent()
        }
        return NativeExtensionRunBinding(configuration: configuration, execute: { [weak self] call in
            guard let self else { return Self.unavailable }
            return await self.execute(call, configuration: configuration, servers: servers, current: current,
                                      approvalMode: approvalMode, library: library, owner: owner,
                                      observeStandaloneOutcome: observeStandaloneOutcome, approve: approve)
        }, recordDelivery: { callID in
            if let library, let owner {
                _ = try? await library.resolveToolDelivery(owner: owner, callID: callID, delivery: .delivered)
            }
        }, isCurrent: current)
    }

    private nonisolated static var unavailable: NativeWorkspaceToolResult {
        .init(success: false, output: "Extension tool unavailable.")
    }

    private func execute(_ call: NativeExtensionToolCall, configuration: NativeExtensionConfiguration,
                         servers: [NativeMCPServer], current: @escaping @MainActor @Sendable () -> Bool,
                         approvalMode: NativeAgentApprovalMode?, library: NativeChatLibraryService?, owner: NativeChatRunOwner?,
                         observeStandaloneOutcome: (@MainActor @Sendable (NativeExtensionToolCall, NativeChatToolOutcome?) -> Void)?,
                         approve: @MainActor @Sendable (NativeExtensionReview) async -> Bool) async -> NativeWorkspaceToolResult {
        guard current(), !Task.isCancelled, call.grantID == configuration.grantId, call.arguments.count <= 16_384,
              configuration.tools.contains(where: { $0.serverId == call.serverID && $0.toolName == call.toolName }),
              let server = servers.first(where: { $0.id == call.serverID }),
              let tool = server.discoveredTools.first(where: { $0.name == call.toolName && $0.available })
        else { return Self.unavailable }
        if let library, let owner {
            do {
                let record = try await library.beginToolCall(owner: owner, callID: call.callID, toolName: call.toolName,
                                                            relativePath: "MCP · " + server.name)
                guard record.outcome == nil else { return Self.unavailable }
            } catch { return Self.unavailable }
        }
        var result = Self.unavailable
        let approved: Bool
        switch NativeExtensionApprovalPolicy.decision(for: tool, mode: approvalMode) {
        case .automatic:
            approved = true
        case .review(let reason):
            approved = await approve(.init(server: server.name, tool: call.toolName, destination: server.url,
                arguments: String(decoding: call.arguments, as: UTF8.self), reason: reason))
        }
        if approved && current() && !Task.isCancelled {
            do {
                let credential = try await credentials.load(for: server)
                if current(), !Task.isCancelled, !server.hasCredential || credential != nil {
                    observeStandaloneOutcome?(call, nil)
                    let output = try await mcp.call(server: server, toolName: call.toolName, arguments: call.arguments,
                        credential: credential, canDispatch: { await current() && !Task.isCancelled })
                    if current(), !Task.isCancelled { result = .init(success: true, output: output) }
                }
            } catch { }
        }
        if let library, let owner {
            do {
                let outcome = try NativeChatToolOutcome(status: result.success ? .completed : approved ? .failed : .denied,
                    observedAtMilliseconds: NativeChatMessageRecord.milliseconds(Date()),
                    detail: result.success ? "MCP tool completed." : "MCP tool unavailable.")
                _ = try await library.recordToolOutcome(owner: owner, callID: call.callID, outcome: outcome)
            } catch { return Self.unavailable }
        } else if let observeStandaloneOutcome, current(),
                  let observedAt = try? NativeChatMessageRecord.milliseconds(Date()),
                  let outcome = try? NativeChatToolOutcome(status: result.success ? .completed : approved ? .failed : .denied,
                      observedAtMilliseconds: observedAt,
                      detail: result.success ? "MCP tool completed." : "MCP tool unavailable.") {
            observeStandaloneOutcome(call, outcome)
        }
        return current() ? result : Self.unavailable
    }
}

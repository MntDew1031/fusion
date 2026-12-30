import Darwin
import Foundation
import FusionCore
import Observation

enum NativeExtensionsError: Error, LocalizedError {
    case unavailable, changed, skillsChanged, invalid, capacity, disabled, differentProfile, newerSkills
    var errorDescription: String? {
        switch self {
        case .unavailable: "The private Extensions library is unavailable."
        case .changed: "Extensions changed. Reopen the editor and try again."
        case .skillsChanged: "This skill changed in the meantime. Close the editor and open it again."
        case .invalid: "Review the extension’s settings and try again."
        case .capacity: "This project exceeds the extension tool or context limits."
        case .disabled: "This runbook is no longer enabled for the chat’s project."
        case .differentProfile: "The file belongs to another local profile."
        case .newerSkills: "A newer version of Fusion saved this skills file. Update Fusion to open it."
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

private struct NativeSkillsUnreadable: Error {}
private struct NativeSkillsHeader: Decodable { let version: Int; let owner: LocalProfileID }

private actor NativeExtensionsDisk {
    private static let skillsFile = "skills.json"
    private static let keptPrefix = "skills-unreadable-"
    static let movedPrefix = "skills-from-another-profile-"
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

    /// The first call copies the skills out of extensions.json and records that by creating skills.json.
    /// An unreadable skills.json is kept under another name. A kept file without a skills.json means that
    /// Fusion stopped in between, so that is a recovery too and never a first copy.
    func loadSkills() throws -> NativeSkillCatalog {
        try locked { directory in
            var kept: String?, isUnreadable = false
            do {
                if let saved = try readSkills(directory, allowingMovedProfile: true) {
                    if saved.owner == owner { return saved }
                    let name = try keepSkillsFile(directory, prefix: Self.movedPrefix)
                    return try offerMovedSkills(saved, from: name, in: directory)
                }
                kept = try newestKeptFile(directory)
            } catch is NativeSkillsUnreadable { isUnreadable = true }
            if let kept, kept.hasPrefix(Self.movedPrefix),
               let moved = try readSkillsSnapshot(directory, name: kept, allowingMovedProfile: true) {
                if moved.catalog.owner == owner {
                    // The exclusive move completed, but Fusion stopped before publishing the
                    // canonical file. Keep the original and restore its validated bytes exactly.
                    try restoreSkills(moved.data, in: directory)
                    return moved.catalog
                }
                return try offerMovedSkills(moved.catalog, from: kept, in: directory)
            }
            // Read first: if this fails too, nothing has moved.
            let old: [NativeExtensionSkill]
            do { old = try read(directory).skills }
            catch NativeExtensionsError.differentProfile {
                // A foreign combined catalog still belongs to its owner. New Skills are
                // independent of the legacy MCP and runbook catalog.
                old = []
            }
            if isUnreadable { kept = try keepSkillsFile(directory, prefix: Self.keptPrefix) }
            let catalog = kept.map { NativeSkillCatalog(owner: owner, recovering: old, from: $0) }
                ?? NativeSkillCatalog(owner: owner, copying: old)
            try writeSkills(catalog, in: directory)
            return catalog
        }
    }

    private func keepSkillsFile(_ directory: Int32, prefix: String) throws -> String {
        let name = "\(prefix)\(UUID().uuidString).json"
        guard renameatx_np(directory, Self.skillsFile, directory, name, UInt32(RENAME_EXCL)) == 0 else {
            throw IO.fail()
        }
        try IO.sync(directory)
        return name
    }

    private func offerMovedSkills(_ original: NativeSkillCatalog, from name: String,
                                  in directory: Int32) throws -> NativeSkillCatalog {
        guard original.owner != owner else { throw NativeExtensionsError.invalid }
        let catalog = NativeSkillCatalog(owner: owner, offeringMovedSkills: original.skills, from: name)
        try writeSkills(catalog, in: directory)
        return catalog
    }

    private func newestKeptFile(_ directory: Int32) throws -> String? {
        let copy = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { throw IO.fail() }
        guard let stream = fdopendir(copy) else { close(copy); throw IO.fail() }
        defer { closedir(stream) }
        var newest: (name: String, changed: timespec)?
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw IO.fail() }
                return newest?.name
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            var status = stat()
            guard name.hasPrefix(Self.keptPrefix) || name.hasPrefix(Self.movedPrefix),
                  fstatat(directory, name, &status, AT_SYMLINK_NOFOLLOW) == 0,
                  status.st_mode & S_IFMT == S_IFREG else { continue }
            let changed = status.st_ctimespec
            if let previous = newest?.changed,
               changed.tv_sec < previous.tv_sec ||
                (changed.tv_sec == previous.tv_sec && changed.tv_nsec < previous.tv_nsec) {
                continue
            }
            newest = (name, changed)
        }
    }

    /// `deleted` also leaves extensions.json, so an older Fusion does not bring the skill back.
    /// That file goes first: if Fusion stops in between, the skill is still there to delete again.
    func write(_ next: NativeSkillCatalog, replacing prior: NativeSkillCatalog, deleted: UUID? = nil) throws -> NativeExtensionsCatalog? {
        try next.validate()
        guard next.owner == owner, prior.revision < UInt64.max, next.revision == prior.revision + 1 else { throw NativeExtensionsError.invalid }
        return try locked { directory in
            guard try readSkills(directory) == prior else { throw NativeExtensionsError.skillsChanged }
            var changed: NativeExtensionsCatalog?
            if let deleted {
                do {
                    var old = try read(directory)
                    if old.skills.contains(where: { $0.id == deleted }) {
                        guard old.revision < UInt64.max else { throw NativeExtensionsError.capacity }
                        old.skills.removeAll { $0.id == deleted }
                        old.revision += 1
                        try IO.atomic(directory, name: "extensions.json", data: JSONEncoder().encode(old))
                        changed = old
                    }
                } catch NativeExtensionsError.differentProfile {
                    // Deleting an offered skill never edits the prior profile.
                }
            }
            try writeSkills(next, in: directory)
            return changed
        }
    }

    private func writeSkills(_ catalog: NativeSkillCatalog, in directory: Int32) throws {
        let data = try JSONEncoder().encode(catalog)
        guard data.count <= 8_388_608 else { throw NativeExtensionsError.capacity }
        try IO.atomic(directory, name: Self.skillsFile, data: data)
    }

    private func restoreSkills(_ data: Data, in directory: Int32) throws {
        let temp = ".skills-restore-\(UUID().uuidString).tmp"
        let fd = openat(directory, temp, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw IO.fail() }
        var published = false
        defer {
            if !published, (try? IO.matches(fd, directory, temp)) != nil { _ = unlinkat(directory, temp, 0) }
            close(fd)
        }
        guard fchmod(fd, 0o600) == 0 else { throw IO.fail() }
        _ = try IO.info(fd)
        try IO.write(fd, data, offset: 0)
        try IO.durableFile(fd)
        try IO.matches(fd, directory, temp)
        guard renameatx_np(directory, temp, directory, Self.skillsFile, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw NativeExtensionsError.skillsChanged }
            throw IO.fail()
        }
        published = true
        try IO.sync(directory)
    }

    private func readSkills(_ directory: Int32, name: String = NativeExtensionsDisk.skillsFile,
                            allowingMovedProfile: Bool = false) throws -> NativeSkillCatalog? {
        try readSkillsSnapshot(directory, name: name, allowingMovedProfile: allowingMovedProfile)?.catalog
    }

    private func readSkillsSnapshot(_ directory: Int32, name: String = NativeExtensionsDisk.skillsFile,
                                    allowingMovedProfile: Bool = false) throws -> (catalog: NativeSkillCatalog, data: Data)? {
        var status = stat()
        if fstatat(directory, name, &status, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw IO.fail() }
            return nil
        }
        let file = try IO.file(directory, name)
        defer { close(file) }
        let size = try IO.info(file).st_size
        guard size > 0, size <= 8_388_608 else { throw NativeSkillsUnreadable() }
        let data = try IO.read(file, offset: 0, count: Int(size))
        try IO.matches(file, directory, name)
        // A file from a newer Fusion is left alone.
        if let header = try? JSONDecoder().decode(NativeSkillsHeader.self, from: data) {
            if header.version > NativeSkillCatalog.currentVersion { throw NativeExtensionsError.newerSkills }
            if header.owner != owner, !allowingMovedProfile || header.version != NativeSkillCatalog.currentVersion {
                throw NativeExtensionsError.differentProfile
            }
        }
        do {
            try StrictLocalJSONDocument.validate(data)
            let result = try JSONDecoder().decode(NativeSkillCatalog.self, from: data)
            guard result.version == NativeSkillCatalog.currentVersion else { throw NativeSkillsUnreadable() }
            try result.validate()
            return (result, data)
        } catch { throw NativeSkillsUnreadable() }
    }

    private func coordinated<Value>(_ body: (Int32, NativeExtensionsCatalog) throws -> Value) throws -> Value {
        try locked { try body($0, read($0)) }
    }

    private func locked<Value>(_ body: (Int32) throws -> Value) throws -> Value {
        let parent = try IO.parent(root)
        defer { close(parent) }
        let directory = try IO.directory(parent, "extensions", create: true)
        defer { close(directory) }
        let lock = try IO.file(directory, ".lock", create: true)
        defer { close(lock) }
        try IO.lock(lock)
        defer { _ = flock(lock, LOCK_UN) }
        try IO.matches(lock, directory, ".lock")
        let result = try body(directory)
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
        guard result.owner == owner else { throw NativeExtensionsError.differentProfile }
        try result.validate()
        return result
    }
}

@MainActor @Observable final class NativeExtensionsStore {
    private(set) var catalog: NativeExtensionsCatalog
    /// Skills live in their own file. `catalog.skills` only holds what older Fusion builds see.
    private(set) var skillCatalog: NativeSkillCatalog
    private(set) var skillsAreReady = false
    private(set) var creatorDraftRevision = UUID()
    var skillsMessage: String?
    private(set) var isReady = false
    private(set) var isSaving = false
    private(set) var errorMessage: String?
    @ObservationIgnored private let disk: NativeExtensionsDisk
    @ObservationIgnored private let mcp: NativeMCPClient
    @ObservationIgnored private let credentials: any NativeMCPCredentialVault

    init(root: URL, owner: LocalProfileID, client: NativeMCPClient = .init(),
         credentials: any NativeMCPCredentialVault = KeychainNativeMCPCredentialVault()) {
        catalog = .init(owner: owner)
        skillCatalog = .init(owner: owner)
        disk = .init(root: root, owner: owner)
        mcp = client; self.credentials = credentials
    }

    func load() async {
        guard !isSaving else { return }
        creatorDraftRevision = UUID()
        do { catalog = try await disk.load(); isReady = true; errorMessage = nil }
        catch { isReady = false; errorMessage = NativeExtensionsError.unavailable.localizedDescription }
        do {
            skillCatalog = try await disk.loadSkills(); skillsAreReady = true
            skillsMessage = skillCatalog.recoveredFrom.map { file in
                if file.hasPrefix(NativeExtensionsDisk.movedPrefix) {
                    return "Your skills file from another profile was kept as \(file) in Fusion’s Extensions folder. "
                        + (skillCatalog.skills.isEmpty ? "There were no skills in that file."
                           : "Those skills are available, turned off. Review each one before turning it on.")
                        + " \(NativeSkill.creatorName) is turned off too."
                }
                return "Your skills file could not be read. It was kept as \(file) in Fusion's Extensions folder. "
                    + (skillCatalog.skills.isEmpty ? "There were no older skills to bring back."
                        : "Older copies of your skills are back, turned off. Check each one before you turn it on.")
                    + " \(NativeSkill.creatorName) is turned off too."
            }
        } catch NativeExtensionsError.newerSkills {
            skillsAreReady = false
            skillsMessage = NativeExtensionsError.newerSkills.localizedDescription
        } catch {
            skillsAreReady = false
            skillsMessage = "Your skills could not be opened. Nothing was changed. Restart Fusion to try again."
        }
    }

    /// Changes whenever something a run was given may have changed.
    var revisions: [UInt64] { [catalog.revision, skillCatalog.revision] }

    /// The user's own skills.
    var skills: [NativeSkill] { skillCatalog.skills }
    var creator: NativeSkill { .creator(isOn: skillCatalog.creatorIsOff != true) }
    /// The user's own skills and the built-in one, in name order.
    var allSkills: [NativeSkill] { (skills + [creator]).sorted { $0.name < $1.name } }

    func setCreator(isOn: Bool) async throws { try await updateSkills { $0.creatorIsOff = isOn ? nil : true } }

    /// `original` is the skill as the editor opened it, or nil for a new one.
    @discardableResult func save(_ skill: NativeSkill, replacing original: NativeSkill?) async throws -> NativeSkill {
        guard skillCatalog.skills.first(where: { $0.id == skill.id }) == original else { throw NativeExtensionsError.skillsChanged }
        var saved = skill
        try await updateSkills { saved = try $0.save(skill) }
        return saved
    }

    func delete(_ skill: NativeSkill) async throws {
        guard skillCatalog.skills.contains(skill) else { throw NativeExtensionsError.skillsChanged }
        try await updateSkills(deleting: skill.id) { $0.remove(skill.id) }
    }

    /// The notice about a recovery comes back after a restart until it is dismissed here.
    func dismissSkillsMessage() async {
        skillsMessage = nil
        guard skillCatalog.recoveredFrom != nil else { return }
        try? await updateSkills { $0.recoveredFrom = nil }
    }

    func duplicate(_ skill: NativeSkill) async throws -> NativeSkill {
        let copy = NativeSkill(name: skillCatalog.copyName(of: skill.name), description: skill.description,
                               instructions: skill.instructions, isOn: skill.isOn, source: skill.source)
        return try await save(copy, replacing: nil)
    }

    private func updateSkills(deleting id: UUID? = nil, _ change: (inout NativeSkillCatalog) throws -> Void) async throws {
        guard skillsAreReady, !isSaving, skillCatalog.revision < UInt64.max else { throw NativeExtensionsError.unavailable }
        isSaving = true
        defer { isSaving = false }
        var next = skillCatalog
        try change(&next)
        next.revision += 1
        if let changed = try await disk.write(next, replacing: skillCatalog, deleted: id) { catalog = changed }
        if next.creatorIsOff != skillCatalog.creatorIsOff { creatorDraftRevision = UUID() }
        skillCatalog = next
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

    func save(_ runbook: NativeExtensionRunbook) async throws {
        try await update { next in
            Self.upsert(try NativeExtensionValidation.normalizedRunbook(runbook, in: next.runbooks), in: &next.runbooks)
        }
    }

    enum Deletion: Equatable {
        case server(NativeMCPServer), runbook(NativeExtensionRunbook)

        var name: String {
            switch self {
            case .server(let value): value.name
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

    /// Skills a message can start with, in name order.
    var pickableSkills: [NativeSkill] { skillsAreReady ? allSkills.filter(\.isOn) : [] }

    func pickable(_ pick: NativeSkillPick) -> NativeSkill? { pickableSkills.first { $0.id == pick.id } }

    func binding(project: NativeChatProjectReference?, provider: NativeLocalProviderKind, allowsTools: Bool,
                 approvalMode: NativeAgentApprovalMode? = nil, picked: [NativeSentSkill] = [], skillRoom: Int? = nil,
                 library: NativeChatLibraryService? = nil, owner: NativeChatRunOwner? = nil,
                 observeStandaloneOutcome: (@MainActor @Sendable (NativeExtensionToolCall, NativeChatToolOutcome?) -> Void)? = nil,
                 approve: @escaping @MainActor @Sendable (NativeExtensionReview) async -> Bool = { _ in false },
                 isCurrent: @escaping @MainActor @Sendable () -> Bool) throws -> NativeExtensionRunBinding? {
        guard !provider.isSubscription else { return nil }
        let revision = revisions
        let skills = skillCatalog.skills.filter { skill in
            skill.applies(.always, toProject: project?.key) && !picked.contains { $0.id == skill.id }
        }.map {
            NativeExtensionConfiguration.Skill(id: $0.id, name: $0.name, description: $0.description, instructions: $0.instructions)
        } + picked.map {
            NativeExtensionConfiguration.Skill(id: $0.id, name: $0.name, description: $0.description,
                                               instructions: $0.instructions, picked: true)
        }
        // Read now, so a skill the model loads later is the one that was offered.
        let loadable = allowsTools ? skillCatalog.skills.filter { skill in
            skill.applies(.helpful, toProject: project?.key) && !picked.contains { $0.id == skill.id }
        } : []
        let room = skillRoom.map(SkillRoom.init)
        let servers = allowsTools && isReady ? catalog.servers.filter { server in
            project.map { server.enabledWorkspaceKeys.contains($0.key) } ?? false
        } : []
        let tools = try servers.flatMap { server in
            try server.discoveredTools.filter { $0.available && server.allowedToolNames.contains($0.name) }.map { tool in
                try NativeExtensionConfiguration.Tool(serverId: server.id, serverName: server.name,
                    toolName: tool.name, description: tool.description,
                    inputSchema: JSONDecoder().decode([String: NativeExtensionJSON].self, from: tool.inputSchema))
            }
        }
        guard tools.count <= 32 else { throw NativeExtensionsError.capacity }
        guard !skills.isEmpty || !tools.isEmpty || !loadable.isEmpty else { return nil }
        let configuration = NativeExtensionConfiguration(grantId: UUID(), skills: skills, tools: tools,
            loadable: loadable.isEmpty ? nil : loadable.map { .init(id: $0.id, name: $0.name, description: $0.description) })
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            self?.revisions == revision && isCurrent()
        }
        return NativeExtensionRunBinding(configuration: configuration, execute: { [weak self] call in
            guard let self else { return Self.unavailable }
            if let name = NativeSkillUse.requestedName(call) {
                guard call.grantID == configuration.grantId, let skill = loadable.first(where: { $0.name == name }) else { return Self.unavailable }
                return await self.load(skill, call: call, room: room, current: current, library: library, owner: owner,
                                       observeStandaloneOutcome: observeStandaloneOutcome)
            }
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

    /// Bytes left for skills that a model loads during one reply.
    @MainActor private final class SkillRoom {
        var bytes: Int
        init(_ bytes: Int) { self.bytes = bytes }
    }

    /// Gives the model the text of one skill. It needs no approval: it reads only what the user offered the model,
    /// and nothing in the text changes what the chat may do.
    private func load(_ skill: NativeSkill, call: NativeExtensionToolCall, room: SkillRoom?,
                      current: @MainActor @Sendable () -> Bool, library: NativeChatLibraryService?, owner: NativeChatRunOwner?,
                      observeStandaloneOutcome: (@MainActor @Sendable (NativeExtensionToolCall, NativeChatToolOutcome?) -> Void)?)
        async -> NativeWorkspaceToolResult {
        guard current(), !Task.isCancelled else { return Self.unavailable }
        let size = skill.instructions.utf8.count
        let fits = NativeSkillLoadLimits.fits(skill.instructions) && size <= room?.bytes ?? .max
        let result = NativeWorkspaceToolResult(success: fits, output: fits ? skill.instructions
            : "The skill \(skill.name) is too long for this model. Go on without it, and tell the user that it did not fit.")
        do {
            let outcome = try NativeChatToolOutcome(status: fits ? .completed : .failed,
                observedAtMilliseconds: NativeChatMessageRecord.milliseconds(Date()),
                detail: fits ? "Loaded for this reply." : "Too long for this model.")
            if let library, let owner {
                let record = try await library.beginToolCall(owner: owner, callID: call.callID,
                                                             toolName: NativeSkillUse.toolName, relativePath: skill.name)
                guard record.outcome == nil else { return Self.unavailable }
                _ = try await library.recordToolOutcome(owner: owner, callID: call.callID, outcome: outcome)
            } else { observeStandaloneOutcome?(call, outcome) }
        } catch { return Self.unavailable }
        guard current() else { return Self.unavailable }
        if fits { room?.bytes -= size }
        return result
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

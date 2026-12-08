import CryptoKit
import Darwin
import Foundation
import FusionCore
import FusionTerminalSupport

/// Selected JSON is data only; neither discovery nor decoding grants execution.
struct NativeTerminalStartupProfile: Codable, Equatable, Sendable {
    let name: String
    let shell: String
    let command: String
    let environment: [String: String]

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 16_384 else { throw NativeTerminalStartupStore.Failure.invalidProfile }
        let profile = try JSONDecoder().decode(Self.self, from: data)
        try profile.validate()
        return profile
    }

    static func read(_ url: URL) throws -> Self {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NativeTerminalStartupStore.Failure.invalidProfile }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size <= 16_384 else { throw NativeTerminalStartupStore.Failure.invalidProfile }
        return try decode(handle.read(upToCount: 16_385) ?? Data())
    }

    func validate() throws {
        guard !name.isEmpty, name.utf8.count <= 128, Self.printable(name),
              ["/bin/zsh", "/bin/bash"].contains(shell), command.utf8.count <= 4096,
              command.unicodeScalars.allSatisfy({ Self.visible($0) || $0 == "\n" }),
              command.split(separator: "\n", omittingEmptySubsequences: false).allSatisfy({ $0.utf8.count <= 512 }),
              environment.count <= 16, environmentBytes.count <= 2048,
              environment.allSatisfy({ key, value in
                  key.hasPrefix("FUSION_PROFILE_") && key.count > 15 && key.count <= 64 &&
                  key.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) || $0 == 95 }) &&
                  value.utf8.count <= 512 && Self.printable(value)
              }) else { throw NativeTerminalStartupStore.Failure.invalidProfile }
    }

    var environmentBytes: Data {
        Data(environment.keys.sorted().flatMap { Array("\($0)=\(environment[$0]!)\0".utf8) })
    }
    var shellID: UInt32 { shell == "/bin/bash" ? 2 : 1 }
    var identity: String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try! encoder.encode(self)).map { String(format: "%02x", $0) }.joined()
    }
    private static func visible(_ scalar: Unicode.Scalar) -> Bool {
        !CharacterSet.controlCharacters.contains(scalar) &&
        scalar.properties.generalCategory != .format && scalar.properties.generalCategory != .lineSeparator &&
        scalar.properties.generalCategory != .paragraphSeparator
    }
    private static func printable(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { visible($0) }
    }
}

struct NativeTerminalStartupScope: Equatable, Sendable {
    let windowID: UUID
    let paneID: UUID
    let project: WorkspaceTerminalRegistry.InitialProject
    var shellSetup: NativeTerminalShellSetup = .isolated
}

/// Only an explicit review decision can mint this one-use launch authority.
final class NativeTerminalStartupApproval: @unchecked Sendable {
    let profile: NativeTerminalStartupProfile
    let scope: NativeTerminalStartupScope
    private let device: dev_t
    private let inode: ino_t
    private let lock = NSLock()
    private var consumed = false
    fileprivate init(profile: NativeTerminalStartupProfile, scope: NativeTerminalStartupScope) throws {
        self.profile = profile; self.scope = scope
        let fd = open(scope.project.directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NativeTerminalStartupStore.Failure.approvalRequired }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw NativeTerminalStartupStore.Failure.approvalRequired }
        device = info.st_dev; inode = info.st_ino
    }
    func consume(directory: URL, descriptor: Int32, shellSetup: NativeTerminalShellSetup = .isolated) throws -> NativeTerminalStartupProfile {
        lock.lock(); defer { lock.unlock() }
        guard !consumed else { throw NativeTerminalStartupStore.Failure.approvalRequired }
        consumed = true
        var info = stat()
        guard shellSetup == scope.shellSetup, directory == scope.project.directory, fstat(descriptor, &info) == 0,
              info.st_dev == device, info.st_ino == inode else { throw NativeTerminalStartupStore.Failure.approvalRequired }
        return profile
    }
}

@MainActor
final class NativeTerminalStartupStore {
    enum Decision: String, Codable { case unreviewed, denied, approved }
    enum Failure: Error { case approvalRequired, invalidProfile, persistenceFailed }
    private static let denialKey = "terminal.startup.denied.v1"
    private let defaults: UserDefaults
    private var approvals: [String: [NativeTerminalStartupApproval]] = [:]
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    static var defaultShell: String { fusion_terminal_default_shell() == 2 ? "/bin/bash" : "/bin/zsh" }
    func decision(for profile: NativeTerminalStartupProfile, scope: NativeTerminalStartupScope? = nil) -> Decision {
        if let scope, approvals[profile.identity]?.contains(where: { $0.scope == scope }) == true { return .approved }
        return (defaults.stringArray(forKey: Self.denialKey) ?? []).contains(profile.identity) ? .denied : .unreviewed
    }
    func deny(_ profile: NativeTerminalStartupProfile) throws {
        try profile.validate()
        approvals.removeValue(forKey: profile.identity)
        var denied = Set(defaults.stringArray(forKey: Self.denialKey) ?? [])
        denied.insert(profile.identity)
        defaults.set(denied.sorted(), forKey: Self.denialKey)
        guard defaults.synchronize() else { throw Failure.persistenceFailed }
    }
    func approveOnce(_ profile: NativeTerminalStartupProfile, scope: NativeTerminalStartupScope) throws {
        try profile.validate()
        let approval = try NativeTerminalStartupApproval(profile: profile, scope: scope)
        approvals[profile.identity, default: []].removeAll { $0.scope == scope }
        approvals[profile.identity, default: []].append(approval)
    }
    func revoke(_ profile: NativeTerminalStartupProfile) { approvals.removeValue(forKey: profile.identity) }
    func forget(_ profile: NativeTerminalStartupProfile) throws {
        revoke(profile)
        let denied = (defaults.stringArray(forKey: Self.denialKey) ?? []).filter { $0 != profile.identity }
        defaults.set(denied, forKey: Self.denialKey)
        guard defaults.synchronize() else { throw Failure.persistenceFailed }
    }
    func consumeApproval(for profile: NativeTerminalStartupProfile, scope: NativeTerminalStartupScope) throws -> NativeTerminalStartupApproval {
        try profile.validate()
        guard let index = approvals[profile.identity]?.firstIndex(where: { $0.scope == scope }),
              let approval = approvals[profile.identity]?.remove(at: index) else { throw Failure.approvalRequired }
        return approval
    }
    func launch(_ profile: NativeTerminalStartupProfile, helper: URL, scope: NativeTerminalStartupScope,
                identity: TerminalSessionIdentity, homeRoot: URL) async throws -> NativeTerminalSession {
        let approved = try consumeApproval(for: profile, scope: scope)
        return try await NativeTerminalSession.launch(helper: helper, directory: scope.project.directory,
                                                      identity: identity, homeRoot: homeRoot, startup: approved, shellSetup: scope.shellSetup)
    }
}

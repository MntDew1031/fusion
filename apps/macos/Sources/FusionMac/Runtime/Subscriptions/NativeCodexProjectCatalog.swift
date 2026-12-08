import Darwin
import Foundation

enum NativeCodexProjectCatalog {
    static let loadingMessage = "Checking Codex project models…"
    static let unavailableMessage = "Codex project models are unavailable."
    enum Failure: Error { case unavailable }

    static func load() async throws -> [NativeCodexModel] {
        do { return try await fetch() }
        catch { throw Failure.unavailable }
    }

    private static func fetch() async throws -> [NativeCodexModel] {
        var template = Array("/private/tmp/fusion-codex-catalog-XXXXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw Failure.unavailable }
        let root = URL(fileURLWithPath: String(cString: template), isDirectory: true)
        var identity = stat()
        guard lstat(root.path, &identity) == 0, identity.st_uid == getuid(),
              identity.st_mode & S_IFMT == S_IFDIR, identity.st_mode & 0o777 == 0o700 else {
            throw Failure.unavailable
        }

        let launch: NativeCodexAccountLaunch
        do { launch = try .prepareProjectCatalog(stateRoot: root.appendingPathComponent("runtime", isDirectory: true)) }
        catch {
            try removeScratch(root, identity: identity)
            throw error
        }

        let client = NativeCodexAppServerClient()
        let result: Result<[NativeCodexModel], Error>
        do {
            try launch.recheckExecutable()
            try await client.start(executable: URL(fileURLWithPath: "/usr/bin/sandbox-exec"),
                arguments: launch.arguments, directory: launch.directory, version: launch.version,
                environment: launch.environment, lifetime: launch.lease, vendorProgram: launch.program)
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            _ = try await client.request(.initialize)
            let models = try await NativeCodexModel.loadCatalog { cursor in
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { throw NativeCodexTransportError.timedOut }
                return try await client.request(.models(cursor: cursor), timeout: remaining)
            }
            guard ContinuousClock.now < deadline else { throw NativeCodexTransportError.timedOut }
            result = .success(models.filter { !$0.isHidden })
        } catch { result = .failure(error) }

        await client.cancel()
        guard await client.isStopped, launch.lease.releaseAfterOwnedDrain() == .settled else {
            throw Failure.unavailable
        }
        try removeScratch(root, identity: identity)
        return try result.get()
    }

    private static func removeScratch(_ root: URL, identity: stat) throws {
        var mapped = stat()
        guard lstat(root.path, &mapped) == 0, mapped.st_mode == identity.st_mode,
              mapped.st_uid == identity.st_uid, mapped.st_dev == identity.st_dev, mapped.st_ino == identity.st_ino else {
            throw Failure.unavailable
        }
        try FileManager.default.removeItem(at: root)
    }
}

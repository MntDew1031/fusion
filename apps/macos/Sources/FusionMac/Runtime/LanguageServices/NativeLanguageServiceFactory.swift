import Darwin
import Foundation

/// Composes the native policy with a fresh project lease and generated cache.
/// The registry must own the returned unstarted session before calling start.
/// On failure all resources allocated here are physically released before throw.
struct NativeLanguageServiceFactory: Sendable {
    private let service: any ProjectLanguageServiceReadServing
    private let budget: ProjectResourceBudget
    private let discover: @Sendable () async throws -> NativeLanguageServiceToolchain.Selection
    private let locate: @Sendable () throws -> URL

    init(service: any ProjectLanguageServiceReadServing, budget: ProjectResourceBudget) {
        self.service = service; self.budget = budget
        discover = { try await NativeLanguageServiceDiscovery.discover() }
        locate = { try BundledLanguageServiceHelperLocator().locate() }
    }

    /// Fixture injection never changes the production initializer's live-app
    /// locator or system discovery. XCTest is not a signed Fusion GUI process.
    init(forTesting service: any ProjectLanguageServiceReadServing, budget: ProjectResourceBudget,
         discover: @escaping @Sendable () async throws -> NativeLanguageServiceToolchain.Selection,
         locate: @escaping @Sendable () throws -> URL) {
        self.service = service; self.budget = budget; self.discover = discover; self.locate = locate
    }

    func prepare(_ authorization: ProjectLanguageServiceReadAuthorization) async throws -> any NativeLanguageServiceSession {
        try await authorization.validateOwner()
        // Discover/validate code before minting project resources. Discovery
        // cannot return while its original owned child remains unsettled.
        let toolchain = try await discover()
        let helper = try locate()
        try await authorization.validateOwner()
        let lease = try await service.languageServiceReadLease(authorization: authorization)
        var cache: NativeLanguageServiceCache?
        do {
            try await authorization.validateOwner()
            guard lease.selection == authorization.selection else { throw ProjectAccessError.staleSelection }
            let scratch = try NativeLanguageServiceCache(budget: budget)
            cache = scratch
            let project = try Self.rootPath(descriptor: lease.descriptor)
            let description = try NativeLanguageServiceSandbox.prepare(toolchain: toolchain, helper: helper,
                project: project, projectDescriptor: lease.descriptor,
                cache: scratch.root, cacheDescriptor: scratch.descriptor)
            let arguments = try description.arguments()
            try await authorization.validateOwner()
            let locate = self.locate
            let launch = NativeLanguageServiceLeaseProcess.Launch(
                executable: description.executable, arguments: arguments, environment: description.environment,
                retainedContext: description, validate: {
                    // Recheck the live app's seal immediately before launch,
                    // not just a helper file's pathname/metadata snapshot.
                    guard Data(try locate().path.utf8) == Data(helper.path.utf8) else {
                        throw BundledNativeHelperLocator.Failure.currentProcessMismatch
                    }
                    try description.revalidate()
                }, resource: scratch)
            return NativeLanguageServiceLeaseProcess(lease: lease, launch: launch)
        } catch {
            if let cache { _ = await cache.finishAfterDrain() }
            await lease.closeAfterDrain()
            throw error
        }
    }

    private static func rootPath(descriptor: Int32) throws -> URL {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard descriptor >= 0, fcntl(descriptor, F_GETPATH, &path) == 0,
              let end = path.firstIndex(of: 0),
              let text = String(bytes: path[..<end].map { UInt8(bitPattern: $0) }, encoding: .utf8),
              text.hasPrefix("/") else { throw ProjectAccessError.staleSelection }
        return URL(fileURLWithPath: text, isDirectory: true)
    }
}

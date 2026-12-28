import CoreGraphics
import Foundation
import FusionCore
import Observation

struct NativeRavenIdentityCacheEntry: Codable, Sendable {
    let identity: NativeAccountRavenIdentity
    let picture: Data?
}

protocol NativeRavenIdentityCaching: Sendable {
    func readRavenIdentity(for scope: NativeCredentialKey) async throws -> NativeRavenIdentityCacheEntry?
    func saveRavenIdentity(_ entry: NativeRavenIdentityCacheEntry, for scope: NativeCredentialKey,
                           lease: NativeMemoryVault.Lease) async throws
    func removeRavenIdentity(for scope: NativeCredentialKey) async throws
}

struct NativeRavenIdentityPresentation {
    static let standard = Self(name: NativeAccountRavenIdentity.defaultName, picture: nil)
    let name: String
    let picture: CGImage?

    /// Keep mixed-direction names from affecting the surrounding sentence.
    var isolatedName: String { name == NativeAccountRavenIdentity.defaultName ? name : "\u{2068}\(name)\u{2069}" }
}

/// The active credential controls presentation, requests and publication of the private cache.
@MainActor @Observable
final class NativeAccountRavenIdentityStore {
    private(set) var identity: NativeAccountRavenIdentity?
    private(set) var isOnline = false
    private(set) var isSaving = false
    var supportsEditing: Bool { hasService && !authorizationDenied && !serviceMissing }
    private var picture: CGImage?
    private var scope: NativeCredentialKey?
    private var support: Bool?
    private var grantID: UUID?
    private var hasService = false
    private var authorizationDenied = false
    private var serviceMissing = false
    @ObservationIgnored private let cache: (any NativeRavenIdentityCaching)?
    @ObservationIgnored private let foregroundInterval: Duration
    @ObservationIgnored private var client: (any NativeAccountRavenIdentityServing)?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var lease = NativeMemoryVault.Lease()
    @ObservationIgnored private var pictureID: String?
    @ObservationIgnored private var pictureData: Data?
    @ObservationIgnored private var persistedIdentity: NativeAccountRavenIdentity?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshID: UUID?
    @ObservationIgnored private var pendingVersion: String?
    @ObservationIgnored private var foreground = false
    @ObservationIgnored private var timer: Task<Void, Never>?

    init(cache: (any NativeRavenIdentityCaching)? = nil, foregroundInterval: Duration = .seconds(60)) {
        self.cache = cache
        self.foregroundInterval = foregroundInterval
    }

    func presentation(for credential: NativeCredentialKey?) -> NativeRavenIdentityPresentation {
        guard canPresent(for: credential) else { return .standard }
        return .init(name: identity?.name ?? NativeAccountRavenIdentity.defaultName, picture: picture)
    }

    func matches(_ credential: NativeCredentialKey) -> Bool { scope == credential }

    func showsCachedIdentity(for credential: NativeCredentialKey?) -> Bool {
        // The server also returns an uncustomized identity for owners without a Raven.
        guard canPresent(for: credential), let identity else { return false }
        return identity.version != "default"
    }

    private func canPresent(for credential: NativeCredentialKey?) -> Bool {
        scope == credential && credential != nil && support != false && !authorizationDenied && !serviceMissing
    }

    func bind(scope: NativeCredentialKey?, grantID: UUID?, support: Bool?,
              client: (any NativeAccountRavenIdentityServing)?) {
        guard self.scope != scope || self.grantID != grantID || self.support != support ||
                (self.client != nil) != (client != nil) else { return }
        let accountChanged = self.scope != scope
        lease.revoke()
        lease = .init()
        generation = UUID()
        cancelRefresh()
        self.scope = scope
        self.grantID = grantID
        self.support = support
        self.client = client
        pendingVersion = nil
        hasService = scope != nil && support == true && client != nil
        isOnline = false
        isSaving = false
        if accountChanged {
            authorizationDenied = false
            serviceMissing = false
            identity = nil
            persistedIdentity = nil
            clearPicture()
        }
        guard let scope, support != false else { return }
        if identity == nil, let cache {
            let generation = generation
            Task { [weak self] in
                guard let entry = try? await cache.readRavenIdentity(for: scope) else { return }
                let image = await Self.decode(entry.picture)
                guard let self, self.generation == generation, self.identity == nil,
                      entry.picture == nil || image != nil else { return }
                self.identity = entry.identity
                self.persistedIdentity = entry.identity
                self.installPicture(image, data: entry.picture, id: entry.identity.picture?.id)
            }
        }
        refresh()
    }

    @discardableResult
    func forget(_ credential: NativeCredentialKey) async -> Bool {
        if scope == credential { bind(scope: nil, grantID: nil, support: nil, client: nil) }
        do {
            try await cache?.removeRavenIdentity(for: credential)
            return true
        } catch { return false }
    }

    func note(version: String, scope: NativeCredentialKey?, grantID: UUID?) {
        guard self.scope == scope, self.grantID == grantID, NativeAccountRavenIdentity.validVersion(version),
              identity?.version != version || serviceMissing else { return }
        pendingVersion = version
        refresh()
    }

    func setForeground(_ active: Bool) {
        guard active != foreground else { return }
        foreground = active
        timer?.cancel()
        timer = nil
        guard active else { return }
        refresh()
        timer = Task { [weak self, foregroundInterval] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: foregroundInterval) } catch { return }
                guard let self else { return }
                self.refresh()
            }
        }
    }

    func refresh() {
        guard let scope, let client, hasService, refreshTask == nil, !isSaving else { return }
        let generation = generation, id = UUID()
        refreshID = id
        pendingVersion = nil
        refreshTask = Task { [weak self] in
            guard let self else { return }
            let current = { self.generation == generation && self.refreshID == id && !Task.isCancelled }
            do {
                let next = try await client.identity()
                try await self.apply(next, client: client, scope: scope, current: current)
            } catch {
                if current(), !(error is CancellationError) { self.fetchFailed(error) }
            }
            guard current() else { return }
            self.refreshTask = nil
            self.refreshID = nil
            if let pendingVersion = self.pendingVersion, pendingVersion != self.identity?.version { self.refresh() }
        }
    }

    func change(_ action: NativeRavenIdentityChange, expecting version: String) async throws {
        try await update(expecting: version) { client, _ in try await client.changeIdentity(action, version: version) }
    }

    func upload(_ url: URL, expecting version: String) async throws {
        try await update(expecting: version) { client, current in
            let prepared = try await Task.detached(priority: .userInitiated) { try NativeRavenIdentityPictures.prepare(url) }.value
            guard current() else { throw CancellationError() }
            return try await client.uploadIdentityPicture(prepared, version: version)
        }
    }

    private func update(expecting version: String,
                        send: (any NativeAccountRavenIdentityServing, () -> Bool) async throws -> NativeAccountRavenIdentity) async throws {
        guard let scope, let client, supportsEditing, isOnline, !isSaving else { throw NativeRavenIdentityError.unavailable }
        guard identity?.version == version else { throw NativeRavenIdentityError.changedElsewhere }
        let generation = generation
        cancelRefresh()
        pendingVersion = nil
        isSaving = true
        let current = { self.generation == generation && !Task.isCancelled }
        defer {
            if self.generation == generation {
                isSaving = false
                if let pendingVersion, pendingVersion != identity?.version { refresh() }
            }
        }
        do {
            let next = try await send(client, current)
            try await apply(next, client: client, scope: scope, current: current)
        } catch NativeRavenIdentityError.changedElsewhere {
            guard current() else { throw CancellationError() }
            do {
                let newest = try await client.identity()
                try await apply(newest, client: client, scope: scope, current: current)
            } catch {
                if current() { fetchFailed(error) }
                throw error
            }
            throw NativeRavenIdentityError.changedElsewhere
        } catch {
            if current(), isAuthorizationDenial(error) || error as? NativeRavenIdentityError == .serverWithoutIdentity {
                fetchFailed(error)
            }
            throw error
        }
    }

    /// While a replacement downloads, retain the last decoded picture. A 404 means
    /// the metadata raced another edit, so re-read once before trying the new id.
    private func apply(_ received: NativeAccountRavenIdentity, client: any NativeAccountRavenIdentityServing,
                       scope: NativeCredentialKey, current: () -> Bool) async throws {
        var next = received
        for attempt in 0..<2 {
            guard current() else { throw CancellationError() }
            guard next.isValid else { throw NativeAccountRavenError.invalidResponse }
            identity = next
            authorizationDenied = false
            serviceMissing = false
            isOnline = true
            if let descriptor = next.picture {
                if pictureID != descriptor.id || pictureData?.count != descriptor.size {
                    do {
                        let data = try await client.identityPicture(descriptor)
                        let decoded = await Self.decode(data)
                        guard current() else { throw CancellationError() }
                        guard let decoded else { throw NativeRavenIdentityError.invalidPicture }
                        installPicture(decoded, data: data, id: descriptor.id)
                    } catch NativeRavenIdentityError.pictureMissing where attempt == 0 {
                        next = try await client.identity()
                        continue
                    }
                }
            } else {
                clearPicture()
            }
            if let cache, persistedIdentity != next {
                if (try? await cache.saveRavenIdentity(.init(identity: next, picture: pictureData), for: scope, lease: lease)) != nil,
                   current() {
                    persistedIdentity = next
                }
            }
            guard current() else { throw CancellationError() }
            return
        }
    }

    private func fetchFailed(_ error: Error) {
        isOnline = false
        if isAuthorizationDenial(error) { authorizationDenied = true }
        if error as? NativeRavenIdentityError == .serverWithoutIdentity { serviceMissing = true }
    }

    private func isAuthorizationDenial(_ error: Error) -> Bool {
        if case .server(let status, _)? = error as? NativeAccountRavenError { return status == 401 || status == 403 }
        return false
    }

    private nonisolated static func decode(_ data: Data?) async -> CGImage? {
        guard let data else { return nil }
        return await Task.detached { NativeRavenIdentityPictures.decode(data) }.value
    }

    private func cancelRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        refreshID = nil
    }

    private func clearPicture() { installPicture(nil, data: nil, id: nil) }

    private func installPicture(_ decoded: CGImage?, data: Data?, id: String?) {
        picture = decoded
        pictureData = data
        pictureID = id
    }
}

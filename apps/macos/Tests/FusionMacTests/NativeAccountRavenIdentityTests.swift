import CoreGraphics
import Foundation
import FusionCore
import ImageIO
import os
import UniformTypeIdentifiers
import XCTest
@testable import FusionMac

final class NativeAccountRavenIdentityClientTests: XCTestCase {
    func testNameValidationMatchesTheServerCodePointRules() {
        let normalize = NativeAccountRavenIdentity.normalizedName
        XCTAssertEqual(normalize("  Juniper\u{00A0}\u{2002}North  "), "Juniper North")
        XCTAssertEqual(normalize("نُور"), "نُور")
        XCTAssertEqual(normalize("♥\u{FE0E} 🌶\u{FE0F}"), "♥\u{FE0E} 🌶\u{FE0F}")
        XCTAssertNotNil(normalize(String(repeating: "🌲", count: 40)))
        XCTAssertNil(normalize(String(repeating: "🌲", count: 41)))
        XCTAssertNil(normalize(String(repeating: "a\u{0301}", count: 21)))
        for name in ["", "  ", "\u{0301}", "a\nb", "a\u{202E}b", "a\u{200B}b", "a\u{FE0D}b", "a\u{2800}b", "👩‍👧"] {
            XCTAssertNil(normalize(name), String(reflecting: name))
        }
    }

    func testReadRenamePictureAndResetUseTheReviewedWireContract() async throws {
        let png = try RavenIdentityFixture.png()
        let start = RavenIdentityFixture.profile(name: nil, version: "default")
        let renamed = RavenIdentityFixture.profile(name: "Juniper")
        let pictured = RavenIdentityFixture.profile(name: "Juniper", png: png)
        let removed = RavenIdentityFixture.profile(name: "Juniper")
        let reset = RavenIdentityFixture.profile(name: nil)
        let wire = IdentityWire([
            try .payload(start), try .payload(renamed), try .payload(pictured), .init(data: png, mime: "image/png"),
            try .payload(removed), try .payload(reset),
        ])
        let client = NativeAccountRavenClient(grant: try RavenIdentityFixture.grant(), transport: wire, supportsIdentity: true)
        let initial = try await client.identity()
        let edit = try await client.changeIdentity(.rename("Juniper"), version: initial.version)
        let upload = try await client.uploadIdentityPicture(png, version: edit.version)
        let descriptor = try XCTUnwrap(upload.picture)
        let readBack = try await client.identityPicture(descriptor)
        let afterRemoval = try await client.changeIdentity(.removePicture, version: upload.version)
        let afterReset = try await client.changeIdentity(.reset, version: afterRemoval.version)
        XCTAssertEqual(initial, start)
        XCTAssertEqual(edit, renamed)
        XCTAssertEqual(upload, pictured)
        XCTAssertEqual(readBack, png)
        XCTAssertEqual(afterRemoval, removed)
        XCTAssertEqual(afterReset, reset)
        let records = await wire.requests
        XCTAssertEqual(records.map(\.httpMethod), ["GET", "POST", "POST", "GET", "POST", "POST"])
        XCTAssertTrue(records.allSatisfy { $0.url?.path.hasPrefix("/api/native/v1/account-raven/") == true && !$0.httpShouldHandleCookies })
        XCTAssertEqual(records.map(\.url?.lastPathComponent), ["identity", "identity", "identity-picture", "identity-picture", "identity", "identity"])
        XCTAssertEqual(records[3].url?.query, "id=\(descriptor.id)")
        XCTAssertEqual(records[2].httpBody, png)
        XCTAssertEqual(records[2].value(forHTTPHeaderField: "Content-Type"), "image/png")
        XCTAssertEqual(records[2].value(forHTTPHeaderField: "Content-Length"), String(png.count))
        XCTAssertEqual(records[2].value(forHTTPHeaderField: NativeAccountRavenIdentity.expectedVersionHeader), renamed.version)
        for (index, action, version) in [(1, "rename", "default"), (4, "remove-picture", pictured.version), (5, "reset", removed.version)] {
            let body = try XCTUnwrap(records[index].httpBody)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
            XCTAssertEqual(fields["action"], action)
            XCTAssertEqual(fields["version"], version)
            XCTAssertEqual(fields["name"], index == 1 ? "Juniper" : nil)
        }
    }

    func testHeaderIsOptInAndDoesNotAlterTheCatalogBody() async throws {
        let version = UUID().uuidString.lowercased()
        let body = Data(#"{"agents":[]}"#.utf8)
        let wire = IdentityWire([.init(data: body, version: version), .init(data: body, version: version),
                                 .init(data: body, version: "bad version")])
        let observed = OSAllocatedUnfairLock(initialState: [String]())
        let old = NativeAccountRavenClient(grant: try RavenIdentityFixture.grant(), transport: wire,
            onIdentityVersion: { value in observed.withLock { $0.append(value) } })
        let oldCatalog = try await old.agents()
        XCTAssertTrue(oldCatalog.isEmpty)
        XCTAssertTrue(observed.withLock { $0 }.isEmpty)
        do {
            _ = try await old.identity()
            XCTFail("The older server should never receive an identity request")
        } catch { XCTAssertEqual(error as? NativeRavenIdentityError, .unavailable) }
        let updated = NativeAccountRavenClient(grant: try RavenIdentityFixture.grant(), transport: wire, supportsIdentity: true,
            onIdentityVersion: { value in observed.withLock { $0.append(value) } })
        let newCatalog = try await updated.agents()
        _ = try await updated.agents()
        XCTAssertEqual(newCatalog, oldCatalog)
        XCTAssertEqual(observed.withLock { $0 }, [version])
        let count = await wire.requests.count
        XCTAssertEqual(count, 3)
    }

    func testRejectsCrossOriginResponsesAndKeepsTypedConflicts() async throws {
        let update = try IdentityWire.Reply.payload(RavenIdentityFixture.profile(name: "Wrong origin"))
        let wire = IdentityWire([
            .init(data: update.data, redirected: true),
            .init(status: 409, data: Data(#"{"error":{"code":"stale_version"}}"#.utf8)),
            .init(status: 401, data: Data(#"{"error":{"code":"signed_out"}}"#.utf8)),
            .init(status: 400, data: Data(#"{"error":{"code":"invalid_request"}}"#.utf8)),
        ])
        let client = NativeAccountRavenClient(grant: try RavenIdentityFixture.grant(), transport: wire, supportsIdentity: true)
        do { _ = try await client.identity(); XCTFail("Accepted a cross-origin reply") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .invalidResponse) }
        do { _ = try await client.changeIdentity(.reset, version: "default"); XCTFail("Ignored the conflict") }
        catch { XCTAssertEqual(error as? NativeRavenIdentityError, .changedElsewhere) }
        do { _ = try await client.identity(); XCTFail("Allowed an unauthorized read") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .server(status: 401, code: "request_failed")) }
        do { _ = try await client.identity(); XCTFail("Accepted an unknown old-server operation") }
        catch { XCTAssertEqual(error as? NativeRavenIdentityError, .serverWithoutIdentity) }
    }

    func testPicturePreparationRemovesLocationAndRefusesSVGAndGIF() throws {
        let folder = try RavenIdentityFixture.directory()
        let url = folder.root.appendingPathComponent("photo.jpg")
        let jpeg = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try RavenIdentityFixture.image(width: 8, height: 4), [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 45, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 121, kCGImagePropertyGPSLongitudeRef: "W"],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        try (jpeg as Data).write(to: url)
        let jpegSource = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        XCTAssertNotNil((CGImageSourceCopyPropertiesAtIndex(jpegSource, 0, nil) as NSDictionary?)?[kCGImagePropertyGPSDictionary])
        let prepared = try NativeRavenIdentityPictures.prepare(url)
        let image = try XCTUnwrap(NativeRavenIdentityPictures.decode(prepared))
        XCTAssertEqual(image.width, 4)
        XCTAssertEqual(image.height, 4)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(prepared as CFData, nil))
        XCTAssertNil((CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as NSDictionary?)?[kCGImagePropertyGPSDictionary])
        for bytes in [Data("<svg xmlns=\"http://www.w3.org/2000/svg\"/>".utf8),
                      try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAICTAEAOw=="))] {
            try bytes.write(to: url)
            XCTAssertThrowsError(try NativeRavenIdentityPictures.prepare(url)) {
                XCTAssertEqual($0 as? NativeRavenIdentityError, .invalidPicture)
            }
        }
    }
}

@MainActor
final class NativeAccountRavenIdentityStoreTests: XCTestCase {
    func testCookieFreeRavenResponseHeaderRefreshesTheLiveStore() async throws {
        let start = RavenIdentityFixture.profile(name: nil, version: "default")
        let png = try RavenIdentityFixture.png()
        let newer = RavenIdentityFixture.profile(name: "Juniper", png: png)
        IdentityHTTPFixture.configure([
            .init(body: try JSONEncoder().encode(start)),
            .init(body: Data(#"{"agents":[]}"#.utf8), version: newer.version),
            .init(body: try JSONEncoder().encode(newer)),
            .init(body: png, mime: "image/png"),
        ])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [IdentityHTTPFixture.self]
        let grant = try RavenIdentityFixture.grant()
        let scope = grant.session.credentialKey, generation = UUID()
        let store = NativeAccountRavenIdentityStore()
        let client = NativeAccountRavenClient(grant: grant, transport: CookieFreeNativeHTTPTransport(configuration: config),
            supportsIdentity: true, onIdentityVersion: { [weak store] value in
                Task { @MainActor in store?.note(version: value, scope: scope, grantID: generation) }
            })
        store.bind(scope: scope, grantID: generation, support: true, client: client)
        try await RavenIdentityFixture.wait { store.identity == start }
        let agents = try await client.agents()
        XCTAssertTrue(agents.isEmpty)
        try await RavenIdentityFixture.wait { store.presentation(for: scope).picture != nil }
        XCTAssertEqual(store.presentation(for: scope).name, "Juniper")
        let requests = IdentityHTTPFixture.requests
        XCTAssertEqual(requests.map(\.url?.lastPathComponent), ["identity", "agents", "identity", "identity-picture"])
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == nil })
    }

    func testHostedHandshakeGatesIdentityWithoutChangingTheExistingRavenCapability() async throws {
        for supported in [false, true] {
            let capabilities = ["account-raven-v1", "account-raven-privacy-v1"] +
                (supported ? [NativeAccountRavenIdentity.capability] : [])
            let probe = NativeHostedSession(grant: try RavenIdentityFixture.grant(),
                                            client: IdentityHandshake(capabilities: capabilities))
            XCTAssertNil(probe.accountRavenIdentityCapability)
            probe.checkConnection(checkEvents: false)
            await probe.waitForCurrentOperation()
            XCTAssertTrue(probe.advertisesAccountRaven)
            XCTAssertTrue(probe.advertisesAccountRavenPrivacy)
            XCTAssertEqual(probe.accountRavenIdentityCapability, supported)
            XCTAssertEqual(probe.accountRavenClient()?.supportsIdentity, supported)
        }
    }

    func testDefaultIdentityIsNotEvidenceOfAConfiguredRaven() async throws {
        let scope = try RavenIdentityFixture.grant().session.credentialKey
        let store = NativeAccountRavenIdentityStore()
        let unconfigured = RavenIdentityFixture.profile(name: nil, version: "default")
        let client = IdentityFixtureClient(unconfigured)
        store.bind(scope: scope, grantID: UUID(), support: true, client: client)
        try await RavenIdentityFixture.wait { store.isOnline }
        XCTAssertEqual(store.identity?.version, "default")
        XCTAssertFalse(store.showsCachedIdentity(for: scope))
    }

    func testOfflineCacheIsCredentialScopedAndRemovedOnSignOut() async throws {
        let folder = try RavenIdentityFixture.directory()
        let cache = NativeAccountMetadataStore(rootURL: folder.root)
        let a = try RavenIdentityFixture.grant().session.credentialKey
        let b = try RavenIdentityFixture.grant(owner: "other", sessionID: a.sessionId).session.credentialKey
        let otherServer = try RavenIdentityFixture.grant(origin: "https://second.example.test", sessionID: a.sessionId).session.credentialKey
        let png = try RavenIdentityFixture.png()
        let saved = RavenIdentityFixture.profile(name: "Juniper", png: png)
        try await cache.saveRavenIdentity(.init(identity: saved, picture: png), for: a, lease: .init())
        let otherOwnerEntry = try await cache.readRavenIdentity(for: b)
        let otherServerEntry = try await cache.readRavenIdentity(for: otherServer)
        XCTAssertNil(otherOwnerEntry)
        XCTAssertNil(otherServerEntry)
        let store = NativeAccountRavenIdentityStore(cache: cache)
        let generation = UUID()
        store.bind(scope: a, grantID: generation, support: nil, client: nil)
        try await RavenIdentityFixture.wait { store.presentation(for: a).picture != nil }
        XCTAssertEqual(store.presentation(for: a).name, "Juniper")
        XCTAssertEqual(store.presentation(for: b).name, "Raven")
        XCTAssertEqual(store.presentation(for: otherServer).name, "Raven")
        XCTAssertTrue(store.showsCachedIdentity(for: a))
        XCTAssertFalse(store.showsCachedIdentity(for: b))
        XCTAssertFalse(store.showsCachedIdentity(for: otherServer))
        store.bind(scope: a, grantID: generation, support: false, client: nil)
        XCTAssertEqual(store.presentation(for: a).name, "Raven")
        XCTAssertNil(store.presentation(for: a).picture)
        XCTAssertFalse(store.supportsEditing)
        let retained = try await cache.readRavenIdentity(for: a)
        XCTAssertEqual(retained?.picture, png)
        store.bind(scope: b, grantID: nil, support: nil, client: nil)
        XCTAssertEqual(store.presentation(for: b).name, "Raven")
        await store.forget(a)
        let removed = try await cache.readRavenIdentity(for: a)
        XCTAssertNil(removed)
        XCTAssertTrue(store.matches(b))
        let revoked = NativeMemoryVault.Lease()
        revoked.revoke()
        do {
            try await cache.saveRavenIdentity(.init(identity: saved, picture: png), for: a, lease: revoked)
            XCTFail("Late write resurrected a signed-out cache")
        } catch {}
        let late = try await cache.readRavenIdentity(for: a)
        XCTAssertNil(late)
    }

    func testLiveVersionRefreshRetainsPictureUntilReplacementFinishesAndHandlesRestore() async throws {
        let png = try RavenIdentityFixture.png()
        let first = RavenIdentityFixture.profile(name: "Juniper", png: png)
        let client = IdentityFixtureClient(first, png: png)
        let store = NativeAccountRavenIdentityStore()
        let scope = try RavenIdentityFixture.grant().session.credentialKey, grantID = UUID()
        store.bind(scope: scope, grantID: grantID, support: true, client: client)
        try await RavenIdentityFixture.wait { store.presentation(for: scope).picture != nil }
        let oldPicture = try XCTUnwrap(store.presentation(for: scope).picture)
        let next = RavenIdentityFixture.profile(name: "Maple", png: png)
        await client.replace(next, delayPicture: true)
        store.note(version: next.version, scope: scope, grantID: UUID())
        XCTAssertEqual(store.identity, first)
        store.note(version: next.version, scope: scope, grantID: grantID)
        try await RavenIdentityFixture.wait { await client.pictureIsWaiting }
        XCTAssertTrue(store.presentation(for: scope).picture === oldPicture)
        await client.releasePicture()
        try await RavenIdentityFixture.wait { store.presentation(for: scope).picture !== oldPicture }
        XCTAssertEqual(store.presentation(for: scope).name, "Maple")
        let restored = RavenIdentityFixture.profile(name: nil, version: "default")
        await client.replace(restored)
        store.note(version: restored.version, scope: scope, grantID: grantID)
        try await RavenIdentityFixture.wait { store.identity?.version == "default" }
        XCTAssertNil(store.presentation(for: scope).picture)
        XCTAssertEqual(store.presentation(for: scope).name, "Raven")
    }

    func testLateIdentityReplyAfterAccountSwitchCannotPublish() async throws {
        let a = try RavenIdentityFixture.grant().session.credentialKey
        let b = try RavenIdentityFixture.grant(owner: "other").session.credentialKey
        let prior = IdentityFixtureClient(RavenIdentityFixture.profile(name: "Old account"), delayIdentity: true)
        defer { Task { await prior.releaseIdentity() } }
        let current = IdentityFixtureClient(RavenIdentityFixture.profile(name: "New account"))
        let store = NativeAccountRavenIdentityStore()
        store.bind(scope: a, grantID: UUID(), support: true, client: prior)
        try await RavenIdentityFixture.wait { await prior.identityIsWaiting }
        store.bind(scope: b, grantID: UUID(), support: true, client: current)
        try await RavenIdentityFixture.wait { store.presentation(for: b).name == "New account" }
        await prior.releaseIdentity()
        await Task.yield()
        XCTAssertEqual(store.presentation(for: b).name, "New account")
        XCTAssertEqual(store.presentation(for: a).name, "Raven")
    }

    func testReachabilityFailureKeepsTheNameAndMissingPictureTriggersARead() async throws {
        let png = try RavenIdentityFixture.png()
        let legacy = RavenIdentityFixture.profile(name: "Juniper", png: png)
        let client = IdentityFixtureClient(legacy, png: png)
        let store = NativeAccountRavenIdentityStore()
        let scope = try RavenIdentityFixture.grant().session.credentialKey
        store.bind(scope: scope, grantID: UUID(), support: true, client: client)
        try await RavenIdentityFixture.wait { store.presentation(for: scope).picture != nil }
        await client.setOffline(true)
        store.refresh()
        try await RavenIdentityFixture.wait { !store.isOnline }
        XCTAssertEqual(store.presentation(for: scope).name, "Juniper")
        XCTAssertNotNil(store.presentation(for: scope).picture)
        let versionWithMissingPicture = RavenIdentityFixture.profile(name: "Maple", png: png)
        let current = RavenIdentityFixture.profile(name: "Maple")
        await client.setOffline(false)
        await client.replace(versionWithMissingPicture)
        await client.replaceWhenPictureRequested(current)
        store.refresh()
        try await RavenIdentityFixture.wait { store.identity == current }
        XCTAssertTrue(store.isOnline)
        XCTAssertNil(store.presentation(for: scope).picture)
        await client.denyAccess()
        store.refresh()
        try await RavenIdentityFixture.wait { !store.supportsEditing }
        XCTAssertEqual(store.presentation(for: scope).name, "Raven")
    }

    func testForegroundAndPeriodicReadsRefreshWithoutRavenDiscussionTraffic() async throws {
        let first = RavenIdentityFixture.profile(name: "Juniper")
        let client = IdentityFixtureClient(first)
        let store = NativeAccountRavenIdentityStore(foregroundInterval: .milliseconds(60))
        let scope = try RavenIdentityFixture.grant().session.credentialKey
        store.bind(scope: scope, grantID: UUID(), support: true, client: client)
        try await RavenIdentityFixture.wait { store.identity == first }
        await client.replace(RavenIdentityFixture.profile(name: "On activation"))
        store.setForeground(true)
        defer { store.setForeground(false) }
        try await RavenIdentityFixture.wait { store.presentation(for: scope).name == "On activation" }
        await client.replace(RavenIdentityFixture.profile(name: "From periodic read"))
        try await RavenIdentityFixture.wait { store.presentation(for: scope).name == "From periodic read" }
        store.setForeground(false)
        await client.replace(RavenIdentityFixture.profile(name: "While in background"))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(store.presentation(for: scope).name, "From periodic read")
    }

    func testServerRollbackHidesIdentityAndForwardRestoresTheSameVersion() async throws {
        let folder = try RavenIdentityFixture.directory()
        let cache = NativeAccountMetadataStore(rootURL: folder.root)
        let profile = RavenIdentityFixture.profile(name: "Juniper")
        let client = IdentityFixtureClient(profile)
        let store = NativeAccountRavenIdentityStore(cache: cache)
        let scope = try RavenIdentityFixture.grant().session.credentialKey, grantID = UUID()
        store.bind(scope: scope, grantID: grantID, support: true, client: client)
        try await RavenIdentityFixture.wait { (try? await cache.readRavenIdentity(for: scope))?.identity == profile }
        await client.setOlderServer(true)
        try await RavenIdentityFixture.wait {
            if !store.supportsEditing { return true }
            store.refresh()
            return false
        }
        XCTAssertEqual(store.presentation(for: scope).name, "Raven")
        let retained = try await cache.readRavenIdentity(for: scope)
        XCTAssertEqual(retained?.identity, profile)
        await client.setOlderServer(false)
        store.note(version: profile.version, scope: scope, grantID: grantID)
        try await RavenIdentityFixture.wait { store.supportsEditing }
        XCTAssertEqual(store.presentation(for: scope).name, "Juniper")
    }

    func testConflictRefreshesVersionAndRequiresAnExplicitSecondSave() async throws {
        let first = RavenIdentityFixture.profile(name: "Juniper")
        let client = IdentityFixtureClient(first)
        let store = NativeAccountRavenIdentityStore()
        let scope = try RavenIdentityFixture.grant().session.credentialKey
        store.bind(scope: scope, grantID: UUID(), support: true, client: client)
        try await RavenIdentityFixture.wait { store.identity == first }
        let next = RavenIdentityFixture.profile(name: "From another Mac")
        await client.replace(next)
        do { try await store.change(.rename("My typed name"), expecting: first.version); XCTFail("Stale edit overwrote the new name") }
        catch { XCTAssertEqual(error as? NativeRavenIdentityError, .changedElsewhere) }
        XCTAssertEqual(store.presentation(for: scope).name, "From another Mac")
        do { try await store.change(.rename("My typed name"), expecting: first.version); XCTFail("A stale edit was sent twice") }
        catch { XCTAssertEqual(error as? NativeRavenIdentityError, .changedElsewhere) }
        let beforeRetry = await client.changes
        XCTAssertEqual(beforeRetry, 1)
        try await store.change(.rename("My typed name"), expecting: next.version)
        XCTAssertEqual(store.presentation(for: scope).name, "My typed name")
        try await store.change(.reset, expecting: try XCTUnwrap(store.identity?.version))
        XCTAssertEqual(store.presentation(for: scope).name, "Raven")
    }

    func testConflictFollowedByAnOutageKeepsTheLastVerifiedName() async throws {
        let first = RavenIdentityFixture.profile(name: "Juniper")
        let client = IdentityFixtureClient(first)
        let store = NativeAccountRavenIdentityStore()
        let scope = try RavenIdentityFixture.grant().session.credentialKey
        store.bind(scope: scope, grantID: UUID(), support: true, client: client)
        try await RavenIdentityFixture.wait { store.identity == first }
        let remote = RavenIdentityFixture.profile(name: "From another Mac")
        await client.replace(remote)
        await client.setOffline(true)
        do {
            try await store.change(.rename("My typed name"), expecting: first.version)
            XCTFail("The stale edit should be refused")
        } catch { XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet) }
        XCTAssertFalse(store.isOnline)
        XCTAssertEqual(store.presentation(for: scope).name, "Juniper")
        let attempts = await client.changes
        XCTAssertEqual(attempts, 1)
        await client.setOffline(false)
        store.refresh()
        try await RavenIdentityFixture.wait { store.identity == remote }
        XCTAssertEqual(store.presentation(for: scope).name, "From another Mac")
    }
}

private struct IdentityHandshake: NativeHostedHandshaking {
    let capabilities: [String]
    func handshake(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeHostedHandshake {
        .init(serverVersion: "1.0.0", protocolVersion: 1, minClientProtocol: 1, maxClientProtocol: 1, capabilities: capabilities)
    }
}

enum RavenIdentityFixture {
    static func directory() throws -> ProjectDirectoryFixture {
        try ProjectDirectoryFixture(parentPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
    }

    static func grant(origin: String = "https://first.example.test", owner: String = "fixture",
                      sessionID: UUID = UUID()) throws -> NativeSessionGrant {
        let session = try NativeSession(issuer: NativeIssuer(origin), sessionId: sessionID,
            account: NativeAccount(ownerId: owner, displayName: "Fixture", email: "fixture@example.test", organizationId: nil),
            expiresAt: .distantFuture, capabilities: NativeCapability.allCases)
        return .init(session: session, accessToken: try NativeAccessToken("fna1_" + String(repeating: "x", count: 43)))
    }

    static func profile(name: String?, version: String = UUID().uuidString.lowercased(), png: Data? = nil,
                        upload: Bool = true) -> NativeAccountRavenIdentity {
        .init(protocol: NativeAccountRavenIdentity.capability, version: version, name: name,
              picture: png.map { .init(id: UUID().uuidString.lowercased(), contentType: "image/png", size: $0.count) },
              pictureUpload: upload)
    }

    static func image(width: Int = 8, height: Int = 8) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.1, green: 0.48, blue: 0.50, alpha: 0.9))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    static func png() throws -> Data {
        try XCTUnwrap(NativeRavenAttachmentPreparation.encode(image(), as: .png, quality: nil))
    }

    @MainActor static func wait(_ condition: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !Task.isCancelled, ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Fixture did not reach the expected state", file: file, line: line)
        throw CancellationError()
    }
}

/// Only registered on the test's ephemeral session. All requests, including a wrong origin, stay local.
private final class IdentityHTTPFixture: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        let body: Data
        var mime = "application/json"
        var version: String?
    }
    private struct State {
        var replies: [Reply] = []
        var requests: [URLRequest] = []
    }
    private static let state = OSAllocatedUnfairLock(initialState: State())
    static var requests: [URLRequest] { state.withLock { $0.requests } }
    static func configure(_ replies: [Reply]) { state.withLock { $0 = .init(replies: replies) } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply: Reply? = Self.state.withLock {
            $0.requests.append(request)
            return $0.replies.isEmpty ? nil : $0.replies.removeFirst()
        }
        guard let reply, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        var headers = ["Content-Type": reply.mime, "Content-Length": String(reply.body.count)]
        headers["x-fusion-raven-identity"] = reply.version
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private actor IdentityWire: NativeHTTPTransport {
    struct Reply: Sendable {
        var status = 200
        let data: Data
        var mime = "application/json"
        var version: String?
        var redirected = false

        static func payload(_ identity: NativeAccountRavenIdentity) throws -> Self {
            .init(data: try JSONEncoder().encode(identity))
        }
    }

    private var replies: [Reply]
    private(set) var requests: [URLRequest] = []
    init(_ replies: [Reply]) { self.replies = replies }

    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> NativeHTTPResult {
        requests.append(request)
        guard !replies.isEmpty else { throw CancellationError() }
        let reply = replies.removeFirst()
        return .init(statusCode: reply.status, url: try XCTUnwrap(reply.redirected ? URL(string: "https://wrong.example.test") : request.url),
                     mimeType: reply.mime, data: reply.data, ravenIdentityVersion: reply.version)
    }
}

actor IdentityFixtureClient: NativeAccountRavenIdentityServing {
    private var profile: NativeAccountRavenIdentity
    private var png: Data?
    private var delayIdentity: Bool
    private var delayPicture = false
    private var offline = false
    private var denied = false
    private var olderServer = false
    private var pictureReplacement: NativeAccountRavenIdentity?
    private var pendingIdentity: CheckedContinuation<NativeAccountRavenIdentity, Never>?
    private var pendingPicture: CheckedContinuation<Data, Never>?
    private(set) var changes = 0
    var pictureIsWaiting: Bool { pendingPicture != nil }
    var identityIsWaiting: Bool { pendingIdentity != nil }

    init(_ profile: NativeAccountRavenIdentity, png: Data? = nil, delayIdentity: Bool = false) {
        self.profile = profile
        self.png = png
        self.delayIdentity = delayIdentity
    }
    func replace(_ next: NativeAccountRavenIdentity, delayPicture: Bool = false) { profile = next; self.delayPicture = delayPicture }
    func setOffline(_ value: Bool) { offline = value }
    func denyAccess() { denied = true }
    func setOlderServer(_ value: Bool) { olderServer = value }
    func replaceWhenPictureRequested(_ next: NativeAccountRavenIdentity) { pictureReplacement = next }
    func releasePicture() { pendingPicture?.resume(returning: png ?? Data()); pendingPicture = nil; delayPicture = false }
    func releaseIdentity() { pendingIdentity?.resume(returning: profile); pendingIdentity = nil; delayIdentity = false }

    func identity() async throws -> NativeAccountRavenIdentity {
        if denied { throw NativeAccountRavenError.server(status: 401, code: "request_failed") }
        if olderServer { throw NativeRavenIdentityError.serverWithoutIdentity }
        if offline { throw URLError(.notConnectedToInternet) }
        if delayIdentity { return await withCheckedContinuation { pendingIdentity = $0 } }
        return profile
    }

    func changeIdentity(_ change: NativeRavenIdentityChange, version: String) throws -> NativeAccountRavenIdentity {
        changes += 1
        guard profile.version == version else { throw NativeRavenIdentityError.changedElsewhere }
        switch change {
        case .rename(let name): profile = RavenIdentityFixture.profile(name: name == "Raven" ? nil : name, png: png)
        case .removePicture: png = nil; profile = RavenIdentityFixture.profile(name: profile.name)
        case .reset: png = nil; profile = RavenIdentityFixture.profile(name: nil)
        }
        return profile
    }

    func identityPicture(_ picture: NativeAccountRavenIdentity.Picture) async throws -> Data {
        if let pictureReplacement {
            profile = pictureReplacement
            self.pictureReplacement = nil
            throw NativeRavenIdentityError.pictureMissing
        }
        if delayPicture { return await withCheckedContinuation { pendingPicture = $0 } }
        return try XCTUnwrap(png)
    }

    func uploadIdentityPicture(_ png: Data, version: String) throws -> NativeAccountRavenIdentity {
        guard profile.version == version else { throw NativeRavenIdentityError.changedElsewhere }
        self.png = png
        profile = RavenIdentityFixture.profile(name: profile.name, png: png)
        return profile
    }
}

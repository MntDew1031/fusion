import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeChatGPTRegistrationStoreTests: XCTestCase {
    func testExplicitCreationAndRetirementPreserveHostAndNeverReuseRegistration() async throws {
        let lease = try fixture(), store = NativeChatGPTRegistrationStore(lease: lease)
        let absent = try await store.load()
        XCTAssertNil(absent)
        let first = try await store.createRegistration()
        let firstLoaded = try await store.load()
        var snapshot = try XCTUnwrap(firstLoaded)
        XCTAssertEqual(snapshot.hostID, first.hostID)
        XCTAssertEqual(snapshot.entry, .init(id: first.id, status: .pending))
        do { _ = try await store.createRegistration(); XCTFail("Pending registration replaced") }
        catch { XCTAssertEqual(error as? NativeChatGPTRegistrationError, .alreadyActive) }
        snapshot = try await store.markActive(id: first.id)
        XCTAssertEqual(snapshot.entry.status, .active)
        do { _ = try await store.createRegistration(); XCTFail("Active registration replaced") } catch {}
        _ = try await store.markRetired(id: first.id)
        let second = try await store.createRegistration()
        XCTAssertEqual(second.hostID, first.hostID)
        XCTAssertNotEqual(second.id, first.id)
        do { _ = try await store.markActive(id: first.id); XCTFail("Old reference retargeted") } catch {}
        let restoredStore = NativeChatGPTRegistrationStore(lease: lease)
        let restored = try await restoredStore.load()
        XCTAssertEqual(restored?.entry.id, second.id)
        XCTAssertEqual(restored?.entry.status, .pending, "Startup does not retire or activate a pending registration")
        XCTAssertEqual(lease.releaseAfterOwnedDrain(), .settled)
    }

    func testRetiredEntryReplacementHasNoLifetimeCountCap() async throws {
        let lease = try fixture(), store = NativeChatGPTRegistrationStore(lease: lease)
        var ids = Set<UUID>(), host: String?
        for _ in 0..<10 {
            let created = try await store.createRegistration()
            XCTAssertTrue(ids.insert(created.id).inserted)
            if let host { XCTAssertEqual(created.hostID, host) } else { host = created.hostID }
            _ = try await store.markRetired(id: created.id)
        }
        let bytes = try Data(contentsOf: lease.rootURL.appendingPathComponent(NativeChatGPTRegistrationStore.fileName))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["version", "hostID", "entry"])
        let entry = try XCTUnwrap(json["entry"] as? [String: Any])
        XCTAssertEqual(Set(entry.keys), ["id", "status"])
        XCTAssertLessThan(bytes.count, NativeChatGPTRegistrationStore.maximumBytes)
        XCTAssertEqual(lease.releaseAfterOwnedDrain(), .settled)
    }

    func testUnexpectedBytesOrMissingMetadataNeverReseedOrOverwrite() async throws {
        for missing in [false, true] {
            let lease = try fixture(), store = NativeChatGPTRegistrationStore(lease: lease)
            let first = try await store.createRegistration()
            _ = try await store.markRetired(id: first.id)
            let file = lease.rootURL.appendingPathComponent(NativeChatGPTRegistrationStore.fileName)
            let original = try Data(contentsOf: file)
            if missing { try FileManager.default.moveItem(at: file, to: lease.rootURL.appendingPathComponent("retained.json")) }
            else { try Data("foreign metadata".utf8).write(to: file) }
            do { _ = try await store.createRegistration(); XCTFail("Unexpected metadata was replaced") }
            catch { XCTAssertEqual(error as? NativeChatGPTRegistrationError, .changed) }
            if missing { XCTAssertFalse(FileManager.default.fileExists(atPath: file.path)) }
            else { XCTAssertEqual(try Data(contentsOf: file), Data("foreign metadata".utf8)) }
            // Restoring bytes outside the store cannot clear its poisoned snapshot.
            if !missing { try original.write(to: file) }
            do { _ = try await store.load(); XCTFail("Poisoned store recovered implicitly") } catch {}
            XCTAssertEqual(lease.releaseAfterOwnedDrain(), .settled)
        }
    }

    func testMalformedUnknownSecretDuplicateAndOversizeMetadataArePreserved() async throws {
        let host = "urn:uuid:" + UUID().uuidString, id = UUID().uuidString
        let valid = "{\"version\":1,\"hostID\":\"\(host)\",\"entry\":{\"id\":\"\(id)\",\"status\":\"retired\"}}"
        let fixtures = [
            Data("not json".utf8), Data(valid.replacingOccurrences(of: "\"version\":1", with: "\"version\":2").utf8),
            Data(valid.replacingOccurrences(of: "\"version\":1", with: "\"version\":1,\"version\":1").utf8),
            Data(valid.replacingOccurrences(of: "\"version\":1", with: "\"version\":1,\"access_token\":\"synthetic\"").utf8),
            Data(valid.replacingOccurrences(of: "retired", with: "unknown").utf8),
            Data(repeating: 32, count: NativeChatGPTRegistrationStore.maximumBytes + 1)
        ]
        for bytes in fixtures {
            let lease = try fixture()
            let file = lease.rootURL.appendingPathComponent(NativeChatGPTRegistrationStore.fileName)
            XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: bytes, attributes: [.posixPermissions: 0o600]))
            let store = NativeChatGPTRegistrationStore(lease: lease)
            do { _ = try await store.createRegistration(); XCTFail("Invalid document replaced") } catch {}
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            XCTAssertEqual(lease.releaseAfterOwnedDrain(), .settled)
        }
    }

    func testUnsafeMetadataModesLinksAndReleasedNamespaceAreRefused() async throws {
        for kind in ["mode", "symlink", "hardlink"] {
            let lease = try fixture(), file = lease.rootURL.appendingPathComponent(NativeChatGPTRegistrationStore.fileName)
            let foreign = lease.rootURL.appendingPathComponent("foreign.json"), bytes = Data("preserve".utf8)
            XCTAssertTrue(FileManager.default.createFile(atPath: foreign.path, contents: bytes, attributes: [.posixPermissions: 0o600]))
            if kind == "symlink" { try FileManager.default.createSymbolicLink(at: file, withDestinationURL: foreign) }
            else if kind == "hardlink" { XCTAssertEqual(Darwin.link(foreign.path, file.path), 0) }
            else { XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: bytes, attributes: [.posixPermissions: 0o644])) }
            let store = NativeChatGPTRegistrationStore(lease: lease)
            do { _ = try await store.createRegistration(); XCTFail("Unsafe metadata used") } catch {}
            XCTAssertEqual(try Data(contentsOf: foreign), bytes)
            XCTAssertEqual(lease.releaseAfterOwnedDrain(), .settled)
            do { _ = try await store.load(); XCTFail("Released lease authorized read") } catch {}
        }
    }

    func testUncertainCommitDoesNotPublishOrAllowAutomaticRetry() async throws {
        let lease = try fixture()
        let store = NativeChatGPTRegistrationStore(lease: lease, synchronize: { fd in
            var info = stat()
            guard fstat(fd, &info) == 0 else { return -1 }
            if info.st_mode & S_IFMT == S_IFDIR { errno = EIO; return -1 }
            return Darwin.fsync(fd)
        })
        do { _ = try await store.createRegistration(); XCTFail("Unconfirmed directory sync published") } catch {}
        do { _ = try await store.load(); XCTFail("Failed commit automatically recovered") }
        catch { XCTAssertEqual(error as? NativeChatGPTRegistrationError, .changed) }
        let restarted = NativeChatGPTRegistrationStore(lease: lease)
        let stored = try await restarted.load()
        XCTAssertEqual(stored?.entry.status, .pending, "Only explicit startup recovery may inspect uncertain committed bytes")
        XCTAssertEqual(lease.releaseAfterOwnedDrain(), .settled)
    }

    func testExactReadbackMismatchPoisonsStoreAndPreservesUnexpectedBytes() async throws {
        let lease = try fixture(), unexpected = Data("changed after rename".utf8)
        let store = NativeChatGPTRegistrationStore(lease: lease, synchronize: { directory in
            var info = stat()
            guard fstat(directory, &info) == 0 else { return -1 }
            if info.st_mode & S_IFMT == S_IFDIR {
                let fd = openat(directory, NativeChatGPTRegistrationStore.fileName, O_WRONLY | O_TRUNC | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { return -1 }
                let written = unexpected.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
                let closed = Darwin.close(fd)
                guard written == unexpected.count, closed == 0 else { return -1 }
            }
            return Darwin.fsync(directory)
        })
        do { _ = try await store.createRegistration(); XCTFail("Mismatched readback published") } catch {}
        do { _ = try await store.createRegistration(); XCTFail("Mismatched data was overwritten on retry") }
        catch { XCTAssertEqual(error as? NativeChatGPTRegistrationError, .changed) }
        XCTAssertEqual(try Data(contentsOf: lease.rootURL.appendingPathComponent(NativeChatGPTRegistrationStore.fileName)), unexpected)
        XCTAssertEqual(lease.releaseAfterOwnedDrain(), .settled)
    }

    func testMetadataCloseUncertaintyAlsoPoisonsNamespaceSettlement() async throws {
        let lease = try fixture()
        let store = NativeChatGPTRegistrationStore(lease: lease, closeDescriptor: { fd in
            _ = Darwin.close(fd); errno = EINTR; return -1
        })
        do { _ = try await store.createRegistration(); XCTFail("Uncertain staging close published") }
        catch { XCTAssertEqual(error as? NativeChatGPTNamespaceError, .cleanupIncomplete) }
        XCTAssertThrowsError(try lease.checkCurrent()) {
            XCTAssertEqual($0 as? NativeChatGPTNamespaceError, .cleanupIncomplete)
        }
        XCTAssertEqual(lease.releaseAfterOwnedDrain(), .ownershipUnknown)
        XCTAssertEqual(lease.releaseAfterOwnedDrain(), .ownershipUnknown)
    }

    private func fixture() throws -> NativeChatGPTNamespaceLease {
        let root = try disposablePath("fusion-siwc-registration")
        return try NativeChatGPTNamespaceLease(rootURL: root)
    }
}

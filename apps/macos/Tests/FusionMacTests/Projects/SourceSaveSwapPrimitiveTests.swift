import Darwin
import Foundation
import XCTest

/// Real local-APFS observations for one descriptor-relative candidate. A swap
/// success is not authority, expected-object CAS, durability or Save approval.
final class SourceSaveSwapPrimitiveTests: XCTestCase {
    func testCoordinatedFlaggedSwapExchangesTwoRegularObjectsAndExactBytes() throws {
        let fixture = try SwapFixture(); defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let sourceName = Data("source.txt".utf8), stageName = Data("stage.item".utf8)
        let sourceBytes = Data([0xEF, 0xBB, 0xBF]) + Data("old\r\n".utf8)
        let proposedBytes = Data("new\nlast\r\n".utf8)
        let source = try fixture.createFile(.source, sourceName, bytes: sourceBytes, mode: 0o755)
        let staged = try fixture.createFile(.stage, stageName, bytes: proposedBytes, mode: 0o600)
        let result = try fixture.coordinatedSwap(sourceName: sourceName, stageName: stageName)
        XCTAssertEqual(result.returnValue, 0, result.errorDescription)
        XCTAssertEqual(try fixture.object(.source, sourceName)?.identity, staged.identity)
        XCTAssertEqual(try fixture.object(.stage, stageName)?.identity, source.identity)
        XCTAssertEqual(try fixture.readFile(.source, sourceName), proposedBytes)
        XCTAssertEqual(try fixture.readFile(.stage, stageName), sourceBytes)
        XCTAssertEqual(try fixture.object(.source, sourceName)?.permissions, 0o600)
        XCTAssertEqual(try fixture.object(.stage, stageName)?.permissions, 0o755)
    }

    func testMissingSourceFailsWithoutCreatingItOrChangingStagedObject() throws {
        let fixture = try SwapFixture(); defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let sourceName = Data("missing-source.txt".utf8), stageName = Data("stage.item".utf8)
        fixture.reserve(.source, sourceName)
        let staged = try fixture.createFile(.stage, stageName, bytes: Data("proposed".utf8))
        let result = try fixture.coordinatedSwap(sourceName: sourceName, stageName: stageName)
        XCTAssertEqual(result.returnValue, -1)
        XCTAssertEqual(result.errorNumber, ENOENT)
        XCTAssertNil(try fixture.object(.source, sourceName))
        XCTAssertEqual(try fixture.object(.stage, stageName)?.identity, staged.identity)
        XCTAssertEqual(try fixture.readFile(.stage, stageName), Data("proposed".utf8))
    }

    func testMissingStageFailsWithoutChangingSourceOrCreatingStage() throws {
        let fixture = try SwapFixture(); defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let sourceName = Data("source.txt".utf8), stageName = Data("missing-stage.item".utf8)
        let source = try fixture.createFile(.source, sourceName, bytes: Data("original".utf8))
        fixture.reserve(.stage, stageName)
        let result = try fixture.coordinatedSwap(sourceName: sourceName, stageName: stageName)
        XCTAssertEqual(result.returnValue, -1)
        XCTAssertEqual(result.errorNumber, ENOENT)
        XCTAssertEqual(try fixture.object(.source, sourceName)?.identity, source.identity)
        XCTAssertEqual(try fixture.readFile(.source, sourceName), Data("original".utf8))
        XCTAssertNil(try fixture.object(.stage, stageName))
    }

    func testSourceLeafSymlinkObjectIsExchangedWithoutWritingVictimOrSameNameDecoy() throws {
        let fixture = try SwapFixture(); defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let sourceName = Data("source-link".utf8), stageName = Data("stage.item".utf8)
        let victimName = Data("source-victim.txt".utf8), victimBytes = Data("victim".utf8)
        let victim = try fixture.createFile(.source, victimName, bytes: victimBytes)
        let decoy = try fixture.createFile(.stage, victimName, bytes: Data("same-name-decoy".utf8))
        let link = try fixture.createSymlink(.source, sourceName, target: victimName)
        let staged = try fixture.createFile(.stage, stageName, bytes: Data("proposed".utf8))
        let result: SwapResult
        do {
            result = try fixture.coordinatedSwap(sourceName: sourceName, stageName: stageName)
            recordOutcome("S0B_SOURCE_LINK_COORDINATOR=exact-target")
        } catch SwapProbeError.accessorTargetChanged {
            recordOutcome("S0B_SOURCE_LINK_COORDINATOR=refused-remapped-target")
            XCTAssertEqual(try fixture.object(.source, sourceName)?.identity, link.identity)
            XCTAssertEqual(try fixture.object(.stage, stageName)?.identity, staged.identity)
            result = fixture.directSwap(sourceName: sourceName, stageName: stageName)
            recordOutcome("S0B_SOURCE_LINK_PRIMITIVE=descriptor-only-exchange")
        }
        XCTAssertEqual(result.returnValue, 0, result.errorDescription)
        XCTAssertEqual(try fixture.object(.source, sourceName)?.identity, staged.identity)
        XCTAssertEqual(try fixture.object(.source, sourceName)?.kind, .regular)
        XCTAssertEqual(try fixture.readFile(.source, sourceName), Data("proposed".utf8))
        XCTAssertEqual(try fixture.object(.stage, stageName)?.identity, link.identity)
        XCTAssertEqual(try fixture.object(.stage, stageName)?.kind, .symlink)
        XCTAssertEqual(try fixture.readLink(.stage, stageName), victimName)
        XCTAssertEqual(try fixture.object(.source, victimName)?.identity, victim.identity)
        XCTAssertEqual(try fixture.readFile(.source, victimName), victimBytes)
        XCTAssertEqual(try fixture.object(.stage, victimName)?.identity, decoy.identity)
        XCTAssertEqual(try fixture.readFile(.stage, victimName), Data("same-name-decoy".utf8))
    }

    func testStageLeafSymlinkObjectIsExchangedWithoutWritingVictimOrSameNameDecoy() throws {
        let fixture = try SwapFixture(); defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let sourceName = Data("source.txt".utf8), stageName = Data("stage-link".utf8)
        let victimName = Data("stage-victim.txt".utf8), victimBytes = Data("victim".utf8)
        let source = try fixture.createFile(.source, sourceName, bytes: Data("original".utf8))
        let decoy = try fixture.createFile(.source, victimName, bytes: Data("same-name-decoy".utf8))
        let victim = try fixture.createFile(.stage, victimName, bytes: victimBytes)
        let link = try fixture.createSymlink(.stage, stageName, target: victimName)
        let result = try fixture.coordinatedSwap(sourceName: sourceName, stageName: stageName)
        recordOutcome("S0B_STAGE_LINK_COORDINATOR=exact-target")
        XCTAssertEqual(result.returnValue, 0, result.errorDescription)
        XCTAssertEqual(try fixture.object(.source, sourceName)?.identity, link.identity)
        XCTAssertEqual(try fixture.object(.source, sourceName)?.kind, .symlink)
        XCTAssertEqual(try fixture.readLink(.source, sourceName), victimName)
        XCTAssertEqual(try fixture.object(.stage, stageName)?.identity, source.identity)
        XCTAssertEqual(try fixture.object(.stage, stageName)?.kind, .regular)
        XCTAssertEqual(try fixture.readFile(.stage, stageName), Data("original".utf8))
        XCTAssertEqual(try fixture.object(.stage, victimName)?.identity, victim.identity)
        XCTAssertEqual(try fixture.readFile(.stage, victimName), victimBytes)
        XCTAssertEqual(try fixture.object(.source, victimName)?.identity, decoy.identity)
        XCTAssertEqual(try fixture.readFile(.source, victimName), Data("same-name-decoy".utf8))
    }

    func testUnexpectedRegularSourceIsRetainedAtStageAndMustBeClassifiedAsIdentityConflict() throws {
        let fixture = try SwapFixture(); defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let sourceName = Data("source.txt".utf8), stageName = Data("stage.item".utf8)
        let originallyObserved = try fixture.createFile(.source, sourceName, bytes: Data("baseline".utf8))
        try fixture.removeOwnedFile(.source, sourceName, expecting: originallyObserved.identity)
        let unexpected = try fixture.createFile(.source, sourceName, bytes: Data("unexpected-external".utf8))
        let staged = try fixture.createFile(.stage, stageName, bytes: Data("proposed".utf8))
        XCTAssertNotEqual(unexpected.identity, originallyObserved.identity)
        let result = try fixture.coordinatedSwap(sourceName: sourceName, stageName: stageName)
        XCTAssertEqual(result.returnValue, 0, result.errorDescription)
        XCTAssertEqual(try fixture.object(.source, sourceName)?.identity, staged.identity)
        XCTAssertEqual(try fixture.readFile(.source, sourceName), Data("proposed".utf8))
        XCTAssertEqual(try fixture.object(.stage, stageName)?.identity, unexpected.identity)
        XCTAssertEqual(try fixture.readFile(.stage, stageName), Data("unexpected-external".utf8))
        XCTAssertNotEqual(try fixture.object(.stage, stageName)?.identity, originallyObserved.identity,
            "A successful syscall did not exchange the previously observed source object")
    }

    func testNonemptyDirectoryCanSwapWithFileAndCarriesKnownSentinelIntact() throws {
        let fixture = try SwapFixture(); defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let sourceName = Data("unexpected-directory".utf8), stageName = Data("stage.item".utf8)
        let sentinelName = Data("known-sentinel".utf8), sentinelBytes = Data("sentinel".utf8)
        let directory = try fixture.createDirectory(.source, sourceName,
            sentinelName: sentinelName, sentinelBytes: sentinelBytes)
        let staged = try fixture.createFile(.stage, stageName, bytes: Data("proposed".utf8))
        let result = try fixture.coordinatedSwap(sourceName: sourceName, stageName: stageName)
        if result.returnValue == 0 {
            recordOutcome("S0B_DIRECTORY_OUTCOME=file-directory-exchange")
            XCTAssertEqual(try fixture.object(.source, sourceName)?.identity, staged.identity)
            XCTAssertEqual(try fixture.readFile(.source, sourceName), Data("proposed".utf8))
            XCTAssertEqual(try fixture.object(.stage, stageName)?.identity, directory.identity)
            XCTAssertEqual(try fixture.readNestedFile(.stage, stageName, sentinelName), sentinelBytes)
        } else {
            recordOutcome("S0B_DIRECTORY_OUTCOME=primitive-refusal")
            XCTAssertNotEqual(result.errorNumber, 0)
            XCTAssertEqual(try fixture.object(.source, sourceName)?.identity, directory.identity)
            XCTAssertEqual(try fixture.readNestedFile(.source, sourceName, sentinelName), sentinelBytes)
            XCTAssertEqual(try fixture.object(.stage, stageName)?.identity, staged.identity)
            XCTAssertEqual(try fixture.readFile(.stage, stageName), Data("proposed".utf8))
        }
    }

    func testRawNonUTF8NamesUseOriginalBytesOrRecordExactFilesystemRejectionWithoutFallback() throws {
        let fixture = try SwapFixture(); defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let sourceName = Data([0x72, 0x61, 0x77, 0x2D, 0xFF])
        let stageName = Data([0x73, 0x74, 0x61, 0x67, 0x65, 0x2D, 0xFE])
        fixture.reserve(.source, sourceName); fixture.reserve(.stage, stageName)
        switch fixture.tryCreateRawFile(.source, sourceName, bytes: Data("original".utf8)) {
        case .failure(let errorNumber):
            recordOutcome("S0B_RAW_OUTCOME=source-eilseq")
            XCTAssertEqual(errorNumber, EILSEQ, "Do not decode, normalize or escape a rejected raw name")
            XCTAssertNil(try fixture.object(.source, sourceName)); XCTAssertNil(try fixture.object(.stage, stageName))
        case .success(let source):
            switch fixture.tryCreateRawFile(.stage, stageName, bytes: Data("proposed".utf8)) {
            case .failure(let errorNumber):
                recordOutcome("S0B_RAW_OUTCOME=stage-eilseq")
                XCTAssertEqual(errorNumber, EILSEQ, "Do not retry a rejected raw stage name with decoded bytes")
                XCTAssertEqual(try fixture.object(.source, sourceName)?.identity, source.identity)
                XCTAssertNil(try fixture.object(.stage, stageName))
            case .success(let staged):
                recordOutcome("S0B_RAW_OUTCOME=exact-raw-exchange")
                let result = fixture.directSwap(sourceName: sourceName, stageName: stageName)
                XCTAssertEqual(result.returnValue, 0, result.errorDescription)
                XCTAssertEqual(try fixture.object(.source, sourceName)?.identity, staged.identity)
                XCTAssertEqual(try fixture.object(.stage, stageName)?.identity, source.identity)
                XCTAssertEqual(try fixture.readFile(.source, sourceName), Data("proposed".utf8))
                XCTAssertEqual(try fixture.readFile(.stage, stageName), Data("original".utf8))
            }
        }
    }

    func testReadOnlyOwnedSourceParentDeniesTheRealSwapWithoutChangingEndpoints() throws {
        guard geteuid() != 0 else { throw XCTSkip("A privileged effective UID cannot prove mode-bit denial") }
        let fixture = try SwapFixture(); defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let sourceName = Data("source.txt".utf8), stageName = Data("stage.item".utf8)
        let sourceBytes = Data("original".utf8), stageBytes = Data("proposed".utf8)
        let source = try fixture.createFile(.source, sourceName, bytes: sourceBytes)
        let stage = try fixture.createFile(.stage, stageName, bytes: stageBytes)

        do {
            try fixture.makeSourceParentReadOnly()
        } catch let error as POSIXError
            where error.code == .EACCES || error.code == .EPERM {
            recordOutcome("S0E_PERMISSION_SETUP=unsupported-errno-\(error.code.rawValue)")
            throw XCTSkip("The owned source-parent mode could not be changed")
        }
        XCTAssertEqual(try fixture.sourceParentObservation().permissions, 0o555)

        var accessorCount = 0, directSwapCount = 0
        let result = try fixture.coordinatedSwap(
            sourceName: sourceName,
            stageName: stageName,
            onAccessor: { accessorCount += 1 },
            onDirectSwap: { directSwapCount += 1 }
        )
        XCTAssertEqual(accessorCount, 1)
        XCTAssertEqual(directSwapCount, 1)
        XCTAssertEqual(result.returnValue, -1)
        XCTAssertTrue(result.errorNumber == EACCES || result.errorNumber == EPERM,
            result.errorDescription)
        XCTAssertEqual(try fixture.object(.source, sourceName)?.identity, source.identity)
        XCTAssertEqual(try fixture.object(.source, sourceName)?.kind, .regular)
        XCTAssertEqual(try fixture.readFile(.source, sourceName), sourceBytes)
        XCTAssertEqual(try fixture.object(.stage, stageName)?.identity, stage.identity)
        XCTAssertEqual(try fixture.object(.stage, stageName)?.kind, .regular)
        XCTAssertEqual(try fixture.readFile(.stage, stageName), stageBytes)
        recordOutcome("S0E_PERMISSION_REFUSAL=accessor-1-swap-errno-\(result.errorNumber)")
    }

    func testPreCancelledCoordinatorReturnsUserCancelledWithoutAccessorOrSwap() throws {
        let fixture = try SwapFixture(); defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let sourceName = Data("source.txt".utf8), stageName = Data("stage.item".utf8)
        let sourceBytes = Data("original".utf8), stageBytes = Data("proposed".utf8)
        let source = try fixture.createFile(.source, sourceName, bytes: sourceBytes)
        let stage = try fixture.createFile(.stage, stageName, bytes: stageBytes)
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.cancel()

        var accessorCount = 0, directSwapCount = 0
        do {
            _ = try fixture.coordinatedSwap(
                sourceName: sourceName,
                stageName: stageName,
                coordinator: coordinator,
                onAccessor: { accessorCount += 1 },
                onDirectSwap: { directSwapCount += 1 }
            )
            XCTFail("A pre-cancelled coordinator must refuse before its accessor")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, NSCocoaErrorDomain)
            XCTAssertEqual(error.code, NSUserCancelledError)
        }
        XCTAssertEqual(accessorCount, 0)
        XCTAssertEqual(directSwapCount, 0)
        XCTAssertEqual(try fixture.object(.source, sourceName)?.identity, source.identity)
        XCTAssertEqual(try fixture.object(.source, sourceName)?.kind, .regular)
        XCTAssertEqual(try fixture.readFile(.source, sourceName), sourceBytes)
        XCTAssertEqual(try fixture.object(.stage, stageName)?.identity, stage.identity)
        XCTAssertEqual(try fixture.object(.stage, stageName)?.kind, .regular)
        XCTAssertEqual(try fixture.readFile(.stage, stageName), stageBytes)
        recordOutcome("S0E_PRE_CANCEL=cancelled-accessor-0-swap-0")
    }
}

private final class SwapFixture {
    enum Parent: Hashable { case source, stage }
    static let swapFlags = UInt32(RENAME_SWAP | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)

    let rootURL: URL
    let replacementURL: URL
    private var sourceFD: Int32
    private var stageFD: Int32
    private var knownNames: [Parent: Set<Data>] = [.source: [], .stage: []]
    private var ownedIdentities: Set<ObjectIdentity> = []
    private var ownedLinks: [ObjectIdentity: Data] = [:]
    private var ownedDirectories: [ObjectIdentity: (sentinelName: Data, sentinelIdentity: ObjectIdentity)] = [:]
    private var sourceParentModeRestoration: (identity: ObjectIdentity, mode: mode_t)?
    private var cleaned = false

    init() throws {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.resolvingSymlinksInPath()
        var template = Array(base.appendingPathComponent("fusion-source-swap-probe.XXXXXX").path.utf8CString)
        guard let created = Darwin.mkdtemp(&template) else { throw POSIXError.current }
        rootURL = URL(fileURLWithPath: String(cString: created), isDirectory: true)
        sourceFD = Darwin.open(rootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard sourceFD >= 0 else {
            let error = POSIXError.current; _ = Darwin.rmdir(rootURL.path); throw error
        }
        var replacement: URL?
        var openedStage: Int32 = -1
        do {
            replacement = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                appropriateFor: rootURL.appendingPathComponent("source.txt"), create: true)
            guard let replacement, (try manager.contentsOfDirectory(atPath: replacement.path)).isEmpty else {
                throw SwapProbeError.unownedEntry
            }
            openedStage = Darwin.open(replacement.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard openedStage >= 0 else { throw POSIXError.current }
            let sourceParent = try fdObservation(sourceFD), stageParent = try fdObservation(openedStage)
            guard sourceParent.kind == .directory, stageParent.kind == .directory,
                  sourceParent.identity != stageParent.identity,
                  sourceParent.identity.device == stageParent.identity.device else {
                throw SwapProbeError.invalidParents
            }
        } catch {
            if openedStage >= 0 { Darwin.close(openedStage) }
            if let replacement, (try? manager.contentsOfDirectory(atPath: replacement.path).isEmpty) == true {
                _ = Darwin.rmdir(replacement.path)
            }
            Darwin.close(sourceFD); _ = Darwin.rmdir(rootURL.path)
            throw error
        }
        replacementURL = replacement!
        stageFD = openedStage
    }

    func assertLocalAPFS() throws {
        let values = try rootURL.resourceValues(forKeys: [.volumeIsLocalKey, .volumeLocalizedFormatDescriptionKey])
        guard values.volumeIsLocal == true,
              values.volumeLocalizedFormatDescription?.lowercased().contains("apfs") == true else {
            throw XCTSkip("Real swap evidence requires local APFS")
        }
    }

    func reserve(_ parent: Parent, _ name: Data) {
        precondition((try? validate(name)) != nil)
        knownNames[parent, default: []].insert(name)
    }

    func createFile(_ parent: Parent, _ name: Data, bytes: Data, mode: mode_t = 0o600) throws -> ObjectObservation {
        reserve(parent, name)
        return try createRawFile(parent, name, bytes: bytes, mode: mode)
    }

    func tryCreateRawFile(_ parent: Parent, _ name: Data, bytes: Data) -> RawCreation {
        do { return .success(try createRawFile(parent, name, bytes: bytes, mode: 0o600)) }
        catch let error as POSIXError { return .failure(error.code.rawValue) }
        catch { return .failure(EIO) }
    }

    func createSymlink(_ parent: Parent, _ name: Data, target: Data) throws -> ObjectObservation {
        reserve(parent, name); try validate(target)
        let result = withNames(name, target) { rawName, rawTarget in
            Darwin.symlinkat(rawTarget, fd(parent), rawName)
        }
        guard result == 0 else { throw POSIXError.current }
        let created = try requiredObject(parent, name)
        guard created.kind == .symlink else { throw SwapProbeError.wrongKind }
        ownedIdentities.insert(created.identity); ownedLinks[created.identity] = target
        return created
    }

    func createDirectory(_ parent: Parent, _ name: Data,
                         sentinelName: Data, sentinelBytes: Data) throws -> ObjectObservation {
        reserve(parent, name); try validate(sentinelName)
        let result = withName(name) { Darwin.mkdirat(fd(parent), $0, 0o700) }
        guard result == 0 else { throw POSIXError.current }
        let directory = try requiredObject(parent, name)
        guard directory.kind == .directory else { throw SwapProbeError.wrongKind }
        ownedIdentities.insert(directory.identity)
        let directoryFD = try openDirectory(parent, name); defer { Darwin.close(directoryFD) }
        let sentinel = try writeNewFile(directoryFD, sentinelName, bytes: sentinelBytes, mode: 0o600)
        ownedIdentities.insert(sentinel.identity)
        ownedDirectories[directory.identity] = (sentinelName, sentinel.identity)
        return directory
    }

    func removeOwnedFile(_ parent: Parent, _ name: Data, expecting identity: ObjectIdentity) throws {
        guard try requiredObject(parent, name).identity == identity, ownedIdentities.contains(identity) else {
            throw SwapProbeError.unownedEntry
        }
        let result = withName(name) { Darwin.unlinkat(fd(parent), $0, 0) }
        guard result == 0 else { throw POSIXError.current }
    }

    func coordinatedSwap(
        sourceName: Data,
        stageName: Data,
        coordinator suppliedCoordinator: NSFileCoordinator? = nil,
        onAccessor: (() -> Void)? = nil,
        onDirectSwap: (() -> Void)? = nil
    ) throws -> SwapResult {
        try validate(sourceName); try validate(stageName)
        guard let sourceLeaf = String(data: sourceName, encoding: .utf8),
              Data(sourceLeaf.utf8) == sourceName else { throw SwapProbeError.invalidName }
        let sourceURL = rootURL.appendingPathComponent(sourceLeaf)
        let sourceParentIdentity = try fdObservation(sourceFD).identity
        let coordinator = suppliedCoordinator ?? NSFileCoordinator(filePresenter: nil)
        var coordinatorError: NSError?, observed: Result<SwapResult, Error>?
        coordinator.coordinate(writingItemAt: sourceURL, options: [], error: &coordinatorError) { accessorURL in
            onAccessor?()
            observed = Result {
                guard let accessorLeaf = accessorURL.lastPathComponent.data(using: .utf8),
                      accessorLeaf == sourceName else { throw SwapProbeError.accessorTargetChanged }
                let accessorParent = Darwin.open(accessorURL.deletingLastPathComponent().path,
                    O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard accessorParent >= 0 else { throw POSIXError.current }
                defer { Darwin.close(accessorParent) }
                guard try fdObservation(accessorParent).identity == sourceParentIdentity else {
                    throw SwapProbeError.accessorTargetChanged
                }
                onDirectSwap?()
                return directSwap(sourceName: sourceName, stageName: stageName)
            }
        }
        if let coordinatorError { throw coordinatorError }
        guard let observed else { throw SwapProbeError.accessorNotInvoked }
        return try observed.get()
    }

    func sourceParentObservation() throws -> ObjectObservation {
        try fdObservation(sourceFD)
    }

    func makeSourceParentReadOnly() throws {
        guard sourceParentModeRestoration == nil else { throw SwapProbeError.invalidParents }
        let before = try fdObservation(sourceFD)
        guard before.kind == .directory, before.owner == geteuid() else {
            throw SwapProbeError.invalidParents
        }
        sourceParentModeRestoration = (before.identity, before.permissions)
        guard Darwin.fchmod(sourceFD, 0o555) == 0 else { throw POSIXError.current }
        let after = try fdObservation(sourceFD)
        guard after.identity == before.identity, after.kind == .directory,
              after.owner == geteuid(), after.permissions == 0o555 else {
            throw SwapProbeError.invalidParents
        }
    }

    func directSwap(sourceName: Data, stageName: Data) -> SwapResult {
        let returned = withNames(sourceName, stageName) { source, stage in
            Darwin.renameatx_np(sourceFD, source, stageFD, stage, Self.swapFlags)
        }
        return SwapResult(returnValue: returned, errorNumber: returned == 0 ? 0 : errno)
    }

    func object(_ parent: Parent, _ name: Data) throws -> ObjectObservation? {
        try validate(name)
        var status = Darwin.stat()
        let result = withName(name) { Darwin.fstatat(fd(parent), $0, &status, AT_SYMLINK_NOFOLLOW) }
        if result == -1, errno == ENOENT { return nil }
        guard result == 0 else { throw POSIXError.current }
        return observation(status)
    }

    func readFile(_ parent: Parent, _ name: Data) throws -> Data {
        try validate(name)
        let descriptor = withName(name) { Darwin.openat(fd(parent), $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard descriptor >= 0 else { throw POSIXError.current }
        defer { Darwin.close(descriptor) }
        guard try fdObservation(descriptor).kind == .regular else { throw SwapProbeError.wrongKind }
        return try readBounded(descriptor)
    }

    func readLink(_ parent: Parent, _ name: Data) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: 1_024)
        let count = withName(name) { raw in
            buffer.withUnsafeMutableBytes { Darwin.readlinkat(fd(parent), raw, $0.baseAddress, $0.count) }
        }
        guard count >= 0 else { throw POSIXError.current }
        return Data(buffer.prefix(count))
    }

    func readNestedFile(_ parent: Parent, _ directoryName: Data, _ fileName: Data) throws -> Data {
        let directoryFD = try openDirectory(parent, directoryName); defer { Darwin.close(directoryFD) }
        let descriptor = withName(fileName) { Darwin.openat(directoryFD, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else { throw POSIXError.current }
        defer { Darwin.close(descriptor) }
        return try readBounded(descriptor)
    }

    func cleanup() throws {
        guard !cleaned else { return }
        cleaned = true
        var cleanupError: Error?
        do {
            try restoreSourceParentModeIfNeeded()
            try cleanParent(.source)
            try cleanParent(.stage)
        } catch { cleanupError = error }
        Darwin.close(sourceFD); Darwin.close(stageFD)
        if cleanupError == nil {
            guard Darwin.rmdir(rootURL.path) == 0 else { throw POSIXError.current }
            guard Darwin.rmdir(replacementURL.path) == 0 else { throw POSIXError.current }
        }
        if let cleanupError { throw cleanupError }
    }

    private func restoreSourceParentModeIfNeeded() throws {
        guard let restoration = sourceParentModeRestoration else { return }
        let before = try fdObservation(sourceFD)
        guard before.identity == restoration.identity, before.kind == .directory,
              before.owner == geteuid() else { throw SwapProbeError.invalidParents }
        guard Darwin.fchmod(sourceFD, restoration.mode) == 0 else { throw POSIXError.current }
        let after = try fdObservation(sourceFD)
        guard after.identity == restoration.identity, after.kind == .directory,
              after.owner == geteuid(), after.permissions == restoration.mode else {
            throw SwapProbeError.invalidParents
        }
        sourceParentModeRestoration = nil
    }

    private func createRawFile(_ parent: Parent, _ name: Data, bytes: Data, mode: mode_t) throws -> ObjectObservation {
        try validate(name)
        let created = try writeNewFile(fd(parent), name, bytes: bytes, mode: mode)
        ownedIdentities.insert(created.identity)
        return created
    }

    private func writeNewFile(_ parentFD: Int32, _ name: Data, bytes: Data, mode: mode_t) throws -> ObjectObservation {
        let descriptor = withName(name) {
            Darwin.openat(parentFD, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        }
        guard descriptor >= 0 else { throw POSIXError.current }
        do {
            var offset = 0
            try bytes.withUnsafeBytes { raw in
                while offset < raw.count {
                    let written = Darwin.write(descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                    guard written > 0 else { throw POSIXError.current }
                    offset += written
                }
            }
            guard Darwin.fsync(descriptor) == 0 else { throw POSIXError.current }
            let result = try fdObservation(descriptor)
            Darwin.close(descriptor)
            return result
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    private func cleanParent(_ parent: Parent) throws {
        let actualNames = try directoryNames(fd(parent))
        let expected = knownNames[parent, default: []]
        guard actualNames.isSubset(of: expected) else { throw SwapProbeError.unownedEntry }
        for name in actualNames {
            let current = try requiredObject(parent, name)
            guard ownedIdentities.contains(current.identity) else { throw SwapProbeError.unownedEntry }
            switch current.kind {
            case .regular:
                guard withName(name, { Darwin.unlinkat(fd(parent), $0, 0) }) == 0 else { throw POSIXError.current }
            case .symlink:
                guard let target = ownedLinks[current.identity], try readLink(parent, name) == target else {
                    throw SwapProbeError.unownedEntry
                }
                guard withName(name, { Darwin.unlinkat(fd(parent), $0, 0) }) == 0 else { throw POSIXError.current }
            case .directory:
                guard let owned = ownedDirectories[current.identity] else { throw SwapProbeError.unownedEntry }
                do {
                    let nestedFD = try openDirectory(parent, name); defer { Darwin.close(nestedFD) }
                    guard try directoryNames(nestedFD) == Set([owned.sentinelName]) else { throw SwapProbeError.unownedEntry }
                    var sentinelStatus = Darwin.stat()
                    guard withName(owned.sentinelName, { Darwin.fstatat(nestedFD, $0, &sentinelStatus, AT_SYMLINK_NOFOLLOW) }) == 0,
                          observation(sentinelStatus).identity == owned.sentinelIdentity,
                          observation(sentinelStatus).kind == .regular else { throw SwapProbeError.unownedEntry }
                    guard withName(owned.sentinelName, { Darwin.unlinkat(nestedFD, $0, 0) }) == 0 else { throw POSIXError.current }
                }
                guard withName(name, { Darwin.unlinkat(fd(parent), $0, AT_REMOVEDIR) }) == 0 else { throw POSIXError.current }
            case .other:
                throw SwapProbeError.unownedEntry
            }
        }
    }

    private func openDirectory(_ parent: Parent, _ name: Data) throws -> Int32 {
        let opened = withName(name) { Darwin.openat(fd(parent), $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard opened >= 0 else { throw POSIXError.current }
        return opened
    }

    private func requiredObject(_ parent: Parent, _ name: Data) throws -> ObjectObservation {
        guard let value = try object(parent, name) else { throw SwapProbeError.missingOwnedEntry }
        return value
    }

    private func fd(_ parent: Parent) -> Int32 { parent == .source ? sourceFD : stageFD }
}

private enum ObjectKind: Equatable { case regular, directory, symlink, other }

private enum RawCreation {
    case success(ObjectObservation), failure(Int32)
}

private struct ObjectIdentity: Hashable {
    let device: UInt64
    let inode: UInt64
}

private struct ObjectObservation {
    let identity: ObjectIdentity
    let kind: ObjectKind
    let permissions: mode_t
    let owner: uid_t
}

private struct SwapResult {
    let returnValue: Int32
    let errorNumber: Int32
    var errorDescription: String { "renameatx_np returned \(returnValue), errno \(errorNumber)" }
}

private enum SwapProbeError: Error {
    case accessorNotInvoked, accessorTargetChanged, invalidName, invalidParents, missingOwnedEntry, unownedEntry, wrongKind
}

private extension POSIXError {
    static var current: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

private func validate(_ name: Data) throws {
    guard !name.isEmpty, name.count <= Int(NAME_MAX), name != Data(".".utf8), name != Data("..".utf8),
          !name.contains(0), !name.contains(UInt8(ascii: "/")) else { throw SwapProbeError.invalidName }
}

private func withName<T>(_ name: Data, _ body: (UnsafePointer<CChar>) throws -> T) rethrows -> T {
    var bytes = name.map { CChar(bitPattern: $0) }; bytes.append(0)
    return try bytes.withUnsafeBufferPointer { try body($0.baseAddress!) }
}

private func withNames<T>(_ first: Data, _ second: Data,
                          _ body: (UnsafePointer<CChar>, UnsafePointer<CChar>) throws -> T) rethrows -> T {
    try withName(first) { firstName in try withName(second) { secondName in try body(firstName, secondName) } }
}

private func observation(_ status: Darwin.stat) -> ObjectObservation {
    let masked = status.st_mode & S_IFMT
    let kind: ObjectKind = masked == S_IFREG ? .regular : masked == S_IFDIR ? .directory : masked == S_IFLNK ? .symlink : .other
    return ObjectObservation(identity: ObjectIdentity(device: UInt64(status.st_dev), inode: UInt64(status.st_ino)),
        kind: kind, permissions: status.st_mode & 0o7777, owner: status.st_uid)
}

private func fdObservation(_ fd: Int32) throws -> ObjectObservation {
    var status = Darwin.stat()
    guard Darwin.fstat(fd, &status) == 0 else { throw POSIXError.current }
    return observation(status)
}

private func readBounded(_ fd: Int32) throws -> Data {
    var result = Data(), buffer = [UInt8](repeating: 0, count: 4_096)
    while true {
        let count = Darwin.read(fd, &buffer, buffer.count)
        guard count >= 0 else { throw POSIXError.current }
        if count == 0 { return result }
        guard result.count <= 1_048_576 - count else { throw SwapProbeError.wrongKind }
        result.append(contentsOf: buffer.prefix(count))
    }
}

private func directoryNames(_ fd: Int32) throws -> Set<Data> {
    let duplicate = Darwin.dup(fd)
    guard duplicate >= 0, let directory = Darwin.fdopendir(duplicate) else {
        if duplicate >= 0 { Darwin.close(duplicate) }
        throw POSIXError.current
    }
    defer { Darwin.closedir(directory) }
    var names: Set<Data> = []
    while let entry = Darwin.readdir(directory) {
        let name = withUnsafePointer(to: &entry.pointee.d_name) {
            $0.withMemoryRebound(to: UInt8.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                Data(bytes: $0, count: Int(entry.pointee.d_namlen))
            }
        }
        if name != Data(".".utf8), name != Data("..".utf8) { names.insert(name) }
    }
    return names
}

private func recordOutcome(_ label: String) {
    // Constant, content-free branch evidence. Never include names or paths.
    print(label)
}

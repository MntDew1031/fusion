import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeLocalWorkerTaskSnapshotTests: XCTestCase {
    func testPrivateCheckoutParentKeepsAnOwnedPrivateDescriptor() throws {
        let fixture = try SnapshotFixture(); defer { fixture.remove() }
        let parent = try NativeLocalWorkerPrivateCheckoutParent.open(root: fixture.privateParent)
        try parent.validate()
        XCTAssertEqual(parent.root.lastPathComponent, "private")
        XCTAssertGreaterThanOrEqual(parent.descriptor, 0)
    }

    func testPrivateCheckoutParentRejectsWorldReadableRoot() throws {
        let fixture = try SnapshotFixture(); defer { fixture.remove() }
        XCTAssertEqual(chmod(fixture.privateParent.path, 0o755), 0)
        XCTAssertThrowsError(try NativeLocalWorkerPrivateCheckoutParent.open(root: fixture.privateParent)) {
            XCTAssertEqual($0 as? NativeLocalWorkerPrivateCheckoutParent.Failure, .invalidRoot)
        }
    }

    func testSnapshotCopiesIndependentRegularAndGitControlInodes() throws {
        let fixture = try SnapshotFixture(); defer { fixture.remove() }
        let source = try fixture.makeRepository()
        let sourceDescriptor = open(source.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(sourceDescriptor, 0); defer { Darwin.close(sourceDescriptor) }
        let privateDescriptor = open(fixture.privateParent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(privateDescriptor, 0); defer { Darwin.close(privateDescriptor) }
        let snapshot = try NativeLocalWorkerTaskSnapshot.create(taskID: fixture.taskID,
                                                                 sourceDescriptor: sourceDescriptor,
                                                                 privateParentDescriptor: privateDescriptor)
        try snapshot.validate()
        let checkoutParent = try NativeLocalWorkerPrivateCheckoutParent.open(root: fixture.privateParent)
        let checkout = try NativeLocalWorkerPrivateCheckout.open(parent: checkoutParent, snapshot: snapshot)
        try checkout.validate(initialHead: true)
        XCTAssertGreaterThanOrEqual(checkout.descriptor, 0)

        XCTAssertNotEqual(try identity(source), try identity(snapshot.root))
        XCTAssertNotEqual(try identity(source.appendingPathComponent(".git", isDirectory: true)),
                          try identity(snapshot.root.appendingPathComponent(".git", isDirectory: true)))
        XCTAssertNotEqual(try identity(source.appendingPathComponent(".git/HEAD")),
                          try identity(snapshot.root.appendingPathComponent(".git/HEAD")))
        XCTAssertNotEqual(try identity(source.appendingPathComponent("README.md")),
                          try identity(snapshot.root.appendingPathComponent("README.md")))

        let original = try Data(contentsOf: source.appendingPathComponent("README.md"))
        try Data("worker-only\n".utf8).write(to: snapshot.root.appendingPathComponent("README.md"))
        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("README.md")), original)
        XCTAssertEqual(NativeLocalWorkerTaskSnapshot.branchName(for: fixture.taskID),
                       "codex/local-worker-00000000-0000-0000-0000-000000000001")
    }

    func testRetainedCheckoutRejectsAReplacementAtTheTaskPath() throws {
        let fixture = try SnapshotFixture(); defer { fixture.remove() }
        let source = try fixture.makeRepository()
        let sourceDescriptor = open(source.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(sourceDescriptor, 0); defer { Darwin.close(sourceDescriptor) }
        let parent = try NativeLocalWorkerPrivateCheckoutParent.open(root: fixture.privateParent)
        let snapshot = try NativeLocalWorkerTaskSnapshot.create(taskID: fixture.taskID,
                                                                 sourceDescriptor: sourceDescriptor,
                                                                 privateParentDescriptor: parent.descriptor)
        let checkout = try NativeLocalWorkerPrivateCheckout.open(parent: parent, snapshot: snapshot)

        let held = fixture.root.appendingPathComponent("held", isDirectory: true)
        XCTAssertEqual(rename(snapshot.root.path, held.path), 0)
        XCTAssertEqual(mkdir(snapshot.root.path, 0o700), 0)

        XCTAssertThrowsError(try checkout.validate()) {
            XCTAssertEqual($0 as? NativeLocalWorkerPrivateCheckout.Failure, .replaced)
        }
    }

    func testRecoveryReopensOnlyTheExactPersistedPrivateCheckoutWitness() throws {
        let fixture = try SnapshotFixture()
        defer { fixture.remove() }
        let source = try fixture.makeRepository()
        let sourceDescriptor = open(source.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(sourceDescriptor, 0); defer { Darwin.close(sourceDescriptor) }
        let parent = try NativeLocalWorkerPrivateCheckoutParent.open(root: fixture.privateParent)
        let snapshot = try NativeLocalWorkerTaskSnapshot.create(taskID: fixture.taskID,
                                                                 sourceDescriptor: sourceDescriptor,
                                                                 privateParentDescriptor: parent.descriptor)
        let witness = NativeLocalWorkerTaskStore.WorktreeSnapshot.CheckoutWitness(snapshot: snapshot)
        try witness.validate()

        let reopened = try NativeLocalWorkerPrivateCheckout.reopen(parent: parent, taskID: fixture.taskID,
                                                                     witness: witness)
        try reopened.validate()

        let held = fixture.privateParent.appendingPathComponent("held-" + UUID().uuidString, isDirectory: true)
        XCTAssertEqual(rename(snapshot.root.path, held.path), 0)
        XCTAssertEqual(mkdir(snapshot.root.path, 0o700), 0)
        XCTAssertThrowsError(try NativeLocalWorkerPrivateCheckout.reopen(parent: parent, taskID: fixture.taskID,
                                                                           witness: witness)) {
            XCTAssertEqual($0 as? NativeLocalWorkerPrivateCheckout.Failure, .replaced)
        }
    }

    func testExplicitHomeVolumeAnchorReopensExactCheckoutAfterDeviceDrift() async throws {
        let fixture = try SnapshotFixture()
        defer { fixture.remove() }
        let source = try fixture.makeRepository()
        let sourceDescriptor = open(source.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(sourceDescriptor, 0)
        defer { Darwin.close(sourceDescriptor) }
        let parent = try NativeLocalWorkerPrivateCheckoutParent.open(root: fixture.privateParent)
        let current = try NativeLocalWorkerTaskSnapshot.create(
            taskID: fixture.taskID,
            sourceDescriptor: sourceDescriptor,
            privateParentDescriptor: parent.descriptor
        )
        func drifted(_ identity: NativeLocalWorkerTaskSnapshot.Identity) -> NativeLocalWorkerTaskSnapshot.Identity {
            .init(device: identity.device + 2, inode: identity.inode, generation: identity.generation,
                  mode: identity.mode, owner: identity.owner, links: identity.links, flags: identity.flags)
        }
        let persisted = NativeLocalWorkerTaskSnapshot.Snapshot(
            taskID: current.taskID,
            root: current.root,
            rootIdentity: drifted(current.rootIdentity),
            gitIdentity: drifted(current.gitIdentity),
            headIdentity: drifted(current.headIdentity)
        )
        let witness = NativeLocalWorkerTaskStore.WorktreeSnapshot.CheckoutWitness(snapshot: persisted)
        XCTAssertThrowsError(try NativeLocalWorkerPrivateCheckout.reopen(
            parent: parent, taskID: fixture.taskID, witness: witness
        ))

        let storeRoot = fixture.root.appendingPathComponent("rebind-store", isDirectory: true)
        _ = try NativeLocalWorkerTaskStore(rootURL: storeRoot)
        let bindingURL = storeRoot.appendingPathComponent(".tasks-v1.binding")
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: bindingURL)) as? [String: Any]
        )
        let priorDevice = NSNumber(value: current.rootIdentity.device + 2)
        var directory = try XCTUnwrap(object["directory"] as? [String: Any])
        directory["device"] = priorDevice
        object["directory"] = directory
        var binding = try XCTUnwrap(object["binding"] as? [String: Any])
        binding["device"] = priorDevice
        object["binding"] = binding
        var members = try XCTUnwrap(object["members"] as? [String: Any])
        for name in members.keys {
            var identity = try XCTUnwrap(members[name] as? [String: Any])
            identity["device"] = priorDevice
            members[name] = identity
        }
        object["members"] = members
        var bytes = try JSONSerialization.data(withJSONObject: object,
                                                options: [.sortedKeys, .withoutEscapingSlashes])
        bytes.append(10)
        let bindingDescriptor = open(bindingURL.path, O_WRONLY | O_TRUNC | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(bindingDescriptor, 0)
        defer { Darwin.close(bindingDescriptor) }
        XCTAssertEqual(bytes.withUnsafeBytes { Darwin.write(bindingDescriptor, $0.baseAddress, $0.count) }, bytes.count)
        XCTAssertEqual(fsync(bindingDescriptor), 0)
        try NativeLocalWorkerTaskStore.authorizeLegacyDeviceRebind(rootURL: storeRoot)
        let recoveredStore = try NativeLocalWorkerTaskStore(rootURL: storeRoot)
        let deviceRebind = try XCTUnwrap(recoveredStore.authorizedDeviceRebind)

        let externalDescriptor = open("/System", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(externalDescriptor, 0)
        defer { if externalDescriptor >= 0 { Darwin.close(externalDescriptor) } }
        if externalDescriptor >= 0 {
            XCTAssertNotEqual(
                try NativeLocalWorkerVolumeIdentity.read(from: externalDescriptor),
                deviceRebind.currentHomeVolumeUUID,
                "The sealed system volume is the external-volume regression fixture."
            )
            let externalSelection = ProjectSelectionContext(
                requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
                grantID: ProjectGrantID(), grantRevision: 1,
                rootIdentity: try ProjectDescriptorIdentity.read(externalDescriptor).fileIdentity,
                displayName: "External volume", persistence: .sessionOnly
            )
            XCTAssertEqual(
                try recoveredStore.projectSnapshotForPersistence(
                    selection: externalSelection,
                    sourceDescriptor: externalDescriptor
                ),
                try NativeLocalWorkerTaskStore.ProjectSnapshot(selection: externalSelection),
                "Recovery must not rewrite source identities from a different volume."
            )
        }
        let reopened = try NativeLocalWorkerPrivateCheckout.reopen(
            parent: parent,
            taskID: fixture.taskID,
            witness: witness,
            deviceRebind: deviceRebind
        )
        try reopened.validate()

        let selection = ProjectSelectionContext(
            requestID: UUID(),
            windowID: UUID(),
            profileID: LocalProfileID(),
            grantID: ProjectGrantID(),
            grantRevision: 1,
            rootIdentity: try ProjectDescriptorIdentity.read(sourceDescriptor).fileIdentity,
            displayName: "Recovered project",
            persistence: .sessionOnly
        )
        let exactProject = try NativeLocalWorkerTaskStore.ProjectSnapshot(selection: selection)
        let currentProject = try recoveredStore.projectSnapshotForPersistence(
            selection: selection,
            sourceDescriptor: sourceDescriptor
        )
        XCTAssertNotEqual(currentProject, exactProject,
                          "A recovered home-volume source must use the stable canonical device.")
        let currentWitness = NativeLocalWorkerTaskStore.WorktreeSnapshot.CheckoutWitness(snapshot: current)
        let task = try await recoveredStore.create(.init(
            taskID: fixture.taskID,
            brief: "Resume safely after a later APFS device renumbering.",
            compactPlan: "Use the preserved private checkout and fresh source authority.",
            allowedPaths: ["README.md"],
            validationCommands: [],
            project: currentProject,
            worktree: .init(
                relativePath: ".",
                repositoryIdentity: "recovered-repository",
                rootIdentity: "recovered-checkout",
                baseHEAD: String(repeating: "a", count: 40),
                branch: NativeLocalWorkerTaskSnapshot.branchName(for: fixture.taskID),
                statusDigest: String(repeating: "b", count: 64),
                checkoutWitness: currentWitness
            ),
            scope: .init(toolNames: ["readFile"], approvalMode: "fullAccess")
        ))
        XCTAssertEqual(task.project, currentProject)
        let storedWitness = try XCTUnwrap(task.worktree.checkoutWitness)
        XCTAssertEqual(storedWitness.root.device, deviceRebind.priorDevice)
        XCTAssertEqual(storedWitness.git.device, deviceRebind.priorDevice)
        XCTAssertEqual(storedWitness.initialHead.device, deviceRebind.priorDevice)
        XCTAssertNotNil(try task.project.revalidate(
            taskID: task.id,
            selection,
            sourceDescriptor: sourceDescriptor,
            recovery: deviceRebind
        ))
        let newlyPersisted = try NativeLocalWorkerPrivateCheckout.reopen(
            parent: parent,
            taskID: task.id,
            witness: storedWitness,
            deviceRebind: deviceRebind
        )
        try newlyPersisted.validate()

        let freshSource = RecoveredSourceLease(selection: selection, descriptor: sourceDescriptor)
        let worktrees = NativeLocalWorkerPrivateWorktreeService(
            sourceLease: freshSource,
            privateParent: parent,
            bindingOwner: NativeLocalWorkerFullAccessBindingOwner(),
            deviceRebind: deviceRebind
        )
        let runs = NativeLocalWorkerRunCoordinator(store: recoveredStore, worktrees: worktrees)
        let run = try await runs.start(taskID: task.id, revalidatedSelection: selection)
        XCTAssertEqual(run.attempt, 1)
        XCTAssertEqual(run.binding.configuration.projectName, current.root.lastPathComponent)
        let runningTasks = try await recoveredStore.tasks()
        let running = try XCTUnwrap(runningTasks.first)
        XCTAssertEqual(running.id, task.id)
        XCTAssertEqual(running.phase, .running)
        XCTAssertEqual(running.attempt, 1)
        let didCancel = await runs.cancel(run: run)
        XCTAssertTrue(didCancel)
        let cancelledTasks = try await recoveredStore.tasks()
        let cancelled = try XCTUnwrap(cancelledTasks.first)
        XCTAssertEqual(cancelled.phase, .cancelled)
        let sourceClosed = await freshSource.wasClosed()
        XCTAssertTrue(sourceClosed)
    }

    func testLinkedGitWorktreeAndOverlappingPrivateRootAreRejected() throws {
        let fixture = try SnapshotFixture(); defer { fixture.remove() }
        let linked = fixture.root.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data("gitdir: /outside\n".utf8).write(to: linked.appendingPathComponent(".git"))
        let linkedDescriptor = open(linked.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(linkedDescriptor, 0); defer { Darwin.close(linkedDescriptor) }
        let privateDescriptor = open(fixture.privateParent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(privateDescriptor, 0); defer { Darwin.close(privateDescriptor) }
        XCTAssertThrowsError(try NativeLocalWorkerTaskSnapshot.create(taskID: fixture.taskID, sourceDescriptor: linkedDescriptor, privateParentDescriptor: privateDescriptor)) {
            XCTAssertEqual($0 as? NativeLocalWorkerTaskSnapshot.Failure, .unsupportedLinkedCheckout)
        }

        let source = try fixture.makeRepository()
        let nested = source.appendingPathComponent("private", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let sourceDescriptor = open(source.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(sourceDescriptor, 0); defer { Darwin.close(sourceDescriptor) }
        let nestedDescriptor = open(nested.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(nestedDescriptor, 0); defer { Darwin.close(nestedDescriptor) }
        XCTAssertThrowsError(try NativeLocalWorkerTaskSnapshot.create(taskID: UUID(), sourceDescriptor: sourceDescriptor, privateParentDescriptor: nestedDescriptor)) {
            XCTAssertEqual($0 as? NativeLocalWorkerTaskSnapshot.Failure, .overlappingRoots)
        }
    }

    func testPrivateParentAncestorOfSourceIsRejectedBeforeDestinationCreation() throws {
        let fixture = try SnapshotFixture(); defer { fixture.remove() }
        let source = fixture.privateParent.appendingPathComponent("selected-project", isDirectory: true)
        try FileManager.default.createDirectory(
            at: source.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try Data("ref: refs/heads/main\n".utf8).write(to: source.appendingPathComponent(".git/HEAD"))
        try Data("source\n".utf8).write(to: source.appendingPathComponent("README.md"))
        let sourceDescriptor = open(source.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(sourceDescriptor, 0); defer { Darwin.close(sourceDescriptor) }
        let parentDescriptor = open(fixture.privateParent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(parentDescriptor, 0); defer { Darwin.close(parentDescriptor) }

        XCTAssertThrowsError(try NativeLocalWorkerTaskSnapshot.create(
            taskID: fixture.taskID,
            sourceDescriptor: sourceDescriptor,
            privateParentDescriptor: parentDescriptor
        )) {
            XCTAssertEqual($0 as? NativeLocalWorkerTaskSnapshot.Failure, .overlappingRoots)
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.privateParent.appendingPathComponent("task-" + fixture.taskID.uuidString.lowercased()).path
        ))
    }

    func testSourceSymlinkIsRejectedBeforeTaskCheckoutIsUsable() throws {
        let fixture = try SnapshotFixture(); defer { fixture.remove() }
        let source = try fixture.makeRepository()
        let escaped = source.appendingPathComponent("escaped-link")
        XCTAssertEqual(symlink("/private", escaped.path), 0)
        let sourceDescriptor = open(source.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        let privateDescriptor = open(fixture.privateParent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(sourceDescriptor, 0); defer { Darwin.close(sourceDescriptor) }
        XCTAssertGreaterThanOrEqual(privateDescriptor, 0); defer { Darwin.close(privateDescriptor) }
        XCTAssertThrowsError(try NativeLocalWorkerTaskSnapshot.create(taskID: fixture.taskID,
                                                                       sourceDescriptor: sourceDescriptor,
                                                                       privateParentDescriptor: privateDescriptor)) {
            XCTAssertEqual($0 as? NativeLocalWorkerTaskSnapshot.Failure, .invalidSource)
        }
    }

    func testSnapshotSkipsConventionalDerivedWorkingTreeEntries() throws {
        let fixture = try SnapshotFixture(); defer { fixture.remove() }
        let source = try fixture.makeRepository()
        let derivedBuild = source.appendingPathComponent(".build", isDirectory: true)
        try FileManager.default.createDirectory(at: derivedBuild, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(symlink("/private", derivedBuild.appendingPathComponent("outside").path), 0)
        let derivedDependencies = source.appendingPathComponent(".build-deps", isDirectory: true)
        try FileManager.default.createDirectory(at: derivedDependencies, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let dependencyObject = derivedDependencies.appendingPathComponent("object")
        let linkedDependencyObject = derivedDependencies.appendingPathComponent("linked-object")
        try Data("generated dependency object\n".utf8).write(to: dependencyObject)
        XCTAssertEqual(link(dependencyObject.path, linkedDependencyObject.path), 0)
        let derivedDistribution = source.appendingPathComponent("dist", isDirectory: true)
        try FileManager.default.createDirectory(at: derivedDistribution, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(symlink("/private", derivedDistribution.appendingPathComponent("outside").path), 0)
        XCTAssertEqual(symlink("/private", source.appendingPathComponent("node_modules").path), 0)
        let derivedNext = source.appendingPathComponent(".next", isDirectory: true)
        try FileManager.default.createDirectory(at: derivedNext, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(symlink("/private", derivedNext.appendingPathComponent("outside").path), 0)
        let derivedCache = source.appendingPathComponent(".cache", isDirectory: true)
        try FileManager.default.createDirectory(at: derivedCache, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(symlink("/private", derivedCache.appendingPathComponent("outside").path), 0)
        let ordinaryDirectory = source.appendingPathComponent("ordinary", isDirectory: true)
        try FileManager.default.createDirectory(at: ordinaryDirectory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try Data("ordinary source\n".utf8).write(to: ordinaryDirectory.appendingPathComponent("node_modules"))

        let gitRefDirectory = source.appendingPathComponent(".git/refs/heads", isDirectory: true)
        try FileManager.default.createDirectory(at: gitRefDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let gitNamedLikeDerivedPath = gitRefDirectory.appendingPathComponent("node_modules")
        try Data("git-metadata\n".utf8).write(to: gitNamedLikeDerivedPath)

        let sourceDescriptor = open(source.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        let privateDescriptor = open(fixture.privateParent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(sourceDescriptor, 0); defer { Darwin.close(sourceDescriptor) }
        XCTAssertGreaterThanOrEqual(privateDescriptor, 0); defer { Darwin.close(privateDescriptor) }

        let snapshot = try NativeLocalWorkerTaskSnapshot.create(
            taskID: fixture.taskID,
            sourceDescriptor: sourceDescriptor,
            privateParentDescriptor: privateDescriptor
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.root.appendingPathComponent(".build").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.root.appendingPathComponent(".build-deps").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.root.appendingPathComponent("dist").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.root.appendingPathComponent("node_modules").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.root.appendingPathComponent(".next").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.root.appendingPathComponent(".cache").path))
        XCTAssertEqual(
            try Data(contentsOf: snapshot.root.appendingPathComponent("ordinary/node_modules")),
            Data("ordinary source\n".utf8)
        )
        XCTAssertEqual(
            try Data(contentsOf: snapshot.root.appendingPathComponent(".git/refs/heads/node_modules")),
            Data("git-metadata\n".utf8)
        )
    }

    func testSnapshotRejectsUnsafeDerivedNamedEntry() throws {
        for name in ["node_modules", ".next", ".cache"] {
            let fixture = try SnapshotFixture(); defer { fixture.remove() }
            let source = try fixture.makeRepository()
            let fifo = source.appendingPathComponent(name)
            XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
            let sourceDescriptor = open(source.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let privateDescriptor = open(fixture.privateParent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            XCTAssertGreaterThanOrEqual(sourceDescriptor, 0); defer { Darwin.close(sourceDescriptor) }
            XCTAssertGreaterThanOrEqual(privateDescriptor, 0); defer { Darwin.close(privateDescriptor) }
            XCTAssertThrowsError(try NativeLocalWorkerTaskSnapshot.create(taskID: fixture.taskID,
                                                                           sourceDescriptor: sourceDescriptor,
                                                                           privateParentDescriptor: privateDescriptor)) {
                XCTAssertEqual($0 as? NativeLocalWorkerTaskSnapshot.Failure, .invalidSource)
            }
        }
    }

    func testSnapshotSkipsNestedDerivedDirectory() throws {
        let fixture = try SnapshotFixture(); defer { fixture.remove() }
        let source = try fixture.makeRepository()
        let external = fixture.root.appendingPathComponent("external", isDirectory: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try Data("external source\n".utf8).write(to: external.appendingPathComponent("payload.txt"))
        let nestedNodeModules = source.appendingPathComponent("packages/sample/node_modules", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedNodeModules, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(symlink(external.path, nestedNodeModules.appendingPathComponent("outside").path), 0)
        let nestedDistribution = source.appendingPathComponent("packages/sample/dist", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDistribution, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(symlink(external.path, nestedDistribution.appendingPathComponent("outside").path), 0)
        let nestedNext = source.appendingPathComponent("packages/sample/.next", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedNext, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(symlink(external.path, nestedNext.appendingPathComponent("outside").path), 0)
        let nestedCache = source.appendingPathComponent("packages/sample/.cache", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedCache, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(symlink(external.path, nestedCache.appendingPathComponent("outside").path), 0)
        let sibling = source.appendingPathComponent("packages/sample/index.swift")
        try Data("sibling source\n".utf8).write(to: sibling)

        let sourceDescriptor = open(source.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        let privateDescriptor = open(fixture.privateParent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(sourceDescriptor, 0); defer { Darwin.close(sourceDescriptor) }
        XCTAssertGreaterThanOrEqual(privateDescriptor, 0); defer { Darwin.close(privateDescriptor) }

        let snapshot = try NativeLocalWorkerTaskSnapshot.create(
            taskID: fixture.taskID,
            sourceDescriptor: sourceDescriptor,
            privateParentDescriptor: privateDescriptor
        )

        XCTAssertFalse(FileManager.default.fileExists(
            atPath: snapshot.root.appendingPathComponent("packages/sample/node_modules").path
        ))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: snapshot.root.appendingPathComponent("packages/sample/dist").path
        ))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: snapshot.root.appendingPathComponent("packages/sample/.next").path
        ))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: snapshot.root.appendingPathComponent("packages/sample/.cache").path
        ))
        XCTAssertEqual(
            try Data(contentsOf: snapshot.root.appendingPathComponent("packages/sample/index.swift")),
            Data("sibling source\n".utf8)
        )
    }

    func testSnapshotNeverSkipsDerivedNamedGitMetadataEntries() throws {
        let fixture = try SnapshotFixture(); defer { fixture.remove() }
        let source = try fixture.makeRepository()
        let gitNamedCache = source.appendingPathComponent(".git/refs/heads/.cache", isDirectory: true)
        try FileManager.default.createDirectory(at: gitNamedCache, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(symlink("/private", gitNamedCache.appendingPathComponent("outside").path), 0)
        let sourceDescriptor = open(source.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        let privateDescriptor = open(fixture.privateParent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(sourceDescriptor, 0); defer { Darwin.close(sourceDescriptor) }
        XCTAssertGreaterThanOrEqual(privateDescriptor, 0); defer { Darwin.close(privateDescriptor) }
        XCTAssertThrowsError(try NativeLocalWorkerTaskSnapshot.create(taskID: fixture.taskID,
                                                                       sourceDescriptor: sourceDescriptor,
                                                                       privateParentDescriptor: privateDescriptor)) {
            XCTAssertEqual($0 as? NativeLocalWorkerTaskSnapshot.Failure, .invalidSource)
        }
    }

    func testFixedSandboxCreatesBranchOnlyInPrivateSnapshot() async throws {
        let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
        let tool = try await fixture.locate()
        try await fixture.setupRepository(tool)
        let sourceFile = fixture.repo.appendingPathComponent("README.md")
        try Data("base\n".utf8).write(to: sourceFile)
        _ = try await fixture.git(tool, ["add", "--", "README.md"])
        _ = try await fixture.git(tool, ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--quiet", "-m", "base"])
        let sourceHead = try Data(contentsOf: fixture.repo.appendingPathComponent(".git/HEAD"))
        let sourceContents = try Data(contentsOf: sourceFile)

        let privateParent = fixture.root.appendingPathComponent("worker-private", isDirectory: true)
        let scratch = fixture.root.appendingPathComponent("worker-home", isDirectory: true)
        try FileManager.default.createDirectory(at: privateParent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let taskID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let sourceDescriptor = open(fixture.repo.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(sourceDescriptor, 0); defer { Darwin.close(sourceDescriptor) }
        let parent = try NativeLocalWorkerPrivateCheckoutParent.open(root: privateParent)
        let snapshot = try NativeLocalWorkerTaskSnapshot.create(taskID: taskID, sourceDescriptor: sourceDescriptor, privateParentDescriptor: parent.descriptor)
        let checkout = try NativeLocalWorkerPrivateCheckout.open(parent: parent, snapshot: snapshot)
        let sandbox = try NativeLocalWorkerGitSandbox.prepare(tool: tool, checkout: checkout, scratch: scratch)

        let branch = try sandbox.invocation(for: .createTaskBranch)
        let created = try await run(branch, using: checkout)
        XCTAssertTrue(isComplete(created), String(decoding: created.stderr, as: UTF8.self))
        try snapshot.validateRootAndGit()

        let status = try sandbox.invocation(for: .status)
        let observed = try await run(status, using: checkout)
        XCTAssertTrue(isComplete(observed), String(decoding: observed.stderr, as: UTF8.self))
        XCTAssertTrue(observed.stdout.contains(Data("# branch.head codex/local-worker-00000000-0000-0000-0000-000000000002\0".utf8)))

        // A normal Local Worker edit creates a private recovery directory and
        // lock. That bookkeeping changes the checkout root's link count but
        // must not invalidate its retained object/security anchor or the
        // post-branch Git-review preparation.
        let recovery = checkout.root.appendingPathComponent(".fusion-agent-recovery-test", isDirectory: true)
        try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data().write(to: checkout.root.appendingPathComponent(".fusion-agent-recovery-lock"))
        try checkout.validate()
        let finalSandbox = try NativeLocalWorkerGitSandbox.prepare(tool: tool, checkout: checkout, scratch: scratch)
        let finalStatus = try finalSandbox.invocation(for: .status)
        let finalObserved = try await run(finalStatus, using: checkout)
        XCTAssertTrue(isComplete(finalObserved), String(decoding: finalObserved.stderr, as: UTF8.self))
        XCTAssertEqual(try Data(contentsOf: fixture.repo.appendingPathComponent(".git/HEAD")), sourceHead)
        XCTAssertEqual(try Data(contentsOf: sourceFile), sourceContents)
    }

    private func run(_ invocation: NativeLocalWorkerGitSandbox.Invocation,
                     using checkout: NativeLocalWorkerPrivateCheckout) async throws -> NativeOwnedReadProcess.Capture {
        try invocation.revalidate()
        let process = try NativeOwnedReadProcess.launch(executable: invocation.executable,
                                                        arguments: invocation.arguments,
                                                        cwdDescriptor: checkout.descriptor,
                                                        environment: invocation.environment,
                                                        lifetime: SnapshotProcessLifetime(),
                                                        admission: .init(deadline: .now.advanced(by: .seconds(10))))
        guard case .settled(let capture) = await process.result() else { throw CocoaError(.fileReadUnknown) }
        return capture
    }

    private func isComplete(_ capture: NativeOwnedReadProcess.Capture) -> Bool {
        capture.snapshot.termination == .exited && capture.exitCode == 0 && capture.stderr.isEmpty &&
        capture.snapshot.stdoutEOF && capture.snapshot.stderrEOF && capture.snapshot.readersClosed &&
        capture.snapshot.process == .confirmed
    }

    private func identity(_ url: URL) throws -> String {
        var value = stat()
        guard lstat(url.path, &value) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
        return "\(value.st_dev):\(value.st_ino)"
    }
}

private final class SnapshotProcessLifetime: @unchecked Sendable {}

private actor RecoveredSourceLease: ProjectRepositoryReadLease {
    nonisolated let selection: ProjectSelectionContext
    nonisolated let descriptor: Int32
    private var claimed = false
    private var closed = false

    init(selection: ProjectSelectionContext, descriptor: Int32) {
        self.selection = selection
        self.descriptor = descriptor
    }

    func claim() throws {
        guard !claimed, !closed else { throw ProjectAccessError.staleSelection }
        claimed = true
    }

    func validate() throws {
        guard claimed, !closed,
              try ProjectDescriptorIdentity.read(descriptor).fileIdentity == selection.rootIdentity else {
            throw ProjectAccessError.staleSelection
        }
    }

    func closeAfterDrain() { closed = true }
    func wasClosed() -> Bool { closed }
}

private final class SnapshotFixture {
    let root: URL
    let privateParent: URL
    let taskID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    init() throws {
        root = FusionTestHomeVolume.baseDirectory
            .appendingPathComponent("FusionLocalWorkerSnapshot-" + UUID().uuidString, isDirectory: true)
        privateParent = root.appendingPathComponent("private", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: privateParent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    func makeRepository() throws -> URL {
        let source = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data("ref: refs/heads/main\n".utf8).write(to: source.appendingPathComponent(".git/HEAD"))
        try Data("source\n".utf8).write(to: source.appendingPathComponent("README.md"))
        return source
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private extension Data {
    func contains(_ value: Data) -> Bool { range(of: value) != nil }
}

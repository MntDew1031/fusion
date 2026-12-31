import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeAskBeforeProjectWritesTests: XCTestCase {
    func testAskRunsReadOnlyAndOrdinaryNonzeroCommandsWithoutAReview() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }

        let read = try await fixture.sendShell("cat original.txt", expectingReview: false)
        XCTAssertTrue(read.success, read.output)
        XCTAssertEqual(fixture.store.lastCommandOutput, "original\n")
        XCTAssertEqual(fixture.store.lastVerifiedChangeSummary, "0 project files changed")
        let noMatch = try await fixture.sendShell("grep missing original.txt", expectingReview: false)
        XCTAssertFalse(noMatch.success)
        let lookalikeError = try await fixture.sendShell("sh -c 'echo Operation not permitted >&2; exit 1'",
                                                        expectingReview: false)
        XCTAssertFalse(lookalikeError.success)
        XCTAssertNil(fixture.store.pendingCommandReview)
        XCTAssertEqual(try fixture.read("original.txt"), "original\n")
    }

    func testAskStopsAndReviewsWritesFromOpaqueChildrenBeforeAnythingChanges() async throws {
        for command in [
            "rm original.txt",
            "sh remove.sh",
            "python3 remove.py",
            "git rm original.txt",
            "sh -c 'rm original.txt 2>&- || true'",
            "sh -c 'sh remove.sh >&- 2>&-; true'",
            "mv original.txt destination.txt",
            "printf replaced > original.txt",
        ] {
            let fixture = try await Fixture()
            defer { fixture.close() }
            let before = try fixture.git("status", "--short")
            XCTAssertEqual(before, "")
            let result = try await fixture.sendShell(command, expectingReview: true, resolution: .decline) {
                XCTAssertEqual(try fixture.read("original.txt"), "original\n")
                XCTAssertEqual(try fixture.read("destination.txt"), "destination\n")
                XCTAssertEqual(try fixture.git("status", "--short"), before, command)
            }
            XCTAssertFalse(result.success, command)
            XCTAssertEqual(try? fixture.read("original.txt"), "original\n", command)
            XCTAssertEqual(try fixture.git("status", "--short"), before, command)
        }
    }

    func testAskRerunsTheExactApprovedCommandOnceAndRefreshesGit() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        var refreshed = [ProjectFileIdentity]()
        fixture.store.mutationDidSettle = { refreshed.append($0) }
        let command = "sh -c 'printf approved >> original.txt'"
        let result = try await fixture.sendShell(command, expectingReview: true, resolution: .approve) {
            XCTAssertEqual(try fixture.read("original.txt"), "original\n")
            XCTAssertEqual(try fixture.git("status", "--short"), "")
        }
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try fixture.read("original.txt"), "original\napproved")
        XCTAssertEqual(try fixture.git("status", "--short"), " M original.txt\n")
        XCTAssertEqual(fixture.store.lastCommand, command)
        XCTAssertEqual(fixture.store.lastVerifiedChangeSummary, "1 project file changed")
        XCTAssertEqual(refreshed.last, fixture.selection.rootIdentity)
    }

    func testAskReviewsExactRemoveCommandAndPublishesItsSingleDeletionInGit() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let file = "old-notes.md"
        let original = "Made-up project notes\n"
        let command = "rm old-notes.md"
        try Data(original.utf8).write(to: fixture.root.appendingPathComponent(file))
        _ = try fixture.git("add", "--", file)
        _ = try fixture.git("-c", "user.name=Fusion Test", "-c", "user.email=fusion@example.invalid",
                            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
                            "commit", "--quiet", "-m", "Add synthetic notes")

        let budget = ProjectResourceBudget()
        let access = ProjectAccessService(storage: ProjectGrantStorage(
            rootURL: fixture.home.appendingPathComponent("git-metadata"), budget: budget),
            budget: budget, profileID: fixture.selection.profileID)
        let window = ProjectWindowStore(access: access, reader: LocalDirectoryReader(budget: budget), budget: budget)
        let pane = UUID()
        await window.syncPanes([pane])
        let request = try XCTUnwrap(window.chooseFolder())
        window.pickerCompleted(.success([fixture.root]), request: request)
        window.rememberAccess = false
        window.confirmConsent()
        await window.waitForOpening()
        let gitSession = try XCTUnwrap(window.makeGitSession(paneID: pane,
            gitJournalRoot: fixture.home.appendingPathComponent("git-recovery")))
        defer { gitSession.retire() }
        gitSession.refresh()
        await gitSession.waitForRead()
        XCTAssertEqual(gitSession.changes?.changedFileCount, 0)

        var refreshes: [ProjectFileIdentity] = []
        fixture.store.mutationDidSettle = {
            refreshes.append($0)
            NativeGitSession.workingTreeChanged(root: $0)
        }
        let declined = try await fixture.sendShell(command, expectingReview: true, resolution: .decline) {
            XCTAssertEqual(try fixture.git("status", "--short"), "")
            XCTAssertEqual(try fixture.read(file), original)
        }
        XCTAssertFalse(declined.success, declined.output)
        XCTAssertEqual(try fixture.read(file), original)
        XCTAssertEqual(try fixture.git("status", "--short"), "")
        await gitSession.waitForRead()
        XCTAssertEqual(gitSession.changes?.changedFileCount, 0)

        refreshes.removeAll()
        var refreshCountAtApproval = 0
        let approved = try await fixture.sendShell(command, expectingReview: true, resolution: .approve) {
            XCTAssertEqual(try fixture.git("status", "--short"), "")
            XCTAssertEqual(try fixture.read(file), original)
            XCTAssertEqual(refreshes, [fixture.selection.rootIdentity], "The read-only probe refreshed Git")
            refreshCountAtApproval = refreshes.count
        }
        XCTAssertTrue(approved.success, approved.output)
        XCTAssertEqual(fixture.store.lastCommand, command)
        XCTAssertEqual(Array(refreshes.dropFirst(refreshCountAtApproval)), [fixture.selection.rootIdentity],
                       "One writable command settled after approval")
        XCTAssertEqual(try fixture.git("status", "--short"), " D old-notes.md\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(file).path))
        await gitSession.waitForRead()
        let changed = try XCTUnwrap(gitSession.changes)
        let row = try XCTUnwrap(changed.sections.first { $0.id == .unstaged }?.rows.first)
        XCTAssertEqual(changed.changedFileCount, 1)
        XCTAssertEqual(row.path, file)
        XCTAssertEqual(row.status, "Deleted")
        _ = await window.close()
    }

    func testProjectWriteDenialStopsWholeCommandBeforeShowingReview() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let start = ContinuousClock.now
        let result = try await fixture.sendShell("sh -c 'rm original.txt 2>&- || true; sleep 8'",
                                                 expectingReview: true) {
            XCTAssertLessThan(start.duration(to: .now), .seconds(4))
            XCTAssertEqual(try fixture.read("original.txt"), "original\n")
        }
        XCTAssertFalse(result.success)
        XCTAssertEqual(try fixture.git("status", "--short"), "")
    }

    func testStopAndARevokedReviewCannotAuthorizeAnOldCommandAfterReopening() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let command = "sh -c 'rm original.txt; sleep 1'"
        var oldReview: UUID?
        let stopped = try await fixture.sendShell(command, expectingReview: true, resolution: .stop) {
            oldReview = fixture.store.pendingCommandReview?.id
            XCTAssertEqual(try fixture.read("original.txt"), "original\n")
        }
        XCTAssertFalse(stopped.success)
        XCTAssertEqual(try fixture.read("original.txt"), "original\n")
        try await fixture.reopen()
        XCTAssertNil(fixture.store.pendingCommandReview)
        if let oldReview { fixture.store.resolveReview(id: oldReview, approved: true) }
        XCTAssertEqual(try fixture.read("original.txt"), "original\n")
        XCTAssertEqual(try fixture.git("status", "--short"), "")
    }

    func testAskCannotWriteOutsideTheProjectThroughALink() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let outside = fixture.home.appendingPathComponent("outside.txt")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent("outside-link"),
                                                   withDestinationURL: outside)
        let result = try await fixture.sendShell("printf unsafe > outside-link", expectingReview: false)
        XCTAssertFalse(result.success)
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "outside")
    }

    func testChangedDeleteGetsANewReviewWithNewBytes() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let binding = try XCTUnwrap(fixture.store.binding(selection: fixture.selection, isCurrent: { true }))
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: binding.configuration.grantId,
            toolName: "trashPath", arguments: .init(path: "original.txt"))
        var result: NativeWorkspaceToolResult?
        let task = Task { result = await binding.handler(call, .unmanaged) }
        defer { task.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while result == nil, fixture.store.pendingReview == nil, .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let original = try XCTUnwrap(fixture.store.pendingReview)
        XCTAssertEqual(original.oldText, "original\n")
        try Data("different\n".utf8).write(to: fixture.root.appendingPathComponent("original.txt"))
        fixture.store.resolveReview(id: original.id, approved: true)
        while result == nil, fixture.store.pendingReview == nil, .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let fresh = try XCTUnwrap(fixture.store.pendingReview)
        XCTAssertNotEqual(fresh.id, original.id)
        XCTAssertEqual(fresh.oldText, "different\n")
        fixture.store.resolveReview(id: original.id, approved: true)
        XCTAssertEqual(fixture.store.pendingReview?.id, fresh.id)
        fixture.store.resolveReview(id: fresh.id, approved: false)
        while result == nil, .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(try XCTUnwrap(result).success)
        XCTAssertEqual(try fixture.read("original.txt"), "different\n")
    }

    func testPermanentAddRenameDeleteAndCommandFlowMatchesGitInCleanThrowawayProjects() async throws {
        for approves in [false, true] {
            let fixture = try await Fixture()
            defer { fixture.close() }
            let mutations: [(String, NativeWorkspaceToolArguments, Set<String>)] = [
                ("createFile", .init(path: "new.txt", text: "new bytes\n"), ["?? new.txt"]),
                ("movePath", .init(path: "from.txt", destination: "to.txt"), [" D from.txt", "?? new.txt", "?? to.txt"]),
                ("trashPath", .init(path: "original.txt"), [" D from.txt", " D original.txt", "?? new.txt", "?? to.txt"]),
            ]
            for (tool, arguments, expected) in mutations {
                let before = try fixture.git("status", "--short")
                let result = try await fixture.sendMutation(tool, arguments: arguments, approval: approves) {
                    XCTAssertEqual(try fixture.git("status", "--short"), before,
                                   "\(tool) changed Git status before the person decided")
                }
                XCTAssertEqual(result.success, approves, tool)
                XCTAssertEqual(Set(try fixture.git("status", "--short").split(separator: "\n").map(String.init)),
                               approves ? expected : [], tool)
            }

            let beforeCommand = try fixture.git("status", "--short")
            let command = "printf approved >> destination.txt"
            let result = try await fixture.sendShell(command, expectingReview: true,
                resolution: approves ? .approve : .decline) {
                XCTAssertEqual(try fixture.git("status", "--short"), beforeCommand)
                XCTAssertEqual(try fixture.read("destination.txt"), "destination\n")
            }
            XCTAssertEqual(result.success, approves, command)
            let gitRows = try fixture.git("status", "--short", "--untracked-files=all").split(separator: "\n")
            let traced = try fixture.git("status", "--porcelain=v2", "--branch", "--untracked-files=all", "-z")
            let changes = NativeGitChangesPresentation(snapshot: try GitStatusParser.parse(Data(traced.utf8)))
            let fusionPaths = Set(changes.sections.flatMap(\.rows).map(\.path))
            XCTAssertEqual(fusionPaths, Set(gitRows.map { String($0.dropFirst(3)) }))
            if approves {
                XCTAssertEqual(Set(gitRows), [" M destination.txt", " D from.txt", " D original.txt", "?? new.txt", "?? to.txt"])
                XCTAssertEqual(try fixture.read("new.txt"), "new bytes\n")
                XCTAssertEqual(try fixture.read("to.txt"), "from\n")
                XCTAssertEqual(try fixture.read("destination.txt"), "destination\napproved")
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("original.txt").path))
            } else {
                XCTAssertEqual(try fixture.git("status", "--short"), "")
                XCTAssertEqual(try fixture.read("original.txt"), "original\n")
                XCTAssertEqual(try fixture.read("from.txt"), "from\n")
                XCTAssertEqual(try fixture.read("destination.txt"), "destination\n")
            }
        }
    }

    func testReplyNamesVerifiedCreateRenameAndTrashThatMatchGit() async throws {
        for approves in [false, true] {
            let fixture = try await Fixture()
            defer { fixture.close() }
            let executionID = "reviewed-file-results"
            var rows: [ChatToolRowPresentation] = []
            let actions: [(String, NativeWorkspaceToolArguments, Set<String>)] = [
                ("createFile", .init(path: "new.txt", text: "new bytes\n"), ["?? new.txt"]),
                ("movePath", .init(path: "from.txt", destination: "to.txt"), [" D from.txt", "?? new.txt", "?? to.txt"]),
                ("trashPath", .init(path: "original.txt"), [" D from.txt", " D original.txt", "?? new.txt", "?? to.txt"]),
            ]
            for (tool, arguments, expected) in actions {
                let before = try fixture.git("status", "--short")
                let (call, result) = try await fixture.sendReviewedMutation(tool, arguments: arguments, approval: approves) {
                    XCTAssertEqual(try fixture.git("status", "--short"), before, "\(tool) changed files before review")
                }
                XCTAssertEqual(result.success, approves, result.output)
                let status = try fixture.git("status", "--short").split(separator: "\n").map(String.init)
                XCTAssertEqual(Set(status), approves ? expected : [], tool)
                let outcome = try NativeChatToolHistoryCapture.validatedOutcome(call: call, result: result,
                    commandExecuted: false, observedAtMilliseconds: 2)
                let record = try NativeChatToolRecord(executionID: executionID, callID: call.callID,
                    sequence: rows.count + 1, toolName: tool, relativePath: arguments.path,
                    requestedAtMilliseconds: 1, outcome: outcome, delivery: .delivered)
                rows.append(.init(record: record, executionStatus: .complete))
            }
            let results = ChatToolMutationResultPresentation.results(for: executionID,
                in: [.toolHistory(id: executionID, rows: rows)])
            XCTAssertEqual(results.map(\.label), approves
                ? ["new.txt created", "from.txt renamed to to.txt", "original.txt moved to Trash"] : [])
            if approves {
                XCTAssertEqual(try fixture.read("to.txt"), "from\n")
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("original.txt").path))
                XCTAssertEqual(ChatToolMutationFileReference.parse(rows[1].record)?.relativeComponents, ["to.txt"])
                XCTAssertNil(ChatToolMutationFileReference.parse(rows[2].record), "A trashed path offers no Editor action")
            }
        }
    }

    func testApproveForMeUntrackedTypedDeleteSavesCheckpointWithoutQuestion() async throws {
        try await assertUntrackedDeletionIsCheckpointed(tool: "trashPath", arguments: .init(path: "untracked.txt"))
    }

    func testApproveForMeUntrackedShellDeleteSavesCheckpointWithoutQuestion() async throws {
        try await assertUntrackedDeletionIsCheckpointed(tool: "runCommand", arguments: .init(path: ".", command: "rm untracked.txt"))
    }

    func testApproveForMeAsksWhenItCannotKeepAnUndoCopy() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let deniedStorage = fixture.home.appendingPathComponent("not-a-directory")
        try Data([0]).write(to: deniedStorage)
        fixture.store.checkpointStore = NativeProjectCheckpointStore(rootURL: deniedStorage)
        fixture.store.selectChatApprovalMode(.approveForMe)
        let reviewBridge = NativeChatToolReviewBridge(chatID: UUID(), turnID: "fallback-fixture",
            prepare: { _, _ in throw NativeRuntimeError.cancelled }, decide: { _, _ in })
        let context = NativeWorkspaceToolExecutionContext(beginApproval: {}, endApproval: {}, reviewBridge: reviewBridge)
        let result = try await fixture.sendReviewedMutation("trashPath", arguments: .init(path: "original.txt"),
            approval: false, context: context) {
                XCTAssertEqual(try fixture.read("original.txt"), "original\n")
            }.result
        XCTAssertFalse(result.success)
        XCTAssertEqual(try fixture.read("original.txt"), "original\n")
    }

    func testApproveForMeStopsOpaqueRemovalAndAsksBeforeRetrying() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        fixture.store.selectChatApprovalMode(.approveForMe)
        let result = try await fixture.sendShell("sh remove.sh", expectingReview: true) {
            XCTAssertEqual(fixture.store.pendingCommandReview?.command, "sh remove.sh")
            XCTAssertEqual(fixture.store.pendingCommandReview?.projectDeletionDeniedBeforeApproval, true)
            XCTAssertEqual(try fixture.read("original.txt"), "original\n")
        }
        XCTAssertFalse(result.success)
        XCTAssertEqual(try fixture.read("original.txt"), "original\n")
    }

    private func assertUntrackedDeletionIsCheckpointed(tool: String, arguments: NativeWorkspaceToolArguments) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let file = fixture.root.appendingPathComponent("untracked.txt")
        let bytes = Data("Synthetic untracked notes\n".utf8)
        try bytes.write(to: file)
        XCTAssertEqual(try fixture.git("status", "--short", "--untracked-files=all"), "?? untracked.txt\n")
        let checkpoints = NativeProjectCheckpointStore(rootURL: fixture.home.appendingPathComponent("checkpoints"))
        fixture.store.checkpointStore = checkpoints
        fixture.store.selectChatApprovalMode(.approveForMe)
        let chatID = UUID()
        let turnID = "m47-synthetic-turn"
        let audit = UnexpectedReviewAudit()
        let bridge = NativeChatToolReviewBridge(chatID: chatID, turnID: turnID,
            prepare: { _, _ in try await audit.unexpected() }, decide: { _, _ in })
        let context = NativeWorkspaceToolExecutionContext(beginApproval: {}, endApproval: {}, reviewBridge: bridge)
        let (call, result) = try await fixture.sendUnreviewed(tool, arguments: arguments, context: context)
        let reviewCount = await audit.count
        XCTAssertEqual(reviewCount, 0, "Approve for me should not ask for an eligible backed-up deletion")
        XCTAssertNil(fixture.store.pendingReview)
        XCTAssertNil(fixture.store.pendingCommandReview)
        XCTAssertTrue(result.success, result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let key = NativeProjectCheckpointStore.ProjectKey(profileID: fixture.selection.profileID,
                                                            rootIdentity: fixture.selection.rootIdentity)
        let list = try await checkpoints.list(project: key)
        let saved = try await checkpoints.load(id: XCTUnwrap(list.first?.id), project: key)
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(saved.chatID, chatID.uuidString)
        XCTAssertEqual(saved.turnID, turnID)
        XCTAssertEqual(saved.files.count, 1)
        XCTAssertEqual(saved.files.first?.before.data, bytes)
        XCTAssertNil(saved.files.first?.expectedAfter?.data)
        XCTAssertTrue(saved.isVerified)
        let reopened = NativeProjectCheckpointStore(rootURL: fixture.home.appendingPathComponent("checkpoints"))
        let session = try NativeProjectCheckpointSession(url: fixture.root, selection: fixture.selection, store: reopened)
        let occupied = Data([0, 1, 127, 255])
        try occupied.write(to: file)
        do {
            try await session.undoDeletion(id: saved.id, chatID: chatID.uuidString, turnID: turnID, callID: call.callID)
            XCTFail("Undo replaced a newer file")
        } catch NativeProjectCheckpointFiles.Failure.changed {}
        XCTAssertEqual(try Data(contentsOf: file), occupied)
        try FileManager.default.removeItem(at: file)
        try await session.undoDeletion(id: saved.id, chatID: chatID.uuidString, turnID: turnID, callID: call.callID)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertNoThrow(try NativeChatToolHistoryCapture.validatedOutcome(call: call, result: result,
            commandExecuted: false, observedAtMilliseconds: 10))
    }

    private actor UnexpectedReviewAudit {
        private(set) var count = 0
        func unexpected() throws -> NativeChatToolReview {
            count += 1
            throw NativeRuntimeError.cancelled
        }
    }

    @MainActor
    private final class Fixture {
        enum Resolution { case approve, decline, stop }

        let home: URL
        let root: URL
        private(set) var selection: ProjectSelectionContext
        private var host: NativeAgentWorkspaceHost
        private var commands: NativeAgentCommandHost
        private(set) var store: NativeAgentWorkspaceAccessStore

        init() async throws {
            home = URL(fileURLWithPath: "/private/tmp/FusionAskBeforeWrites-" + UUID().uuidString, isDirectory: true)
            root = home.appendingPathComponent("project", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            for (name, contents) in [
                ("original.txt", "original\n"), ("destination.txt", "destination\n"), ("from.txt", "from\n"),
                ("remove.sh", "#!/bin/sh\nrm original.txt\n"), ("remove.py", "import os\nos.unlink('original.txt')\n"),
            ] {
                try Data(contents.utf8).write(to: root.appendingPathComponent(name))
            }
            host = try Self.makeHost(root: root, home: home)
            commands = try NativeAgentCommandHost(rootURL: root, grantID: host.grantID,
                                                  recoveryLocation: .custom(home.appendingPathComponent("recovery")))
            selection = .init(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
                grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity,
                displayName: host.displayName, persistence: .sessionOnly)
            store = NativeAgentWorkspaceAccessStore()
            _ = try git("init", "--quiet")
            _ = try git("add", "--all")
            _ = try git("-c", "user.name=Fusion Test", "-c", "user.email=fusion@example.invalid",
                        "-c", "commit.gpgsign=false",
                        "-c", "core.hooksPath=/dev/null", "commit", "--quiet", "-m", "Synthetic initial files")
            await install()
        }

        private func install() async {
            store.acquireCommandLease = { _ in NativeAgentEditorMutationLease {} }
            store.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease {} }
            await store.replaceHost(host, selection: selection, commands: commands)
        }

        func reopen() async throws {
            store.disconnect()
            await host.revoke()
            await commands.revoke()
            store = NativeAgentWorkspaceAccessStore()
            host = try Self.makeHost(root: root, home: home)
            commands = try NativeAgentCommandHost(rootURL: root, grantID: host.grantID,
                                                  recoveryLocation: .custom(home.appendingPathComponent("recovery")))
            selection = .init(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
                grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity,
                displayName: host.displayName, persistence: .sessionOnly)
            await install()
        }

        func close() {
            store.disconnect()
            try? FileManager.default.removeItem(at: home)
        }

        private static func makeHost(root: URL, home: URL) throws -> NativeAgentWorkspaceHost {
            let recovery = home.appendingPathComponent("recovery", isDirectory: true)
            let trash = home.appendingPathComponent("mock-trash", isDirectory: true)
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            return try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, recoveryLocation: .custom(recovery),
                deleteRecycler: { staged in
                    guard staged.path.hasPrefix(recovery.path + "/") else { return nil }
                    let destination = trash.appendingPathComponent(UUID().uuidString)
                    do {
                        try FileManager.default.moveItem(at: staged, to: destination)
                        return destination
                    } catch { return nil }
                })
        }

        func read(_ name: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
        }

        func git(_ arguments: String...) throws -> String {
            let process = Process()
            let developer = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] ?? "/Applications/Xcode.app/Contents/Developer"
            process.executableURL = URL(fileURLWithPath: developer + "/usr/bin/git")
            process.currentDirectoryURL = root
            process.arguments = arguments
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": home.path, "CFFIXED_USER_HOME": home.path,
                "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0",
                "GIT_OPTIONAL_LOCKS": "0"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let value = String(decoding: bytes, as: UTF8.self)
            guard process.terminationStatus == 0 else {
                throw NSError(domain: "Synthetic Git: \(value)", code: Int(process.terminationStatus))
            }
            return value
        }

        func sendShell(_ command: String, expectingReview: Bool, resolution: Resolution = .decline,
                      beforeDecision: () throws -> Void = {}) async throws -> NativeWorkspaceToolResult {
            try await send("runCommand", arguments: .init(path: ".", command: command),
                    expectingReview: expectingReview, resolution: resolution, beforeDecision: beforeDecision).result
        }

        func sendMutation(_ tool: String, arguments: NativeWorkspaceToolArguments, approval: Bool,
                          beforeDecision: () throws -> Void = {}) async throws -> NativeWorkspaceToolResult {
            try await sendReviewedMutation(tool, arguments: arguments, approval: approval, beforeDecision: beforeDecision).result
        }

        func sendReviewedMutation(_ tool: String, arguments: NativeWorkspaceToolArguments, approval: Bool,
                                  context: NativeWorkspaceToolExecutionContext = .unmanaged,
                                  beforeDecision: () throws -> Void = {}) async throws -> (call: NativeWorkspaceToolCall, result: NativeWorkspaceToolResult) {
            try await send(tool, arguments: arguments, expectingReview: true, resolution: approval ? .approve : .decline,
                           beforeDecision: beforeDecision, context: context)
        }

        func sendUnreviewed(_ tool: String, arguments: NativeWorkspaceToolArguments,
                            context: NativeWorkspaceToolExecutionContext) async throws -> (NativeWorkspaceToolCall, NativeWorkspaceToolResult) {
            try await send(tool, arguments: arguments, expectingReview: false, resolution: .decline,
                           context: context)
        }

        private func send(_ tool: String, arguments: NativeWorkspaceToolArguments,
                          expectingReview: Bool, resolution: Resolution,
                          beforeDecision: () throws -> Void = {},
                          context: NativeWorkspaceToolExecutionContext = .unmanaged) async throws -> (call: NativeWorkspaceToolCall, result: NativeWorkspaceToolResult) {
            let binding = try XCTUnwrap(store.binding(selection: selection, isCurrent: { true }))
            let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
                                               toolName: tool, arguments: arguments)
            var result: NativeWorkspaceToolResult?
            let task = Task { result = await binding.handler(call, context) }
            defer { task.cancel() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while result == nil, store.pendingReview == nil, store.pendingCommandReview == nil, .now < deadline {
                try await Task.sleep(for: .milliseconds(15))
            }
            let commandReview = store.pendingCommandReview
            let identifier = commandReview?.id ?? store.pendingReview?.id
            XCTAssertEqual(identifier != nil, expectingReview, arguments.command ?? tool)
            if let identifier {
                if let commandReview {
                    XCTAssertEqual(commandReview.command, arguments.command)
                    XCTAssertEqual(commandReview.workingDirectory, arguments.path)
                }
                try beforeDecision()
                switch resolution {
                case .approve: store.resolveReview(id: identifier, approved: true)
                case .decline: store.resolveReview(id: identifier, approved: false)
                case .stop:
                    XCTAssertTrue(store.stopReview(id: identifier) { publication in
                        publication.revoke()
                        return true
                    })
                }
            }
            while result == nil, .now < deadline { try await Task.sleep(for: .milliseconds(15)) }
            return (call, try XCTUnwrap(result, arguments.command ?? tool))
        }
    }
}

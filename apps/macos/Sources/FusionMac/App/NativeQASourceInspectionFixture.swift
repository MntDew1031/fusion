#if FUSION_VISUAL_QA_PROFILE
import CryptoKit
import Darwin
import Foundation
import FusionCore

/// Explicit, one-shot source-navigation fixture for the isolated visual QA app.
/// The tool records are synthetic but use the normal durable chat writer; no
/// runtime, command, model, credential, or project grant is invoked here.
@MainActor
enum NativeQASourceInspectionFixture {
    struct Result {
        let threadID: UUID
        let root: URL
        let relativeFile = "src/calculator.py"
    }

    enum Failure: LocalizedError {
        case unsafeParent, existingRoot, incompletePreviousRun, unavailable

        var errorDescription: String? {
            switch self {
            case .unsafeParent: "The source fixture parent is missing, linked, or writable by another user."
            case .existingRoot: "This candidate's source fixture folder already exists. It was left intact for inspection."
            case .incompletePreviousRun: "This source fixture's saved chat is unavailable. Its files were left intact."
            case .unavailable: "The private QA chat library is not ready to save the source fixture."
            }
        }
    }

    private static var parent: URL { NativeQAProfile.configuration.root.deletingLastPathComponent() }
    private static let title = "QA source inspection — synthetic saved receipts"
    private static let source = "def total(values):\n    return sum(values) / len(values)\n"
    private static var created: Result?

    static var fixtureRoot: URL {
        parent.appendingPathComponent("source-inspection-\(NativeQAProfile.configuration.candidateID.lowercased())",
                                      isDirectory: true)
    }

    static func create(in library: NativeChatLibraryService) async throws -> Result {
        guard library.state == .ready, library.canMutate else { throw Failure.unavailable }
        if let created {
            guard library.thread(id: created.threadID) != nil else { throw Failure.incompletePreviousRun }
            return created
        }
        try validateParent()
        let root = fixtureRoot
        guard mkdir(root.path, 0o700) == 0 else { throw Failure.existingRoot }

        let sourceDirectory = root.appendingPathComponent("src", isDirectory: true)
        guard mkdir(sourceDirectory.path, 0o700) == 0 else { throw Failure.existingRoot }
        try createFile(root.appendingPathComponent("README-QA.txt"), text:
            "Synthetic source-inspection fixture. No model, command, or mutation tool was run.\n" +
            "Open this folder through Fusion's normal project picker before using its saved chat actions.\n")
        try createFile(sourceDirectory.appendingPathComponent("calculator.py"), text: source)

        guard let project = NativeChatProjectReference.forFolder(root, displayName: "QA source inspection") else {
            throw Failure.unsafeParent
        }
        let thread = try await library.createThread(project: project)
        _ = try await library.rename(threadID: thread.id, expectedRevision: thread.revision, title: title)

        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
            selectionGeneration: 1, requestID: "qa-source-" + UUID().uuidString.lowercased())
        try library.reserveRun(owner)
        defer { library.releaseRun(owner) }
        _ = try await library.beginExecution(prompt: "Inspect these saved synthetic source receipts.",
            userMessageID: UUID(), assistantMessageID: UUID(), provider: .developerDefault, owner: owner)

        let traceback = "  File \"src/calculator.py\", line 2, in total\n" +
            "AssertionError: synthetic QA traceback; no command was executed"
        let command = try await library.beginToolCall(owner: owner, callID: "qa-traceback",
            toolName: "runCommand", relativePath: ".")
        _ = try await library.recordToolOutcome(owner: owner, callID: command.callID,
            outcome: NativeChatToolOutcome(status: .failed,
                observedAtMilliseconds: observedTime(after: command), exitCode: 1,
                output: NativeChatToolOutput(observedUTF8: traceback)))
        _ = try await library.resolveToolDelivery(owner: owner, callID: command.callID, delivery: .delivered)

        let digest = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        let receipt: [String: Any] = [
            "path": "src/calculator.py", "byteCount": source.utf8.count,
            "sha256": digest, "recoveryPath": "README-QA.txt",
            "status": "written-and-verified", "fixture": "synthetic QA; no mutation tool executed",
        ]
        let receiptText = String(decoding: try JSONSerialization.data(withJSONObject: receipt,
            options: [.sortedKeys]), as: UTF8.self)
        let mutation = try await library.beginToolCall(owner: owner, callID: "qa-mutation",
            toolName: "replaceFile", relativePath: "src/calculator.py")
        _ = try await library.recordToolOutcome(owner: owner, callID: mutation.callID,
            outcome: NativeChatToolOutcome(status: .completed,
                observedAtMilliseconds: observedTime(after: mutation), exitCode: 0,
                output: NativeChatToolOutput(observedUTF8: receiptText)))
        _ = try await library.resolveToolDelivery(owner: owner, callID: mutation.callID, delivery: .delivered)
        _ = try await library.completeExecution(
            text: "Synthetic QA receipts saved. No model, command, or mutation tool ran.",
            finishReason: "fixture", usage: nil, owner: owner)

        let result = Result(threadID: thread.id, root: root)
        created = result
        return result
    }

    private static func observedTime(after record: NativeChatToolRecord) -> Int64 {
        max(record.requestedAtMilliseconds, Int64(Date().timeIntervalSince1970 * 1_000))
    }

    private static func validateParent() throws {
        var info = stat()
        guard parent.resolvingSymlinksInPath().path == parent.path,
              lstat(parent.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o7777 == 0o700, info.st_uid == getuid() else {
            throw Failure.unsafeParent
        }
    }

    private static func createFile(_ url: URL, text: String) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.existingRoot }
        defer { close(descriptor) }
        let data = Data(text.utf8)
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(descriptor, base.advanced(by: offset), raw.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw Failure.unavailable }
                offset += count
            }
        }
        guard fsync(descriptor) == 0 else { throw Failure.unavailable }
    }
}
#endif

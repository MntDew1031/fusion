import AppKit
import Darwin
import Foundation
import Observation

enum EditedCopyWriteOutcome: Equatable, Sendable {
    case exported
    case cancelled
    case destinationExists
    case uncertain
}

protocol EditedCopyWriting: Sendable {
    func writeNewCopy(_ bytes: Data, to destination: URL) async -> EditedCopyWriteOutcome
    func createNewFile(_ bytes: Data, to destination: URL) async -> EditedCopyCreationResult
}

extension EditedCopyWriting {
    func createNewFile(_ bytes: Data, to destination: URL) async -> EditedCopyCreationResult {
        .init(outcome: await writeNewCopy(bytes, to: destination), receipt: nil)
    }
}

/// A copy export never replaces an existing path. Source-file replacement uses
/// the separately reviewed M3 write-authority path and remains unavailable.
struct AtomicEditedCopyWriter: EditedCopyWriting {
    func createNewFile(_ bytes: Data, to destination: URL) async -> EditedCopyCreationResult {
        await VerifiedCreatedFileWriter.write(bytes, to: destination)
    }

    func writeNewCopy(_ bytes: Data, to destination: URL) async -> EditedCopyWriteOutcome {
        await Task.detached(priority: .userInitiated) {
            let scoped = destination.startAccessingSecurityScopedResource()
            defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
            return Self.writeSynchronously(bytes, to: destination)
        }.value
    }

    private static func writeSynchronously(_ bytes: Data, to destination: URL) -> EditedCopyWriteOutcome {
        guard !Task.isCancelled else { return .cancelled }
        guard destination.isFileURL, destination.host == nil || destination.host == "",
              destination.query == nil, destination.fragment == nil,
              !destination.lastPathComponent.isEmpty else { return .uncertain }
        if FileManager.default.fileExists(atPath: destination.path) { return .destinationExists }

        let parent = destination.deletingLastPathComponent()
        let temporary = parent.appendingPathComponent(".fusion-export-\(UUID().uuidString).tmp")
        var moved = false
        defer {
            if !moved { temporary.withUnsafeFileSystemRepresentation { if let path = $0 { _ = Darwin.unlink(path) } } }
        }

        let descriptor = temporary.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR) } ?? -1
        }
        guard descriptor >= 0 else { return .uncertain }
        var descriptorOpen = true
        defer { if descriptorOpen { _ = Darwin.close(descriptor) } }

        let wrote = bytes.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
        guard wrote, Darwin.fsync(descriptor) == 0, Darwin.close(descriptor) == 0 else { return .uncertain }
        descriptorOpen = false
        guard !Task.isCancelled else { return .cancelled }

        let renameResult = temporary.withUnsafeFileSystemRepresentation { temporaryPath in
            destination.withUnsafeFileSystemRepresentation { destinationPath in
                guard let temporaryPath, let destinationPath else { return Int32(-1) }
                return Darwin.renameatx_np(AT_FDCWD, temporaryPath, AT_FDCWD, destinationPath,
                                           UInt32(RENAME_EXCL))
            }
        }
        guard renameResult == 0 else { return errno == EEXIST ? .destinationExists : .uncertain }
        moved = true

        // Once the name exists, cancellation cannot truthfully be reported as
        // clean. Verify both bytes and the parent namespace before success.
        guard syncDirectory(parent), !Task.isCancelled else { return .uncertain }
        do {
            return try Data(contentsOf: destination, options: .mappedIfSafe) == bytes ? .exported : .uncertain
        } catch {
            return .uncertain
        }
    }

    private static func syncDirectory(_ directory: URL) -> Bool {
        let descriptor = directory.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { return false }
        defer { _ = Darwin.close(descriptor) }
        return Darwin.fsync(descriptor) == 0
    }
}

@MainActor
protocol EditedCopyDestinationChoosing {
    func chooseDestination(suggestedName: String, purpose: EditedCopyPurpose) -> URL?
}

enum EditedCopyPurpose: Equatable, Sendable { case exportCopy, createFile }

@MainActor
struct NativeEditedCopyDestinationChooser: EditedCopyDestinationChoosing {
    func chooseDestination(suggestedName: String, purpose: EditedCopyPurpose) -> URL? {
        let panel = NSSavePanel()
        panel.title = purpose == .createFile ? "Create File" : "Export Edited Copy"
        panel.prompt = purpose == .createFile ? "Create File" : "Export Copy"
        panel.message = purpose == .createFile
            ? "Choose a new filename. A file created inside the open project stays open for editing and saving."
            : "Choose a new file. Fusion will not replace an existing file or modify the source."
        panel.nameFieldStringValue = Self.suggestedName(suggestedName, purpose: purpose)
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.showsTagField = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func suggestedName(_ name: String, purpose: EditedCopyPurpose) -> String {
        purpose == .createFile ? name : copyName(for: name)
    }

    static func copyName(for name: String) -> String {
        let value = name as NSString
        let extensionName = value.pathExtension
        let stem = value.deletingPathExtension
        guard !extensionName.isEmpty, !stem.isEmpty else { return "\(name) copy" }
        return "\(stem) copy.\(extensionName)"
    }
}

@MainActor @Observable
final class EditedCopyExportStore {
    enum Phase: Equatable {
        case idle
        case choosing
        case writing
        case exported(String)
        case created(String)
        case destinationExists
        case uncertain
    }

    private(set) var phase: Phase = .idle
    private(set) var purpose: EditedCopyPurpose = .exportCopy
    var isBusy: Bool { phase == .choosing || phase == .writing }

    @ObservationIgnored private let chooser: any EditedCopyDestinationChoosing
    @ObservationIgnored private let writer: any EditedCopyWriting
    @ObservationIgnored private var operationID: UUID?
    @ObservationIgnored private var operation: Task<Void, Never>?

    init() {
        chooser = NativeEditedCopyDestinationChooser()
        writer = AtomicEditedCopyWriter()
    }

    init(chooser: any EditedCopyDestinationChoosing,
         writer: any EditedCopyWriting) {
        self.chooser = chooser
        self.writer = writer
    }

    func export(bytes: Data, suggestedName: String) {
        write(bytes: bytes, suggestedName: suggestedName, purpose: .exportCopy, isCurrent: { true }, onCreated: { _ in })
    }

    func createFile(bytes: Data, suggestedName: String, isCurrent: () -> Bool = { true },
                    onCreated: @escaping (VerifiedCreatedFile) -> Void = { _ in }) {
        write(bytes: bytes, suggestedName: suggestedName, purpose: .createFile, isCurrent: isCurrent, onCreated: onCreated)
    }

    private func write(bytes: Data, suggestedName: String, purpose: EditedCopyPurpose, isCurrent: () -> Bool,
                       onCreated: @escaping (VerifiedCreatedFile) -> Void) {
        guard !isBusy else { return }
        self.purpose = purpose
        phase = .choosing
        guard let destination = chooser.chooseDestination(suggestedName: suggestedName, purpose: purpose),
              isCurrent() else {
            phase = .idle
            return
        }
        let id = UUID()
        operationID = id
        phase = .writing
        let writer = self.writer
        operation = Task { [weak self] in
            let result: EditedCopyCreationResult
            if purpose == .createFile { result = await writer.createNewFile(bytes, to: destination) }
            else { result = .init(outcome: await writer.writeNewCopy(bytes, to: destination), receipt: nil) }
            let outcome = result.outcome
            guard let self, self.operationID == id else { return }
            self.operationID = nil
            self.operation = nil
            switch outcome {
            case .exported:
                if let receipt = result.receipt { onCreated(receipt) }
                self.phase = purpose == .createFile ? .created(destination.lastPathComponent) : .exported(destination.lastPathComponent)
            case .cancelled: self.phase = .idle
            case .destinationExists: self.phase = .destinationExists
            case .uncertain: self.phase = .uncertain
            }
        }
    }

    func waitForCompletion() async -> Phase {
        await operation?.value
        return phase
    }

    func dismissStatus() {
        guard !isBusy else { return }
        phase = .idle
    }
}

import CryptoKit
import Darwin
import Foundation

/// A bounded observation of the selected project's file paths and bytes.
/// Status rows alone miss writes to already modified files.
struct NativeAgentCommandChangeSummary: Sendable {
    private let created: Int
    private let removed: Int
    private let modified: Int
    private let renamed: Int

    static let none = Self(created: 0, removed: 0, modified: 0, renamed: 0)

    var label: String {
        if created == 1, removed == 0, modified == 0, renamed == 0 { return "1 project file created" }
        if removed == 1, created == 0, modified == 0, renamed == 0 { return "1 project file deleted" }
        if renamed == 1, created == 0, removed == 0, modified == 0 { return "1 project file renamed" }
        let count = created + removed + modified + renamed
        return "\(count) project \(count == 1 ? "file" : "files") changed"
    }

    struct Snapshot {
        fileprivate struct File: Equatable {
            let device: dev_t
            let inode: ino_t
            let mode: mode_t
            let bytes: Data
        }
        fileprivate var files: [Data: File] = [:]

        func changes(since old: Self) -> NativeAgentCommandChangeSummary {
            let removed = old.files.filter { files[$0.key] == nil }
            let created = files.filter { old.files[$0.key] == nil }
            var removedFiles = Array(removed.values)
            var renamed = 0
            for file in created.values {
                if let matching = removedFiles.firstIndex(of: file) {
                    renamed += 1
                    removedFiles.remove(at: matching)
                }
            }
            let modified = files.reduce(into: 0) { count, item in
                if let previous = old.files[item.key], previous != item.value { count += 1 }
            }
            return .init(created: created.count - renamed, removed: removed.count - renamed,
                         modified: modified, renamed: renamed)
        }
    }

    static func observe(_ prepared: NativeAgentPreparedCommand, deadline: UInt64,
                        cancelled: () -> Bool) throws -> Snapshot {
        let root = prepared.root
        let until = min(deadline, DispatchTime.now().uptimeNanoseconds + 300_000_000)
        var pending = ["."]
        var observed = Snapshot()
        var remainingBytes = 32 * 1_024 * 1_024
        var remainingEntries = 4_096
        let exclusions = prepared.restrictedWriteRoots ?? []
        while let path = pending.popLast() {
            guard !cancelled(), DispatchTime.now().uptimeNanoseconds < until else {
                throw NativeAgentCommandFailure.admissionTimedOut
            }
            let entries = try root.entries(path: path)
            remainingEntries -= entries.count
            guard remainingEntries >= 0 else { throw NativeAgentCommandFailure.unsafeTree }
            for item in entries {
                let location = root.url.appendingPathComponent(item.path)
                if NativeAgentProtectedPaths.restrictedWriteComponents.contains(item.name.lowercased()) ||
                    exclusions.contains(where: { location.path == $0.path || location.path.hasPrefix($0.path + "/") }) {
                    continue
                }
                if item.kind == "directory" {
                    pending.append(item.path)
                    continue
                }
                guard item.kind == "file", !cancelled(), DispatchTime.now().uptimeNanoseconds < until else {
                    throw NativeAgentCommandFailure.unsafeTree
                }
                let (file, chain) = try root.open(path: item.path, directory: false)
                try NativeAgentProtectedPaths.fusionPrivateStorage.validateUnprotectedPath(location, openedDescriptor: file.value)
                let state = try file.metadata()
                guard state.links == 1, state.size >= 0, state.size <= remainingBytes else {
                    throw NativeAgentCommandFailure.unsafeTree
                }
                var digest = SHA256()
                var offset = 0
                let length = Int(state.size)
                var buffer = [UInt8](repeating: 0, count: 32_768)
                while offset < length {
                    guard !cancelled(), DispatchTime.now().uptimeNanoseconds < until else {
                        throw NativeAgentCommandFailure.admissionTimedOut
                    }
                    let count = pread(file.value, &buffer, min(length - offset, buffer.count), off_t(offset))
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { throw AgentWorkspaceFailure.changed }
                    digest.update(data: Data(buffer.prefix(count)))
                    offset += count
                }
                guard try file.metadata() == state else { throw AgentWorkspaceFailure.changed }
                try root.verify(path: item.path, directory: false, chain: chain)
                remainingBytes -= offset
                observed.files[Data(item.path.utf8)] = .init(device: state.device, inode: state.inode,
                    mode: state.mode, bytes: Data(digest.finalize()))
            }
        }
        try root.validate()
        return observed
    }
}

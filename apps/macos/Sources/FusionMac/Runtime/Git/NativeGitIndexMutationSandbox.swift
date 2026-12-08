import Darwin
import Foundation

/// Closed command descriptions, not repository authority or a process owner.
/// The caller retains its lease, validates repository/config/attribute/index
/// observations, and calls Invocation.revalidate immediately before admission.
/// Path policy and metadata checks are not atomic same-user rename containment.
enum NativeGitIndexMutationSandbox {
    enum Failure: Error, Equatable { case invalidObjectID, invalidMode, invalidScratchFile, changedScratchFile }
    enum Command: Sendable {
        case configuration, status, head
        case blob(objectID: Data)
        case treeEntry(capturedOID: Data, path: Data)
        case emptyIndex, hashCapturedBlob
        case diff(path: Data, staged: Bool)
        case applyHunk(reverse: Bool)
        case candidateBlob(objectID: Data)
        case add(path: Data)
        case remove(path: Data)
        case cacheInfo(path: Data, mode: UInt32, objectID: Data)
    }
    struct Invocation: Sendable {
        let executable: URL
        let arguments: [String]
        let environment: [String: String]
        private let description: Description
        private let files: [FileBinding]
        fileprivate init(description: Description, arguments: [String], environment: [String: String], files: [FileBinding]) {
            self.description = description; self.arguments = arguments; self.environment = environment
            executable = description.tool.sandboxExecutable; self.files = files
        }
        func revalidate() throws {
            try description.revalidate()
            for file in files {
                guard try file.current() == file.observed else { throw Failure.changedScratchFile }
            }
        }
    }
    struct Description: Sendable {
        fileprivate let tool: NativeGitToolLocator.Tool
        private let base: NativeGitReadSandbox.Description
        let repository: URL
        let scratch: URL
        private let layout: NativeGitRepositoryLayout?
        private let objectsIdentity: DirectoryIdentity
        var candidateIndex: URL { scratch.appendingPathComponent("candidate.index") }
        var objects: URL { scratch.appendingPathComponent("objects", isDirectory: true) }
        var sealedPatch: URL { scratch.appendingPathComponent("sealed-patch") }
        var sealedInput: URL { scratch.appendingPathComponent("sealed-input") }
        fileprivate init(tool: NativeGitToolLocator.Tool, base: NativeGitReadSandbox.Description,
                         repository: URL, scratch: URL, layout: NativeGitRepositoryLayout?, objectsIdentity: DirectoryIdentity) {
            self.tool = tool; self.base = base; self.repository = repository; self.scratch = scratch
            self.layout = layout
            self.objectsIdentity = objectsIdentity
        }
        func revalidate() throws {
            try base.revalidate()
            guard try directoryIdentity(objects) == objectsIdentity,
                  try directoryIdentity(scratch).device == objectsIdentity.device else { throw Failure.changedScratchFile }
        }
        func invocation(for command: Command) throws -> Invocation {
            try revalidate()
            var arguments: [String]
            var files: [FileBinding] = []
            var mutation = false
            var readRepositoryObjects = false
            switch command {
            case .configuration:
                arguments = ["config", "--file", (layout?.commonDirectory ?? repository.appendingPathComponent(".git")).appendingPathComponent("config").path, "--no-includes", "--null", "--list"]
            case .status:
                arguments = ["status", "--porcelain=v2", "-z", "--branch", "--ahead-behind", "--untracked-files=all", "--find-renames=50%", "--ignore-submodules=all"]
            case .head: arguments = ["rev-parse", "--verify", "--quiet", "HEAD"]
            case .blob(let oid): arguments = ["cat-file", "blob", try objectID(oid)]
            case .treeEntry(let oid, let path):
                arguments = ["ls-tree", "-z", "--full-tree", try objectID(oid), "--", try argumentPath(path)]
            case .diff(let path, let staged):
                arguments = ["diff"] + (staged ? ["--cached"] : []) +
                    ["--patch", "--no-ext-diff", "--no-textconv", "--no-renames", "--no-color", "--no-relative",
                     "--src-prefix=a/", "--dst-prefix=b/", "--unified=3", "--inter-hunk-context=0", "--", try argumentPath(path)]
            case .applyHunk(let reverse):
                mutation = true; readRepositoryObjects = true
                files = [try binding(candidateIndex, kind: .index), try binding(sealedPatch, kind: .sealed)]
                arguments = ["apply", "--cached", "--whitespace=nowarn"] + (reverse ? ["--reverse"] : []) + ["--", sealedPatch.path]
            case .candidateBlob(let oid):
                mutation = true; readRepositoryObjects = true
                files = [try binding(candidateIndex, kind: .index)]
                arguments = ["cat-file", "blob", try objectID(oid)]
            case .emptyIndex:
                mutation = true
                files = [try binding(candidateIndex, kind: .absent)]
                arguments = ["read-tree", "--empty"]
            case .hashCapturedBlob:
                mutation = true
                files = [try binding(sealedInput, kind: .sealed)]
                arguments = ["hash-object", "-w", "--no-filters", "--", sealedInput.path]
            case .remove(let path):
                mutation = true
                arguments = ["update-index", "--force-remove", "--", try argumentPath(path)]
                files = [try binding(candidateIndex, kind: .index)]
            case .add(let path):
                mutation = true; readRepositoryObjects = true
                arguments = ["add", "--", try argumentPath(path)]
                files = [try binding(candidateIndex, kind: .index)]
            case .cacheInfo(let path, let mode, let oid):
                guard mode == 0o100644 || mode == 0o100755 else { throw Failure.invalidMode }
                mutation = true
                arguments = ["update-index", "--add", "--cacheinfo", String(mode, radix: 8) + "," + (try objectID(oid)) + "," + (try argumentPath(path))]
                files = [try binding(candidateIndex, kind: .index)]
            }
            var environment = NativeGitReadSandbox.environment(scratch: scratch, layout: layout)
            if mutation {
                environment["GIT_INDEX_FILE"] = candidateIndex.path
                environment["GIT_OBJECT_DIRECTORY"] = objects.path
            }
            if readRepositoryObjects {
                // Quote the single Git alternates entry so ':' and control bytes
                // in the authorized root cannot introduce another object store.
                let path = (layout?.commonDirectory ?? repository.appendingPathComponent(".git")).appendingPathComponent("objects").path
                environment["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = "\"" + path.utf8.map {
                    String(format: "\\%03o", Int($0))
                }.joined() + "\""
            }
            var common = NativeGitReadSandbox.commonArguments(repository: repository, layout: layout)
            for setting in ["core.ignorestat=false", "core.untrackedCache=false", "index.threads=1",
                            "index.recordEndOfIndexEntries=false", "index.recordOffsetTable=false"] {
                common += ["-c", setting]
            }
            let sandbox = NativeGitReadSandbox.sandboxArguments(git: tool.executable, repository: repository,
                scratch: scratch, layout: layout)
            return Invocation(description: self, arguments: sandbox + [tool.executable.path] + common + arguments,
                              environment: environment, files: files)
        }
    }
    /// Caller creates and retains a private scratch directory and its objects/
    /// child. No directory or file is created by this builder.
    static func prepare(tool: NativeGitToolLocator.Tool, repository: URL, scratch: URL,
                        layout: NativeGitRepositoryLayout? = nil) throws -> Description {
        let base = try NativeGitReadSandbox.prepare(tool: tool, repository: repository, scratch: scratch, layout: layout)
        let identity = try directoryIdentity(scratch.appendingPathComponent("objects", isDirectory: true))
        guard try directoryIdentity(scratch).device == identity.device else { throw Failure.invalidScratchFile }
        return Description(tool: tool, base: base, repository: repository, scratch: scratch,
            layout: layout, objectsIdentity: identity)
    }
    private static func argumentPath(_ bytes: Data) throws -> String {
        let path = try NativeGitReadSandbox.argumentPath(bytes)
        guard !path.split(separator: "/").contains(where: { $0.lowercased() == ".git" }) else {
            throw NativeGitReadSandbox.Failure.unsupportedPath
        }
        return path
    }
    private static func objectID(_ bytes: Data) throws -> String {
        guard bytes.count == 20, bytes.contains(where: { $0 != 0 }) else { throw Failure.invalidObjectID }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
    fileprivate struct DirectoryIdentity: Equatable, Sendable {
        let device: dev_t, inode: ino_t, generation: UInt32
    }
    private static func directoryIdentity(_ url: URL) throws -> DirectoryIdentity {
        try NativeGitReadSandbox.validateDirectory(url, privateToUser: true)
        var value = stat()
        guard lstat(url.path, &value) == 0, value.st_mode & S_IFMT == S_IFDIR, value.st_flags == 0 else {
            throw Failure.invalidScratchFile
        }
        return DirectoryIdentity(device: value.st_dev, inode: value.st_ino, generation: value.st_gen)
    }
    fileprivate enum FileKind: Sendable { case absent, index, sealed }
    fileprivate struct FileIdentity: Equatable, Sendable {
        let device: dev_t, inode: ino_t, generation: UInt32
        let mode: mode_t, uid: uid_t, links: nlink_t, flags: UInt32
        let size: off_t, modifiedSeconds: Int, modifiedNanos: Int, changedSeconds: Int, changedNanos: Int
        init(_ value: stat) {
            device = value.st_dev; inode = value.st_ino; generation = value.st_gen
            mode = value.st_mode; uid = value.st_uid; links = value.st_nlink; flags = value.st_flags
            size = value.st_size; modifiedSeconds = value.st_mtimespec.tv_sec; modifiedNanos = value.st_mtimespec.tv_nsec
            changedSeconds = value.st_ctimespec.tv_sec; changedNanos = value.st_ctimespec.tv_nsec
        }
    }
    fileprivate struct FileBinding: Sendable {
        let url: URL, kind: FileKind, observed: FileIdentity?
        func current() throws -> FileIdentity? {
            var value = stat()
            if lstat(url.path, &value) != 0 {
                guard errno == ENOENT, case .absent = kind else { throw Failure.invalidScratchFile }
                return nil
            }
            guard case .absent = kind else {
                guard value.st_mode & S_IFMT == S_IFREG, value.st_uid == getuid(), value.st_nlink == 1,
                      value.st_flags == 0, value.st_size >= 0 else { throw Failure.invalidScratchFile }
                switch kind {
                case .sealed:
                    guard value.st_size <= 1_048_576, value.st_mode & 0o222 == 0 else { throw Failure.invalidScratchFile }
                case .index:
                    guard value.st_size >= 32, value.st_size <= 64 * 1_048_576 else { throw Failure.invalidScratchFile }
                case .absent: break
                }
                return FileIdentity(value)
            }
            throw Failure.invalidScratchFile
        }
    }
    private static func binding(_ url: URL, kind: FileKind) throws -> FileBinding {
        let initial = FileBinding(url: url, kind: kind, observed: nil)
        return FileBinding(url: url, kind: kind, observed: try initial.current())
    }
}

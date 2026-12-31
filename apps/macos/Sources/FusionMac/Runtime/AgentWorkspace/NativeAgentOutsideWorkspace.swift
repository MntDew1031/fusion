import CryptoKit
import Darwin
import Foundation
import FusionCore

struct NativeAgentPreparedOutsideMutation {
    let review: NativeAgentMutationReview
    let rawURL: URL
    let canonicalURL: URL
    let canonicalParentURL: URL
    let leaf: String
    let originalIdentity: AgentWorkspaceMetadata?
    let provenance: Data?
    let destinationCanonicalURL: URL?
    let destinationParentURL: URL?
    let destinationLeaf: String?

    func selectingHunks(call: NativeWorkspaceToolCall, hunkIDs: Set<Int>) throws -> Self {
        guard review.operation == .replaceFile, review.selectedHunkCount == nil, let original = review.oldText,
              review.callID.utf8.elementsEqual(call.callID.utf8), review.grantID.utf8.elementsEqual(call.grantID.utf8),
              review.path.utf8.elementsEqual(call.arguments.path.utf8), review.toolName == call.toolName else {
            throw NativeAgentMutationFailure.unavailable
        }
        let plan = try NativeAgentMutationHunkPlan(originalText: original, proposedText: review.newText)
        let selected = try plan.selectedText(hunkIDs: hunkIDs)
        if hunkIDs.count == plan.hunks.count { return self }
        let revised = try NativeAgentMutationReview(call: call, oldText: original, sourceIdentity: review.sourceIdentity,
            proposedText: selected, selectedHunks: .init(count: hunkIDs.count, total: plan.hunks.count))
        return .init(review: revised, rawURL: rawURL, canonicalURL: canonicalURL, canonicalParentURL: canonicalParentURL,
                     leaf: leaf, originalIdentity: originalIdentity, provenance: provenance,
                     destinationCanonicalURL: destinationCanonicalURL, destinationParentURL: destinationParentURL,
                     destinationLeaf: destinationLeaf)
    }
}

/// Supervised outside-project file operations under exact consent or Full access.
/// Every path and opened descriptor is checked against `NativeAgentProtectedPaths`.
enum NativeAgentOutsideWorkspace {
    static let protectedRefusalMessage = "This path is protected from agent tools. Fusion recovery and checkpoint records remain protected under Full access."

    static func handlesCall(_ call: NativeWorkspaceToolCall) -> Bool {
        call.arguments.path.hasPrefix("/") || (call.arguments.destination?.hasPrefix("/") == true)
    }

    static func resolveURL(rawPath: String, projectRoot: URL, protectedPaths: NativeAgentProtectedPaths?) throws -> (raw: URL, canonical: URL) {
        let rawURL: URL
        if rawPath.hasPrefix("/") {
            rawURL = URL(fileURLWithPath: rawPath).standardizedFileURL
        } else {
            rawURL = (rawPath == "." ? projectRoot : projectRoot.appendingPathComponent(rawPath)).standardizedFileURL
        }
        guard rawURL.isFileURL, rawURL.path.hasPrefix("/"), !rawURL.path.contains("\0") else {
            throw AgentWorkspaceFailure.invalidPath
        }
        try protectedPaths?.validateUnprotectedPath(rawURL)
        let canonical = NativeAgentProtectedPaths.resolveCanonicalPath(rawURL)
        try protectedPaths?.validateUnprotectedPath(canonical)
        return (rawURL, canonical)
    }

    static func execute(_ call: NativeWorkspaceToolCall, root: AgentWorkspaceRoot,
                        protectedPaths: NativeAgentProtectedPaths?) throws -> String {
        let (_, canonical) = try resolveURL(rawPath: call.arguments.path, projectRoot: root.url, protectedPaths: protectedPaths)
        switch call.toolName {
        case "readFile":
            let value = try readFile(at: canonical, protectedPaths: protectedPaths)
            struct Result: Encodable { let path: String; let text: String; let byteCount: Int; let sha256: String }
            return try root.encode(Result(path: call.arguments.path, text: value.text, byteCount: value.bytes.count,
                                          sha256: root.mutationHash(value.bytes)))
        case "readFileRange":
            guard let start = call.arguments.startLine, let count = call.arguments.maxLines else {
                throw AgentWorkspaceFailure.invalidRange
            }
            return try readRangeJSON(displayPath: call.arguments.path, canonicalURL: canonical, startLine: start,
                                     maxLines: count, root: root, protectedPaths: protectedPaths)
        case "listDirectory":
            return try listJSON(displayPath: call.arguments.path, canonicalURL: canonical,
                                root: root, protectedPaths: protectedPaths)
        case "searchFiles":
            return try searchJSON(displayPath: call.arguments.path, canonicalURL: canonical,
                                  query: call.arguments.query!, root: root, protectedPaths: protectedPaths)
        default:
            throw AgentWorkspaceFailure.unsupportedTool
        }
    }

    static func prepareMutation(_ call: NativeWorkspaceToolCall, root: AgentWorkspaceRoot,
                                protectedPaths: NativeAgentProtectedPaths?) throws -> NativeAgentPreparedOutsideMutation {
        let (rawURL, canonicalURL) = try resolveURL(rawPath: call.arguments.path, projectRoot: root.url, protectedPaths: protectedPaths)
        try protectedPaths?.validateRestrictedWrite(rawURL, projectRoot: root.url)
        try protectedPaths?.validateRestrictedWrite(canonicalURL, projectRoot: root.url)
        guard canonicalURL.path != "/", !canonicalURL.lastPathComponent.isEmpty else {
            throw AgentWorkspaceFailure.invalidPath
        }
        let parentURL = canonicalURL.deletingLastPathComponent()
        let leaf = canonicalURL.lastPathComponent
        let parent = try openCanonicalDirectory(parentURL, protectedPaths: protectedPaths)
        try root.requireWritableMutationParent(parent)
        try protectedPaths?.validateRestrictedWrite(canonicalURL, projectRoot: root.url, parentDescriptor: parent.value)
        var original: String?, originalIdentity: AgentWorkspaceMetadata?
        var sourceIdentity: ProjectFileIdentity?
        var provenance: Data?
        var proposedText = call.arguments.text
        if call.toolName == "createFile" || call.toolName == "createDirectory" {
            try root.requireAbsent(parent.value, leaf)
        } else {
            if call.toolName == "movePath" {
                var named = stat()
                guard Darwin.fstatat(parent.value, leaf, &named, AT_SYMLINK_NOFOLLOW) == 0,
                      named.st_mode & S_IFMT == S_IFREG, named.st_nlink == 1,
                      named.st_size >= 0, named.st_size <= NativeWorkspaceToolLimits.maximumTextBytes else {
                    throw NativeAgentMutationFailure.unsupportedMove
                }
            }
            let (file, contents) = try openAndReadFile(parent: parent, leaf: leaf, canonicalURL: canonicalURL,
                                                       protectedPaths: protectedPaths)
            if ["replaceFile", "editFile"].contains(call.toolName), root.mutationHash(contents.bytes) != call.arguments.expectedHash {
                throw NativeAgentMutationFailure.conflict
            }
            let identity = try file.metadata()
            provenance = try root.requirePlainMetadata(file)
            if call.toolName != "movePath" {
                try NativeAgentFileMetadata.requireReproducibleGroup(identity.group, inherited: parent.metadata().group)
            }
            guard identity.links == 1 else { throw NativeAgentMutationFailure.unavailable }
            guard try root.readMutationBytes(file) == contents.bytes else { throw NativeAgentMutationFailure.conflict }
            var metadata = stat()
            guard Darwin.fstat(file.value, &metadata) == 0 else { throw NativeAgentMutationFailure.unavailable }
            sourceIdentity = try ProjectDescriptorIdentity(metadata: metadata).fileIdentity
            original = contents.text; originalIdentity = identity
            if call.toolName == "editFile" {
                guard let oldText = call.arguments.oldText, let newText = call.arguments.newText else {
                    throw NativeAgentMutationFailure.missingEdit
                }
                proposedText = try root.exactNativeEdit(contents.bytes, oldText: oldText, newText: newText)
            }
        }
        let destinationCanonical: URL?
        let destinationParent: URL?
        let destinationLeaf: String?
        if call.toolName == "movePath" {
            guard let target = call.arguments.destination,
                  call.arguments.path.compare(target, options: [.caseInsensitive, .diacriticInsensitive],
                                              locale: Locale(identifier: "en_US_POSIX")) != .orderedSame else {
                throw NativeAgentMutationFailure.unsupportedMove
            }
            let (rawDestination, resolvedDest) = try resolveURL(rawPath: target, projectRoot: root.url, protectedPaths: protectedPaths)
            try protectedPaths?.validateRestrictedWrite(rawDestination, projectRoot: root.url)
            try protectedPaths?.validateRestrictedWrite(resolvedDest, projectRoot: root.url)
            guard resolvedDest.path != "/", !resolvedDest.lastPathComponent.isEmpty,
                  canonicalURL.path.compare(resolvedDest.path, options: [.caseInsensitive, .diacriticInsensitive],
                                            locale: Locale(identifier: "en_US_POSIX")) != .orderedSame else {
                throw NativeAgentMutationFailure.unsupportedMove
            }
            let destParentURL = resolvedDest.deletingLastPathComponent()
            let destLeaf = resolvedDest.lastPathComponent
            let destParentFD = try openCanonicalDirectory(destParentURL, protectedPaths: protectedPaths)
            try root.requireWritableMutationParent(destParentFD)
            try protectedPaths?.validateRestrictedWrite(resolvedDest, projectRoot: root.url, parentDescriptor: destParentFD.value)
            try root.requireAbsent(destParentFD.value, destLeaf)
            destinationCanonical = resolvedDest
            destinationParent = destParentURL
            destinationLeaf = destLeaf
        } else {
            destinationCanonical = nil; destinationParent = nil; destinationLeaf = nil
        }
        let review = try NativeAgentMutationReview(call: call, oldText: original, sourceIdentity: sourceIdentity, proposedText: proposedText)
        return NativeAgentPreparedOutsideMutation(
            review: review, rawURL: rawURL, canonicalURL: canonicalURL, canonicalParentURL: parentURL, leaf: leaf,
            originalIdentity: originalIdentity, provenance: provenance, destinationCanonicalURL: destinationCanonical,
            destinationParentURL: destinationParent, destinationLeaf: destinationLeaf
        )
    }

    static func commitMutation(
        _ pending: NativeAgentPreparedOutsideMutation,
        root: AgentWorkspaceRoot,
        protectedPaths: NativeAgentProtectedPaths?,
        authorization: NativeWorkspacePublicationFence,
        revalidateAuthority: () throws -> Void = {}
    ) -> NativeAgentMutationCommitResult {
        if pending.review.operation == .createDirectory || pending.review.operation == .moveFile {
            let result = commitPathMutation(pending, root: root, protectedPaths: protectedPaths, authorization: authorization, revalidateAuthority: revalidateAuthority)
            return .init(toolResult: result, disposition: result.success ? .mayHaveChanged : .noCommit)
        }
        var committed = false
        var stagedLeaf: String?
        var stagedParent: AgentWorkspaceDescriptor?
        do {
            try Task.checkCancellation()
            guard authorization.authorize(grantID: pending.review.grantID) else { throw CancellationError() }
            try revalidateAuthority()
            try protectedPaths?.validateUnprotectedPath(pending.rawURL)
            try protectedPaths?.validateUnprotectedPath(pending.canonicalURL)
            try protectedPaths?.validateRestrictedWrite(pending.rawURL, projectRoot: root.url)
            let parent = try openCanonicalDirectory(pending.canonicalParentURL, protectedPaths: protectedPaths)
            try protectedPaths?.validateRestrictedWrite(pending.canonicalURL, projectRoot: root.url, parentDescriptor: parent.value)
            stagedParent = parent
            try validateDestination(pending, parent: parent, root: root)
            let newBytes = Data(pending.review.newText.utf8)
            let stageName = ".fusion-stage-\(pending.review.id.uuidString.lowercased())"
            let stage = try root.createMutationFile(parent: parent.value, name: stageName, bytes: newBytes)
            stagedLeaf = stageName
            if let originalIdentity = pending.originalIdentity {
                guard Darwin.fchown(stage.value, originalIdentity.owner, originalIdentity.group) == 0,
                      Darwin.fchmod(stage.value, originalIdentity.mode & 0o777) == 0,
                      Darwin.fsync(stage.value) == 0 else {
                    throw NativeAgentMutationFailure.unavailable
                }
            }
            let stageProvenance = try root.requirePlainMetadata(stage)
            let stageIdentity = try stage.metadata()
            guard Darwin.fsync(parent.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
            try Task.checkCancellation()
            try validateDestination(pending, parent: parent, root: root)
            try root.authenticateMutationFile(parent: parent.value, leaf: stageName, expected: stageIdentity,
                                              bytes: newBytes)
            let flags = UInt32(RENAME_NOFOLLOW_ANY) | UInt32(pending.review.toolName == "createFile" ? RENAME_EXCL : RENAME_SWAP)
            let renamed = try authorization.performAuthorized(grantID: pending.review.grantID) {
                try Task.checkCancellation()
                try revalidateAuthority()
                try protectedPaths?.validateRestrictedWrite(pending.canonicalURL, projectRoot: root.url, parentDescriptor: parent.value)
                return Darwin.renameatx_np(parent.value, stageName, parent.value, pending.leaf, flags)
            }
            guard renamed == 0 else { throw NativeAgentMutationFailure.conflict }
            committed = true
            _ = Darwin.unlinkat(parent.value, stageName, 0)
            stagedLeaf = nil
            guard Darwin.fsync(parent.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
            try root.authenticateMutationFile(parent: parent.value, leaf: pending.leaf, expected: stageIdentity,
                                              bytes: newBytes)
            let committedFile = try AgentWorkspaceDescriptor(
                Darwin.openat(parent.value, pending.leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            )
            try protectedPaths?.validateUnprotectedPath(pending.canonicalURL, openedDescriptor: committedFile.value)
            var rootStat = stat(), committedStat = stat()
            guard Darwin.fstat(root.descriptor.value, &rootStat) == 0,
                  Darwin.fstat(committedFile.value, &committedStat) == 0 else {
                throw NativeAgentMutationFailure.unavailable
            }
            let verified = try NativeAgentVerifiedMutation(
                review: pending.review,
                rootIdentity: ProjectDescriptorIdentity(metadata: rootStat).fileIdentity,
                committedIdentity: ProjectDescriptorIdentity(metadata: committedStat).fileIdentity,
                bytes: newBytes,
                mode: UInt16(stageIdentity.mode & 0o777),
                groupID: UInt32(stageIdentity.group),
                provenance: stageProvenance
            )
            struct Receipt: Encodable {
                let path: String; let byteCount: Int; let sha256: String; let recoveryPath: String
                let selectedHunkCount: Int?
                let message: String?
                let status = "written-and-verified"
            }
            let recoveryPath = ".fusion-agent-recovery-\(pending.review.id.uuidString.lowercased())"
            let sha256 = root.mutationHash(newBytes)
            let partial = pending.review.selectedHunks.map {
                NativeAgentSelectedMutationReceipt(review: pending.review, byteCount: newBytes.count, sha256: sha256, selection: $0)
            }
            return .init(
                toolResult: .init(
                    success: true,
                    output: try root.encode(Receipt(
                        path: pending.review.path,
                        byteCount: newBytes.count,
                        sha256: sha256,
                        recoveryPath: recoveryPath,
                        selectedHunkCount: partial?.count, message: partial?.selection.message
                    )),
                    selectedMutation: partial
                ),
                disposition: .verified(verified)
            )
        } catch {
            if let stagedParent, let stagedLeaf {
                _ = Darwin.unlinkat(stagedParent.value, stagedLeaf, 0)
            }
            if committed {
                return .init(
                    toolResult: .init(success: false, output: "The file may have changed, but final verification did not complete. Do not retry automatically; inspect the destination."),
                    disposition: .mayHaveChanged
                )
            }
            let reason = failureMessage(for: error, defaultMessage: "The file could not be safely written.")
            return .init(
                toolResult: .init(success: false, output: reason + " No destination file was written by this attempt."),
                disposition: .noCommit
            )
        }
    }

    private static func commitPathMutation(
        _ pending: NativeAgentPreparedOutsideMutation,
        root: AgentWorkspaceRoot,
        protectedPaths: NativeAgentProtectedPaths?,
        authorization: NativeWorkspacePublicationFence,
        revalidateAuthority: () throws -> Void
    ) -> NativeWorkspaceToolResult {
        var committed = false
        do {
            try Task.checkCancellation()
            guard authorization.authorize(grantID: pending.review.grantID) else { throw CancellationError() }
            try revalidateAuthority()
            try protectedPaths?.validateUnprotectedPath(pending.rawURL)
            try protectedPaths?.validateUnprotectedPath(pending.canonicalURL)
            try protectedPaths?.validateRestrictedWrite(pending.rawURL, projectRoot: root.url)
            let sourceParent = try openCanonicalDirectory(pending.canonicalParentURL, protectedPaths: protectedPaths)
            try protectedPaths?.validateRestrictedWrite(pending.canonicalURL, projectRoot: root.url, parentDescriptor: sourceParent.value)
            try validateDestination(pending, parent: sourceParent, root: root)
            let recoveryPath = ".fusion-agent-recovery-\(pending.review.id.uuidString.lowercased())"

            if pending.review.operation == .createDirectory {
                let created = try authorization.performAuthorized(grantID: pending.review.grantID) {
                    try Task.checkCancellation()
                    try revalidateAuthority()
                    try protectedPaths?.validateRestrictedWrite(pending.canonicalURL, projectRoot: root.url, parentDescriptor: sourceParent.value)
                    return Darwin.mkdirat(sourceParent.value, pending.leaf, 0o755)
                }
                guard created == 0 else { throw NativeAgentMutationFailure.conflict }
                committed = true
                let dir = try AgentWorkspaceDescriptor(
                    Darwin.openat(sourceParent.value, pending.leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                )
                try protectedPaths?.validateUnprotectedPath(pending.canonicalURL, openedDescriptor: dir.value)
                let endpointIdentity = try dir.metadata()
                guard Darwin.fsync(sourceParent.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
                let receipt = OutsidePathReceipt(
                    operation: pending.review.operation.rawValue,
                    path: pending.review.path,
                    destination: nil,
                    byteCount: nil,
                    sha256: nil,
                    identity: .init(endpointIdentity),
                    recoveryPath: recoveryPath
                )
                return .init(success: true, output: try root.encode(receipt))
            } else {
                guard let destCanonical = pending.destinationCanonicalURL,
                      let destParentURL = pending.destinationParentURL,
                      let destLeaf = pending.destinationLeaf else {
                    throw NativeAgentMutationFailure.unavailable
                }
                try protectedPaths?.validateUnprotectedPath(destCanonical)
                let destParent = try openCanonicalDirectory(destParentURL, protectedPaths: protectedPaths)
                try protectedPaths?.validateRestrictedWrite(destCanonical, projectRoot: root.url, parentDescriptor: destParent.value)
                try root.requireAbsent(destParent.value, destLeaf)
                let moved = try authorization.performAuthorized(grantID: pending.review.grantID) {
                    try Task.checkCancellation()
                    try revalidateAuthority()
                    try protectedPaths?.validateRestrictedWrite(pending.canonicalURL, projectRoot: root.url, parentDescriptor: sourceParent.value)
                    try protectedPaths?.validateRestrictedWrite(destCanonical, projectRoot: root.url, parentDescriptor: destParent.value)
                    return Darwin.renameatx_np(sourceParent.value, pending.leaf, destParent.value, destLeaf,
                                              UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY))
                }
                guard moved == 0 else { throw NativeAgentMutationFailure.conflict }
                committed = true
                let file = try AgentWorkspaceDescriptor(
                    Darwin.openat(destParent.value, destLeaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                )
                try protectedPaths?.validateUnprotectedPath(destCanonical, openedDescriptor: file.value)
                let endpointIdentity = try file.metadata()
                guard Darwin.fsync(sourceParent.value) == 0, Darwin.fsync(destParent.value) == 0 else {
                    throw NativeAgentMutationFailure.unavailable
                }
                let oldBytes = pending.review.oldText.map { Data($0.utf8) }
                let receipt = OutsidePathReceipt(
                    operation: pending.review.operation.rawValue,
                    path: pending.review.path,
                    destination: pending.review.destination,
                    byteCount: oldBytes?.count,
                    sha256: oldBytes.map { root.mutationHash($0) },
                    identity: .init(endpointIdentity),
                    recoveryPath: recoveryPath
                )
                return .init(success: true, output: try root.encode(receipt))
            }
        } catch {
            if committed {
                return .init(success: false, output: "The path may have changed, but final verification did not complete. Do not retry automatically; inspect both paths.")
            }
            let reason = failureMessage(for: error, defaultMessage: "The path operation could not be safely completed.")
            return .init(success: false, output: reason + " Fusion did not create or move the requested path.")
        }
    }

    private static func validateDestination(_ pending: NativeAgentPreparedOutsideMutation,
                                            parent: AgentWorkspaceDescriptor, root: AgentWorkspaceRoot) throws {
        if let identity = pending.originalIdentity, let text = pending.review.oldText {
            var named = stat()
            guard Darwin.fstatat(parent.value, pending.leaf, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  AgentWorkspaceMetadata(named) == identity else {
                throw NativeAgentMutationFailure.conflict
            }
            try root.authenticateMutationFile(parent: parent.value, leaf: pending.leaf, expected: identity,
                                              bytes: Data(text.utf8))
        } else {
            try root.requireAbsent(parent.value, pending.leaf)
        }
    }

    static func failureMessage(for error: Error, defaultMessage: String) -> String {
        if error is CancellationError { return "The operation was cancelled." }
        if let protection = error as? NativeAgentProtectedPathFailure {
            return protection == .privateStorage ? protectedRefusalMessage : protection.localizedDescription
        }
        if let failure = error as? NativeAgentMutationFailure { return failure.localizedDescription }
        if let failure = error as? AgentWorkspaceFailure { return failure.message }
        return defaultMessage
    }

    private static func openCanonicalDirectory(_ canonicalURL: URL,
                                               protectedPaths: NativeAgentProtectedPaths?) throws -> AgentWorkspaceDescriptor {
        let physicalURL = NativeAgentProtectedPaths.resolveCanonicalPath(canonicalURL)
        try protectedPaths?.validateUnprotectedPath(physicalURL)
        let physicalPath: String
        if let resolved = Darwin.realpath(physicalURL.path, nil) {
            defer { Darwin.free(resolved) }
            physicalPath = String(cString: resolved)
        } else {
            physicalPath = physicalURL.path
        }
        let verifiedURL = URL(fileURLWithPath: physicalPath)
        try protectedPaths?.validateUnprotectedPath(verifiedURL)
        let dir = try AgentWorkspaceRoot.openAbsoluteDirectory(physicalPath)
        try protectedPaths?.validateUnprotectedPath(verifiedURL, openedDescriptor: dir.value)
        return dir
    }

    private static func openAndReadFile(
        parent: AgentWorkspaceDescriptor,
        leaf: String,
        canonicalURL: URL,
        protectedPaths: NativeAgentProtectedPaths?,
        maximumBytes: Int = NativeWorkspaceToolLimits.maximumTextBytes
    ) throws -> (AgentWorkspaceDescriptor, (text: String, bytes: Data)) {
        let fd = Darwin.openat(parent.value, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        let file = try AgentWorkspaceDescriptor(fd)
        try protectedPaths?.validateUnprotectedPath(canonicalURL, openedDescriptor: file.value)
        let before = try file.metadata()
        guard before.kind == "file", before.size >= 0 else { throw AgentWorkspaceFailure.unavailable }
        guard before.size <= maximumBytes else { throw AgentWorkspaceFailure.tooLarge }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            try Task.checkCancellation()
            let count = Darwin.read(file.value, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw AgentWorkspaceFailure.unavailable
            }
            if count == 0 { break }
            guard data.count + count <= maximumBytes else { throw AgentWorkspaceFailure.tooLarge }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard try file.metadata() == before, data.count == before.size else { throw AgentWorkspaceFailure.changed }
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { throw AgentWorkspaceFailure.notText }
        return (file, (text, data))
    }

    private static func readFile(
        at canonicalURL: URL,
        protectedPaths: NativeAgentProtectedPaths?,
        maximumBytes: Int = NativeWorkspaceToolLimits.maximumTextBytes
    ) throws -> (text: String, bytes: Data) {
        guard canonicalURL.path != "/", !canonicalURL.lastPathComponent.isEmpty else {
            throw AgentWorkspaceFailure.invalidPath
        }
        let parent = try openCanonicalDirectory(canonicalURL.deletingLastPathComponent(), protectedPaths: protectedPaths)
        let (_, contents) = try openAndReadFile(parent: parent, leaf: canonicalURL.lastPathComponent,
                                                canonicalURL: canonicalURL, protectedPaths: protectedPaths,
                                                maximumBytes: maximumBytes)
        return contents
    }

    private static func readRangeJSON(
        displayPath: String,
        canonicalURL: URL,
        startLine: Int,
        maxLines: Int,
        root: AgentWorkspaceRoot,
        protectedPaths: NativeAgentProtectedPaths?
    ) throws -> String {
        guard startLine >= 1, (1...200).contains(maxLines) else { throw AgentWorkspaceFailure.invalidRange }
        let file = try readFile(at: canonicalURL, protectedPaths: protectedPaths)
        let bytes = Array(file.bytes)
        var lines = [Range<Int>]()
        var begin = 0, index = 0
        while index < bytes.count {
            try Task.checkCancellation()
            let current = bytes[index]
            index += 1
            if current == 10 || current == 13 {
                if current == 13, index < bytes.count, bytes[index] == 10 { index += 1 }
                lines.append(begin..<index); begin = index
            }
        }
        if begin < bytes.count { lines.append(begin..<bytes.count) }
        guard !lines.isEmpty || startLine == 1 else { throw AgentWorkspaceFailure.invalidRange }
        var selected = Data()
        var next = startLine - 1, count = 0
        while next < lines.count, count < maxLines {
            let line = lines[next]
            if selected.count + line.count > NativeWorkspaceToolLimits.maximumFragmentBytes {
                guard count > 0 else { throw AgentWorkspaceFailure.rangeLineTooLarge }
                break
            }
            selected.append(file.bytes.subdata(in: line)); next += 1; count += 1
        }
        guard let text = String(data: selected, encoding: .utf8) else { throw AgentWorkspaceFailure.notText }
        struct Result: Encodable {
            let path: String; let text: String; let byteCount: Int; let fullFileByteCount: Int
            let sha256: String; let totalLines: Int; let startLine: Int; let endLine: Int
            let nextStartLine: Int?; let truncated: Bool
        }
        return try root.encode(Result(
            path: displayPath, text: text, byteCount: selected.count, fullFileByteCount: file.bytes.count,
            sha256: root.mutationHash(file.bytes), totalLines: lines.count, startLine: startLine,
            endLine: min(next, lines.count), nextStartLine: next < lines.count ? next + 1 : nil,
            truncated: next < lines.count
        ))
    }

    private static func listEntries(
        displayPath: String,
        canonicalURL: URL,
        protectedPaths: NativeAgentProtectedPaths?
    ) throws -> [AgentWorkspaceEntry] {
        let directory = try openCanonicalDirectory(canonicalURL, protectedPaths: protectedPaths)
        let before = try directory.metadata()
        let streamFD = Darwin.openat(directory.value, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard streamFD >= 0 else { throw AgentWorkspaceFailure.unavailable }
        guard let stream = Darwin.fdopendir(streamFD) else {
            Darwin.close(streamFD); throw AgentWorkspaceFailure.unavailable
        }
        defer { Darwin.closedir(stream) }
        var result: [AgentWorkspaceEntry] = []
        var scanned = 0
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let item = Darwin.readdir(stream) else {
                guard errno == 0 else { throw AgentWorkspaceFailure.unavailable }
                break
            }
            let nameLength = Int(item.pointee.d_namlen)
            let name = withUnsafeBytes(of: item.pointee.d_name) { String(bytes: $0.prefix(nameLength), encoding: .utf8) }
            guard let name else { throw AgentWorkspaceFailure.notText }
            if name == "." || name == ".." { continue }
            scanned += 1
            guard scanned <= AgentWorkspaceRoot.directoryScanLimit else { throw AgentWorkspaceFailure.enumerationLimit }
            if protectedPaths != nil, AgentWorkspaceRoot.isRecoveryName(name) { continue }
            let childCanonical = canonicalURL.appendingPathComponent(name)
            if let protectedPaths, (try? protectedPaths.validateUnprotectedPath(childCanonical)) == nil {
                continue
            }
            let entryPath = displayPath == "/" ? "/\(name)" : "\(displayPath.hasSuffix("/") ? String(displayPath.dropLast()) : displayPath)/\(name)"
            var linked = stat()
            guard Darwin.fstatat(directory.value, name, &linked, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let metadata = AgentWorkspaceMetadata(linked)
            result.append(.init(name: name, path: entryPath,
                                kind: metadata.device == before.device ? metadata.kind : "mount"))
        }
        return result.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
    }

    private static func listJSON(
        displayPath: String,
        canonicalURL: URL,
        root: AgentWorkspaceRoot,
        protectedPaths: NativeAgentProtectedPaths?
    ) throws -> String {
        let all = try listEntries(displayPath: displayPath, canonicalURL: canonicalURL, protectedPaths: protectedPaths)
        struct Result: Encodable { let path: String; let entries: [AgentWorkspaceEntry]; let hasMore: Bool; let limit: Int; let totalEntries: Int }
        var selected = Array(all.prefix(AgentWorkspaceRoot.resultLimit))
        while true {
            do {
                return try root.encode(Result(path: displayPath, entries: selected, hasMore: selected.count < all.count,
                                              limit: AgentWorkspaceRoot.resultLimit, totalEntries: all.count))
            } catch AgentWorkspaceFailure.tooLarge {
                guard !selected.isEmpty else { throw AgentWorkspaceFailure.tooLarge }
                selected.removeLast()
            }
        }
    }

    private static func searchJSON(
        displayPath: String,
        canonicalURL: URL,
        query: String,
        root: AgentWorkspaceRoot,
        protectedPaths: NativeAgentProtectedPaths?
    ) throws -> String {
        struct Result: Encodable {
            let entries: [AgentWorkspaceEntry]
            let hasMore: Bool
            let limit: Int
            let scannedEntries: Int
            let skippedLargeFiles: Int
            let skippedBinaryFiles: Int
            let skippedLinksAndSpecialFiles: Int
            let scanLimitReached: Bool
            let contentBytesRead: Int
            let matching: String
        }
        var pending: [(String, URL, Int)] = [(displayPath, canonicalURL, 0)]
        var matches: [AgentWorkspaceEntry] = []
        var scanned = 0, large = 0, binary = 0, special = 0, bytesRead = 0
        var limited = false
        search: while let (dirDisplay, dirCanonical, depth) = pending.popLast() {
            try Task.checkCancellation()
            guard depth < 32 else { limited = true; continue }
            let values = try listEntries(displayPath: dirDisplay, canonicalURL: dirCanonical, protectedPaths: protectedPaths)
            var children: [(String, URL, Int)] = []
            for entry in values {
                try Task.checkCancellation()
                guard scanned < 2048, bytesRead < 1_048_576 else { limited = true; break search }
                scanned += 1
                let childCanonical = dirCanonical.appendingPathComponent(entry.name)
                if let protectedPaths, (try? protectedPaths.validateUnprotectedPath(childCanonical)) == nil { continue }
                var matched = entry.path.localizedCaseInsensitiveContains(query)
                if entry.kind == "directory" { children.append((entry.path, childCanonical, depth + 1)) }
                if entry.kind == "file" && !matched {
                    do {
                        let value = try readFile(at: childCanonical, protectedPaths: protectedPaths,
                                                 maximumBytes: NativeWorkspaceToolLimits.maximumFragmentBytes)
                        bytesRead += value.bytes.count
                        matched = value.text.localizedCaseInsensitiveContains(query)
                    } catch AgentWorkspaceFailure.tooLarge { large += 1 }
                    catch AgentWorkspaceFailure.notText { binary += 1 }
                } else if entry.kind != "file" && entry.kind != "directory" { special += 1 }
                if matched {
                    matches.append(entry)
                    if matches.count > AgentWorkspaceRoot.resultLimit { limited = true; break search }
                }
            }
            pending.append(contentsOf: children.reversed())
        }
        var selected = Array(matches.prefix(AgentWorkspaceRoot.resultLimit))
        let matchingDescription = protectedPaths == nil
            ? "Case-insensitive literal match in paths or complete UTF-8 file contents; symbolic links are excluded."
            : "Case-insensitive literal match in paths or complete UTF-8 file contents; symbolic links and Fusion private paths are excluded."
        while true {
            do {
                return try root.encode(Result(
                    entries: selected,
                    hasMore: limited || selected.count < matches.count,
                    limit: AgentWorkspaceRoot.resultLimit,
                    scannedEntries: scanned,
                    skippedLargeFiles: large,
                    skippedBinaryFiles: binary,
                    skippedLinksAndSpecialFiles: special,
                    scanLimitReached: limited,
                    contentBytesRead: bytesRead,
                    matching: matchingDescription
                ))
            } catch AgentWorkspaceFailure.tooLarge {
                guard !selected.isEmpty else { throw AgentWorkspaceFailure.tooLarge }
                selected.removeLast()
            }
        }
    }

    private struct OutsideJournalIdentity: Encodable {
        let device: String
        let inode: String
        let kind: String
        let mode: UInt32
        let owner: UInt32
        let group: UInt32
        init(_ value: AgentWorkspaceMetadata) {
            device = String(value.device); inode = String(value.inode); kind = value.kind
            mode = UInt32(value.mode); owner = value.owner; group = value.group
        }
    }

    private struct OutsidePathReceipt: Encodable {
        let operation: String
        let path: String
        let destination: String?
        let byteCount: Int?
        let sha256: String?
        let identity: OutsideJournalIdentity
        let recoveryPath: String
        let status = "verified"
    }
}

import Darwin
import Foundation
import FusionCore
import ImageIO
import UniformTypeIdentifiers

/// A bounded, immutable copy of explicitly selected bytes, without a retained source path or grant.
struct NativeComposerAttachment: Sendable, Equatable, Identifiable {
    enum Content: Sendable, Equatable {
        case text(String)
        case image(Data, mediaType: String)
    }

    enum Limits {
        static let maxFiles = 12
        static let maxImages = 3
        static let maxTotalBytes = 1_250_000
        static let maxTextBytes = 160_000
        static let maxImageBytes = 800_000
        static let maxImageImportBytes = 16_000_000
        static let maxImageLongSide = 1_568
        // Keep in sync with the bundled runtime's per-image context estimate.
        static let imageVisionTokens = 4_096
    }

    enum AdmissionError: Error, LocalizedError, Equatable {
        case tooManyFiles, tooManyImages, totalTooLarge, fileTooLarge
        case invalidName, duplicateName, unsupportedFormat, invalidText, invalidImage
        case unreadableFile, changedFile
        case emptyFolder, folderTooLarge

        var errorDescription: String? {
            switch self {
            case .tooManyFiles: "Attach no more than 12 files at once."
            case .tooManyImages: "Attach no more than 3 images at once."
            case .totalTooLarge: "Attachments exceed Fusion’s 1.25 MB context budget."
            case .fileTooLarge: "Select a text file up to 160 KB or an image up to 16 MB that Fusion can resize."
            case .invalidName: "Attachment names must be safe relative paths."
            case .duplicateName: "An attachment with this file name is already selected."
            case .unsupportedFormat: "Select a supported text, code, PNG, JPEG, GIF, or WebP file."
            case .invalidText: "Text attachments must contain valid UTF-8 text, not binary data."
            case .invalidImage: "The selected image does not match its file format."
            case .unreadableFile: "The selected file could not be read safely. Select a regular file without symbolic links."
            case .changedFile: "The selected file changed while being read. Select it again."
            case .emptyFolder: "The selected folder contains no attachable files."
            case .folderTooLarge: "Choose a smaller folder with at most 256 entries and eight levels."
            }
        }
    }

    enum SendError: Error, LocalizedError {
        case incompatibleImage, incompatibleLocalImage(String), staleVault, fileAssistance

        var errorDescription: String? {
            switch self {
            case .incompatibleImage: "This model does not advertise image input. Remove the images or choose an image-capable model."
            case .incompatibleLocalImage(let modelID): "\(modelID) can't read images. Pick a model that can, or remove the image."
            case .staleVault: "Remove the Memory note and select it again from the current vault."
            case .fileAssistance: "Remove file-assistance context before sending attachments."
            }
        }
    }

    struct MemoryScope: Codable, Sendable, Equatable {
        let ownerID: LocalProfileID
        let vaultID: UUID
        let path: String
    }

    let id: UUID
    let name: String
    let content: Content
    let memory: MemoryScope?

    private init(name: String, content: Content, memory: MemoryScope? = nil, id: UUID = UUID()) {
        self.id = id
        self.name = name
        self.content = content
        self.memory = memory
    }

    private struct DraftAttachment: Codable {
        let id: UUID
        let name: String
        let bytes: Data
        let imageType: String?
        let memory: MemoryScope?
    }

    static func encodeDraft(_ attachments: [Self]) throws -> Data {
        let entries = attachments.map { attachment in
            switch attachment.content {
            case .text(let text):
                DraftAttachment(id: attachment.id, name: attachment.name, bytes: Data(text.utf8),
                                imageType: nil, memory: attachment.memory)
            case .image(let bytes, let type):
                DraftAttachment(id: attachment.id, name: attachment.name, bytes: bytes, imageType: type, memory: nil)
            }
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(entries)
    }

    static func restoreDraft(_ data: Data, ownerID: LocalProfileID) throws -> [Self] {
        let entries = try PropertyListDecoder().decode([DraftAttachment].self, from: data)
        guard !entries.isEmpty, entries.count <= Limits.maxFiles,
              Set(entries.map(\.id)).count == entries.count,
              Set(entries.map { $0.name.lowercased() }).count == entries.count else { throw AdmissionError.tooManyFiles }
        guard entries.filter({ $0.imageType != nil }).count <= Limits.maxImages,
              entries.reduce(0, { $0 + $1.bytes.count }) <= Limits.maxTotalBytes else { throw AdmissionError.totalTooLarge }
        return try entries.map { entry in
            guard validRelativeName(entry.name) else { throw AdmissionError.invalidName }
            if let type = entry.imageType {
                guard entry.memory == nil, imageMediaTypes[fileExtension(entry.name)] == type,
                      entry.bytes.count <= Limits.maxImageBytes, hasImageSignature(entry.bytes, mediaType: type)
                else { throw AdmissionError.invalidImage }
                return .init(name: entry.name, content: .image(entry.bytes, mediaType: type), id: entry.id)
            }
            let text = String(decoding: entry.bytes, as: UTF8.self)
            guard entry.bytes.count <= Limits.maxTextBytes, !entry.bytes.contains(0),
                  entry.bytes.elementsEqual(text.utf8) else { throw AdmissionError.invalidText }
            if let scope = entry.memory {
                guard scope.ownerID == ownerID, validRelativeName(scope.path),
                      String(scope.path.split(separator: "/").last ?? "") == entry.name else { throw SendError.staleVault }
            } else if !textExtensions.contains(fileExtension(entry.name)) { throw AdmissionError.unsupportedFormat }
            return .init(name: entry.name, content: .text(text), memory: entry.memory, id: entry.id)
        }
    }

    var isImage: Bool {
        if case .image = content { return true }
        return false
    }

    var byteCount: Int {
        switch content {
        case .text(let text): text.utf8.count
        case .image(let bytes, _): bytes.count
        }
    }

    var mediaType: String {
        switch content {
        case .image(_, let mediaType): mediaType
        case .text: Self.textMediaTypes[Self.fileExtension(name)] ?? "text/plain"
        }
    }

    /// Call only with the current NSOpenPanel selection. Folder enumeration requires the explicit folder picker.
    /// Returns the complete new list atomically, retaining existing IDs and snapshots on successful admission.
    static func admittingPickerSelection(_ urls: [URL], existing: [Self] = [], includeFolders: Bool = false) throws -> [Self] {
        guard existing.count <= Limits.maxFiles, urls.count <= Limits.maxFiles - existing.count else {
            throw AdmissionError.tooManyFiles
        }
        var result = existing
        var names = Set<String>()
        var totalBytes = 0
        var imageCount = 0
        for attachment in existing {
            guard names.insert(attachment.name.lowercased()).inserted else { throw AdmissionError.duplicateName }
            totalBytes += attachment.byteCount
            imageCount += attachment.isImage ? 1 : 0
        }
        guard totalBytes <= Limits.maxTotalBytes else { throw AdmissionError.totalTooLarge }
        guard imageCount <= Limits.maxImages else { throw AdmissionError.tooManyImages }

        func append(_ name: String, read: (Int) throws -> Data) throws {
            guard result.count < Limits.maxFiles else { throw AdmissionError.tooManyFiles }
            guard !names.contains(name.lowercased()) else { throw AdmissionError.duplicateName }
            let fileExtension = Self.fileExtension(name)
            let imageMediaType = imageMediaTypes[fileExtension]
            guard imageMediaType != nil || textExtensions.contains(fileExtension) else {
                throw AdmissionError.unsupportedFormat
            }
            if imageMediaType != nil {
                imageCount += 1
                guard imageCount <= Limits.maxImages else { throw AdmissionError.tooManyImages }
            }
            let attachment: Self
            if let imageMediaType {
                let bytes = try read(Limits.maxImageImportBytes)
                attachment = try resizedImage(named: name, bytes: bytes, mediaType: imageMediaType)
            } else {
                let bytes = try read(Limits.maxTextBytes)
                let text = String(decoding: bytes, as: UTF8.self)
                guard Data(text.utf8) == bytes, !bytes.contains(0) else {
                    throw AdmissionError.invalidText
                }
                attachment = Self(name: name, content: .text(text))
            }
            guard names.insert(attachment.name.lowercased()).inserted else { throw AdmissionError.duplicateName }
            totalBytes += attachment.byteCount
            guard totalBytes <= Limits.maxTotalBytes else { throw AdmissionError.totalTooLarge }
            result.append(attachment)
        }
        for url in urls {
            guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
                  !url.path.utf8.contains(0), url.path.hasPrefix("/"),
                  !url.pathComponents.contains("..") else { throw AdmissionError.unreadableFile }
            let name = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            guard validName(name) else { throw AdmissionError.invalidName }
            if includeFolders {
                let count = result.count
                try readFolder(url, name: name) { path, descriptor in
                    try append(path) { try snapshot(descriptor, maxBytes: $0, requireSingleLink: true) }
                }
                guard result.count > count else { throw AdmissionError.emptyFolder }
            } else {
                try append(name) { try snapshot(url, maxBytes: $0) }
            }
        }
        return result
    }

    static func admittingMemoryNote(_ document: NativeMemoryVault.Document, ownerID: LocalProfileID,
                                    vaultID: UUID, existing: [Self]) throws -> [Self] {
        guard existing.count < Limits.maxFiles else { throw AdmissionError.tooManyFiles }
        let name = String(document.path.split(separator: "/").last ?? "")
        guard validName(name) else { throw AdmissionError.invalidName }
        guard !existing.contains(where: { $0.name.lowercased() == name.lowercased() }) else {
            throw AdmissionError.duplicateName
        }
        let bytes = document.text.utf8.count
        guard bytes <= Limits.maxTextBytes, !document.text.utf8.contains(0) else {
            throw AdmissionError.fileTooLarge
        }
        guard existing.reduce(bytes, { $0 + $1.byteCount }) <= Limits.maxTotalBytes else {
            throw AdmissionError.totalTooLarge
        }
        return existing + [.init(name: name, content: .text(document.text),
                                 memory: .init(ownerID: ownerID, vaultID: vaultID, path: document.path))]
    }

    static func admittingProjectText(name: String, bytes: Data, existing: [Self],
                                     allowRelativeName: Bool = false) throws -> [Self] {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard existing.count < Limits.maxFiles else { throw AdmissionError.tooManyFiles }
        guard allowRelativeName ? validRelativeName(name) : validName(name) else { throw AdmissionError.invalidName }
        guard !existing.contains(where: { $0.name.lowercased() == name.lowercased() }) else {
            throw AdmissionError.duplicateName
        }
        guard textExtensions.contains(fileExtension(name)) else { throw AdmissionError.unsupportedFormat }
        guard bytes.count <= Limits.maxTextBytes else { throw AdmissionError.fileTooLarge }
        guard existing.reduce(bytes.count, { $0 + $1.byteCount }) <= Limits.maxTotalBytes else {
            throw AdmissionError.totalTooLarge
        }
        let text = String(decoding: bytes, as: UTF8.self)
        guard Data(text.utf8) == bytes, !bytes.contains(0) else { throw AdmissionError.invalidText }
        return existing + [.init(name: name, content: .text(text))]
    }

    /// Rechecks the same picker limits at a backend dispatch boundary without opening a file.
    static func admittingCopiedImage(name: String, bytes: Data, mediaType: String,
                                    existing: [Self], allowRelativeName: Bool = false) throws -> [Self] {
        guard existing.count < Limits.maxFiles else { throw AdmissionError.tooManyFiles }
        guard (allowRelativeName ? validRelativeName(name) : validName(name)),
              name == name.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw AdmissionError.invalidName
        }
        guard !existing.contains(where: { $0.name.lowercased() == name.lowercased() }) else {
            throw AdmissionError.duplicateName
        }
        guard imageMediaTypes[fileExtension(name)] == mediaType else { throw AdmissionError.unsupportedFormat }
        guard bytes.count <= Limits.maxImageBytes else { throw AdmissionError.fileTooLarge }
        guard existing.filter(\.isImage).count < Limits.maxImages else { throw AdmissionError.tooManyImages }
        guard existing.reduce(bytes.count, { $0 + $1.byteCount }) <= Limits.maxTotalBytes else {
            throw AdmissionError.totalTooLarge
        }
        guard hasImageSignature(bytes, mediaType: mediaType) else { throw AdmissionError.invalidImage }
        return existing + [.init(name: name, content: .image(bytes, mediaType: mediaType))]
    }

    private static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf16.count <= 320 &&
            !name.contains(where: { "/\\\0\r\n".contains($0) })
    }

    private static func validRelativeName(_ name: String) -> Bool {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard name.utf16.count <= 320, let first = parts.first,
              parts.allSatisfy({ validName(String($0)) }) else { return false }
        return parts.count == 1 || first.count != 2 || first.last != ":" || first.first?.isASCII != true
    }

    private static func readFolder(_ url: URL, name: String,
                                   append: (String, Int32) throws -> Void) throws {
        guard !name.hasPrefix(".") else { throw AdmissionError.invalidName }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try NativeAgentProtectedPaths.fusionPrivateStorage.validateGrantRoot(url)
        let root = try AgentWorkspaceRoot.openAbsoluteDirectory(url.path)
        try NativeAgentProtectedPaths.fusionPrivateStorage.validateGrantRoot(url, openedRootDescriptor: root.value)
        var rootStat = stat()
        guard fstat(root.value, &rootStat) == 0 else { throw AdmissionError.unreadableFile }
        var scanned = 0

        func walk(_ directory: Int32, path: String, depth: Int) throws {
            guard depth <= 8 else { throw AdmissionError.folderTooLarge }
            let duplicate = fcntl(directory, F_DUPFD_CLOEXEC, 0)
            guard duplicate >= 0 else { throw AdmissionError.unreadableFile }
            guard let stream = fdopendir(duplicate) else {
                close(duplicate)
                throw AdmissionError.unreadableFile
            }
            defer { closedir(stream) }
            var children: [String] = []
            errno = 0
            while let entry = readdir(stream) {
                try Task.checkCancellation()
                let bytes = withUnsafeBytes(of: &entry.pointee.d_name) {
                    Data($0.prefix(Int(entry.pointee.d_namlen)))
                }
                guard let child = String(data: bytes, encoding: .utf8) else { throw AdmissionError.invalidName }
                if child != "." && child != ".." {
                    scanned += 1
                    guard scanned <= 256 else { throw AdmissionError.folderTooLarge }
                    if !child.hasPrefix(".") { children.append(child) }
                }
                errno = 0
            }
            guard errno == 0 else { throw AdmissionError.changedFile }
            for child in children.sorted() {
                let relative = path + "/" + child
                guard validRelativeName(relative), child.utf8.count <= 255,
                      child.utf8.allSatisfy({ $0 >= 32 && $0 != 127 }) else {
                    throw AdmissionError.invalidName
                }
                var original = stat(), opened = stat()
                guard fstatat(directory, child, &original, AT_SYMLINK_NOFOLLOW) == 0,
                      original.st_dev == rootStat.st_dev else { throw AdmissionError.unreadableFile }
                let kind = original.st_mode & S_IFMT
                guard kind == S_IFDIR || (kind == S_IFREG && original.st_nlink == 1) else {
                    throw AdmissionError.unreadableFile
                }
                let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
                let fd = openat(directory, child, kind == S_IFDIR ? flags | O_DIRECTORY : flags)
                guard fd >= 0 else { throw AdmissionError.unreadableFile }
                defer { close(fd) }
                guard fstat(fd, &opened) == 0, sameFile(original, opened) else { throw AdmissionError.changedFile }
                if kind == S_IFDIR { try walk(fd, path: relative, depth: depth + 1) }
                else { try append(relative, fd) }
                var current = stat()
                guard fstatat(directory, child, &current, AT_SYMLINK_NOFOLLOW) == 0,
                      sameFile(original, current) else { throw AdmissionError.changedFile }
            }
        }

        try walk(root.value, path: name, depth: 1)
        let currentRoot = try AgentWorkspaceRoot.openAbsoluteDirectory(url.path)
        var current = stat()
        guard fstat(currentRoot.value, &current) == 0, sameFile(rootStat, current) else {
            throw AdmissionError.changedFile
        }
    }

    private static func sameFile(_ before: stat, _ after: stat) -> Bool {
        before.st_dev == after.st_dev && before.st_ino == after.st_ino && before.st_mode == after.st_mode &&
        before.st_nlink == after.st_nlink && before.st_size == after.st_size &&
        before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec &&
        before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec &&
        before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec &&
        before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
    }

    private static func snapshot(_ url: URL, maxBytes: Int) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // No-follow applies to every component; nonblocking avoids waiting on a selected FIFO.
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw AdmissionError.unreadableFile }
        defer { Darwin.close(descriptor) }
        return try snapshot(descriptor, maxBytes: maxBytes)
    }

    private static func snapshot(_ descriptor: Int32, maxBytes: Int, requireSingleLink: Bool = false) throws -> Data {
        var before = Darwin.stat()
        guard Darwin.fstat(descriptor, &before) == 0,
              !requireSingleLink || before.st_nlink == 1,
              before.st_mode & S_IFMT == S_IFREG, before.st_size >= 0 else { throw AdmissionError.unreadableFile }
        guard before.st_size <= maxBytes else { throw AdmissionError.fileTooLarge }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while result.count <= maxBytes {
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress!, min($0.count, maxBytes + 1 - result.count))
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw AdmissionError.unreadableFile
            }
            if count == 0 { break }
            result.append(contentsOf: buffer.prefix(count))
        }
        guard result.count <= maxBytes else { throw AdmissionError.fileTooLarge }
        var after = Darwin.stat()
        guard Darwin.fstat(descriptor, &after) == 0,
              before.st_size == after.st_size, after.st_size == result.count,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw AdmissionError.changedFile }
        return result
    }

    private static func resizedImage(named name: String, bytes: Data, mediaType: String) throws -> Self {
        guard hasImageSignature(bytes, mediaType: mediaType) else { throw AdmissionError.invalidImage }
        let original = Self(name: name, content: .image(bytes, mediaType: mediaType))
        let noCache = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(bytes as CFData, noCache),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, noCache) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            // Preserve the existing bounded signature-only admission for images
            // that ImageIO cannot measure. A larger input always needs a resize.
            guard bytes.count <= Limits.maxImageBytes else { throw AdmissionError.fileTooLarge }
            return original
        }
        guard width > 0, height > 0, width <= 12_000, height <= 12_000,
              width * height <= 48_000_000 else { throw AdmissionError.fileTooLarge }
        let longSide = max(width, height)
        if longSide <= Limits.maxImageLongSide, bytes.count <= Limits.maxImageBytes { return original }

        // ImageIO decodes WebP but does not provide a WebP destination.
        let format: UTType
        switch mediaType {
        case "image/jpeg": format = .jpeg
        case "image/gif": format = .gif
        default: format = .png
        }
        let outputName = mediaType == "image/webp" ? String(name.dropLast(4)) + "png" : name
        let outputMediaType = mediaType == "image/webp" ? "image/png" : mediaType
        var size = min(longSide, Limits.maxImageLongSide)
        while size > 0 {
            try Task.checkCancellation()
            let options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: size,
                kCGImageSourceShouldCache: false,
            ] as CFDictionary
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
                throw AdmissionError.invalidImage
            }
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, format.identifier as CFString, 1, nil) else {
                throw AdmissionError.invalidImage
            }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.84] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw AdmissionError.invalidImage }
            if output.length <= Limits.maxImageBytes {
                return Self(name: outputName, content: .image(output as Data, mediaType: outputMediaType))
            }
            size = size * 3 / 4
        }
        throw AdmissionError.fileTooLarge
    }

    private static func hasImageSignature(_ bytes: Data, mediaType: String) -> Bool {
        switch mediaType {
        case "image/png": bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
        case "image/jpeg": bytes.starts(with: [255, 216, 255])
        case "image/gif": bytes.starts(with: "GIF87a".utf8) || bytes.starts(with: "GIF89a".utf8)
        case "image/webp": bytes.count >= 12 && bytes.starts(with: "RIFF".utf8) && bytes.dropFirst(8).starts(with: "WEBP".utf8)
        default: false
        }
    }

    private static func fileExtension(_ name: String) -> String {
        let lower = name.lowercased()
        let leaf = lower.split(separator: "/").last ?? ""
        if leaf == "dockerfile" { return "dockerfile" }
        return leaf.lastIndex(of: ".").map { String(leaf[leaf.index(after: $0)...]) } ?? ""
    }

    private static let imageMediaTypes = ["png": "image/png", "jpeg": "image/jpeg", "jpg": "image/jpeg", "gif": "image/gif", "webp": "image/webp"]
    private static let textMediaTypes = ["json": "application/json", "md": "text/markdown", "ts": "text/typescript", "tsx": "text/typescript", "yaml": "application/yaml", "yml": "application/yaml"]
    private static let textExtensions: Set<String> = [
        "c", "cc", "conf", "cpp", "cs", "css", "csv", "dockerfile", "env", "go", "graphql", "h", "hpp", "html",
        "ini", "java", "js", "json", "jsx", "kt", "kts", "less", "lock", "lua", "md", "mdx", "mjs", "mts", "php",
        "properties", "py", "rb", "rs", "sass", "scss", "sh", "sql", "svelte", "swift", "tf", "toml", "ts", "tsx",
        "txt", "vue", "xml", "yaml", "yml", "zsh",
    ]
}

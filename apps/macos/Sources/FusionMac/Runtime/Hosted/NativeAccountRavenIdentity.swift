import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct NativeAccountRavenIdentity: Codable, Equatable, Sendable {
    static let capability = "account-raven-identity-v1"
    static let versionHeader = "X-Fusion-Raven-Identity"
    static let expectedVersionHeader = "X-Fusion-Raven-Identity-Version"
    static let defaultName = "Raven"
    static let maximumPictureBytes = 1_200_000
    static let maximumUploadBytes = 10 * 1024 * 1024

    struct Picture: Codable, Equatable, Sendable {
        let id: String
        let contentType: String
        let size: Int
    }

    let `protocol`: String
    let version: String
    let name: String?
    let picture: Picture?
    let pictureUpload: Bool

    static func validVersion(_ value: String) -> Bool {
        value == "default" || (value.utf8.count == 36 && UUID(uuidString: value) != nil)
    }

    var isValid: Bool {
        guard `protocol` == Self.capability, Self.validVersion(version) else { return false }
        if version == "default", name != nil || picture != nil { return false }
        if let name, Self.normalizedName(name) != name || name == Self.defaultName { return false }
        if let picture {
            return picture.id.utf8.count == 36 && UUID(uuidString: picture.id) != nil &&
                picture.contentType == "image/png" && (1...Self.maximumPictureBytes).contains(picture.size)
        }
        return true
    }

    /// The server counts Unicode code points and folds space separators before validating.
    static func normalizedName(_ input: String) -> String? {
        var scalars = String.UnicodeScalarView()
        var pendingSpace = false
        var visible = false
        for scalar in input.unicodeScalars {
            let category = scalar.properties.generalCategory
            if category == .spaceSeparator {
                pendingSpace = !scalars.isEmpty
                continue
            }
            if scalar != "\u{FE0E}" && scalar != "\u{FE0F}" {
                if scalar.properties.isDefaultIgnorableCodePoint || scalar == "\u{2800}" { return nil }
                switch category {
                case .control, .format, .unassigned, .privateUse, .surrogate, .lineSeparator, .paragraphSeparator:
                    return nil
                case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                     .decimalNumber, .letterNumber, .otherNumber,
                     .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
                     .initialPunctuation, .finalPunctuation, .otherPunctuation,
                     .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
                    visible = true
                default: break
                }
            }
            if pendingSpace { scalars.append(" "); pendingSpace = false }
            scalars.append(scalar)
            if scalars.count > 40 { return nil }
        }
        return visible ? String(scalars) : nil
    }
}

enum NativeRavenIdentityChange: Equatable, Sendable {
    case rename(String), removePicture, reset

    func body(version: String) -> [String: String] {
        switch self {
        case .rename(let name): ["action": "rename", "version": version, "name": name]
        case .removePicture: ["action": "remove-picture", "version": version]
        case .reset: ["action": "reset", "version": version]
        }
    }
}

enum NativeRavenIdentityError: LocalizedError, Equatable {
    case changedElsewhere, invalidName, invalidPicture, pictureTooLarge, pictureMissing, pictureUnavailable
    case rateLimited, unavailable, serverWithoutIdentity

    var errorDescription: String? {
        switch self {
        case .changedElsewhere: "Raven’s name or picture changed on another device. Check the new values and try again."
        case .invalidName: "Use a name that is 1 to 40 characters long, without line breaks or invisible characters."
        case .invalidPicture: "Choose a still PNG, JPEG, or WebP picture with up to 12 million pixels."
        case .pictureTooLarge: "Choose a picture smaller than 10 MB."
        case .pictureMissing: "This picture was replaced. Refreshing Raven’s identity."
        case .pictureUnavailable: "This server can’t prepare pictures right now."
        case .rateLimited: "Too many changes. Try again in a little while."
        case .unavailable: "Connect to your Fusion server to change Raven’s name or picture."
        case .serverWithoutIdentity: "This Fusion server does not support changing Raven’s name or picture."
        }
    }
}

protocol NativeAccountRavenIdentityServing: Sendable {
    func identity() async throws -> NativeAccountRavenIdentity
    func changeIdentity(_ change: NativeRavenIdentityChange, version: String) async throws -> NativeAccountRavenIdentity
    func identityPicture(_ picture: NativeAccountRavenIdentity.Picture) async throws -> Data
    func uploadIdentityPicture(_ png: Data, version: String) async throws -> NativeAccountRavenIdentity
}

enum NativeRavenIdentityPictures {
    private static let uncached = [kCGImageSourceShouldCache: false] as CFDictionary

    static func decode(_ data: Data) -> CGImage? {
        guard data.count <= NativeAccountRavenIdentity.maximumPictureBytes,
              let source = CGImageSourceCreateWithData(data as CFData, uncached),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let (width, height) = dimensions(source), width == height, width <= 512 else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    /// Only read the selected file. Send a fresh image without location or other source metadata.
    /// The server also performs its standard isolated crop and validation.
    static func prepare(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw NativeRavenIdentityError.invalidPicture }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_size > 0 else {
            throw NativeRavenIdentityError.invalidPicture
        }
        guard status.st_size <= NativeAccountRavenIdentity.maximumUploadBytes else { throw NativeRavenIdentityError.pictureTooLarge }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        guard let data = try file.read(upToCount: NativeAccountRavenIdentity.maximumUploadBytes + 1) else {
            throw NativeRavenIdentityError.invalidPicture
        }
        guard data.count <= NativeAccountRavenIdentity.maximumUploadBytes else { throw NativeRavenIdentityError.pictureTooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, uncached),
              let identifier = CGImageSourceGetType(source) as String?,
              [UTType.png.identifier, UTType.jpeg.identifier, UTType.webP.identifier].contains(identifier),
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let (width, height) = dimensions(source), width <= 12_000_000 / height else {
            throw NativeRavenIdentityError.invalidPicture
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(max(width, height), 2048)
        ] as CFDictionary) else {
            throw NativeRavenIdentityError.invalidPicture
        }
        let side = min(image.width, image.height)
        guard let square = image.cropping(to: CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2,
                                                     width: side, height: side)),
              let pixels = NativeRavenAttachmentPreparation.redrawn(square, longest: 512, keepsAlpha: true),
              let png = NativeRavenAttachmentPreparation.encode(pixels, as: .png, quality: nil) else {
            throw NativeRavenIdentityError.invalidPicture
        }
        guard png.count <= NativeAccountRavenIdentity.maximumUploadBytes else { throw NativeRavenIdentityError.pictureTooLarge }
        return png
    }

    private static func dimensions(_ source: CGImageSource) -> (Int, Int)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return nil }
        return (width, height)
    }
}

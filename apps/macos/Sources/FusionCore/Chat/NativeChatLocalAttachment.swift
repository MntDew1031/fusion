import Foundation

/// A copied, local-only transcript card. Image bytes never enter chat sync or a source-file grant.
public struct NativeChatLocalAttachment: Codable, Equatable, Sendable {
    public static let maximumPreviewBytes = 32_000
    public let name: String
    public let mediaType: String
    public let byteCount: Int
    public let previewImage: Data?

    public init(name: String, mediaType: String, byteCount: Int, previewImage: Data?) throws {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard !name.isEmpty, name.utf16.count <= 320,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." &&
                  !$0.contains(where: { "\\\0\r\n".contains($0) }) }),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !mediaType.isEmpty, mediaType.utf8.count <= 80,
              mediaType.utf8.allSatisfy({ $0 >= 33 && $0 <= 126 }),
              byteCount >= 0 else { throw NativeChatLibraryError.invalidMessage }
        if mediaType.hasPrefix("image/") {
            guard byteCount <= 800_000,
                  ["image/png", "image/jpeg", "image/gif", "image/webp"].contains(mediaType),
                  previewImage.map({ $0.count <= Self.maximumPreviewBytes &&
                      $0.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) }) ?? true else {
                throw NativeChatLibraryError.invalidMessage
            }
        } else {
            guard byteCount <= 160_000, previewImage == nil else {
                throw NativeChatLibraryError.invalidMessage
            }
        }
        self.name = name
        self.mediaType = mediaType
        self.byteCount = byteCount
        self.previewImage = previewImage
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(name: fields.decode(String.self, forKey: .name),
            mediaType: fields.decode(String.self, forKey: .mediaType),
            byteCount: fields.decode(Int.self, forKey: .byteCount),
            previewImage: fields.decodeIfPresent(Data.self, forKey: .previewImage))
    }

}

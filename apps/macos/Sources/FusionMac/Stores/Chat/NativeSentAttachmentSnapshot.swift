import Foundation
import FusionCore
import ImageIO

/// Keeps only a small first-frame visual for a sent image; the provider still receives the original copied bytes.
enum NativeSentAttachmentSnapshot {
    static func from(_ attachments: [NativeRuntimeComposerAttachment]) throws -> [NativeChatLocalAttachment] {
        try attachments.map { attachment in
            try NativeChatLocalAttachment(name: attachment.name, mediaType: attachment.mediaType,
                byteCount: attachment.bytes.count,
                previewImage: attachment.isImage ? thumbnail(attachment.bytes) : nil)
        }
    }

    private static func thumbnail(_ bytes: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(bytes as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        for size in [128, 96, 64, 48, 32] {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: false,
                kCGImageSourceThumbnailMaxPixelSize: size,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return nil
            }
            let output = CFDataCreateMutable(nil, 0)!
            guard let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else {
                return nil
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { return nil }
            let preview = Data(bytes: CFDataGetBytePtr(output), count: CFDataGetLength(output))
            if preview.count <= NativeChatLocalAttachment.maximumPreviewBytes { return preview }
        }
        return nil
    }
}

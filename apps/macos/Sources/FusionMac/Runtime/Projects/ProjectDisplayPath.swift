import Foundation
import FusionCore

/// Human-readable location snapshots. These strings must never be passed to a
/// filesystem operation or used to recover a grant. No lookup occurs here.
enum ProjectDisplayPath {
    static func capture(_ url: URL) -> String? {
        guard url.isFileURL else { return nil }
        return url.withUnsafeFileSystemRepresentation { pointer in
            guard let pointer else { return nil }
            let bytes = Data(bytes: pointer, count: strlen(pointer))
            guard bytes.first == 47 else { return nil }
            var names: [String] = []
            for part in bytes.split(separator: 47) {
                guard let name = try? ProjectRawName(bytes: Data(part)) else { return nil }
                names.append(component(name))
            }
            return "/" + names.joined(separator: "/")
        }
    }

    static func component(_ name: ProjectRawName) -> String {
        let decoded = String(decoding: name.bytes, as: UTF8.self)
        guard Data(decoded.utf8) == name.bytes else {
            return name.bytes.map { String(format: "\\x%02X", $0) }.joined()
        }
        return name.displayName
    }
}

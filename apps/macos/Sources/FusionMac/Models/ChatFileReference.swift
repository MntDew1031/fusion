import Foundation

/// A relative project path that is safe to pass to project-scoped file lookup.
///
/// This type does not establish project authority. It only preserves a parsed
/// path reference for a caller that already holds the appropriate grant.
struct ChatFileReference: Equatable {
    let relativeComponents: [String]

    private init(relativeComponents: [String]) { self.relativeComponents = relativeComponents }

    /// An inert, canonical URL used only within Fusion's chat presentation.
    var internalURL: URL {
        var components = URLComponents()
        components.scheme = Self.internalScheme
        components.host = Self.internalHost
        components.percentEncodedPath = "/" + relativeComponents.map(Self.percentEncodePathComponent).joined(separator: "/")

        guard let url = components.url else {
            preconditionFailure("A validated project file reference must produce an internal URL")
        }
        return url
    }

    /// Parses only an explicitly relative URL target. This deliberately does
    /// not recognize `file:` or any other URL scheme as a project path.
    static func parse(_ url: URL) -> Self? {
        guard url.baseURL == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == nil,
              components.host == nil,
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.query == nil,
              components.fragment == nil,
              !url.absoluteString.hasPrefix("//") else {
            return nil
        }

        return parseRelative(percentEncodedPath: components.percentEncodedPath)
    }

    /// Converts exact Git path bytes into an inert project reference. A status
    /// display name is escaped for presentation and must never be used here.
    static func fromGitPath(_ bytes: Data) -> Self? {
        guard let path = String(data: bytes, encoding: .utf8),
              !path.unicodeScalars.contains(where: {
                  $0.properties.generalCategory == .format || $0.value == 0x2028 || $0.value == 0x2029
              }) else { return nil }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.contains(where: { $0.lowercased() == ".git" }) else { return nil }
        let encoded = components.map(percentEncodePathComponent).joined(separator: "/")
        guard let url = URL(string: encoded), let reference = parse(url),
              Data(reference.relativeComponents.joined(separator: "/").utf8) == bytes else { return nil }
        return reference
    }

    /// Decodes only the canonical URL form emitted by `internalURL`.
    static func decodeInternal(_ url: URL) -> Self? {
        guard url.baseURL == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == Self.internalScheme,
              components.host == Self.internalHost,
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.query == nil,
              components.fragment == nil,
              components.percentEncodedPath.hasPrefix("/"),
              !components.percentEncodedPath.hasPrefix("//") else {
            return nil
        }

        let encodedRelativePath = String(components.percentEncodedPath.dropFirst())
        guard let reference = parseRelative(percentEncodedPath: encodedRelativePath),
              reference.internalURL.absoluteString == url.absoluteString else {
            return nil
        }
        return reference
    }

    static func == (lhs: ChatFileReference, rhs: ChatFileReference) -> Bool {
        guard lhs.relativeComponents.count == rhs.relativeComponents.count else { return false }
        return zip(lhs.relativeComponents, rhs.relativeComponents).allSatisfy {
            Data($0.utf8) == Data($1.utf8)
        }
    }

    private static let internalScheme = "fusion-project-file"
    private static let internalHost = "reference"
    private static let maximumUTF8Bytes = 4_096

    /// Decodes the URL payload once before applying filesystem path rules.
    private static func parseRelative(percentEncodedPath: String) -> Self? {
        guard let decodedPath = percentEncodedPath.removingPercentEncoding,
              !decodedPath.isEmpty,
              !decodedPath.hasPrefix("/"),
              decodedPath.utf8.count <= maximumUTF8Bytes,
              !decodedPath.contains("\\"),
              !decodedPath.unicodeScalars.contains(where: isControlCharacter) else {
            return nil
        }

        var components = decodedPath
            .split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)

        guard !components.isEmpty, !components.contains("") else { return nil }

        if components.first == "." {
            components.removeFirst()
        }

        guard !components.isEmpty,
              !components.contains("."),
              !components.contains("..") else {
            return nil
        }

        return Self(relativeComponents: components)
    }

    private static func isControlCharacter(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value <= 0x1F || (0x7F...0x9F).contains(scalar.value)
    }

    private static func percentEncodePathComponent(_ component: String) -> String {
        let hexadecimal: [UInt8] = Array("0123456789ABCDEF".utf8)
        var encoded: [UInt8] = []
        encoded.reserveCapacity(component.utf8.count)

        for byte in component.utf8 {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x2E, 0x5F, 0x7E:
                encoded.append(byte)
            default:
                encoded.append(0x25)
                encoded.append(hexadecimal[Int(byte >> 4)])
                encoded.append(hexadecimal[Int(byte & 0x0F)])
            }
        }
        return String(decoding: encoded, as: UTF8.self)
    }
}

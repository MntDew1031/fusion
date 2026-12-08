import Foundation

/// A source position mentioned by a completed Python traceback frame.
/// Parsing does not grant access to the referenced file.
struct ChatToolSourceLocation: Equatable {
    let reference: ChatFileReference
    let line: Int

    static func parse(
        output: String,
        isTruncated: Bool,
        commandDirectory: String,
        projectRootPath: String
    ) -> [Self] {
        guard let root = pathComponents(projectRootPath, absolute: true),
              let directory = resolvedDirectory(commandDirectory, root: root) else {
            return []
        }

        var lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        if isTruncated && !output.hasSuffix("\n") {
            lines.removeLast()
        }

        var results: [Self] = []
        for line in lines {
            guard results.count < 8 else { break }
            let text = line.hasSuffix("\r") ? String(line.dropLast()) : String(line)
            guard !text.unicodeScalars.contains(where: isUnsafeScalar) else { continue }
            let nsText = text as NSString
            let fullRange = NSRange(location: 0, length: nsText.length)
            guard let match = tracebackFrame.firstMatch(in: text, range: fullRange),
                  match.range == fullRange,
                  let lineNumber = Int(nsText.substring(with: match.range(at: 2))),
                  lineNumber > 0 else {
                continue
            }

            let path = nsText.substring(with: match.range(at: 1))
            let resolved: [String]
            if path.hasPrefix("/") {
                guard let absolutePath = pathComponents(path, absolute: true) else { continue }
                resolved = absolutePath
            } else {
                guard var relativePath = pathComponents(path, absolute: false) else { continue }
                if relativePath.first == "." { relativePath.removeFirst() }
                guard !relativePath.isEmpty else { continue }
                resolved = directory + relativePath
            }

            guard hasRawPrefix(resolved, root), resolved.count > root.count else { continue }
            let relative = Array(resolved.dropFirst(root.count))
            let encoded = relative.map {
                $0.addingPercentEncoding(withAllowedCharacters: unreservedURLCharacters)!
            }.joined(separator: "/")
            guard let url = URL(string: encoded),
                  let reference = ChatFileReference.parse(url) else { continue }

            let location = Self(reference: reference, line: lineNumber)
            if !results.contains(location) { results.append(location) }
        }
        return results
    }

    private static let tracebackFrame = try! NSRegularExpression(
        pattern: #"^  File "([^"\r\n]+)", line ([1-9][0-9]*), in [^\r\n]+$"#
    )
    private static let unreservedURLCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    private static func resolvedDirectory(_ path: String, root: [String]) -> [String]? {
        if path == "." { return root }
        let resolved: [String]
        if path.hasPrefix("/") {
            guard let components = pathComponents(path, absolute: true) else { return nil }
            resolved = components
        } else {
            guard let components = pathComponents(path, absolute: false) else { return nil }
            resolved = root + components
        }
        return hasRawPrefix(resolved, root) ? resolved : nil
    }

    private static func pathComponents(_ path: String, absolute: Bool) -> [String]? {
        guard !path.isEmpty,
              path.hasPrefix("/") == absolute,
              !path.hasPrefix("//"),
              !path.contains("\\"),
              !path.unicodeScalars.contains(where: isUnsafeScalar) else { return nil }

        let body = absolute ? String(path.dropFirst()) : path
        let components = body.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty,
              !components.contains(where: { $0.isEmpty || $0 == ".." || $0.contains(":") }),
              !components.contains(".") || (!absolute && components.first == "."
                  && !components.dropFirst().contains(".")) else { return nil }
        return components
    }

    private static func hasRawPrefix(_ path: [String], _ prefix: [String]) -> Bool {
        guard path.count >= prefix.count else { return false }
        return zip(path, prefix).allSatisfy { Data($0.utf8) == Data($1.utf8) }
    }

    private static func isUnsafeScalar(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.controlCharacters.contains(scalar) || scalar.properties.generalCategory == .format
    }
}

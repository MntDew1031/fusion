import Darwin
import Foundation

/// URL-only classification for destinations an agent may reach with a browser tab.
/// This does not establish where a DNS name resolves; the connection layer must
/// guard names whose resolved endpoint can change.
enum NativeBrowserPrivateNetwork {
    private enum Host: Equatable {
        case ipv4([UInt8])
        case ipv6([UInt8], zone: String?)
        case name(String)

        init?(_ raw: String) {
            var host = raw.lowercased()
            if host.hasPrefix("[") && host.hasSuffix("]") {
                host.removeFirst()
                host.removeLast()
            }
            guard !host.isEmpty else { return nil }
            var zone: String?
            if let separator = host.firstIndex(of: "%") {
                var value = String(host[host.index(after: separator)...])
                if value.hasPrefix("25") { value.removeFirst(2) }
                guard !value.isEmpty else { return nil }
                zone = value
                host = String(host[..<separator])
            }
            var address6 = in6_addr()
            if host.withCString({ inet_pton(AF_INET6, $0, &address6) }) == 1 {
                self = .ipv6(withUnsafeBytes(of: address6) { Array($0.prefix(16)) }, zone: zone)
                return
            }
            guard zone == nil else { return nil }
            var address4 = in_addr(s_addr: 0)
            // inet_aton handles the historical integer, octal, hexadecimal,
            // and shortened dotted forms that a URL stack may canonicalize.
            if host.withCString({ inet_aton($0, &address4) }) == 1 {
                self = .ipv4(withUnsafeBytes(of: address4.s_addr) { Array($0) })
                return
            }
            while host.hasSuffix(".") { host.removeLast() }
            self = .name(host)
        }
    }

    static func canonicalHost(of url: URL) -> String? {
        guard let raw = url.host, let host = Host(raw) else { return nil }
        switch host {
        case .ipv4(let bytes):
            return bytes.map { String($0) }.joined(separator: ".")
        case .ipv6(let bytes, let zone):
            guard bytes.count == 16 else { return nil }
            var address = in6_addr()
            withUnsafeMutableBytes(of: &address) { $0.copyBytes(from: bytes) }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let result = withUnsafePointer(to: &address) { source in
                buffer.withUnsafeMutableBufferPointer { destination in
                    inet_ntop(AF_INET6, source, destination.baseAddress, socklen_t(destination.count))
                }
            }
            guard result != nil else { return nil }
            return String(cString: buffer) + (zone.map { "%" + $0 } ?? "")
        case .name(let name):
            return name.isEmpty ? nil : name
        }
    }

    static func isPrivate(_ url: URL) -> Bool {
        guard let raw = url.host, let host = Host(raw) else { return true }
        switch host {
        case .ipv4(let bytes): return privateIPv4(bytes)
        case .ipv6(let bytes, _): return privateIPv6(bytes)
        case .name(let name):
            if name.isEmpty || !name.contains(".") { return true }
            if ["localhost", "local", "lan", "localdomain", "internal", "home.arpa"]
                .contains(where: { name == $0 || name.hasSuffix("." + $0) }) { return true }
            // A malformed numeric-looking host must not become a "public name"
            // merely because inet_aton rejected one of its components.
            let numeric = CharacterSet(charactersIn: "0123456789abcdefx.")
            return name.unicodeScalars.contains { CharacterSet.decimalDigits.contains($0) }
                && name.unicodeScalars.allSatisfy { numeric.contains($0) }
        }
    }

    /// Only these human-supplied fields may name a protected destination.
    /// A word such as "local" does not grant an address, and ports do not
    /// broaden or narrow a host grant.
    static func explicitlyNamesHost(of destination: URL, inUserMessage message: String,
                                     projectAddresses: [String]) -> Bool {
        guard let raw = destination.host, let target = Host(raw) else { return false }
        if projectAddresses.contains(where: { addressHost($0) == target }) { return true }

        let fullRange = NSRange(location: 0, length: (message as NSString).length)
        guard let urlPattern = try? NSRegularExpression(pattern: #"(?i)https?://[^\s<>"']+"#),
              let barePattern = try? NSRegularExpression(
                pattern: #"(?<![\p{L}\p{N}_@/])(?:\[[0-9a-fA-F:.%]+\]|[a-zA-Z0-9][a-zA-Z0-9._%-]*)(?::[0-9]{1,5})?(?![\p{L}\p{N}._%-])"#),
              let ipv6Pattern = try? NSRegularExpression(
                pattern: #"(?<![\p{L}\p{N}_@/])(?:[0-9a-fA-F]*:){2,}[0-9a-fA-F:.%]*(?![\p{L}\p{N}_])"#)
        else { return false }
        let links = urlPattern.matches(in: message, range: fullRange)
        if links.contains(where: { addressHost((message as NSString).substring(with: $0.range)) == target }) {
            return true
        }
        let remaining = NSMutableString(string: message)
        for link in links.reversed() {
            remaining.replaceCharacters(in: link.range, with: String(repeating: " ", count: link.range.length))
        }
        let text = remaining as String
        let range = NSRange(location: 0, length: (text as NSString).length)
        if barePattern.matches(in: text, range: range).contains(where: {
            addressHost((text as NSString).substring(with: $0.range)) == target
        }) { return true }
        return ipv6Pattern.matches(in: text, range: range).contains {
            Host((text as NSString).substring(with: $0.range)) == target
        }
    }

    private static func addressHost(_ value: String) -> Host? {
        let address = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return nil }
        guard let parsed = URL(string: address.contains("://") ? address : "http://" + address),
              case .success = LocalPreviewURLPolicy.validate(parsed),
              let host = parsed.host else { return nil }
        return Host(host)
    }

    private static func privateIPv4(_ b: [UInt8]) -> Bool {
        guard b.count == 4 else { return true }
        return b[0] == 0 || b[0] == 10 || b[0] == 127 || b[0] >= 224
            || (b[0] == 100 && b[1] >= 64 && b[1] <= 127)
            || (b[0] == 169 && b[1] == 254)
            || (b[0] == 172 && b[1] >= 16 && b[1] <= 31)
            || (b[0] == 192 && b[1] == 168)
            || (b[0] == 192 && b[1] == 0 && (b[2] == 0 || b[2] == 2))
            || (b[0] == 192 && b[1] == 88 && b[2] == 99)
            || (b[0] == 198 && (b[1] == 18 || b[1] == 19))
            || (b[0] == 198 && b[1] == 51 && b[2] == 100)
            || (b[0] == 203 && b[1] == 0 && b[2] == 113)
    }

    private static func privateIPv6(_ b: [UInt8]) -> Bool {
        guard b.count == 16 else { return true }
        if b.allSatisfy({ $0 == 0 }) || (b.prefix(15).allSatisfy({ $0 == 0 }) && b[15] == 1) {
            return true
        }
        if b[0] & 0xfe == 0xfc || b[0] == 0xfe
            || b[0] == 0xff { return true }
        if b.prefix(10).allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff {
            return privateIPv4(Array(b[12...15]))
        }
        if b.prefix(12).allSatisfy({ $0 == 0 }) {
            return privateIPv4(Array(b[12...15]))
        }
        if b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xff && b[3] == 0x9b {
            if b[4] == 0 && b[5] == 0 && b[6] == 0 && b[7] == 0
                && b[8] == 0 && b[9] == 0 && b[10] == 0 && b[11] == 0 {
                return privateIPv4(Array(b[12...15]))
            }
            // Local-use NAT64 prefix can place IPv4 bits at several positions.
            if b[4] == 0 && b[5] == 1 { return true }
        }
        if b[0] == 0x20 && b[1] == 0x02 { return privateIPv4(Array(b[2...5])) }
        if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0 && b[3] == 0 { return true }
        return false
    }
}

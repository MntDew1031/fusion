import CryptoKit
import Darwin
import Foundation
import SystemConfiguration

@MainActor
final class NativeDeviceLinkNames {
    private final class ObserverContext {
        weak var owner: NativeDeviceLinkNames?
        init(_ owner: NativeDeviceLinkNames) { self.owner = owner }
    }

    private let readComputerName: () -> String?
    private var dynamicStore: SCDynamicStore?
    private var runLoopSource: CFRunLoopSource?

    private(set) var computerName: String?
    var onChange: (() -> Void)?

    init(readComputerName: @escaping () -> String?) {
        self.readComputerName = readComputerName
        computerName = readComputerName().flatMap(Self.normalizedComputerName)
    }

    func refresh() {
        let updated = readComputerName().flatMap(Self.normalizedComputerName)
        guard updated != computerName else { return }
        computerName = updated
        onChange?()
    }

    func announcement(lastDigest: Data?, canEnqueue: Bool) -> NativeDeviceLinkBody? {
        guard canEnqueue, let name = readComputerName().flatMap(Self.normalizedComputerName),
              Self.digest(name) != lastDigest
        else { return nil }
        return .computerName(name: name)
    }

    static func application() -> NativeDeviceLinkNames {
        #if FUSION_QA_PROFILE
        return NativeDeviceLinkNames(readComputerName: { "Fusion QA Mac" })
        #else
        let names = NativeDeviceLinkNames(readComputerName: {
            if let configured = SCDynamicStoreCopyComputerName(nil, nil) {
                let name = configured as String
                if normalizedComputerName(name) != nil { return name }
            }
            // gethostname reads the local kernel hostname; it does not resolve a network name.
            var buffer = [CChar](repeating: 0, count: 256)
            let status = buffer.withUnsafeMutableBufferPointer { pointer in
                gethostname(pointer.baseAddress, pointer.count - 1)
            }
            guard status == 0 else { return nil }
            return String(cString: buffer)
        })
        names.observeComputerName()
        return names
        #endif
    }

    nonisolated static func normalizedComputerName(_ raw: String) -> String? {
        var cleaned = ""
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 0x061C, 0x200E...0x200F, 0x202A...0x202E, 0x2066...0x2069:
                continue
            default:
                cleaned.unicodeScalars.append(
                    scalar.properties.generalCategory == .control ? " " : scalar
                )
            }
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        var limited = ""
        var byteCount = 0
        for character in cleaned {
            let bytes = String(character).utf8.count
            guard byteCount + bytes <= 80 else { break }
            limited.append(character)
            byteCount += bytes
        }
        limited = limited.trimmingCharacters(in: .whitespacesAndNewlines)
        return limited.isEmpty ? nil : limited
    }

    nonisolated static func digest(_ name: String) -> Data {
        Data(SHA256.hash(data: Data(name.utf8)))
    }

    private func observeComputerName() {
        let observer = ObserverContext(self)
        var context = SCDynamicStoreContext(
            version: 0,
            info: Unmanaged.passUnretained(observer).toOpaque(),
            retain: { info in
                UnsafeRawPointer(Unmanaged<ObserverContext>.fromOpaque(info).retain().toOpaque())
            },
            release: { info in
                Unmanaged<ObserverContext>.fromOpaque(info).release()
            },
            copyDescription: nil
        )
        guard let store = SCDynamicStoreCreate(nil, "Fusion device-link computer name" as CFString, {
            _, _, info in
            guard let info else { return }
            let observer = Unmanaged<ObserverContext>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { observer.owner?.refresh() }
        }, &context) else { return }
        let key = SCDynamicStoreKeyCreateComputerName(nil)
        guard SCDynamicStoreSetNotificationKeys(store, [key] as CFArray, nil),
              let source = SCDynamicStoreCreateRunLoopSource(nil, store, 0)
        else { return }
        dynamicStore = store
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    deinit {
        if let runLoopSource { CFRunLoopSourceInvalidate(runLoopSource) }
    }
}

extension NativeDeviceLinkHost {
    struct Phone: Identifiable, Equatable {
        enum ConnectionStatus: Equatable, Sendable {
            case online
            case offline
            case needsPairing

            var label: String {
                switch self {
                case .online: "Online"
                case .offline: "Offline"
                case .needsPairing: "Needs pairing"
                }
            }
        }

        let id: String
        let name: String
        let displayName: String
        let linkedAt: Date
        let lastSeenAt: Date?
        let status: String?
        let connectionStatus: ConnectionStatus

        init(id: String, name: String, displayName: String? = nil, linkedAt: Date,
             lastSeenAt: Date? = nil, status: String?, connectionStatus: ConnectionStatus = .offline) {
            self.id = id
            self.name = name
            self.displayName = displayName ?? name
            self.linkedAt = linkedAt
            self.lastSeenAt = lastSeenAt
            self.status = status
            self.connectionStatus = connectionStatus
        }
    }

    /// Assigns `"Name (2)"`, `"Name (3)"`, … to same-named phones (case-insensitive)
    /// while leaving unique names unchanged.
    static func displayNames(for names: [String]) -> [String] {
        var counts: [String: Int] = [:]
        for name in names {
            counts[name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), default: 0] += 1
        }
        var seen: [String: Int] = [:]
        return names.map { name in
            let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard (counts[key] ?? 0) > 1 else { return name }
            let index = (seen[key] ?? 0) + 1
            seen[key] = index
            return index == 1 ? name : "\(name) (\(index))"
        }
    }
}

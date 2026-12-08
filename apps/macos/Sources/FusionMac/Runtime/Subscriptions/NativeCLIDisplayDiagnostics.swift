import Foundation

/// Process-local counts and bounded rejection labels without frame payloads or identities.
final class NativeCLIDisplayDiagnostics: @unchecked Sendable {
    enum Check: String, Sendable { case tool, approval, identity }
    enum FrameKind: String, Sendable { case request, reply, event }
    enum Detail: Equatable, Sendable {
        case ignored
        case refusal(check: Check?, kind: FrameKind?, method: String?)
        case schemaProbeWarning
    }

    struct Record: Sendable, Equatable {
        let vendor: NativeVendorExec.Vendor
        let ignoredFields: Int
        let ignoredEvents: Int
        let detail: Detail

        var refusedRequest: Bool {
            if case .refusal = detail { return true }
            return false
        }

        var summary: String {
            let name = vendor == .codex ? "Codex" : "Claude Code"
            switch detail {
            case .ignored:
                return "\(name) ignored \(ignoredFields) display fields and \(ignoredEvents) display events in one session."
            case .refusal(let check, let kind, let method):
                let frame = kind?.rawValue ?? "frame"
                let check = check?.rawValue ?? "protocol"
                return "Fusion refused a \(name) \(frame) (\(method ?? "unavailable")) during the \(check) check."
            case .schemaProbeWarning:
                return "The Codex app-server schema check failed. Fusion can still open this verified version."
            }
        }
    }

    static let shared = NativeCLIDisplayDiagnostics()
    static let didChange = Notification.Name("NativeCLIDisplayDiagnostics.didChange")
    static let maxCount = 4_096
    private let lock = NSLock()
    private var entries: [Record] = []

    var records: [Record] { lock.withLock { entries } }

    func record(vendor: NativeVendorExec.Vendor, ignoredFields: Int, ignoredEvents: Int) {
        guard ignoredFields > 0 || ignoredEvents > 0 else { return }
        append(.init(vendor: vendor,
                     ignoredFields: max(0, min(Self.maxCount, ignoredFields)),
                     ignoredEvents: max(0, min(Self.maxCount, ignoredEvents)), detail: .ignored))
    }

    func recordRefusal(vendor: NativeVendorExec.Vendor, check: Check? = nil,
                       kind: FrameKind? = nil, method: String? = nil) {
        let label = method.map { method in
            (1...64).contains(method.utf8.count) &&
                method.range(of: #"^[A-Za-z][A-Za-z0-9_/.]{0,63}$"#, options: .regularExpression) == method.startIndex..<method.endIndex
                ? method : "redacted"
        }
        append(.init(vendor: vendor, ignoredFields: 0, ignoredEvents: 0,
                     detail: .refusal(check: check, kind: kind, method: label)))
    }

    func recordSchemaProbeWarning() {
        append(.init(vendor: .codex, ignoredFields: 0, ignoredEvents: 0, detail: .schemaProbeWarning))
    }

    private func append(_ record: Record) {
        lock.withLock {
            if entries.count == 32 { entries.removeFirst() }
            entries.append(record)
        }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }
}

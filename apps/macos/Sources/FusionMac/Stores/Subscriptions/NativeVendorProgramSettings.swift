import Observation

@MainActor @Observable
final class NativeVendorProgramSettings {
    static let shared = NativeVendorProgramSettings()

    private(set) var codexStatus: NativeVendorProgramStatus?
    private(set) var claudeStatus: NativeVendorProgramStatus?
    private(set) var prepared = false
    private(set) var isChecking = false
    @ObservationIgnored private let statusLookup: @Sendable (NativeVendorExec.Vendor) -> NativeVendorProgramStatus

    init(statusLookup: @escaping @Sendable (NativeVendorExec.Vendor) -> NativeVendorProgramStatus = {
        NativeVendorPrograms.status(for: $0)
    }) {
        self.statusLookup = statusLookup
    }

    func prepareOnce() async {
        guard !prepared else { return }
        await refresh()
    }

    func refresh() async {
        guard !isChecking else { return }
        isChecking = true
        let lookup = statusLookup
        let statuses = await Task.detached(priority: .utility) {
            (lookup(.codex), lookup(.claude))
        }.value
        codexStatus = statuses.0
        claudeStatus = statuses.1
        prepared = true
        isChecking = false
    }
}

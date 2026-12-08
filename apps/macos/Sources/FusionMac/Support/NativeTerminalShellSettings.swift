import Foundation
import FusionCore
import Observation

/// Mode metadata restores labels only and never authorizes a terminal launch.
@MainActor @Observable
final class NativeTerminalShellSettings {
    static let shared = NativeTerminalShellSettings()
    static let storageKey = "fusion.native.terminal.shellSetup"
    private static let confirmationKey = "fusion.native.terminal.userSetupConfirmed"
    private static let paneModesKey = "fusion.native.terminal.paneShellSetups"
    private let defaults: UserDefaults
    private(set) var choice: NativeTerminalShellSetup
    private(set) var needsConfirmation = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let value = defaults.string(forKey: Self.storageKey) {
            choice = NativeTerminalShellSetup(rawValue: value) ?? .isolated
        } else {
            choice = .user
        }
    }

    func choose(_ value: NativeTerminalShellSetup) {
        guard value != choice else { return }
        if value == .user && !defaults.bool(forKey: Self.confirmationKey) {
            needsConfirmation = true
            return
        }
        save(value)
    }

    func confirmUserSetup() {
        guard needsConfirmation else { return }
        defaults.set(true, forKey: Self.confirmationKey)
        needsConfirmation = false
        save(.user)
    }

    func cancelUserSetup() { needsConfirmation = false }

    func recordedMode(for paneID: UUID) -> NativeTerminalShellSetup? {
        let value = defaults.dictionary(forKey: Self.paneModesKey)?[paneID.uuidString] as? String
        return value.flatMap(NativeTerminalShellSetup.init(rawValue:))
    }

    func record(_ mode: NativeTerminalShellSetup, for paneID: UUID) {
        var modes = defaults.dictionary(forKey: Self.paneModesKey) as? [String: String] ?? [:]
        guard modes[paneID.uuidString] == nil else { return }
        modes[paneID.uuidString] = mode.rawValue
        defaults.set(modes, forKey: Self.paneModesKey)
    }

    private func save(_ value: NativeTerminalShellSetup) {
        defaults.set(value.rawValue, forKey: Self.storageKey)
        choice = value
    }
}

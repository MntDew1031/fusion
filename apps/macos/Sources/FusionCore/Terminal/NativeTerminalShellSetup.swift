import Foundation

public enum NativeTerminalShellSetup: String, Codable, CaseIterable, Sendable {
    case user
    case isolated

    public var title: String { self == .user ? "My shell setup" : "Isolated" }
    public var sessionLabel: String { self == .user ? "Your shell setup" : "Isolated" }
}

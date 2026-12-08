import Foundation

struct NativeVendorProgramStatus: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case supported, newerThanTested, updateRequired, unavailable, incompatible
    }

    let installedVersion: String?
    let state: State
    let reason: String?
}

enum NativeVendorCompatibility {
    struct Policy: Sendable {
        let name: String
        let minimum: String
        let newestTested: String
        let updateCommand: String
        let testedVersionCommand: String?

        func containsTestedVersion(_ version: String) -> Bool {
            guard let parts = NativeVendorPrograms.versionParts(version),
                  let minimumParts = NativeVendorPrograms.versionParts(minimum),
                  let testedParts = NativeVendorPrograms.versionParts(newestTested) else { return false }
            return !parts.lexicographicallyPrecedes(minimumParts) && !testedParts.lexicographicallyPrecedes(parts)
        }
    }

    struct Rejection: Error, Equatable {
        let status: NativeVendorProgramStatus
    }

    static let codex = Policy(name: "Codex", minimum: "0.169.0", newestTested: "0.174.0",
        updateCommand: "brew upgrade --cask codex", testedVersionCommand: nil)
    static let claude = Policy(name: "Claude Code", minimum: "2.1.301", newestTested: "2.1.318",
        updateCommand: "claude update", testedVersionCommand: "claude install 2.1.318")

    static func policy(for vendor: NativeVendorExec.Vendor) -> Policy {
        vendor == .codex ? codex : claude
    }

    /// Called only after the resolver verifies the package and the binary's version.
    static func admit(_ program: NativeVendorProgram, vendor: NativeVendorExec.Vendor,
                      probeCodex: () throws -> Void) throws -> NativeVendorProgramStatus {
        let policy = policy(for: vendor)
        guard let parts = NativeVendorPrograms.versionParts(program.version),
              let minimum = NativeVendorPrograms.versionParts(policy.minimum) else {
            throw Rejection(status: .init(installedVersion: nil, state: .unavailable,
                                          reason: "Fusion could not verify the CLI version."))
        }
        if parts.lexicographicallyPrecedes(minimum) {
            throw Rejection(status: .init(installedVersion: program.version, state: .updateRequired,
                                          reason: "Fusion requires \(policy.name) \(policy.minimum) or newer."))
        }
        if vendor == .codex, parts != minimum {
            do { try probeCodex() }
            // A schema disagreement is advisory. The process owner still has to settle.
            catch NativeVendorPrograms.Failure.probeUnsettled { throw NativeVendorPrograms.Failure.probeUnsettled }
            catch { NativeCLIDisplayDiagnostics.shared.recordSchemaProbeWarning() }
        }
        let state: NativeVendorProgramStatus.State = policy.containsTestedVersion(program.version) ? .supported : .newerThanTested
        return .init(installedVersion: program.version, state: state, reason: nil)
    }
}

// Installation layouts and vendor identity are stable trust inputs. Versions here
// are display/default path hints only; admission uses the compatibility table and
// a fresh descriptor-derived manifest, then corroborates the copied CLI's version.
extension NativeVendorPackage {
    static let codex = NativeVendorPackage(
        name: "Codex", version: NativeVendorCompatibility.codex.newestTested, team: NativeVendorExec.Vendor.codex.team, executable: "bin/codex",
        installCommand: NativeVendorCompatibility.codex.updateCommand, singleFileSource: false, files: [])
    static let claude = NativeVendorPackage(
        name: "Claude Code", version: NativeVendorCompatibility.claude.newestTested, team: NativeVendorExec.Vendor.claude.team, executable: "claude",
        installCommand: NativeVendorCompatibility.claude.testedVersionCommand ?? NativeVendorCompatibility.claude.updateCommand,
        singleFileSource: true, files: [])
}

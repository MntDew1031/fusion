import Foundation

enum NativeSSHHelperError: LocalizedError, Equatable {
    case releaseUnavailable, unsupportedArchitecture, missing, mismatch, unsafeInstall, installFailed
    case invalidRoot, handshake, invalidResponse, pathRefused, pathMissing, limit, remoteIO
    case updateRequired, openat2Unavailable, procUnavailable, loginShellUnsupported
    case conflict, uncertain(recoveryId: String?)
    case groupedUpdateRequired, transactionRolledBack, transactionUncertain
    case checkpointLimit, checkpointReferenced, noLongerUndoable
    case checkpointUncertain(operationID: String, recoveryId: String?)

    var errorDescription: String? {
        switch self {
        case .releaseUnavailable: "This Fusion build does not have a valid helper artifact."
        case .unsupportedArchitecture: "Fusion helper requires Linux amd64 or arm64."
        case .missing: "The verified helper is missing. Install Fusion helper v\(NativeSSHHelperPin.version)."
        case .mismatch: "Fusion helper fingerprint mismatch. Reinstall before browsing."
        case .unsafeInstall: "Fusion refused the helper location because its ownership, permissions or file type is unsafe."
        case .installFailed: "Fusion could not install or remove the helper. Check the helper status before retrying."
        case .invalidRoot: "Enter an absolute remote folder path with no dot or empty components."
        case .handshake: "The verified Fusion helper could not open the approved root or complete its handshake."
        case .invalidResponse: "Fusion refused an invalid response from the helper."
        case .pathRefused: "The helper refused this path or file type."
        case .pathMissing: "This entry is no longer present."
        case .limit: "The helper reached a directory, Trash, or file limit. Files up to 4 MiB can be edited."
        case .remoteIO: "The remote helper could not finish this operation."
        case .updateRequired: "Update required. Reinstall the Fusion helper to use this folder."
        case .openat2Unavailable: "Fusion helper needs Linux 5.6 or newer, or a container profile that allows openat2."
        case .procUnavailable: "Fusion helper needs /proc/self/fd. Mount procfs and try again."
        case .loginShellUnsupported: "The remote login shell could not start Fusion’s verified command. Use a shell that can run /bin/sh commands."
        case .groupedUpdateRequired: "Grouped apply needs remote helper 1.5."
        case .transactionRolledBack: "The remote operation failed. The grouped changes were rolled back."
        case .transactionUncertain: "The remote changes could not be confirmed. Reopen the folder to check recovery before retrying."
        case .conflict: "The remote entry changed, or the destination already exists."
        case .uncertain: "Fusion could not confirm the remote operation. Refresh before retrying."
        case .noLongerUndoable: "No longer undoable"
        case .checkpointLimit: "The remote checkpoint store is full. Review and purge a checkpoint before trying again."
        case .checkpointReferenced: "This Trash item is retained by a checkpoint. Review Checkpoints before removing or restoring it."
        case .checkpointUncertain(let operationID, _):
            "Fusion could not confirm the remote operation. Open Checkpoints and look for \(operationID) before retrying."
        }
    }

    static func remoteExit(_ code: Int32?, default fallback: Self) -> Self {
        switch code {
        case 40: .missing
        case 41: .mismatch
        case 42: .unsupportedArchitecture
        case 43: .unsafeInstall
        case 44: .installFailed
        case 45: .openat2Unavailable
        case 46: .procUnavailable
        case 47: .loginShellUnsupported
        case 48: .updateRequired
        default: fallback
        }
    }
}

enum NativeSSHHelperArchitecture: String, CaseIterable, Sendable {
    case amd64, arm64

    var uname: String { self == .amd64 ? "Linux x86_64" : "Linux aarch64" }

    var v142Digest: String {
        switch self {
        case .amd64: "268f6fc31b15749c05d0bdaaa4a40efa94d541918389354a80aae74f7598b8a2"
        case .arm64: "6f9938eff815dac6fac0ab056bb637a8173977aa3061cb6ae7c8e355268d3db3"
        }
    }

    var v140Digest: String {
        switch self {
        case .amd64: "4f4b3ab7fe9ad8d26f5f8efbaf5351732e761d74626dddc1f35846c9a1372056"
        case .arm64: "f98d13994ab6fefeec234b7fa8ebbdcfa7223e545ded9ff8b62b793c1cb23080"
        }
    }

    var v130Digest: String {
        switch self {
        case .amd64: "b5f44204cff0b0b81603cf9921dc2165b125c7ae1af199700e4c2497be327251"
        case .arm64: "00e9b61ece90d9df23c45a6119716e7628fa45986d4a4ca560a6403be65c9395"
        }
    }

    var lastReleaseDigest: String {
        switch self {
        case .amd64: "697c17b1888a1b66beab42c2ff20d6c5fa6d482a6e0bd61e62e4cc80521cc6f5"
        case .arm64: "d37b31d0e5b6e4b25a6f29dde068e9f7f4d9b6d262831bc019e06dc2b463a0a9"
        }
    }

    var previousDigest: String {
        switch self {
        case .amd64: "8364a2250383bad2bb95b55341fc22121776672ffc8f3cd1c29afbef67a5ea49"
        case .arm64: "024d07d41d9a5e9fc436a5bcbcb6d5726e41d9a006768c55b7b8196c10529aa5"
        }
    }

    var legacyDigest: String {
        switch self {
        case .amd64: "2a944c136e4b4b1363d9a921aea0721f6cd447e6d1aefe8f7d96c85b41bad87a"
        case .arm64: "e07a168c7fe9765d409b9a68199dc35629b769a98c28b6ef0f76b928481b6ace"
        }
    }

    static func detected(in bytes: Data) throws -> Self {
        guard let entry = allCases.first(where: { bytes == Data(($0.uname + "\n").utf8) }) else {
            throw NativeSSHHelperError.unsupportedArchitecture
        }
        return entry
    }
}

struct NativeSSHHelperPin: Equatable, Sendable {
    static let version = "1.5.0"
    static let previousVersion = "1.4.2"
    static let maximumSize = 8 * 1024 * 1024
    let architecture: NativeSSHHelperArchitecture
    let bytes: Int
    let digest: String
    let releaseVersion: String

    init(architecture: NativeSSHHelperArchitecture, bytes: Int, digest: String) throws {
        try self.init(architecture: architecture, bytes: bytes, digest: digest, releaseVersion: Self.version)
    }

    private init(architecture: NativeSSHHelperArchitecture, bytes: Int, digest: String, releaseVersion: String) throws {
        guard (1...Self.maximumSize).contains(bytes), digest.utf8.count == 64, digest.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) else { throw NativeSSHHelperError.releaseUnavailable }
        self.architecture = architecture
        self.bytes = bytes
        self.digest = digest
        self.releaseVersion = releaseVersion
    }

    static func previous(for architecture: NativeSSHHelperArchitecture) throws -> Self {
        try Self(architecture: architecture, bytes: architecture == .amd64 ? 3_596_412 : 3_407_996,
            digest: architecture.v142Digest, releaseVersion: previousVersion)
    }

    var supportsGroupedEdits: Bool { releaseVersion == Self.version }

    var destination: String { "~/.fusion-remote-helper/v\(releaseVersion)/\(architecture.rawValue)/fusion-remote-helper" }
}

/// Only these fixed command shapes cross OpenSSH's remote shell boundary.
enum NativeSSHHelperCommand: Sendable {
    static let bootstrapMarker = "FUSION_HELPER_BOOTSTRAP_V2"

    case probe
    case status(NativeSSHHelperPin)
    case install(NativeSSHHelperPin, replacing: Bool)
    case launch(NativeSSHHelperPin, root: String)
    case terminal(NativeSSHHelperPin, NativeSSHPTYOperation)
    case uninstall(NativeSSHHelperPin)

    var argument: String {
        let script: String
        switch self {
        case .probe:
            script = "PATH=/usr/bin:/bin; export PATH; exec uname -sm"
        case .status(let pin):
            script = Self.prefix(pin) + Self.status(pin)
        case .install(let pin, let replacing):
            script = Self.prefix(pin) + Self.createDirectories + Self.stage(pin) + (replacing ? Self.replace : Self.publish)
        case .launch(let pin, let root):
            script = Self.prefix(pin) + Self.status(pin) + "\nexec \"$binary\" --root \"$1\""
            return Self.bootstrap(script, root: root)
        case .terminal(let pin, let operation):
            // Scope the verification locale and PATH to the checks, leaving sshd's environment for the shell.
            script = "(\n" + Self.prefix(pin) + Self.status(pin) +
                "\n) || exit $?\nexec \"$HOME" + pin.destination.dropFirst() + "\" " + operation.argument
        case .uninstall(let pin):
            script = Self.prefix(pin) + Self.directoryChecks + "\nrequire_file\nrm -- \"$binary\" || exit 44"
        }
        return Self.bootstrap(script)
    }

    // Only the fixed one-line launcher and base64 arguments reach the login shell.
    private static func bootstrap(_ script: String, root: String? = nil) -> String {
        let launcher = #"""
        decode() { printf "%s" "$1" | PATH=/usr/bin:/bin base64 -d; }; script=$(decode "$1") || exit 47; root=$(decode "$2") || exit 47; printf "%s\n" "\#(bootstrapMarker)" >&2; exec /bin/sh -c "$script" fusion-helper "$root"
        """#
        // These fixed scripts contain no here-documents or multiline literals.
        let wireScript = script.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.drop(while: { $0 == " " }) }.joined(separator: "\n")
        return "exec /bin/sh -c " + quote(launcher) + " fusion-bootstrap " + quote(Data(wireScript.utf8).base64EncodedString())
            + " " + quote(Data((root ?? "").utf8).base64EncodedString())
    }

    private static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func prefix(_ pin: NativeSSHHelperPin) -> String {
        #"""
        set -eu
        export PATH=/usr/bin:/bin LC_ALL=C
        umask 077
        [ "$(uname -sm)" = \#(quote(pin.architecture.uname)) ] || exit 42
        case "${HOME:-}" in
            /|*/|*//*|*/./*|*/../*|*/.|*/..) exit 43 ;;
            /*) ;;
            *) exit 43 ;;
        esac
        uid=$(id -u)
        [ "$(stat -c %u -- "$HOME")" = "$uid" ] || exit 43
        ancestor="$HOME"
        while :; do
            [ -d "$ancestor" ] && [ ! -L "$ancestor" ] || exit 43
            owner=$(stat -c %u -- "$ancestor") || exit 43
            mode=$(stat -c %a -- "$ancestor") || exit 43
            case "$mode" in ''|*[!0-7]*) exit 43 ;; esac
            [ "$owner" = "$uid" ] || [ "$owner" = 0 ] || exit 43
            [ "$((0$mode & 022))" = 0 ] || exit 43
            [ "$ancestor" != / ] || break
            ancestor=${ancestor%/*}
            ancestor=${ancestor:-/}
        done
        base="$HOME/.fusion-remote-helper"
        version="$base/v\#(pin.releaseVersion)"
        directory="$version/\#(pin.architecture.rawValue)"
        binary="$directory/fusion-remote-helper"
        require_dir() {
            [ -e "$1" ] || [ -L "$1" ] || exit 40
            [ -d "$1" ] && [ ! -L "$1" ] &&
                [ "$(stat -c '%u:%a' -- "$1")" = "$uid:700" ] || exit 43
        }
        require_directories() {
            require_dir "$base"
            require_dir "$version"
            require_dir "$directory"
        }
        require_file() {
            [ -e "$binary" ] || [ -L "$binary" ] || exit 40
            [ -f "$binary" ] && [ ! -L "$binary" ] &&
                [ "$(stat -c '%u:%a:%h' -- "$binary")" = "$uid:700:1" ] || exit 43
        }
        fingerprint() {
            result=$(sha256sum < "$1") || return 1
            [ "${result%% *}" = "$2" ]
        }

        """#
    }

    private static let directoryChecks = "\nrequire_directories"

    private static func verify(_ pin: NativeSSHHelperPin) -> String {
        directoryChecks + "\nrequire_file\nfingerprint \"$binary\" \(pin.digest) || exit 41"
    }

    private static func status(_ pin: NativeSSHHelperPin) -> String {
        #"""
        (\#(verify(pin))
        ) || {
            code=$?
            [ "$code" -eq 40 ] || exit "$code"
            check_previous() (
                version="$base/$1"
                directory="$version/\#(pin.architecture.rawValue)"
                binary="$directory/fusion-remote-helper"
                \#(directoryChecks)
                require_file
                fingerprint "$binary" "$2" || exit 40
            )
            for old in v1.4.2:\#(pin.architecture.v142Digest) v1.4.0:\#(pin.architecture.v140Digest) v1.3.0:\#(pin.architecture.v130Digest) v1.2.0:\#(pin.architecture.lastReleaseDigest) v1.1.0:\#(pin.architecture.previousDigest) v1.0.0:\#(pin.architecture.legacyDigest); do
                if check_previous "${old%%:*}" "${old#*:}"; then exit 48; else
                    code=$?
                    [ "$code" -eq 40 ] || exit "$code"
                fi
            done
            exit 40
        }
        """#
    }

    private static let createDirectories = #"""

    for path in "$base" "$version" "$directory"; do
        if [ ! -e "$path" ] && [ ! -L "$path" ]; then
            mkdir -m 700 -- "$path" || exit 44
        fi
        require_dir "$path"
    done
    """#

    private static func stage(_ pin: NativeSSHHelperPin) -> String {
        // The owned duplex transport prefixes the artifact with its four-byte frame length.
        #"""

        stage=$(mktemp -- "$directory/.upload.XXXXXXXXXX") || exit 44
        trap 'rm -f -- "$stage"' EXIT
        trap 'exit 44' HUP INT TERM
        dd bs=4 count=1 iflag=fullblock of=/dev/null status=none || exit 44
        head -c \#(pin.bytes) > "$stage" || exit 44
        [ "$(stat -c %s -- "$stage")" = \#(pin.bytes) ] || exit 44
        fingerprint "$stage" \#(pin.digest) || exit 41
        chmod 700 -- "$stage" || exit 44
        """#
    }

    private static let publish = "\nln -T -- \"$stage\" \"$binary\" || exit 44"

    private static let replace = #"""

    if [ -e "$binary" ] || [ -L "$binary" ]; then
        require_file
        mv -fT -- "$stage" "$binary" || exit 44
    else
        ln -T -- "$stage" "$binary" || exit 44
    fi
    """#
}

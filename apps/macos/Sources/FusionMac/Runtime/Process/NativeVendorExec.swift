import Darwin
import Foundation
import Security

/// The sandbox enters the sealed Fusion executable, which replaces itself with
/// the vendor image without allowing the vendor to execute its first instruction.
enum NativeVendorExec {
    static let switchName = "--native-vendor-exec"
    static let parentAdmissionByte: UInt8 = 0x01
    private static let parentAdmissionSwitch = "--parent-admission"
#if DEBUG && !FUSION_RELEASE_BUILD
    private final class FixtureBundleAnchor: NSObject {}
#endif

    enum Vendor: Sendable {
        case codex, claude

        var team: String {
            switch self {
            case .codex: "2DC432GLL2"
            case .claude: "Q6L2SF6YDW"
            }
        }

        func contains(_ path: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
            let package = NativeVendorPrograms.package(for: self)
            let componentCount = package.executable.split(separator: "/").count
            guard let version = path.split(separator: "/").dropLast(componentCount).last,
                  NativeVendorPrograms.versionParts(String(version)) != nil else { return false }
            return path == NativeVendorPrograms.privateExecutable(for: self, home: home, version: String(version)).path
        }
    }

    struct Image: Sendable {
        let vendor: Vendor
        let codeDirectoryHash: Data
        private let program: NativeVendorProgram?

#if DEBUG && !FUSION_RELEASE_BUILD
        init(vendor: Vendor, codeDirectoryHash: Data) {
            self.vendor = vendor
            self.codeDirectoryHash = codeDirectoryHash
            program = nil
        }
#endif

        func matches(pid: pid_t) -> Bool {
            var port = mach_port_name_t(MACH_PORT_NULL)
            guard pid > 1, task_name_for_pid(mach_task_self_, pid, &port) == KERN_SUCCESS else { return false }
            defer { mach_port_deallocate(mach_task_self_, port) }
            var token = audit_token_t()
            var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &token) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(port, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
                }
            }
            guard result == KERN_SUCCESS, token.val.5 == UInt32(pid),
                  let requirement = Self.requirement(vendor) else { return false }
            let audit = withUnsafeBytes(of: &token) { Data($0) }
            var code: SecCode?
            var backing: SecStaticCode?
            return SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit as String: audit] as CFDictionary,
                                                  [], &code) == errSecSuccess
                && code.map { SecCodeCheckValidity($0, Self.noNetwork, requirement) == errSecSuccess
                    && SecCodeCopyStaticCode($0, [], &backing) == errSecSuccess } == true
                && backing.flatMap(Self.codeDirectory(of:)) == codeDirectoryHash
        }

        func awaitReplacement(pid: pid_t, alive: () -> Bool) -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while ContinuousClock.now < deadline, alive() {
                if matches(pid: pid) {
                    // The verified main image is still suspended. Recheck its
                    // resource and helper tree before resuming the vendor.
                    do { try program?.verifyPackage() }
                    catch { return false }
                    return alive() && matches(pid: pid)
                }
                usleep(5_000)
            }
            return false
        }

        private static let noNetwork = SecCSFlags(rawValue: 1 << 29)
        private static let staticFlags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | (1 << 29))

        private static func requirement(_ vendor: Vendor) -> SecRequirement? {
            let rule = """
                anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and
                certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "\(vendor.team)"
                """
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess else { return nil }
            return requirement
        }

        private static func codeDirectory(of code: SecStaticCode) -> Data? {
            var info: CFDictionary?
            guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
                  let info else { return nil }
            return (info as NSDictionary)[kSecCodeInfoUnique] as? Data
        }
    }

    static func wrapperArguments(_ args: [String], program: URL, requiresParentAdmission: Bool = false) throws -> [String] {
        var result = args
        guard let index = args.firstIndex(of: program.path), index > 0,
              let profile = args.firstIndex(of: "-p"), profile + 1 < index else {
            throw NativeCodexTransportError.invalidRequest
        }
        let helper: URL
#if DEBUG && !FUSION_RELEASE_BUILD
        if ProcessInfo.processInfo.processName == "xctest" || Bundle.main.bundleURL.pathExtension == "xctest" {
            let testBundle = Bundle(for: FixtureBundleAnchor.self).bundleURL
            guard testBundle.pathExtension == "xctest" else { throw NativeCodexTransportError.launchFailed }
            helper = testBundle.deletingLastPathComponent().appendingPathComponent("FusionMac")
        } else if let own = Bundle.main.executableURL {
            helper = own
        } else { throw NativeCodexTransportError.launchFailed }
#else
        guard let own = Bundle.main.executableURL, Bundle.main.bundleURL.pathExtension == "app" else {
            throw NativeCodexTransportError.launchFailed
        }
        helper = own
#endif
        // The caller admits its own signed executable, never a PATH search.
        result[profile + 1] += "\n(allow process-exec file-read* file-map-executable (literal (param \"FUSION_VENDOR_BOOTSTRAP\")))"
        // The child sandbox can deny account lookup. Carry the parent’s
        // system-resolved home to locate the already admitted private target.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        result.insert(contentsOf: [helper.path, switchName] + (requiresParentAdmission ? [parentAdmissionSwitch] : []) + [home], at: index)
        result.insert(contentsOf: ["-D", "FUSION_VENDOR_BOOTSTRAP=" + helper.path], at: profile)
        return result
    }

    private static func systemAccountHome() -> String? {
        getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) }
    }

    static func bootstrapTarget(home: String, path: String,
                                accountHomeLookup: () -> String? = systemAccountHome) -> Bool {
        guard home.hasPrefix("/"), home != "/", home.utf8.count <= 4096,
              !home.utf8.contains(0), !home.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { return false }
        let directory = URL(fileURLWithPath: home, isDirectory: true)
        var owner = stat()
        guard directory.path == home, lstat(home, &owner) == 0, owner.st_mode & S_IFMT == S_IFDIR,
              owner.st_uid == getuid() else { return false }
        if let accountHome = accountHomeLookup(), accountHome != home { return false }
        return Vendor.codex.contains(path, home: directory) || Vendor.claude.contains(path, home: directory)
    }

    /// A disposable child cannot reach SETEXEC until its parent durably records ownership.
    /// The admission byte is consumed here; subsequent stdin bytes belong to the vendor protocol.
    static func consumeParentAdmission(from descriptor: Int32 = STDIN_FILENO, timeoutMilliseconds: Int32 = 3_000) -> Bool {
        var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&entry, 1, max(0, min(timeoutMilliseconds, 3_000))) > 0,
              entry.revents & Int16(POLLIN) != 0 else { return false }
        var byte: UInt8 = 0
        return read(descriptor, &byte, 1) == 1 && byte == parentAdmissionByte
    }

    static func run(_ suppliedArguments: [String]) -> Int32 {
        let needsAdmission = suppliedArguments.first == parentAdmissionSwitch
        let arguments = needsAdmission ? Array(suppliedArguments.dropFirst()) : suppliedArguments
        guard (3...65).contains(arguments.count),
              arguments.allSatisfy({ !$0.utf8.contains(0) && $0.utf8.count <= 4096 }),
              bootstrapTarget(home: arguments[0], path: arguments[1]) else { return EX_USAGE }
        if needsAdmission, !consumeParentAdmission() { return EX_NOPERM }
        let path = arguments[1]
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return EX_OSERR }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETEXEC | POSIX_SPAWN_START_SUSPENDED)) == 0 else {
            return EX_OSERR
        }
        var argv = arguments.dropFirst().map { strdup($0) }
        defer { argv.forEach { free($0) } }
        guard argv.allSatisfy({ $0 != nil }) else { return EX_OSERR }
        argv.append(nil)
        let allowed = ["HOME", "TMPDIR", "PATH", "LANG", "CLAUDE_CONFIG_DIR", "CLAUDE_CODE_TMPDIR",
                       "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "CLAUDE_CODE_MAX_OUTPUT_TOKENS"]
        var environment: [UnsafeMutablePointer<CChar>?] = []
        defer { environment.forEach { free($0) } }
        for key in allowed {
            guard let value = getenv(key) else { continue }
            guard strlen(value) <= 4096, let entry = strdup(key + "=" + String(cString: value)) else { return EX_USAGE }
            environment.append(entry)
        }
        environment.append(nil)
        return path.withCString { path in
            argv.withUnsafeMutableBufferPointer { pointer in
                environment.withUnsafeMutableBufferPointer {
                    posix_spawn(nil, path, nil, &attributes, pointer.baseAddress!, $0.baseAddress!)
                }
            }
        } == 0 ? EX_OK : EX_OSERR
    }
}

extension NativeVendorExec.Image {
    init(program: NativeVendorProgram, vendor: NativeVendorExec.Vendor) throws {
        let package = NativeVendorPrograms.package(for: vendor)
        guard let snapshot = program.packageSnapshot, snapshot.name == package.name,
              snapshot.executable == package.executable, snapshot.team == vendor.team,
              NativeVendorPrograms.versionParts(program.version) != nil,
              program.executable.path == NativeVendorPrograms.privateExecutable(for: vendor, version: program.version).path,
              program.isCurrent() else {
            throw NativeCodexTransportError.unsupportedVersion
        }
        do { try program.verifyPackage() }
        catch { throw NativeCodexTransportError.unsupportedVersion }
        let requirement = Self.requirement(vendor)
        var code: SecStaticCode?
        guard program.isCurrent(), let requirement,
              SecStaticCodeCreateWithPath(program.executable as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, Self.staticFlags, requirement) == errSecSuccess,
              let hash = Self.codeDirectory(of: code), program.isCurrent() else {
            throw NativeCodexTransportError.unsupportedVersion
        }
        self.vendor = vendor
        codeDirectoryHash = hash
        self.program = program
    }
}

import Darwin
import Foundation

enum NativeAgentCommandWriteProbe: Equatable, Sendable {
    case allWrites, deletion

    var deniedOperation: String {
        switch self {
        case .allWrites: "file-write*"
        case .deletion: "file-write-unlink"
        }
    }
}

/// A private kernel report identifies the blocked action. It never grants access.
final class NativeAgentCommandWriteMonitor {
    private let scratch: URL
    private let probe: NativeAgentCommandWriteProbe
    private let log = Process()
    private let output = Pipe()
    private let commandMarker = "fusion-command-write-" + UUID().uuidString
    private let initialMarker = "fusion-command-witness-" + UUID().uuidString
    private let finalMarker = "fusion-command-witness-" + UUID().uuidString
    private var pending = Data()
    private var witnesses = Set<String>()
    private(set) var deniedProjectWrite = false
    private(set) var canObserve = true

    init(scratch: URL, probe: NativeAgentCommandWriteProbe) throws {
        self.scratch = scratch
        self.probe = probe
        log.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        log.currentDirectoryURL = scratch
        log.environment = environment
        log.arguments = ["stream", "--style", "ndjson", "--level", "default", "--predicate",
                         """
                         eventMessage CONTAINS "\(commandMarker)" OR eventMessage CONTAINS "\(initialMarker)" \
                         OR eventMessage CONTAINS "\(finalMarker)"
                         """]
        log.standardInput = FileHandle.nullDevice
        log.standardError = FileHandle.nullDevice
        log.standardOutput = output
        let fd = output.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw NativeAgentCommandFailure.unavailable }
        try log.run()
        try? output.fileHandleForWriting.close()
    }

    deinit {
        if log.isRunning { log.terminate() }
        try? output.fileHandleForReading.close()
    }

    private var environment: [String: String] {
        ["PATH": "/usr/bin:/bin", "HOME": scratch.path, "CFFIXED_USER_HOME": scratch.path,
         "TMPDIR": scratch.path, "LANG": "C", "LC_ALL": "C"]
    }

    var denialRule: String {
        """
        (deny \(probe.deniedOperation) (subpath (param "WORKSPACE")) (with message "\(commandMarker)"))
        """
    }

    /// A fixed attempt on the private scratch fixture verifies that the OS can
    /// report policy denials before any model command launches. The same access
    /// check after cleanup gives the stream a bounded opportunity to deliver
    /// the command's report even if its outer shell already exited.
    func confirmReports(beforeLaunch: Bool, deadline: UInt64, cancelled: () -> Bool) -> Bool {
        let marker = beforeLaunch ? initialMarker : finalMarker
        let stop = min(deadline, DispatchTime.now().uptimeNanoseconds + 1_300_000_000)
        var next = UInt64(0)
        while !cancelled(), DispatchTime.now().uptimeNanoseconds < stop {
            poll()
            guard canObserve else { return false }
            if witnesses.contains(marker) { return true }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= next {
                if !checkKernelReport(marker: marker, deadline: stop, cancelled: cancelled) { return false }
                next = now + 125_000_000
            }
            usleep(10_000)
        }
        return false
    }

    private func checkKernelReport(marker: String, deadline: UInt64, cancelled: () -> Bool) -> Bool {
        let check = scratch.appendingPathComponent("witness-" + UUID().uuidString)
        do { try Data([0]).write(to: check, options: .withoutOverwriting) }
        catch { return false }
        defer { try? FileManager.default.removeItem(at: check) }
        let policy = NativeAgentCommandSandbox.profile + """

        (deny \(probe.deniedOperation) (literal (param "WITNESS")) (with message "\(marker)"))
        """
        let witness = Process()
        witness.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        witness.currentDirectoryURL = scratch
        witness.environment = environment
        witness.arguments = ["-p", policy, "-D", "WORKSPACE=\(scratch.path)", "-D", "SCRATCH=\(scratch.path)",
                             "-D", "WITNESS=\(check.path)", "/bin/rm", check.path]
        witness.standardInput = FileHandle.nullDevice
        witness.standardOutput = FileHandle.nullDevice
        witness.standardError = FileHandle.nullDevice
        do { try witness.run() } catch { return false }
        while witness.isRunning, !cancelled(), DispatchTime.now().uptimeNanoseconds < deadline {
            usleep(5_000)
        }
        if witness.isRunning {
            witness.terminate()
            return false
        }
        return witness.terminationReason == .exit && witness.terminationStatus != 0 &&
            FileManager.default.fileExists(atPath: check.path)
    }

    /// Read only the two private report markers from kernel messages. Neither
    /// command output nor a userspace log record can stand in for Seatbelt.
    func poll() {
        guard canObserve else { return }
        let fd = output.fileHandleForReading.fileDescriptor
        var bytes = [UInt8](repeating: 0, count: 4096)
        for _ in 0..<16 {
            let count = read(fd, &bytes, bytes.count)
            if count == 0 { canObserve = false; break }
            if count < 0 {
                if errno == EINTR { continue }
                if errno != EAGAIN && errno != EWOULDBLOCK { canObserve = false }
                break
            }
            pending.append(contentsOf: bytes.prefix(count))
            while let newline = pending.firstIndex(of: 10) {
                defer { pending.removeSubrange(...newline) }
                guard let event = try? JSONDecoder().decode(KernelEvent.self, from: Data(pending[..<newline])),
                      event.processID == 0, event.processImagePath == "/kernel",
                      event.subsystem == "com.apple.sandbox.reporting", event.category == "violation",
                      let marker = event.eventMessage.split(separator: "\n").last else { continue }
                if marker == commandMarker { deniedProjectWrite = true }
                if marker == initialMarker || marker == finalMarker { witnesses.insert(String(marker)) }
            }
            if pending.count > 64 * 1024 { canObserve = false; break }
        }
        if !log.isRunning { canObserve = false }
    }

    private struct KernelEvent: Decodable {
        let processID: Int
        let processImagePath: String
        let subsystem: String
        let category: String
        let eventMessage: String
    }
}

import Darwin
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())
umask(0o077)

do {
    switch arguments.first {
    case "--verify-ticket" where arguments.count == 2:
        try StapledUpdateTicket.verify(arguments[1])
        exit(0)
    case "--guard":
        exit(try PrivateRootGuard.run(Array(arguments.dropFirst())))
    case "--retention":
        exit(try InstallerRetention.run(Array(arguments.dropFirst())))
    default:
        exit(try PairedUpdateBackup.run(arguments))
    }
} catch {
    // Helper errors are operation diagnostics. Never dump data or a receipt.
    FileHandle.standardError.write(Data("Automatic update stopped: \(error)\n".utf8))
    exit(1)
}

import Darwin
import Foundation

/// Only the explicit personal-terminal launch constructs this environment.
struct NativeTerminalUserShell {
    let executable: String
    let environment: [String]

    static func current(reviewedShell: String?) throws -> Self {
        var account = passwd()
        var found: UnsafeMutablePointer<passwd>?
        var storage = [CChar](repeating: 0, count: 16_384)
        return try storage.withUnsafeMutableBufferPointer { buffer in
            let error = getpwuid_r(getuid(), &account, buffer.baseAddress!, buffer.count, &found)
            guard error == 0, found != nil, let shell = account.pw_shell, let home = account.pw_dir,
                  let name = account.pw_name, shell.pointee == 47, home.pointee == 47 else {
                throw NativeTerminalSession.Failure.unavailable(error == 0 ? ENOENT : error)
            }
            let executable = reviewedShell ?? String(cString: shell)
            let username = String(cString: name)
            var env = ["SHELL=" + executable, "HOME=" + String(cString: home),
                       "USER=" + username, "LOGNAME=" + username]
            // Login startup sets the user's PATH and configuration. An app
            // environment override could select a project-local startup file.
            if let socket = getenv("SSH_AUTH_SOCK") {
                env.append("SSH_AUTH_SOCK=" + String(cString: socket))
            }
            return Self(executable: executable, environment: env)
        }
    }
}

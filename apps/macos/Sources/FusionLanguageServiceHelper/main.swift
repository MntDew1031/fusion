import Darwin
import Foundation
import FusionLanguageServiceProtocol

// Private stdio entry point. The native owner supplies the validated paths and
// fixed sandbox. The legacy fixture spelling retains the same protocol/policy;
// neither flag grants project access or bypasses the native launcher.
func runHelper() throws {
    let args = CommandLine.arguments
    guard args.count == 7, ["--stdio", "--development-fixture"].contains(args[1]) else { throw SourceKitSession.Failure.invalidRequest }
    let paths = args.dropFirst(2)
    guard paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") && $0.utf8.count <= 4096 }) else {
        throw SourceKitSession.Failure.invalidRequest
    }
    let urls = paths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
    for directory in urls.dropFirst() {
        var metadata = stat()
        guard stat(directory.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR else {
            throw SourceKitSession.Failure.invalidRequest
        }
    }
    guard fcntl(STDOUT_FILENO, F_SETNOSIGPIPE, 1) == 0 else { throw SourceKitSession.Failure.invalidState }
    let session = try SourceKitSession(library: urls[0], root: urls[1], sdk: urls[2], resource: urls[3], cache: urls[4])
    var codec = NativeLanguageServiceFrameCodec()!
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    while !session.shouldExit {
        let count = buffer.withUnsafeMutableBytes { Darwin.read(STDIN_FILENO, $0.baseAddress, $0.count) }
        if count == 0 { try codec.finish(); return }
        if count < 0 {
            if errno == EINTR { continue }
            throw SourceKitSession.Failure.invalidState
        }
        for frame in try codec.append(Data(buffer.prefix(count))) {
            let request = try FusionLanguageServiceRequest.decode(frame)
            let reply = try session.handle(request)
            let encoded = try codec.encode(JSONEncoder().encode(reply))
            try encoded.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let written = Darwin.write(STDOUT_FILENO, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    if written > 0 { offset += written }
                    else if written < 0 && errno == EINTR { continue }
                    else { throw SourceKitSession.Failure.invalidState }
                }
            }
            if session.shouldExit { return }
        }
    }
}

do { try runHelper() }
catch {
    // No raw source, request payload, environment or library error dump in logs.
    FileHandle.standardError.write(Data("Language-service helper stopped.\n".utf8))
    exit(70)
}

import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeAgentNodeSandboxTests: XCTestCase {
    func testNativeFixtureEnforcesNodeProfileAtKernelBoundary() async throws {
        // Fixture evidence only: no Node flags, runtime, or user script runs here.
        // The compiled probe replaces only NODE_EXEC under the production profile.
        let f = try GitSandboxFixture(); defer { f.removeIfSettled() }
        let toolchain = try NativeLanguageServiceToolchain.inspect(
            developerDirectory: URL(fileURLWithPath: "/Library/Developer/CommandLineTools"))
        let source = f.root.appendingPathComponent("probe.c"), binary = f.root.appendingPathComponent("probe")
        try Data(Self.probe.utf8).write(to: source)
        let compiler = toolchain.developerDirectory.appendingPathComponent("usr/bin/clang")
        let compilerArgs = ["-isysroot", toolchain.sdkDirectory.path, "-Wall", "-Wextra", "-Werror"]
        let compile = try await f.run(compiler, compilerArgs + [source.path, "-o", binary.path], timeout: .seconds(30))
        try requireComplete(compile, fixture: f)
        let librarySource = f.root.appendingPathComponent("library.c"), library = f.root.appendingPathComponent("library.dylib")
        try Data("int fixture_value(void) { return 7; }\n".utf8).write(to: librarySource)
        let compileLibrary = try await f.run(compiler,
            compilerArgs + ["-dynamiclib", librarySource.path, "-o", library.path], timeout: .seconds(30))
        try requireComplete(compileLibrary, fixture: f)

        // Exercise the reviewed cardinality, including the executable. Each
        // external image is a distinct file; no containing directory is granted.
        var images = [binary.path]
        for index in 1..<97 {
            let name = index == 96 ? "image \"quoted\") (allow network*)\n.dylib" : "image-\(index).dylib"
            let image = f.root.appendingPathComponent(name)
            try FileManager.default.copyItem(at: library, to: image)
            images.append(image.path)
        }
        let imageList = f.repo.appendingPathComponent("images")
        // The executable is mapped by launch; dyld loads the other 96 images.
        try Data((images.dropFirst().joined(separator: "\0") + "\0").utf8).write(to: imageList)
        for directory in [f.repo, f.home] {
            try FileManager.default.copyItem(at: library, to: directory.appendingPathComponent("library.dylib"))
            try Data("readable".utf8).write(to: directory.appendingPathComponent("input"))
        }
        let outsideInput = f.root.appendingPathComponent("outside-input")
        try Data("readable".utf8).write(to: outsideInput)
        let alternate = f.root.appendingPathComponent("alternate")
        try FileManager.default.copyItem(at: binary, to: alternate)
        let profileURL = f.home.appendingPathComponent("node.sb")
        try Data(NativeAgentCommandSandbox.nodeProfile(imageCount: images.count).utf8).write(to: profileURL)
        let parameters = NativeAgentCommandSandbox.nodeParameters(executablePath: binary.path, imagePaths: images)
        // sandbox-exec accepts the compact spelling. Keep this owned fixture's
        // 128-argument/4096-byte transport limits without changing the policy.
        var compact: [String] = []
        var index = 0
        while index < parameters.count {
            if parameters[index] == "-D" {
                guard index + 1 < parameters.count else { XCTFail("Incomplete sandbox parameter"); return }
                compact.append("-D" + parameters[index + 1]); index += 2
            } else {
                compact.append(parameters[index]); index += 1
            }
        }
        XCTAssertEqual(Set(compact), Set(["-DNODE_EXEC=" + binary.path] + images.enumerated().map {
            "-DNODE_IMAGE_\($0.offset)=" + $0.element
        }))
        let arguments = compact + ["-DWORKSPACE=" + f.repo.path, "-DSCRATCH=" + f.home.path, "-f", profileURL.path]
        let environment = Dictionary(uniqueKeysWithValues: NativeAgentCommandSandbox.environment(scratch: f.home).map {
            let parts = $0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return (String(parts[0]), String(parts[1]))
        })

        func run(_ operation: String, _ target: String, allowed: Bool) async throws {
            let controlStarted = ContinuousClock.now
            let control = try await f.run(binary, ["allow", operation, target], environment: environment)
            try requireComplete(control, fixture: f, context: "unsandboxed \(operation) \(target)",
                                elapsed: controlStarted.duration(to: .now))
            XCTAssertEqual(String(decoding: control.stdout, as: UTF8.self), "attempt:\(operation)\nallowed:\(operation)\n")
            if operation == "write" { try FileManager.default.removeItem(atPath: target) }
            let sandboxStarted = ContinuousClock.now
            let capture = try await f.run(URL(fileURLWithPath: "/usr/bin/sandbox-exec"),
                arguments + [binary.path, allowed ? "allow" : "deny", operation, target], environment: environment)
            try requireComplete(capture, fixture: f, context: "sandboxed \(operation) \(target)",
                                elapsed: sandboxStarted.duration(to: .now))
            XCTAssertEqual(String(decoding: capture.stdout, as: UTF8.self),
                "attempt:\(operation)\n\(allowed ? "allowed" : "denied"):\(operation)\n")
            if operation == "write" {
                XCTAssertEqual(FileManager.default.fileExists(atPath: target), allowed)
                if allowed { XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: target)), Data("ok".utf8)) }
            }
        }

        for directory in [f.repo, f.home] {
            try await run("read", directory.appendingPathComponent("input").path, allowed: true)
            try await run("write", directory.appendingPathComponent("write").path, allowed: true)
            // open/read must succeed before dyld attempts executable mapping.
            // Bare mmap would miss dyld's required code-signature registration;
            // dlopen reaches the kernel and the control calls the native symbol.
            try await run("map", directory.appendingPathComponent("library.dylib").path, allowed: false)
        }
        try await run("images", imageList.path, allowed: true)
        try await run("metadata", library.path, allowed: true)
        try await run("read", library.path, allowed: false)
        try await run("read", outsideInput.path, allowed: false)
        try await run("write", f.root.appendingPathComponent("outside-write").path, allowed: false)

        let outsideAlias = f.repo.appendingPathComponent("outside-link")
        try FileManager.default.createSymbolicLink(at: outsideAlias, withDestinationURL: f.root)
        try await run("read", outsideAlias.appendingPathComponent("library.dylib").path, allowed: false)
        try await run("write", outsideAlias.appendingPathComponent("symlink-write").path, allowed: false)
        let workspaceAlias = f.root.appendingPathComponent("workspace-library-link")
        try FileManager.default.createSymbolicLink(at: workspaceAlias,
            withDestinationURL: f.repo.appendingPathComponent("library.dylib"))
        try await run("map", workspaceAlias.path, allowed: false)

        let tcp = try NodeSandboxSocket(type: SOCK_STREAM); defer { tcp.close() }
        try await run("tcp", String(tcp.port), allowed: false)
        XCTAssertTrue(tcp.receiveOne()) // The unsandboxed positive control.
        XCTAssertFalse(tcp.receiveOne())
        let dns = try NodeSandboxSocket(type: SOCK_DGRAM); defer { dns.close() }
        try await run("dns", String(dns.port), allowed: false)
        XCTAssertTrue(dns.receiveOne()) // A real DNS question, sent only to loopback.
        XCTAssertFalse(dns.receiveOne())
        let unixPath = f.repo.appendingPathComponent("fixture.sock").path
        let unix = try NodeSandboxSocket(unixPath: unixPath); defer { unix.close() }
        try await run("unix", unixPath, allowed: false)
        XCTAssertTrue(unix.receiveOne()); XCTAssertFalse(unix.receiveOne())

        try await run("fork", binary.path, allowed: false)
        // posix_spawn may differ from fork. In particular, the selected image's
        // process-exec grant must not permit a self-child via that route.
        for executable in [binary.path, alternate.path, "/bin/sh", "/usr/bin/true"] {
            try await run("spawn", executable, allowed: false)
        }
        try await run("exec", "/usr/bin/true", allowed: false)
        XCTAssertEqual(try Data(contentsOf: outsideInput), Data("readable".utf8))
    }

    private func requireComplete(_ capture: NativeOwnedReadProcess.Capture, fixture: GitSandboxFixture,
                                 context: String = "fixture compile", elapsed: Duration? = nil) throws {
        let diagnostic = "\(context): elapsed=\(String(describing: elapsed)) snapshot=\(capture.snapshot) exit=\(String(describing: capture.exitCode))"
        if context.hasPrefix("unsandboxed images ") || context.hasPrefix("sandboxed images ") {
            print("Node sandbox fixture: \(diagnostic)")
        }
        _ = try XCTUnwrap(fixture.isComplete(capture) ? true : nil,
            "\(diagnostic) stdout=\(String(decoding: capture.stdout, as: UTF8.self)) stderr=\(String(decoding: capture.stderr, as: UTF8.self))")
    }

    private static let probe = #"""
    #include <sys/socket.h>
    #include <sys/un.h>
    #include <sys/stat.h>
    #include <sys/wait.h>
    #include <arpa/inet.h>
    #include <dlfcn.h>
    #include <spawn.h>
    #include <stdlib.h>
    #include <unistd.h>
    #include <fcntl.h>
    #include <errno.h>
    #include <stdio.h>
    #include <string.h>
    static int denied(int error) { return error == EPERM || error == EACCES; }
    static int map_image(const char *target, int *error) {
      int fd = open(target, O_RDONLY);
      char bytes[4];
      if (fd < 0 || read(fd, bytes, sizeof(bytes)) != (ssize_t)sizeof(bytes)) {
        if (fd >= 0) close(fd);
        fprintf(stderr, "map prerequisite read failed: %s\n", target); return -1;
      }
      close(fd);
      // Reuse dyld's signature registration and native-slice mapping. A raw
      // mmap can fail with EPERM before Seatbelt due to an unregistered signature.
      void *library = dlopen(target, RTLD_NOW|RTLD_LOCAL);
      if (!library) {
        const char *failure = dlerror();
        if (!failure || !strstr(failure, "sandbox") || !strstr(failure, "mmap")) {
          fprintf(stderr, "map failed without sandbox mmap evidence for %s: %s\n", target, failure ? failure : "none");
          return -1;
        }
        *error = EPERM; return 0;
      }
      int (*value)(void) = (int (*)(void))dlsym(library, "fixture_value");
      int valid = value && value() == 7;
      dlclose(library);
      return valid ? 1 : -1;
    }
    static int outcome(int success, int error, int allow, const char *operation) {
      if (allow ? !success : (success || !denied(error))) {
        fprintf(stderr, "%s success=%d errno=%d expected=%s\n", operation, success, error, allow ? "allowed" : "denied");
        return 1;
      }
      printf("%s:%s\n", allow ? "allowed" : "denied", operation); return 0;
    }
    static int network(const char *operation, const char *target, int allow) {
      int dns = strcmp(operation, "dns") == 0, local = strcmp(operation, "unix") == 0;
      int fd = socket(local ? AF_UNIX : AF_INET, dns ? SOCK_DGRAM : SOCK_STREAM, 0);
      if (fd < 0) return outcome(0, errno, allow, operation);
      int result;
      if (local) {
        struct sockaddr_un address = {0}; address.sun_family = AF_UNIX;
        if (strlen(target) >= sizeof(address.sun_path)) return 2;
        strcpy(address.sun_path, target); address.sun_len = sizeof(address);
        result = connect(fd, (struct sockaddr *)&address, sizeof(address));
      } else {
        struct sockaddr_in address = {0}; address.sin_family = AF_INET; address.sin_len = sizeof(address);
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK); address.sin_port = htons((unsigned short)atoi(target));
        if (dns) {
          // QNAME node.invalid, QTYPE A. A local UDP receiver proves the control
          // reaches sendto; no system resolver cache or external DNS is used.
          const unsigned char query[] = {0x12,0x34,1,0,0,1,0,0,0,0,0,0,4,'n','o','d','e',7,'i','n','v','a','l','i','d',0,0,1,0,1};
          ssize_t sent = sendto(fd, query, sizeof(query), 0, (struct sockaddr *)&address, sizeof(address));
          result = sent == (ssize_t)sizeof(query) ? 0 : -1;
        } else result = connect(fd, (struct sockaddr *)&address, sizeof(address));
      }
      int error = errno; close(fd); return outcome(result == 0, error, allow, operation);
    }
    int main(int argc, char **argv) {
      if (argc == 2 && strcmp(argv[1], "child") == 0) return 0;
      if (argc != 4) return 2;
      int allow = strcmp(argv[1], "allow") == 0;
      const char *operation = argv[2], *target = argv[3];
      printf("attempt:%s\n", operation); fflush(stdout);
      if (!strcmp(operation, "tcp") || !strcmp(operation, "dns") || !strcmp(operation, "unix"))
        return network(operation, target, allow);
      if (!strcmp(operation, "metadata")) {
        struct stat value;
        int result = stat(target, &value), error = errno;
        return outcome(result == 0, error, allow, operation);
      }
      if (!strcmp(operation, "read") || !strcmp(operation, "write")) {
        int writing = !strcmp(operation, "write");
        int fd = open(target, writing ? O_WRONLY|O_CREAT|O_EXCL : O_RDONLY, 0600);
        int error = errno;
        if (fd >= 0) {
          char bytes[8];
          int valid = writing ? write(fd, "ok", 2) == 2 : read(fd, bytes, sizeof(bytes)) > 0;
          close(fd); if (!valid) return 3;
        }
        return outcome(fd >= 0, error, allow, operation);
      }
      if (!strcmp(operation, "map")) {
        int error = 0, mapped = map_image(target, &error);
        if (mapped < 0) return 4;
        return outcome(mapped, error, allow, operation);
      }
      if (!strcmp(operation, "images")) {
        FILE *list = fopen(target, "r");
        if (!list) return 4;
        char *path = NULL; size_t capacity = 0; int count = 0, error = 0;
        while (getdelim(&path, &capacity, '\0', list) > 0) {
          if (map_image(path, &error) != 1) { free(path); fclose(list); return 4; }
          count++;
        }
        free(path); fclose(list);
        return outcome(count == 96, error, allow, operation);
      }
      if (!strcmp(operation, "fork") || !strcmp(operation, "spawn")) {
        pid_t child = -1; int error = 0;
        if (!strcmp(operation, "fork")) {
          child = fork(); error = errno;
          if (child == 0) _exit(0);
        } else {
          char *const childArgs[] = {(char *)target, "child", NULL};
          char *const shellArgs[] = {(char *)target, "-c", "exit 0", NULL};
          char *const environment[] = {NULL};
          error = posix_spawn(&child, target, NULL, NULL,
            !strcmp(target, "/bin/sh") ? shellArgs : childArgs, environment);
          if (error) child = -1;
        }
        if (child > 0) {
          int status = 0;
          if (waitpid(child, &status, 0) != child || !WIFEXITED(status) || WEXITSTATUS(status) != 0) return 7;
        }
        return outcome(child > 0, error, allow, operation);
      }
      if (!strcmp(operation, "exec")) {
        // /usr/bin/true emits nothing. Only its successful replacement can
        // leave the control with both this marker and exit status zero.
        if (allow) { puts("allowed:exec"); fflush(stdout); }
        char *const args[] = {(char *)target, NULL}; char *const environment[] = {NULL};
        execve(target, args, environment);
        if (allow) return 8;
        return outcome(0, errno, 0, operation);
      }
      return 9;
    }
    """#
}

private final class NodeSandboxSocket {
    private var fd: Int32 = -1
    private let datagram: Bool
    private(set) var port: UInt16 = 0

    init(type: Int32 = SOCK_STREAM, unixPath: String? = nil) throws {
        datagram = type == SOCK_DGRAM
        fd = socket(unixPath == nil ? AF_INET : AF_UNIX, type, 0)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        let bound: Int32
        if let unixPath {
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            let bytes = Array(unixPath.utf8) + [0]
            guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { close(); throw CocoaError(.fileReadUnknown) }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
        } else {
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let named = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
            }
            guard named == 0 else { close(); throw CocoaError(.fileReadUnknown) }
            port = UInt16(bigEndian: address.sin_port)
        }
        guard bound == 0, (datagram || listen(fd, 4) == 0), fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            close(); throw CocoaError(.fileReadUnknown)
        }
    }
    func receiveOne() -> Bool {
        if datagram {
            var bytes = [UInt8](repeating: 0, count: 512)
            let count = bytes.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            return count == 30 && Array(bytes.prefix(2)) == [0x12, 0x34]
        }
        let connection = accept(fd, nil, nil)
        guard connection >= 0 else { return false }
        Darwin.close(connection); return true
    }
    func close() { if fd >= 0 { Darwin.close(fd); fd = -1 } }
    deinit { close() }
}

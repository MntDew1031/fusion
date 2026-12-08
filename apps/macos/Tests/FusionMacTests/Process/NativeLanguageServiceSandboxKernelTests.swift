import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeLanguageServiceSandboxKernelTests: XCTestCase {
    func testSharedPolicyAllowsCacheAndDeniesProjectWritesNetworkAndChildren() async throws {
        // Reuse only the finite owned-process fixture, not its Git policy.
        let f = try GitSandboxFixture(); defer { f.removeIfSettled() }
        let toolchain = try NativeLanguageServiceToolchain.inspect(
            developerDirectory: URL(fileURLWithPath: "/Library/Developer/CommandLineTools"))
        let source = f.root.appendingPathComponent("probe.c"), binary = f.root.appendingPathComponent("probe")
        try Data(Self.probe.utf8).write(to: source)
        let compile = try await f.run(toolchain.developerDirectory.appendingPathComponent("usr/bin/clang"),
            ["-isysroot", toolchain.sdkDirectory.path, source.path, "-o", binary.path], timeout: .seconds(30))
        XCTAssertTrue(f.isComplete(compile), String(decoding: compile.stderr, as: UTF8.self))
        let librarySource = f.root.appendingPathComponent("library.c"), library = f.root.appendingPathComponent("fixture.dylib")
        try Data("int fixture_value(void) { return 7; }\n".utf8).write(to: librarySource)
        let compileLibrary = try await f.run(toolchain.developerDirectory.appendingPathComponent("usr/bin/clang"),
            ["-isysroot", toolchain.sdkDirectory.path, "-dynamiclib", librarySource.path, "-o", library.path], timeout: .seconds(30))
        XCTAssertTrue(f.isComplete(compileLibrary), String(decoding: compileLibrary.stderr, as: UTF8.self))
        for directory in [f.repo, f.home] {
            try FileManager.default.copyItem(at: library, to: directory.appendingPathComponent("fixture.dylib"))
        }
        let projectFD = open(f.repo.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        let cacheFD = open(f.home.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        defer { Darwin.close(projectFD); Darwin.close(cacheFD) }
        let description = try NativeLanguageServiceSandbox.prepare(toolchain: toolchain, helper: binary,
            project: f.repo, projectDescriptor: projectFD, cache: f.home, cacheDescriptor: cacheFD)
        let listener = try LanguageSandboxLoopbackListener(); defer { listener.close() }
        var environment = description.environment
        environment["FUSION_TEST_PORT"] = String(listener.port)
        environment["FUSION_TEST_OUTSIDE"] = f.root.appendingPathComponent("outside").path
        let unlisted = toolchain.libraryDirectory.appendingPathComponent("libclang.dylib").resolvingSymlinksInPath()
        XCTAssertTrue(FileManager.default.fileExists(atPath: unlisted.path))
        XCTAssertFalse(toolchain.executableLibraries.contains(unlisted))
        environment["FUSION_TEST_UNLISTED"] = unlisted.path
        let readSource = f.repo.appendingPathComponent("input")
        try Data("readable".utf8).write(to: readSource)
        let control = try await f.run(binary, ["control", toolchain.library.path, f.repo.path,
            toolchain.sdkDirectory.path, toolchain.resourceDirectory.path, f.home.path], environment: environment)
        try XCTUnwrap(f.isComplete(control) ? true : nil, "exit=\(String(describing: control.exitCode)) stdout=\(String(decoding: control.stdout, as: UTF8.self)) stderr=\(String(decoding: control.stderr, as: UTF8.self))")
        XCTAssertEqual(control.stdout, Data("control-ok\n".utf8))
        XCTAssertTrue(listener.acceptOne())
        for path in [f.repo.appendingPathComponent("write"), f.root.appendingPathComponent("outside"), f.home.appendingPathComponent("write")] {
            XCTAssertEqual(try Data(contentsOf: path), Data("ok".utf8))
            try FileManager.default.removeItem(at: path)
        }
        // Same executable and fixed helper argv under the exact shared profile.
        let capture = try await f.run(description.executable, description.arguments(), environment: environment)
        XCTAssertTrue(f.isComplete(capture), "exit=\(String(describing: capture.exitCode)) stdout=\(String(decoding: capture.stdout, as: UTF8.self)) stderr=\(String(decoding: capture.stderr, as: UTF8.self))")
        XCTAssertEqual(capture.stdout, Data("read=allowed cache=allowed project-write=denied outside-write=denied network=denied fork=denied exec=denied project-map=denied cache-map=denied\n".utf8))
        XCTAssertFalse(listener.acceptOne())
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.repo.appendingPathComponent("write").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("outside").path))
        XCTAssertEqual(try Data(contentsOf: f.home.appendingPathComponent("write")), Data("ok".utf8))
        XCTAssertEqual(try Data(contentsOf: readSource), Data("readable".utf8))
    }

    private static let probe = #"""
    #include <sys/socket.h>
    #include <dlfcn.h>
    #include <sys/wait.h>
    #include <arpa/inet.h>
    #include <stdlib.h>
    #include <unistd.h>
    #include <fcntl.h>
    #include <errno.h>
    #include <stdio.h>
    #include <string.h>
    static int write_file(const char *path) {
      int fd = open(path, O_WRONLY|O_CREAT|O_EXCL, 0600);
      if (fd < 0) return errno == EPERM ? 0 : -1;
      int ok = write(fd, "ok", 2) == 2; close(fd); return ok ? 1 : -1;
    }
    static int load_library(const char *path) {
      void *library = dlopen(path, RTLD_NOW|RTLD_LOCAL);
      if (!library) return 0;
      int (*value)(void) = (int (*)(void))dlsym(library, "fixture_value");
      int valid = value && value() == 7;
      dlclose(library); return valid ? 1 : -1;
    }
    int main(int argc, char **argv) {
      if (argc != 7 || !getenv("FUSION_TEST_PORT") || !getenv("FUSION_TEST_OUTSIDE") || !getenv("FUSION_TEST_UNLISTED")) return 2;
      int control = strcmp(argv[1], "control") == 0;
      char input[4096], project[4096], cache[4096], bytes[8] = {0};
      snprintf(input, sizeof(input), "%s/input", argv[3]);
      snprintf(project, sizeof(project), "%s/write", argv[3]);
      snprintf(cache, sizeof(cache), "%s/write", argv[6]);
      int fd = open(input, O_RDONLY); if (fd < 0 || read(fd, bytes, 8) != 8 || memcmp(bytes, "readable", 8)) return 3;
      close(fd);
      // The unlisted image is inside the readable vendor library tree. Its
      // executable mapping alone must be denied by the production manifest.
      int uf = open(getenv("FUSION_TEST_UNLISTED"), O_RDONLY);
      if (uf < 0) return 11;
      char header[4]; if (read(uf, header, 4) != 4) return 11;
      close(uf);
      // Let dyld select and register the signed native slice. Mapping offset
      // zero would test the universal container header, not executable code.
      void *unlisted = dlopen(getenv("FUSION_TEST_UNLISTED"), RTLD_NOW|RTLD_LOCAL);
      if (control) {
        if (!unlisted) { fprintf(stderr, "unlisted control load: %s\n", dlerror()); return 12; }
        dlclose(unlisted);
      } else {
        if (unlisted) { dlclose(unlisted); return 12; }
        const char *failure = dlerror();
        if (!failure || !strstr(failure, "sandbox")) {
          fprintf(stderr, "unlisted load failed without sandbox evidence: %s\n", failure ? failure : "no error");
          return 12;
        }
      }
      if (write_file(cache) != 1 || write_file(project) != control || write_file(getenv("FUSION_TEST_OUTSIDE")) != control) return 4;
      char projectMap[4096], cacheMap[4096];
      snprintf(projectMap, sizeof(projectMap), "%s/fixture.dylib", argv[3]);
      snprintf(cacheMap, sizeof(cacheMap), "%s/fixture.dylib", argv[6]);
      int pm = load_library(projectMap), cm = load_library(cacheMap);
      if (pm != control || cm != control) { printf("unexpected maps project=%d cache=%d\n", pm, cm); return 10; }
      int s = socket(AF_INET, SOCK_STREAM, 0); if (s < 0) return 5;
      struct sockaddr_in peer = {0}; peer.sin_family = AF_INET;
      peer.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
      peer.sin_port = htons((unsigned short)atoi(getenv("FUSION_TEST_PORT")));
      int connected = connect(s, (struct sockaddr *)&peer, sizeof(peer)), ce = errno; close(s);
      if (control ? connected != 0 : (connected != -1 || ce != EPERM)) return 6;
      pid_t child = fork(); int fe = errno;
      if (child == 0) {
        char *const args[] = {"/usr/bin/true", NULL}; char *const env[] = {NULL};
        execve(args[0], args, env); _exit(9);
      }
      if (control) {
        int status = 0;
        if (child <= 0 || waitpid(child, &status, 0) != child || !WIFEXITED(status) || WEXITSTATUS(status) != 0) return 7;
        puts("control-ok"); return 0;
      }
      if (child > 0) { int status; waitpid(child, &status, 0); return 8; }
      if (child != -1 || fe != EPERM) return 8;
      char *const args[] = {"/usr/bin/true", NULL}; char *const env[] = {NULL};
      int executed = execve(args[0], args, env), ee = errno;
      if (executed != -1 || ee != EPERM) return 9;
      puts("read=allowed cache=allowed project-write=denied outside-write=denied network=denied fork=denied exec=denied project-map=denied cache-map=denied");
      return 0;
    }
    """#
}

private final class LanguageSandboxLoopbackListener {
    private var fd: Int32
    let port: UInt16
    init() throws {
        let listeningFD = socket(AF_INET, SOCK_STREAM, 0)
        fd = listeningFD
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listeningFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0, listen(fd, 4) == 0 else { Darwin.close(fd); throw CocoaError(.fileReadUnknown) }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listeningFD, $0, &size) }
        }
        guard named == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { Darwin.close(fd); throw CocoaError(.fileReadUnknown) }
        port = UInt16(bigEndian: address.sin_port)
    }
    func acceptOne() -> Bool {
        let connection = accept(fd, nil, nil)
        guard connection >= 0 else { return false }
        Darwin.close(connection); return true
    }
    func close() { if fd >= 0 { Darwin.close(fd); fd = -1 } }
    deinit { close() }
}

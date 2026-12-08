import Darwin

private func fail(_ message: String, status: Int32) -> Never {
    fputs("Atomic publication failed: \(message)\n", stderr)
    exit(status)
}

private func systemFailure(_ operation: String, status: Int32 = 74) -> Never {
    let errorNumber = errno
    fail("\(operation): \(String(cString: strerror(errorNumber)))", status: status)
}

private struct PublicationPath {
    let parent: Int32
    let name: String
    let path: String
}

private func openEntry(_ path: String) -> PublicationPath {
    let components = path.split(separator: "/")
    guard path.hasPrefix("/"), !path.contains("\n"), !path.contains("\r"),
          let name = components.last, !components.contains(".."), !components.contains(".")
    else { fail("publication requires an absolute, single-line path", status: 65) }
    let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    var parent = open("/", flags)
    guard parent >= 0 else { systemFailure("cannot open publication root") }
    for component in components.dropLast() {
        let child = openat(parent, String(component), flags)
        guard child >= 0 else { systemFailure("cannot open a real publication parent") }
        close(parent)
        parent = child
    }
    return PublicationPath(parent: parent, name: String(name), path: path)
}

private func pathStat(_ entry: PublicationPath) -> stat {
    var info = stat()
    guard fstatat(entry.parent, entry.name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
        systemFailure("cannot inspect \(entry.path)")
    }
    return info
}

private func isDirectory(_ info: stat) -> Bool {
    (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
}

private func identity(_ info: stat) -> String {
    "\(UInt64(info.st_dev)):\(UInt64(info.st_ino))"
}

private func requireDirectory(_ entry: PublicationPath) -> stat {
    let info = pathStat(entry)
    guard isDirectory(info) else {
        fail("path is not a real directory: \(entry.path)", status: 65)
    }
    return info
}

private func renameExclusive(source: PublicationPath, destination: PublicationPath) {
    let result = renameatx_np(source.parent, source.name, destination.parent, destination.name, UInt32(RENAME_EXCL))
    guard result == 0 else {
        systemFailure(
            "exclusive rename from \(source.path) to \(destination.path)",
            status: errno == EEXIST ? 73 : 74
        )
    }
}

private func renameSwap(source: PublicationPath, destination: PublicationPath) -> Bool {
    renameatx_np(source.parent, source.name, destination.parent, destination.name, UInt32(RENAME_SWAP)) == 0
}

private func swapExact(source: PublicationPath, destination: PublicationPath, expectedDestination: String, expectedSource: String?) {
    let sourceBefore = requireDirectory(source)
    let destinationBefore = requireDirectory(destination)
    if let expectedSource, identity(sourceBefore) != expectedSource {
        fail("source changed after validation", status: 73)
    }
    guard identity(destinationBefore) == expectedDestination else {
        fail("destination changed after validation", status: 73)
    }

    guard renameSwap(source: source, destination: destination) else {
        systemFailure("swap from \(source.path) to \(destination.path)")
    }

    let sourceAfter = pathStat(source)
    let destinationAfter = pathStat(destination)
    let swapMatches = identity(sourceAfter) == expectedDestination
        && identity(destinationAfter) == identity(sourceBefore)
        && isDirectory(sourceAfter)
        && isDirectory(destinationAfter)
    guard swapMatches else {
        // An unexpected directory identity no longer authorizes mutation.
        // The caller can restore the previous app if it proves the exact pair.
        fail("a path changed during the atomic swap; retained entries require inspection", status: 73)
    }
}

guard CommandLine.arguments.count >= 3 else {
    fail("usage: atomic_publication <identity|rename-excl|rename-swap-exact> ...", status: 64)
}

switch CommandLine.arguments[1] {
case "identity":
    guard CommandLine.arguments.count == 3 else {
        fail("identity requires one path", status: 64)
    }
    let entry = openEntry(CommandLine.arguments[2])
    defer { close(entry.parent) }
    print(identity(requireDirectory(entry)))
case "rename-excl":
    guard CommandLine.arguments.count == 4 else {
        fail("rename-excl requires source and destination", status: 64)
    }
    let source = openEntry(CommandLine.arguments[2])
    let destination = openEntry(CommandLine.arguments[3])
    defer { close(source.parent); close(destination.parent) }
    _ = requireDirectory(source)
    renameExclusive(source: source, destination: destination)
case "rename-swap-exact":
    guard (5...6).contains(CommandLine.arguments.count) else {
        fail("rename-swap-exact requires source, destination, expected destination identity, and optional expected source identity", status: 64)
    }
    let source = openEntry(CommandLine.arguments[2])
    let destination = openEntry(CommandLine.arguments[3])
    defer { close(source.parent); close(destination.parent) }
    swapExact(
        source: source,
        destination: destination,
        expectedDestination: CommandLine.arguments[4],
        expectedSource: CommandLine.arguments.count == 6 ? CommandLine.arguments[5] : nil
    )
default:
    fail("unknown operation: \(CommandLine.arguments[1])", status: 64)
}

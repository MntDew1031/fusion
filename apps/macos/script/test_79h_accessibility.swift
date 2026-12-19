#!/usr/bin/env swift
// External AX regression probe for issue #1. Run only against a freshly built,
// isolated, ad-hoc `--fake-model --render328` QA app. This process never starts
// an app, grants Accessibility permission, reads account data, or sends a model request.
//
// Invocation after the QA app has been launched by the approved desktop owner:
// swift apps/macos/script/test_79h_accessibility.swift --app /absolute/path/FusionQAProfile-UUID/Fusion\ Chat\ QA.app --pid PID [--scenario long-code-block|wide-table|reasoning|invalid-structured-call]
// The caller must arrange Accessibility trust for its terminal beforehand.
// Output contains counts and status codes only; AX text is never logged.

import AppKit
import ApplicationServices
import Darwin
import Foundation

private enum ProbeError: Error, CustomStringConvertible {
    case failed(String)
    case treeChanged

    var description: String {
        switch self {
        case .failed(let reason): reason
        case .treeChanged: "an AX node was replaced during traversal"
        }
    }
}

private func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw ProbeError.failed(message) }
}

private var scriptName = "long-code-block"
private var prompt: String { "QA328 " + scriptName }
private let scenarios: Set<String> = ["long-code-block", "wide-table", "reasoning", "invalid-structured-call"]
private var transcriptMarker: String {
    switch scriptName {
    case "wide-table": "Alpha selectable text"
    case "reasoning": "The answer is 42"
    case "invalid-structured-call": "The provider emitted a structured call"
    default: "synthetic QA line"
    }
}
private let clock = ProcessInfo.processInfo

private func progress(_ message: String) {
    fputs(message + "\n", stderr)
}

private func physical(_ path: String) throws -> String {
    guard let pointer = realpath(path, nil) else { throw ProbeError.failed("path is absent or resolves through an invalid link") }
    defer { free(pointer) }
    return String(cString: pointer)
}

private func readOnlyPlist(_ url: URL) throws -> [String: String] {
    let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    try require(descriptor >= 0, "QA metadata is not a regular direct file")
    defer { close(descriptor) }
    var info = stat()
    try require(fstat(descriptor, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid()
        && info.st_nlink == 1 && info.st_size > 0 && info.st_size <= 8192, "QA metadata identity failed")
    let data = try Data(contentsOf: url)
    guard let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String] else {
        throw ProbeError.failed("QA metadata format failed")
    }
    return values
}

private func signature(_ app: URL, bundleID: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    process.arguments = ["-d", "--verbose=4", app.path]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let bytes = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    // Never print signing output: only check the exact QA identifier and ad-hoc mode.
    let description = String(data: bytes, encoding: .utf8) ?? ""
    try require(process.terminationStatus == 0 && description.split(separator: "\n").contains("Identifier=\(bundleID)")
        && description.split(separator: "\n").contains("Signature=adhoc"), "QA ad-hoc signing identity failed")
}

private func identity(app: URL, pid: pid_t) throws -> URL {
    try require(app.path.hasPrefix("/") && app.lastPathComponent == "Fusion Chat QA.app", "expected absolute QA app path")
    try require(physical(app.path) == app.path, "QA app path must be physical")
    let parent = app.deletingLastPathComponent()
    let prefix = "FusionQAProfile-"
    try require(parent.lastPathComponent.hasPrefix(prefix), "QA parent name failed")
    let candidate = String(parent.lastPathComponent.dropFirst(prefix.count))
    try require(UUID(uuidString: candidate)?.uuidString == candidate, "QA candidate ID failed")
    let root = parent.appendingPathComponent("data", isDirectory: true)
    try require(physical(root.path) == root.path, "QA data root path failed")
    var parentStat = stat(), rootStat = stat()
    try require(lstat(parent.path, &parentStat) == 0 && lstat(root.path, &rootStat) == 0
        && parentStat.st_uid == getuid() && rootStat.st_uid == getuid()
        && parentStat.st_mode & S_IFMT == S_IFDIR && rootStat.st_mode & S_IFMT == S_IFDIR
        && parentStat.st_mode & 0o7777 == 0o700 && rootStat.st_mode & 0o7777 == 0o700,
        "QA private directory ownership or mode failed")
    let metadata = try readOnlyPlist(app.appendingPathComponent("Contents/Resources/QAProfile.plist"))
    try require(Set(metadata.keys) == ["candidateID", "appRootPath", "endpoint"]
        && metadata["candidateID"] == candidate && metadata["appRootPath"] == root.path
        && metadata["endpoint"] == "http://127.0.0.1:1/v1", "QA metadata differs from inert fixture")
    let bundleID = "com.obsidian-raven.fusion.mac.qa." + candidate.lowercased()
    guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
          info["CFBundleIdentifier"] as? String == bundleID,
          let executable = info["CFBundleExecutable"] as? String else {
        throw ProbeError.failed("QA bundle identity failed")
    }
    try signature(app, bundleID: bundleID)
    try require(pid > 1 && pid != getpid() && kill(pid, 0) == 0, "target PID is not live")
    var pathBuffer = [CChar](repeating: 0, count: 4096)
    let count = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
    try require(count > 0, "target executable path unavailable")
    let actual = String(cString: pathBuffer)
    let expected = app.appendingPathComponent("Contents/MacOS/\(executable)").path
    try require(physical(actual) == physical(expected), "PID does not belong to exact QA executable")
    return root
}

private struct Snapshot {
    let nodes: Int
    let editor: AXUIElement?
    let send: AXUIElement?
    let stop: AXUIElement?
    let retry: AXUIElement?
    let transcript: [AXUIElement]
    let failedTerminal: Bool
}

private func attribute(_ element: AXUIElement, _ name: CFString) -> (AXError, CFTypeRef?) {
    var value: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(element, name, &value)
    return (result, value)
}

private func snapshot(pid: pid_t, deadline: TimeInterval) throws -> Snapshot {
    try require(clock.systemUptime < deadline, "AX phase deadline expired")
    let application = AXUIElementCreateApplication(pid)
    _ = AXUIElementSetMessagingTimeout(application, 0.15)
    let (windowStatus, windowValue) = attribute(application, kAXWindowsAttribute as CFString)
    try require(windowStatus == .success, "AXWindows failed: \(windowStatus.rawValue)")
    guard let windows = windowValue as? [AXUIElement] else {
        throw ProbeError.failed("QA process has no AX windows")
    }
    try require(windows.count == 1, "expected exactly one window in the verified QA PID")
    let window = windows[0]
    var queue: [(AXUIElement, Int)] = [(window, 0)]
    var cursor = 0
    var editors: [AXUIElement] = [], sends: [AXUIElement] = [], stops: [AXUIElement] = [], retries: [AXUIElement] = []
    var transcript: [AXUIElement] = []
    var failedTerminal = false
    while cursor < queue.count {
        try require(cursor < 2048 && clock.systemUptime < deadline, "AX window traversal bound reached")
        let (node, depth) = queue[cursor]
        cursor += 1
        try require(depth <= 24, "AX window depth bound reached")
        _ = AXUIElementSetMessagingTimeout(node, 0.15)
        let (roleStatus, roleValue) = attribute(node, kAXRoleAttribute as CFString)
        let (titleStatus, titleValue) = attribute(node, kAXTitleAttribute as CFString)
        let (labelStatus, labelValue) = attribute(node, kAXDescriptionAttribute as CFString)
        let (idStatus, idValue) = attribute(node, kAXIdentifierAttribute as CFString)
        let (valueStatus, valueValue) = attribute(node, kAXValueAttribute as CFString)
        // Every sampled node is actually queried. Reacquire the current tree if
        // SwiftUI replaces a node during the walk.
        for status in [roleStatus, titleStatus, labelStatus, idStatus, valueStatus] {
            if status == .invalidUIElement { throw ProbeError.treeChanged }
            try require(status != .cannotComplete && status != .apiDisabled,
                "AX node read failed: \(status.rawValue)")
        }
        let role = roleValue as? String
        let title = titleValue as? String
        let label = labelValue as? String
        let identifier = idValue as? String
        let value = valueValue as? String
        if role == "AXTextArea" && label == "Message to the agent" { editors.append(node) }
        if role == "AXButton" && identifier == "chat.composer.primaryAction" && label == "Send" { sends.append(node) }
        if role == "AXButton" && identifier == "chat.composer.primaryAction" && label == "Stop" { stops.append(node) }
        if role == "AXButton" && (title == "Retry" || label == "Retry") { retries.append(node) }
        if (role == "AXStaticText" || role == "AXTextArea"), transcript.count < 8,
           [title, label, value].contains(where: { $0?.contains(transcriptMarker) == true }) {
            transcript.append(node)
        }
        if label == "Failed unfinished response" || label == "Failed response. Retry available."
            || identifier == "chat.terminal.answerDetails" || identifier == "chat.answerDetails" {
            failedTerminal = true
        }
        let (childrenStatus, childrenValue) = attribute(node, kAXChildrenAttribute as CFString)
        if childrenStatus == .invalidUIElement { throw ProbeError.treeChanged }
        try require(childrenStatus != .cannotComplete && childrenStatus != .apiDisabled,
            "AXChildren failed: \(childrenStatus.rawValue)")
        if childrenStatus == .success, let children = childrenValue as? [AXUIElement] {
            try require(queue.count + children.count <= 2048, "AX window node bound reached")
            queue.append(contentsOf: children.map { ($0, depth + 1) })
        }
    }
    return Snapshot(nodes: cursor, editor: editors.count == 1 ? editors[0] : nil,
        send: sends.count == 1 ? sends[0] : nil, stop: stops.count == 1 ? stops[0] : nil,
        retry: retries.count == 1 ? retries[0] : nil, transcript: transcript, failedTerminal: failedTerminal)
}

// Retain a bounded set of elements from the actual previous answer. A view
// replacement may invalidate a retained AXUIElement. Count this separately
// from a current-tree walk that must reacquire a replacement element.
private func rereadPrevious(_ elements: [AXUIElement]) throws -> (Int, Int) {
    var reads = 0, invalidated = 0
    for element in elements.prefix(8) {
        _ = AXUIElementSetMessagingTimeout(element, 0.15)
        for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            let (status, _) = attribute(element, key as CFString)
            reads += 1
            if status == .invalidUIElement { invalidated += 1; break }
            try require(status != .cannotComplete && status != .apiDisabled,
                "retained transcript AX read failed: \(status.rawValue)")
        }
    }
    return (reads, invalidated)
}

private func waitFor(_ description: String, pid: pid_t, deadline: TimeInterval,
                     predicate: (Snapshot) -> Bool) throws -> Snapshot {
    var lastReadFailure: String?
    while clock.systemUptime < deadline {
        try require(kill(pid, 0) == 0, "QA process exited during \(description)")
        do {
            let state = try snapshot(pid: pid, deadline: deadline)
            lastReadFailure = nil
            if predicate(state) { return state }
        } catch {
            lastReadFailure = String(describing: error)
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
    let diagnostic = lastReadFailure.map { " (\($0))" } ?? ""
    throw ProbeError.failed("timed out waiting for \(description)\(diagnostic)")
}

private func enabled(_ element: AXUIElement) -> Bool {
    let (status, value) = attribute(element, kAXEnabledAttribute as CFString)
    return status == .success && (value as? NSNumber)?.boolValue == true
}

private func requests(in root: URL) throws -> [URL] {
    guard FileManager.default.fileExists(atPath: root.path) else { return [] }
    let children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    return try children.filter { child in
        guard UUID(uuidString: child.lastPathComponent) != nil else { return false }
        let script = child.appendingPathComponent("script.txt")
        guard FileManager.default.fileExists(atPath: script.path) else { return false }
        return try String(contentsOf: script, encoding: .utf8) == scriptName
    }
}

private func waitForRequest(_ root: URL, excluding previous: Set<String>, pid: pid_t,
                            deadline: TimeInterval) throws -> (URL, Int)? {
    var transitionReads = 0
    while clock.systemUptime < deadline {
        try require(kill(pid, 0) == 0, "QA process exited during request transition")
        if (try? snapshot(pid: pid, deadline: deadline)) != nil { transitionReads += 1 }
        let found = try requests(in: root).filter { !previous.contains($0.lastPathComponent) }
        try require(found.count <= 1, "more than one QA request appeared")
        if let request = found.first { return (request, transitionReads) }
        Thread.sleep(forTimeInterval: 0.1)
    }
    return nil
}

private func sampleGates(_ request: URL, pid: pid_t, deadline: TimeInterval,
                         previous: [AXUIElement] = []) throws -> (Int, Int, Int, Int, Int) {
    var reads = 0, nodes = 0, retainedReads = 0, invalidated = 0, reacquired = 0
    for stage in 1...2 {
        let waiting = request.appendingPathComponent("stage-\(stage).waiting")
        while !FileManager.default.fileExists(atPath: waiting.path) && clock.systemUptime < deadline {
            try require(kill(pid, 0) == 0, "QA process exited before stage \(stage)")
            Thread.sleep(forTimeInterval: 0.05)
        }
        try require(FileManager.default.fileExists(atPath: waiting.path), "synthetic stage \(stage) missing")
        var stageReads = 0, replacements = 0
        while stageReads < 12 {
            try require(kill(pid, 0) == 0, "QA process exited during AX streaming read")
            let state: Snapshot
            do {
                state = try snapshot(pid: pid, deadline: deadline)
            } catch ProbeError.treeChanged {
                replacements += 1
                reacquired += 1
                try require(replacements <= 12, "streaming AX tree could not be reacquired")
                continue
            }
            try require(state.stop != nil, "synthetic stream was not active during AX read")
            let old = try rereadPrevious(previous)
            retainedReads += old.0
            invalidated += old.1
            reads += 1
            stageReads += 1
            nodes += state.nodes
            try require(kill(pid, 0) == 0, "QA process exited during AX streaming read")
            Thread.sleep(forTimeInterval: 0.025)
        }
        let release = request.appendingPathComponent("stage-\(stage).release")
        try Data().write(to: release, options: .withoutOverwriting)
    }
    return (reads, nodes, retainedReads, invalidated, reacquired)
}

private func activate(_ target: NSRunningApplication) throws {
    let deadline = clock.systemUptime + 8
    repeat {
        _ = target.activate(options: [.activateAllWindows])
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.35))
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier || target.isActive {
            return
        }
    } while clock.systemUptime < deadline
    throw ProbeError.failed("The verified QA app did not become active")
}

private func run() throws {
    let arguments = Array(CommandLine.arguments.dropFirst())
    try require((arguments.count == 4 || arguments.count == 6) && arguments[0] == "--app"
        && arguments[2] == "--pid", "usage: --app ABSOLUTE_QA_APP --pid PID [--scenario NAME]")
    if arguments.count == 6 {
        try require(arguments[4] == "--scenario" && scenarios.contains(arguments[5]), "unsupported QA scenario")
        scriptName = arguments[5]
    }
    try require(arguments[1].hasPrefix("/"), "QA app argument must be absolute")
    guard let pid = Int32(arguments[3]) else { throw ProbeError.failed("PID must be decimal") }
    let app = URL(fileURLWithPath: arguments[1], isDirectory: true)
    let root = try identity(app: app, pid: pid)
    try require(AXIsProcessTrusted(), "AX client is not trusted; no permission prompt was requested")
    guard let target = NSRunningApplication(processIdentifier: pid),
          target.bundleURL?.resolvingSymlinksInPath() == app else {
        throw ProbeError.failed("QA application was not registered with AppKit")
    }
    let fixture = root.appendingPathComponent("render328", isDirectory: true)
    try require(try requests(in: fixture).isEmpty, "QA render fixture must be fresh")
    let deadline = clock.systemUptime + 120
    let initial = try waitFor("composer", pid: pid, deadline: deadline) { $0.editor != nil && $0.send != nil }
    try activate(target)
    guard let editor = initial.editor else { throw ProbeError.failed("composer editor missing") }
    if let window = attribute(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString).1 as? [AXUIElement],
       let workspace = window.first {
        _ = AXUIElementPerformAction(workspace, kAXRaiseAction as CFString)
    }
    _ = AXUIElementSetAttributeValue(editor, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    try require(AXUIElementSetAttributeValue(editor, kAXValueAttribute as CFString, prompt as CFString) == .success,
        "AX composer value set failed")
    let ready = try waitFor("enabled Send", pid: pid, deadline: deadline) { $0.send.map(enabled) == true }
    guard let send = ready.send else { throw ProbeError.failed("AX Send missing") }
    try require(AXUIElementPerformAction(send, kAXPressAction as CFString) == .success, "AX Send failed")
    progress("AX Send invoked")
    var initialRequest = try waitForRequest(fixture, excluding: [], pid: pid, deadline: clock.systemUptime + 3)
    if initialRequest == nil {
        try activate(target)
        let unchanged = try snapshot(pid: pid, deadline: deadline)
        if let currentSend = unchanged.send, enabled(currentSend), let currentEditor = unchanged.editor,
           attribute(currentEditor, kAXValueAttribute as CFString).1 as? String == prompt {
            try require(AXUIElementPerformAction(currentSend, kAXPressAction as CFString) == .success, "AX Send retry failed")
            progress("AX Send invoked again with the unchanged fixture draft")
        }
        initialRequest = try waitForRequest(fixture, excluding: [], pid: pid, deadline: deadline)
    }
    guard let (first, _) = initialRequest else { throw ProbeError.failed("synthetic request did not start") }
    progress("Synthetic stream admitted")
    let stream = try sampleGates(first, pid: pid, deadline: deadline)
    let complete = try waitFor("completed response and Retry", pid: pid, deadline: deadline) {
        $0.retry.map(enabled) == true && $0.send != nil && $0.stop == nil
            && (scriptName != "invalid-structured-call" || $0.failedTerminal)
    }
    try require(!complete.transcript.isEmpty, "no rendered synthetic transcript AX node was found")
    try activate(target)
    try require(AXUIElementPerformAction(complete.retry!, kAXPressAction as CFString) == .success, "AX Retry failed")
    progress("AX Retry invoked")
    guard let (second, transitionReads) = try waitForRequest(
        fixture, excluding: [first.lastPathComponent], pid: pid, deadline: deadline
    ) else { throw ProbeError.failed("synthetic Retry request did not start") }
    let retried = try sampleGates(second, pid: pid, deadline: deadline, previous: complete.transcript)
    _ = try waitFor("completed Retry", pid: pid, deadline: deadline) {
        $0.retry.map(enabled) == true && $0.send != nil && $0.stop == nil
            && (scriptName != "invalid-structured-call" || $0.failedTerminal)
    }
    let final = try snapshot(pid: pid, deadline: deadline)
    try require(kill(pid, 0) == 0 && final.nodes > 0, "QA process or window did not survive")
    print("PASS: scenario=\(scriptName); stream AX reads=\(stream.0) nodes=\(stream.1); Retry transition AX reads=\(transitionReads); Retry AX reads=\(retried.0) nodes=\(retried.1); retained reads=\(retried.2) invalidated=\(retried.3); fresh AX walks reacquired=\(stream.4 + retried.4); Retry finished; QA PID and window survived")
}

do { try run() }
catch { fputs("FAIL: \(error)\n", stderr); exit(1) }

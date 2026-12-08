import AppKit
import CoreGraphics
import Foundation

struct ProcessFacts {
    let pid: pid_t
    let bundleIdentifier: String?
    let executablePath: String?
    let activationPolicy: NSApplication.ActivationPolicy
    let isActive: Bool
}

struct WindowFacts {
    let ownerPID: pid_t
    let layer: Int
    let alpha: Double
    let isOnScreen: Bool
    let frame: CGRect
}

struct ForegroundExpectation {
    static let minimumWidth: CGFloat = 480
    static let minimumHeight: CGFloat = 320

    let pid: pid_t
    let bundleIdentifier: String
    let executablePath: String
}

func foregroundFailure(
    process: ProcessFacts,
    frontmostPID: pid_t?,
    windows: [WindowFacts],
    expectation: ForegroundExpectation
) -> String? {
    guard process.pid == expectation.pid else { return "wrong process identifier" }
    guard process.bundleIdentifier == expectation.bundleIdentifier else { return "wrong bundle identifier" }
    guard process.executablePath == expectation.executablePath else { return "wrong executable path" }
    guard process.activationPolicy == .regular else { return "activation policy is not regular" }
    guard process.isActive else { return "application is not active" }
    guard frontmostPID == expectation.pid else { return "application is not frontmost" }

    let hasMeaningfulWindow = windows.contains { window in
        window.ownerPID == expectation.pid &&
            window.layer == 0 &&
            window.alpha > 0 &&
            window.isOnScreen &&
            window.frame.width >= ForegroundExpectation.minimumWidth &&
            window.frame.height >= ForegroundExpectation.minimumHeight
    }
    guard hasMeaningfulWindow else { return "no meaningful on-screen layer-zero window" }
    return nil
}

/// `NSRunningApplication` refreshes time-varying properties only when the main
/// run loop turns in a common mode. The default mode is a member of the common
/// modes; a one-shot common-mode timer keeps it live until this poll boundary.
func pumpMainRunLoop(until boundary: Date) {
    guard Date() < boundary else { return }
    let wake = Timer(fire: boundary, interval: 0, repeats: false) { _ in }
    RunLoop.main.add(wake, forMode: .common)
    defer { wake.invalidate() }
    while wake.isValid && Date() < boundary {
        _ = RunLoop.main.run(mode: .default, before: boundary)
    }
}

func runPredicateTests() -> Never {
    let expected = ForegroundExpectation(
        pid: 41,
        bundleIdentifier: "com.obsidian-raven.fusion.mac.dev",
        executablePath: "/Applications/Fusion.app/Contents/MacOS/FusionMac"
    )
    let validProcess = ProcessFacts(
        pid: 41,
        bundleIdentifier: expected.bundleIdentifier,
        executablePath: expected.executablePath,
        activationPolicy: .regular,
        isActive: true
    )
    let validWindow = WindowFacts(
        ownerPID: 41,
        layer: 0,
        alpha: 1,
        isOnScreen: true,
        frame: CGRect(x: 20, y: 20, width: 1240, height: 820)
    )

    func requireAccepted(
        _ process: ProcessFacts = validProcess,
        frontmostPID: pid_t? = 41,
        windows: [WindowFacts] = [validWindow]
    ) {
        precondition(foregroundFailure(
            process: process,
            frontmostPID: frontmostPID,
            windows: windows,
            expectation: expected
        ) == nil)
    }

    func requireRejected(
        _ expectedReason: String,
        process: ProcessFacts = validProcess,
        frontmostPID: pid_t? = 41,
        windows: [WindowFacts] = [validWindow]
    ) {
        precondition(foregroundFailure(
            process: process,
            frontmostPID: frontmostPID,
            windows: windows,
            expectation: expected
        ) == expectedReason)
    }

    requireAccepted()
    requireRejected("wrong process identifier", process: .init(
        pid: 42,
        bundleIdentifier: expected.bundleIdentifier,
        executablePath: expected.executablePath,
        activationPolicy: .regular,
        isActive: true
    ))
    requireRejected("wrong bundle identifier", process: .init(
        pid: 41,
        bundleIdentifier: "example.invalid",
        executablePath: expected.executablePath,
        activationPolicy: .regular,
        isActive: true
    ))
    requireRejected("wrong executable path", process: .init(
        pid: 41,
        bundleIdentifier: expected.bundleIdentifier,
        executablePath: "/Applications/Other.app/Contents/MacOS/FusionMac",
        activationPolicy: .regular,
        isActive: true
    ))
    requireRejected("activation policy is not regular", process: .init(
        pid: 41,
        bundleIdentifier: expected.bundleIdentifier,
        executablePath: expected.executablePath,
        activationPolicy: .accessory,
        isActive: true
    ))
    requireRejected("application is not active", process: .init(
        pid: 41,
        bundleIdentifier: expected.bundleIdentifier,
        executablePath: expected.executablePath,
        activationPolicy: .regular,
        isActive: false
    ))
    requireRejected("application is not frontmost", frontmostPID: 42)
    requireRejected("no meaningful on-screen layer-zero window", windows: [.init(
        ownerPID: 41,
        layer: 0,
        alpha: 1,
        isOnScreen: true,
        frame: CGRect(x: 0, y: 0, width: 1, height: 1)
    )])
    requireRejected("no meaningful on-screen layer-zero window", windows: [.init(
        ownerPID: 41,
        layer: 1,
        alpha: 1,
        isOnScreen: true,
        frame: validWindow.frame
    )])
    requireRejected("no meaningful on-screen layer-zero window", windows: [.init(
        ownerPID: 41,
        layer: 0,
        alpha: 0,
        isOnScreen: true,
        frame: validWindow.frame
    )])
    requireRejected("no meaningful on-screen layer-zero window", windows: [.init(
        ownerPID: 41,
        layer: 0,
        alpha: 1,
        isOnScreen: false,
        frame: validWindow.frame
    )])

    var delayedCommonModeCallbackRan = false
    let callback = Timer(fire: Date().addingTimeInterval(0.01), interval: 0, repeats: false) { _ in
        delayedCommonModeCallbackRan = true
    }
    RunLoop.main.add(callback, forMode: .common)
    pumpMainRunLoop(until: Date().addingTimeInterval(0.05))
    precondition(delayedCommonModeCallbackRan)

    print("Foreground predicate and run-loop polling tests passed.")
    exit(0)
}

if CommandLine.arguments == [CommandLine.arguments[0], "--self-test"] {
    runPredicateTests()
}

guard CommandLine.arguments.count == 4,
      let rawPID = Int32(CommandLine.arguments[1]),
      rawPID > 0 else {
    FileHandle.standardError.write(Data(
        "usage: verify_foreground_window.swift PID BUNDLE_IDENTIFIER EXECUTABLE_PATH\n".utf8
    ))
    exit(2)
}

let expectation = ForegroundExpectation(
    pid: pid_t(rawPID),
    bundleIdentifier: CommandLine.arguments[2],
    executablePath: CommandLine.arguments[3]
)
let deadline = Date().addingTimeInterval(20)
var lastFailure = "application facts were unavailable"

repeat {
    if let application = NSRunningApplication(processIdentifier: expectation.pid) {
        let process = ProcessFacts(
            pid: application.processIdentifier,
            bundleIdentifier: application.bundleIdentifier,
            executablePath: application.executableURL?.path,
            activationPolicy: application.activationPolicy,
            isActive: application.isActive
        )
        let windows = (CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] ?? []).compactMap { window -> WindowFacts? in
            guard let ownerPID = window[kCGWindowOwnerPID as String] as? NSNumber,
                  let layer = window[kCGWindowLayer as String] as? NSNumber,
                  let alpha = window[kCGWindowAlpha as String] as? NSNumber,
                  let onScreen = window[kCGWindowIsOnscreen as String] as? NSNumber,
                  let bounds = window[kCGWindowBounds as String] as? [String: NSNumber],
                  let x = bounds["X"],
                  let y = bounds["Y"],
                  let width = bounds["Width"],
                  let height = bounds["Height"] else {
                return nil
            }
            return WindowFacts(
                ownerPID: ownerPID.int32Value,
                layer: layer.intValue,
                alpha: alpha.doubleValue,
                isOnScreen: onScreen.boolValue,
                frame: CGRect(
                    x: x.doubleValue,
                    y: y.doubleValue,
                    width: width.doubleValue,
                    height: height.doubleValue
                )
            )
        }
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if let failure = foregroundFailure(
            process: process,
            frontmostPID: frontmostPID,
            windows: windows,
            expectation: expectation
        ) {
            lastFailure = failure
        } else {
            let count = windows.filter {
                $0.ownerPID == expectation.pid && $0.layer == 0 && $0.isOnScreen
            }.count
            print("Foreground identity and windows: verified (\(count) layer-zero window(s))")
            exit(0)
        }
    }
    pumpMainRunLoop(until: min(Date().addingTimeInterval(0.25), deadline))
} while Date() < deadline

FileHandle.standardError.write(Data("Foreground verification failed: \(lastFailure).\n".utf8))
exit(1)

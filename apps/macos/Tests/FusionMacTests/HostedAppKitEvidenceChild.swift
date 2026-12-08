import Foundation
import ApplicationServices
import XCTest

private let hostedAppKitChildKey = "FUSION_HOSTED_APPKIT_EVIDENCE_CHILD"
private let hostedAppKitReceiptKey = "FUSION_HOSTED_APPKIT_EVIDENCE_RECEIPT"
private let hostedAppKitAXSkipOutcome = "skipped-ax-api-disabled-untrusted"
private let hostedAppKitAXSkipProof = HostedAppKitAXSkipProof()

/// Keep the proof scoped to the exact child case, including when XCTest records
/// an assertion failure before a later environmental interruption.
private final class HostedAppKitAXSkipProof: @unchecked Sendable {
    private let lock = NSLock()
    private var cases = Set<String>()

    func record(_ test: XCTestCase) {
        lock.lock()
        defer { lock.unlock() }
        cases.insert(NSStringFromClass(type(of: test)) + "\t" + test.name)
    }

    func contains(_ test: XCTestCase) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cases.contains(NSStringFromClass(type(of: test)) + "\t" + test.name)
    }
}

private final class HostedAppKitCaseReceipt: NSObject, XCTestObservation {
    private let url: URL

    init(url: URL) { self.url = url }

    func testCaseDidFinish(_ testCase: XCTestCase) {
        let testClass = NSStringFromClass(type(of: testCase))
        let outcome = hostedAppKitChildReceiptOutcome(
            succeeded: testCase.testRun?.hasSucceeded == true,
            skipped: testCase.testRun?.hasBeenSkipped == true,
            confirmedAXUnavailable: hostedAppKitAXSkipProof.contains(testCase))
        let receipt = Data("\(outcome)\t\(testClass)\t\(testCase.name)\n".utf8)
        do {
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            _ = try file.seekToEnd()
            try file.write(contentsOf: receipt)
        } catch {
            print("HOSTED_APPKIT_RECEIPT_WRITE_FAILED \(error)")
        }
    }
}

@MainActor
func isHostedAppKitEvidenceChild(_ test: XCTestCase) -> Bool {
    guard let selector = ProcessInfo.processInfo.environment[hostedAppKitChildKey] else { return false }
    return hostedAppKitChildSelectorMatches(selector, testClass: NSStringFromClass(type(of: test)), testName: test.name)
}

func hostedAppKitChildSelectorMatches(_ selector: String, testClass: String, testName: String) -> Bool {
    let parts = selector.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, parts[0] == testClass,
          let leaf = testClass.split(separator: ".").last else { return false }
    return testName == "-[\(leaf) \(parts[1])]"
}

/// finishLaunching cannot be undone; keep it out of the shared XCTest process.
@MainActor
func runHostedAppKitEvidenceChildIfNeeded(_ test: XCTestCase, method: String) async throws -> Bool {
    guard method.hasSuffix("()") else { throw HostedAppKitChildError.invalidSelector }
    let selector = "\(NSStringFromClass(type(of: test)))/\(method.dropLast(2))"
    if ProcessInfo.processInfo.environment[hostedAppKitChildKey] != nil {
        guard isHostedAppKitEvidenceChild(test),
              ProcessInfo.processInfo.environment[hostedAppKitChildKey] == selector,
              let receiptPath = ProcessInfo.processInfo.environment[hostedAppKitReceiptKey] else {
            throw HostedAppKitChildError.invalidSelector
        }
        XCTestObservationCenter.shared.addTestObserver(HostedAppKitCaseReceipt(url: URL(fileURLWithPath: receiptPath)))
        return false
    }
    let executable = CommandLine.arguments[0]
    guard FileManager.default.isExecutableFile(atPath: executable) else {
        throw HostedAppKitChildError.invalidSelector
    }
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("fusion-hosted-appkit-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    let logURL = root.appendingPathComponent("child.log")
    let receiptURL = root.appendingPathComponent("case.receipt")
    guard FileManager.default.createFile(atPath: logURL.path, contents: Data(),
        attributes: [.posixPermissions: 0o600]),
          FileManager.default.createFile(atPath: receiptURL.path, contents: Data(),
        attributes: [.posixPermissions: 0o600]) else { throw HostedAppKitChildError.invalidReceipt }
    let log = try FileHandle(forWritingTo: logURL)
    defer { try? log.close() }
    var environment = ProcessInfo.processInfo.environment
    environment[hostedAppKitChildKey] = selector
    environment[hostedAppKitReceiptKey] = receiptURL.path
    print("HOSTED_APPKIT_CHILD selector=\(selector) log=\(logURL.path)")
    let status = try await runArchiveEvidenceChild(executable: executable,
        arguments: ["-XCTest", selector, Bundle(for: type(of: test)).bundleURL.path],
        environment: environment, log: log, timeout: 120)
    try log.close()
    let receipt = try? Data(contentsOf: receiptURL)
    if let reason = hostedAppKitChildEnvironmentSkipReason(status: status, receipt: receipt, selector: selector) {
        throw XCTSkip("\(reason); exact child log: \(logURL.path)")
    }
    guard hostedAppKitChildPassed(status: status, receipt: receipt, selector: selector) else {
        XCTFail("Hosted AppKit child did not complete its exact case (status \(status)); retained log: \(logURL.path)")
        throw HostedAppKitChildError.invalidReceipt
    }
    return true
}

func hostedAppKitChildPassed(status: Int32, receipt: Data?, selector: String) -> Bool {
    guard status == 0 else { return false }
    let parts = selector.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
          let leaf = parts[0].split(separator: ".").last else { return false }
    return receipt == Data("passed\t\(parts[0])\t-[\(leaf) \(parts[1])]\n".utf8)
}

func hostedAppKitAXEnvironmentIsUnavailable(status: AXError, trusted: Bool) -> Bool {
    status == .apiDisabled && !trusted
}

func hostedAppKitChildEnvironmentSkipReason(status: Int32, receipt: Data?, selector: String) -> String? {
    guard status == 0 else { return nil }
    let parts = selector.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
          let leaf = parts[0].split(separator: ".").last else { return nil }
    let expected = Data("\(hostedAppKitAXSkipOutcome)\t\(parts[0])\t-[\(leaf) \(parts[1])]\n".utf8)
    guard receipt == expected else { return nil }
    return "Accessibility API explicitly disabled and this test process is not trusted"
}

func hostedAppKitChildReceiptOutcome(succeeded: Bool, skipped: Bool, confirmedAXUnavailable: Bool) -> String {
    guard succeeded else { return "failed" }
    if skipped { return confirmedAXUnavailable ? hostedAppKitAXSkipOutcome : "failed" }
    return "passed"
}

/// A missing window, missing control, timeout or malformed AX value is not proof
/// that AX is unavailable. Only its explicit disabled status plus a separate
/// process-trust check can interrupt UI evidence as an environmental skip.
@MainActor
func hostedAppKitSkipIfAXUnavailable(_ status: AXError, test: XCTestCase, operation: String,
                                    isTrusted: () -> Bool = { AXIsProcessTrusted() }) throws {
    guard status == .apiDisabled else { return }
    let trusted = isTrusted()
    print("HOSTED_APPKIT_AX_ENVIRONMENT operation=\(operation) status=\(status.rawValue) trusted=\(trusted)")
    guard hostedAppKitAXEnvironmentIsUnavailable(status: status, trusted: trusted) else { return }
    hostedAppKitAXSkipProof.record(test)
    throw XCTSkip("Accessibility API explicitly disabled; independent process trust check is false (\(operation))")
}

private enum HostedAppKitChildError: Error { case invalidSelector, invalidReceipt }

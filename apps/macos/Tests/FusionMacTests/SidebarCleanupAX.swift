import AppKit
import ApplicationServices
import Darwin

enum SidebarCleanupAXError: Error {
    case unavailable(AXError)
    case traversalLimit
    case invalidPosition
}

/// Bind an AX window to the exact NSWindow owned by this fixture. A title is not
/// an identity: another app or another test window may use the same one.
@MainActor func fixtureAXWindow(_ window: NSWindow) -> AXUIElement? {
    let number = window.windowNumber
    guard number > 0 else { return nil }
    let identifier = "fusion.fixture.window.\(getpid()).\(number)"
    if window.accessibilityIdentifier() != identifier { window.setAccessibilityIdentifier(identifier) }
    let application = AXUIElementCreateApplication(getpid())
    guard AXUIElementSetMessagingTimeout(application, 0.25) == .success else { return nil }
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value) == .success,
          let windows = value as? [AXUIElement] else { return nil }
    var match: AXUIElement?
    for candidate in windows {
        guard AXUIElementSetMessagingTimeout(candidate, 0.25) == .success else { continue }
        var candidateID: CFTypeRef?
        guard AXUIElementCopyAttributeValue(candidate, kAXIdentifierAttribute as CFString, &candidateID) == .success,
              candidateID as? String == identifier else { continue }
        // Ambiguous accessibility publication must not select a different window.
        guard match == nil else { return nil }
        match = candidate
    }
    return match
}

@MainActor func sidebarCleanupFindAX(window: NSWindow, label: String?, role: String? = nil) throws -> AXUIElement? {
    try sidebarCleanupMatchingAX(window: window, label: label, role: role, limit: 1).first
}

@MainActor func sidebarCleanupMatchingAX(window: NSWindow, label: String?, role: String? = nil,
                                           limit: Int = .max) throws -> [AXUIElement] {
    let deadline = ContinuousClock.now + .seconds(2)
    func read(_ element: AXUIElement, _ attribute: String) throws -> CFTypeRef? {
        guard ContinuousClock.now < deadline else { throw SidebarCleanupAXError.traversalLimit }
        let timeout = AXUIElementSetMessagingTimeout(element, 0.25)
        guard timeout == .success else { throw SidebarCleanupAXError.unavailable(timeout) }
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        if status == .apiDisabled || status == .cannotComplete { throw SidebarCleanupAXError.unavailable(status) }
        return status == .success ? value : nil
    }
    guard let target = fixtureAXWindow(window) else { return [] }
    var queue: [(AXUIElement, Int)] = [(target, 0)]
    var seen: [AXUIElement] = []
    var matches: [AXUIElement] = []
    while !queue.isEmpty {
        guard seen.count + queue.count <= 256 else { throw SidebarCleanupAXError.traversalLimit }
        let (element, depth) = queue.removeFirst()
        guard depth <= 20 else { throw SidebarCleanupAXError.traversalLimit }
        if seen.contains(where: { CFEqual($0, element) }) { continue }
        seen.append(element)
        let foundRole = try read(element, kAXRoleAttribute) as? String
        let attributes = foundRole == kAXWindowRole
            ? [kAXDescriptionAttribute, kAXIdentifierAttribute, kAXValueAttribute]
            : [kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute, kAXValueAttribute]
        let labels = try attributes
            .compactMap { try read(element, $0) as? String }
        if label.map(labels.contains) ?? true {
            if role == nil || foundRole == role {
                matches.append(element)
                if matches.count == limit { return matches }
            }
        }
        // macOS keeps its own window menu inside the green button, and reading that menu needs the
        // Accessibility permission. The button itself is still checked above.
        if try read(element, kAXSubroleAttribute) as? String == kAXFullScreenButtonSubrole { continue }
        if let children = try read(element, kAXChildrenAttribute) as? [AXUIElement] {
            queue.append(contentsOf: children.map { ($0, depth + 1) })
        }
    }
    return matches
}

@MainActor func sidebarCleanupActivateHostedApp() -> Bool {
    _ = NSApplication.shared
    guard NSApp.activationPolicy() == .regular || NSApp.setActivationPolicy(.regular) else { return false }
    NSApp.finishLaunching()
    NSApp.activate(ignoringOtherApps: true)
    return true
}

@MainActor func sidebarCleanupAXPosition(_ element: AXUIElement) throws -> CGPoint {
    var value: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &value)
    guard status == .success, let value, CFGetTypeID(value) == AXValueGetTypeID() else {
        throw SidebarCleanupAXError.invalidPosition
    }
    var point = CGPoint.zero
    guard AXValueGetValue(value as! AXValue, .cgPoint, &point) else {
        throw SidebarCleanupAXError.invalidPosition
    }
    return point
}

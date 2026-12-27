import AppKit
import ApplicationServices
import Darwin

enum SidebarCleanupAXError: Error {
    case unavailable(AXError)
    case traversalLimit
    case invalidPosition
}

@MainActor func sidebarCleanupFindAX(windowTitle: String, label: String?, role: String? = nil) throws -> AXUIElement? {
    try sidebarCleanupMatchingAX(windowTitle: windowTitle, label: label, role: role, limit: 1).first
}

@MainActor func sidebarCleanupMatchingAX(windowTitle: String, label: String?, role: String? = nil,
                                           limit: Int = .max) throws -> [AXUIElement] {
    let deadline = ContinuousClock.now + .seconds(2)
    let application = AXUIElementCreateApplication(getpid())
    func read(_ element: AXUIElement, _ attribute: String) throws -> CFTypeRef? {
        guard ContinuousClock.now < deadline else { throw SidebarCleanupAXError.traversalLimit }
        let timeout = AXUIElementSetMessagingTimeout(element, 0.25)
        guard timeout == .success else { throw SidebarCleanupAXError.unavailable(timeout) }
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        if status == .apiDisabled || status == .cannotComplete { throw SidebarCleanupAXError.unavailable(status) }
        return status == .success ? value : nil
    }
    guard let windows = try read(application, kAXWindowsAttribute) as? [AXUIElement] else { return [] }
    var target: AXUIElement?
    for window in windows where try read(window, kAXTitleAttribute) as? String == windowTitle {
        target = window
        break
    }
    guard let target else { return [] }
    var queue: [(AXUIElement, Int)] = [(target, 0)]
    var seen: [AXUIElement] = []
    var matches: [AXUIElement] = []
    while !queue.isEmpty {
        guard seen.count + queue.count <= 256 else { throw SidebarCleanupAXError.traversalLimit }
        let (element, depth) = queue.removeFirst()
        guard depth <= 20 else { throw SidebarCleanupAXError.traversalLimit }
        if seen.contains(where: { CFEqual($0, element) }) { continue }
        seen.append(element)
        let labels = try [kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute, kAXValueAttribute]
            .compactMap { try read(element, $0) as? String }
        if label.map(labels.contains) ?? true {
            let foundRole = try read(element, kAXRoleAttribute) as? String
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

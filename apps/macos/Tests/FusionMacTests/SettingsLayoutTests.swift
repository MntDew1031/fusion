import AppKit
import FusionCore
import ApplicationServices
import SwiftUI
import UserNotifications
import Vision
import XCTest
@testable import FusionMac

@MainActor
final class SettingsLayoutTests: XCTestCase {
    func testNotificationSwitchesRequestPermissionOnlyFromAnExplicitOnAction() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let replies = "settings.notifications.completedReplies"
        let approvals = "settings.notifications.pendingApprovals"
        let choices = [(replies, true), (approvals, false)]

        for (selected, grant) in choices {
            let suite = "FusionNotificationSettings-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(NativeSettingsTab.notifications.rawValue, forKey: NativeSettingsTab.storageKey)
            var status: UNAuthorizationStatus? = .notDetermined
            var requests = 0
            let root = FusionSettingsView(notificationStatus: { status }, requestNotificationAuthorization: {
                requests += 1
                status = grant ? .authorized : .denied
            }).defaultAppStorage(defaults)
            let window = host(root, title: "Notification permission", height: 560,
                              width: FusionSettingsView.defaultWidth, styleMask: [.titled])
            defer { window.close() }

            _ = try await element("Permission has not been requested.", in: window)
            let repliesOn = try await notificationSwitchIsOn(replies, in: window)
            XCTAssertFalse(repliesOn, "Replies must not claim permission")
            let approvalsOn = try await notificationSwitchIsOn(approvals, in: window)
            XCTAssertFalse(approvalsOn, "Approvals must not claim permission")
            XCTAssertEqual(requests, 0, "Opening Settings must never request macOS authorization")

            // On the unfixed view the switch starts On. Normalize it to Off so
            // the same red test also proves that a later explicit On never asks.
            if try await notificationSwitchIsOn(selected, in: window) {
                try await pressNotificationSwitch(selected, in: window)
                try await waitForNotificationSwitch(selected, on: false, in: window)
            }
            try await pressNotificationSwitch(selected, in: window)
            let deadline = ContinuousClock.now + .seconds(2)
            while requests == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(requests, 1, "One explicit On action must make one authorization request")
            guard requests == 1 else { continue }
            _ = try await element(grant ? "Allowed" : "Denied", in: window)
            try await waitForNotificationSwitch(selected, on: grant, in: window)
            let other = selected == replies ? approvals : replies
            let otherOn = try await notificationSwitchIsOn(other, in: window)
            XCTAssertFalse(otherOn, "Granting one choice must not silently enable the other")
            XCTAssertEqual(defaults.bool(forKey: selected == replies
                ? NativeChatNotificationPreferences.repliesKey : NativeChatNotificationPreferences.approvalsKey), grant)
        }
    }

    func testNotificationPermissionReadReactsToApplicationActivation() throws {
        let macos = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: macos.appendingPathComponent(
            "Sources/FusionMac/Views/FusionSettingsView.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private struct NativeNotificationsSettingsView:"))
        let end = try XCTUnwrap(source.range(of: "private struct SettingsNavigation:",
            range: start.upperBound..<source.endIndex))
        let notifications = source[start.lowerBound..<end.lowerBound]
        XCTAssertTrue(notifications.contains("NSApplication.didBecomeActiveNotification"),
            "An open Notifications page must refresh when Fusion becomes active")
        XCTAssertTrue(notifications.contains(".task(id: permissionRefreshID)"),
            "Activation must restart the status read without requesting authorization")
    }

    func testNotificationSettingsPreserveAlreadyAuthorizedPreferencesWithoutPrompt() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let suite = "FusionNotificationAuthorized-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(NativeSettingsTab.notifications.rawValue, forKey: NativeSettingsTab.storageKey)
        defaults.set(false, forKey: NativeChatNotificationPreferences.repliesKey)
        defaults.set(true, forKey: NativeChatNotificationPreferences.approvalsKey)
        var requests = 0
        let root = FusionSettingsView(notificationStatus: { .authorized }, requestNotificationAuthorization: {
            requests += 1
        }).defaultAppStorage(defaults)
        let window = host(root, title: "Authorized notifications", height: 560,
                          width: FusionSettingsView.defaultWidth, styleMask: [.titled])
        defer { window.close() }
        _ = try await element("Allowed", in: window)
        let repliesOn = try await notificationSwitchIsOn("settings.notifications.completedReplies", in: window)
        let approvalsOn = try await notificationSwitchIsOn("settings.notifications.pendingApprovals", in: window)
        XCTAssertFalse(repliesOn)
        XCTAssertTrue(approvalsOn)
        XCTAssertEqual(requests, 0)
        XCTAssertEqual(defaults.object(forKey: NativeChatNotificationPreferences.repliesKey) as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: NativeChatNotificationPreferences.approvalsKey) as? Bool, true)
    }

    func testEverySettingsCategoryStartsBelowTitleBarBesideNavigation() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let headings: [(NativeSettingsTab, String)] = [
            (.models, "Local & API models"), (.usage, "Usage limits"), (.account, "Cloud account"),
            (.agentAccess, "How should Fusion actions be approved?"),
            (.extensions, "Tools & workflows"), (.folderAccess, "Manage folder access"),
            (.skills, "Saved instructions for work you repeat. Type / in a chat to use one."),
            (.terminal, "Shell setup"), (.connectedServers, "SSH hosts"),
            (.notifications, "Notification permission"), (.diagnostics, "CLI compatibility"),
            (.general, "Appearance"),
        ]
        XCTAssertEqual(Set(headings.map { $0.0 }), Set(NativeSettingsTab.allCases))
        for (tab, heading) in headings {
            let suite = "FusionSettingsLayout-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(tab.rawValue, forKey: NativeSettingsTab.storageKey)
            // SSH storage opens every path component without following symlinks.
            let serverRoot = URL(fileURLWithPath: "/private/tmp/" + suite, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: serverRoot) }
            let sshStore = tab == .connectedServers ? NativeSSHStore(directory: serverRoot) : nil
            if let sshStore {
                do {
                    let host = try sshStore.add(name: "Fixture server", hostname: "127.0.0.1", port: 22222,
                                                user: "fixture", authentication: .agent)
                    try sshStore.recordCheck(.succeeded, for: host)
                } catch {
                    return XCTFail("Could not save the SSH fixture: \(error)")
                }
            }
            let usage = tab == .usage ? NativeModelUsageStore(rootURL: serverRoot, ownerID: LocalProfileID()) : nil
            await usage?.load()
            let root = settingsView(router: NativeSettingsWorkspaceRouter(), defaults: defaults,
                                    directory: serverRoot, usage: usage, sshStore: sshStore)
            let window = host(root, title: "Settings layout \(tab.rawValue)", height: 560,
                              width: FusionSettingsView.defaultWidth, styleMask: [.titled])
            defer { window.close() }

            let screenTop = try XCTUnwrap(NSScreen.screens.first).frame.maxY
            let contentTop = screenTop - window.convertToScreen(window.contentLayoutRect).maxY
            let navigation = try await frame(categoryIdentifier(tab), role: kAXButtonRole, in: window)
            let firstContent = try await frame(heading, in: window)
            if tab == .notifications { _ = try await frame("Allowed", in: window) }
            if tab == .diagnostics { _ = try await frame("Claude workspace rejections", in: window) }
            if tab == .connectedServers {
                _ = try await frame("Fixture server, fixture@127.0.0.1 · Port 22222, Last check: Connection test succeeded.",
                                    role: kAXButtonRole, in: window)
                for label in ["Add SSH Host…", "Test", "Rename…", "Remove Host…"] {
                    _ = try await frame(label, role: kAXButtonRole, in: window)
                }
                XCTAssertNil(try checkedAX("Open Remote Terminal") {
                    try sidebarCleanupFindAX(window: window, label: "Open Remote Terminal")
                })
            }
            XCTAssertGreaterThan(firstContent.minX, navigation.maxX, "\(tab.title) content is to the right of navigation")
            XCTAssertGreaterThanOrEqual(firstContent.minY - contentTop, 0, "\(tab.title) clears the title bar")
            XCTAssertLessThanOrEqual(firstContent.minY - contentTop, 72, "\(tab.title) starts just under the title bar")
        }
    }

    func testSettingsNavigationFitsAtSupportedWidthsAndFiltersCategories() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let suite = "FusionSettingsNavigation-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(NativeSettingsTab.general.rawValue, forKey: NativeSettingsTab.storageKey)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let router = NativeSettingsWorkspaceRouter()
        let root = settingsView(router: router, defaults: defaults, directory: directory)
        let window = host(root, title: "Settings navigation", height: 560,
                          width: FusionSettingsView.defaultWidth, styleMask: [.titled])
        defer { window.close() }

        let general = try await frame(categoryIdentifier(.general), role: kAXButtonRole, in: window)
        let models = try await frame(categoryIdentifier(.models), role: kAXButtonRole, in: window)
        XCTAssertLessThan(general.minY, models.minY, "General belongs above Models")
        let search = try await element("settings.navigation.filter", role: kAXTextFieldRole, in: window)
        var searchFocused: CFTypeRef?
        XCTAssertEqual(AXUIElementCopyAttributeValue(search, kAXFocusedAttribute as CFString, &searchFocused), .success)
        XCTAssertEqual(searchFocused as? Bool, false, "Opening Settings does not start editing the search")

        let groups: [(String, [NativeSettingsTab])] = [
            ("App preferences", [.general]),
            ("Model connections and usage", [.models, .usage]),
            ("Workspace and tools", [.agentAccess, .skills, .extensions, .folderAccess, .terminal, .connectedServers]),
            ("Account and sync", [.account]),
            ("Notifications and diagnostics", [.notifications, .diagnostics]),
        ]
        let screenTop = try XCTUnwrap(NSScreen.screens.first).frame.maxY
        let widths: [CGFloat] = [720, 840, 1024]
        for width in widths {
            window.setContentSize(CGSize(width: width, height: 560))
            let filter = try await frame("settings.navigation.filter", role: kAXTextFieldRole, in: window)
            XCTAssertTrue(window.styleMask.contains(.resizable), "Settings enables native window resizing")
            let content = window.convertToScreen(window.contentLayoutRect)
            XCTAssertEqual(content.width, width, accuracy: 0.5)
            XCTAssertEqual(filter.minY - (screenTop - content.maxY), 12, accuracy: 12)
            var bottomOfPreviousItem = filter.maxY
            for (title, tabs) in groups {
                let heading = try await frame(title, in: window)
                XCTAssertGreaterThanOrEqual(heading.minY, bottomOfPreviousItem, title)
                bottomOfPreviousItem = heading.maxY
                for tab in tabs {
                    let row = try await frame(categoryIdentifier(tab), role: kAXButtonRole, in: window)
                    XCTAssertGreaterThanOrEqual(row.minX, content.minX + 4, tab.title)
                    XCTAssertLessThanOrEqual(row.maxX, content.maxX - 4, tab.title)
                    XCTAssertGreaterThanOrEqual(row.minY, bottomOfPreviousItem, tab.title)
                    XCTAssertLessThanOrEqual(row.maxY, screenTop - content.minY, tab.title)
                    bottomOfPreviousItem = row.maxY
                }
            }
        }

        for (query, tab, heading) in [
            ("MODEL", NativeSettingsTab.models, "Local & API models"),
            ("folder", .folderAccess, "Manage folder access"),
            ("sync", .account, "Cloud account"),
            ("updates", .general, "Appearance"),
        ] {
            try await filterSettings(query, in: window)
            _ = try await element("settings.navigation.clearFilter", role: kAXButtonRole, in: window)
            let match = try await element(categoryIdentifier(tab), role: kAXButtonRole, in: window)
            let unrelated = categoryIdentifier(.terminal)
            XCTAssertNil(try checkedAX(unrelated) {
                try sidebarCleanupFindAX(window: window, label: unrelated, role: kAXButtonRole)
            }, "The \(query) filter hides unrelated categories")
            XCTAssertEqual(AXUIElementPerformAction(match, kAXPressAction as CFString), .success)
            _ = try await frame(heading, in: window)
            XCTAssertEqual(defaults.string(forKey: NativeSettingsTab.storageKey), tab.rawValue)
        }

        try await filterSettings("no matching preference", in: window)
        _ = try await frame("No matching settings", in: window)
        let clear = try await element("Clear settings filter", role: kAXButtonRole, in: window)
        XCTAssertEqual(AXUIElementPerformAction(clear, kAXPressAction as CFString), .success)
        _ = try await frame(categoryIdentifier(.terminal), role: kAXButtonRole, in: window)

        try await filterSettings("no matching preference", in: window)
        _ = try await frame("No matching settings", in: window)
        router.requestSettingsTab(.notifications)
        _ = try await frame("Notification permission", in: window)
        _ = try await frame(categoryIdentifier(.notifications), role: kAXButtonRole, in: window)
        XCTAssertNil(router.requestedSettingsTab)
        XCTAssertEqual(defaults.string(forKey: NativeSettingsTab.storageKey), NativeSettingsTab.notifications.rawValue)
    }

    func testEverySettingInSearchIsFoundOnItsPage() async throws {
        let (window, defaults, reveal) = try await revealWindow()
        defer { window.close() }
        // Not on their pages here: nobody is signed in, and this host has no browser profile or updater.
        let absent: Set<NativeSetting> = [.syncChats, .linkedPhones, .linkedAgents, .searchEngine, .websiteData,
                                          .updateProfile, .automaticUpdates, .checkForUpdates, .chatGPT]
        for setting in NativeSetting.allCases {
            // Leave the page first, so every search starts at its top.
            defaults.set((setting.tab == .terminal ? NativeSettingsTab.usage : .terminal).rawValue, forKey: NativeSettingsTab.storageKey)
            try await Task.sleep(for: .milliseconds(150))
            defaults.set(setting.tab.rawValue, forKey: NativeSettingsTab.storageKey)
            reveal.show(setting)
            let deadline = ContinuousClock.now + .seconds(5)
            while reveal.highlighted != setting, reveal.missing != setting, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(reveal.missing == setting, absent.contains(setting), setting.title)
            XCTAssertEqual(reveal.highlighted == setting, !absent.contains(setting), setting.title)
            if absent.contains(setting) { XCTAssertNotNil(setting.requirement, setting.title); continue }
            let row = try XCTUnwrap(reveal.frames[setting], setting.title)
            let page = try XCTUnwrap(window.contentView).bounds
            XCTAssertGreaterThanOrEqual(row.minY, 0, "\(setting.title) starts above the page")
            XCTAssertLessThanOrEqual(row.maxY, page.height, "\(setting.title) ends below the page")
        }
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    func testConnectionSearchResultsExplainClosedEditor() async throws {
        for (query, setting, hasConnection) in [("API key", NativeSetting.apiKey, true), ("Model name", .modelID, false)] {
            let suite = "FusionM29Settings-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(NativeSettingsTab.general.rawValue, forKey: NativeSettingsTab.storageKey)
            let option = NativeNamedModelOption(id: "fixture-model", name: "Fixture model")
            let connection = NativeNamedModelConnection(id: UUID(), name: "Fixture connection",
                type: .openAICompatible, baseURL: "http://127.0.0.1:1234/v1",
                models: [option], selectedModelID: option.id)
            let document = hasConnection
                ? NativeNamedModelDocument(records: [connection], defaultConnectionID: connection.id, defaultModelID: option.id)
                : NativeNamedModelDocument()
            let named = NativeNamedModelConnectionStore(persistence: M29Persistence(document), vault: M29Vault())
            let models = NativeModelConnectionStore(preferences: PerChatMemoryPreferences(), vault: PerChatEmptyVault(),
                away: NativeAwayRouteState(readGateway: { nil }, readTailscale: { false }), named: named)
            await models.load()
            XCTAssertEqual(named.records.map(\.id), hasConnection ? [connection.id] : [])
            let reveal = NativeSettingsReveal()
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let root = FusionSettingsView(notificationStatus: { .authorized }, settingsFilter: query, reveal: reveal)
                .environment(models)
                .environment(NativeConnectionStore(metadata: NativeAccountMetadataStore(rootURL: directory)))
                .environment(NativeClaudeSubscriptionStore(factory: { ClaudeSettingsLayoutClient() }, openBrowser: { _ in
                    XCTFail("Search must not open a browser"); return false
                }))
                .defaultAppStorage(defaults)
                .environment(\.measuresSettingsSearchResults, true)
                .environment(\.fusionMotionDisabled, true)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 560),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: root)
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            let host = try XCTUnwrap(window.contentView)
            func find(_ view: NSView) -> SettingsSearchResultMarker? {
                if let marker = view as? SettingsSearchResultMarker, marker.setting == setting,
                   !marker.isHiddenOrHasHiddenAncestor, !marker.visibleRect.isEmpty { return marker }
                return view.subviews.lazy.compactMap(find).first
            }
            let deadline = ContinuousClock.now + .seconds(5)
            var row: SettingsSearchResultMarker?
            repeat {
                host.layoutSubtreeIfNeeded()
                row = find(host)
                if row == nil { try await Task.sleep(for: .milliseconds(25)) }
            } while row == nil && ContinuousClock.now < deadline
            let target = try XCTUnwrap(row, "Settings search result for \(query)")
            let point = target.convert(NSPoint(x: target.bounds.midX, y: target.bounds.midY), to: nil)
            XCTAssertTrue(target.window === window)
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            }
            window.postEvent(try event(.leftMouseUp), atStart: true)
            window.sendEvent(try event(.leftMouseDown))
            if let release = NSApp.nextEvent(matching: [.leftMouseUp], until: .distantPast, inMode: .default, dequeue: true) {
                if release.windowNumber == window.windowNumber { window.sendEvent(release) }
                else { NSApp.postEvent(release, atStart: true) }
            }
            while reveal.missing != setting, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(defaults.string(forKey: NativeSettingsTab.storageKey), NativeSettingsTab.models.rawValue)
            XCTAssertEqual(reveal.request?.setting, setting)
            XCTAssertEqual(reveal.missing, setting)
            XCTAssertNil(window.attachedSheet, "Search should explain the closed editor without opening it")
            host.layoutSubtreeIfNeeded()
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let recognition = VNRecognizeTextRequest()
            try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([recognition])
            let visible = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
            XCTAssertTrue(visible.contains("Click Edit on a connection"), "\(query): \(visible)")
            XCTAssertTrue(visible.contains("or use Add connection"), "\(query): \(visible)")
        }
    }
#endif

    func testClickingASearchResultShowsTheSetting() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let (window, defaults, reveal) = try await revealWindow()
        defer { window.close() }
        let screenTop = try XCTUnwrap(NSScreen.screens.first).frame.maxY
        let content = window.convertToScreen(window.contentLayoutRect)
        for (query, setting, label) in [
            ("dark mode", NativeSetting.appearance, "Appearance"), ("color", .accentColor, "Accent color"),
            ("dock", .appIcon, "Galaxy app icon"), ("tailscale", .homeNetwork, "models.away.networkLocation"),
        ] {
            try await filterSettings(query, in: window)
            let row = try await element("settings.navigation.setting.\(setting.rawValue)", role: kAXButtonRole, in: window)
            XCTAssertEqual(AXUIElementPerformAction(row, kAXPressAction as CFString), .success)
            let deadline = ContinuousClock.now + .seconds(5)
            while reveal.highlighted != setting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(reveal.highlighted, setting)
            XCTAssertEqual(defaults.string(forKey: NativeSettingsTab.storageKey), setting.tab.rawValue)
            let shown = try await frame(label, in: window)
            XCTAssertGreaterThanOrEqual(shown.minY, screenTop - content.maxY, "\(query) is on screen")
            XCTAssertLessThanOrEqual(shown.maxY, screenTop - content.minY, "\(query) is on screen")
        }
    }

    /// Draws Settings with a found setting, in light and dark, with a few accent colors.
    func testCaptureSettings() async throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_SETTINGS_CAPTURES"], path.hasPrefix("/Volumes/") else {
            throw XCTSkip("Set FUSION_SETTINGS_CAPTURES to a private folder on a mounted volume.")
        }
        defer { NativeAccentStore.shared.choose(.standard) }
        let (window, defaults, reveal) = try await revealWindow()
        defer { window.close() }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: name)
            for (setting, accent) in [(NativeSetting.accentColor, NativeAccentColor.standard), (.accentColor, .preset(.violet)),
                                      (.accentColor, .custom(0xffe600)), (.appIcon, .preset(.teal)), (.homeNetwork, .preset(.magenta)),
                                      (.syncChats, .standard)] {
                NativeAccentStore.shared.choose(accent)
                defaults.set(setting.tab.rawValue, forKey: NativeSettingsTab.storageKey)
                reveal.show(setting)
                let deadline = ContinuousClock.now + .seconds(5)
                while reveal.highlighted != setting, reveal.missing != setting, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                try await Task.sleep(for: .milliseconds(400))
                let view = try XCTUnwrap(window.contentView)
                if let row = reveal.frames[setting], reveal.missing == nil {
                    XCTAssertLessThanOrEqual(row.maxY, view.bounds.height, setting.title)
                }
                try save(view, "\(setting.rawValue)-\((accent.stored ?? "standard").replacingOccurrences(of: "#", with: ""))", name, path)
            }
        }
        NativeAccentStore.shared.choose(.standard)
        for search in ["dark mode", "color", "zebra"] {
            let (window, _, _) = try await revealWindow(search: search)
            defer { window.close() }
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: name)
                try await Task.sleep(for: .milliseconds(400))
                try save(XCTUnwrap(window.contentView), "search-\(search.replacingOccurrences(of: " ", with: "-"))", name, path)
            }
        }
    }

    private func save(_ view: NSView, _ title: String, _ appearance: NSAppearance.Name, _ folder: String) throws {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(title)-\(appearance == .aqua ? "light" : "dark").png"))
    }

    private func revealWindow(search: String = "") async throws -> (NSWindow, UserDefaults, NativeSettingsReveal) {
        let suite = "FusionSettingsReveal-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(NativeSettingsTab.general.rawValue, forKey: NativeSettingsTab.storageKey)
        let directory = URL(fileURLWithPath: "/private/tmp/" + suite, isDirectory: true)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let usage = NativeModelUsageStore(rootURL: directory, ownerID: LocalProfileID())
        await usage.load()
        let reveal = NativeSettingsReveal()
        // Reveal checks cover Daily Brief after the person has enabled Raven.
        let raven = NativeRavenController(storage: SettingsEmptyRavenStorage(), defaults: nil)
        raven.ravenVisibilityEnabled = true
        let root = settingsView(router: NativeSettingsWorkspaceRouter(), defaults: defaults, directory: directory,
                                usage: usage, sshStore: NativeSSHStore(directory: directory), reveal: reveal, search: search)
            .environment(raven)
        return (host(root, title: "Settings reveal", height: 560, width: FusionSettingsView.defaultWidth, styleMask: [.titled]),
                defaults, reveal)
    }

    func testSettingsEscapeClearsFilterEndsEditingThenClosesAndCommandWAlwaysCloses() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let suite = "FusionSettingsEscape-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(NativeSettingsTab.general.rawValue, forKey: NativeSettingsTab.storageKey)
        let root = FusionSettingsView(notificationStatus: { .authorized }).defaultAppStorage(defaults)
        let width = FusionSettingsView.defaultWidth
        let window = host(root, title: "Settings escape", height: 560, width: width)
        defer { window.close() }

        try await filterSettings("folder", in: window)
        _ = try await element("settings.navigation.clearFilter", role: kAXButtonRole, in: window)
        try await pressSettingsKey(in: window, characters: "\u{1b}", keyCode: 53)
        XCTAssertTrue(window.isVisible)
        let filter = try await element("settings.navigation.filter", role: kAXTextFieldRole, in: window)
        var filterValue: CFTypeRef?
        XCTAssertEqual(AXUIElementCopyAttributeValue(filter, kAXValueAttribute as CFString, &filterValue), .success)
        XCTAssertEqual(filterValue as? String, "")
        XCTAssertNil(try sidebarCleanupFindAX(window: window, label: "settings.navigation.clearFilter"))

        let otherField = NSTextField(string: "Synthetic text")
        otherField.frame = NSRect(x: 280, y: 10, width: 160, height: 24)
        window.contentView?.addSubview(otherField)
        XCTAssertTrue(window.makeFirstResponder(otherField))
        XCTAssertNotNil(otherField.currentEditor())
        try await pressSettingsKey(in: window, characters: "\u{1b}", keyCode: 53)
        XCTAssertTrue(window.isVisible)
        XCTAssertNil(otherField.currentEditor())

        try await pressSettingsKey(in: window, characters: "\u{1b}", keyCode: 53)
        XCTAssertFalse(window.isVisible)

        let commandWindow = host(root, title: "Settings command close", height: 560, width: width)
        defer { commandWindow.close() }
        try await filterSettings("folder", in: commandWindow)
        _ = try await element("settings.navigation.clearFilter", role: kAXButtonRole, in: commandWindow)
        XCTAssertTrue(commandWindow.firstResponder is NSTextView)
        try await pressSettingsKey(in: commandWindow, characters: "w", keyCode: 13, modifiers: .command)
        XCTAssertFalse(commandWindow.isVisible)
    }

    func testSearchBoxRingFollowsTheAccent() async throws {
        _ = NSApplication.shared
        let suite = "FusionSettingsRing-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); NativeAccentStore.shared.choose(.standard) }
        defaults.set(NativeSettingsTab.agentAccess.rawValue, forKey: NativeSettingsTab.storageKey)
        NativeAccentStore.shared.choose(.preset(.orange))
        let host = NSHostingView(rootView: FusionSettingsView(notificationStatus: { .authorized }).defaultAppStorage(defaults))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        func field(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap(field).first
        }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: name)
            /// How many pixels around the search box are orange. The macOS ring would be blue or gray.
            func ringPixels() async throws -> Int {
                try await Task.sleep(for: .milliseconds(300))
                host.layoutSubtreeIfNeeded()
                let search = try XCTUnwrap(field(host))
                let frame = host.convert(search.bounds, from: search)
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let captures = ProcessInfo.processInfo.environment["FUSION_NARROW_CAPTURES"], captures.hasPrefix("/Volumes/") {
                    try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: captures)
                        .appendingPathComponent("settings-ring-\(search.currentEditor() == nil ? "idle" : "typing")-\(name == .aqua ? "light" : "dark").png"))
                }
                let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
                let area = frame.insetBy(dx: -16, dy: -12)
                var count = 0
                for x in Int(max(0, area.minX) * scale)..<Int(area.maxX * scale) {
                    for y in Int(max(0, area.minY) * scale)..<Int(area.maxY * scale) {
                        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        if color.redComponent > color.blueComponent + 0.3 { count += 1 }
                    }
                }
                return count
            }
            window.makeFirstResponder(nil)
            let idle = try await ringPixels()
            XCTAssertEqual(idle, 0)
            XCTAssertTrue(window.makeFirstResponder(try XCTUnwrap(field(host))))
            let typing = try await ringPixels()
            XCTAssertGreaterThan(typing, 100, "The ring is not in the chosen accent")
        }
    }

    private func pressSettingsKey(in window: NSWindow, characters: String, keyCode: UInt16,
                                  modifiers: NSEvent.ModifierFlags = []) async throws {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        let deadline = ContinuousClock.now + .seconds(5)
        while !window.isKeyWindow && ContinuousClock.now < deadline {
            if let event = NSApp.nextEvent(matching: [.appKitDefined, .applicationDefined],
                                           until: Date(), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(window.isKeyWindow, "The hosted Settings window must receive keyboard events")
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
        NSApp.sendEvent(event)
        try await Task.sleep(for: .milliseconds(200))
    }

    func testConnectedSubscriptionsShareHeaderStatusActionAndDisclosureGeometry() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let owned = FakeAccountClient(existing: true)
        let registration = UUID()
        let chatGPT = NativeChatGPTConnectionStore(backend: .init(
            snapshot: { .init(hostID: "urn:uuid:" + UUID().uuidString.lowercased(), entry: .init(id: registration, status: .active)) },
            create: { throw NativeChatGPTConnectionError.unavailable },
            account: { _, _, _ in owned },
            signOut: { _, _ in XCTFail("Settings layout must never sign out") }
        ), openBrowser: { _ in XCTFail("Settings layout must never open consent"); return false })
        let claude = NativeClaudeSubscriptionStore(factory: { ClaudeSettingsLayoutClient() }, openBrowser: { _ in
            XCTFail("Settings layout must never open consent"); return false
        })
        chatGPT.restoreOnce()
        claude.reconnectSavedAccount()
        let view = ModelsSettingsView().environment(modelStore()).environment(claude)
            .environment(\.chatGPTConnections, chatGPT)
        let window = host(view, title: "Subscription card layout", height: 560)
        defer { window.close() }

        var headerInsets: [CGFloat] = []
        for (name, subtitle, statusID, buttonID, disclosureLabel) in [
            ("ChatGPT", "Used for chats and for Codex agent work.", "chatGPT.connectionStatus", "chatGPT.disconnect", "Available ChatGPT models"),
            ("Claude Code", "Runs Claude Code by Anthropic on your own Claude account. Fusion never sees your sign-in.", "subscription.claude.connectionStatus", "subscription.claude.disconnect", "Available subscription models"),
        ] {
            let action = try await frame(buttonID, role: kAXButtonRole, in: window)
            let actionElement = try XCTUnwrap(checkedAX(buttonID) {
                try sidebarCleanupFindAX(window: window, label: buttonID, role: kAXButtonRole)
            })
            let labels = [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { attribute -> String? in
                var value: CFTypeRef?
                _ = AXUIElementCopyAttributeValue(actionElement, attribute as CFString, &value)
                return value as? String
            }
            XCTAssertTrue(labels.contains("Disconnect"), "\(name) uses the shared Disconnect label")
            let title = try await frame(name, in: window)
            let detail = try await frame(subtitle, in: window)
            let status = try await frame(statusID, in: window)
            let models = try await frame(disclosureLabel, in: window)
            XCTAssertEqual(title.minX, detail.minX, accuracy: 2, "\(name) title and subtitle share a header column")
            XCTAssertEqual(detail.minY - title.maxY, 4, accuracy: 4, "\(name) subtitle directly follows its title")
            XCTAssertLessThanOrEqual(detail.maxY, status.minY, "\(name) status is below the header")
            XCTAssertEqual(status.midY, action.midY, accuracy: 4, "\(name) status and action share one row")
            XCTAssertGreaterThan(action.minX, status.maxX, "\(name) action is to the right of status")
            XCTAssertGreaterThanOrEqual(models.minY, action.maxY, "\(name) model disclosure follows the action row")
            headerInsets.append(title.minX - models.minX)
        }
        XCTAssertGreaterThan(headerInsets[0], 16, "The header reserves space for the leading icon")
        XCTAssertEqual(headerInsets[0], headerInsets[1], accuracy: 2, "Both headers use the same inset")
        await chatGPT.cancelSignIn()
        await claude.disconnect()
    }

    func testClaudeWordingAndStatusReflectDisconnectedAndCheckedSignIn() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let claude = NativeClaudeSubscriptionStore(factory: { ClaudeSettingsLayoutClient() }, openBrowser: { _ in
            XCTFail("Settings layout must never open consent"); return false
        })
        let window = host(NativeClaudeSubscriptionSettingsSection(subscription: claude),
                          title: "Disconnected Claude settings", height: 560)
        defer { window.close() }
        let subtitle = "Runs Claude Code by Anthropic on your own Claude account. Fusion never sees your sign-in."
        _ = try await frame(subtitle, in: window)
        _ = try await frame("Not connected", in: window)
        _ = try await frame("Connect Claude Code", role: kAXButtonRole, in: window)
        claude.reconnectSavedAccount()
        _ = try await frame(subtitle, in: window)
        _ = try await frame("Connected · Claude Pro", in: window)
        _ = try await frame("subscription.claude.disconnect", role: kAXButtonRole, in: window)
        await claude.disconnect()
    }

    func testChatGPTSignInActionUsesPlanWording() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let connections = NativeChatGPTConnectionStore(backend: .init(
            snapshot: { nil },
            create: { throw NativeChatGPTConnectionError.unavailable },
            account: { _, _, _ in throw NativeChatGPTConnectionError.unavailable },
            signOut: { _, _ in XCTFail("Sign-in label must never sign out") }
        ), openBrowser: { _ in XCTFail("Sign-in label must never open consent"); return false })
        let programs = NativeVendorProgramSettings(statusLookup: { _ in
            .init(installedVersion: "0.174.0", state: .supported, reason: nil)
        })
        await programs.refresh()
        let window = host(NativeChatGPTSettingsSection(connections: connections, programs: programs),
                          title: "Disconnected ChatGPT settings", height: 380)
        defer { window.close() }
        _ = try await frame("Continue with ChatGPT", role: kAXButtonRole, in: window)
    }

    func testMissingCodexOffersOneMatchingAction() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let connections = NativeChatGPTConnectionStore(backend: .init(
            snapshot: { nil }, create: { throw NativeChatGPTConnectionError.unavailable },
            account: { _, _, _ in throw NativeChatGPTConnectionError.unavailable },
            signOut: { _, _ in XCTFail("Missing installation must not sign out") }
        ), openBrowser: { _ in XCTFail("Missing installation must not open consent"); return false })
        let programs = NativeVendorProgramSettings(statusLookup: { _ in
            .init(installedVersion: nil, state: .unavailable, reason: "No supported installation was found.")
        })
        await programs.refresh()
        let window = host(NativeChatGPTSettingsSection(connections: connections, programs: programs),
                          title: "Unavailable ChatGPT settings", height: 380)
        defer { window.close() }
        _ = try await frame("Codex installation not found", in: window)
        _ = try await frame("Check for Codex", role: kAXButtonRole, in: window)
        XCTAssertTrue(try checkedAX("contradictory sign-in") {
            try sidebarCleanupMatchingAX(window: window, label: "Continue with ChatGPT", role: kAXButtonRole)
        }.isEmpty)
    }

    func testModelPickerOffersCompactManagementAction() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let model = NativeChatModelOption(id: "synthetic-model", displayName: "Synthetic model")
        let presentation = ChatModelChooserPresentation(provider: .openrouter,
            connection: .init(kind: .openrouter, baseURL: "https://example.invalid/v1", modelID: model.id),
            chosen: model.id, catalog: [model], loading: false, error: nil,
            connected: true, credentialPending: false, credentialFailed: false)
        let picker = ChatModelChooserPanel(provider: .constant(.openrouter),
            destinations: [.openrouter: presentation.destination], chosen: model.id, models: [model],
            catalogIDs: [model.wireID], presentation: presentation,
            canChoose: true, canRefresh: true, choose: { _ in }, refresh: {}, settings: {})
        let window = host(picker, title: "Compact model picker", height: 440)
        defer { window.close() }
        _ = try await frame("Manage connections", role: kAXButtonRole, in: window)
        _ = try await frame("Synthetic model", role: kAXButtonRole, in: window)
        XCTAssertTrue(try checkedAX("advanced model limits in picker") {
            try sidebarCleanupMatchingAX(window: window, label: "Context & request limits")
        }.isEmpty)
    }

    func testTerminalSettingsShowsOneShellSetupHeading() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let window = host(NativeTerminalSettingsView(), title: "Terminal settings heading", height: 400)
        defer { window.close() }

        _ = try await frame("Shell setup", in: window)
        XCTAssertEqual(try checkedAX("Shell setup") {
            try sidebarCleanupMatchingAX(window: window, label: "Shell setup")
        }.count, 1)
        XCTAssertFalse(try checkedAX("terminal radio buttons") {
            try sidebarCleanupMatchingAX(window: window, label: nil, role: kAXRadioButtonRole)
        }.isEmpty)
    }

    private func modelStore() -> NativeModelConnectionStore {
        NativeModelConnectionStore(preferences: PerChatMemoryPreferences(), vault: PerChatEmptyVault(),
            away: NativeAwayRouteState(readGateway: { nil }, readTailscale: { false }), initialConnections: [])
    }

    private func settingsView(router: NativeSettingsWorkspaceRouter, defaults: UserDefaults, directory: URL,
                              usage: NativeModelUsageStore? = nil, sshStore: NativeSSHStore? = nil,
                              reveal: NativeSettingsReveal? = nil, search: String = "") -> some View {
        FusionSettingsView(modelUsage: usage, sshStore: sshStore, notificationStatus: { .authorized }, settingsFilter: search,
                           reveal: reveal ?? NativeSettingsReveal())
            .environment(router)
            .environment(NativeConnectionStore(metadata: NativeAccountMetadataStore(rootURL: directory)))
            .environment(modelStore())
            .environment(NativeClaudeSubscriptionStore(factory: { ClaudeSettingsLayoutClient() }, openBrowser: { _ in
                XCTFail("Settings layout must never open consent"); return false
            }))
            .defaultAppStorage(defaults)
    }

    private func notificationSwitchIsOn(_ identifier: String, in window: NSWindow) async throws -> Bool {
        let toggle = try await element(identifier, in: window)
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(toggle, kAXValueAttribute as CFString, &value)
        try hostedAppKitSkipIfAXUnavailable(result, test: self, operation: "read \(identifier)")
        XCTAssertEqual(result, .success)
        let raw = ((value as? String) ?? (value as? NSNumber)?.stringValue)?.lowercased()
        return try XCTUnwrap(["on": true, "1": true, "true": true,
                              "off": false, "0": false, "false": false][raw ?? ""],
                             "Unknown notification switch value: \(String(describing: value))")
    }

    private func pressNotificationSwitch(_ identifier: String, in window: NSWindow) async throws {
        let toggle = try await element(identifier, in: window)
        let result = AXUIElementPerformAction(toggle, kAXPressAction as CFString)
        try hostedAppKitSkipIfAXUnavailable(result, test: self, operation: "press \(identifier)")
        XCTAssertEqual(result, .success)
    }

    private func waitForNotificationSwitch(_ identifier: String, on expected: Bool,
                                           in window: NSWindow) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            if try await notificationSwitchIsOn(identifier, in: window) == expected { return }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        XCTFail("Notification switch \(identifier) did not become \(expected ? "On" : "Off")")
    }

    private func categoryIdentifier(_ tab: NativeSettingsTab) -> String { "settings.navigation.\(tab.rawValue)" }

    private func filterSettings(_ query: String, in window: NSWindow) async throws {
        let bounds = try await frame("settings.navigation.filter", role: kAXTextFieldRole, in: window)
        let screenTop = try XCTUnwrap(NSScreen.screens.first).frame.maxY
        let point = window.convertPoint(fromScreen: CGPoint(x: bounds.midX, y: screenTop - bounds.midY))
        func clickEvent(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0))
        }
        window.becomeKey()
        window.postEvent(try clickEvent(.leftMouseUp), atStart: true)
        window.sendEvent(try clickEvent(.leftMouseDown))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView, "The filter must accept keyboard input")
        editor.selectAll(nil)
        editor.insertText(query, replacementRange: editor.selectedRange())
    }

    private func host<Content: View>(_ view: Content, title: String, height: CGFloat,
                                     width: CGFloat = 620,
                                     styleMask: NSWindow.StyleMask = [.titled, .resizable]) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: height),
            styleMask: styleMask, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title + " " + UUID().uuidString
        window.contentView = NSHostingView(rootView: view)
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private func frame(_ label: String, role: String? = nil, in window: NSWindow) async throws -> CGRect {
        let element = try await element(label, role: role, in: window)
        let origin = try checkedAX("position of \(label)") { try sidebarCleanupAXPosition(element) }
        var value: CFTypeRef?
        XCTAssertEqual(AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &value), .success)
        let sizeValue = try XCTUnwrap(value)
        var size = CGSize.zero
        XCTAssertEqual(CFGetTypeID(sizeValue), AXValueGetTypeID())
        XCTAssertTrue(AXValueGetValue(sizeValue as! AXValue, .cgSize, &size))
        return CGRect(origin: origin, size: size)
    }

    private func element(_ label: String, role: String? = nil, in window: NSWindow) async throws -> AXUIElement {
        let deadline = ContinuousClock.now + .seconds(5)
        var match: AXUIElement?
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            _ = window.accessibilityChildren()
            match = try checkedAX(label) {
                try sidebarCleanupFindAX(window: window, label: label, role: role)
            }
            if match != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(match, "Missing \(label) in \(window.title)")
    }

    private func checkedAX<Value>(_ operation: String, _ body: () throws -> Value) throws -> Value {
        do {
            return try body()
        } catch {
            // XCTest can replace thrown errors with an InvalidTransition
            // diagnostic during teardown; retain the actual AX failure first.
            print("SETTINGS_LAYOUT_AX operation=\(operation) error=\(error)")
            if case let SidebarCleanupAXError.unavailable(status) = error {
                try hostedAppKitSkipIfAXUnavailable(status, test: self, operation: operation)
            }
            throw error
        }
    }
}

private struct ClaudeSettingsLayoutClient: NativeClaudeAccountConnecting {
    func readAccount() async throws -> NativeClaudeAccountSummary? {
        .init(authMethod: "claude.ai", subscriptionType: "pro")
    }

    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws {
        XCTFail("Settings layout must never start a login")
        throw NativeClaudeAccountError.cancelled
    }

    func disconnect() async -> Bool { true }
    func disconnectState() async -> NativeRuntimeCleanupState { .settled }
}


private struct SettingsEmptyRavenStorage: NativeDeviceLinkSecretStorage {
    func load() -> Data? { nil }
    func save(_ data: Data) {}
    func delete() {}
}

private actor M29Persistence: NativeNamedModelPersisting {
    private var document: NativeNamedModelDocument
    init(_ document: NativeNamedModelDocument) { self.document = document }
    func load() async throws -> NativeNamedModelDocument? { document }
    func replace(_ replacement: NativeNamedModelDocument, expecting prior: NativeNamedModelDocument?) async throws -> Bool {
        guard prior == document else { return false }
        document = replacement
        return true
    }
}

private struct M29Vault: NativeNamedModelCredentialVault {
    func load(_ scope: NativeNamedModelKeyScope) async throws -> String? { nil }
    func save(_ value: String?, for scope: NativeNamedModelKeyScope) async throws { throw NativeRuntimeError.cancelled }
}

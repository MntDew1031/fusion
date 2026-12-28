import XCTest
@testable import FusionMac

@MainActor final class NativeSettingsSearchTests: XCTestCase {
    private func matches(_ query: String, includeRavenSettings: Bool = true) -> [NativeSettingsSearch.Match] {
        NativeSettingsSearch.matches(query, tabs: NativeSettingsTab.allCases,
                                     includeRavenSettings: includeRavenSettings, sectionWords: { _ in "" })
    }
    private func best(_ query: String) -> NativeSetting? { NativeSettingsSearch.best(query, in: matches(query))?.setting }

    func testPlainWordsFindTheSetting() {
        for (query, setting) in [
            ("dark mode", .appearance), ("DARK", .appearance), ("change the color", .accentColor), ("colour", .accentColor),
            ("how do I turn on dark mode", .appearance), ("beta", .updateProfile), ("font", .monospacedComposer),
            ("thinking", .reasoning), ("shortcut", .keyboardShortcuts), ("dock", .appIcon), ("cookies", .websiteData),
            ("tailscale", .homeNetwork), ("context window", .modelLimits), ("password", .apiKey), ("iphone", .linkedPhones),
            ("ssh", .sshHosts), ("zsh", .shellSetup), ("mcp", .mcpServers), ("google", .searchEngine), ("daily limit", .dailyRequests)
        ] as [(String, NativeSetting)] { XCTAssertEqual(best(query), setting, query) }
        XCTAssertEqual(Set(matches("update").flatMap(\.settings)), [.updateProfile, .automaticUpdates, .checkForUpdates])
        XCTAssertEqual(matches("color").flatMap(\.settings), [.accentColor], "Nothing unrelated to color")
    }

    func testEverySettingIsFoundByItsOwnLabel() {
        for setting in NativeSetting.allCases {
            XCTAssertTrue(matches(setting.title).flatMap(\.settings).contains(setting), setting.title)
        }
    }

    func testHiddenRavenSettingsStillFindTheVisibilitySwitch() {
        XCTAssertEqual(Set(matches("Raven").flatMap(\.settings)), [.showRaven, .homeBrief, .linkedAgents])
        let hidden = matches("Raven", includeRavenSettings: false)
        XCTAssertEqual(hidden.flatMap(\.settings), [.showRaven])
        XCTAssertEqual(NativeSettingsSearch.best("Raven", in: hidden)?.setting, .showRaven)
        XCTAssertEqual(matches("hide Raven", includeRavenSettings: false).flatMap(\.settings), [.showRaven])
        XCTAssertTrue(matches("Daily Brief", includeRavenSettings: false).isEmpty)
        XCTAssertTrue(matches("Linked agents", includeRavenSettings: false).isEmpty)
    }

    func testHiddenRavenSettingsKeepUnrelatedControlsFindable() {
        for (query, setting) in [("linked phones", NativeSetting.linkedPhones), ("sync chats", .syncChats),
                                 ("completed replies", .completedReplies), ("home network", .homeNetwork)] {
            let hidden = matches(query, includeRavenSettings: false)
            XCTAssertEqual(NativeSettingsSearch.best(query, in: hidden)?.setting, setting, query)
        }
    }

    func testAnEmptySearchShowsEverySectionAndNoSettings() {
        for query in ["", "   ", "?"] {
            XCTAssertEqual(matches(query), NativeSettingsTab.allCases.map { .init(tab: $0, settings: []) })
            XCTAssertNil(NativeSettingsSearch.best(query, in: matches(query)))
        }
        XCTAssertTrue(matches("zebra crossing").isEmpty)
    }

    func testReturnOpensASectionWhenItsNameWasTyped() {
        let found = NativeSettingsSearch.best("notifications", in: matches("notifications"))
        XCTAssertEqual(found?.tab, .notifications)
        XCTAssertNil(found?.setting)
    }

    func testAMissingSettingSaysWhyInsteadOfDoingNothing() async throws {
        let reveal = NativeSettingsReveal()
        reveal.show(.syncChats)
        var scrolled: [NativeSetting] = []
        await reveal.perform(try XCTUnwrap(reveal.request)) { scrolled.append($0) }
        XCTAssertEqual(reveal.missing, .syncChats)
        XCTAssertTrue(scrolled.isEmpty)
        XCTAssertNotNil(NativeSetting.syncChats.requirement)
        reveal.clear()
        XCTAssertNil(reveal.missing)
    }
}

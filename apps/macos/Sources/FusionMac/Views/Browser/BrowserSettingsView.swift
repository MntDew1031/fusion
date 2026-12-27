import SwiftUI

struct BrowserSettingsView: View {
    @AppStorage(BrowserSearchEngine.preferenceKey) private var searchEngine = BrowserSearchEngine.duckDuckGo.rawValue
    @State private var sitePreferences = BrowserSitePreferences.shared
    let profileID: String

    var body: some View {
        Picker("Search engine", selection: $searchEngine) {
            ForEach(BrowserSearchEngine.allCases) { engine in
                Text(engine.title).tag(engine.rawValue)
            }
        }
        .accessibilityHint("Used when the browser address field contains search words instead of a web address.")
        .settingsAnchor(.searchEngine)

        Picker("Website data", selection: Binding(
            get: { sitePreferences.dataMode(for: profileID) },
            set: { sitePreferences.setDataMode($0, for: profileID) }
        )) {
            ForEach(BrowserDataMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .settingsAnchor(.websiteData)
        Text("Private clears website cookies and storage when Fusion closes. Keep website data saves them for this browser profile. The choice applies to new tabs; close and reopen existing tabs to switch them. Agent access is never restored after restart.")
            .font(.caption)
            .foregroundStyle(.secondary)

        if sitePreferences.savedOrigins(for: profileID).isEmpty {
            Text("No saved site permissions.")
                .foregroundStyle(.secondary)
        } else {
            ForEach(sitePreferences.savedOrigins(for: profileID), id: \.self) { origin in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(origin).textSelection(.enabled)
                        Text(sitePreferences.decisions(for: origin, profileID: profileID)
                            .map { "\($0.0.title): \($0.1.rawValue.capitalized)" }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Reset") { sitePreferences.reset(origin: origin, profileID: profileID) }
                        .accessibilityLabel("Reset permissions for \(origin)")
                }
            }
        }
    }
}

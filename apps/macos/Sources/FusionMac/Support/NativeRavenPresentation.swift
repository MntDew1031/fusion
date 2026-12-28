import Foundation

enum NativeRavenSidebarDestination: Equatable {
    case account, paired

    @MainActor static func visible(
        paired: NativeRavenController?,
        account: NativeAccountRavenController?,
        connection: NativeConnectionStore?
    ) -> Self? {
        guard paired?.ravenVisibilityEnabled != false else { return nil }
        let credential = connection?.connected?.credentialKey
        let cached = connection?.ravenIdentity.showsCachedIdentity(for: credential) == true
        if let account, (account.presentationMatches(credential) || cached),
           account.offersAccountChat(pairedRavenIsLinked: paired?.isLinked == true, hasCachedIdentity: cached) {
            return .account
        }
        if paired?.shouldShowInSidebar(
            advertisesRavenCapability: connection?.hostedSession?.advertisesDeviceLinkRaven == true) == true {
            return .paired
        }
        return nil
    }
}

enum NativeRavenDestinationLink: Equatable {
    case raven, home

    init?(url: URL) {
        // Only exact internal navigation links share the app's existing URL
        // scheme. The sign-in callback and all other URLs stay with their handlers.
        switch url.absoluteString {
        case "com.obsidian-raven.fusion.mac.dev://raven": self = .raven
        case "com.obsidian-raven.fusion.mac.dev://raven/home": self = .home
        default: return nil
        }
    }
}

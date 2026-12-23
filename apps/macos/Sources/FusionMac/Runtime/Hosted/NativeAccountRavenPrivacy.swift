import Foundation

enum NativeAccountRavenPrivacyLocality: String, Sendable, Equatable {
    case local, remote
}

struct NativeAccountRavenPrivacyRoute: Sendable, Equatable {
    let agentID: String
    let id: String
    let label: String
    let provider: String
    let locality: NativeAccountRavenPrivacyLocality
    let destinationId: String
    let routeRevision: String
    /// Says nothing about where a message goes, so a change is not a new route.
    var readsPictures = false
}

struct NativeAccountRavenPrivacyAgent: Sendable, Equatable {
    let id: String
    let name: String
    let status: NativeAccountRavenAgent.Status
    let models: [NativeAccountRavenPrivacyRoute]
    let defaultModelId: String?
    var acceptsAttachments = false
}

struct NativeAccountRavenPrivacyReview: Sendable, Equatable {
    struct Thread: Sendable, Equatable {
        let chatId: UUID
        let generation: String
        let headSequence: Int
    }
    struct Context: Sendable, Equatable {
        let enabled: Bool
        let revision: Int
    }
    let sessionScope: String
    let thread: Thread
    let context: Context
    let agents: [NativeAccountRavenPrivacyAgent]

    var catalog: [NativeAccountRavenAgent] {
        agents.map { agent in
            NativeAccountRavenAgent(id: agent.id, name: agent.name, status: agent.status,
                models: agent.models.map { .init(id: $0.id, name: $0.label, provider: $0.provider) },
                defaultModelID: agent.defaultModelId,
                localityByModelID: Dictionary(uniqueKeysWithValues: agent.models.map { ($0.id, $0.locality.rawValue) }))
        }
    }
}

struct NativeAccountRavenPrivacyChoices: Sendable, Equatable {
    var syncedContext = false
    var priorLocal = false
    var priorOtherProviders = false
    /// Files from earlier messages to include in this send, by ID.
    var earlierFiles: [String] = []
}

struct NativeAccountRavenPrivacyStartReview: Sendable {
    let review: NativeAccountRavenPrivacyReview
    let route: NativeAccountRavenPrivacyRoute
    let choices: NativeAccountRavenPrivacyChoices

    init(review: NativeAccountRavenPrivacyReview, route: NativeAccountRavenPrivacyRoute,
         choices: NativeAccountRavenPrivacyChoices = .init()) {
        self.review = review
        self.route = route
        self.choices = choices
    }
}

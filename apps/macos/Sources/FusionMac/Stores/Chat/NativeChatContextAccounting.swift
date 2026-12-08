import Foundation

/// Observable record of what one local send actually put in front of the model.
///
/// This is descriptive only. It carries no filesystem handle, workspace grant,
/// command approval or tool receipt, and nothing reads it back as model input;
/// it exists so context pressure, retained history, omitted history and
/// checkpoint use are visible instead of implicit.
struct NativeChatContextAccounting: Equatable, Sendable {
    /// Why a send carried no plan. Each case is a distinct, honest state rather
    /// than a single "unavailable", so a silent fallback cannot hide behind one.
    enum Unplanned: String, Equatable, Sendable {
        /// Subscription providers deliberately keep the existing projection.
        case subscriptionProvider
        /// The planner could not account for the projection, so the exact
        /// existing history was sent unchanged. Context accounting is absent for
        /// this send; the conversation is not affected.
        case projectionMismatch
        /// The planner refused outright and the send fails.
        ///
        /// Recorded for completeness, but never published today: such a send
        /// throws while the request is still being built, long before it is
        /// dispatched, and accounting is only published once the runtime has
        /// accepted a request. The refusal reaches the user as the send's error
        /// message instead. Do not read its absence as "no refusal happened".
        case plannerRefused
    }

    /// Identity of the dispatched request this describes.
    ///
    /// Identifies the originating request: the pane has no
    /// notification when the selected provider or model changes, so a reader must
    /// be able to see which request, provider and model these numbers came from
    /// rather than assuming they describe whatever is selected now.
    struct Dispatch: Equatable, Sendable {
        let requestID: String
        let providerID: String
        let modelID: String
    }

    /// Required, not optional: an unattributed record would defeat the reason this
    /// exists, and the implicit memberwise initializer would have admitted one.
    let dispatch: Dispatch
    let capacityPolicy: NativeChatContextBudgetPolicy.Resolution?
    let budget: NativeChatContextBudget?
    let measurements: NativeChatContextMeasurements?
    let retainedSourceMessageCount: Int
    let omittedSourceMessageCount: Int
    let usedCheckpoint: Bool
    let retrievedContextCount: Int
    let sourceRecallUnavailable: Bool
    let unplanned: Unplanned?
    private(set) var subscriptionSummaryAdmissions = 0
    private(set) var subscriptionReceiptCount: Int?

    func recordingSubscriptionPreparation(admissions: Int, purpose: NativeSubscriptionRequestPurpose?) -> Self {
        var result = self
        result.subscriptionSummaryAdmissions = admissions
        if let purpose, case .archiveConversation(let evidence) = purpose {
            result.subscriptionReceiptCount = evidence.mandatoryReceiptCount
        }
        return result
    }

    var grantsToolAuthority: Bool { false }

    /// True when history was reduced to fit the budget. Distinct from
    /// `usedCheckpoint`: a send can omit history without any checkpoint existing.
    var omittedHistory: Bool { omittedSourceMessageCount > 0 }

    static func planned(_ plan: NativeChatContextPlan, dispatch: Dispatch,
                        capacityPolicy: NativeChatContextBudgetPolicy.Resolution? = nil) -> Self {
        Self(
            dispatch: dispatch,
            capacityPolicy: capacityPolicy,
            budget: plan.budget,
            measurements: plan.measurements,
            retainedSourceMessageCount: plan.retainedSourceMessageIDs.count,
            omittedSourceMessageCount: plan.omittedSourceMessageIDs.count,
            usedCheckpoint: plan.checkpoint != nil,
            retrievedContextCount: plan.retrievedContext.count,
            unplanned: nil
        )
    }

    /// Construction stays in the two factories, which require dispatch identity
    /// and copy budget attribution from the supplied plan.
    private init(
        dispatch: Dispatch,
        capacityPolicy: NativeChatContextBudgetPolicy.Resolution?,
        budget: NativeChatContextBudget?,
        measurements: NativeChatContextMeasurements?,
        retainedSourceMessageCount: Int,
        omittedSourceMessageCount: Int,
        usedCheckpoint: Bool,
        retrievedContextCount: Int,
        sourceRecallUnavailable: Bool = false,
        unplanned: Unplanned?
    ) {
        self.capacityPolicy = capacityPolicy
        self.dispatch = dispatch
        self.budget = budget
        self.measurements = measurements
        self.retainedSourceMessageCount = retainedSourceMessageCount
        self.omittedSourceMessageCount = omittedSourceMessageCount
        self.usedCheckpoint = usedCheckpoint
        self.retrievedContextCount = retrievedContextCount
        self.sourceRecallUnavailable = sourceRecallUnavailable
        self.unplanned = unplanned
    }

    static func notPlanned(reason: Unplanned, dispatch: Dispatch,
                           capacityPolicy: NativeChatContextBudgetPolicy.Resolution? = nil) -> Self {
        Self(
            dispatch: dispatch,
            capacityPolicy: capacityPolicy,
            budget: nil,
            measurements: nil,
            retainedSourceMessageCount: 0,
            omittedSourceMessageCount: 0,
            usedCheckpoint: false,
            retrievedContextCount: 0,
            unplanned: reason
        )
    }

    static func folder(history: [NativeChatHistoryMessage], prompt: String,
                       tailMessages: Int, coveredMessages: Int, dispatch: Dispatch,
                       capacityPolicy: NativeChatContextBudgetPolicy.Resolution?) -> Self {
        Self(dispatch: dispatch, capacityPolicy: capacityPolicy,
            budget: capacityPolicy?.budget ?? .nativeDefault,
            measurements: .init(contents: history.map(\.content) + [prompt]),
            retainedSourceMessageCount: tailMessages, omittedSourceMessageCount: coveredMessages,
            usedCheckpoint: coveredMessages > 0, retrievedContextCount: 0, unplanned: nil)
    }
}

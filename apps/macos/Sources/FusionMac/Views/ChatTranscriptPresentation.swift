import Observation
import SwiftUI

struct ChatTranscriptScrollSignal: Equatable {
    let transcriptRevision: UInt64
    let streamingRevision: UInt64
    let hasError: Bool
}

/// Geometry and pending scroll bookkeeping do not invalidate the transcript.
@MainActor
@Observable
final class ChatTranscriptScrollState {
    private(set) var isFollowing = true
    private(set) var localSendRequest: ChatTranscriptFollowController.ScrollRequest?
    @ObservationIgnored var viewportHeight: CGFloat?
    @ObservationIgnored var bottomPosition: CGFloat?
    @ObservationIgnored private var controller = ChatTranscriptFollowController()

    func followLocalSend() {
        localSendRequest = update { $0.returnToLatest() }
    }

    func update<T>(_ action: (inout ChatTranscriptFollowController) -> T) -> T {
        let result = action(&controller)
        if isFollowing != controller.isFollowing { isFollowing = controller.isFollowing }
        return result
    }
}

enum ChatScrollInputIntent: Equatable {
    case none
    case awayFromLatest
    case towardLatest
}

enum ChatScrollbarInputPart: Equatable {
    case none
    case decrement
    case increment
    case knob
}

/// Pure classification keeps AppKit at the input boundary and makes the
/// admission rules deterministic. AppKit's scrollingDeltaY is positive when
/// the document moves toward its beginning and negative toward its end.
enum ChatScrollInputClassifier {
    private static let minimumWheelDelta: CGFloat = 0.01

    static func wheel(horizontal: CGFloat, vertical: CGFloat) -> ChatScrollInputIntent {
        let horizontalMagnitude = abs(horizontal)
        let verticalMagnitude = abs(vertical)
        guard verticalMagnitude > minimumWheelDelta,
              verticalMagnitude > horizontalMagnitude else { return .none }
        return vertical > 0 ? .awayFromLatest : .towardLatest
    }

    static func keyboard(
        keyCode: UInt16,
        shift: Bool = false,
        command: Bool = false
    ) -> ChatScrollInputIntent {
        guard !command else { return .none }
        switch keyCode {
        case 115, 116, 126: // Home, Page Up, Up Arrow
            return .awayFromLatest
        case 119, 121, 125: // End, Page Down, Down Arrow
            return .towardLatest
        case 49: // Space / Shift-Space
            return shift ? .awayFromLatest : .towardLatest
        default:
            return .none
        }
    }

    static func scrollbar(_ part: ChatScrollbarInputPart) -> ChatScrollInputIntent {
        switch part {
        case .decrement, .knob: .awayFromLatest
        case .increment: .towardLatest
        case .none: .none
        }
    }

    static func shouldBegin(_ intent: ChatScrollInputIntent, isNearLatest: Bool) -> Bool {
        switch intent {
        case .awayFromLatest: true
        case .towardLatest: !isNearLatest
        case .none: false
        }
    }
}

enum ChatTranscriptFollowPolicy {
    static let latestThreshold: CGFloat = 80

    static func isNearLatest(bottomPosition: CGFloat, viewportHeight: CGFloat) -> Bool {
        viewportHeight > 0 && bottomPosition <= viewportHeight + latestThreshold
    }
}

enum ChatScrollPositionMetrics {
    static func isNearLatest(
        verticalScrollerValue: Double,
        documentHeight: CGFloat,
        viewportHeight: CGFloat
    ) -> Bool {
        guard viewportHeight > 0 else { return false }
        let scrollableHeight = max(0, documentHeight - viewportHeight)
        guard scrollableHeight > 0 else { return true }
        let normalizedValue = min(1, max(0, verticalScrollerValue))
        return (1 - normalizedValue) * scrollableHeight <= ChatTranscriptFollowPolicy.latestThreshold
    }
}

struct ChatTranscriptFollowController {
    struct ScrollRequest: Equatable {
        fileprivate let identifier: Int
        fileprivate let userIntentGeneration: Int
    }

    private(set) var isFollowing = true
    private var observedSignal: ChatTranscriptScrollSignal?
    private var awaitingRequestedScroll = false
    private var userScrollActive = false
    private var userIntentGeneration = 0
    private var nextRequestIdentifier = 0
    private var latestRequest: ScrollRequest?
    private var wasNearLatestAtUserAdmission = false
    private var userGestureGeometryWasObserved = false
    private var userGestureIsNearLatest = false

    /// Returns true exactly when this content transition should request a
    /// scroll. The signal is also checked by `observeGeometry`, so correctness
    /// does not depend on which SwiftUI callback arrives first.
    mutating func observeContent(_ signal: ChatTranscriptScrollSignal) -> ScrollRequest? {
        guard signal != observedSignal else { return nil }
        observedSignal = signal
        guard isFollowing, !userScrollActive else { return nil }
        awaitingRequestedScroll = true
        return makeScrollRequest()
    }

    /// Returns true when geometry exposed a content transition before
    /// `onChange`. While a requested scroll is settling, a temporarily distant
    /// bottom is content growth—not evidence that the user scrolled away.
    mutating func observeGeometry(
        bottomPosition: CGFloat,
        viewportHeight: CGFloat,
        signal: ChatTranscriptScrollSignal
    ) -> ScrollRequest? {
        let isNear = ChatTranscriptFollowPolicy.isNearLatest(
            bottomPosition: bottomPosition,
            viewportHeight: viewportHeight
        )
        if signal != observedSignal {
            observedSignal = signal
            if isFollowing, !userScrollActive {
                awaitingRequestedScroll = !isNear
                return makeScrollRequest()
            }
        }
        if userScrollActive {
            // Geometry can still reflect an older queued scroll or content
            // growth. Explicit input wins until that gesture settles.
            userGestureGeometryWasObserved = true
            userGestureIsNearLatest = isNear
            isFollowing = false
            return nil
        }
        if awaitingRequestedScroll {
            if isNear { awaitingRequestedScroll = false }
            return nil
        }
        // A distant preference position is ambiguous without admitted input:
        // SwiftUI can publish the old/current signal's geometry after the
        // streaming text grows but before Observation publishes the next
        // content revision. Only explicit user input may turn following off.
        // Near-latest is unambiguous and may settle/re-admit following.
        if isNear { isFollowing = true }
        return nil
    }

    /// Invalidates every queued programmatic request synchronously. Continuing
    /// model deltas cannot re-enable following during the explicit gesture.
    mutating func beginUserScroll(bottomPosition: CGFloat, viewportHeight: CGFloat) {
        if !userScrollActive {
            wasNearLatestAtUserAdmission = ChatTranscriptFollowPolicy.isNearLatest(
                bottomPosition: bottomPosition,
                viewportHeight: viewportHeight
            )
            userGestureGeometryWasObserved = false
            userGestureIsNearLatest = false
        }
        userIntentGeneration += 1
        latestRequest = nil
        awaitingRequestedScroll = false
        userScrollActive = true
        isFollowing = false
    }

    /// Loading earlier history is explicit navigation away from the latest
    /// message. Invalidate queued follow requests without pretending a native
    /// scroll gesture is still active, so prepended content cannot jump back to
    /// the bottom when its transcript revision arrives.
    mutating func preservePositionForEarlierContent() {
        userIntentGeneration += 1
        latestRequest = nil
        awaitingRequestedScroll = false
        userScrollActive = false
        isFollowing = false
    }

    /// A new conversation starts with its own follow-to-latest intent.
    mutating func resetForSelection(_ signal: ChatTranscriptScrollSignal) -> ScrollRequest? {
        self = Self()
        return observeContent(signal)
    }

    /// A settled gesture that did not move the viewport away from latest may
    /// resume following. If it moved away, user intent remains pinned off.
    mutating func endUserScroll() {
        guard userScrollActive else { return }
        userScrollActive = false
        isFollowing = userGestureGeometryWasObserved
            ? userGestureIsNearLatest
            : wasNearLatestAtUserAdmission
        awaitingRequestedScroll = false
    }

    /// Native clip-view changes are the source of truth for user-driven
    /// scrollbar/keyboard/AX movement. They can arrive after an input debounce
    /// even when SwiftUI preference geometry does not re-emit.
    mutating func observePhysicalScrollPosition(isNearLatest: Bool) {
        if userScrollActive {
            userGestureGeometryWasObserved = true
            userGestureIsNearLatest = isNearLatest
            return
        }
        if awaitingRequestedScroll {
            if isNearLatest { awaitingRequestedScroll = false }
            return
        }
        // A distant native position is ambiguous without admitted input:
        // streaming content growth also moves the document bottom away from
        // the viewport. Near-latest is unambiguous and may always re-admit
        // following after a user manually returns to the physical bottom.
        if isNearLatest { isFollowing = true }
    }

    mutating func returnToLatest() -> ScrollRequest {
        userIntentGeneration += 1
        userScrollActive = false
        userGestureGeometryWasObserved = false
        isFollowing = true
        awaitingRequestedScroll = true
        return makeScrollRequest()
    }

    /// Consuming at dispatch time—not enqueue time—is what closes the race
    /// where user input arrives between a delta and its queued `scrollTo`.
    mutating func consume(_ request: ScrollRequest) -> Bool {
        guard !userScrollActive, isFollowing, latestRequest == request,
              request.userIntentGeneration == userIntentGeneration else { return false }
        latestRequest = nil
        return true
    }

    private mutating func makeScrollRequest() -> ScrollRequest {
        nextRequestIdentifier += 1
        let request = ScrollRequest(
            identifier: nextRequestIdentifier,
            userIntentGeneration: userIntentGeneration
        )
        latestRequest = request
        return request
    }
}

struct ChatTranscriptBottomPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        if let next = nextValue() { value = next }
    }
}

struct ChatTranscriptViewportPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        if let next = nextValue() { value = next }
    }
}

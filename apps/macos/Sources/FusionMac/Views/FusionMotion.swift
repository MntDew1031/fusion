import SwiftUI

enum FusionMotion {
    static let enterDuration: TimeInterval = 0.20
    static let exitDuration: TimeInterval = 0.13

    static func animation(entering: Bool, reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        return .smooth(duration: entering ? enterDuration : exitDuration)
    }

    static func symbolTransition(reduceMotion: Bool) -> ContentTransition {
        reduceMotion ? .identity : .symbolEffect(.replace)
    }

    static let reveal: AnyTransition = .asymmetric(
        insertion: .opacity.combined(with: .offset(y: -4)),
        removal: .opacity
    )
}

private struct FusionMotionDisabledKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var fusionMotionDisabled: Bool {
        get { self[FusionMotionDisabledKey.self] }
        set { self[FusionMotionDisabledKey.self] = newValue }
    }

    var fusionReduceMotion: Bool { accessibilityReduceMotion || fusionMotionDisabled }
}

struct FusionMotionPresence<Content: View>: View {
    let isPresented: Bool
    @ViewBuilder var content: () -> Content
    @Environment(\.fusionReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if isPresented {
                content().transition(reduceMotion ? .identity : FusionMotion.reveal)
            }
        }
        .animation(FusionMotion.animation(entering: isPresented, reduceMotion: reduceMotion), value: isPresented)
    }
}

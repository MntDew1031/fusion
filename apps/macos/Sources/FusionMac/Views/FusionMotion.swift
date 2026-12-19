import AppKit
import os
import SwiftUI

/// Central motion timing, curves, transitions, and Reduce Motion resolution.
/// All interactive micro-interaction durations remain inside 150–350 ms and
/// collapse to instant state changes whenever Reduce Motion is enabled.
enum FusionMotion {
    static let feedbackDuration: TimeInterval = 0.16
    static let enterDuration: TimeInterval = 0.24
    static let exitDuration: TimeInterval = 0.16
    static let toastEnterDuration: TimeInterval = 0.30
    static let toastExitDuration: TimeInterval = 0.16
    static let shakeDuration: TimeInterval = 0.35

    private static let systemReduceMotionState = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    private static let systemReduceMotionOverrideState = OSAllocatedUnfairLock<Bool?>(initialState: nil)

    /// Allows deterministic tests to simulate NSWorkspace Reduce Motion without mutating host preferences.
    static var systemReduceMotionOverride: Bool? {
        get { systemReduceMotionOverrideState.withLock { $0 } }
        set { systemReduceMotionOverrideState.withLock { $0 = newValue } }
    }

    static var isSystemReduceMotionEnabled: Bool {
        if let override = systemReduceMotionOverrideState.withLock({ $0 }) {
            return override
        }
        if Thread.isMainThread {
            let current = MainActor.assumeIsolated {
                FusionReduceMotionMonitor.shared.refresh()
            }
            systemReduceMotionState.withLock { $0 = current }
            return current
        }
        return systemReduceMotionState.withLock { $0 } ?? false
    }

    static func updateCachedSystemReduceMotion(_ value: Bool) {
        systemReduceMotionState.withLock { $0 = value }
    }

    static func resolveReduceMotion(accessibility: Bool, disabled: Bool, workspace: Bool) -> Bool {
        accessibility || disabled || workspace
    }

    static func animation(entering: Bool, reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        return entering
            ? .timingCurve(0.16, 1, 0.3, 1, duration: enterDuration)
            : .easeIn(duration: exitDuration)
    }

    static func toastAnimation(entering: Bool, reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        return entering
            ? .timingCurve(0.16, 1, 0.3, 1, duration: toastEnterDuration)
            : .easeIn(duration: toastExitDuration)
    }

    static func feedbackAnimation(reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        return .easeOut(duration: feedbackDuration)
    }

    static func spring(reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        return .snappy(duration: 0.26, extraBounce: 0.04)
    }

    static func symbolTransition(reduceMotion: Bool) -> ContentTransition {
        reduceMotion ? .identity : .symbolEffect(.replace)
    }

    static let reveal: AnyTransition = .asymmetric(
        insertion: .opacity.combined(with: .offset(y: -4)),
        removal: .opacity
    )

    static let toastReveal: AnyTransition = .asymmetric(
        insertion: .opacity.combined(with: .offset(y: -8)),
        removal: .opacity.combined(with: .offset(y: -4))
    )

    static func menuGrow(anchor: UnitPoint = .top, reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .identity }
        return .asymmetric(
            insertion: .opacity.combined(with: .scale(scale: 0.94, anchor: anchor)),
            removal: .opacity.combined(with: .scale(scale: 0.97, anchor: anchor))
        )
    }

    static func messageArrival(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .identity }
        return .opacity
            .combined(with: .offset(y: 8))
            .combined(with: .scale(scale: 0.985, anchor: .bottom))
    }

    static func iconSwap(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .identity }
        return .modifier(
            active: FusionBlurScaleModifier(scale: 0.75, blur: 4, opacity: 0),
            identity: FusionBlurScaleModifier(scale: 1, blur: 0, opacity: 1)
        )
    }

    /// Soft blur + opacity transition for inline status text changes.
    static func textBlurSwap(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .identity }
        return .modifier(
            active: FusionBlurScaleModifier(scale: 0.98, blur: 3, opacity: 0),
            identity: FusionBlurScaleModifier(scale: 1, blur: 0, opacity: 1)
        )
    }

    /// Quick fade and vertical collapse when a row is removed from a stack.
    static func rowCollapse(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .identity }
        return .asymmetric(
            insertion: .opacity.combined(with: .scale(scale: 0.98, anchor: .top)),
            removal: .opacity.combined(with: .scale(scale: 0.96, anchor: .top)).combined(with: .offset(y: -4))
        )
    }
}

/// Observes NSWorkspace Reduce Motion changes so AppKit-backed views stay in sync.
@Observable @MainActor
final class FusionReduceMotionMonitor {
    static let shared = FusionReduceMotionMonitor()

    private(set) var isEnabled: Bool
    @ObservationIgnored private var observer: NSObjectProtocol?

    private init() {
        let initial = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        self.isEnabled = initial
        FusionMotion.updateCachedSystemReduceMotion(initial)
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.refresh()
            }
        }
    }

    @discardableResult
    func refresh() -> Bool {
        let current = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if isEnabled != current {
            isEnabled = current
        }
        FusionMotion.updateCachedSystemReduceMotion(current)
        return current
    }
}

private struct FusionMotionDisabledKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var fusionMotionDisabled: Bool {
        get { self[FusionMotionDisabledKey.self] }
        set { self[FusionMotionDisabledKey.self] = newValue }
    }

    var fusionReduceMotion: Bool {
        FusionMotion.resolveReduceMotion(
            accessibility: accessibilityReduceMotion,
            disabled: fusionMotionDisabled,
            workspace: FusionMotion.isSystemReduceMotionEnabled
        )
    }
}

/// Presents or dismisses inline overlays, notices, and banners with Reduce Motion support.
struct FusionMotionPresence<Content: View>: View {
    enum Style {
        case standard
        case toast
    }

    let isPresented: Bool
    var style: Style = .standard
    @ViewBuilder var content: () -> Content
    @Environment(\.fusionReduceMotion) private var reduceMotion

    var body: some View {
        let transition: AnyTransition = {
            guard !reduceMotion else { return .identity }
            return style == .toast ? FusionMotion.toastReveal : FusionMotion.reveal
        }()
        let animation: Animation? = style == .toast
            ? FusionMotion.toastAnimation(entering: isPresented, reduceMotion: reduceMotion)
            : FusionMotion.animation(entering: isPresented, reduceMotion: reduceMotion)
        Group {
            if isPresented {
                content().transition(transition)
            }
        }
        .animation(animation, value: isPresented)
    }
}

private struct FusionBlurScaleModifier: ViewModifier {
    let scale: CGFloat
    let blur: CGFloat
    let opacity: Double

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale)
            .blur(radius: blur)
            .opacity(opacity)
    }
}

/// Swaps between SF Symbols with combined opacity, scale (0.75 -> 1), and soft blur (4 -> 0).
struct FusionIconSwapView: View {
    let systemName: String
    var font: Font? = nil
    let reduceMotion: Bool

    var body: some View {
        ZStack {
            Image(systemName: systemName)
                .font(font)
                .id(systemName)
                .transition(FusionMotion.iconSwap(reduceMotion: reduceMotion))
        }
        .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: systemName)
    }
}

/// Decaying horizontal shake for invalid inputs or error feedback (smaller final oscillation).
struct FusionErrorShakeEffect: GeometryEffect {
    static let keyframes: [CGFloat] = [0, -8, 8, -5, 5, -2, 0]

    var animatableData: CGFloat
    let reduceMotion: Bool

    static func offset(for progress: CGFloat, reduceMotion: Bool = false) -> CGFloat {
        guard !reduceMotion else { return 0 }
        let clamped = min(max(progress, 0), 1)
        let segmentCount = keyframes.count - 1
        guard segmentCount > 0 else { return 0 }
        let scaled = clamped * CGFloat(segmentCount)
        let index = min(Int(scaled), segmentCount - 1)
        let fraction = scaled - CGFloat(index)
        let start = keyframes[index]
        let end = keyframes[index + 1]
        return start + (end - start) * fraction
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        guard !reduceMotion else { return ProjectionTransform(.identity) }
        let progress = animatableData - floor(animatableData)
        let dx = Self.offset(for: progress, reduceMotion: false)
        return ProjectionTransform(CGAffineTransform(translationX: dx, y: 0))
    }
}

private struct FusionErrorShakeModifier: ViewModifier {
    let trigger: Int
    @Environment(\.fusionReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .modifier(FusionErrorShakeEffect(animatableData: CGFloat(trigger), reduceMotion: reduceMotion))
            .animation(reduceMotion ? nil : .linear(duration: FusionMotion.shakeDuration), value: trigger)
    }
}

/// Soft-edged, continuous left-to-right gradient shimmer masked to active status text.
private struct FusionShimmerTextModifier: ViewModifier {
    let isActive: Bool
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var sweeping = false

    func body(content: Content) -> some View {
        if isActive && !reduceMotion {
            content
                .opacity(0.68)
                .overlay {
                    GeometryReader { geometry in
                        let span = max(geometry.size.width * 1.4, 48)
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: Spectrum.text.opacity(0.18), location: 0.30),
                                .init(color: Spectrum.text.opacity(0.58), location: 0.50),
                                .init(color: Spectrum.text.opacity(0.18), location: 0.70),
                                .init(color: .clear, location: 1.0),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: span)
                        .offset(x: sweeping ? geometry.size.width + span * 0.25 : -span * 1.25)
                        .onAppear {
                            sweeping = false
                            withAnimation(.linear(duration: 1.6).repeatForever(autoreverses: false)) {
                                sweeping = true
                            }
                        }
                        .onDisappear { sweeping = false }
                    }
                    .mask { content }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
        } else {
            content
        }
    }
}

/// Subtly reveals newly arriving chat messages without animating initial thread load.
private struct FusionMessageArrivalModifier: ViewModifier {
    let shouldAnimate: Bool
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var appeared: Bool

    init(shouldAnimate: Bool) {
        self.shouldAnimate = shouldAnimate
        _appeared = State(initialValue: !shouldAnimate)
    }

    func body(content: Content) -> some View {
        let visible = appeared || reduceMotion || !shouldAnimate
        content
            .opacity(visible ? 1 : 0)
            .offset(y: visible ? 0 : 8)
            .scaleEffect(visible ? 1 : 0.985, anchor: .bottom)
            .onAppear {
                guard shouldAnimate, !appeared else { return }
                if reduceMotion {
                    appeared = true
                } else {
                    withAnimation(FusionMotion.animation(entering: true, reduceMotion: false)) {
                        appeared = true
                    }
                }
            }
    }
}

/// Tracks whether the user is navigating via keyboard so focus rings appear only
/// for keyboard focus and never stack or flash on mouse click.
@Observable @MainActor
final class FusionKeyboardFocusMonitor {
    static let shared = FusionKeyboardFocusMonitor()

    private(set) var isKeyboardNavigationActive = false
    @ObservationIgnored private var monitor: Any?

    private init() {
        guard NSApp != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            let type = event.type
            let keyCode = type == .keyDown ? event.keyCode : 0
            let modifiers = event.modifierFlags
            DispatchQueue.main.async { [weak self] in
                self?.handleEvent(type: type, keyCode: keyCode, modifiers: modifiers)
            }
            return event
        }
    }

    func handle(_ event: NSEvent) {
        handleEvent(type: event.type,
                    keyCode: event.type == .keyDown ? event.keyCode : 0,
                    modifiers: event.modifierFlags)
    }

    private func handleEvent(type: NSEvent.EventType, keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            recordPointerInput()
        case .keyDown:
            if Self.isNavigationKeyEvent(keyCode: keyCode, modifiers: modifiers) {
                recordKeyboardNavigation()
            }
        default:
            break
        }
    }

    func recordPointerInput() {
        if isKeyboardNavigationActive {
            isKeyboardNavigationActive = false
        }
    }

    func recordKeyboardNavigation() {
        if !isKeyboardNavigationActive {
            isKeyboardNavigationActive = true
        }
    }

    static func isNavigationKeyEvent(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        // Tab and arrow keys move keyboard focus; Escape dismisses rather than revealing a focus ring.
        if keyCode == 48 || (123...126).contains(keyCode) {
            return true
        }
        let commandOrControl = modifiers.intersection([.command, .control])
        return !commandOrControl.isEmpty
    }
}

private struct FusionKeyboardFocusRingModifier: ViewModifier {
    let isFocused: Bool
    let cornerRadius: CGFloat
    let lineWidth: CGFloat
    let isCircular: Bool
    @Environment(\.fusionReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let isVisible = isFocused && FusionKeyboardFocusMonitor.shared.isKeyboardNavigationActive
        content.overlay {
            if isVisible {
                Group {
                    if isCircular {
                        Circle().strokeBorder(Spectrum.focus, lineWidth: lineWidth)
                    } else {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(Spectrum.focus, lineWidth: lineWidth)
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}

/// Tactile hover-and-press button style for compact icon and row controls.
struct FusionInteractiveSurfaceButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = Spectrum.Radius.md
    var hoverColor: Color = Spectrum.interactive
    var pressedScale: CGFloat = 0.96

    func makeBody(configuration: Configuration) -> some View {
        Target(configuration: configuration, cornerRadius: cornerRadius,
               hoverColor: hoverColor, pressedScale: pressedScale)
    }

    private struct Target: View {
        let configuration: Configuration
        let cornerRadius: CGFloat
        let hoverColor: Color
        let pressedScale: CGFloat
        @Environment(\.fusionReduceMotion) private var reduceMotion
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .background(
                    (isHovered || configuration.isPressed) ? hoverColor : Color.clear,
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
                .scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1)
                .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: isHovered)
                .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: configuration.isPressed)
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .onHover { isHovered = $0 }
        }
    }
}

extension View {
    func fusionErrorShake(trigger: Int) -> some View {
        modifier(FusionErrorShakeModifier(trigger: trigger))
    }

    func fusionShimmerText(isActive: Bool) -> some View {
        modifier(FusionShimmerTextModifier(isActive: isActive))
    }

    func fusionMessageArrival(shouldAnimate: Bool) -> some View {
        modifier(FusionMessageArrivalModifier(shouldAnimate: shouldAnimate))
    }

    func fusionKeyboardFocusRing(
        isFocused: Bool,
        cornerRadius: CGFloat = Spectrum.Radius.md,
        lineWidth: CGFloat = 2,
        isCircular: Bool = false
    ) -> some View {
        modifier(FusionKeyboardFocusRingModifier(
            isFocused: isFocused,
            cornerRadius: cornerRadius,
            lineWidth: lineWidth,
            isCircular: isCircular
        ))
    }
}

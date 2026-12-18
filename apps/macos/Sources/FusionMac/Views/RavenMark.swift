import SwiftUI

/// Renders the exact 32×32 Raven mark from `plans/raven-logo/raven-mark.svg`,
/// colored with `Spectrum.wordmarkAccent` (`#6844B0` light / `#A78BFA` dark) by default.
struct RavenMarkShape: Shape {
    private static let points: [(CGFloat, CGFloat)] = [
        (1, 5), (9, 8.25), (13.5, 13), (13.75, 8.75), (15.5, 6), (18.25, 5.5),
        (20, 6.5), (21.5, 8.25), (21.25, 9.75), (20, 8.75), (18.75, 9.5), (18.5, 13),
        (23, 8.25), (31, 5), (27.75, 13), (23.75, 15.5), (25, 16.25), (19.25, 19.5),
        (22, 23.75), (18.75, 23.25), (16, 28.5), (13.25, 23.25), (10, 23.75),
        (12.75, 19.5), (7, 16.25), (8.25, 15.5), (4.25, 13),
    ]

    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let originX = rect.midX - side / 2
        let originY = rect.midY - side / 2
        let scale = side / 32
        var path = Path()
        for (index, point) in Self.points.enumerated() {
            let mapped = CGPoint(x: originX + point.0 * scale, y: originY + point.1 * scale)
            if index == 0 {
                path.move(to: mapped)
            } else {
                path.addLine(to: mapped)
            }
        }
        path.closeSubpath()
        return path
    }
}

struct RavenMark: View {
    var size: CGFloat = 16
    var color: Color = Spectrum.wordmarkAccent

    var body: some View {
        RavenMarkShape()
            .fill(color)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Quiet right-aligned presence indicator for the Raven sidebar row and chat header.
struct RavenStatusIndicator: View {
    let status: NativeRavenController.PresenceStatus
    @Environment(\.fusionReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch status {
            case .online:
                Circle()
                    .fill(Spectrum.success)
                    .frame(width: 6.5, height: 6.5)
                    .transition(FusionMotion.iconSwap(reduceMotion: reduceMotion))
            case .offline:
                Circle()
                    .fill(Spectrum.tertiary.opacity(0.75))
                    .frame(width: 6.5, height: 6.5)
                    .transition(FusionMotion.iconSwap(reduceMotion: reduceMotion))
            case .paused:
                Image(systemName: "pause.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Spectrum.secondary)
                    .transition(FusionMotion.iconSwap(reduceMotion: reduceMotion))
            }
        }
        .frame(width: 14, height: 14)
        .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: status)
        .accessibilityLabel(status.accessibilityLabel)
        .accessibilityIdentifier("raven.status.\(statusIdentifier)")
    }

    private var statusIdentifier: String {
        switch status {
        case .online: "online"
        case .offline: "offline"
        case .paused: "paused"
        }
    }
}

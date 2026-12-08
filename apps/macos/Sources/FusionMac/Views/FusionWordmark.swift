import SwiftUI

struct FusionWordmark: View {
    var body: some View {
        Canvas { context, _ in
            context.translateBy(x: 0, y: -2)
            context.stroke(Self.letters, with: .color(Spectrum.text), style: FusionGlyph.stroke)
            context.fill(Path(ellipseIn: CGRect(x: 35.95, y: 5.2, width: 2.1, height: 2.1)),
                         with: .color(Spectrum.text))
            FusionGlyph.draw(in: context)
        }
        .frame(width: 64, height: 22)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Fusion")
        .accessibilityAddTraits(.isImage)
    }

    // Use the same optical spacing as the portable Fusion wordmark SVG.
    private static let letters = Path { path in
        path.move(to: CGPoint(x: 5.5, y: 20))
        path.addLine(to: CGPoint(x: 5.5, y: 9))
        path.addQuadCurve(to: CGPoint(x: 10, y: 5), control: CGPoint(x: 5.5, y: 5))
        path.move(to: CGPoint(x: 2.5, y: 10.5))
        path.addLine(to: CGPoint(x: 9.5, y: 10.5))

        path.move(to: CGPoint(x: 13.5, y: 10))
        path.addLine(to: CGPoint(x: 13.5, y: 16))
        path.addQuadCurve(to: CGPoint(x: 17.75, y: 20), control: CGPoint(x: 13.5, y: 20))
        path.addQuadCurve(to: CGPoint(x: 22, y: 16), control: CGPoint(x: 22, y: 20))
        path.addLine(to: CGPoint(x: 22, y: 10))
        path.move(to: CGPoint(x: 22, y: 16))
        path.addLine(to: CGPoint(x: 22, y: 20))

        path.move(to: CGPoint(x: 33, y: 11.4))
        path.addQuadCurve(to: CGPoint(x: 29.6, y: 10), control: CGPoint(x: 31.5, y: 10))
        path.addQuadCurve(to: CGPoint(x: 26.3, y: 12.5), control: CGPoint(x: 26.3, y: 10))
        path.addQuadCurve(to: CGPoint(x: 29.6, y: 15), control: CGPoint(x: 26.3, y: 14.5))
        path.addQuadCurve(to: CGPoint(x: 33, y: 17.5), control: CGPoint(x: 33, y: 15.5))
        path.addQuadCurve(to: CGPoint(x: 29.5, y: 20), control: CGPoint(x: 33, y: 20))
        path.addQuadCurve(to: CGPoint(x: 26, y: 18.7), control: CGPoint(x: 27.4, y: 20))

        path.move(to: CGPoint(x: 37, y: 10))
        path.addLine(to: CGPoint(x: 37, y: 20))

        path.move(to: CGPoint(x: 53.5, y: 20))
        path.addLine(to: CGPoint(x: 53.5, y: 10))
        path.move(to: CGPoint(x: 53.5, y: 14))
        path.addQuadCurve(to: CGPoint(x: 57.5, y: 10), control: CGPoint(x: 53.5, y: 10))
        path.addQuadCurve(to: CGPoint(x: 61.5, y: 14), control: CGPoint(x: 61.5, y: 10))
        path.addLine(to: CGPoint(x: 61.5, y: 20))
    }
}

struct FusionGlyph: View {
    fileprivate static let stroke = StrokeStyle(lineWidth: 2.1, lineCap: .round, lineJoin: .round)
    private static let center = Path(ellipseIn: CGRect(x: 44.08, y: 13.78, width: 2.44, height: 2.44))
    private static let bounds = swirl.boundingRect.union(center.boundingRect).insetBy(dx: -1.05, dy: -1.05)

    var body: some View {
        Canvas { context, size in
            let bounds = Self.bounds
            let scale = min(size.width / bounds.width, size.height / bounds.height)
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -bounds.midX, y: -bounds.midY)
            Self.draw(in: context)
        }
        .accessibilityHidden(true)
    }

    fileprivate static func draw(in context: GraphicsContext) {
        context.stroke(swirl, with: .color(Spectrum.wordmarkAccent), style: stroke)
        context.fill(center, with: .color(Spectrum.wordmarkAccent))
    }

    private static let swirl = Path { path in
        let arm = Path { arm in
            arm.move(to: CGPoint(x: 8, y: -6))
            arm.addCurve(to: CGPoint(x: 26, y: 16), control1: CGPoint(x: 20, y: -14),
                         control2: CGPoint(x: 32, y: 0))
        }
        for index in 0..<3 {
            let transform = CGAffineTransform(translationX: 45.3, y: 15)
                .scaledBy(x: 0.175, y: 0.175)
                .rotated(by: CGFloat(index) * 2 * .pi / 3)
            path.addPath(arm, transform: transform)
        }
    }
}

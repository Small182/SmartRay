import SwiftUI

/// The animated monochrome ribbon is rendered procedurally, not a video or a remote asset.
struct RayWaveOrb: View {
    enum Mode { case idle, standby, listening, thinking, speaking }
    var mode: Mode
    var level: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private var speed: Double {
        switch mode {
        case .idle: return 0.30
        case .standby: return 0.65
        case .listening: return 1.35
        case .thinking: return 1.85
        case .speaking: return 2.45
        }
    }
    private var amplitude: Double {
        switch mode {
        case .idle: return 0.055
        case .standby: return 0.085
        case .listening: return 0.09 + min(1, max(0, level)) * 0.16
        case .thinking: return 0.15
        case .speaking: return 0.20
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion || scenePhase != .active || mode == .idle)) { timeline in
            let t = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 600)
            Canvas { context, size in
                let d = min(size.width, size.height)
                let rect = CGRect(x: (size.width - d) / 2, y: (size.height - d) / 2, width: d, height: d).insetBy(dx: d * 0.025, dy: d * 0.025)
                let sphere = Path(ellipseIn: rect)
                context.fill(sphere, with: .radialGradient(Gradient(colors: [.white, Color(white: 0.98), Color(white: 0.88)]), center: CGPoint(x: rect.midX - d * 0.17, y: rect.midY - d * 0.22), startRadius: 0, endRadius: d * 0.82))
                var clipped = context
                clipped.clip(to: sphere)
                for index in (0..<3).reversed() {
                    let layer = Double(index)
                    var upper: [CGPoint] = []
                    var lower: [CGPoint] = []
                    let phase = t * speed + layer * 0.42
                    for step in 0...100 {
                        let u = Double(step) / 100
                        let x = rect.minX + CGFloat(u) * rect.width
                        let y = 0.5 + 0.14 * sin(u * .pi * 2 - 0.45) + amplitude * sin(u * .pi * 3.0 + phase) + layer * 0.048
                        let thickness = (0.025 + 0.16 * pow(sin(.pi * u), 0.75)) * (1 - layer * 0.21)
                        upper.append(CGPoint(x: x, y: rect.minY + CGFloat(y - thickness / 2) * rect.height))
                        lower.append(CGPoint(x: x, y: rect.minY + CGFloat(y + thickness / 2) * rect.height))
                    }
                    var ribbon = Path()
                    if let first = upper.first {
                        ribbon.move(to: first)
                        for point in upper.dropFirst() { ribbon.addLine(to: point) }
                        for point in lower.reversed() { ribbon.addLine(to: point) }
                        ribbon.closeSubpath()
                    }
                    let colors: [Color] = index == 0 ? [.black, Color(white: 0.22), .black] : [Color(white: 0.45), Color(white: 0.20), Color(white: 0.55)]
                    clipped.fill(ribbon, with: .linearGradient(Gradient(colors: colors), startPoint: CGPoint(x: rect.minX, y: rect.minY), endPoint: CGPoint(x: rect.maxX, y: rect.maxY)))
                }
                context.stroke(sphere, with: .color(Color.black.opacity(0.07)), lineWidth: 1)
            }
        }
        .shadow(color: .black.opacity(0.12), radius: 22, x: 0, y: 13)
    }
}

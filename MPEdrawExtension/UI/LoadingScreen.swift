//
//  LoadingScreen.swift
//  MPEdrawExtension
//
//  Shown while MPE+ opens: what it's doing right now, five small progress dots, and two thin pitch curves
//  drawing themselves (a scoop, a bend, a vibrato tail). Kept quiet on purpose.
//

import SwiftUI

struct LoadingScreen: View {
    let step: MPEdrawStore.LoadingStep
    var helperState: HelperState
    @Environment(\.uiScale) private var scale

    var body: some View {
        ZStack {
            VStack(spacing: 18) {
                Spacer(minLength: 0)
                CurveShow()
                    .frame(width: 220 * scale, height: 70 * scale)
                    .opacity(0.85)
                VStack(spacing: 8) {
                    Text(step.title)
                        .uiFont(17, weight: .semibold)
                        .id(step.title)
                        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                                removal: .move(edge: .top).combined(with: .opacity)))
                    Text(step.detail)
                        .uiFont(12)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                        .id(step.detail)
                        .transition(.opacity)
                }
                .animation(.smooth(duration: 0.35), value: step)
                ProgressDots(current: step.index, count: 5)
                Spacer(minLength: 0)
                Text("MPE+")
                    .uiFont(11, weight: .semibold)
                    .foregroundStyle(.tertiary)
                    .padding(.bottom, 18)
            }
            .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Glowing MPE-style curves drawing themselves in a loop: a pen runs along each, it bends, scoops and
/// gets a vibrato tail, then fades and starts again.
private struct CurveShow: View {
    private let colors: [Color] = [
        Color.primary,
        Color(red: 1.0, green: 0.62, blue: 0.25),     // vibrato orange
    ]

    var body: some View {
        TimelineView(.animation) { timeline in
            Canvas { context, size in
                let t = timeline.date.timeIntervalSinceReferenceDate
                for i in 0..<colors.count {
                    draw(context, size: size, lane: i, time: t)
                }
            }
        }
    }

    private func draw(_ context: GraphicsContext, size: CGSize, lane i: Int, time t: Double) {
        let cycle = 3.2
        let local = (t + Double(i) * 0.45).truncatingRemainder(dividingBy: cycle) / cycle   // 0…1
        let reveal = min(1, local / 0.7)                                // pen draws for 70% of the cycle
        let fade = local < 0.8 ? 1 : max(0, 1 - (local - 0.8) / 0.2)    // then fades out
        let baseY = size.height * (0.3 + 0.4 * Double(i))
        let w = Double(size.width)

        // note bar the curve rides on
        let bar = CGRect(x: 0, y: baseY - 3, width: w * reveal, height: 6)
        context.fill(Path(roundedRect: bar, cornerRadius: 3), with: .color(colors[i].opacity(0.06 * fade)))

        var path = Path()
        let steps = 120
        var head = CGPoint(x: 0, y: baseY)
        for k in 0...steps {
            let u = Double(k) / Double(steps)
            guard u <= reveal else { break }
            // a scoop in, a bend, then a vibrato that blooms towards the end (like the organic one)
            let scoop = -6 * exp(-u * 9)
            let bend = 5 * sin(u * .pi * (1 + Double(i) * 0.35)) * (i % 2 == 0 ? 1 : -1)
            let bloom = pow(max(0, (u - 0.45) / 0.55), 1.8)
            let vib = 2.5 * bloom * sin(u * 60 + t * 2 + Double(i))
            let p = CGPoint(x: u * w, y: baseY + scoop + bend + vib)
            if k == 0 { path.move(to: p) } else { path.addLine(to: p) }
            head = p
        }
        context.drawLayer { layer in
            layer.opacity = fade * 0.9
            layer.addFilter(.shadow(color: colors[i].opacity(0.35), radius: 2))
            layer.stroke(path, with: .color(colors[i]), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
        // the pen tip
        if reveal < 1 {
            let dot = Path(ellipseIn: CGRect(x: head.x - 2.5, y: head.y - 2.5, width: 5, height: 5))
            context.fill(dot, with: .color(Color.primary.opacity(0.9 * fade)))
        }
    }
}

/// Five dots: done ones filled, the current one gently fading in and out.
private struct ProgressDots: View {
    @Environment(\.theme) private var theme
    let current: Int
    let count: Int

    var body: some View {
        TimelineView(.animation) { timeline in
            let pulse = 0.5 + 0.5 * sin(timeline.date.timeIntervalSinceReferenceDate * 5)
            HStack(spacing: 8) {
                ForEach(0..<count, id: \.self) { i in
                    Circle()
                        .fill(i <= current ? theme.accent : Color.primary.opacity(0.18))
                        .frame(width: 5, height: 5)
                        .opacity(i == current ? 0.55 + 0.45 * pulse : 1)
                }
            }
        }
        .animation(.smooth(duration: 0.3), value: current)
    }
}

//
//  CurveEditing.swift
//  MPEdrawExtension
//
//  ShaperBox-style curve editing, shared by the Pitch roll and the Vibrato / Slide / Pressure strip:
//  - click to add a point, drag to move it (Shift: no snapping)
//  - the small hollow handle in the middle of each segment: drag up/down to bend that segment
//  - double-click a point deletes it (the house exception); double-click a handle straightens the segment
//  A curve set to Smooth has no handles: it flows through its points.
//

import SwiftUI

/// Where a lane's values sit on screen.
struct CurveMapping {
    var x: (Double) -> CGFloat          // song position (quarter notes) -> x
    var y: (Double) -> CGFloat          // value -> y
}

enum CurveEditing {
    /// Index (in `curve.points`) of the point under `p`.
    static func hitPoint(_ curve: Curve, note: DrawNote, _ map: CurveMapping, _ p: CGPoint, radius: CGFloat = 7) -> Int? {
        for (i, pt) in curve.points.enumerated() {
            let c = CGPoint(x: map.x(note.start + pt.t), y: map.y(pt.semis))
            if hypot(c.x - p.x, c.y - p.y) < radius { return i }
        }
        return nil
    }

    /// Segment handles: one per segment, in the middle of it, on the curve. `index` = the point the
    /// segment arrives at (it holds the bend).
    static func handles(_ curve: Curve, note: DrawNote, startsAtZero: Bool, _ map: CurveMapping) -> [(index: Int, at: CGPoint)] {
        guard !curve.isSmooth else { return [] }
        let eval = curve.evaluator(startsAtZero: startsAtZero)
        let knots = eval.knots
        guard knots.count >= 2 else { return [] }
        var out: [(index: Int, at: CGPoint)] = []
        for k in 1..<knots.count {
            let a = knots[k - 1], b = knots[k]
            guard b.t - a.t > 0.0001, abs(b.v - a.v) > 0.0001 else { continue }   // a flat segment can't bend
            // the real point this segment arrives at
            guard let index = curve.points.firstIndex(where: { abs(max(0, $0.t) - b.t) < 1e-9 && $0.semis == b.v }) else { continue }
            let tm = (a.t + b.t) / 2
            out.append((index, CGPoint(x: map.x(note.start + tm), y: map.y(eval.value(at: tm)))))
        }
        return out
    }

    static func hitHandle(_ curve: Curve, note: DrawNote, startsAtZero: Bool, _ map: CurveMapping, _ p: CGPoint) -> Int? {
        handles(curve, note: note, startsAtZero: startsAtZero, map).first { hypot($0.at.x - p.x, $0.at.y - p.y) < 6 }?.index
    }

    /// The curve as a path from the note's start to its end (shapes included).
    static func path(_ curve: Curve, note: DrawNote, startsAtZero: Bool, _ map: CurveMapping) -> Path {
        var path = Path()
        let eval = curve.evaluator(startsAtZero: startsAtZero)
        guard !eval.knots.isEmpty else { return path }
        let samples = curve.samples(length: note.length, startsAtZero: startsAtZero)
        path.move(to: CGPoint(x: map.x(note.start), y: map.y(eval.value(at: 0))))
        for (t, v) in samples where t > 0 && t <= note.length {
            path.addLine(to: CGPoint(x: map.x(note.start + t), y: map.y(v)))
        }
        path.addLine(to: CGPoint(x: map.x(note.end), y: map.y(eval.value(at: note.length))))
        return path
    }

    /// A curve line with a soft glow around it.
    static func glowStroke(_ context: GraphicsContext, _ path: Path, color: Color, width: CGFloat, glow: CGFloat = 5) {
        context.drawLayer { layer in
            layer.addFilter(.shadow(color: color.opacity(0.35), radius: glow))
            layer.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
        }
    }

    /// A deleted line vanishing into thin air: it stays where it is, softens (blurs), thins and fades out,
    /// drifting up a hair like vapour (progress 0 → 1). `toward` is unused now (kept for the call sites).
    static func dissolve(_ context: GraphicsContext, _ path: Path, color: Color, width: CGFloat, toward baselineY: CGFloat = 0,
                         progress: Double) {
        guard progress < 1 else { return }
        let p = max(0, progress)
        let e = p * p * (3 - 2 * p)                                   // eased 0 → 1
        context.drawLayer { layer in
            layer.opacity = 1 - e
            layer.addFilter(.blur(radius: CGFloat(3.5 * e)))
            layer.translateBy(x: 0, y: CGFloat(-3 * e))
            layer.stroke(path, with: .color(color),
                         style: StrokeStyle(lineWidth: width * CGFloat(1 - 0.5 * e), lineCap: .round, lineJoin: .round))
        }
    }

    /// Points and segment handles of the curve being edited.
    /// Points and segment handles of the curve being edited. `hot(key)` (0…1) is how hovered each one is
    /// ("p<index>" for points, "h<index>" for handles): it grows a touch and glows softly.
    static func drawEditing(_ context: GraphicsContext, _ curve: Curve, note: DrawNote, startsAtZero: Bool, _ map: CurveMapping,
                            hot: (String) -> Double = { _ in 0 }) {
        for h in handles(curve, note: note, startsAtZero: startsAtZero, map) {
            let a = hot("h\(h.index)")
            let r = 3.5 + 0.6 * a
            let ring = Path(ellipseIn: CGRect(x: h.at.x - r, y: h.at.y - r, width: 2 * r, height: 2 * r))
            context.drawLayer { layer in
                if a > 0.01 { layer.addFilter(.shadow(color: Accent.glow.opacity(0.4 * a), radius: 2)) }
                layer.fill(ring, with: .color(.black.opacity(0.6)))
                if a > 0.01 { layer.fill(ring, with: .color(Accent.glow.opacity(0.35 * a))) }
                layer.stroke(ring, with: .color(.white.opacity(0.9)), lineWidth: 1.2)
            }
        }
        for (i, pt) in curve.points.enumerated() {
            let c = CGPoint(x: map.x(note.start + pt.t), y: map.y(pt.semis))
            let a = hot("p\(i)")
            let r = 4.5 + 0.6 * a
            let dot = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            context.drawLayer { layer in
                if a > 0.01 { layer.addFilter(.shadow(color: Accent.glow.opacity(0.4 * a), radius: 2)) }
                layer.fill(dot, with: .color(.white))
                layer.stroke(dot, with: .color(.black), lineWidth: 1)
                if a > 0.01 { layer.stroke(dot, with: .color(Accent.glow.opacity(0.7 * a)), lineWidth: 1.1) }
            }
        }
    }

    /// What's under the pointer on the curve being edited: "p<index>" (point) or "h<index>" (handle).
    static func hoverKey(_ curve: Curve, note: DrawNote, startsAtZero: Bool, _ map: CurveMapping, _ p: CGPoint) -> String? {
        if let i = hitPoint(curve, note: note, map, p) { return "p\(i)" }
        if let i = hitHandle(curve, note: note, startsAtZero: startsAtZero, map, p) { return "h\(i)" }
        return nil
    }

    /// Dragging a handle: 60 px up = fully bulged up.
    static func bend(from start: Double, dragFrom y0: CGFloat, to y: CGFloat) -> Double {
        min(1, max(-1, start + Double(y0 - y) / 60))
    }
}

/// Hover that fades: the newly hovered thing glows in over ~0.22 s while the previous one fades out.
struct HoverFade {
    var current: String?
    var previous: String?
    var since = Date.distantPast
    static let duration = 0.22

    /// 0…1 for `key` at `now` (eased).
    func amount(_ key: String, now: Date = Date()) -> Double {
        let p = min(1, max(0, now.timeIntervalSince(since) / Self.duration))
        let e = p * p * (3 - 2 * p)
        if key == current { return e }
        if key == previous { return 1 - e }
        return 0
    }

    var animating: Bool { Date().timeIntervalSince(since) < Self.duration + 0.05 }

    /// Returns true when the hovered thing changed (a fade starts).
    mutating func move(to key: String?) -> Bool {
        guard key != current else { return false }
        previous = current
        current = key
        since = Date()
        return true
    }
}

/// Edit shortcuts for any focused editing surface: ⌘Z / ⇧⌘Z, ⌘C, ⌘V (keep timing) / ⇧⌘V (stretched).
struct EditShortcuts: ViewModifier {
    @ObservedObject var store: MPEdrawStore

    func body(content: Content) -> some View {
        content.onKeyPress(phases: .down) { press in
            guard press.modifiers.contains(.command) else { return .ignored }
            let shift = press.modifiers.contains(.shift)
            switch press.characters.lowercased() {
            case "z":
                if shift { store.redo() } else { store.undo() }
                return .handled
            case "c":
                store.copyCurves()
                return .handled
            case "v":
                store.pasteCurves(stretch: shift)
                return .handled
            default:
                return .ignored
            }
        }
    }
}

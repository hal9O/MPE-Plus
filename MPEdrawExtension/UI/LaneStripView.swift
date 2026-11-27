//
//  LaneStripView.swift
//  MPEdrawExtension
//
//  The Vibrato / Slide / Pressure lane, under the roll and in step with its horizontal scroll (like
//  Logic's MIDI Draw area). Each note's curve sits over the note's time span, 0…100% from bottom to top.
//  Same editing as the Pitch curve: click to add a point, drag it, drag a segment's handle to bend it,
//  double-click a point to delete it. Click a note's span to select it.
//

import SwiftUI
#if os(macOS)
import AppKit
#endif

struct LaneStripView: View {
    @ObservedObject var store: MPEdrawStore
    let lane: Lane
    let layout: RollLayout
    let scrollX: CGFloat
    @Environment(\.theme) private var theme

    static let height: CGFloat = 92

    private enum DragMode {
        case none
        case point(noteID: String, index: Int)
        case handle(noteID: String, index: Int, startBend: Double, startY: CGFloat)
    }

    @State private var clicks = DoubleClickDetector()
    @State private var pressed = false
    @State private var mode: DragMode = .none
    @FocusState private var focused: Bool
    @State private var hoverFade = HoverFade()
    @State private var hoverTick = 0

    private let pad: CGFloat = 10

    private var modifierKeys: (shift: Bool, option: Bool) {
        #if os(macOS)
        let flags = NSEvent.modifierFlags
        return (flags.contains(.shift), flags.contains(.option))
        #else
        return (false, false)
        #endif
    }

    private var laneColor: Color { lane.color }

    var body: some View {
        GeometryReader { geo in
            let h = geo.size.height
            let map = CurveMapping(x: { layout.x($0) - scrollX }, y: { pad + CGFloat(1 - min(1, max(0, $0))) * (h - 2 * pad) })
            let _ = hoverTick
            TimelineView(.animation(minimumInterval: nil, paused: store.ghosts.isEmpty && !hoverFade.animating)) { timeline in
                Canvas { context, size in
                    draw(context, size: size, map: map)
                    drawGhosts(context, map: map, now: timeline.date)
                    // The column under the roll's keyboard: same grey as the strip (nothing drawn there), and a note
                    // span that runs off the left edge carries on under it, so its box reaches the window's edge
                    let column = CGRect(x: 0, y: 0, width: layout.keyWidth, height: size.height)
                    context.fill(Path(column), with: .color(theme.strip))
                    for n in store.notes.values where map.x(n.start) <= layout.keyWidth + 0.5 && map.x(n.end) > layout.keyWidth {
                        let selected = store.selection.contains(n.id)
                        context.fill(Path(column), with: .color(selected ? theme.ink.opacity(0.07) : theme.ink.opacity(0.025)))
                    }
                    for v in [0.0, 0.5, 1.0] {
                        var line = Path()
                        line.move(to: CGPoint(x: 0, y: map.y(v)))
                        line.addLine(to: CGPoint(x: layout.keyWidth, y: map.y(v)))
                        context.stroke(line, with: .color(theme.ink.opacity(v == 0.5 ? 0.07 : 0.12)), lineWidth: 0.5)
                    }
                }
            }
            .contentShape(Rectangle())
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onKeyPress(keys: [.delete, .deleteForward]) { _ in
                guard !store.selection.isEmpty else { return .ignored }
                store.clearCurves(store.selection, lanes: [lane])
                return .handled
            }
            .modifier(EditShortcuts(store: store))
            .onContinuousHover { phase in
                var key: String?
                if case .active(let p) = phase, p.x >= layout.keyWidth, let sel = store.singleSelected {
                    key = CurveEditing.hoverKey(sel.curve(lane), note: sel, startsAtZero: false, map, p).map { sel.id + ":" + $0 }
                }
                if hoverFade.move(to: key) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + HoverFade.duration + 0.08) { hoverTick &+= 1 }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        if !pressed {
                            pressed = true
                            focused = true
                            pressBegan(at: g.startLocation, map: map, height: h)
                        }
                        dragChanged(to: g.location, map: map, height: h)
                    }
                    .onEnded { _ in
                        if case let .point(noteID, index) = mode { store.sortPoints(lane, in: noteID, keeping: index) }
                        mode = .none
                        pressed = false
                    }
            )
        }
        .frame(height: Self.height)
        .background(theme.strip)
        .overlay(alignment: .topLeading) {
            Text(lane.title)
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(laneColor.opacity(0.9))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Color.black.opacity(0.45), in: Capsule())
                .padding(4)
                .allowsHitTesting(false)
        }
        .clipped()
    }

    // MARK: - Mouse

    private func value(at y: CGFloat, height: CGFloat) -> Double {
        let v = 1 - Double((y - pad) / max(1, height - 2 * pad))
        let shift = modifierKeys.shift
        return shift ? min(1, max(0, v)) : (min(1, max(0, v)) * 100).rounded() / 100
    }

    private func noteAt(_ p: CGPoint, map: CurveMapping) -> DrawNote? {
        let hits = store.notes.values.filter { p.x >= map.x($0.start) && p.x <= map.x($0.end) }
        return hits.first { store.selection.contains($0.id) } ?? hits.min { $0.start < $1.start }
    }

    private func pressBegan(at p: CGPoint, map: CurveMapping, height: CGFloat) {
        mode = .none
        if p.x < layout.keyWidth { return }                  // under the roll's keyboard
        let isDouble = clicks.register(p)
        let option = modifierKeys.option
        mode = .none
        if let sel = store.singleSelected {
            let curve = sel.curve(lane)
            if let idx = CurveEditing.hitPoint(curve, note: sel, map, p) {
                if isDouble || option {
                    store.deletePoint(lane, in: sel.id, index: idx)
                } else {
                    store.checkpoint()
                    mode = .point(noteID: sel.id, index: idx)
                }
                return
            }
            if let idx = CurveEditing.hitHandle(curve, note: sel, startsAtZero: false, map, p) {
                store.checkpoint()
                if isDouble {
                    store.setBend(lane, in: sel.id, index: idx, bend: 0)
                } else {
                    mode = .handle(noteID: sel.id, index: idx, startBend: curve.points[idx].bend ?? 0, startY: p.y)
                }
                return
            }
            // Inside the selected note's span: add a point (Vibrato: only once the note has vibrato on)
            let t = (Double(p.x + scrollX - layout.keyWidth) / Double(layout.beatWidth)) + layout.startBeat - sel.start
            if t >= 0 && t <= sel.length {
                store.checkpoint()
                if let idx = store.addPoint(lane, to: sel.id, t: t, value: value(at: p.y, height: height)) {
                    mode = .point(noteID: sel.id, index: idx)
                }
                return
            }
        }
        // Elsewhere: select the note under the click (if any)
        if let hit = noteAt(p, map: map) {
            store.selection = [hit.id]
        } else {
            store.selection = []
        }
    }

    private func dragChanged(to p: CGPoint, map: CurveMapping, height: CGFloat) {
        switch mode {
        case .none:
            break
        case let .point(noteID, index):
            guard let note = store.notes[noteID] else { return }
            let beat = Double(p.x + scrollX - layout.keyWidth) / Double(layout.beatWidth) + layout.startBeat
            let t = min(note.length, max(0, beat - note.start))
            store.movePoint(lane, in: noteID, index: index, t: t, value: value(at: p.y, height: height))
        case let .handle(noteID, index, startBend, startY):
            store.setBend(lane, in: noteID, index: index, bend: CurveEditing.bend(from: startBend, dragFrom: startY, to: p.y))
        }
    }

    // MARK: - Drawing

    /// This lane's deleted lines, dissolving.
    private func drawGhosts(_ context: GraphicsContext, map: CurveMapping, now: Date) {
        for g in store.ghosts where g.lane == lane {
            let progress = now.timeIntervalSince(g.start) / MPEdrawStore.ghostDuration
            let curve = g.note.curve(lane)
            guard progress < 1, !curve.isEmpty else { continue }
            // flattens to the curve's average level
            let values = curve.samples(length: g.note.length, startsAtZero: false).map { $0.1 }
            let level = values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
            CurveEditing.dissolve(context, CurveEditing.path(curve, note: g.note, startsAtZero: false, map),
                                  color: laneColor, width: 2, toward: map.y(level), progress: progress)
        }
    }

    private func draw(_ context: GraphicsContext, size: CGSize, map: CurveMapping) {
        // 0 / 50 / 100% guides
        for v in [0.0, 0.5, 1.0] {
            var line = Path()
            line.move(to: CGPoint(x: 0, y: map.y(v)))
            line.addLine(to: CGPoint(x: size.width, y: map.y(v)))
            context.stroke(line, with: .color(theme.ink.opacity(v == 0.5 ? 0.07 : 0.12)), lineWidth: 0.5)
        }
        let single = store.singleSelected
        for n in store.notes.values {
            let x1 = map.x(n.start), x2 = map.x(n.end)
            guard x2 >= 0, x1 <= size.width else { continue }
            let selected = store.selection.contains(n.id)
            let span = CGRect(x: x1, y: 0, width: max(2, x2 - x1), height: size.height)
            context.fill(Path(span), with: .color(selected ? theme.ink.opacity(0.07) : theme.ink.opacity(0.025)))
            var edge = Path()
            edge.move(to: CGPoint(x: x1, y: 0)); edge.addLine(to: CGPoint(x: x1, y: size.height))
            context.stroke(edge, with: .color(theme.ink.opacity(selected ? 0.35 : 0.12)), lineWidth: 0.5)

            let curve = n.curve(lane)
            let editing = n.id == single?.id
            if curve.isEmpty {
                // An empty lane plays nothing (no vibrato, nothing sent for Slide/Pressure): nothing to show
                continue
            }
            // With a note selected, the other notes' curves stay faint (chord notes share the same span)
            let others = single != nil && !editing
            CurveEditing.glowStroke(context, CurveEditing.path(curve, note: n, startsAtZero: false, map),
                                    color: laneColor.opacity(editing ? 1 : (others ? 0.22 : 0.55)), width: editing ? 2 : 1.3,
                                    glow: editing ? 2.5 : (others ? 0 : 1.2))
            if editing { CurveEditing.drawEditing(context, curve, note: n, startsAtZero: false, map, hot: { hoverFade.amount(n.id + ":" + $0) }) }
        }
        // What to do for the selected note when its lane is empty
        if let sel = single, sel.curve(lane).isEmpty {
            let x1 = max(layout.keyWidth + 6, map.x(sel.start) + 6)
            let hint = lane == .vibrato && sel.vibrato == nil
                ? "Click to draw the vibrato's depth (adds vibrato to this note)"
                : "Click to draw \(lane.title)"
            if map.x(sel.end) - x1 > 120 {
                context.draw(Text(hint).font(.system(size: 9)).foregroundColor(theme.ink.opacity(0.5)),
                             at: CGPoint(x: x1, y: size.height / 2), anchor: .leading)
            }
        }
        // Playhead
        let px = map.x(store.playhead)
        if px >= 0 && px <= size.width {
            var line = Path()
            line.move(to: CGPoint(x: px, y: 0)); line.addLine(to: CGPoint(x: px, y: size.height))
            context.stroke(line, with: .color(theme.ink.opacity(store.isPlaying ? 0.9 : 0.4)), lineWidth: 1)
        }
    }
}

//
//  PianoRollView.swift
//  MPEdrawExtension
//
//  Notes come from Logic's Piano Roll (edit/move them there). Here you draw their curves.
//  Mouse:
//  - Click a note to select it, Shift-click to add/remove. Drag in empty space to box-select.
//  - Double-click a note: reset the lane being drawn (house rule: double-click = default).
//  - With ONE note selected, click above/below it (within its length) to add a pitch point.
//    Drag a point to move it (Shift: no snapping). Double-click or Option-click a point to delete it.
//  - Drag the small handle in the middle of a segment up/down to bend it (ShaperBox-style);
//    double-click the handle to straighten it.
//  - Delete key resets the lane being drawn for the selected notes. ⌘Z/⇧⌘Z undo/redo, ⌘C/⌘V copy/paste.
//  The orange line is what's actually played: the drawn curve with vibrato and Intensity applied.
//

import SwiftUI
#if os(macOS)
import AppKit
#endif

struct RollLayout {
    let topPitch: Int
    let bottomPitch: Int
    let startBeat: Double
    let endBeat: Double
    let beatWidth: CGFloat
    var rowHeight: CGFloat = 12          // vertical zoom
    let keyWidth: CGFloat = 46          // the piano keyboard on the left

    var width: CGFloat { keyWidth + CGFloat(endBeat - startBeat) * beatWidth }
    var height: CGFloat { CGFloat(topPitch - bottomPitch + 1) * rowHeight }

    func x(_ beat: Double) -> CGFloat { keyWidth + CGFloat(beat - startBeat) * beatWidth }
    func beat(_ x: CGFloat) -> Double { startBeat + Double((x - keyWidth) / beatWidth) }
    /// Vertical centre of a pitch row (fractional pitches allowed).
    func y(_ pitch: Double) -> CGFloat { CGFloat(Double(topPitch) - pitch) * rowHeight + rowHeight / 2 }
    func pitch(_ y: CGFloat) -> Double { Double(topPitch) - Double((y - rowHeight / 2) / rowHeight) }

    /// Stable layout: all 128 pitches, time from beat 0. Never depends on curves,
    /// so the grid doesn't move while you edit.
    /// `minWidth`: the visible width, so the grid always fills the window (never stops short of the ruler).
    static func make(notes: [DrawNote], beatWidth: CGFloat, rowHeight: CGFloat = 12, minWidth: CGFloat = 0) -> RollLayout {
        let last = notes.map(\.end).max() ?? 0
        let fill = Double(max(0, minWidth - 46) / max(1, beatWidth))       // beats visible right of the keyboard
        let end = max(32, (last / 4).rounded(.up) * 4 + 16, (fill / 4).rounded(.up) * 4)
        return RollLayout(topPitch: 127, bottomPitch: 0, startBeat: 0, endBeat: end, beatWidth: beatWidth, rowHeight: rowHeight)
    }
}

/// Bar numbers along the top, like Logic's ruler: bar 1 starts at position 0. Drawn outside the
/// scrolling roll so it stays visible; follows the roll's horizontal scroll.
struct BarRuler: View {
    @Environment(\.theme) private var theme
    let layout: RollLayout
    let barLength: Double          // quarter notes per bar
    let scrollX: CGFloat           // the roll's horizontal scroll position
    let playhead: Double
    var regions: [HelperBridge.RegionSpan] = []

    var body: some View {
        Canvas { context, size in
            // The track's regions as dark blue strips along the bottom of the ruler, with their names
            let leftClip = layout.keyWidth                          // the keyboard stays on the left
            for span in regions {
                let x1 = max(leftClip, layout.x(span.start) - scrollX), x2 = layout.x(span.end) - scrollX
                guard x2 > x1, x1 < size.width else { continue }
                let strip = CGRect(x: x1, y: size.height - 5, width: x2 - x1, height: 5)
                context.fill(Path(roundedRect: strip, cornerRadius: 1.5), with: .color(theme.region.opacity(0.95)))
                if x2 - x1 > 40 {
                    context.draw(Text(span.name).font(.system(size: 8)).foregroundColor(theme.regionLabel),
                                 at: CGPoint(x: x1 + 3, y: size.height - 10), anchor: .leading)
                }
            }
            let barWidth = CGFloat(barLength) * layout.beatWidth
            // Label every bar if there's room, else every 2nd / 4th / 8th…
            var every = 1
            while barWidth * CGFloat(every) < 28 { every *= 2 }
            let firstBar = max(0, Int(((Double(scrollX - layout.keyWidth) / Double(layout.beatWidth)) / barLength).rounded(.down)))
            let leftEdge = layout.keyWidth                         // the keyboard (always on the left)
            var bar = firstBar
            while true {
                let x = layout.x(Double(bar) * barLength) - scrollX
                if x > size.width { break }
                if x >= leftEdge - 1 {
                    var tick = Path()
                    let labelled = bar % every == 0
                    tick.move(to: CGPoint(x: x, y: labelled ? 2 : size.height * 0.55))
                    tick.addLine(to: CGPoint(x: x, y: size.height))
                    context.stroke(tick, with: .color(theme.ink.opacity(labelled ? 0.5 : 0.25)), lineWidth: 1)
                    if labelled {
                        context.draw(Text("\(bar + 1)").font(.system(size: 10, weight: .medium)).foregroundColor(theme.ink.opacity(0.75)),
                                     at: CGPoint(x: x + 3, y: 8), anchor: .leading)
                    }
                }
                bar += 1
            }
            // Playhead marker
            let px = layout.x(playhead) - scrollX
            if px >= leftEdge {
                var p = Path()
                p.move(to: CGPoint(x: px - 4, y: 0)); p.addLine(to: CGPoint(x: px + 4, y: 0)); p.addLine(to: CGPoint(x: px, y: 6)); p.closeSubpath()
                context.fill(p, with: .color(theme.ink.opacity(0.8)))
            }
        }
        .frame(height: 26)
        .background(theme.ruler)
        .allowsHitTesting(false)
    }
}

struct PianoRollView: View {
    @ObservedObject var store: MPEdrawStore
    @Environment(\.theme) private var theme
    let beatWidth: CGFloat
    var rowHeight: CGFloat = 12
    var minWidth: CGFloat = 0
    /// Horizontal scroll position: the keyboard is drawn here, so it stays at the left edge.
    var keyboardX: CGFloat = 0
    let snap: Bool

    private enum DragMode {
        case none
        case point(noteID: String, index: Int)
        case handle(noteID: String, index: Int, startBend: Double, startY: CGFloat)
        case clickNote(id: String)
        case marquee(start: CGPoint, current: CGPoint, base: Set<String>)
    }

    @State private var clicks = DoubleClickDetector()
    @State private var pressed = false
    @State private var mode: DragMode = .none
    @FocusState private var focused: Bool
    @State private var hoverFade = HoverFade()
    @State private var hoverTick = 0          // wakes the view when a fade ends (so the redraw loop can stop)

    // Notes: blue (dark mode) / soft sand (light mode); selected lighter, with an outline. See Theme.
    private var noteColor: Color { theme.note }
    private var selectedNoteColor: Color { theme.selectedNote }
    private var heldKeyColor: Color { theme.heldKey }
    private let playedColor = Color(red: 0.88, green: 0.42, blue: 0.06)         // what's actually played (vibrato, Intensity): deep orange, readable on light notes

    var body: some View {
        let notes = Array(store.notes.values)
        let layout = RollLayout.make(notes: notes, beatWidth: beatWidth, rowHeight: rowHeight, minWidth: minWidth)
        let single = store.singleSelected

        let _ = hoverTick
        TimelineView(.animation(minimumInterval: nil, paused: store.ghosts.isEmpty && !hoverFade.animating)) { timeline in
        Canvas { context, _ in
            drawGrid(context, layout)
            drawRegions(context, layout)
            let marks = store.renderMarks
            for n in notes where !store.selection.contains(n.id) { drawNote(context, layout, n, selected: false, hot: hoverFade.amount("n:" + n.id), mark: marks[n.id]) }
            for n in notes where store.selection.contains(n.id) { drawNote(context, layout, n, selected: true, hot: hoverFade.amount("n:" + n.id), mark: marks[n.id]) }
            for n in notes where n.id != single?.id { drawCurve(context, layout, n, editing: false) }
            if let single { drawCurve(context, layout, single, editing: true) }
            drawGhosts(context, layout, now: timeline.date)
            drawKeys(context, layout)
            drawPlayhead(context, layout)
            if case let .marquee(start, current, _) = mode {
                let rect = CGRect(x: min(start.x, current.x), y: min(start.y, current.y),
                                  width: abs(current.x - start.x), height: abs(current.y - start.y))
                context.fill(Path(rect), with: .color(theme.ink.opacity(0.08)))
                context.stroke(Path(rect), with: .color(theme.ink.opacity(0.6)), lineWidth: 1)
            }
        }
        }
        .frame(width: layout.width, height: layout.height)
        .contentShape(Rectangle())
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(keys: [.delete, .deleteForward]) { _ in
            guard !store.selection.isEmpty else { return .ignored }
            store.clearCurves(store.selection)
            return .handled
        }
        .modifier(EditShortcuts(store: store))
        .onContinuousHover { phase in
            var key: String?
            if case .active(let p) = phase { key = hoverKey(at: p, layout: layout) }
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
                        pressBegan(at: g.startLocation, layout: layout)
                    }
                    dragChanged(to: g.location, layout: layout)
                }
                .onEnded { _ in
                    dragEnded()
                    pressed = false
                }
        )
    }

    /// Pitch lane of a note on screen: value = semitones from the note's own pitch.
    private func mapping(_ note: DrawNote, _ layout: RollLayout) -> CurveMapping {
        let pitch = Double(note.pitch)
        return CurveMapping(x: { layout.x($0) }, y: { layout.y(pitch + $0) })
    }

    // MARK: - Mouse

    private var modifiers: (shift: Bool, option: Bool) {
        #if os(macOS)
        let flags = NSEvent.modifierFlags
        return (flags.contains(.shift), flags.contains(.option))
        #else
        return (false, false)
        #endif
    }

    private func pressBegan(at p: CGPoint, layout: RollLayout) {
        mode = .none
        if p.x < keyboardX + layout.keyWidth { return }      // the (sticky) keyboard
        let isDouble = clicks.register(p)
        let mods = modifiers
        mode = .none

        if let sel = store.singleSelected {
            let curve = sel.curve(.pitch)
            let map = mapping(sel, layout)
            // 1. A point of the pitch curve: drag it; double-click / Option-click deletes it
            if let idx = CurveEditing.hitPoint(curve, note: sel, map, p) {
                if isDouble || mods.option {
                    store.deletePoint(.pitch, in: sel.id, index: idx)
                } else {
                    store.checkpoint()
                    mode = .point(noteID: sel.id, index: idx)
                }
                return
            }
            // 1b. A segment handle: drag up/down to bend; double-click straightens it
            if let idx = CurveEditing.hitHandle(curve, note: sel, startsAtZero: true, map, p) {
                store.checkpoint()
                if isDouble {
                    store.setBend(.pitch, in: sel.id, index: idx, bend: 0)
                } else {
                    mode = .handle(noteID: sel.id, index: idx, startBend: curve.points[idx].bend ?? 0, startY: p.y)
                }
                return
            }
        }

        // 2. A note
        if let hit = hitNote(p, layout) {
            if isDouble {
                store.selection = [hit.id]
                store.clearCurves([hit.id])          // double-click = back to default (the lane being drawn)
                return
            }
            if mods.shift {
                if store.selection.contains(hit.id) { store.selection.remove(hit.id) } else { store.selection.insert(hit.id) }
                return
            }
            if !store.selection.contains(hit.id) { store.selection = [hit.id] }
            mode = .clickNote(id: hit.id)
            return
        }

        // 3. Empty space inside the length of the single selected note: add a pitch point
        if !mods.shift, let sel = store.singleSelected {
            let t = layout.beat(p.x) - sel.start
            if t >= 0 && t <= sel.length {
                store.checkpoint()
                if let idx = store.addPoint(.pitch, to: sel.id, t: t, value: semitones(at: p.y, for: sel, layout)) {
                    mode = .point(noteID: sel.id, index: idx)
                }
                return
            }
        }

        // 4. Empty space: start a selection box
        let base = mods.shift ? store.selection : []
        if !mods.shift { store.selection = [] }
        mode = .marquee(start: p, current: p, base: base)
    }

    private func dragChanged(to p: CGPoint, layout: RollLayout) {
        switch mode {
        case .none, .clickNote:
            break

        case let .point(noteID, index):
            guard let note = store.notes[noteID] else { return }
            let t = min(note.length, max(0, layout.beat(p.x) - note.start))
            store.movePoint(.pitch, in: noteID, index: index, t: t, value: semitones(at: p.y, for: note, layout))

        case let .handle(noteID, index, startBend, startY):
            store.setBend(.pitch, in: noteID, index: index, bend: CurveEditing.bend(from: startBend, dragFrom: startY, to: p.y))

        case let .marquee(start, _, base):
            mode = .marquee(start: start, current: p, base: base)
            let rect = CGRect(x: min(start.x, p.x), y: min(start.y, p.y),
                              width: abs(p.x - start.x), height: abs(p.y - start.y))
            var picked = base
            for n in store.notes.values where noteRect(n, layout).intersects(rect) { picked.insert(n.id) }
            if picked != store.selection { store.selection = picked }
        }
    }

    private func dragEnded() {
        switch mode {
        case let .point(noteID, index):
            store.sortPoints(.pitch, in: noteID, keeping: index)
        case let .clickNote(id):
            // A plain click on a note inside a bigger selection selects just that note.
            if !modifiers.shift { store.selection = [id] }
        default:
            break
        }
        mode = .none
    }

    /// Snap to semitones unless Snap is off or Shift is held.
    private func semitones(at y: CGFloat, for note: DrawNote, _ layout: RollLayout) -> Double {
        let raw = layout.pitch(y) - Double(note.pitch)
        let value = snap && !modifiers.shift ? raw.rounded() : (raw * 100).rounded() / 100
        return min(96, max(-96, value))
    }

    /// What the pointer is over: a point/handle of the curve being edited, or a note.
    private func hoverKey(at p: CGPoint, layout: RollLayout) -> String? {
        if p.x < keyboardX + layout.keyWidth { return nil }
        if let sel = store.singleSelected,
           let k = CurveEditing.hoverKey(sel.curve(.pitch), note: sel, startsAtZero: true, mapping(sel, layout), p) {
            return "c:" + sel.id + ":" + k
        }
        return hitNote(p, layout).map { "n:" + $0.id }
    }

    private func hitNote(_ p: CGPoint, _ layout: RollLayout) -> DrawNote? {
        // Prefer selected notes when notes overlap
        let all = store.notes.values.filter { noteRect($0, layout).contains(p) }
        return all.first { store.selection.contains($0.id) } ?? all.first
    }

    private func noteRect(_ n: DrawNote, _ layout: RollLayout) -> CGRect {
        let x0 = layout.x(n.start), x1 = layout.x(n.end)
        return CGRect(x: x0, y: layout.y(Double(n.pitch)) - layout.rowHeight / 2,
                      width: max(3, x1 - x0), height: layout.rowHeight)
    }

    // MARK: - Drawing

    private static let blackKeys: Set<Int> = [1, 3, 6, 8, 10]

    /// The track's regions as lighter bands with edges, like Logic's Piano Roll shows region areas.
    private func drawRegions(_ context: GraphicsContext, _ layout: RollLayout) {
        for span in store.regionSpans {
            let x1 = layout.x(span.start), x2 = layout.x(span.end)
            guard x2 > x1 else { continue }
            let band = CGRect(x: x1, y: 0, width: x2 - x1, height: layout.height)
            context.fill(Path(band), with: .color(theme.regionTint.opacity(theme.light ? 0.08 : 0.05)))
            for x in [x1, x2] {
                var edge = Path()
                edge.move(to: CGPoint(x: x, y: 0)); edge.addLine(to: CGPoint(x: x, y: layout.height))
                context.stroke(edge, with: .color(theme.regionEdge.opacity(0.6)), lineWidth: 1)
            }
        }
    }

    private func drawGrid(_ context: GraphicsContext, _ layout: RollLayout) {
        for p in layout.bottomPitch...layout.topPitch {
            let rect = CGRect(x: 0, y: layout.y(Double(p)) - layout.rowHeight / 2,
                              width: layout.width, height: layout.rowHeight)
            let shade = Self.blackKeys.contains(p % 12) ? theme.rowBlackKey : theme.rowWhiteKey
            context.fill(Path(rect), with: .color(shade))
        }
        // Logic's grid: a line per beat of the time signature, a stronger one per bar (bar 1 = position 0)
        let beatLen = store.beatLength, barLen = store.barLength
        var index = 0
        var beat = layout.startBeat
        while beat <= layout.endBeat + 0.0001 {
            let x = layout.x(beat)
            var line = Path()
            line.move(to: CGPoint(x: x, y: 0))
            line.addLine(to: CGPoint(x: x, y: layout.height))
            let isBar = abs((beat / barLen).rounded() * barLen - beat) < 0.0001
            context.stroke(line, with: .color(theme.ink.opacity(isBar ? 0.16 : 0.06)), lineWidth: isBar ? 1 : 0.5)
            index += 1
            beat = layout.startBeat + Double(index) * beatLen
        }
    }

    /// A real keyboard, like Logic's: the 7 white keys share each octave evenly (full width), the black keys
    /// sit on top (shorter, on their own rows). C keys are labelled; held keys light up.
    private func drawKeys(_ context: GraphicsContext, _ layout: RollLayout) {
        let x0 = min(max(0, keyboardX), max(0, layout.width - layout.keyWidth))
        let w = layout.keyWidth
        let row = layout.rowHeight
        // a solid column behind the keys, so nothing scrolled under them shows through
        context.fill(Path(CGRect(x: x0, y: 0, width: w, height: layout.height)), with: .color(theme.window))

        let whiteSteps = [0, 2, 4, 5, 7, 9, 11]                 // C D E F G A B
        let whiteShade = Gradient(colors: [Color(white: 0.80), Color(white: 0.93)])
        let lowestC = (layout.bottomPitch / 12) * 12
        var octave = lowestC
        while octave <= layout.topPitch {
            // the octave's height: from the bottom of its C row to the top of its B row
            let bottom = layout.y(Double(octave) - 0.5)
            let top = layout.y(Double(octave) + 11.5)
            let keyH = (bottom - top) / 7
            for (k, step) in whiteSteps.enumerated() {
                let pitch = octave + step
                guard pitch >= layout.bottomPitch && pitch <= layout.topPitch else { continue }
                let rect = CGRect(x: x0, y: bottom - CGFloat(k + 1) * keyH, width: w, height: keyH)
                let key = Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.4), cornerRadius: 2)
                if store.heldPitches.contains(pitch) {
                    context.fill(key, with: .color(heldKeyColor))
                } else {
                    context.fill(key, with: .linearGradient(whiteShade, startPoint: CGPoint(x: rect.minX, y: rect.midY),
                                                            endPoint: CGPoint(x: rect.maxX, y: rect.midY)))
                }
                context.stroke(key, with: .color(.black.opacity(0.45)), lineWidth: 0.6)
                if step == 0, keyH >= 8 {
                    context.draw(Text(DrawNote.name(of: pitch)).font(.system(size: min(10, max(7, keyH * 0.55)), weight: .semibold))
                                    .foregroundColor(Color(white: 0.35)),
                                 at: CGPoint(x: rect.maxX - 4, y: rect.maxY - 2), anchor: .bottomTrailing)
                }
            }
            octave += 12
        }
        // black keys on top: 60% of the width, on their own row, a soft highlight on the top edge
        let blackShade = Gradient(colors: [Color(white: 0.05), Color(white: 0.20)])
        for p in layout.bottomPitch...layout.topPitch where Self.blackKeys.contains(p % 12) {
            let rect = CGRect(x: x0, y: layout.y(Double(p)) - row * 0.5, width: w * 0.6, height: row)
            let key = Path(roundedRect: rect.insetBy(dx: 0, dy: max(0.5, row * 0.06)), cornerRadius: 2)
            if store.heldPitches.contains(p) {
                context.fill(key, with: .color(heldKeyColor))
            } else {
                context.fill(key, with: .linearGradient(blackShade, startPoint: CGPoint(x: rect.minX, y: rect.midY),
                                                        endPoint: CGPoint(x: rect.maxX, y: rect.midY)))
            }
            context.stroke(key, with: .color(.black.opacity(0.8)), lineWidth: 0.5)
        }
        // the keyboard's edge
        var edge = Path()
        edge.move(to: CGPoint(x: x0 + w, y: 0))
        edge.addLine(to: CGPoint(x: x0 + w, y: layout.height))
        context.stroke(edge, with: .color(.black.opacity(0.6)), lineWidth: 1)
    }

    private func drawPlayhead(_ context: GraphicsContext, _ layout: RollLayout) {
        let px = layout.x(store.playhead)
        guard px >= keyboardX + layout.keyWidth && px <= layout.width else { return }
        var line = Path()
        line.move(to: CGPoint(x: px, y: 0))
        line.addLine(to: CGPoint(x: px, y: layout.height))
        context.stroke(line, with: .color(theme.ink.opacity(store.isPlaying ? 0.9 : 0.4)), lineWidth: 1)
    }

    /// `hot`: how hovered (0…1, fading): a little brighter, a faint glow.
    /// `mark`: nil plays live; false recorded (rendered) audio; true a preview for now.
    private func drawNote(_ context: GraphicsContext, _ layout: RollLayout, _ n: DrawNote, selected: Bool, hot: Double = 0, mark: Bool? = nil) {
        let rect = noteRect(n, layout).insetBy(dx: 0, dy: 1)
        let path = Path(roundedRect: rect, cornerRadius: 2)
        let base = (selected ? selectedNoteColor : noteColor).opacity((selected ? 0.72 : 0.6) + 0.1 * hot)
        if hot > 0.01 {
            context.drawLayer { layer in
                layer.addFilter(.shadow(color: noteColor.opacity(0.45 * hot), radius: 3))
                layer.fill(path, with: .color(base))
            }
        } else {
            context.fill(path, with: .color(base))
        }
        context.stroke(path, with: .color(selected ? theme.selectedOutline : .black.opacity(0.5)), lineWidth: selected ? 1.5 : 0.5)
        if rect.width > 24 {
            context.draw(Text(DrawNote.name(of: n.pitch))
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundColor(theme.noteText),
                         at: CGPoint(x: rect.minX + 3, y: rect.midY), anchor: .leading)
        }
        // Where this note's sound comes from: ● recorded / rendered, ○ a preview for now (unmarked: live)
        if let preview = mark, rect.width > 14 {
            let d = min(6, max(4, rect.height - 4))
            let dot = CGRect(x: rect.maxX - d - 3, y: rect.midY - d / 2, width: d, height: d)
            if preview {
                context.stroke(Path(ellipseIn: dot), with: .color(theme.noteText.opacity(0.9)), lineWidth: 1)
            } else {
                context.fill(Path(ellipseIn: dot), with: .color(theme.noteText.opacity(0.9)))
            }
        }
    }

    private func drawCurve(_ context: GraphicsContext, _ layout: RollLayout, _ n: DrawNote, editing: Bool) {
        let curve = n.curve(.pitch)
        let map = mapping(n, layout)
        if !curve.isEmpty {
            CurveEditing.glowStroke(context, CurveEditing.path(curve, note: n, startsAtZero: true, map),
                                    color: editing ? theme.pitchLine : theme.pitchLineOther,
                                    width: editing ? 2 : 1.3, glow: editing ? 2.5 : 1.2)
        }
        drawPlayed(context, layout, n, editing: editing)
        if editing {
            CurveEditing.drawEditing(context, curve, note: n, startsAtZero: true, map,
                                     hot: { hoverFade.amount("c:" + n.id + ":" + $0) })
        }
    }

    /// What's actually played, when it differs from what's drawn: vibrato on top, and the Pitch Intensity.
    /// Deleted lines dissolving: a cleared/changed pitch curve, or a vibrato that was removed.
    private func drawGhosts(_ context: GraphicsContext, _ layout: RollLayout, now: Date) {
        for g in store.ghosts where g.lane == .pitch || g.lane == .vibrato {
            let progress = now.timeIntervalSince(g.start) / MPEdrawStore.ghostDuration
            guard progress < 1 else { continue }
            if g.lane == .pitch, !g.note.points.isEmpty {
                CurveEditing.dissolve(context, CurveEditing.path(g.note.curve(.pitch), note: g.note, startsAtZero: true, mapping(g.note, layout)),
                                      color: theme.pitchLine, width: 2, toward: layout.y(Double(g.note.pitch)), progress: progress)
            }
            if g.note.vibrato != nil, let played = playedPath(g.note, layout) {
                CurveEditing.dissolve(context, played, color: playedColor, width: 2, toward: layout.y(Double(g.note.pitch)), progress: progress)
            }
        }
    }

    private func drawPlayed(_ context: GraphicsContext, _ layout: RollLayout, _ n: DrawNote, editing: Bool) {
        guard let path = playedPath(n, layout) else { return }
        // same treatment as the pitch line
        CurveEditing.glowStroke(context, path, color: playedColor.opacity(editing ? 1 : 0.75),
                                width: editing ? 2 : 1.3, glow: editing ? 2.5 : 1.2)
    }

    /// The line that's actually played (vibrato, Intensity), or nil when it's just the drawn curve.
    private func playedPath(_ n: DrawNote, _ layout: RollLayout) -> Path? {
        let intensity = store.intensities[.pitch] ?? LaneIntensity.defaults(.pitch)
        let scaled = intensity.absolute || abs(intensity.amount - 1) > 0.001
        // Vibrato counts only with its depth line drawn (no line = no effect)
        // Orange only when what's played differs from the white line: a vibrato that really plays (its depth line
        // drawn, some depth), or the Pitch Intensity scaling the drawn curve
        let played = n.engineNote(store.intensities)
        let vibratoOn = played.vibrato != nil && played.vibratoDepthSemis > 0
        guard vibratoOn || (scaled && !n.points.isEmpty) else { return nil }
        let pitchLane = played.lanes[.pitch] ?? []
        let pitchEval = CurveEvaluator(points: pitchLane.map { CurvePoint(t: $0.0, semis: $0.1) }, smooth: false, startsAtZero: true)
        let depthEval = n.vibratoDepth.map { $0.evaluator(startsAtZero: false) }
        let secondsPerBeat = 60 / max(20, store.tempo)
        var trace = vibratoOn ? played.vibrato.map { VibratoTrace($0, depthSemis: played.vibratoDepthSemis, seed: played.seed) } : nil
        // ~120 samples a second (vibrato), at least every 3 px
        let lengthSecs = n.length * secondsPerBeat
        let count = max(8, min(4000, max(Int(lengthSecs * 120), Int((layout.x(n.end) - layout.x(n.start)) / 3))))
        var path = Path()
        for i in 0...count {
            let t = n.length * Double(i) / Double(count)
            var semis = pitchLane.isEmpty ? 0 : pitchEval.value(at: t)
            if trace != nil {
                let depth = depthEval.map { min(1, max(0, $0.value(at: t))) } ?? 1
                semis += trace!.next(secs: t * secondsPerBeat, depthMul: depth)
            }
            let pt = CGPoint(x: layout.x(n.start + t), y: layout.y(Double(n.pitch) + semis))
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        return path
    }
}

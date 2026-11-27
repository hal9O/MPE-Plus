//
//  ExpressionPanel.swift
//  MPEdrawExtension
//
//  The drawing bar above the status line: which lane you draw (Pitch / Vibrato / Slide / Pressure),
//  Smooth, undo/redo, copy/paste, the lane's Intensity (Relative % or Absolute amount), and the vibrato
//  settings of the selected notes. One row that scrolls sideways when the window is narrow (never clipped).
//  House rule: double-click any control resets it.
//

import SwiftUI

struct ExpressionPanel: View {
    @ObservedObject var store: MPEdrawStore
    @Environment(\.theme) private var theme
    @Environment(\.uiScale) private var scale

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                LanePicker(store: store)
                    .tourTarget(.lanePicker)
                divider
                SmoothToggle(store: store)
                editButtons
                    .tourTarget(.editButtons)
                LaneResetButton(store: store, lane: store.activeLane)
                    .id(store.activeLane)
                divider
                IntensityControl(store: store, lane: store.activeLane)
                    .tourTarget(.intensity)
                if store.activeLane.isControl {
                    divider
                    ControlSettingsView(store: store, lane: store.activeLane)
                        .id(store.activeLane)
                }

            }
            .padding(.horizontal, 14 * scale)
            .frame(height: 50 * scale)
            .animation(.snappy(duration: 0.28), value: store.activeLane)
        }
        .frame(height: 50 * scale)
    }

    private var divider: some View {
        Rectangle().fill(theme.ink.opacity(0.15)).frame(width: 1, height: 18)
    }

    private var editButtons: some View {
        HStack(spacing: 4) {
            Button { store.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!store.canUndo)
                .hoverLift()
                .help("Undo (⌘Z)")
            Button { store.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(!store.canRedo)
                .hoverLift()
                .help("Redo (⇧⌘Z)")
            Button { store.copyCurves() } label: { Image(systemName: "doc.on.doc") }
                .disabled(store.singleSelected == nil)
                .hoverLift()
                .help("Copy everything drawn on the selected note (⌘C)")
            Menu {
                Button("Paste, keeping the timing") { store.pasteCurves(stretch: false) }
                Button("Paste, stretched to each note") { store.pasteCurves(stretch: true) }
            } label: {
                Image(systemName: "doc.on.clipboard")
            } primaryAction: {
                store.pasteCurves(stretch: false)
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(!store.canPaste || store.selection.isEmpty)
            .hoverLift()
            .help("Paste onto the selected notes (⌘V keeps the timing, ⇧⌘V stretches to each note). Hold for options.")
        }
        .foregroundStyle(theme.text)
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)          // round, like the cog
        .controlSize(.small)
    }
}

/// Pitch / Vibrato / Slide / Pressure. Double-click goes back to Pitch.
struct LanePicker: View {
    @ObservedObject var store: MPEdrawStore
    @Environment(\.theme) private var theme
    @State private var clicks = DoubleClickDetector()
    @Namespace private var pill
    @State private var hovered: Lane?
    @Environment(\.uiScale) private var scale

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Lane.expressionLanes) { lane in
                let on = store.activeLane == lane
                Text(lane.title)
                    .uiFont(11, weight: on ? .semibold : .regular)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 9 * scale)
                    .padding(.vertical, 4 * scale)
                    .foregroundStyle(on ? (theme.light ? Color(white: 0.25) : Color.white) : theme.text.opacity(0.85))
                    .background {
                        if on {
                            // a Liquid Glass pill like Snap's, tinted with the lane's own colour
                            Capsule().fill(Color.clear)
                                .glassEffect(.regular.tint(theme.laneColor(lane).opacity(theme.light ? 0.45 : 0.9)).interactive(), in: .capsule)
                                .matchedGeometryEffect(id: "selected", in: pill)
                        } else if hovered == lane {
                            Capsule().fill(theme.ink.opacity(0.08))
                        }
                    }
                    .onHover { inside in
                        withAnimation(.easeOut(duration: 0.25)) { hovered = inside ? lane : (hovered == lane ? nil : hovered) }
                    }
                    .contentShape(Capsule())
                    .gesture(
                        DragGesture(minimumDistance: 0).onEnded { g in
                            let next: Lane = clicks.register(g.startLocation) ? .pitch : lane
                            withAnimation(.snappy(duration: 0.3)) { store.activeLane = next }
                        }
                    )
            }
            ControlsMenu(store: store, pill: pill)
        }
        .padding(2)
        .background(theme.ink.opacity(0.06), in: Capsule())
        .help("What you draw: Pitch in the roll; Vibrato, Slide (CC74), Pressure and the synth controls in the strip under it.")
    }
}

/// Smooth curve for the selected notes, in the lane being drawn.
struct SmoothToggle: View {
    @ObservedObject var store: MPEdrawStore

    var body: some View {
        let lane = store.activeLane
        let selected = store.selection.compactMap { store.notes[$0] }
        let allSmooth = !selected.isEmpty && selected.allSatisfy { $0.curve(lane).isSmooth }
        ResettableToggle(title: "Smooth", isOn: Binding(
            get: { allSmooth },
            set: { store.setSmooth(lane, store.selection, $0) }
        ), defaultValue: false)
        .disabled(selected.isEmpty)
        .opacity(selected.isEmpty ? 0.45 : 1)
        .help("One flowing curve through the points (no overshoot). Off: straight segments you can bend with their handles.")
    }
}

/// How strongly the lane plays, for every note: Relative (0–200% of what's drawn) or Absolute (an exact amount).
struct IntensityControl: View {
    @ObservedObject var store: MPEdrawStore
    let lane: Lane
    @Environment(\.uiScale) private var scale

    var body: some View {
        let level = store.intensities[lane] ?? LaneIntensity.defaults(lane)
        let defaults = LaneIntensity.defaults(lane)
        HStack(spacing: 6) {
            Text("Intensity").uiFont(11).lineLimit(1).fixedSize()
                .contentTransition(.opacity)
            ResettableToggle(title: level.absolute ? "Abs" : "Rel", isOn: Binding(
                get: { level.absolute },
                set: { on in store.setIntensity(lane) { $0.absolute = on } }
            ), defaultValue: false)
            if level.absolute {
                ResettableSlider(value: Binding(
                    get: { level.value },
                    set: { v in store.setIntensity(lane) { $0.value = v } }
                ), range: LaneIntensity.absoluteRange(lane), defaultValue: defaults.value,
                   step: lane == .pitch ? 0.1 : (lane == .vibrato ? 1 : 0.01))
                .frame(width: 90 * scale)
                Text(LaneIntensity.absoluteLabel(lane, level.value))
                    .uiFont(11, monospaced: true).lineLimit(1).fixedSize()
                    .frame(width: 44 * scale, alignment: .leading)
            } else {
                ResettableSlider(value: Binding(
                    get: { level.amount },
                    set: { v in store.setIntensity(lane) { $0.amount = v } }
                ), range: 0...2, defaultValue: 1, step: 0.01)
                .frame(width: 90 * scale)
                Text("\(Int((level.amount * 100).rounded()))%")
                    .uiFont(11, monospaced: true).lineLimit(1).fixedSize()
                    .frame(width: 44 * scale, alignment: .leading)
            }
        }
        .animation(.snappy(duration: 0.25), value: level.absolute)
        .help(help(level))
    }

    private func help(_ level: LaneIntensity) -> String {
        let what: String
        switch lane {
        case .pitch: what = "Absolute: every note's biggest bend becomes this many semitones."
        case .vibrato: what = "Absolute: every vibrato gets this depth (cents each side)."
        case .pan: what = "Absolute: every note's widest pan swing (100% = hard left/right)."
        default: what = "Absolute: every note's highest \(lane.title) becomes this level."
        }
        return "\(lane.title) Intensity for the whole MPE+. Relative: scales what's drawn (100% = as drawn). \(what) Double-click to reset."
    }
}

/// Vibrato of the selected notes: Rate, Depth, Delay, Rise, Organic.
struct VibratoControls: View {
    @ObservedObject var store: MPEdrawStore
    @Environment(\.uiScale) private var scale

    var body: some View {
        let ids = store.selection
        let current = ids.compactMap { store.notes[$0]?.vibrato }.first
        let shown = current ?? Vibrato.defaults          // no vibrato yet: the defaults, ready to move
        Group {
            if ids.isEmpty {
                Text("Select notes to give them vibrato")
                    .uiFont(11).foregroundColor(.secondary).lineLimit(1).fixedSize()
                    .frame(maxWidth: .infinity)
            } else {
                // All on one row when it fits; otherwise two rows. Never cut off.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16 * scale) {
                        firstParams(shown); secondParams(shown)
                        status(on: current != nil)
                        Spacer(minLength: 0)
                    }
                    VStack(alignment: .leading, spacing: 8 * scale) {
                        HStack(spacing: 16 * scale) { firstParams(shown); Spacer(minLength: 0) }
                        HStack(spacing: 16 * scale) { secondParams(shown); status(on: current != nil); Spacer(minLength: 0) }
                    }
                }
                .opacity(current == nil ? 0.6 : 1)
            }
        }
        .animation(.snappy(duration: 0.28), value: current != nil)
    }

    /// No separate on/off: moving a setting (or drawing the depth) adds vibrato; "Reset vibrato" removes it.
    @ViewBuilder private func status(on: Bool) -> some View {
        if !on {
            Text("Move a setting or draw its depth to add vibrato")
                .uiFont(10).foregroundColor(.secondary).lineLimit(1).fixedSize()
        }
    }

    /// Organic first: it's the one that makes it sound like a player.
    @ViewBuilder private func firstParams(_ v: Vibrato) -> some View {
        param("Organic", v.organic, \.organic, 0...1, 0.01) { "\(Int(($0 * 100).rounded()))%" }
        param("Rate", v.rate, \.rate, 3...9, 0.1) { String(format: "%.1f Hz", $0) }
        param("Depth", v.depth, \.depth, 0...100, 1) { "\(Int($0.rounded())) ct" }
    }

    @ViewBuilder private func secondParams(_ v: Vibrato) -> some View {
        param("Delay", v.delay, \.delay, 0...1.5, 0.01) { String(format: "%.2f s", $0) }
        param("Rise", v.rise, \.rise, 0...3, 0.01) { String(format: "%.2f s", $0) }
    }

    private func param(_ name: String, _ value: Double, _ key: WritableKeyPath<Vibrato, Double>,
                       _ range: ClosedRange<Double>, _ step: Double, _ label: @escaping (Double) -> String) -> some View {
        let ids = store.selection
        return HStack(spacing: 5) {
            Text(name).uiFont(11).lineLimit(1).fixedSize()
            ResettableSlider(value: Binding(
                get: { value },
                set: { x in store.setVibrato(ids, coalesce: "vibrato.\(name)") { $0[keyPath: key] = x } }
            ), range: range, defaultValue: Vibrato.defaults[keyPath: key], step: step)
            .frame(width: 80 * scale)
            Text(label(value))
                .uiFont(11, monospaced: true).lineLimit(1).fixedSize()
                .frame(width: 46 * scale, alignment: .leading)
        }
        .help(helpText(name))
    }

    private func helpText(_ name: String) -> String {
        switch name {
        case "Rate": return "Vibrato speed. String players sit around 5–7 Hz."
        case "Depth": return "How far it moves, each side of the note (100 cents = a semitone). Draw the Vibrato lane to shape it over time."
        case "Delay": return "Time before the vibrato starts, after the note begins."
        case "Rise": return "How long it takes to open up to full depth."
        case "Organic": return "0: steady, machine-like. Up: blooms later and non-linearly, starts a little slower, rate and depth breathe — like a string player."
        default: return ""
        }
    }
}

/// The lane picker's last pill: the synth controls (Cutoff, Resonance, envelope, Mod wheel, Expression, Pan) and
/// Advanced (any CC). Picking one draws it in the strip. A dot marks controls drawn on some note.
struct ControlsMenu: View {
    @ObservedObject var store: MPEdrawStore
    var pill: Namespace.ID
    @Environment(\.theme) private var theme
    @Environment(\.uiScale) private var scale
    @State private var hovered = false

    var body: some View {
        let active = store.activeLane.isControl ? store.activeLane : nil
        let used = Set(store.notes.values.flatMap { n in Lane.controls.filter { n.hasCurve($0) } })
        Menu {
            Section("Synth controls") {
                ForEach(Lane.synthControls) { lane in item(lane, used: used.contains(lane)) }
            }
            Section("Advanced (any CC)") {
                ForEach(Lane.advanced) { lane in item(lane, used: used.contains(lane)) }
            }
        } label: {
            HStack(spacing: 3) {
                Text(active?.title ?? "Controls")
                    .uiFont(11, weight: active != nil ? .semibold : .regular)
                Image(systemName: "chevron.down").font(.system(size: 8 * scale, weight: .semibold))
            }
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 9 * scale)
            .padding(.vertical, 4 * scale)
            .foregroundStyle(active != nil ? (theme.light ? Color(white: 0.25) : Color.white) : theme.text.opacity(0.85))
            .background {
                if let active {
                    Capsule().fill(Color.clear)
                        .glassEffect(.regular.tint(theme.laneColor(active).opacity(theme.light ? 0.45 : 0.9)).interactive(), in: .capsule)
                        .matchedGeometryEffect(id: "selected", in: pill)
                } else if hovered {
                    Capsule().fill(theme.ink.opacity(0.08))
                }
            }
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!store.controlsAvailable)
        .opacity(store.controlsAvailable ? 1 : 0.4)
        .onHover { inside in withAnimation(.easeOut(duration: 0.25)) { hovered = inside } }
        .help(store.controlsAvailable
              ? "Synth controls and any MIDI CC, drawn per note in the strip. No line on a note = no effect on it."
              : "Not available with a hardware synth: MPE+ can't move its panel per note. What you drew stays and plays again on a plug-in synth.")
    }

    @ViewBuilder private func item(_ lane: Lane, used: Bool) -> some View {
        let cc = store.controlSetting(lane).cc
        Button {
            withAnimation(.snappy(duration: 0.3)) { store.activeLane = lane }
        } label: {
            Text("\(used ? "● " : "")\(lane.title)  ·  CC\(cc)")
        }
    }
}

/// A control lane's MIDI set-up: its CC number and where it goes back to after a note that drew it.
/// Double-click either to reset it.
struct ControlSettingsView: View {
    @ObservedObject var store: MPEdrawStore
    let lane: Lane
    @Environment(\.uiScale) private var scale
    @State private var ccClicks = DoubleClickDetector()

    var body: some View {
        let s = store.controlSetting(lane)
        let defaults = ControlSetting.defaults(lane)
        HStack(spacing: 6) {
            Text("CC").uiFont(11).lineLimit(1).fixedSize()
            Stepper(value: Binding(get: { s.cc }, set: { v in store.setControlSetting(lane) { $0.cc = v } }), in: 0...119) {
                Text("\(s.cc)")
                    .uiFont(11, monospaced: true).lineLimit(1).fixedSize()
                    .frame(width: 26 * scale, alignment: .trailing)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onEnded { g in
                        if ccClicks.register(g.startLocation) { store.setControlSetting(lane) { $0.cc = defaults.cc } }
                    })
            }
            .controlSize(.mini)
            .fixedSize()
            .help("The MIDI controller this lane sends (\(lane.title) default: CC\(defaults.cc)). Use the synth's MIDI Learn on it, or set the number the synth listens to. Double-click the number to reset.")
            Text("Between").uiFont(11).lineLimit(1).fixedSize()
            ResettableSlider(value: Binding(get: { s.home }, set: { v in store.setControlSetting(lane) { $0.home = v } }),
                             range: 0...1, defaultValue: defaults.home, step: 1.0 / 127)
                .frame(width: 70 * scale)
            Text(homeLabel(s.home))
                .uiFont(11, monospaced: true).lineLimit(1).fixedSize()
                .frame(width: 34 * scale, alignment: .leading)
        }
        .help("Between: where \(lane.title) goes back to after a note that draws it, before a note that doesn't, and when playback stops. Set it to the synth's own setting. Double-click to reset.")
    }

    private func homeLabel(_ v: Double) -> String {
        if lane == .pan {
            let x = Int(((v - 0.5) * 128).rounded())
            return x == 0 ? "C" : (x < 0 ? "L\(-x)" : "R\(x)")
        }
        return "\(Int((v * 127).rounded()))"
    }
}

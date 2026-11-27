//
//  MPEdrawExtensionMainView.swift
//  MPEdrawExtension
//
//  Editor window. Notes follow Logic's Piano Roll live; you draw the curves here.
//

import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

struct MPEdrawExtensionMainView: View {
    var parameterTree: ObservableAUParameterGroup
    @ObservedObject var store: MPEdrawStore

    private static let defaultZoom = 60.0
    private static let defaultSnap = true

    @State private var zoom = MPEdrawExtensionMainView.defaultZoom
    @State private var rowHeight = MPEdrawExtensionMainView.defaultRowHeight
    @State private var showSettings = false
    @State private var uiScale: CGFloat = 1                // window chrome grows with the window (not the roll)
    /// Light mode was tried and dropped: MPE+ is dark only. (Theme keeps a light palette, unused.)
    private var lightMode: Bool { false }
    private var theme: Theme { Theme(light: lightMode) }
    @State private var rollViewWidth: CGFloat = 0      // visible width of the roll (the grid fills at least this)
    private static let defaultRowHeight = 12.0
    /// "1.0" from the extension's Info.plist
    private static let version: String = {
        let info = Bundle(for: MPEdrawStore.self).infoDictionary
        return (info?["CFBundleShortVersionString"] as? String) ?? "1.0"
    }()
    @State private var snap = MPEdrawExtensionMainView.defaultSnap
    @State private var scrollX: CGFloat = 0

    var body: some View {
        let _ = { Accent.light = lightMode }()      // highlight colours follow the theme
        ZStack {
            if store.helperState == .needsPermission {
                PermissionScreen()
                    .transition(.opacity)
            } else if let step = store.loading {
                LoadingScreen(step: step, helperState: store.helperState)
                    .transition(.opacity)
            } else if store.notes.isEmpty || store.emptyTrack != nil {
                WaitingScreen(store: store)
                    .blur(radius: store.needsAudio != nil || store.analysingSynth || store.audioNotNeeded ? 8 : 0)
                    .allowsHitTesting(store.needsAudio == nil && !store.analysingSynth && !store.audioNotNeeded)
                    .transition(.opacity)
            } else {
                editor
                    .blur(radius: store.initialisingSynth || store.needsAudio != nil || store.analysingSynth || store.audioNotNeeded ? 8 : 0)
                    .allowsHitTesting(!store.initialisingSynth && store.needsAudio == nil && !store.analysingSynth && !store.audioNotNeeded)
                    .transition(.opacity)
                if store.initialisingSynth, store.needsAudio == nil {
                    InitialisingSynth(name: store.trackInfo?.hardwareMIDI ?? "the synth", progress: store.hardwareProgress,
                                      soundChanged: store.lastManifest?.soundChanged == true)
                        .transition(.opacity)
                }
            }
            if store.analysingSynth, store.loading == nil, let name = store.synthInfo?.instrument {
                InitialisingSynth(name: name, progress: nil, title: "Analysing \(name)…")
                    .transition(.opacity)
            }
            if let need = store.needsAudio, store.loading == nil, store.helperState != .needsPermission {
                Group {
                    if need == .hardware {
                        NeedsAudioCard(instrument: store.trackInfo?.instrument, hardware: true, dismiss: nil)
                    } else {
                        SynthSetupCard(store: store)
                    }
                }
                .transition(.opacity)
            }
            if store.audioNotNeeded, store.needsAudio == nil, store.loading == nil, let name = store.trackInfo?.instrument {
                AudioNotNeededCard(instrument: name) { store.audioNotNeededDismissed = name }
                    .transition(.opacity)
            }
            if let offer = store.recoveryOffer, store.loading == nil {
                RecoveryPrompt(store: store, offer: offer)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
            if store.showBendPrompt && store.loading == nil && store.tourStep == nil && store.needsAudio == nil {
                BendPrompt(store: store)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
            if Features.synthScan && store.synthPromptAllowed && store.loading == nil && store.tourStep == nil && store.outputMode == .mpe
                && store.trackInfo?.hardwareMIDI == nil {      // hardware synths: MPE+ Audio sets them up
                synthPrompt
                    .animation(.smooth(duration: 0.25), value: store.showSynthPrompt)
                    .animation(.smooth(duration: 0.25), value: store.confirmedSynths)
                    .animation(.smooth(duration: 0.25), value: store.synthPromptLater)
                    .animation(.smooth(duration: 0.25), value: store.synthInfo)
            }
            // Hardware synth being recorded: a pop-down at the top with the progress
            VStack {
                // (the recording shows as a ring in the toolbar; no pop-down)
                if Features.recordingPopDown, let progress = store.hardwareProgress, store.loading == nil, store.isPlaying {
                    HardwareRenderIsland(progress: progress)
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity).combined(with: .scale(scale: 0.8, anchor: .top)))
                }
                Spacer(minLength: 0)
            }
            .allowsHitTesting(false)
            .animation(.spring(response: 0.45, dampingFraction: 0.78), value: store.hardwareProgress != nil && store.isPlaying)
            if store.isDropTargeted {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(theme.accent, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                    .background(Color.black.opacity(0.35))
                    .overlay(Text("Drop a MIDI file").uiFont(22, weight: .semibold))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .animation(.smooth(duration: 0.4), value: store.loading == nil)
        .animation(.smooth(duration: 0.4), value: store.initialisingSynth)
        .animation(.smooth(duration: 0.3), value: store.analysingSynth)
        .animation(.smooth(duration: 0.3), value: store.audioNotNeeded)
        .animation(.smooth(duration: 0.25), value: store.showBendPrompt)
        .animation(.smooth(duration: 0.25), value: store.recoveryOffer)
        .animation(.smooth(duration: 0.4), value: store.helperState)
        .animation(.smooth(duration: 0.4), value: store.notes.isEmpty)
        .frame(minWidth: 420, minHeight: 300)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .overlayPreferenceValue(TourAnchorsKey.self) { anchors in
            GeometryReader { geo in
                if let step = store.tourStep, store.loading == nil, !store.notes.isEmpty {
                    TourOverlay(store: store, index: step, frames: anchors.mapValues { geo[$0] }, size: geo.size)
                        .transition(.opacity)
                }
            }
            .animation(.smooth(duration: 0.3), value: store.tourStep == nil)
        }
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
            let s = UIScale.forWindow(size)
            if s != uiScale { uiScale = s }
        }
        .environment(\.uiScale, uiScale)
        .background(theme.window)
        .preferredColorScheme(lightMode ? .light : .dark)
        .environment(\.colorScheme, lightMode ? .light : .dark)   // Logic's window is dark: switch ours explicitly
        .tint(theme.accent)
        .foregroundStyle(theme.text)
        .environment(\.theme, theme)
    }

    /// The synth set-up pop-up, when the track's synth needs something and you haven't confirmed it yet.
    @ViewBuilder private var synthPrompt: some View {
        let range = Double((parameterTree.global.bendRange as ObservableAUParameter).value)
        if let info = store.synthInfo, info.analysing != true, let advice = SynthAdvice.make(info, bendRange: range) {
            let confirmedAt = store.confirmedSynths[advice.instrument]
            let auto = SynthAdvice.shouldPrompt(advice, info: info, confirmedAt: confirmedAt,
                                                later: store.synthPromptLater.contains(advice.instrument))
            if store.showSynthPrompt || auto {
                SynthPrompt(store: store, advice: advice, stillWrong: confirmedAt != nil && auto,
                            setBendRange: { store.setBendRange?($0) })
            }
        }
    }

    /// The piano roll fills the window; toolbar and status float on top as Liquid Glass.
    /// Top bar, ruler, the roll (with its own scroll bars on its edges), the lane strip, then the drawing bar
    /// and status — stacked, so nothing covers the roll or its scroll bars.
    private var editor: some View {
        let layout = RollLayout.make(notes: Array(store.notes.values), beatWidth: CGFloat(zoom), rowHeight: CGFloat(rowHeight),
                                     minWidth: rollViewWidth)
        let showStrip = store.activeLane != .pitch
        return VStack(spacing: 0) {
            // Top bar on a plain grey band
            GlassEffectContainer(spacing: 12) {
                toolbar
                    .glassEffect(.regular, in: .capsule)
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity)
            .background(theme.band)

            HStack(spacing: 0) {
            VStack(spacing: 0) {
            // Bar numbers, like Logic's ruler
            BarRuler(layout: layout, barLength: store.barLength, scrollX: scrollX, playhead: store.playhead,
                     regions: store.regionSpans)

            ScrollView([.horizontal, .vertical]) {
                PianoRollView(store: store, beatWidth: CGFloat(zoom), rowHeight: CGFloat(rowHeight), minWidth: rollViewWidth,
                              keyboardX: scrollX, snap: snap)
            }
            .defaultScrollAnchor(scrollAnchor)
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.visibleRect.minX }) { _, x in scrollX = x }
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.containerSize.width }) { _, w in rollViewWidth = w }
            .scrollIndicators(.visible)                 // both scroll bars, always, on the roll's own edges
            .tourTarget(.roll)
            .background(theme.rollBackground)
            .frame(maxHeight: .infinity)

            if showStrip {
                // full width, so it lines up with the roll's time axis
                LaneStripView(store: store, lane: store.activeLane, layout: layout, scrollX: scrollX)
                    .padding(.top, 1)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // Drawing bar + status on the same grey band
            GlassEffectContainer(spacing: 10) {
                VStack(spacing: 10) {
                    if store.activeLane == .vibrato {
                        VibratoControls(store: store)
                            .padding(.horizontal, 16 * uiScale)
                            .padding(.vertical, 10 * uiScale)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .glassEffect(.regular, in: .rect(cornerRadius: 22 * uiScale))
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    ExpressionPanel(store: store)
                        .glassEffect(.regular, in: .capsule)
                    statusBar
                        .glassEffect(.regular, in: .capsule)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(theme.band)
            }
            if showSettings {
                // A column of its own: the roll narrows, nothing gets covered
                SettingsPanel(parameterTree: parameterTree, store: store, version: Self.version) {
                    withAnimation(.easeInOut(duration: 0.3)) { showSettings = false }
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
            }
        }
    }


    /// Full toolbar when there's room, compact one otherwise. Fixed height, never wraps.
    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            toolbarContent(compact: false)
            toolbarContent(compact: true)
        }
        .frame(height: 48 * uiScale)
        .padding(.horizontal, 14 * uiScale)
        .clipped()
    }

    /// For now just the name, Snap and the zoom controls (the rest goes into a settings menu later).
    private func toolbarContent(compact: Bool) -> some View {
        HStack(spacing: compact ? 10 : 16) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("MPE+").uiFont(19, weight: .bold)
                if !compact {
                    Text("v\(Self.version)").uiFont(11).foregroundColor(.secondary)
                }
            }
            .lineLimit(1)
            .fixedSize()
            Spacer(minLength: 8)
            if let progress = store.hardwareProgress {
                HardwareProgressRing(progress: progress, compact: compact)
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
            }
            ResettableToggle(title: "Snap to semitone", isOn: $snap, defaultValue: Self.defaultSnap)
                .fixedSize()
            ZoomControls(vertical: $rowHeight, horizontal: $zoom,
                         verticalDefault: Self.defaultRowHeight, horizontalDefault: Self.defaultZoom,
                         sliderWidth: (compact ? 60 : 96) * uiScale)
                .tourTarget(.zoom)
            Button {
                withAnimation(.easeInOut(duration: 0.3)) { showSettings.toggle() }
            } label: {
                Image(systemName: "gearshape")
                    .foregroundStyle(theme.text)
                    .uiFont(14, weight: .medium)
                    .frame(width: 18 * uiScale, height: 18 * uiScale)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .tint(showSettings ? theme.accent : nil)
            .hoverLift(scale: 1.02)
            .fixedSize()
            .tourTarget(.settings)
            .help(showSettings ? "Hide settings" : "Settings: bend range, synth, track, reset")
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(store.isPlaying ? theme.ok : Color.gray)
                .frame(width: 7, height: 7)
            ViewThatFits(in: .horizontal) {
                HStack {
                    statusLine
                    Spacer(minLength: 12)
                    Text("Edit notes in Logic's Piano Roll, draw curves here.")
                        .uiFont(11).foregroundColor(.secondary).lineLimit(1).fixedSize()
                }
                HStack { statusLine; Spacer(minLength: 0) }
            }
        }
        .frame(height: 34 * uiScale)
        .padding(.horizontal, 14 * uiScale)
    }

    private var statusLine: some View {
        Text(statusText)
            .uiFont(11)
            .foregroundColor(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    /// Start scrolled to where the notes are.
    private var scrollAnchor: UnitPoint {
        let notes = Array(store.notes.values)
        let layout = RollLayout.make(notes: notes, beatWidth: CGFloat(zoom), rowHeight: CGFloat(rowHeight), minWidth: rollViewWidth)
        let centre = notes.isEmpty ? 60.0 : Double(notes.map(\.pitch).reduce(0, +)) / Double(notes.count)
        let first = notes.map(\.start).min() ?? 0
        return UnitPoint(x: Double(layout.x(max(0, first - 1)) / layout.width),
                         y: Double(layout.y(centre) / layout.height))
    }

    private var statusText: String {
        let lane = store.activeLane
        switch store.selection.count {
        case 0:
            return "Click a note to select it, drag on empty space to box-select."
        case 1:
            let where_ = lane == .pitch ? "above/below the note" : "in the \(lane.title) strip"
            return "Click \(where_) to add points; drag a segment's handle to bend it. Double-click a point to delete it."
        default:
            return "\(store.selection.count) notes selected. ⌫ resets their \(lane.title.lowercased()); ⌘V pastes onto all of them."
        }
    }
}

/// Vertical (row height) and horizontal (beat width) zoom: icon + slider each, in one dark pill.
/// Double-click a slider to reset it.
struct ZoomControls: View {
    @Binding var vertical: Double
    @Binding var horizontal: Double
    let verticalDefault: Double
    let horizontalDefault: Double
    var sliderWidth: CGFloat = 96
    @Environment(\.uiScale) private var scale
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 10 * scale) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.and.down")
                    .uiFont(12, weight: .medium)
                    .frame(width: 14 * scale)
                ResettableSlider(value: $vertical, range: 6...32, defaultValue: verticalDefault)
                    .frame(width: sliderWidth)
            }
            .help("Vertical zoom (note height). Double-click to reset.")
            Rectangle().fill(theme.ink.opacity(0.18)).frame(width: 1, height: 20 * scale)
            HStack(spacing: 6) {
                Image(systemName: "arrow.left.and.right")
                    .uiFont(12, weight: .medium)
                    .frame(width: 14 * scale)
                ResettableSlider(value: $horizontal, range: 15...240, defaultValue: horizontalDefault)
                    .frame(width: sliderWidth)
            }
            .help("Horizontal zoom (beat width). Double-click to reset.")
        }
        .padding(.horizontal, 10 * scale)
        .padding(.vertical, 5 * scale)
        .background(theme.inset, in: RoundedRectangle(cornerRadius: 9 * scale))
        .hoverEdge(cornerRadius: 9)
        .fixedSize()
    }
}

/// What MPE+ knows about the track's instrument. Hover for details.
struct SynthBadge: View {
    @Environment(\.theme) private var theme
    @ObservedObject var store: MPEdrawStore
    var bendRange: Double
    var compact = false

    private enum Verdict { case ok, warn, bad, unknown }

    var body: some View {
        if let info = store.synthInfo {
            // Set up and confirmed by the user (and nothing readable says otherwise since): a ✓
            let advice = SynthAdvice.make(info, bendRange: bendRange)
            let confirmed = advice.map { a in
                store.confirmedSynths[a.instrument] != nil
                    && !SynthAdvice.shouldPrompt(a, info: info, confirmedAt: store.confirmedSynths[a.instrument], later: false)
            } ?? false
            let v: Verdict = confirmed ? .ok : verdict(info)
            HStack(spacing: 6) {
                // Click: show what the synth needs (the set-up pop-up), and read its settings again
                Button {
                    if advice != nil, !confirmed { store.showSynthPrompt = true }
                    if let track = store.linkedTrack { HelperBridge.requestSynthCheck(track: track, fixRange: nil) }
                } label: {
                    Label(compact ? "" : (store.outputMode == .oneChannel ? "\(info.instrument) · One channel"
                                          : confirmed ? "\(info.instrument) · MPE ✓ (set up)" : text(info, v)), systemImage: icon(v))
                        .uiFont(11)
                        .foregroundColor(color(v))
                        .lineLimit(1)
                        .fixedSize()
                }
                .buttonStyle(.plain)
                .help(details(info))
                if Features.synthFix, needsFix(info) {
                    Button("Fix") {
                        if let track = store.linkedTrack { HelperBridge.requestSynthCheck(track: track, fixRange: bendRange) }
                    }
                    .buttonStyle(.glass)
                    .controlSize(.mini)
                    .fixedSize()
                    .help(info.live?.mpeOn == false
                          ? "Turn on the synth's MPE switch and set its bend range to \(Int(bendRange))."
                          : "Turn on MIDI Mono Mode (base channel 1) and set the synth's bend range to \(Int(bendRange)).")
                }
            }
        }
    }

    /// Logic's own instruments: MIDI Mono Mode must be on (base channel 1) and the ranges must match.
    /// "On (Base Channel 1)" (Alchemy), "On (Common Base Channel 1)" (Retro Synth)… but not "Channel 16"
    private func modeOK(_ l: HelperBridge.SynthInfo.Live) -> Bool {
        let m = l.monoMode ?? ""
        return m.hasPrefix("On") && m.range(of: #"Channel 1(?![0-9])"#, options: .regularExpression) != nil
    }

    private func needsFix(_ i: HelperBridge.SynthInfo) -> Bool {
        if i.live?.mpeOn == false { return true }          // the synth's own MPE switch is off
        // No live reading yet, but a bend parameter and a warning: Fix reads and sets in one go
        if i.live?.bendRange == nil, i.live?.monoMode == nil, i.live?.followsMPE != true, !i.bendParams.isEmpty {
            return true
        }
        guard let l = i.live, l.followsMPE != true, l.monoMode != nil || l.bendRange != nil else { return false }
        return (l.monoMode != nil && !modeOK(l)) || (l.bendRange.map { $0 != bendRange } ?? false)
    }

    private func verdict(_ i: HelperBridge.SynthInfo) -> Verdict {
        if i.instrument == "No instrument" { return .warn }
        if let l = i.live, l.monoMode != nil {
            if !modeOK(l) { return .bad }
            if let r = l.bendRange, r != bendRange { return .warn }
            return .ok
        }
        if let l = i.live, l.mpeOn == false { return .bad }   // its own MPE switch is off
        // Third-party: a plain ✓ only when its MPE switch was seen on (or it says it's MPE)
        let mpeSeen = i.live?.mpeOn == true || i.supportsMPE == true || i.mpeTest == true
        let hasSwitch = i.live?.mpeOn != nil || i.live?.mpeSwitchName != nil || i.live?.followsMPE == true || i.knownNote?.contains("“MPE”") == true
        if i.mpeTest == false && !hasSwitch { return .bad }   // tested: one bend for all its notes
        if let l = i.live, l.followsMPE == true { return mpeSeen ? .ok : .unknown }
        if let l = i.live, let r = l.bendRange {          // third-party: its real bend-range parameter
            if r != bendRange { return .warn }
            return mpeSeen ? .ok : .unknown
        }
        if let max = i.maxBendRange, bendRange > max { return .warn }
        if i.supportsMPE == false && i.knownNote == nil && i.bendParams.isEmpty { return .bad }
        if i.supportsMPE == true || i.mpeTest == true { return .ok }      // nothing read from a third-party synth yet: not a ✓
        return .unknown
    }

    /// "<synth> · <MPE?> · <range>": is it compatible, and what bend range it's on.
    private func text(_ i: HelperBridge.SynthInfo, _ v: Verdict) -> String {
        if i.instrument == "No instrument" { return "No instrument loaded" }
        let l = i.live
        let mpe: String
        if let l, l.monoMode != nil {
            mpe = modeOK(l) ? "MPE ready" : "MIDI Mono Mode off"
        } else if l?.mpeOn == false {
            mpe = "MPE off"
        } else if l?.mpeOn == true || i.supportsMPE == true || i.mpeTest == true {
            mpe = "MPE"
        } else if v == .bad {
            mpe = "no MPE"
        } else {
            mpe = "MPE? check the synth"
        }
        var range: String?
        if l?.followsMPE == true {
            range = "range MPE"
        } else if let r = l?.bendRange {
            range = r == bendRange ? "range \(Int(r))" : "range \(Int(r)) ≠ \(Int(bendRange))"
        } else if let max = i.maxBendRange {
            range = "max \(Int(max))"
        }
        return ([i.instrument, mpe] + (range.map { [$0] } ?? [])).joined(separator: " · ")
    }

    private func icon(_ v: Verdict) -> String {
        switch v {
        case .ok: return "checkmark.circle"
        case .warn: return "exclamationmark.triangle"
        case .bad: return "xmark.circle"
        case .unknown: return "questionmark.circle"
        }
    }

    private func color(_ v: Verdict) -> Color {
        switch v {
        case .ok: return theme.ok
        case .warn: return .orange
        case .bad: return .red
        case .unknown: return .secondary
        }
    }

    private func details(_ i: HelperBridge.SynthInfo) -> String {
        var lines = ["\(i.instrument)\(i.manufacturer.map { " by \($0)" } ?? "")"]
        if let note = i.knownNote { lines.append(note) }
        if let tested = i.mpeTest {
            lines.append(tested ? "Tested: each note bends on its own (MPE)." : "Tested: bending one note moves the others (no MPE).")
        } else if let why = i.mpeTestNote {
            lines.append("MPE test: couldn't tell (\(why)).")
        }
        if let mpe = i.supportsMPE { lines.append("Says it supports MPE: \(mpe ? "yes" : "no") (many synths don't say)") }
        for p in i.bendParams { lines.append("Parameter “\(p.name)”: \(Int(p.min))…\(Int(p.max)) \(p.unit)") }
        if let max = i.maxBendRange, bendRange > max {
            lines.append("Bend range \(Int(bendRange)) is above this synth's maximum (\(Int(max))): curves will be cut short. Lower Bend range to \(Int(max)).")
        }
        if let problem = i.problem { lines.append(problem) }
        if let name = i.live?.mpeSwitchName, let v = i.live?.mpeSwitch {
            lines.append("“\(name)”: \(v)\(i.live?.mpeOn == false ? " — off: the synth ignores per-note bends. Turn it on in the synth." : "")")
        } else if i.supportsMPE != true, i.mpeTest != true, i.live?.monoMode == nil {   // not one of Logic's own instruments
            lines.append("Most third-party synths have their own MPE switch (Diva: “MPE Support” at the bottom of the MAIN tab; Arturia: MPE in the side panel's MIDI settings). MPE+ can't see it from Logic: with it off, the synth ignores the per-note bends.")
        }
        if let l = i.live {
            if let mode = l.monoMode { lines.append("MIDI Mono Mode: \(mode)\(modeOK(l) ? "" : " — needs On (Base Channel 1) for per-note bends")") }
            for (name, value) in (l.bendParams ?? [:]).sorted(by: { $0.key < $1.key }) { lines.append("\(name): \(value)") }
            if l.monoMode == nil, let r = l.bendRange, r != bendRange {
                lines.append(l.maxAvailable.map { $0 < bendRange } == true
                    ? "This synth goes up to \(Int(l.maxAvailable ?? 0)): set MPE+'s Bend range to \(Int(l.maxAvailable ?? 0)) to match."
                    : "Set the synth's bend range to \(Int(bendRange)), or MPE+'s Bend range to \(Int(r)), so slides come out the size you draw them.")
            }
            if l.followsMPE == true {
                lines.append("Its bend range is set to “MPE”: it uses the range MPE+ sends (\(Int(bendRange))).")
            } else if i.supportsMPE == false {
                lines.append("This synth doesn't say it supports MPE. If it isn't MPE-aware, each note's bend also moves the other notes: single-note lines are fine, chords won't be.")
            }
            if l.monoMode != nil, let r = l.bendRange { lines.append("Mono Mode Bend Range: \(Int(r))\(r == bendRange ? "" : " — MPE+ uses \(Int(bendRange)), so bends would come out \(r > bendRange ? "too big" : "too small")")") }
            if let note = l.note { lines.append(note) }
            lines.append("Click to read the settings again.")
        } else {
            lines.append("Can't see the value set in your project; MPE+ also sends its range to the synth.")
        }
        return lines.joined(separator: "\n")
    }
}

/// Shows which Logic track the notes come from. Always one line.
struct FollowBadge: View {
    @Environment(\.theme) private var theme
    @ObservedObject var store: MPEdrawStore
    var compact = false

    var body: some View {
        Group {
            switch store.followState {
            case .live(let track, let ownWindow):
                // Exactly what this MPE+ shows: track number + name, its regions, and the helper's check
                // Notes outside the track's regions are hidden by MPE+ (region moved away): not a problem
                let ok = store.windowCheck == nil || store.windowCheck == "ok" || store.hiddenNotes > 0
                Label(compact ? identityShort(track) : identity(track, ownWindow: ownWindow),
                      systemImage: ok ? "dot.radiowaves.left.and.right" : "exclamationmark.triangle")
                    .foregroundColor(ok ? theme.ok : .orange)
                    .help(details(ownWindow: ownWindow))
            case .opening:
                Label(compact ? "Opening…" : "Opening Piano Roll…", systemImage: "hourglass")
                    .foregroundColor(.secondary)
            case .otherTrack(let track):
                HStack(spacing: 6) {
                    if !compact { Text("Piano Roll shows “\(track)”").foregroundColor(.secondary) }
                    Button("Follow it") { store.followCurrentPianoRoll() }.buttonStyle(.glass).controlSize(.small)
                }
            case .noPianoRoll:
                Text(compact ? "No Piano Roll" : "Open the Piano Roll to sync").foregroundColor(.secondary)
            case .helperOff:
                Text(compact ? "No helper" : "Helper not running").foregroundColor(.orange)
            }
        }
        .uiFont(11)
        .lineLimit(1)
        .fixedSize()
    }

    private var trackNumber: String? { store.linkedTrack?.split(separator: ":").first.map(String.init) }

    private func identityShort(_ name: String) -> String { trackNumber.map { "\($0) · \(name)" } ?? name }

    private func identity(_ name: String, ownWindow: Bool) -> String {
        let regions = store.regionSpans.count
        var text = trackNumber.map { "Track \($0) · \(name)" } ?? name
        if regions > 0 { text += " · \(regions) region\(regions == 1 ? "" : "s")" }
        if store.windowCheck == "ok" || store.hiddenNotes > 0 { text += " ✓" }
        if store.hiddenNotes > 0 { text += " · \(store.hiddenNotes) hidden" }
        if !ownWindow { text += " (main editor)" }
        return text
    }

    /// Bar.beat as Logic shows it (bar 1 = position 0).
    private func position(_ q: Double) -> String {
        let bar = Int((q / store.barLength).rounded(.down)) + 1
        let beat = Int(((q - Double(bar - 1) * store.barLength) / store.beatLength).rounded(.down)) + 1
        return "\(bar).\(beat)"
    }

    private func details(ownWindow: Bool) -> String {
        var lines: [String] = []
        if let t = store.linkedTrack { lines.append("Track \(t.replacingOccurrences(of: ":", with: " “"))”") }
        lines.append(ownWindow ? "Reading its own Piano Roll window in Logic." : "Reading Logic's main Piano Roll.")
        for r in store.regionSpans { lines.append("Region “\(r.name)”: \(position(r.start)) → \(position(r.end))") }
        if store.hiddenNotes > 0 {
            lines.append("\(store.hiddenNotes) note(s) in its window are no longer inside this track's regions (their region was moved to another track): hidden here and not bent. Their curves are kept and come back with them.")
        } else if let check = store.windowCheck {
            lines.append(check == "ok" ? "Check: every note is inside these regions." : "Check: \(check).")
        }
        lines.append("Time signature \(store.beatsPerBar)/\(store.beatUnit)")
        if let id = store.instanceID { lines.append("MPE+ id \(id)") }
        return lines.joined(separator: "\n")
    }
}

/// Shown until the plugin has notes.
struct WaitingScreen: View {
    @Environment(\.theme) private var theme
    @ObservedObject var store: MPEdrawStore

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Text(title)
                .uiFont(34, weight: .bold)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .padding(.horizontal, 24)
            Text(subtitle)
                .uiFont(13)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            GlassEffectContainer(spacing: 10) {
                VStack(spacing: 10) {
                    if case .otherTrack = store.followState {
                        Button("Follow the track that's open") { store.followCurrentPianoRoll() }
                            .buttonStyle(.glassProminent)
                            .hoverLift()
                    }
                    if store.emptyTrack == nil {
                        Button("Open this track's Piano Roll") { store.editorOpened(manual: true) }
                            .buttonStyle(.glassProminent)
                            .hoverLift()
                    } else if store.regionAppeared {
                        Button("Use the new region") { store.useNewRegion() }
                            .buttonStyle(.glassProminent)
                            .hoverLift()
                    }
                    Button("Choose MIDI File…") { chooseFile() }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .hoverLift()
                }
            }
            if let message = store.importMessage {
                Text(message)
                    .uiFont(12)
                    .foregroundColor(.orange)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
                    .textSelection(.enabled)
            }
            Spacer()
            helperLine
                .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var title: String {
        guard let track = store.emptyTrack else { return "Open your region in the Piano Roll" }
        let number = track.split(separator: ":").first.map(String.init) ?? ""
        return "No region on track \(number) “\(MPEdrawStore.displayName(track))”"
    }

    private var subtitle: String {
        if store.emptyTrack != nil {
            return store.regionAppeared
                ? "A region is on this track now. Click below to use it (selects it in Logic once)."
                : "Draw or record a region on this track, then click “Use the new region”."
        }
        switch store.followState {
        case .otherTrack(let track):
            return "Logic's Piano Roll is showing “\(track)”, which isn't linked to this plugin yet."
        case .opening:
            return "Opening a Piano Roll window for this track in Logic…"
        default:
            return "MPE+ mirrors Logic's Piano Roll live: edit notes there, draw pitch curves here."
        }
    }

    @ViewBuilder private var helperLine: some View {
        switch store.helperState {
        case .running:
            Label("Helper ready", systemImage: "checkmark.circle.fill")
                .uiFont(11).foregroundColor(theme.ok)
        case .needsPermission:
            Label("Helper needs permission: System Settings → Privacy & Security → Accessibility → MPEdraw",
                  systemImage: "exclamationmark.triangle.fill")
                .uiFont(11).foregroundColor(.orange)
        case .notRunning:
            Label("Starting helper…", systemImage: "hourglass")
                .uiFont(11).foregroundColor(.secondary)
        }
    }

    private func chooseFile() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType.midi]
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) {
                store.importMIDI(data)
            } else {
                store.importMessage = "Couldn't read \(url.lastPathComponent)."
            }
        }
        #endif
    }
}

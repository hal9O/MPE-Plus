//
//  SynthPrompt.swift
//  MPEdrawExtension
//
//  The synth set-up pop-up: an Apple-style alert inside MPE+'s window that says what to change in the
//  track's synth for per-note slides, and asks you to confirm when you've done it. MPE+ doesn't change the
//  synth itself (Features.synthFix); it reads what it can and believes you for the rest (e.g. a third-party
//  synth's own MPE switch, which Logic doesn't show).
//

import Combine
import SwiftUI

/// What the track's synth needs, worked out from what the helper read.
struct SynthAdvice: Equatable {
    var instrument: String
    var title: String
    var steps: [String]
    /// Something MPE+ read itself (not just "can't tell"): if it's still wrong after you confirmed, ask again.
    var readableProblem: Bool
    /// The synth can't do per-note bends at all: only an OK button.
    var noMPE = false
    /// The synth's range differs from MPE+'s: offer to use the synth's range in MPE+ instead.
    var useSynthRange: Double?

    static func modeOK(_ l: HelperBridge.SynthInfo.Live) -> Bool {
        let m = l.monoMode ?? ""
        return m.hasPrefix("On") && m.range(of: #"Channel 1(?![0-9])"#, options: .regularExpression) != nil
    }

    /// nil = nothing to do (all good, nothing loaded, or not read yet).
    static func make(_ i: HelperBridge.SynthInfo, bendRange: Double) -> SynthAdvice? {
        let name = i.instrument
        guard name != "No instrument", name != "?" else { return nil }
        let range = Int(bendRange)
        let l = i.live

        // Logic's own instruments: everything is readable
        if let l, l.monoMode != nil {
            var steps: [String] = []
            if !modeOK(l) {
                steps.append("Open \(name) and click the disclosure triangle at the bottom of its window (extended parameters).")
                steps.append("Set MIDI Mono Mode to “On” with base channel 1 (e.g. “On (Base Channel 1)”).")
            }
            var useSynth: Double?
            if let r = l.bendRange, r != bendRange {
                steps.append("Set Mono Mode Bend Range to \(range) — or use \(Int(r)) in MPE+ instead.")
                useSynth = r
            }
            guard !steps.isEmpty else { return nil }
            return SynthAdvice(instrument: name, title: "Set up \(name) for MPE", steps: steps,
                               readableProblem: true, useSynthRange: useSynth)
        }

        // Logic's own instruments, not read (MPE+ doesn't open their window): what they always need
        if l?.monoMode == nil, i.supportsMPE == true, let note = i.knownNote, note.contains("Mono Mode") {
            return SynthAdvice(instrument: name, title: "Set up \(name) for MPE",
                               steps: ["Open \(name) and click the disclosure triangle at the bottom of its window (extended parameters).",
                                       "Set MIDI Mono Mode to “On” with base channel 1, and Mono Mode Bend Range to \(range)."],
                               readableProblem: false)
        }

        // A synth that doesn't take per-note bends (tested by the helper, or no sign of MPE at all)
        let hasSwitch = l?.mpeOn != nil || l?.mpeSwitchName != nil || l?.followsMPE == true || i.knownNote?.contains("“MPE”") == true
        if i.mpeTest == false && !hasSwitch
            || i.mpeTest == nil && i.supportsMPE == false && i.knownNote == nil && i.bendParams.isEmpty && l?.mpeOn == nil {
            let tested = i.mpeTest == false
            return SynthAdvice(instrument: name, title: tested ? "\(name) doesn't do MPE" : "\(name) may not support MPE",
                               steps: [tested
                                       ? "MPE+ tested \(name): bending one note moved the other notes too, so notes can't each bend their own way on it."
                                       : "MPE+ found no MPE setting in \(name): its pitch bend moves every note that's sounding, so notes can't each bend their own way on it.",
                                       "MPE+ still does it: it plays \(name) on one channel and renders the notes that bend differently. MPE+ Audio, in an audio effect slot after \(name), plays them back in place."],
                               readableProblem: false, noMPE: true)
        }

        // Third-party synths: their own MPE switch, and their bend range
        var steps: [String] = []
        var readable = false
        if l?.mpeOn == false {
            steps.append("Turn on “\(l?.mpeSwitchName ?? "MPE")” in \(name) — it's off.")
            readable = true
        } else if l?.mpeOn != true && i.supportsMPE != true && i.mpeTest != true {
            steps.append(mpeSwitchHint(i))
        }
        var useSynth: Double?
        if l?.followsMPE == true {
            // its range follows the MPE setup MPE+ sends
        } else if let r = l?.bendRange, r != bendRange {
            steps.append("Set \(name)'s pitch bend range to \(range) — or use \(Int(r)) in MPE+ instead.")
            useSynth = r
            readable = true
        } else if l?.bendRange == nil {
            if let max = i.maxBendRange, bendRange > max {
                steps.append("\(name)'s bend range goes up to \(Int(max)): set it to \(Int(max)) and use \(Int(max)) in MPE+ too.")
                useSynth = max
            } else if !i.bendParams.isEmpty || i.knownNote != nil {
                steps.append("Set \(name)'s pitch bend range (up and down) to \(range), or to “MPE” if it offers that.")
            }
        }
        guard !steps.isEmpty else { return nil }
        return SynthAdvice(instrument: name, title: "Set up \(name) for MPE", steps: steps,
                           readableProblem: readable, useSynthRange: useSynth)
    }

    /// Where the MPE switch is, for synths we know about.
    private static func mpeSwitchHint(_ i: HelperBridge.SynthInfo) -> String {
        let name = i.instrument
        let maker = (i.manufacturer ?? "").lowercased()
        if name.hasPrefix("Diva") || name.hasPrefix("Hive") || name.hasPrefix("Bazille") || name.hasPrefix("ACE") || name.hasPrefix("Repro") || maker.contains("u-he") {
            return "Turn on “MPE Support” in \(name) (MAIN tab, at the bottom), with the voice Mode on a polyphonic setting."
        }
        if maker.contains("arturia") {
            return "Turn on MPE in \(name) (side panel ▸ MIDI settings)."
        }
        return "Turn on \(name)'s MPE mode (usually in its settings or MIDI page). Without it the synth ignores per-note bends."
    }

    /// Show the pop-up? Not after you confirmed — unless something MPE+ can read is still wrong since then.
    static func shouldPrompt(_ advice: SynthAdvice, info: HelperBridge.SynthInfo, confirmedAt: Date?, later: Bool) -> Bool {
        if let confirmedAt {
            guard advice.readableProblem, let readAt = info.live?.readAt else { return false }
            return readAt > confirmedAt.addingTimeInterval(1)
        }
        return !later
    }
}

/// The pop-up: dimmed window, a Liquid Glass card in the middle (macOS alert layout).
struct SynthPrompt: View {
    @Environment(\.theme) private var theme
    @ObservedObject var store: MPEdrawStore
    var advice: SynthAdvice
    var stillWrong: Bool
    var setBendRange: (Double) -> Void
    @Environment(\.uiScale) private var scale

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { }                          // the window behind waits for an answer

            GeometryReader { geo in
                card(maxHeight: max(180, geo.size.height - 32))
                    .frame(width: min(340 * scale, geo.size.width - 32))
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
        }
        .transition(.opacity.combined(with: .scale(scale: 0.96)))
    }

    private func card(maxHeight: CGFloat) -> some View {
        VStack(spacing: 12) {
            Image(systemName: advice.noMPE ? "exclamationmark.triangle.fill" : "slider.horizontal.3")
                .uiFont(30, weight: .medium)
                .foregroundStyle(advice.noMPE ? Color.yellow : theme.accent)
                .frame(height: 34)
            Text(stillWrong ? "\(advice.instrument) still isn't set up" : advice.title)
                .uiFont(13, weight: .bold)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            stepsArea(roomForSteps: maxHeight - 200)

            buttons
        }
        .padding(18)
        .fixedSize(horizontal: false, vertical: true)       // as tall as its content, like a normal alert
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        .shadow(color: .black.opacity(0.35), radius: 20, y: 8)
    }

    /// The steps; they only scroll when the window is too short to show them all.
    @ViewBuilder private func stepsArea(roomForSteps: CGFloat) -> some View {
        if roomForSteps >= 150 {
            steps
        } else {
            ScrollView { steps }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: max(40, roomForSteps))
        }
    }

    private var steps: some View {
                VStack(alignment: .leading, spacing: 6) {
                    if stillWrong {
                        Text("MPE+ read the synth again after you confirmed, and this is still needed:")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(advice.steps.enumerated()), id: \.offset) { n, step in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            if advice.steps.count > 1 { Text("\(n + 1).").monospacedDigit().foregroundStyle(.secondary) }
                            Text(step).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .uiFont(11)
                .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var buttons: some View {
            VStack(spacing: 8) {
                if let r = advice.useSynthRange {
                    Button("Use \(Int(r)) in MPE+") {
                        setBendRange(r)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    .hoverLift(scale: 1.03)
                    .frame(maxWidth: .infinity)
                    .help("Sets MPE+'s Bend range to \(Int(r)), the synth's range, so slides come out the size you draw them.")
                }
                if advice.noMPE {
                    // The way per-note bends work on it: One channel + MPE+ Audio (asked for next if it's missing)
                    Button { store.useOneChannel(for: advice.instrument) } label: {
                        Text("Use One Channel + MPE+ Audio").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .hoverLift(scale: 1.03)
                    .help("Switches MPE+ to One channel: notes that bend differently are rendered, and MPE+ Audio plays them.")
                }
                HStack(spacing: 8) {
                    if !advice.noMPE {
                        Button { store.synthSetupLater(advice.instrument) } label: {
                            Text("Later").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                        .keyboardShortcut(.cancelAction)
                        .hoverLift(scale: 1.03)
                    }
                    if advice.noMPE {
                        Button { store.confirmSynthSetup(advice.instrument) } label: {
                            Text("Keep MPE").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                        .keyboardShortcut(.cancelAction)
                        .hoverLift(scale: 1.03)
                    } else {
                        Button { store.confirmSynthSetup(advice.instrument) } label: {
                            Text("I've Done It").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                        .keyboardShortcut(.defaultAction)
                        .hoverLift(scale: 1.03)
                    }
                }
                .controlSize(.large)
            }
    }
}

/// One-channel mode, first play after loading: MPE+ needs the synth's patch (to learn how it bends) and
/// MPE+ Audio (to play the rendered notes). Same look as the synth set-up pop-up.
struct BendPrompt: View {
    @Environment(\.theme) private var theme
    @Environment(\.uiScale) private var scale
    @ObservedObject var store: MPEdrawStore

    private var synth: String { store.trackInfo?.instrument ?? "the synth" }
    private var needsPatch: Bool { store.trackInfo?.patchStatus != "ok" }
    private var needsAudio: Bool { store.trackInfo?.audio == nil }

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { }
            VStack(spacing: 12) {
                Image(systemName: "waveform.path")
                    .uiFont(30, weight: .medium)
                    .foregroundStyle(theme.accent)
                    .frame(height: 34)
                Text("Let MPE+ learn \(synth)'s pitch bend")
                    .uiFont(13, weight: .bold)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 6) {
                    if needsPatch {
                        Label("Capture \(synth)'s patch. MPE+ measures how far it bends and follows that, so you never set a bend range by hand. Notes it can't bend that far are rendered.", systemImage: "1.circle")
                    }
                    if needsAudio {
                        Label("Put MPE+ Audio in the first audio effect slot after \(synth): it plays the rendered notes.", systemImage: needsPatch ? "2.circle" : "1.circle")
                    }
                }
                .uiFont(11)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button("Not now") { store.showBendPrompt = false }
                        .buttonStyle(.glass)
                    if needsPatch {
                        Button("Capture patch") { store.capturePatchFromPrompt() }
                            .buttonStyle(.glassProminent)
                    }
                }
                .controlSize(.regular)
            }
            .padding(18)
            .frame(width: 340 * scale)
            .fixedSize(horizontal: false, vertical: true)
            .glassEffect(.regular, in: .rect(cornerRadius: 22))
            .shadow(color: .black.opacity(0.35), radius: 20, y: 8)
        }
    }
}

/// MPE+ has a newer copy of this track's drawings than the one Logic opened (Logic crashed or closed
/// without saving). The session map keeps that copy inside the project.
struct RecoveryPrompt: View {
    @Environment(\.theme) private var theme
    @Environment(\.uiScale) private var scale
    @ObservedObject var store: MPEdrawStore
    var offer: MPEdrawStore.RecoveryOffer

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { }
            VStack(spacing: 12) {
                Image(systemName: "clock.arrow.circlepath")
                    .uiFont(30, weight: .medium)
                    .foregroundStyle(theme.accent)
                    .frame(height: 34)
                Text("Recover your drawings?")
                    .uiFont(13, weight: .bold)
                Text("MPE+ kept a newer copy of this track's curves (\(offer.curved) curved note\(offer.curved == 1 ? "" : "s"), "
                     + "\(offer.date.formatted(date: .abbreviated, time: .shortened))) than the one Logic opened. "
                     + "Logic may have quit without saving, or crashed.")
                    .uiFont(11)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button("Keep Logic's") { store.declineRecovery() }
                        .buttonStyle(.glass)
                    Button("Recover") { store.acceptRecovery() }
                        .buttonStyle(.glassProminent)
                }
                .controlSize(.regular)
            }
            .padding(18)
            .frame(width: 340 * scale)
            .fixedSize(horizontal: false, vertical: true)
            .glassEffect(.regular, in: .rect(cornerRadius: 22))
            .shadow(color: .black.opacity(0.35), radius: 20, y: 8)
        }
    }
}


/// Dynamic-Island-style pop-down while the helper records a hardware synth: what it's doing, a progress bar
/// (moving smoothly during each pass), and that playback is held until it's done.
struct HardwareRenderIsland: View {
    @Environment(\.theme) private var theme
    let progress: HelperBridge.RenderProgress

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let amount = self.fraction(at: context.date)
            HStack(spacing: 10) {
                Image(systemName: "waveform")
                    .uiFont(13, weight: .semibold)
                    .foregroundStyle(theme.accent)
                    .symbolEffect(.variableColor.iterative, options: .repeating)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(progress.phase).uiFont(11, weight: .semibold).lineLimit(1)
                        Spacer(minLength: 8)
                        if progress.total > 0 {
                            Text("\(min(progress.done + 1, progress.total)) of \(progress.total)")
                                .uiFont(11, monospaced: true)
                                .foregroundStyle(.secondary)
                                .fixedSize()
                        }
                    }
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.12))
                        if let amount {
                            GeometryReader { geo in
                                Capsule().fill(theme.accent).frame(width: max(6, geo.size.width * amount))
                            }
                        } else {
                            GeometryReader { geo in
                                let t = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                                Capsule().fill(theme.accent)
                                    .frame(width: geo.size.width * 0.3)
                                    .offset(x: (geo.size.width * 1.3) * t - geo.size.width * 0.3)
                            }
                            .clipShape(Capsule())
                        }
                    }
                    .frame(height: 4)
                    Text("Plays from previews meanwhile: the real recordings replace them.")
                        .uiFont(10)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(width: 320)
            .background(Capsule().fill(Color.black.opacity(0.55)))
            .glassEffect(.regular, in: Capsule())
            .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
        }
    }

    /// nil: no total yet (listening to the synth), the bar sweeps.
    private func fraction(at date: Date) -> Double? {
        guard progress.total > 0 else { return nil }
        let inPass = progress.passSeconds > 0
            ? min(0.97, (date.timeIntervalSince1970 - progress.passStarted) / progress.passSeconds) : 0
        return min(1, (Double(progress.done) + max(0, inPass)) / Double(progress.total))
    }
}


/// While Logic is stopped: a small ring in MPE+'s toolbar for the hardware recording, with the time left.
struct HardwareProgressRing: View {
    @Environment(\.theme) private var theme
    let progress: HelperBridge.RenderProgress
    var compact = false

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 15.0)) { context in
            let now = context.date.timeIntervalSince1970
            let inPass = progress.passSeconds > 0 ? min(0.97, max(0, (now - progress.passStarted) / progress.passSeconds)) : 0
            let amount = progress.total > 0 ? min(1, (Double(progress.done) + inPass) / Double(progress.total)) : nil
            let left = progress.total > 0
                ? max(0, Double(progress.total - progress.done) * progress.passSeconds - (now - progress.passStarted)) : nil
            HStack(spacing: 6) {
                ZStack {
                    Circle().stroke(Color.white.opacity(0.15), lineWidth: 2.5)
                    if let amount {
                        Circle().trim(from: 0, to: max(0.03, amount))
                            .stroke(theme.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    } else {
                        Circle().trim(from: 0, to: 0.25)
                            .stroke(theme.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.2) / 1.2 * 360))
                    }
                }
                .frame(width: 14, height: 14)
                if !compact {
                    Text(left.map { "Recording · \(Int($0.rounded(.up))) s left" } ?? progress.phase)
                        .uiFont(11, weight: .medium)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .help(progress.phase + (progress.total > 0 ? " (\(min(progress.done + 1, progress.total)) of \(progress.total))" : ""))
        }
    }
}


/// A hardware synth's first round (MPE+, over the blurred window): until every note can play.
struct InitialisingSynth: View {
    let name: String
    let progress: HelperBridge.RenderProgress?
    var soundChanged = false
    var title: String? = nil

    var body: some View {
        VStack(spacing: 14) {
            GlowRing(progress: progress)
            Text(title ?? "Initialising \(name)…").uiFont(15, weight: .semibold)
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 26)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
    }
}

/// The progress ring of "Initialising" (MPE+ and MPE+ Audio): the accent gradient, glowing like the curves.
/// Fills with the helper's progress (moving during a pass); spins while there's no count yet.
struct GlowRing: View {
    let progress: HelperBridge.RenderProgress?
    var size: CGFloat = 46
    var lineWidth: CGFloat = 4

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let now = context.date.timeIntervalSince1970
            let amount: Double? = progress.flatMap { p in
                guard p.total > 0 else { return nil }
                let inPass = p.passSeconds > 0 ? min(0.97, max(0, (now - p.passStarted) / p.passSeconds)) : 0
                return min(1, (Double(p.done) + inPass) / Double(p.total))
            }
            let spin = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.1) / 1.1 * 360
            let pulse = 0.75 + 0.25 * sin(context.date.timeIntervalSinceReferenceDate * 2.4)
            ZStack {
                Circle().stroke(Color.white.opacity(0.10), lineWidth: lineWidth)
                Circle()
                    .trim(from: 0, to: amount.map { max(0.03, $0) } ?? 0.28)
                    .stroke(Accent.gradient, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(amount == nil ? spin : -90))
                    .shadow(color: Accent.glow.opacity(0.9 * pulse), radius: 4)
                    .shadow(color: Accent.glow.opacity(0.5 * pulse), radius: 10)
            }
            .frame(width: size, height: size)
            .animation(.smooth(duration: 0.25), value: amount ?? -1)
        }
    }
}

/// Over MPE+'s window when the track's instrument needs MPE+ Audio and there's none on the track.
struct NeedsAudioCard: View {
    let instrument: String?
    let hardware: Bool
    var dismiss: (() -> Void)?

    private var name: String {
        guard let instrument, !instrument.isEmpty, instrument != "?", instrument != "External", !instrument.hasPrefix("External Instrument") else {
            return hardware ? "Your external synth" : "This synth"
        }
        return instrument
    }

    private var reason: String {
        hardware
            ? "\(name)'s sound comes back through your audio interface. MPE+ Audio brings it into Logic and plays the notes MPE+ records from the synth, so every bend sounds right."
            : "\(name) has one pitch bend for all its notes, so notes that bend differently at the same time can't all play on it. MPE+ renders those notes, and MPE+ Audio plays them back in place."
    }

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform.badge.plus")
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(Accent.gradient)
                .shadow(color: Accent.glow.opacity(0.8), radius: 4)
                .shadow(color: Accent.glow.opacity(0.4), radius: 10)
            Text("Add MPE+ Audio to this track").uiFont(15, weight: .semibold)
            Text(reason)
                .uiFont(11)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 320)
            Text("Put it in an Audio FX slot of this track, after the instrument.")
                .uiFont(11, weight: .medium)
                .multilineTextAlignment(.center)
            if let dismiss {
                Button("Not now", action: dismiss)
                    .buttonStyle(.glass)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 26)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
    }
}

/// One channel + renders: everything MPE+ needs before the editor opens, one step after the other —
/// MPE+ Audio on the track, the synth's patch captured (a click: the helper never opens the synth by itself),
/// its pitch bend learned (automatic). "Continue anyway" only when a step failed.
struct SynthSetupCard: View {
    @Environment(\.theme) private var theme
    @ObservedObject var store: MPEdrawStore

    private var synth: String {
        let i = store.trackInfo?.instrument ?? ""
        return i.isEmpty || i == "?" ? "the synth" : i
    }
    private var capturing: Bool { store.trackInfo?.patchStatus == "capturing" }

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform.badge.plus")
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(Accent.gradient)
                .shadow(color: Accent.glow.opacity(0.8), radius: 4)
                .shadow(color: Accent.glow.opacity(0.4), radius: 10)
            Text("Set up \(synth) for MPE+").uiFont(15, weight: .semibold)
            Text("\(synth) has one pitch bend for all its notes. MPE+ renders the notes that bend differently, and MPE+ Audio plays them back in place.")
                .uiFont(11)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 320)
            VStack(alignment: .leading, spacing: 10) {
                step(1, done: store.setupAudioReady, working: false,
                     text: store.setupAudioReady ? "MPE+ Audio is on this track" : "Add MPE+ Audio in an Audio FX slot after \(synth)")
                HStack(spacing: 8) {
                    step(2, done: store.setupPatchReady, working: capturing,
                         text: store.setupPatchReady ? "Patch fetched" : capturing ? "Fetching \(synth)'s patch…"
                            : store.setupAudioReady ? "Click Fetch patch" : "Fetch \(synth)'s patch (automatic)")
                    Spacer(minLength: 8)
                    if !store.setupPatchReady && !capturing && store.setupAudioReady {
                        Button(store.setupFetchFailed ? "Try again" : "Fetch patch") {
                            store.capturePatchFromPrompt()
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.small)
                    }
                }
                step(3, done: store.setupBendReady, working: store.setupPatchReady && !store.setupBendReady && store.setupProblem == nil,
                     text: store.setupBendReady ? "Pitch bend learned" : store.setupPatchReady ? "Learning \(synth)'s pitch bend…" : "Learn its pitch bend")
            }
            .frame(maxWidth: 320, alignment: .leading)
            if let problem = store.setupProblem {
                Text(problem)
                    .uiFont(11)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 320)
                Button("Continue anyway") { store.needsAudioDismissed = true }
                    .buttonStyle(.glass)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 26)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
        .animation(.smooth(duration: 0.25), value: store.setupAudioReady)
        .animation(.smooth(duration: 0.25), value: store.setupPatchReady)
        .animation(.smooth(duration: 0.25), value: store.setupBendReady)
    }

    @ViewBuilder private func step(_ n: Int, done: Bool, working: Bool, text: String) -> some View {
        HStack(spacing: 8) {
            Group {
                if done {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.ok)
                } else if working {
                    GlowRing(progress: nil, size: 14, lineWidth: 2)
                } else {
                    Image(systemName: "\(n).circle").foregroundStyle(.secondary)
                }
            }
            .frame(width: 16, height: 16)
            Text(text)
                .uiFont(12, weight: done ? .regular : .medium)
                .foregroundStyle(done ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The synth does MPE but MPE+ Audio is on the track: it isn't needed (same words as MPE+ Audio's screen).
struct AudioNotNeededCard: View {
    let instrument: String
    let ok: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(Accent.gradient)
                .shadow(color: Accent.glow.opacity(0.7), radius: 4)
            Text("MPE+ Audio isn't needed with \(instrument)").uiFont(15, weight: .semibold)
                .multilineTextAlignment(.center)
            Text("It does MPE: MPE+ plays every note's bend on it directly. You can remove MPE+ Audio from this track.")
                .uiFont(11)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 320)
            Button("OK", action: ok)
                .buttonStyle(.glassProminent)
                .controlSize(.small)
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 26)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
    }
}

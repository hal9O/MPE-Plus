//
//  AudioPluginView.swift
//  MPEdrawExtension
//
//  MPE+ Audio's window. One status at the top (worded like MPE+'s), then:
//  - Synth: a plug-in (its captured patch) or a hardware synth (a setup checklist that folds away once done, its
//    MIDI out / audio in / MIDI channel; MPE+ follows that channel)
//  - Rendered notes: what plays live, from previews, recorded (Record now when recording is manual)
//  - Advanced (closed): rendering method, latency offset, Record again, when the synth may be recorded
//

import Combine
import SwiftUI

struct AudioPluginView: View {
    @ObservedObject var store: AudioStore
    @State private var showAdvanced = false
    @State private var showSetup = false

    /// The track's synth does MPE and MPE+ plays it in MPE (no renders): nothing for this plug-in to do.
    private var notNeeded: Bool {
        store.info?.mpeCapable == true && !store.hardwareOn && store.manifest == nil
    }

    private var notNeededScreen: some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(Accent.gradient)
                .shadow(color: Accent.glow.opacity(0.7), radius: 4)
            Text("Not needed with \(store.info?.instrument ?? "this synth")").font(.system(size: 17, weight: .semibold))
            Text("It does MPE: MPE+ plays every note's bend on it directly. You can remove MPE+ Audio from this track.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 28)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
    }

    /// No MPE+ on this track (yet): MPE+ is the one that knows its track and claims this plug-in; until then
    /// nothing happens here (the sound passes through untouched).
    private var unlinkedScreen: some View {
        VStack(spacing: 14) {
            Image(systemName: "link")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(Accent.gradient)
                .shadow(color: Accent.glow.opacity(0.7), radius: 4)
            Text("Unlinked").font(.system(size: 17, weight: .semibold))
            Text("Waiting for MPE+ on this track to claim it.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 28)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
    }

    var body: some View {
        ZStack {
            Color(white: 0.11).ignoresSafeArea()
            if store.info == nil || store.info?.midi == nil {
                unlinkedScreen
                    .transition(.opacity)
            } else if notNeeded {
                notNeededScreen
                    .transition(.opacity)
            } else if store.capturing && !store.hardwareOn {
                capturingScreen
            } else {
                ScrollView(.vertical) { content }
                    .scrollIndicators(.automatic)
                    .blur(radius: initialising ? 8 : 0)
                if initialising {
                    InitialisingSynth(name: store.hardwareMIDI, progress: store.progress)
                        .transition(.opacity)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    /// A hardware synth's first round: nothing can play every note yet and the helper is working on it.
    private var initialising: Bool {
        guard store.hardwareOn, !store.hardwareMIDI.isEmpty, store.info?.midi != nil else { return false }
        // First sampling of the synth's sound, or again after a patch tweak; never for edits
        return HelperBridge.initialising(info: store.info, manifest: store.manifest, progress: store.progress)
    }

    private var state: HelperBridge.TrackState {
        HelperBridge.trackState(info: store.info, manifest: store.manifest, progress: store.progress)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("MPE+ Audio").font(.system(size: 19, weight: .bold))
                Text("1.0").font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                StatePill(state: state)
            }
            section("Track") {
                Text(store.track.map(Self.displayName) ?? "Finding its track…")
                    .font(.system(size: 13, weight: .medium))
                if store.track != nil, store.info?.midi == nil {
                    note("Put MPE+ (MIDI FX) on this track.")
                }
            }
            section("Synth") {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(synthName).font(.system(size: 13, weight: .medium))
                        if !store.hardwareOn {
                            Text(patchLine).font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if !store.hardwareOn {
                        Button("Capture patch") { store.capturePatch() }
                            .buttonStyle(.glass)
                            .disabled(store.track == nil)
                            .help("Opens the synth's window, saves its patch for MPE+'s renders, and closes it again.")
                    }
                }
                // A hardware synth is recognised by itself (External Instrument on the track): no switch
                if store.hardwareOn {
                    hardwareFields
                } else if let n = store.info?.patchNote {
                    note(n)
                }
                if let b = bendLine { note(b) }
            }
            section("Rendered notes") {
                HStack {
                    Text(renderLine).font(.system(size: 13, weight: .medium))
                    Spacer()
                    if store.hardwareOn && store.recordPolicy == "manual" {
                        Button("Record now") { store.recordNow() }
                            .buttonStyle(.glassProminent)
                            .controlSize(.small)
                            .disabled(store.progress != nil)
                            .help("Plays the waiting notes on the synth and records them.")
                    }
                }
                if let d = state.detail { note(d) }
                if store.mixState == 2 { note("Rendered at another tempo: waiting for the new render (live notes still play).") }
            }
            advanced
            Text("Goes in the first audio effect slot, right after the synth.")
                .font(.system(size: 11, weight: .light)).foregroundStyle(.tertiary)
        }
        .padding(20)
        .animation(.smooth(duration: 0.25), value: showAdvanced)
        .animation(.smooth(duration: 0.25), value: setupDone)
    }

    // MARK: Hardware synth: setup checklist + I/O

    /// The three things a hardware synth needs; folds into one line once they're all done.
    private var steps: [(done: Bool, title: String, detail: String)] {
        let info = store.info
        let learned = info?.profileName != nil
        let soundBack = info?.liveBendUp != nil || (info?.learnStatus?.hasPrefix("Learned") ?? false) || store.liveState == 1 && info?.liveBendUp != nil
        return [
            (learned, "Synth learned",
             learned ? (info?.profileName ?? "") : "MPE+ learns how to talk to it: a few test notes, about 15 seconds."),
            (soundBack, "Its sound comes back",
             soundBack ? "On input\(store.hardwareInputs.count > 1 ? "s" : "") \(store.hardwareInputs.map(String.init).joined(separator: "–"))"
                       : "Heard on the first recording (or when learning). External Instrument's Audio Input can be None."),
            (info?.midi != nil, "MPE+ on channel \(store.hardwareChannel)",
             info?.midi != nil ? "It follows the channel set here" : "Put MPE+ (MIDI FX) on this track: it switches to One channel by itself."),
        ]
    }
    private var setupDone: Bool { !store.hardwareMIDI.isEmpty && steps.allSatisfy(\.done) }

    private var hardwareFields: some View {
        let io = store.hardwareIO
        let inputCount = max(1, io?.inputs ?? 8)
        var midi = io?.midi ?? []
        if !store.hardwareMIDI.isEmpty, !midi.contains(store.hardwareMIDI) { midi.append(store.hardwareMIDI) }
        let pairs = stride(from: 1, to: inputCount, by: 2).map { [$0, $0 + 1] }
        // Only what isn't known yet (External Instrument's settings are taken when its window has been open)
        let needMIDI = store.hardwareMIDI.isEmpty, needInputs = !store.inputsSet
        let asking = needMIDI || needInputs || showSetup
        let inputsBinding = Binding<[Int]>(get: { store.inputsSet ? store.hardwareInputs : [] },
                                           set: { if !$0.isEmpty { store.chooseInputs($0) } })
        return VStack(alignment: .leading, spacing: 8) {
            if asking {
                if needMIDI || needInputs {
                    Text(needMIDI && needInputs ? "Where is the synth plugged in?"
                         : needMIDI ? "Which MIDI port is the synth on?" : "Which inputs does the synth come back on?")
                        .font(.system(size: 12, weight: .semibold))
                    note("Taken from External Instrument when its window has been open; otherwise choose here.")
                }
                if needMIDI || showSetup {
                    HStack {
                        Text("MIDI out").font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 92, alignment: .leading)
                        Picker("MIDI out", selection: $store.hardwareMIDI) {
                            Text("Choose…").tag("")
                            ForEach(midi, id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .simultaneousGesture(TapGesture(count: 2).onEnded { store.hardwareMIDI = "" })
                        .help("The MIDI port the synth is connected to (the same as in External Instrument).")
                    }
                }
                if needInputs || showSetup {
                    HStack {
                        Text("Audio in").font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 92, alignment: .leading)
                        Picker("Audio in", selection: inputsBinding) {
                            if needInputs { Text("Choose…").tag([Int]()) }
                            if !pairs.isEmpty {
                                Section("Stereo") {
                                    ForEach(pairs, id: \.self) { p in Text("Inputs \(p[0])–\(p[1])").tag(p) }
                                }
                            }
                            Section("Mono") {
                                ForEach(1...inputCount, id: \.self) { i in Text("Input \(i)").tag([i]) }
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .help("The interface inputs the synth's audio comes back on.")
                    }
                }
                if showSetup {
                    HStack {
                        Text("MIDI channel").font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 92, alignment: .leading)
                        Stepper(value: $store.hardwareChannel, in: 1...16) {
                            Text("\(store.hardwareChannel)").font(.system(size: 12, weight: .medium)).monospacedDigit()
                        }
                        .simultaneousGesture(TapGesture(count: 2).onEnded { store.hardwareChannel = 1 })
                        .help("The synth's MIDI channel (External Instrument's). MPE+ follows it.")
                        Spacer()
                        if !needMIDI && !needInputs {
                            Button("Done") { showSetup = false }.buttonStyle(.glass).controlSize(.small)
                        }
                    }
                }
            } else {
                HStack(spacing: 6) {
                    Image(systemName: setupDone ? "checkmark.circle.fill" : "cable.connector").foregroundStyle(setupDone ? .green : .secondary)
                    Text("\(store.hardwareMIDI) · in \(store.hardwareInputs.map(String.init).joined(separator: "–")) · ch \(store.hardwareChannel)")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    Button("Change") { showSetup = true }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                }
                .transition(.opacity)
                if !setupDone { checklist.transition(.opacity) }
            }
            if io?.micAllowed == false {
                note("The helper isn't allowed to record: System Settings ▸ Privacy & Security ▸ Microphone ▸ MPE+ Helper.")
            }
            if store.liveState == 2 {
                note("External Instrument already brings the synth in, so its Audio Input is used.")
            } else if store.liveState == 4 {
                note("The interface runs at another sample rate than the project: live sound off.")
            }
        }
    }

    private var checklist: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: step.done ? "checkmark.circle.fill" : "\(i + 1).circle")
                        .foregroundStyle(step.done ? Color.green : Color.secondary)
                        .font(.system(size: 13))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(step.title).font(.system(size: 12, weight: .medium))
                        Text(i == 0 ? (store.info?.learnStatus ?? step.detail) : step.detail)
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if i == 0 {
                        Button(store.info?.profileName == nil ? "Learn synth" : "Learn again") { store.learnSynth() }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .disabled(store.learning || store.info?.hardwareMIDI == nil)
                            .help("Plays a few test notes on the synth and asks it a few questions: its bend range and how to set it, whether its sound can be read, whether it reports knob moves.")
                    }
                }
            }
            if setupDone {
                Button("Hide") { showSetup = false }
                    .buttonStyle(.glass)
                    .controlSize(.small)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.04)))
    }

    private var synthName: String {
        if store.hardwareOn { return store.hardwareMIDI.isEmpty ? "Hardware synth: choose its MIDI out" : store.hardwareMIDI }
        return store.info?.instrument ?? "—"
    }

    // MARK: Advanced

    private var advanced: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                showAdvanced.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(showAdvanced ? 90 : 0))
                        .font(.system(size: 10, weight: .semibold))
                    Text("ADVANCED").font(.system(size: 10, weight: .semibold))
                    Spacer()
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showAdvanced {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Rendering method").font(.system(size: 11, weight: .medium))
                        HStack(spacing: 6) {
                            methodButton("auto", "Automatic")
                            methodButton("bend", "Pitch bend")
                            methodButton("tune", "Tuning")
                            methodButton("varispeed", "Varispeed")
                        }
                        .controlSize(.small)
                        .simultaneousGesture(TapGesture(count: 2).onEnded { store.method = "auto" })
                        note(methodNote)
                    }
                    if store.hardwareOn {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("When the synth is recorded").font(.system(size: 11, weight: .medium))
                            Picker("When the synth is recorded", selection: $store.recordPolicy) {
                                Text("Automatically").tag("auto")
                                Text("When Logic stops").tag("stopped")
                                Text("Manually").tag("manual")
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .simultaneousGesture(TapGesture(count: 2).onEnded { store.recordPolicy = "auto" })
                            note(policyNote)
                        }
                        HStack {
                            Stepper(value: $store.latencyMs, in: -100...100, step: 1) {
                                Text("Latency offset \(Int(store.latencyMs)) ms").font(.system(size: 11))
                            }
                            .simultaneousGesture(TapGesture(count: 2).onEnded { store.latencyMs = 0 })
                            .help("Moves the recorded notes later (+) or earlier (−) if they don't line up with the live ones.")
                            Spacer()
                            Button("Record again") { store.recordAgain() }
                                .buttonStyle(.glass)
                                .controlSize(.small)
                                .disabled(store.hardwareMIDI.isEmpty)
                                .help("Records every rendered note again (after changing a sound MPE+ can't read).")
                        }
                        if store.liveState == 1 {
                            note(String(format: "Live sound through MPE+ Audio: %.1f ms, told to Logic.", store.liveLatencyMs))
                        }
                    }
                }
                .transition(.opacity)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14))
    }

    private var policyNote: String {
        switch store.recordPolicy {
        case "stopped": return "The synth is only played to record while Logic is stopped. Meanwhile the notes play from previews."
        case "manual": return "Nothing is played on the synth until you click Record now (in Rendered notes)."
        default: return "The synth is recorded as soon as something changes; previews play meanwhile."
        }
    }

    private func available(_ tag: String) -> Bool {
        switch tag {
        case "bend": return store.info?.methods?.contains("bend") ?? true
        case "tune": return store.info?.methods?.contains("tune") ?? false
        default: return true
        }
    }

    @ViewBuilder private func methodButton(_ tag: String, _ label: String) -> some View {
        let button = Button { store.method = tag } label: {
            Text(label).font(.system(size: 11)).lineLimit(1).frame(maxWidth: .infinity)
        }
        if store.method == tag {
            button.buttonStyle(.glassProminent).disabled(!available(tag))
        } else {
            button.buttonStyle(.glass).disabled(!available(tag))
                .help(available(tag) ? "" : (tag == "tune" ? "This synth has no tuning control the helper can move."
                                                           : "This synth doesn't respond to pitch bend."))
        }
    }

    private var methodNote: String {
        let info = store.info
        let tuneName = info?.tuneName.map { "“\($0)”" } ?? "its tuning control"
        switch store.method {
        case "bend":
            if info?.methods?.contains("bend") == false { return "This synth doesn't bend: varispeed is used instead." }
            return "Overlapping notes are rendered with the synth's own pitch bend; curves beyond its range use varispeed."
        case "tune":
            if info?.methods?.contains("tune") != true { return "No tuning control found on this synth: Automatic is used instead." }
            return "Each note is rendered alone, with \(tuneName) moved along its curve."
        case "varispeed":
            return "Each note is rendered flat, then sped up and slowed down along its curve (the sound shifts with the pitch, like tape)."
        default:
            switch info?.bendMethod {
            case "bend": return "Automatic: the synth's pitch bend (varispeed beyond its range)."
            case "tune": return "Automatic: \(tuneName), one note at a time (the synth doesn't bend)."
            case "varispeed": return "Automatic: varispeed (no pitch bend or tuning control found)."
            default: return "Automatic: the best method the synth allows, measured when it's first rendered."
            }
        }
    }

    // MARK: Lines

    private var capturingScreen: some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.small)
            Text("Reading \(store.info?.instrument ?? "the synth")'s patch…").font(.system(size: 15, weight: .semibold))
            Text("Its window opens for a moment, then closes again.").font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }

    private var patchLine: String {
        switch store.info?.patchStatus {
        case "ok":
            if let t = store.info?.patchCapturedAt {
                let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none
                return "Patch captured at \(f.string(from: Date(timeIntervalSince1970: t)))"
            }
            return "Patch captured"
        case "capturing": return "Capturing…"
        case let s? where s.hasPrefix("failed"): return "Couldn't capture the patch"
        default: return "No patch captured yet: renders need it"
        }
    }

    private var bendLine: String? {
        guard let info = store.info else { return nil }
        func f(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v) }
        var parts: [String] = []
        if let up = info.liveBendUp, let down = info.liveBendDown {
            parts.append(up == 0 && down == 0 ? "No pitch bend." : "Bends +\(f(up))/−\(f(down)) (MPE+ follows it).")
        }
        if !store.hardwareOn, let up = info.renderBendUp, let down = info.renderBendDown, up >= 0.25, down >= 0.25,
           up != info.liveBendUp || down != info.liveBendDown {
            parts.append("Its private copy for renders bends +\(f(up))/−\(f(down)).")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private var renderLine: String {
        guard let m = store.manifest else { return "Nothing rendered yet" }
        if m.mode == "preview" { return "Every note from previews · recording in the background" }
        if m.mode == "live" && store.hardwareOn { return "Every note live · previews come next" }
        let rendered = m.renderedNotes ?? m.rendered.count
        let live = m.liveNotes ?? 0
        let previews = m.previewNotes?.count ?? 0
        if rendered == 0 { return live > 0 ? "All \(live) notes play live" : "Nothing to render" }
        let recorded = rendered - previews
        var parts: [String] = []
        if recorded > 0 { parts.append("\(recorded) \(store.hardwareOn ? "recorded" : "rendered")") }
        if previews > 0 { parts.append("\(previews) from previews") }
        if live > 0 { parts.append("\(live) live") }
        return parts.joined(separator: " · ")
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14))
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    /// "13:Lead" -> "Lead"
    static func displayName(_ key: String) -> String {
        guard let colon = key.firstIndex(of: ":") else { return key }
        return String(key[key.index(after: colon)...])
    }
}

/// The status both plug-ins show (same words, same symbols).
struct StatePill: View {
    let state: HelperBridge.TrackState

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: state.symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .symbolEffect(.pulse, options: .repeating, isActive: isBusy)
            Text(state.title).font(.system(size: 11, weight: .semibold)).lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassEffect(.regular, in: Capsule())
        .help(state.detail ?? state.title)
    }

    private var isBusy: Bool {
        switch state { case .recording, .learning, .soundChanged: return true; default: return false }
    }

    private var tint: Color {
        switch state {
        case .needsSetup: return .orange
        case .learning, .recording: return .accentColor
        case .waiting: return .yellow
        case .soundChanged: return .orange
        case .upToDate: return .green
        case .ready: return .secondary
        }
    }
}

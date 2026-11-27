//
//  SettingsPanel.swift
//  MPEdrawExtension
//
//  The settings column that slides in at the right of the window (cog in the top bar). It narrows the roll
//  rather than covering it, so the roll and its scroll bars stay fully visible.
//  Holds what used to crowd the top bar: Bend range, the synth check, the track/regions MPE+ follows,
//  and resetting the selected notes.
//

import SwiftUI

struct SettingsPanel: View {
    var parameterTree: ObservableAUParameterGroup
    @ObservedObject var store: MPEdrawStore
    var version: String
    var close: () -> Void
    @Environment(\.uiScale) private var scale
    @Environment(\.theme) private var theme

    static let width: CGFloat = 300

    private var bendRange: Double { Double((parameterTree.global.bendRange as ObservableAUParameter).value) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Settings").uiFont(13, weight: .semibold)
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark")
                        .foregroundStyle(theme.text)
                        .uiFont(11, weight: .semibold)
                        .frame(width: 14, height: 14)
                }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .hoverLift(scale: 1.02)
                    .help("Close settings")
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 16) {
                    section("Pitch bend") {
                        BendRangeControl(param: parameterTree.global.bendRange)
                        note("Must match the synth's pitch bend range (MPE synths usually 48). Double-click to reset.")
                    }

                    section("Output") {
                        if store.followsHardware {
                            HStack {
                                Text("\(store.trackInfo?.hardwareMIDI ?? "Hardware synth") · channel \(store.outputChannel)")
                                    .uiFont(12, weight: .medium)
                                Spacer()
                                StatePill(state: store.trackState)
                            }
                            note("One channel, following MPE+ Audio (the synth and its MIDI channel are set there).")
                        }
                        Picker("Output", selection: $store.outputMode) {
                            Text("MPE").tag(OutputMode.mpe)
                            Text("One channel").tag(OutputMode.oneChannel)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .simultaneousGesture(TapGesture(count: 2).onEnded { store.outputMode = .mpe })
                        .help("MPE for synths with MPE. One channel for synths without it (double-click: back to MPE).")
                        .disabled(store.followsHardware)
                        if store.outputMode == .oneChannel {
                            Stepper("MIDI channel \(store.outputChannel)", value: $store.outputChannel, in: 1...16)
                                .uiFont(11)
                                .simultaneousGesture(TapGesture(count: 2).onEnded { store.outputChannel = 1 })
                                .disabled(store.followsHardware)
                            Toggle("Render every note", isOn: $store.renderAll)
                                .uiFont(11)
                                .simultaneousGesture(TapGesture(count: 2).onEnded { store.renderAll = false })
                                .help("Nothing plays live: the synth's own pitch bend never matters. Edits wait a moment for the render.")
                            if let bend = store.bendSummary { note(bend) }
                            if let status = store.renderStatus { note(status) }
                            if !store.renderMarks.isEmpty {
                                note("In the piano roll: ● a recorded (rendered) note, ○ a preview for now; unmarked notes play live.")
                            }
                            if !store.followsHardware {
                                note("Every note on one channel, for synths without MPE. Notes that overlap with different bends are rendered by the helper and played by MPE+ Audio: put it in the first audio effect slot after the synth, and capture the synth's patch there.")
                            }
                        } else {
                            note("Each note on its own MIDI channel (2-16), for synths with MPE.")
                        }
                    }

                    if Features.synthScan {
                        section("Synth") {
                            if store.synthInfo != nil {
                                SynthBadge(store: store, bendRange: bendRange)
                                Button("Show set-up help") { store.showSynthPrompt = true }
                                    .buttonStyle(.glass)
                                    .controlSize(.small)
                            } else {
                                note("Not read yet. It's read when MPE+ opens its Piano Roll window.")
                            }
                        }
                    }

                    section("Track") {
                        FollowBadge(store: store)
                        if store.missingRegions > 0 {
                            Button("Show \(store.missingRegions) new region\(store.missingRegions == 1 ? "" : "s")") {
                                store.includeNewRegions()
                            }
                            .buttonStyle(.glassProminent)
                            .controlSize(.small)
                            note("The track has regions MPE+'s window doesn't show yet. This selects the track's regions in Logic once.")
                        }
                    }

                    section("Selected notes") {
                        Button("Reset everything drawn") { store.clearCurves(store.selection, lanes: Lane.allCases) }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .disabled(!store.selection.contains { store.notes[$0]?.hasAnyCurve ?? false })
                        note("All four lanes of the selected notes. ⌘Z undoes it.")
                    }

                    section("About") {
                        Button {
                            close()
                            store.startTour()
                        } label: {
                            Label("Take the tour", systemImage: "sparkles")
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.small)
                        .hoverLift()
                        note("A one-minute walk through MPE+.")
                        note("MPE+ v\(version)")
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: Self.width * scale)
        .frame(maxHeight: .infinity, alignment: .top)
        .overlay(alignment: .bottomTrailing) {
            Text("express yourself")
                .uiFont(11, weight: .light)
                .foregroundStyle(theme.ink.opacity(0.28))
                .padding(.trailing, 14)
                .padding(.bottom, 10)
                .allowsHitTesting(false)
        }
        .background(theme.panel)
        .overlay(alignment: .leading) {
            Rectangle().fill(theme.ink.opacity(0.08)).frame(width: 1)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .uiFont(10, weight: .semibold)
                .foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 8) { content() }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassEffect(.regular, in: .rect(cornerRadius: 14))
                .hoverEdge(cornerRadius: 14)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .uiFont(10)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

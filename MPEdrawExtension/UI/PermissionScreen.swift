//
//  PermissionScreen.swift
//  MPEdrawExtension
//
//  First use: the helper needs macOS's Accessibility permission to read Logic's Piano Roll. macOS shows its
//  own box (its wording can't be changed); this screen says, in plain words, what to do and why.
//  It goes away by itself as soon as the permission is given.
//

import SwiftUI
#if os(macOS)
import AppKit
#endif

struct PermissionScreen: View {
    var body: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 0)
            Image(systemName: "hand.wave.fill")
                .uiFont(40, weight: .regular)
                .foregroundStyle(Accent.gradient)
                .padding(.bottom, 2)
            Text("Please allow my helper!")
                .uiFont(22, weight: .bold)
            Text("MPE+ has a little helper app that reads Logic's Piano Roll, so your notes show up here live. macOS needs your OK once before it can see Logic's windows.")
                .uiFont(12)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 8) {
                step(1, "Click “Open Accessibility Settings” below (or “Open System Settings” in the box macOS shows).")
                step(2, "Turn on “MPE+ Helper” in the list. macOS may ask for your password.")
                step(3, "Come back here: MPE+ carries on by itself.")
            }
            .padding(14)
            .frame(maxWidth: 420, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: 14))

            Button("Open Accessibility Settings") { openSettings() }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .hoverLift()

            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Waiting for permission…").uiFont(11).foregroundColor(.secondary)
            }
            Spacer(minLength: 0)
            Text("The helper only works with Logic's windows: it reads the Piano Roll and opens MPE+'s own Piano Roll windows.")
                .uiFont(10)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .padding(.bottom, 18)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n)").uiFont(11, weight: .bold, monospaced: true).foregroundColor(.secondary)
            Text(text).uiFont(12).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func openSettings() {
        #if os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }
}

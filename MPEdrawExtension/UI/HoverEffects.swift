//
//  HoverEffects.swift
//  MPEdrawExtension
//
//  CleanMyMac X-style polish, kept subtle: things you can click lift a little, brighten and get a soft
//  glow under the pointer; cards light their edge. Quick, springy, never in the way.
//

import SwiftUI

/// Accent gradient used for highlights (selected lane, progress), violet → blue.
/// Highlight colours: violet → blue in dark mode, warm yellow → light orange in light mode.
/// (`light` is set by the main view from the theme before its content is drawn.)
enum Accent {
    nonisolated(unsafe) static var light = false

    static var gradient: LinearGradient {
        light
            ? LinearGradient(colors: [Color(red: 0.95, green: 0.86, blue: 0.62), Color(red: 0.92, green: 0.76, blue: 0.56)],
                             startPoint: .topLeading, endPoint: .bottomTrailing)
            : LinearGradient(colors: [Color(red: 0.55, green: 0.42, blue: 1.0), Color(red: 0.30, green: 0.62, blue: 1.0)],
                             startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    static var glow: Color { light ? Color(red: 0.90, green: 0.78, blue: 0.58) : Color(red: 0.45, green: 0.55, blue: 1.0) }
}

/// Each lane's colour (lines, strip, lane picker): Pitch = note blue, Vibrato = orange, Slide = teal, Pressure = pink.
extension Lane {
    var color: Color {
        switch self {
        case .pitch: return Color(red: 0.42, green: 0.64, blue: 1.0)
        case .vibrato: return Color(red: 0.95, green: 0.55, blue: 0.15)
        case .slide: return Color(red: 0.30, green: 0.80, blue: 0.68)
        case .pressure: return Color(red: 0.90, green: 0.38, blue: 0.70)
        case .cutoff: return Color(red: 0.98, green: 0.80, blue: 0.25)
        case .resonance: return Color(red: 0.95, green: 0.42, blue: 0.35)
        case .envAmount: return Color(red: 0.62, green: 0.85, blue: 0.35)
        case .attack, .decay, .sustain, .release: return Color(red: 0.55, green: 0.75, blue: 0.95)
        case .modWheel: return Color(red: 0.70, green: 0.55, blue: 1.0)
        case .expression: return Color(red: 0.40, green: 0.85, blue: 0.95)
        case .pan: return Color(red: 0.85, green: 0.85, blue: 0.90)
        case .ccA, .ccB, .ccC, .ccD: return Color(red: 0.75, green: 0.68, blue: 0.55)
        }
    }
}

/// Hovered: lifts (scale), brightens and glows softly.
struct HoverLift: ViewModifier {
    var scale: CGFloat = 1.025
    var glow: Color = Accent.glow
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        let on = hovering && enabled
        content
            .scaleEffect(on ? scale : 1)
            .brightness(on ? 0.04 : 0)
            .shadow(color: glow.opacity(on ? 0.15 : 0), radius: on ? 4 : 0)
            .animation(.easeOut(duration: 0.3), value: on)
            .onHover { hovering = $0 }
    }
}

/// Hovered card: its edge lights up with the accent gradient.
struct HoverEdge: ViewModifier {
    var cornerRadius: CGFloat
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(Accent.gradient, lineWidth: 1)
                    .opacity(hovering ? 0.45 : 0)
                    .allowsHitTesting(false)
            }
            .shadow(color: Accent.glow.opacity(hovering ? 0.06 : 0), radius: 6)
            .animation(.easeOut(duration: 0.35), value: hovering)
            .onHover { hovering = $0 }
    }
}

extension View {
    func hoverLift(scale: CGFloat = 1.025, glow: Color = Accent.glow) -> some View {
        modifier(HoverLift(scale: scale, glow: glow))
    }

    func hoverEdge(cornerRadius: CGFloat) -> some View {
        modifier(HoverEdge(cornerRadius: cornerRadius))
    }
}

// MARK: - Reset button

/// "Reset <lane>": only there when the selected notes (or, with nothing selected, any note) have something in
/// that lane. Fades/scales in and out.
struct LaneResetButton: View {
    @ObservedObject var store: MPEdrawStore
    @Environment(\.theme) private var theme
    let lane: Lane

    var body: some View {
        let targets = store.resetTargets(lane)
        Group {
            if !targets.isEmpty {
                Button {
                    store.clearCurves(targets, lanes: [lane])
                } label: {
                    Label("Reset \(lane.title.lowercased())", systemImage: "arrow.counterclockwise")
                        .uiFont(11, weight: .medium)
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(theme.text)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)       // a round glass pill, no square box
                .controlSize(.small)
                .hoverLift()
                .help(store.selection.isEmpty
                      ? "Clears the \(lane.title) of every note (⌘Z undoes it)."
                      : "Clears the \(lane.title) of the selected notes (⌘Z undoes it).")
                .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.25), value: targets.isEmpty)
    }
}

// MARK: - Interface scale
//
// The window's chrome (bars, panels, controls, text) grows a little with the window; the musical parts (roll,
// ruler, notes, curves, lane strip) keep their own zoom. 1 up to about 1300×820 points, at most 1.2 on big windows.

private struct UIScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

extension EnvironmentValues {
    var uiScale: CGFloat {
        get { self[UIScaleKey.self] }
        set { self[UIScaleKey.self] = newValue }
    }
}

enum UIScale {
    static func forWindow(_ size: CGSize) -> CGFloat {
        let s = min(size.width / 1300, size.height / 820)
        return (min(1.2, max(1, s)) * 50).rounded() / 50      // steps of 0.02: no endless re-layouts while resizing
    }
}

/// A system font that follows the interface scale.
struct UIFontModifier: ViewModifier {
    @Environment(\.uiScale) private var scale
    let size: CGFloat
    var weight: Font.Weight = .regular
    var monospaced = false

    func body(content: Content) -> some View {
        let font = Font.system(size: size * scale, weight: weight)
        return content.font(monospaced ? font.monospacedDigit() : font)
    }
}

extension View {
    func uiFont(_ size: CGFloat, weight: Font.Weight = .regular, monospaced: Bool = false) -> some View {
        modifier(UIFontModifier(size: size, weight: weight, monospaced: monospaced))
    }
}

// MARK: - Theme (dark by default, light in Settings)

struct Theme: Equatable {
    var light = false

    /// Light mode is warm light grey (a touch of beige), never plain white.
    private static func warm(_ v: Double) -> Color { Color(red: v + 0.015, green: v, blue: v - 0.03) }

    /// For lines and text drawn by hand: white on dark; a soft dark grey on light (used with an opacity).
    var ink: Color { light ? Color(white: 0.30) : .white }
    /// Text and icons: white in dark mode, a light-ish grey in light mode (never black).
    var text: Color { light ? Color(white: 0.45) : .white }
    var window: Color { light ? Self.warm(0.77) : Color(white: 0.08) }
    var band: Color { light ? Self.warm(0.73) : Color(white: 0.12) }
    var panel: Color { light ? Self.warm(0.79) : Color(white: 0.12) }
    var rollBackground: Color { light ? Self.warm(0.73) : Color(white: 0.07) }
    var rowWhiteKey: Color { light ? Self.warm(0.81) : Color(white: 0.11) }
    var rowBlackKey: Color { light ? Self.warm(0.765) : Color(white: 0.085) }
    var ruler: Color { light ? Self.warm(0.71) : Color(white: 0.085) }
    var strip: Color { light ? Self.warm(0.79) : Color(white: 0.095) }
    var inset: Color { light ? .black.opacity(0.06) : .black.opacity(0.28) }
    /// Buttons, toggles, sliders: system blue in dark mode, a soft pale amber in light mode.
    var accent: Color { light ? Color(red: 0.93, green: 0.80, blue: 0.56) : .accentColor }
    /// "All good" (badges, helper ready, playing): green in dark mode, a muted red in light mode.
    var ok: Color { light ? Color(red: 0.78, green: 0.42, blue: 0.40) : .green }
    /// Notes: blue in dark mode, a soft sand/amber in light mode (selected = lighter), and keys being played.
    var note: Color { light ? Color(red: 0.86, green: 0.70, blue: 0.48) : Color(red: 0.42, green: 0.64, blue: 1.0) }
    var selectedNote: Color { light ? Color(red: 0.95, green: 0.85, blue: 0.68) : Color(red: 0.72, green: 0.89, blue: 1.0) }
    var heldKey: Color { light ? Color(red: 0.88, green: 0.72, blue: 0.50) : Color(red: 0.36, green: 0.62, blue: 1.0) }
    /// Regions: dark blue in dark mode, a muted terracotta in light mode.
    var region: Color { light ? Color(red: 0.66, green: 0.48, blue: 0.38) : Color(red: 0.16, green: 0.30, blue: 0.68) }
    var regionLabel: Color { light ? Color(red: 0.45, green: 0.32, blue: 0.25) : Color(red: 0.55, green: 0.70, blue: 1.0) }
    var regionTint: Color { light ? Color(red: 0.66, green: 0.48, blue: 0.38) : Color(red: 0.12, green: 0.24, blue: 0.58) }
    var regionEdge: Color { light ? Color(red: 0.62, green: 0.45, blue: 0.36) : Color(red: 0.22, green: 0.40, blue: 0.85) }

    /// A lane's colour in this theme (Pitch follows the notes; the others keep their colour).
    func laneColor(_ lane: Lane) -> Color { lane == .pitch ? note : lane.color }

    /// The pitch curve being edited, and the others.
    var pitchLine: Color { light ? Color(white: 0.32) : .white }
    var pitchLineOther: Color { light ? Color(white: 0.45).opacity(0.7) : Color(red: 0.8, green: 0.9, blue: 1.0).opacity(0.7) }
    var noteText: Color { light ? Color(white: 0.30) : .white.opacity(0.9) }
    var selectedOutline: Color { light ? Color(white: 0.35) : .white }
}

private struct ThemeKey: EnvironmentKey {
    static let defaultValue = Theme()
}

extension EnvironmentValues {
    var theme: Theme {
        get { self[ThemeKey.self] }
        set { self[ThemeKey.self] = newValue }
    }
}

//
//  TourOverlay.swift
//  MPEdrawExtension
//
//  A short guided tour: the window dims except the part being explained (outlined), with a small card next
//  to it — Back / Next, Skip. Runs by itself on first use; Settings ▸ "Take the tour" runs it again.
//  Parts of the interface mark themselves with `.tourTarget(...)`.
//

import SwiftUI

enum TourTarget: String, Hashable {
    case roll, lanePicker, editButtons, intensity, zoom, settings
}

struct TourAnchorsKey: PreferenceKey {
    static var defaultValue: [TourTarget: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [TourTarget: Anchor<CGRect>], nextValue: () -> [TourTarget: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

extension View {
    /// Marks this view as something the tour can point at.
    func tourTarget(_ target: TourTarget) -> some View {
        anchorPreference(key: TourAnchorsKey.self, value: .bounds) { [target: $0] }
    }
}

struct TourStep {
    var target: TourTarget?          // nil: a card in the middle
    var title: String
    var text: String
}

enum Tour {
    static let steps: [TourStep] = [
        TourStep(target: nil, title: "Welcome to MPE+",
                 text: "Draw how each note of your region moves: its pitch, a vibrato, its slide and its pressure. Logic plays it all as MPE."),
        TourStep(target: .roll, title: "Your notes, live from Logic",
                 text: "These are your region's notes. Edit them in Logic's Piano Roll as usual; here you draw on them. Click a note to select it."),
        TourStep(target: .roll, title: "Drawing a bend",
                 text: "With one note selected, click above or below it to add points and drag them. Drag the small handle in the middle of a segment to curve it. Double-click a point to delete it."),
        TourStep(target: .lanePicker, title: "Four things to draw",
                 text: "Pitch is drawn in the roll. Vibrato, Slide and Pressure open a strip under it. Vibrato: select notes, turn it on, and give it Organic for a string player's feel."),
        TourStep(target: .editButtons, title: "Undo, copy, paste",
                 text: "Undo anything you draw (⌘Z). Copy a note's drawing and paste it onto other notes (⌘C, ⌘V; ⇧⌘V stretches it to each note)."),
        TourStep(target: .intensity, title: "Intensity",
                 text: "How strongly a lane plays, for every note at once: Relative scales what you drew; Absolute sets an exact amount."),
        TourStep(target: .zoom, title: "Zoom and Snap to semitone",
                 text: "Zoom vertically and horizontally. “Snap to semitone” keeps pitch points on whole semitones (hold Shift to place them freely)."),
        TourStep(target: .settings, title: "Settings",
                 text: "Bend range, your synth's MPE set-up, the track MPE+ follows — and this tour, any time."),
    ]
}

struct TourOverlay: View {
    @ObservedObject var store: MPEdrawStore
    let index: Int
    let frames: [TourTarget: CGRect]
    let size: CGSize
    @Environment(\.uiScale) private var scale

    var body: some View {
        let step = Tour.steps[min(index, Tour.steps.count - 1)]
        let hole = step.target.flatMap { frames[$0] }?.insetBy(dx: -6, dy: -6)
        ZStack(alignment: .topLeading) {
            // dim everything but the part being explained
            CutoutShape(hole: hole)
                .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                .contentShape(Rectangle())
                .onTapGesture { }                         // the window waits during the tour
            if let hole {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Accent.gradient, lineWidth: 1.5)
                    .frame(width: hole.width, height: hole.height)
                    .offset(x: hole.minX, y: hole.minY)
                    .shadow(color: Accent.glow.opacity(0.25), radius: 6)
                    .allowsHitTesting(false)
            }
            card(step)
                .frame(width: cardWidth)
                .offset(cardOffset(for: hole))
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .animation(.smooth(duration: 0.35), value: index)
    }

    private var cardWidth: CGFloat { min(320 * scale, size.width - 32) }

    /// Next to the part: below it if it's in the top half, above it otherwise; centred when there's none.
    private func cardOffset(for hole: CGRect?) -> CGSize {
        let estimatedHeight: CGFloat = 170 * scale
        guard let hole else {
            return CGSize(width: (size.width - cardWidth) / 2, height: (size.height - estimatedHeight) / 2)
        }
        let x = min(max(16, hole.midX - cardWidth / 2), size.width - cardWidth - 16)
        if hole.height > size.height * 0.5 {
            // a big area (the roll): the card goes inside it, near the top
            return CGSize(width: x, height: max(16, hole.minY + 24))
        }
        let below = hole.midY < size.height / 2
        let y = below ? hole.maxY + 12 : hole.minY - estimatedHeight - 12
        return CGSize(width: x, height: min(max(16, y), size.height - estimatedHeight - 16))
    }

    private func card(_ step: TourStep) -> some View {
        let last = index >= Tour.steps.count - 1
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(step.title).uiFont(14, weight: .bold)
                Spacer()
                Text("\(index + 1) of \(Tour.steps.count)").uiFont(10).foregroundColor(.secondary)
            }
            Text(step.text)
                .uiFont(12)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Skip tour") { withAnimation(.smooth(duration: 0.3)) { store.endTour() } }
                    .buttonStyle(.plain)
                    .uiFont(11)
                    .foregroundColor(.secondary)
                    .hoverLift()
                Spacer()
                if index > 0 {
                    Button("Back") { store.tourStep = index - 1 }
                        .buttonStyle(.glass)
                        .hoverLift()
                }
                Button(last ? "Let's draw!" : "Next") {
                    if last { withAnimation(.smooth(duration: 0.3)) { store.endTour() } } else { store.tourStep = index + 1 }
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .hoverLift()
            }
        }
        .padding(16)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .shadow(color: .black.opacity(0.35), radius: 16, y: 6)
    }
}

/// The whole window with a rounded hole (filled even-odd, so the hole stays clear).
private struct CutoutShape: Shape {
    var hole: CGRect?

    func path(in rect: CGRect) -> Path {
        var p = Path(rect)
        if let hole { p.addRoundedRect(in: hole, cornerSize: CGSize(width: 12, height: 12)) }
        return p
    }
}

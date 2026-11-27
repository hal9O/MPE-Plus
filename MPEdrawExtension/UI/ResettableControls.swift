//
//  ResettableControls.swift
//  MPEdrawExtension
//
//  House rule: double-clicking ANY control resets it to its default value.
//  These controls handle clicks themselves so the double-click is never swallowed
//  by a system control.
//

import SwiftUI
import AudioToolbox
#if os(macOS)
import AppKit
#endif

/// Detects a second press close in time and space to the previous one.
struct DoubleClickDetector {
    private var lastTime: Date = .distantPast
    private var lastLocation: CGPoint = .zero

    static var interval: TimeInterval {
        #if os(macOS)
        return NSEvent.doubleClickInterval
        #else
        return 0.3
        #endif
    }

    /// Call on every press. Returns true when this press completes a double-click.
    mutating func register(_ location: CGPoint) -> Bool {
        let now = Date()
        let isDouble = now.timeIntervalSince(lastTime) < Self.interval
            && hypot(location.x - lastLocation.x, location.y - lastLocation.y) < 6
        lastTime = isDouble ? .distantPast : now   // a third click starts a new pair
        lastLocation = location
        return isDouble
    }
}

/// Horizontal slider: the system (Liquid Glass) slider on macOS. Drag to set, double-click to reset to default.
struct ResettableSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let defaultValue: Double
    var step: Double = 0
    var onEditingChanged: (Bool) -> Void = { _ in }

    @Environment(\.uiScale) private var scale
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        #if os(macOS)
        NativeResetSlider(value: $value, range: range, defaultValue: defaultValue, step: step, onEditingChanged: onEditingChanged,
                          size: scale >= 1.15 ? .regular : .small, light: colorScheme == .light)
            .frame(height: scale >= 1.15 ? 22 : 18)
        #else
        DrawnResettableSlider(value: $value, range: range, defaultValue: defaultValue, step: step, onEditingChanged: onEditingChanged)
        #endif
    }
}

#if os(macOS)
/// NSSlider that turns a double-click into "reset" (a SwiftUI Slider would swallow it).
final class ResetNSSlider: NSSlider {
    var onReset: (() -> Void)?
    var onEditing: ((Bool) -> Void)?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            onReset?()
            return
        }
        onEditing?(true)
        super.mouseDown(with: event)        // tracks the drag until the mouse goes up
        onEditing?(false)
    }
}

struct NativeResetSlider: NSViewRepresentable {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let defaultValue: Double
    let step: Double
    let onEditingChanged: (Bool) -> Void
    var size: NSControl.ControlSize = .small
    var light = false

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> ResetNSSlider {
        let slider = ResetNSSlider(value: value, minValue: range.lowerBound, maxValue: range.upperBound,
                                   target: context.coordinator, action: #selector(Coordinator.changed(_:)))
        slider.isContinuous = true
        slider.controlSize = size
        let coordinator = context.coordinator
        slider.onReset = { coordinator.reset() }
        slider.onEditing = { coordinator.parent.onEditingChanged($0) }
        return slider
    }

    func updateNSView(_ slider: ResetNSSlider, context: Context) {
        context.coordinator.parent = self
        if slider.controlSize != size { slider.controlSize = size }
        let look = NSAppearance(named: light ? .aqua : .darkAqua)
        if slider.appearance?.name != look?.name { slider.appearance = look }
        // the filled part: system blue in dark mode, light orange in light mode
        slider.trackFillColor = light ? NSColor(red: 0.93, green: 0.80, blue: 0.56, alpha: 1) : nil
        if slider.minValue != range.lowerBound { slider.minValue = range.lowerBound }
        if slider.maxValue != range.upperBound { slider.maxValue = range.upperBound }
        if abs(slider.doubleValue - value) > 1e-9 { slider.doubleValue = value }
    }

    final class Coordinator: NSObject {
        var parent: NativeResetSlider
        init(_ parent: NativeResetSlider) { self.parent = parent }

        @objc func changed(_ sender: NSSlider) {
            var v = sender.doubleValue
            if parent.step > 0 { v = (v / parent.step).rounded() * parent.step }
            parent.value = min(parent.range.upperBound, max(parent.range.lowerBound, v))
        }

        func reset() {
            parent.onEditingChanged(true)
            parent.value = parent.defaultValue
            parent.onEditingChanged(false)
        }
    }
}
#endif

/// Drawn slider (platforms without AppKit). Click/drag to set, double-click to reset to default.
struct DrawnResettableSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let defaultValue: Double
    var step: Double = 0
    var onEditingChanged: (Bool) -> Void = { _ in }

    @State private var clicks = DoubleClickDetector()
    @State private var pressing = false
    @State private var resetThisPress = false

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let fraction = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.15)).frame(height: 4)
                Capsule().fill(Color.accentColor).frame(width: max(0, width * fraction), height: 4)
                Circle().fill(Color.white).frame(width: 12, height: 12)
                    .offset(x: width * fraction - 6)
            }
            .frame(width: width, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        if !pressing {
                            pressing = true
                            onEditingChanged(true)
                            resetThisPress = clicks.register(g.startLocation)
                            if resetThisPress { value = defaultValue }
                        }
                        if !resetThisPress { set(fromX: g.location.x, width: width) }
                    }
                    .onEnded { _ in
                        pressing = false
                        resetThisPress = false
                        onEditingChanged(false)
                    }
            )
        }
        .frame(height: 18)
    }

    private func set(fromX x: CGFloat, width: CGFloat) {
        let f = min(1, max(0, Double(x / width)))
        var v = range.lowerBound + f * (range.upperBound - range.lowerBound)
        if step > 0 { v = (v / step).rounded() * step }
        value = min(range.upperBound, max(range.lowerBound, v))
    }
}

/// On/off pill. Click toggles, double-click resets to default.
struct ResettableToggle: View {
    @Environment(\.theme) private var theme
    let title: String
    @Binding var isOn: Bool
    let defaultValue: Bool

    @State private var clicks = DoubleClickDetector()
    @Environment(\.uiScale) private var scale

    var body: some View {
        Text(title)
            .uiFont(11, weight: .medium)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 12 * scale)
            .padding(.vertical, 5 * scale)
            .foregroundStyle(isOn ? (theme.light ? Color(white: 0.25) : Color.white) : theme.text)
            .glassEffect(isOn ? .regular.tint(theme.accent).interactive() : .regular.interactive(), in: .capsule)
            .animation(.snappy(duration: 0.22), value: isOn)
            .contentShape(Capsule())
            .hoverLift()
            .gesture(
                DragGesture(minimumDistance: 0).onEnded { g in
                    if clicks.register(g.startLocation) {
                        isOn = defaultValue
                    } else {
                        isOn.toggle()
                    }
                }
            )
    }
}

/// Bend range control bound to the Audio Unit parameter (so Logic can automate/save it).
struct BendRangeControl: View {
    var param: ObservableAUParameter
    var compact = false

    var body: some View {
        HStack(spacing: compact ? 6 : 8) {
            Text(compact ? "Bend" : "Bend range").uiFont(11).lineLimit(1).fixedSize()
            ResettableSlider(
                value: Binding(
                    get: { Double(param.value) },
                    set: { param.value = AUValue($0.rounded()) }
                ),
                range: Double(param.min)...Double(param.max),
                defaultValue: Double(MPEdrawDefaults.bendRange),
                step: 1,
                onEditingChanged: param.onEditingChanged
            )
            .frame(width: compact ? 80 : 120)
            Text("\(Int(param.value)) st")
                .uiFont(11, monospaced: true)
                .lineLimit(1)
                .fixedSize()
                .frame(width: 36, alignment: .leading)
        }
        .help("Must match the pitch bend range set in your synth. Double-click to reset to 48.")
    }
}

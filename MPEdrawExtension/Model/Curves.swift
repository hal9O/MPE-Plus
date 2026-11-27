//
//  Curves.swift
//  MPEdrawExtension
//
//  What MPE+ draws for each note, and the maths to play it:
//  - four lanes: Pitch (semitones), Vibrato (depth over time, 0…1), Slide (CC74, 0…1), Pressure (0…1)
//  - each segment between two points can be bent (ShaperBox-style handle), or a whole curve made smooth
//  - an "organic" string-style vibrato per note
//  - per-lane Intensity: Relative (scales what's drawn) or Absolute (sets an exact amount)
//
//  The C++ engine (MPEdrawKernel.mm) gets the curves already shaped (sampled), so the shapes here are the
//  single source of truth. The vibrato runs in the engine (it's in seconds, the curves are in beats);
//  `VibratoTrace` below is the same algorithm for drawing it.
//

import Foundation

enum Lane: String, Codable, CaseIterable, Identifiable {
    case pitch, vibrato, slide, pressure
    // Synth controls: a MIDI controller (CC) each, drawn per note, 0…1
    case cutoff, resonance, envAmount, attack, decay, sustain, release, modWheel, expression, pan
    // Advanced: any CC (its number is set per MPE+)
    case ccA, ccB, ccC, ccD

    var id: String { rawValue }

    /// The four expression lanes (the picker's own buttons); the rest are in its Controls menu.
    static let expressionLanes: [Lane] = [.pitch, .vibrato, .slide, .pressure]
    static let synthControls: [Lane] = [.cutoff, .resonance, .envAmount, .attack, .decay, .sustain, .release, .modWheel, .expression, .pan]
    static let advanced: [Lane] = [.ccA, .ccB, .ccC, .ccD]
    static let controls: [Lane] = synthControls + advanced

    /// A MIDI controller lane (Synth controls or Advanced).
    var isControl: Bool { engineIndex >= 4 }

    var title: String {
        switch self {
        case .pitch: return "Pitch"
        case .vibrato: return "Vibrato"
        case .slide: return "Slide"
        case .pressure: return "Pressure"
        case .cutoff: return "Cutoff"
        case .resonance: return "Resonance"
        case .envAmount: return "Env amount"
        case .attack: return "Attack"
        case .decay: return "Decay"
        case .sustain: return "Sustain"
        case .release: return "Release"
        case .modWheel: return "Mod wheel"
        case .expression: return "Expression"
        case .pan: return "Pan"
        case .ccA: return "CC A"
        case .ccB: return "CC B"
        case .ccC: return "CC C"
        case .ccD: return "CC D"
        }
    }

    /// Index of the lane in the engine (MPEdrawKernel.mm: 0-3 expression, 4-17 controllers in this order).
    var engineIndex: Int32 { Int32(Lane.allCases.firstIndex(of: self) ?? 0) }

    /// The CC a control lane sends unless the user picks another (the MIDI "sound controller" numbers where there
    /// is one: 74 brightness, 71 timbre, 73 attack, 75 decay, 72 release; 1 mod wheel, 11 expression, 10 pan;
    /// general-purpose 16-19 for Advanced).
    var defaultCC: Int? {
        switch self {
        case .pitch, .vibrato, .slide, .pressure: return nil
        case .cutoff: return 74
        case .resonance: return 71
        case .envAmount: return 79
        case .attack: return 73
        case .decay: return 75
        case .sustain: return 70
        case .release: return 72
        case .modWheel: return 1
        case .expression: return 11
        case .pan: return 10
        case .ccA: return 16
        case .ccB: return 17
        case .ccC: return 18
        case .ccD: return 19
        }
    }

    /// Where a control goes back to on a channel after a note that drew it, before a note that doesn't (0…1).
    var defaultHome: Double {
        switch self {
        case .modWheel: return 0
        case .expression: return 1
        default: return 0.5
        }
    }

    /// Pitch starts from the note's own pitch (0) and is drawn in the roll; the others are 0…1, drawn in the lane strip.
    var startsAtZero: Bool { self == .pitch }

    /// What an empty lane means while playing.
    var emptyValue: Double? {
        switch self {
        case .pitch: return 0
        case .vibrato: return 0          // no depth line = no vibrato (whatever its settings)
        default: return nil              // nothing sent: the synth keeps its own default
        }
    }

    /// Value shown for a new point in the lane strip, and the lane's colour.
    var unitLabel: String {
        switch self {
        case .pitch: return "st"
        case .vibrato: return "depth"
        case .slide: return "CC74"
        case .pressure: return "pressure"
        case .pan: return "pan"
        default: return "level"
        }
    }
}

/// A control lane's MIDI set-up, per MPE+: which CC it sends, and where the channel goes back to after a note
/// that drew it (before a note that doesn't: no line = no effect).
struct ControlSetting: Codable, Hashable {
    var cc: Int
    var home: Double

    static func defaults(_ lane: Lane) -> ControlSetting { ControlSetting(cc: lane.defaultCC ?? 16, home: lane.defaultHome) }
}

struct CurvePoint: Codable, Hashable {
    var t: Double          // beats after the note start
    var semis: Double      // the value: semitones (Pitch) or 0…1 (Vibrato depth, Slide, Pressure)
    /// Shape of the segment arriving at this point, -1…1: + bulges up, − bulges down, 0/nil = straight.
    var bend: Double? = nil

    var value: Double {
        get { semis }
        set { semis = newValue }
    }
}

struct Curve: Codable, Hashable {
    var points: [CurvePoint] = []
    /// Smooth: one flowing spline through the points (no overshoot); segment bends are then ignored.
    var smooth: Bool? = nil

    var isEmpty: Bool { points.isEmpty }
    var isSmooth: Bool { smooth ?? false }
    var hasShapes: Bool { isSmooth || points.contains { ($0.bend ?? 0) != 0 } }

    func evaluator(startsAtZero: Bool) -> CurveEvaluator {
        CurveEvaluator(points: points, smooth: isSmooth, startsAtZero: startsAtZero)
    }

    /// The curve as (t, value) pairs for the engine (which draws straight lines between them):
    /// the points themselves when every segment is straight, else finely sampled.
    func samples(length: Double, startsAtZero: Bool) -> [(Double, Double)] {
        let eval = evaluator(startsAtZero: startsAtZero)
        guard !eval.knots.isEmpty else { return [] }
        if !hasShapes { return eval.knots.map { ($0.t, $0.v) } }
        let end = max(length, eval.knots.last?.t ?? 0)
        let step = max(1.0 / 128, end / 4000)
        var out: [(Double, Double)] = []
        var t = 0.0
        while t < end {
            out.append((t, eval.value(at: t)))
            t += step
        }
        out.append((end, eval.value(at: end)))
        return out
    }
}

/// Evaluates a curve quickly many times (knots and spline slopes worked out once).
struct CurveEvaluator {
    struct Knot { var t: Double; var v: Double; var bend: Double }
    let knots: [Knot]
    let smooth: Bool
    private let slopes: [Double]

    init(points: [CurvePoint], smooth: Bool, startsAtZero: Bool) {
        var k = points.sorted { $0.t < $1.t }.map { Knot(t: max(0, $0.t), v: $0.semis, bend: $0.bend ?? 0) }
        if let first = k.first, first.t > 0 {
            // Pitch rises from the note's own pitch; the other lanes hold their first value
            k.insert(Knot(t: 0, v: startsAtZero ? 0 : first.v, bend: 0), at: 0)
        }
        knots = k
        self.smooth = smooth
        slopes = smooth ? Self.monotoneSlopes(k) : []
    }

    func value(at t: Double) -> Double {
        guard let first = knots.first else { return 0 }
        if t <= first.t { return first.v }
        guard let last = knots.last, t < last.t else { return knots.last?.v ?? 0 }
        // the segment containing t
        var i = 1
        while i < knots.count - 1 && knots[i].t < t { i += 1 }
        let a = knots[i - 1], b = knots[i]
        let span = b.t - a.t
        guard span > 0 else { return b.v }
        let u = (t - a.t) / span
        if smooth {
            let s = u, s2 = s * s, s3 = s2 * s
            let h00 = 2 * s3 - 3 * s2 + 1, h10 = s3 - 2 * s2 + s
            let h01 = -2 * s3 + 3 * s2, h11 = s3 - s2
            return h00 * a.v + h10 * span * slopes[i - 1] + h01 * b.v + h11 * span * slopes[i]
        }
        return a.v + (b.v - a.v) * Self.shape(u, bend: b.bend, rising: b.v >= a.v)
    }

    /// Bent segment: 0 = straight; + bulges up, − bulges down (ShaperBox-style handle).
    static func shape(_ u: Double, bend: Double, rising: Bool) -> Double {
        let b = min(1, max(-1, bend))
        guard b != 0 else { return u }
        let e = 1 + 4 * abs(b)
        // "Up" is above the straight line: fast start when rising, slow start when falling
        let fastStart = (b > 0) == rising
        return fastStart ? 1 - pow(1 - u, e) : pow(u, e)
    }

    /// Fritsch–Carlson: a smooth curve through the points that never overshoots them.
    private static func monotoneSlopes(_ k: [Knot]) -> [Double] {
        let n = k.count
        guard n >= 2 else { return Array(repeating: 0, count: n) }
        var d = [Double](repeating: 0, count: n - 1)
        for i in 0..<(n - 1) {
            let h = k[i + 1].t - k[i].t
            d[i] = h > 0 ? (k[i + 1].v - k[i].v) / h : 0
        }
        var m = [Double](repeating: 0, count: n)
        m[0] = d[0]
        m[n - 1] = d[n - 2]
        if n > 2 {
            for i in 1..<(n - 1) { m[i] = d[i - 1] * d[i] <= 0 ? 0 : (d[i - 1] + d[i]) / 2 }
        }
        for i in 0..<(n - 1) {
            if d[i] == 0 { m[i] = 0; m[i + 1] = 0; continue }
            let a = m[i] / d[i], b = m[i + 1] / d[i]
            let s = a * a + b * b
            if s > 9 {
                let tau = 3 / s.squareRoot()
                m[i] = tau * a * d[i]
                m[i + 1] = tau * b * d[i]
            }
        }
        return m
    }
}

/// Per-note vibrato, string-player style.
struct Vibrato: Codable, Hashable {
    var rate: Double = 5.5      // Hz
    var depth: Double = 25      // cents, each side of the note
    var delay: Double = 0.15    // seconds before it starts
    var rise: Double = 0.6      // seconds to open up fully
    var organic: Double = 0.6   // 0 = steady machine vibrato … 1 = loose, human, blooming late

    static let defaults = Vibrato()
}

/// The engine's vibrato maths, for drawing it (same numbers as MPEdrawKernel.mm `vibratoStep`).
struct VibratoTrace {
    let vibrato: Vibrato
    let depthSemis: Double
    let seed: UInt32
    private var phase = 0.0
    private var lastSecs = 0.0

    init(_ vibrato: Vibrato, depthSemis: Double, seed: UInt32) {
        self.vibrato = vibrato
        self.depthSemis = depthSemis
        self.seed = seed
    }

    /// Call with increasing times (seconds after the note starts).
    mutating func next(secs: Double, depthMul: Double) -> Double {
        let dt = max(0, secs - lastSecs)
        lastSecs = secs
        let org = vibrato.organic
        var x = (secs - vibrato.delay) / max(0.02, vibrato.rise)
        if x <= 0 { phase = 0; return 0 }
        x = min(x, 1)
        let s = x * x * (3 - 2 * x)
        let env = pow(s, 1 + 1.6 * org)
        let rate = vibrato.rate * (1 - 0.15 * org * (1 - env)) * (1 + 0.06 * org * Self.noise(seed, secs * 0.8))
        phase += 2 * Double.pi * rate * dt
        let breath = 1 + 0.22 * org * Self.noise(seed ^ 0x9E37, secs * 1.7)
        var w = sin(phase) + 0.1 * org * sin(2 * phase)
        w -= 0.08 * org
        return depthSemis * depthMul * env * breath * w
    }

    static func hash(_ seed: UInt32, _ i: Int32) -> Double {
        var h = seed &* 0x9E37_79B1 ^ (UInt32(bitPattern: i) &* 0x85EB_CA77)
        h ^= h >> 15
        h = h &* 0x2C1B_3C6D
        h ^= h >> 12
        h = h &* 0x297A_2D39
        h ^= h >> 15
        return Double(h & 0xFF_FFFF) / Double(0xFF_FFFF) * 2 - 1
    }

    /// Smooth value noise, −1…1.
    static func noise(_ seed: UInt32, _ x: Double) -> Double {
        let f = x.rounded(.down)
        let i = Int32(clamping: Int(f))
        var u = x - f
        u = u * u * (3 - 2 * u)
        let a = hash(seed, i), b = hash(seed, i &+ 1)
        return a + (b - a) * u
    }
}

/// How strongly a lane is applied, for the whole MPE+.
struct LaneIntensity: Codable, Hashable {
    var amount: Double = 1      // Relative: 0…2 (1 = as drawn)
    var absolute = false
    var value: Double = 0       // Absolute: semitones (Pitch peak), cents (Vibrato depth), 0…1 (Slide/Pressure peak)

    static func defaults(_ lane: Lane) -> LaneIntensity {
        switch lane {
        case .pitch: return LaneIntensity(value: 2)
        case .vibrato: return LaneIntensity(value: 25)
        default: return LaneIntensity(value: 1)
        }
    }

    /// Range of the Absolute value, and its unit.
    static func absoluteRange(_ lane: Lane) -> ClosedRange<Double> {
        switch lane {
        case .pitch: return 0...24
        case .vibrato: return 0...100
        default: return 0...1
        }
    }

    static func absoluteLabel(_ lane: Lane, _ v: Double) -> String {
        switch lane {
        case .pitch: return String(format: "%.1f st", v)
        case .vibrato: return "\(Int(v.rounded())) ct"
        default: return "\(Int((v * 100).rounded()))%"
        }
    }
}

/// Everything MPE+ adds to one note (for undo and copy/paste).
struct NoteCurves: Codable, Hashable {
    var pitch = Curve()
    var vibratoDepth: Curve? = nil
    var slide: Curve? = nil
    var pressure: Curve? = nil
    var vibrato: Vibrato? = nil
    var controls: [String: Curve]? = nil      // control lanes (Lane.rawValue)
}

/// What the engine gets for one note.
struct EngineNote {
    var pitch: Int
    var start: Double
    var lanes: [Lane: [(Double, Double)]]
    var vibrato: Vibrato?
    var vibratoDepthSemis: Double
    var seed: UInt32
    /// One-channel mode: the helper rendered this note (MPE+ Audio plays it; the synth doesn't get it).
    var rendered = false
}

extension DrawNote {
    func curve(_ lane: Lane) -> Curve {
        switch lane {
        case .pitch: return Curve(points: points, smooth: pitchSmooth)
        case .vibrato: return vibratoDepth ?? Curve()
        case .slide: return slide ?? Curve()
        case .pressure: return pressure ?? Curve()
        default: return controls?[lane.rawValue] ?? Curve()
        }
    }

    mutating func setCurve(_ lane: Lane, _ c: Curve) {
        let stored: Curve? = (c.isEmpty && !c.isSmooth) ? nil : c
        switch lane {
        case .pitch:
            points = c.points
            pitchSmooth = c.smooth
        case .vibrato: vibratoDepth = stored
        case .slide: slide = stored
        case .pressure: pressure = stored
        default:
            var all = controls ?? [:]
            all[lane.rawValue] = stored
            controls = all.isEmpty ? nil : all
        }
    }

    var curves: NoteCurves {
        get { NoteCurves(pitch: curve(.pitch), vibratoDepth: vibratoDepth, slide: slide, pressure: pressure, vibrato: vibrato,
                         controls: controls) }
        set {
            points = newValue.pitch.points
            pitchSmooth = newValue.pitch.smooth
            vibratoDepth = newValue.vibratoDepth
            slide = newValue.slide
            pressure = newValue.pressure
            vibrato = newValue.vibrato
            controls = newValue.controls
        }
    }

    /// Anything drawn on this note at all.
    var hasAnyCurve: Bool {
        !points.isEmpty || !(vibratoDepth?.isEmpty ?? true)
            || !(slide?.isEmpty ?? true) || !(pressure?.isEmpty ?? true)
            || (controls?.values.contains { !$0.isEmpty } ?? false)
    }

    func hasCurve(_ lane: Lane) -> Bool {
        !curve(lane).isEmpty          // no line in a lane = no effect from it
    }

    /// Same note → same "random" organic vibrato every time it plays.
    var seed: UInt32 {
        UInt32(truncatingIfNeeded: pitch &* 7919 &+ Int((start * 960).rounded()) &* 104_729)
    }

    /// Value of a lane at `t` beats after the note start (nil: lane not drawn and nothing to send).
    func value(_ lane: Lane, at t: Double) -> Double? {
        let c = curve(lane)
        if c.isEmpty { return lane.emptyValue }
        return c.evaluator(startsAtZero: lane.startsAtZero).value(at: t)
    }

    /// The note as the engine plays it, with each lane's Intensity applied.
    func engineNote(_ intensity: [Lane: LaneIntensity]) -> EngineNote {
        var lanes: [Lane: [(Double, Double)]] = [:]
        for lane in Lane.allCases {
            let c = curve(lane)
            guard !c.isEmpty else { continue }
            var s = c.samples(length: length, startsAtZero: lane.startsAtZero)
            if lane != .vibrato {
                let it = intensity[lane] ?? LaneIntensity.defaults(lane)
                if lane == .pan {
                    // Pan scales around the centre: Relative = width, Absolute = the widest swing (1 = hard left/right)
                    let peak = s.map { abs($0.1 - 0.5) }.max() ?? 0
                    let scale = it.absolute ? (peak > 1e-6 ? it.value * 0.5 / peak : 0) : it.amount
                    s = s.map { ($0.0, min(1, max(0, 0.5 + ($0.1 - 0.5) * scale))) }
                } else {
                    let peak = s.map { abs($0.1) }.max() ?? 0
                    let scale = it.absolute ? (peak > 1e-6 ? it.value / peak : 0) : it.amount
                    s = s.map { ($0.0, $0.1 * scale) }
                    if lane != .pitch { s = s.map { ($0.0, min(1, max(0, $0.1))) } }
                }
            }
            lanes[lane] = s
        }
        // Vibrato only where its depth line is drawn: its settings alone do nothing
        let played = curve(.vibrato).isEmpty ? nil : vibrato
        var depthSemis = 0.0
        if let v = played {
            let it = intensity[.vibrato] ?? LaneIntensity.defaults(.vibrato)
            depthSemis = (it.absolute ? it.value : v.depth * it.amount) / 100
        }
        return EngineNote(pitch: pitch, start: start, lanes: lanes, vibrato: played,
                          vibratoDepthSemis: depthSemis, seed: seed)
    }
}

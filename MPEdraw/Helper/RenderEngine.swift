//
//  RenderEngine.swift
//  MPEdraw (helper)
//
//  Renders the notes a synth without MPE can't play live (MPE+'s "One channel" output):
//  1. reads the job MPE+ writes (jobs/<id>.json): every note, its curves, vibrato, velocity, tempo
//  2. learns how the synth bends (BendInfo): a private twin of it, loaded with the captured patch, plays test
//     notes with the bend at centre / full up / full down and the pitch is measured. That's the range Logic's
//     synth has live (MPE+ scales its live bends to it). Then the twin's own bend-range parameters are set
//     as wide as they go and measured again: that's the range renders can use.
//  3. plans passes: notes that sound together with different bends can't share the synth's one channel, and
//     notes that bend further than the synth can live are rendered too ("Render every note": all of them).
//     Pass 0 plays live through Logic's synth; the others are rendered here
//  4. renders each clash cluster with the twin, offline (faster than real time), exactly as MPE+'s engine
//     would play it on one channel. A note the synth can't bend (no pitch bend, or beyond its range) is rendered
//     on its own without bend and bent afterwards by varispeed (resampled along its curve, timing pre-warped so
//     it still starts and ends on time)
//  5. publishes the audio segments + which notes they cover (renders/<id>/manifest.json): MPE+ Audio
//     plays them, MPE+ holds those notes back
//
//  Everything heavy runs on its own queue; Logic is never touched.
//  Switch: HelperFeatures.renders
//

#if os(macOS)
import AVFoundation
import AudioToolbox
import CryptoKit
import Foundation

// MARK: - The job (written by MPE+)

nonisolated struct RenderJob: Decodable {
    /// Set by the engine (not in the file): settings changed since = this run is stale.
    var generation: Int?
    struct Vib: Decodable, Hashable { var rate: Double; var delay: Double; var rise: Double; var organic: Double; var depthSemis: Double }
    struct Note: Decodable {
        var key: String
        var pitch: Int
        var start: Double            // beats from bar 1
        var length: Double           // beats
        var velocity: Int
        var lanes: [String: [[Double]]]
        var seed: UInt32?
        var vibrato: Vib?
    }
    var mpe: String
    var track: String?
    var version: Int
    var sampleRate: Double
    var tempo: Double
    var bendRange: Double
    var channel: Int?
    var slideCC: Int?
    var renderAll: Bool?
    var ccs: [String: [[Double]]]?      // controller -> [[beat, value]] (sustain pedal, mod wheel…), as played
    /// MPE+'s control lanes drawn on some note: lane name ("cutoff", "pan", "ccA"…) -> [CC, home 0…1]
    var controls: [String: [Double]]?
    var notes: [Note]

    /// The drawn controls as (CC, home 0…1), Pan left out (it's done on the audio).
    var controlCCs: [(cc: UInt8, home: Double)] {
        (controls ?? [:]).compactMap { name, v in
            guard name != "pan", v.count == 2, v[0] >= 0, v[0] < 120 else { return nil }
            return (UInt8(v[0]), min(1, max(0, v[1])))
        }.sorted { $0.cc < $1.cc }
    }
}

// MARK: - Controllers (sustain pedal, mod wheel…), as heard while playing

nonisolated struct ControllerTimeline {
    struct Event { var sec: Double; var cc: UInt8; var value: UInt8 }
    var events: [Event] = []

    init(job: RenderJob) {
        for (key, list) in job.ccs ?? [:] {
            guard let n = Int(key), n >= 0, n < 120 else { continue }
            for p in list where p.count == 2 {
                events.append(Event(sec: p[0] * 60 / job.tempo, cc: UInt8(n), value: UInt8(max(0, min(127, Int(p[1]))))))
            }
        }
        events.sort { $0.sec < $1.sec }
    }

    /// Each controller's value at `t` (its last change at or before it).
    func state(at t: Double) -> [(cc: UInt8, value: UInt8)] {
        var last: [UInt8: UInt8] = [:]
        for e in events { if e.sec > t + 1e-9 { break }; last[e.cc] = e.value }
        return last.map { ($0.key, $0.value) }.sorted { $0.cc < $1.cc }
    }

    func between(_ from: Double, _ to: Double) -> [Event] { events.filter { $0.sec > from + 1e-9 && $0.sec <= to } }

    /// Sustain pedal down at `t`: when it lifts (nil: it's up). A pedal never lifted holds for 10 s.
    func pedalLift(after t: Double) -> Double? {
        let down = (state(at: t).first { $0.cc == 64 }?.value ?? 0) >= 64
        guard down else { return nil }
        return events.first { $0.cc == 64 && $0.sec > t && $0.value < 64 }?.sec ?? t + 10
    }

    func fingerprint(_ from: Double, _ to: Double) -> String {
        let start = state(at: from).map { "\($0.cc)=\($0.value)" }.joined(separator: ",")
        return start + "|" + between(from, to).map { "\($0.cc)@\(String(format: "%.4f", $0.sec))=\($0.value)" }.joined(separator: ",")
    }
}

// MARK: - What a note sends, every 2.5 ms (same maths as MPEdrawKernel.mm)

nonisolated struct NoteStream {
    static let dt = 0.0025
    let note: RenderJob.Note
    let index: Int
    let startSec: Double
    let endSec: Double           // note-off
    let tailSec: Double          // end of the release (it still hears the channel's bend until then)
    var bend: [Double] = []      // semitones, from startSec, every dt, up to note-off
    var slide: [Double]?         // 0…1 (nil: not drawn)
    var pressure: [Double]?
    var controls: [UInt8: [Double]] = [:]     // drawn control lines, by CC (0…1)
    var homes: [UInt8: Double] = [:]          // every drawn control's home (what a note without its line has)
    var pan: [Double]?                        // 0 left … 0.5 centre … 1 right (nil: not drawn); applied to the audio
    var maxBend = 0.0
    var minBend = 0.0
    var curved: Bool { maxBend > 0.005 || minBend < -0.005 }

    init(note: RenderJob.Note, index: Int, tempo: Double, release: Double, pedal: ControllerTimeline? = nil,
         controls: [String: [Double]]? = nil) {
        self.note = note
        self.index = index
        let secsPerBeat = 60.0 / tempo
        startSec = note.start * secsPerBeat
        endSec = (note.start + note.length) * secsPerBeat
        // The sustain pedal keeps it sounding past its note-off
        tailSec = max(endSec, pedal?.pedalLift(after: endSec) ?? endSec) + release
        let steps = max(1, Int(((endSec - startSec) / Self.dt).rounded(.up)) + 1)
        let pitch = note.lanes["pitch"] ?? []
        let depth = note.lanes["vibrato"] ?? []
        let slideLane = note.lanes["slide"] ?? []
        let pressureLane = note.lanes["pressure"] ?? []
        var trace = note.vibrato.map { HelperVibrato($0, seed: note.seed ?? 0) }
        bend.reserveCapacity(steps)
        var s: [Double] = [], p: [Double] = []
        for i in 0..<steps {
            let secs = Double(i) * Self.dt
            let tBeats = secs / secsPerBeat
            var semis = Self.eval(pitch, tBeats, empty: 0)
            if trace != nil { semis += trace!.next(secs: secs, depthMul: Self.eval(depth, tBeats, empty: 1)) }
            bend.append(semis)
            if !slideLane.isEmpty { s.append(min(1, max(0, Self.eval(slideLane, tBeats, empty: 0.5)))) }
            if !pressureLane.isEmpty { p.append(min(1, max(0, Self.eval(pressureLane, tBeats, empty: 0)))) }
        }
        slide = slideLane.isEmpty ? nil : s
        pressure = pressureLane.isEmpty ? nil : p
        // Control lines, sampled like the others
        for (name, setup) in controls ?? [:] where setup.count == 2 {
            let points = note.lanes[name] ?? []
            if name == "pan" {
                if !points.isEmpty { pan = (0..<steps).map { min(1, max(0, Self.eval(points, Double($0) * Self.dt / secsPerBeat, empty: 0.5))) } }
                continue
            }
            guard setup[0] >= 0, setup[0] < 120 else { continue }
            let cc = UInt8(setup[0])
            homes[cc] = min(1, max(0, setup[1]))
            if !points.isEmpty {
                self.controls[cc] = (0..<steps).map { min(1, max(0, Self.eval(points, Double($0) * Self.dt / secsPerBeat, empty: setup[1]))) }
            }
        }
        maxBend = bend.max() ?? 0
        minBend = bend.min() ?? 0
    }

    /// Straight lines between points; holds the first/last value outside them (like the engine).
    static func eval(_ points: [[Double]], _ t: Double, empty: Double) -> Double {
        guard let first = points.first, first.count == 2 else { return empty }
        if t <= first[0] { return first[1] }
        guard let last = points.last, t < last[0] else { return points.last?[1] ?? empty }
        var lo = 0, hi = points.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if points[mid][0] <= t { lo = mid } else { hi = mid }
        }
        let a = points[lo], b = points[hi]
        let span = b[0] - a[0]
        return span <= 0 ? b[1] : a[1] + (b[1] - a[1]) * (t - a[0]) / span
    }

    /// Value at an absolute time (seconds). After note-off the channel keeps the last value.
    private func at(_ series: [Double], _ secs: Double) -> Double {
        let i = Int(((secs - startSec) / Self.dt).rounded())
        return series[min(max(0, i), series.count - 1)]
    }
    func bendAt(_ secs: Double) -> Double { at(bend, secs) }
    func slideAt(_ secs: Double) -> Double { slide.map { at($0, secs) } ?? 0.5 }
    func pressureAt(_ secs: Double) -> Double { pressure.map { at($0, secs) } ?? 0 }
    func controlAt(_ cc: UInt8, _ secs: Double) -> Double { controls[cc].map { at($0, secs) } ?? homes[cc] ?? 0.5 }
    func panAt(_ secs: Double) -> Double { pan.map { at($0, secs) } ?? 0.5 }

    /// Can these two notes share one channel? Only if, while both sound, the channel would carry the same
    /// bend (within a cent), slide and pressure (within one MIDI step) for both.
    func fits(with other: NoteStream) -> Bool {
        let from = max(startSec, other.startSec), to = min(tailSec, other.tailSec)
        guard from < to else { return true }
        // A note with a pan line is rendered on its own (the pan is put on its audio)
        if pan != nil || other.pan != nil { return false }
        let ccs = Set(controls.keys).union(other.controls.keys)
        var t = from
        while t <= to {
            if abs(bendAt(t) - other.bendAt(t)) > 0.01 { return false }
            if abs(slideAt(t) - other.slideAt(t)) > 0.5 / 127 { return false }
            if abs(pressureAt(t) - other.pressureAt(t)) > 0.5 / 127 { return false }
            for cc in ccs where abs(controlAt(cc, t) - other.controlAt(cc, t)) > 0.5 / 127 { return false }
            t += Self.dt * 2
        }
        return true
    }
}

/// Same algorithm as VibratoTrace (Curves.swift) and vibratoStep (MPEdrawKernel.mm).
nonisolated struct HelperVibrato {
    let v: RenderJob.Vib
    let seed: UInt32
    private var phase = 0.0
    private var lastSecs = 0.0

    init(_ v: RenderJob.Vib, seed: UInt32) { self.v = v; self.seed = seed }

    mutating func next(secs: Double, depthMul: Double) -> Double {
        let dt = max(0, secs - lastSecs)
        lastSecs = secs
        let org = min(1, max(0, v.organic))
        var x = (secs - max(0, v.delay)) / max(0.02, max(0, v.rise))
        if x <= 0 { phase = 0; return 0 }
        x = min(x, 1)
        let s = x * x * (3 - 2 * x)
        let env = pow(s, 1 + 1.6 * org)
        let rate = min(15, max(0.5, v.rate)) * (1 - 0.15 * org * (1 - env)) * (1 + 0.06 * org * Self.noise(seed, secs * 0.8))
        phase += 2 * Double.pi * rate * dt
        let breath = 1 + 0.22 * org * Self.noise(seed ^ 0x9E37, secs * 1.7)
        var w = sin(phase) + 0.1 * org * sin(2 * phase)
        w -= 0.08 * org
        return v.depthSemis * depthMul * env * breath * w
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

    static func noise(_ seed: UInt32, _ x: Double) -> Double {
        let f = floor(x)
        let i = Int32(f)
        var u = x - f
        u = u * u * (3 - 2 * u)
        let a = hash(seed, i), b = hash(seed, i &+ 1)
        return a + (b - a) * u
    }
}


// MARK: - How the synth bends

nonisolated struct BendInfo: Equatable {
    /// The captured patch's own range: what Logic's synth does live (0 = it doesn't bend). nil = couldn't measure.
    var liveUp: Double?
    var liveDown: Double?
    /// The twin's range after MPE+ set its bend parameters as wide as they go (0 = no bend: varispeed).
    var twinUp: Double
    var twinDown: Double
    /// No pitch bend, but a tuning control the helper can move along the curve (one note per copy).
    var tune: TuneInfo? = nil
    var canBend: Bool { twinUp >= 0.25 && twinDown >= 0.25 }
    var method: String { canBend ? "bend" : (tune != nil ? "tune" : "varispeed") }
}

/// A tuning parameter, measured: parameter values and the semitones they give (monotonic).
nonisolated struct TuneInfo: Equatable {
    var address: UInt64
    var name: String
    var original: Float
    var values: [Float]
    var semis: [Double]
    var minSemis: Double { semis.min() ?? 0 }
    var maxSemis: Double { semis.max() ?? 0 }

    /// The parameter value for `target` semitones (straight lines between the measured points).
    func value(for target: Double) -> Float {
        let pairs = zip(semis, values).sorted { $0.0 < $1.0 }
        guard let first = pairs.first, let last = pairs.last else { return original }
        if target <= first.0 { return first.1 }
        if target >= last.0 { return last.1 }
        for i in 1..<pairs.count where target <= pairs[i].0 {
            let (s0, v0) = pairs[i - 1], (s1, v1) = pairs[i]
            let f = s1 > s0 ? (target - s0) / (s1 - s0) : 0
            return v0 + Float(f) * (v1 - v0)
        }
        return last.1
    }
}

// MARK: - The plan

nonisolated struct RenderPlan {
    struct Cluster {
        var notes: [Int]            // indexes into streams
        var startSec: Double
        var endSec: Double          // last note-off
        var fingerprint: String
        var varispeed: Bool         // one note, rendered flat and bent by resampling
        var tune: Bool = false      // one note, bent by moving the synth's tuning control
        var tailSec: Double = 0     // the last note's sound ends (release, sustain pedal)
    }
    var streams: [NoteStream]
    var passOf: [Int]               // per note: 0 = live
    var passes: Int
    var clusters: [Cluster]
    var liveCount: Int { passOf.filter { $0 == 0 }.count }

    static func make(job: RenderJob, release: Double, patchHash: String, sampleRate: Double, bend: BendInfo?) -> RenderPlan {
        let order = job.notes.indices.sorted { job.notes[$0].start < job.notes[$1].start }
        var streams: [NoteStream] = []
        streams.reserveCapacity(job.notes.count)
        let timeline = ControllerTimeline(job: job)
        for (i, n) in order.enumerated() {
            streams.append(NoteStream(note: job.notes[n], index: i, tempo: job.tempo, release: release, pedal: timeline,
                                      controls: job.controls))
        }
        let renderAll = job.renderAll ?? false
        // What the live synth can do. No synth info yet: MPE+'s range, as before. Synth loaded but its range
        // couldn't be measured: no curved note plays live (its live bends would be scaled wrong)
        let liveUp = bend == nil ? job.bendRange : (bend?.liveUp ?? 0)
        let liveDown = bend == nil ? job.bendRange : (bend?.liveDown ?? 0)
        func playsLive(_ s: NoteStream) -> Bool {
            if renderAll { return false }
            if s.pan != nil { return false }          // per-note pan: only on its rendered audio
            if !s.curved { return true }
            return s.maxBend <= liveUp + 0.01 && s.minBend >= -liveDown - 0.01
        }
        // What the twin can do; beyond it (or no bend at all): varispeed, one note at a time
        func needsVarispeed(_ s: NoteStream) -> Bool {
            guard s.curved, let bend else { return false }
            return !bend.canBend || s.maxBend > bend.twinUp + 0.01 || s.minBend < -bend.twinDown - 0.01
        }
        // Greedy, in start order: each note goes in the first pass where it fits with every note already there.
        // Pass 0 (live) only takes notes the live synth can play.
        var passes: [[Int]] = [[]]
        var passOf = Array(repeating: 0, count: streams.count)
        for i in streams.indices {
            var placed = false
            for p in passes.indices where (p > 0 || playsLive(streams[i])) && passes[p].allSatisfy({ streams[$0].fits(with: streams[i]) }) {
                passes[p].append(i); passOf[i] = p; placed = true; break
            }
            if !placed { passes.append([i]); passOf[i] = passes.count - 1 }
        }
        let extra = "\(bend?.twinUp ?? -1)/\(bend?.twinDown ?? -1)"
        func tuneCovers(_ s: NoteStream) -> Bool {
            guard let tune = bend?.tune else { return false }
            return s.maxBend <= tune.maxSemis + 0.01 && s.minBend >= tune.minSemis - 0.01
        }
        // Rendered passes, cut into clusters (notes whose sound overlaps), each rendered on its own
        var clusters: [Cluster] = []
        for p in passes.indices where p > 0 {
            var current: [Int] = []
            var reach = -Double.infinity
            func close() {
                guard !current.isEmpty else { return }
                let start = current.map { streams[$0].startSec }.min() ?? 0
                let end = current.map { streams[$0].endSec }.max() ?? 0
                let tail = current.map { streams[$0].tailSec }.max() ?? end
                clusters.append(Cluster(notes: current, startSec: start, endSec: end,
                                        fingerprint: fingerprint(current.map { streams[$0].note }, job: job, patchHash: patchHash,
                                                                 sampleRate: sampleRate,
                                                                 extra: "bend " + extra + timeline.fingerprint(start - 0.25, tail)),
                                        varispeed: false, tailSec: tail))
                current = []
            }
            for i in passes[p] {
                if needsVarispeed(streams[i]) {
                    let s = streams[i]
                    let tune = tuneCovers(s)
                    clusters.append(Cluster(notes: [i], startSec: s.startSec, endSec: s.endSec,
                                            fingerprint: fingerprint([s.note], job: job, patchHash: patchHash, sampleRate: sampleRate,
                                                                     extra: (tune ? "tune \(bend?.tune?.address ?? 0)" : "varispeed")
                                                                        + timeline.fingerprint(s.startSec - 0.25, s.tailSec)),
                                            varispeed: !tune, tune: tune, tailSec: s.tailSec))
                    continue
                }
                if !current.isEmpty && streams[i].startSec >= reach { close() }
                current.append(i)
                reach = max(reach, streams[i].tailSec)
            }
            close()
        }
        return RenderPlan(streams: streams, passOf: passOf, passes: passes.count, clusters: clusters)
    }

    /// Same notes, curves, velocities, tempo, bend, sample rate and patch = same audio.
    static func fingerprint(_ notes: [RenderJob.Note], job: RenderJob, patchHash: String, sampleRate: Double, extra: String) -> String {
        var text = "v2|\(patchHash)|\(job.tempo)|\(sampleRate)|\(job.slideCC ?? 74)|\(extra)"
        text += "|ctl" + job.controlCCs.map { "\($0.cc)=\($0.home)" }.joined(separator: ",")
        for n in notes {
            text += "|\(n.pitch)@\(n.start)+\(n.length)v\(n.velocity)s\(n.seed ?? 0)"
            for lane in n.lanes.keys.sorted() {
                if let pts = n.lanes[lane], !pts.isEmpty { text += lane + pts.map { "\($0.first ?? 0),\($0.last ?? 0)" }.joined(separator: ";") }
            }
            if let v = n.vibrato { text += "vib\(v.rate),\(v.delay),\(v.rise),\(v.organic),\(v.depthSemis)" }
        }
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.prefix(10).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Checking a recorded bend

extension RenderEngine {
    /// The sound's own tuning: how far a flat sample sounds from its MIDI note (semitones; oscillators may be
    /// transposed or detuned). nil: no clear pitch.
    static func tuningOffset(_ s: PreviewSample) -> Double? {
        let a = Int(0.5 * s.rate), b = min(s.frames, Int(1.5 * s.rate))
        guard b - a > 4000 else { return nil }
        let mono = (a..<b).map { 0.5 * (s.samples[$0 * 2] + s.samples[$0 * 2 + 1]) }
        guard let f = PitchDetect.frequency(mono, sampleRate: s.rate), f > 0 else { return nil }
        return 69 + 12 * log2(f / 440) - Double(s.pitch)
    }

    /// A single bent note as recorded: the bend of its longest steady bent stretch (semitones, measured against the
    /// sound's own tuning `offset`), and the plan's. nil: no such stretch, or no clear pitch.
    static func bendCheck(_ audio: [Float], frames: Int, rate: Double, stream: NoteStream, offset: Double) -> (expected: Double, measured: Double)? {
        let length = min(stream.endSec - stream.startSec, Double(frames) / rate)
        guard length > 0.6 else { return nil }
        func bend(_ t: Double) -> Double { stream.bendAt(stream.startSec + t) }
        var best: (from: Double, to: Double)?
        var start: Double?, value = 0.0
        var t = 0.1
        while t <= length - 0.05 {
            let b = bend(t)
            if abs(b) >= 1.5, let s = start, abs(b - value) < 0.05 {
                if t - s > (best.map { $0.to - $0.from } ?? 0) { best = (s, t) }
            } else if abs(b) >= 1.5 {
                start = t; value = b
            } else {
                start = nil
            }
            t += 0.01
        }
        guard let stretch = best, stretch.to - stretch.from >= 0.35 else { return nil }
        let expected = bend((stretch.from + stretch.to) / 2)
        func mono(_ from: Double, _ to: Double) -> [Float] {
            let a = max(0, Int(from * rate)), b = min(frames, Int(to * rate))
            guard b > a else { return [] }
            return (a..<b).map { 0.5 * (audio[$0 * 2] + audio[$0 * 2 + 1]) }
        }
        guard let fb = PitchDetect.frequency(mono(stretch.from + 0.05, stretch.to), sampleRate: rate), fb > 0 else { return nil }
        var measured = 69 + 12 * log2(fb / 440) - offset - Double(stream.note.pitch)
        // An octave slip of the pitch detector isn't a bend
        if abs(measured - expected) > 9 { measured -= 12 * ((measured - expected) / 12).rounded() }
        return (expected, measured)
    }
}

// MARK: - Pitch of a test note (for measuring bend ranges)

nonisolated enum PitchDetect {
    /// Fundamental frequency of a steady tone (YIN), median over a few windows. nil: no clear pitch.
    static func frequency(_ x: [Float], sampleRate sr: Double) -> Double? {
        let n = 2048
        let maxLag = min(n - 1, Int(sr / 40))
        let minLag = max(2, Int(sr / 2500))
        guard x.count >= n + maxLag + 8 else { return nil }
        var found: [Double] = []
        let span = x.count - (n + maxLag)
        for w in 0..<3 {
            let s = span * (w + 1) / 4
            var d = [Double](repeating: 0, count: maxLag + 1)
            for tau in 1...maxLag {
                var sum = 0.0
                for j in 0..<n {
                    let diff = Double(x[s + j] - x[s + j + tau])
                    sum += diff * diff
                }
                d[tau] = sum
            }
            var running = 0.0
            var cmnd = [Double](repeating: 1, count: maxLag + 1)
            for tau in 1...maxLag {
                running += d[tau]
                cmnd[tau] = running > 0 ? d[tau] * Double(tau) / running : 1
            }
            var best: Int?
            var tau = minLag
            while tau < maxLag {
                if cmnd[tau] < 0.15 {
                    while tau + 1 < maxLag && cmnd[tau + 1] < cmnd[tau] { tau += 1 }
                    best = tau
                    break
                }
                tau += 1
            }
            if best == nil, let m = (minLag..<maxLag).min(by: { cmnd[$0] < cmnd[$1] }), cmnd[m] < 0.35 { best = m }
            guard let t = best, t > minLag, t < maxLag else { continue }
            // parabolic interpolation around the dip
            let a = cmnd[t - 1], b = cmnd[t], c = cmnd[t + 1]
            let denom = a - 2 * b + c
            let shift = denom != 0 ? 0.5 * (a - c) / denom : 0
            found.append(sr / (Double(t) + max(-1, min(1, shift))))
        }
        guard !found.isEmpty else { return nil }
        return found.sorted()[found.count / 2]
    }
}

// MARK: - The twin (a private copy of the synth, rendering offline)

nonisolated final class SynthTwin {
    typealias Event = (sec: Double, bytes: [UInt8])
    let key: String
    private let engine = AVAudioEngine()
    private let unit: AVAudioUnit?             // a plug-in's private copy…
    private let hardware: HardwarePlayer?      // …or a hardware synth, played and recorded in real time
    var isHardware: Bool { hardware != nil }
    var rate: Double { sampleRate }
    /// MIDI channel of the test notes (a hardware synth listens on one channel).
    var testChannel: UInt8 = 0
    /// Why the last hardware pass failed (shown in MPE+ Audio).
    private(set) var lastHardwareProblem: String?
    /// Hardware: after a pass that moved its controls (Cutoff…), its own sound goes back in (set by the engine).
    var afterControls: (() -> Void)?
    private let format: AVAudioFormat
    private let sampleRate: Double
    private let buffer: AVAudioPCMBuffer
    private static let chunk: AVAudioFrameCount = 512
    // Read by the synth's host blocks while rendering
    private var currentBeat = 0.0
    private var tempo = 120.0
    private var samplePosition = 0.0

    private init(key: String, unit: AVAudioUnit, sampleRate: Double) throws {
        self.key = key
        self.unit = unit
        self.hardware = nil
        self.sampleRate = sampleRate
        format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.chunk)!
        let au = unit.auAudioUnit
        au.musicalContextBlock = { [unowned self] tempoOut, numerator, denominator, beatOut, offsetToNextBeat, downbeat in
            tempoOut?.pointee = self.tempo
            numerator?.pointee = 4
            denominator?.pointee = 4
            beatOut?.pointee = self.currentBeat
            offsetToNextBeat?.pointee = 0
            downbeat?.pointee = floor(self.currentBeat / 4) * 4
            return true
        }
        au.transportStateBlock = { [unowned self] flags, position, cycleStart, cycleEnd in
            flags?.pointee = .moving
            position?.pointee = self.samplePosition
            return true
        }
        // Offline: sample players then load what they need instead of playing silence while they stream
        au.isRenderingOffline = true
        engine.attach(unit)
        engine.connect(unit, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: Self.chunk)
        try engine.start()
    }

    /// A hardware synth: MIDI out to it, its audio recorded from Logic's interface.
    init(key: String, hardware: HardwarePlayer, sampleRate: Double) {
        self.key = key
        self.unit = nil
        self.hardware = hardware
        self.sampleRate = sampleRate
        format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.chunk)!
    }

    /// Loads the synth (out of process) with the captured patch. Blocks the calling (render) queue.
    static func load(component: AudioComponentDescription, state: [String: Any]?, sampleRate: Double, key: String) -> Result<SynthTwin, Error> {
        let semaphore = DispatchSemaphore(value: 0)
        var loaded: AVAudioUnit?
        var failure: Error?
        AVAudioUnit.instantiate(with: component, options: [.loadOutOfProcess]) { unit, error in
            loaded = unit
            failure = error
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + 20) == .success else {
            return .failure(NSError(domain: "MPEDraw", code: 1, userInfo: [NSLocalizedDescriptionKey: "the synth took too long to load"]))
        }
        guard let unit = loaded else {
            return .failure(failure ?? NSError(domain: "MPEDraw", code: 2, userInfo: [NSLocalizedDescriptionKey: "the synth refused to load"]))
        }
        if let state { unit.auAudioUnit.fullState = state }     // nil: the synth's own default sound
        do {
            return .success(try SynthTwin(key: key, unit: unit, sampleRate: sampleRate))
        } catch {
            return .failure(error)
        }
    }

    // MARK: Rendering MIDI to audio

    /// Plays `events` (absolute seconds) from `start`, keeps the audio from `keepFrom`, and goes on after
    /// `lastOff` until the sound has died away. Returns interleaved stereo.
    private func play(_ events: [Event], start: Double, keepFrom: Double, lastOff: Double, maxTail: Double = 12,
                      parameters: [(sec: Double, address: AUParameterAddress, value: AUValue)] = [],
                      cancelled: () -> Bool) -> (samples: [Float], frames: Int, tail: Double)? {
        let events = events.sorted { $0.sec < $1.sec }
        if let hardware {
            switch hardware.play(events, start: start, keepFrom: keepFrom, lastOff: lastOff, maxTail: min(maxTail, 8), cancelled: cancelled) {
            case .success(let r):
                lastHardwareProblem = r.frames > 0 ? nil : "nothing came back on its audio inputs"
                return r
            case .failure(let e):
                lastHardwareProblem = e.localizedDescription
                if !cancelled() { EventLog.log("renders: hardware pass failed: \(e.localizedDescription)") }
                return nil
            }
        }
        let parameters = parameters.sorted { $0.sec < $1.sec }
        guard let unit else { return nil }
        unit.auAudioUnit.reset()
        guard let schedule = unit.auAudioUnit.scheduleMIDIEventBlock else { return nil }
        let scheduleParameter = unit.auAudioUnit.scheduleParameterBlock
        var nextParameter = 0
        var out: [Float] = []
        var frameIndex = 0
        var next = 0
        var quietFrames = 0
        let quietNeeded = Int(0.3 * sampleRate)
        let chunk = Int(Self.chunk)
        while true {
            if cancelled() { return nil }
            let t0 = start + Double(frameIndex) / sampleRate
            let t1 = t0 + Double(chunk) / sampleRate
            while next < events.count, events[next].sec < t1 {
                let offset = max(0, Int(((events[next].sec - t0) * sampleRate).rounded(.down)))
                var bytes = events[next].bytes
                schedule(AUEventSampleTimeImmediate + AUEventSampleTime(min(offset, chunk - 1)), 0, bytes.count, &bytes)
                next += 1
            }
            while nextParameter < parameters.count, parameters[nextParameter].sec < t1 {
                let p = parameters[nextParameter]
                let offset = max(0, Int(((p.sec - t0) * sampleRate).rounded(.down)))
                scheduleParameter(AUEventSampleTimeImmediate + AUEventSampleTime(min(offset, chunk - 1)), 0, p.address, p.value)
                nextParameter += 1
            }
            currentBeat = t0 * tempo / 60
            samplePosition = t0 * sampleRate
            buffer.frameLength = 0
            guard (try? engine.renderOffline(Self.chunk, to: buffer)) == .success,
                  let ch = buffer.floatChannelData else { return nil }
            let n = Int(buffer.frameLength)
            let left = ch[0], right = buffer.format.channelCount > 1 ? ch[1] : ch[0]
            var peak: Float = 0
            for i in 0..<n {
                if t0 + Double(i) / sampleRate >= keepFrom {
                    out.append(left[i]); out.append(right[i])
                }
                peak = max(peak, abs(left[i]), abs(right[i]))
            }
            frameIndex += n
            if t0 > lastOff {
                quietFrames = peak < 0.0001 ? quietFrames + n : 0
                if quietFrames >= quietNeeded || t0 > lastOff + maxTail { break }
            }
            if n == 0 { break }
        }
        // Trim the silence at the end (keep 50 ms)
        var frames = out.count / 2
        while frames > 0, abs(out[frames * 2 - 1]) < 0.00005, abs(out[frames * 2 - 2]) < 0.00005 { frames -= 1 }
        frames = min(out.count / 2, frames + Int(0.05 * sampleRate))
        out.removeSubrange((frames * 2)...)
        let tail = max(0, keepFrom + Double(frames) / sampleRate - lastOff)
        return (out, frames, tail)
    }

    /// Channel set-up before every render: controllers reset, bend centre, slide neutral, no pressure.
    private func resetEvents(at t: Double, channel: UInt8, slideCC: UInt8) -> [Event] {
        // Hardware: bend centre only (a hardware synth may map controllers to its panel: a reset would change the sound)
        if isHardware { return [(t, [0xE0 | channel, 0, 64])] }
        return [(t, [0xB0 | channel, 121, 0]), (t, [0xB0 | channel, slideCC, 64]), (t, [0xE0 | channel, 0, 64]), (t, [0xD0 | channel, 0])]
    }

    private static func bendBytes(_ channel: UInt8, _ value: Int) -> [UInt8] {
        [0xE0 | channel, UInt8(value & 0x7F), UInt8((value >> 7) & 0x7F)]
    }

    /// Pitch-bend value for `semis`, with the synth's measured range (up and down can differ).
    static func bendValue(_ semis: Double, up: Double, down: Double) -> Int {
        let v: Double
        if semis >= 0 { v = up > 0 ? 8192 + min(1, semis / up) * 8191 : 8192 }
        else { v = down > 0 ? 8192 + max(-1, semis / down) * 8192 : 8192 }
        return Int(min(16383, max(0, v.rounded())))
    }

    /// One cluster as MPE+'s engine would play it on one channel (the newest note leads the channel's
    /// bend / slide / pressure), with the twin's own bend range. Audio from the cluster's first note-on.
    func render(_ cluster: RenderPlan.Cluster, plan: RenderPlan, job: RenderJob, bend: BendInfo,
                cancelled: () -> Bool) -> (samples: [Float], frames: Int, tail: Double)? {
        tempo = job.tempo
        let channel = UInt8(max(0, min(15, (job.channel ?? 1) - 1)))
        let slideCC = UInt8(max(0, min(127, job.slideCC ?? 74)))
        let notes = cluster.notes.map { plan.streams[$0] }
        let renderStart = max(0, cluster.startSec - 0.25)
        var events = resetEvents(at: renderStart, channel: channel, slideCC: slideCC)
        // Controllers (sustain pedal…): their state at the start, then their changes until the sound ends
        let timeline = ControllerTimeline(job: job)
        for c in timeline.state(at: renderStart) { events.append((renderStart + 1e-6, [0xB0 | channel, c.cc, c.value])) }
        for e in timeline.between(renderStart, max(cluster.tailSec, cluster.endSec) + 0.5) { events.append((e.sec, [0xB0 | channel, e.cc, e.value])) }
        // Drawn controls: home first, then the leading note's lines
        let controlCCs = job.controlCCs
        for c in controlCCs { events.append((renderStart + 2e-6, [0xB0 | channel, c.cc, UInt8((c.home * 127).rounded())])) }
        var lastControl: [UInt8: Int] = [:]
        var lastBend = -1, lastSlide = -1, lastPressure = -1
        var t = cluster.startSec
        let lastOff = notes.map(\.endSec).max() ?? cluster.endSec
        var started = Set<Int>()
        while t <= lastOff + NoteStream.dt {
            let sounding = notes.filter { $0.startSec <= t + 1e-9 && $0.endSec > t }
            for n in sounding where !started.contains(n.index) {
                started.insert(n.index)
                let b = Self.bendValue(n.bendAt(n.startSec), up: bend.twinUp, down: bend.twinDown)
                events.append((n.startSec, Self.bendBytes(channel, b)))
                lastBend = b
                if !isHardware, n.slide != nil { let v = Int((n.slideAt(n.startSec) * 127).rounded()); events.append((n.startSec, [0xB0 | channel, slideCC, UInt8(v)])); lastSlide = v }
                if !isHardware, n.pressure != nil { let v = Int((n.pressureAt(n.startSec) * 127).rounded()); events.append((n.startSec, [0xD0 | channel, UInt8(v)])); lastPressure = v }
                events.append((n.startSec + 1e-6, [0x90 | channel, UInt8(n.note.pitch), UInt8(max(1, min(127, n.note.velocity)))]))
            }
            if let lead = sounding.max(by: { $0.startSec < $1.startSec }) {
                let b = Self.bendValue(lead.bendAt(t), up: bend.twinUp, down: bend.twinDown)
                if b != lastBend { events.append((t, Self.bendBytes(channel, b))); lastBend = b }
                if !isHardware, lead.slide != nil {
                    let v = Int((lead.slideAt(t) * 127).rounded())
                    if v != lastSlide { events.append((t, [0xB0 | channel, slideCC, UInt8(v)])); lastSlide = v }
                }
                if !isHardware, lead.pressure != nil {
                    let v = Int((lead.pressureAt(t) * 127).rounded())
                    if v != lastPressure { events.append((t, [0xD0 | channel, UInt8(v)])); lastPressure = v }
                }
                for c in controlCCs {
                    let v = Int((lead.controlAt(c.cc, t) * 127).rounded())
                    if v != lastControl[c.cc] { events.append((t, [0xB0 | channel, c.cc, UInt8(v)])); lastControl[c.cc] = v }
                }
            }
            t += NoteStream.dt
        }
        for n in notes { events.append((n.endSec, [0x80 | channel, UInt8(n.note.pitch), 0])) }
        defer { if isHardware, !controlCCs.isEmpty { afterControls?() } }
        guard var r = play(events, start: renderStart, keepFrom: cluster.startSec, lastOff: max(lastOff, cluster.tailSec - 1), cancelled: cancelled) else { return nil }
        if notes.count == 1, let only = notes.first, only.pan != nil { Self.applyPan(&r.samples, frames: r.frames, stream: only, sampleRate: sampleRate) }
        return r
    }

    /// Per-note pan on the rendered audio (balance: centre leaves it as it is, left / right fades the other side).
    /// The samples start at the note's start; after note-off the last value holds.
    static func applyPan(_ samples: inout [Float], frames: Int, stream: NoteStream, sampleRate: Double) {
        for i in 0..<frames {
            let p = stream.panAt(stream.startSec + Double(i) / sampleRate)
            samples[i * 2] *= Float(min(1, 2 * (1 - p)))
            samples[i * 2 + 1] *= Float(min(1, 2 * p))
        }
    }

    /// One note the synth can't bend (or not that far): rendered flat, then resampled along its curve.
    /// The rate at output time t is 2^(bend/12); the source note is played on a warped clock τ(t) = ∫ rate,
    /// so its note-off (and slide / pressure) land where they should after resampling.
    func renderVarispeed(_ stream: NoteStream, job: RenderJob, cancelled: () -> Bool) -> (samples: [Float], frames: Int, tail: Double)? {
        tempo = job.tempo
        let channel = UInt8(max(0, min(15, (job.channel ?? 1) - 1)))
        let slideCC = UInt8(max(0, min(127, job.slideCC ?? 74)))
        let dt = NoteStream.dt
        let length = stream.endSec - stream.startSec
        let maxTail = 12.0
        // τ (source seconds after note-on) for output times 0, dt, 2dt… up to note-off + the longest tail
        let steps = Int(((length + maxTail) / dt).rounded(.up)) + 2
        var tau = [Double](repeating: 0, count: steps)
        for i in 1..<steps {
            let tOut = Double(i - 1) * dt
            tau[i] = tau[i - 1] + pow(2, stream.bendAt(stream.startSec + tOut) / 12) * dt
        }
        func tauAt(_ tOut: Double) -> Double {
            let x = tOut / dt
            let i = Int(x)
            guard i + 1 < steps else { return tau[steps - 1] + (tOut - Double(steps - 1) * dt) * pow(2, stream.bendAt(stream.endSec) / 12) }
            return tau[i] + (tau[i + 1] - tau[i]) * (x - Double(i))
        }
        // The source note, on the warped clock (starting at 0.25 s so the synth settles)
        let lead = 0.25
        var events = resetEvents(at: 0, channel: channel, slideCC: slideCC)
        let controlCCs = job.controlCCs
        for c in controlCCs { events.append((2e-6, [0xB0 | channel, c.cc, UInt8((c.home * 127).rounded())])) }
        var lastControl: [UInt8: Int] = [:]
        var lastSlide = -1, lastPressure = -1
        var tOut = 0.0
        while tOut <= length {
            let s = lead + tauAt(tOut)
            for c in controlCCs {
                let v = Int((stream.controlAt(c.cc, stream.startSec + tOut) * 127).rounded())
                if v != lastControl[c.cc] { events.append((s, [0xB0 | channel, c.cc, UInt8(v)])); lastControl[c.cc] = v }
            }
            if !isHardware, stream.slide != nil {
                let v = Int((stream.slideAt(stream.startSec + tOut) * 127).rounded())
                if v != lastSlide { events.append((s, [0xB0 | channel, slideCC, UInt8(v)])); lastSlide = v }
            }
            if !isHardware, stream.pressure != nil {
                let v = Int((stream.pressureAt(stream.startSec + tOut) * 127).rounded())
                if v != lastPressure { events.append((s, [0xD0 | channel, UInt8(v)])); lastPressure = v }
            }
            tOut += dt
        }
        // Controllers (sustain pedal…) on the warped clock too
        let timeline = ControllerTimeline(job: job)
        for c in timeline.state(at: stream.startSec) { events.append((lead - 0.01, [0xB0 | channel, c.cc, c.value])) }
        for e in timeline.between(stream.startSec, stream.tailSec + 0.5) {
            events.append((lead + tauAt(e.sec - stream.startSec), [0xB0 | channel, e.cc, e.value]))
        }
        events.append((lead + 1e-6, [0x90 | channel, UInt8(stream.note.pitch), UInt8(max(1, min(127, stream.note.velocity)))]))
        let sourceOff = lead + tauAt(length)
        events.append((sourceOff, [0x80 | channel, UInt8(stream.note.pitch), 0]))
        let sourceEnd = max(sourceOff, lead + tauAt(stream.tailSec - stream.startSec) - 1)
        let source: (samples: [Float], frames: Int, tail: Double)
        do {
            defer { if isHardware, !controlCCs.isEmpty { afterControls?() } }
            guard let played = play(events, start: 0, keepFrom: lead, lastOff: sourceEnd, cancelled: cancelled) else { return nil }
            source = played
        }
        // Resample: output frame k reads the source at τ(k / sr)
        var out: [Float] = []
        out.reserveCapacity(source.frames * 2)
        let srcFrames = source.frames
        let src = source.samples
        var k = 0
        var previous = tauAt(0) * sampleRate
        while true {
            let pos = tauAt(Double(k) / sampleRate) * sampleRate
            guard Int(pos) + 2 < srcFrames else { break }
            // Band-limited (windowed sinc): reading faster than real time (bending up) cuts what would alias first
            let speed = max(1, pos - previous)
            previous = pos
            for c in 0..<2 { out.append(HardwarePreview.read(src, srcFrames, pos, c, scale: speed)) }
            k += 1
            if k % 4096 == 0, cancelled() { return nil }
        }
        let frames = out.count / 2
        let tail = max(0, Double(frames) / sampleRate - length)
        if stream.pan != nil { Self.applyPan(&out, frames: frames, stream: stream, sampleRate: sampleRate) }
        return (out, frames, tail)
    }

    /// Hardware: MIDI sent right away (bend-range settings).
    func send(_ messages: [[UInt8]]) { hardware?.sendNow(messages) }

    /// Hardware: one note held flat for `seconds` (a sample for previews). Audio from the note-on.
    func renderFlat(pitch: Int, velocity: Int, seconds: Double, channel: UInt8, maxTail: Double = 6,
                    cancelled: () -> Bool) -> (samples: [Float], frames: Int, tail: Double)? {
        let c = channel
        let events: [Event] = resetEvents(at: 0, channel: c, slideCC: 74)
            + [(0.01, [0x90 | c, UInt8(pitch), UInt8(max(1, min(127, velocity)))]), (0.01 + seconds, [0x80 | c, UInt8(pitch), 0])]
        return play(events, start: 0, keepFrom: 0.01, lastOff: 0.01 + seconds, maxTail: maxTail, cancelled: cancelled)
    }

    /// Sample-based instruments load in the background after they're created: play a test note until it
    /// sounds (up to `timeout` seconds). False: it never made a sound.
    func waitUntilItSounds(timeout: Double) -> Bool {
        let started = Date()
        let c = testChannel
        // Middle C first, then other octaves (a sampled instrument may not reach middle C: piccolo, double bass…)
        let pitches: [UInt8] = isHardware ? [60] : [60, 72, 48, 84, 36]
        var round = 0
        while Date().timeIntervalSince(started) < timeout {
            let pitch = pitches[round % pitches.count]
            round += 1
            let events: [Event] = resetEvents(at: 0, channel: c, slideCC: 74) + [(0.02, [0x90 | c, pitch, 100]), (0.4, [0x80 | c, pitch, 0])]
            if let r = play(events, start: 0, keepFrom: 0, lastOff: 0.4, maxTail: 0.3, cancelled: { false }),
               r.samples.contains(where: { abs($0) > 0.001 }) { return true }
            if round % pitches.count == 0 { Thread.sleep(forTimeInterval: 0.5) }
        }
        return false
    }

    // MARK: MPE test (does each MIDI channel get its own bend?)

    /// Two held notes, C2 on channel 2 and C5 on channel 3 (an MPE Configuration Message first, so synths that
    /// understand it switch MPE on, and a 2-semitone bend range on both channels).
    /// Pass 1: no bend. Pass 2: channel 3 bends up: the low note must NOT move. Pass 3: channel 2 bends up: the low
    /// note must move (proves the synth bends at all). The low note is measured after a low-pass that removes the
    /// high one. true: per-note bends (MPE). false: one bend for all notes. nil: can't tell (why in `note`).
    func mpeProbe() -> (answer: Bool?, note: String) {
        guard !isHardware else { return (nil, "hardware") }
        let low: UInt8 = 48, high: UInt8 = 84
        let lowHz = 440 * pow(2, (Double(low) - 69) / 12)
        // Short passes (about half a second of audio each); a slow-attack sound gets the long ones
        var long = false
        func pass(bendChannel: UInt8?) -> (hz: Double?, loud: Bool)? {
            let bendAt = long ? 0.3 : 0.12, from = long ? 0.6 : 0.25, to = long ? 1.15 : 0.52
            var ev: [Event] = []
            // MPE Configuration Message (RPN 6 on the manager channel 1): lower zone, 15 member channels
            for cc: [UInt8] in [[101, 0], [100, 6], [6, 15], [38, 0], [101, 127], [100, 127]] { ev.append((0, [0xB0, cc[0], cc[1]])) }
            for ch: UInt8 in [1, 2] {
                for cc: [UInt8] in [[101, 0], [100, 0], [6, 2], [38, 0], [101, 127], [100, 127]] { ev.append((0.002, [0xB0 | ch, cc[0], cc[1]])) }
                ev.append((0.004, [0xE0 | ch, 0, 64]))
            }
            ev.append((0.05, [0x91, low, 100]))
            ev.append((0.05, [0x92, high, 100]))
            if let c = bendChannel { ev.append((bendAt, [0xE0 | c, 0x7F, 0x7F])) }
            ev.append((to + 0.01, [0x81, low, 0]))
            ev.append((to + 0.01, [0x82, high, 0]))
            // Stops right after the measured stretch (the next pass resets the synth)
            guard let r = play(ev, start: 0, keepFrom: 0, lastOff: to + 0.01, maxTail: 0, cancelled: { false }) else { return nil }
            let a = Int(from * sampleRate), b = min(r.frames, Int(to * sampleRate))
            guard b > a else { return (nil, false) }
            var x = (a..<b).map { 0.5 * (r.samples[$0 * 2] + r.samples[$0 * 2 + 1]) }
            for _ in 0..<2 { Self.lowPass(&x, cutoff: 400, sampleRate: sampleRate) }
            let rms = sqrt(x.reduce(0) { $0 + $1 * $1 } / Float(max(1, x.count)))
            guard rms > 0.0002 else { return (nil, false) }
            return (PitchDetect.frequency(x, sampleRate: sampleRate), true)
        }
        // Sample-based synths may still be loading: try again for a few seconds
        let deadline = Date().addingTimeInterval(5)
        var flat = pass(bendChannel: nil)
        while flat?.loud == false, Date() < deadline {
            if !long { long = true } else { Thread.sleep(forTimeInterval: 0.4) }
            flat = pass(bendChannel: nil)
        }
        guard let flat else { return (nil, "couldn't render") }
        guard flat.loud else { return (nil, "silent (its default sound plays nothing, a mono patch, or it only listens on channel 1)") }
        guard let f0 = flat.hz, f0 > lowHz * 0.45, f0 < lowHz * 2.2 else {
            return (nil, "no clear pitch on the low note (mono patch?)")
        }
        func shift(_ p: (hz: Double?, loud: Bool)?) -> Double? {
            guard let p else { return nil }
            guard p.loud, let f = p.hz else { return 9999 }          // the low note left the band: it moved
            return abs(1200 * log2(f / f0))
        }
        guard let other = shift(pass(bendChannel: 2)), let own = shift(pass(bendChannel: 1)) else { return (nil, "couldn't render") }
        let detail = "low note moved \(Int(other)) cents when channel 3 bent, \(Int(own)) cents when its own channel bent"
        guard own > 60 else { return (nil, "it doesn't bend on channel 2 (\(detail))") }
        if other < 30 { return (true, detail) }
        if other > 60 { return (false, detail) }
        return (nil, "unclear (\(detail))")
    }

    /// 2nd-order low-pass (RBJ), in place.
    private static func lowPass(_ x: inout [Float], cutoff: Double, sampleRate: Double) {
        let w = 2 * Double.pi * cutoff / sampleRate
        let alpha = sin(w) / (2 * 0.7071)
        let c = cos(w)
        let a0 = 1 + alpha
        let b0 = Float((1 - c) / 2 / a0), b1 = Float((1 - c) / a0), b2 = b0
        let a1 = Float(-2 * c / a0), a2 = Float((1 - alpha) / a0)
        var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
        for i in 0..<x.count {
            let v = x[i]
            let y = b0 * v + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = v; y2 = y1; y1 = y
            x[i] = y
        }
    }

    /// Loads a private copy of an installed synth with its default sound and runs the MPE test.
    /// Blocks the calling queue (seconds). nil answer: couldn't tell.
    static func testMPE(component: AudioComponentDescription, name: String) -> (answer: Bool?, note: String) {
        let started = Date()
        switch load(component: component, state: nil, sampleRate: 48000, key: "mpetest|\(name)") {
        case .failure(let e):
            return (nil, "couldn't load a copy: \(e.localizedDescription)")
        case .success(let twin):
            let r = twin.mpeProbe()      // (waits for the sound itself)
            return (r.answer, r.note + " (\(Int(Date().timeIntervalSince(started) * 1000)) ms)")
        }
    }

    // MARK: Bend range: measure it, set it

    /// Bend range parameters ("PitchBend Up" 3 …), as numbers.
    func bendSettings() -> [(name: String, value: Double)] {
        bendParameters().compactMap { p in
            var v = p.value
            let shown = p.string(fromValue: &v)
            guard let num = Self.number(in: shown) else { return nil }
            return (p.displayName, abs(num))
        }
    }

    private func bendParameters() -> [AUParameter] {
        (unit?.auAudioUnit.parameterTree?.allParameters ?? []).filter { p in
            let n = p.displayName.lowercased()
            return (n.contains("bend") || n.contains("pb range") || n.contains("pbrange")) && !n.contains("mpe") && !n.contains("vel")
        }
    }

    private static func number(in text: String) -> Double? {
        guard let r = text.range(of: #"-?[0-9]+(\.[0-9]+)?"#, options: .regularExpression) else { return nil }
        return Double(text[r])
    }

    /// Sets the twin's bend-range parameters as close to `target` semitones as they go. False: it has none.
    @discardableResult
    func setBendRange(_ target: Double) -> Bool {
        let params = bendParameters()
        guard !params.isEmpty else { return false }
        for p in params {
            if let labels = p.valueStrings, !labels.isEmpty {
                var best: (index: Int, value: Double)?
                for (i, label) in labels.enumerated() {
                    guard let n = Self.number(in: label), n <= target + 0.01 else { continue }
                    if best == nil || n > best!.value { best = (i, n) }
                }
                if let best { p.value = p.minValue + AUValue(best.index) }
            } else {
                p.value = min(p.maxValue, max(p.minValue, AUValue(target)))
            }
        }
        return true
    }

    /// The pitch of a test note (A3) with the bend at `bend`. nil: no clear pitch.
    private func toneAt(_ bend: Int) -> Double? {
        let channel = testChannel
        let events: [Event] = resetEvents(at: 0, channel: channel, slideCC: 74)
            + [(0.01, Self.bendBytes(channel, bend)), (0.05, [0x90 | channel, 57, 100]), (0.75, [0x80 | channel, 57, 0])]
        guard let r = play(events, start: 0, keepFrom: 0.3, lastOff: 0.75, maxTail: 0.5, cancelled: { false }) else { return nil }
        let usable = min(r.frames, Int(0.45 * sampleRate))
        var mono = [Float](repeating: 0, count: usable)
        for i in 0..<usable { mono[i] = 0.5 * (r.samples[i * 2] + r.samples[i * 2 + 1]) }
        return PitchDetect.frequency(mono, sampleRate: sampleRate)
    }

    /// No pitch bend: look for a tuning control that moves the pitch smoothly (Fine Tune, Tune, Detune…).
    /// Each candidate is measured at several settings; the widest smooth one wins. Its setting is restored.
    func findTune() -> TuneInfo? {
        guard let centre = toneAt(8192) else { return nil }
        let words = ["tune", "tuning", "detune", "transpose", "pitch", "coarse", "fine", "semi"]
        let skip = ["bend", "lfo", "env", "mod", "vib", "glide", "porta", "track", "vel", "rand", "drift", "scale", "osc 2", "osc2"]
        let candidates = (unit?.auAudioUnit.parameterTree?.allParameters ?? []).filter { p in
            let n = p.displayName.lowercased()
            return words.contains { n.contains($0) } && !skip.contains { n.contains($0) } && p.flags.contains(.flag_IsWritable)
                && p.maxValue > p.minValue
        }
        var best: TuneInfo?
        for p in candidates.prefix(6) {
            let original = p.value
            var values: [Float] = [], semis: [Double] = []
            for k in 0...8 {
                let v = p.minValue + (p.maxValue - p.minValue) * Float(k) / 8
                p.value = v
                Thread.sleep(forTimeInterval: 0.02)
                guard let f = toneAt(8192) else { continue }
                values.append(v)
                semis.append(12 * log2(f / centre))
            }
            p.value = original
            guard semis.count >= 5 else { continue }
            // Smooth and monotonic: steadily up (or down), several steps under a semitone apart
            let steps = zip(semis.dropFirst(), semis).map { $0 - $1 }
            let rising = steps.allSatisfy { $0 >= -0.05 }, falling = steps.allSatisfy { $0 <= 0.05 }
            let span = (semis.max() ?? 0) - (semis.min() ?? 0)
            guard (rising || falling), span >= 0.5, (semis.min() ?? 0) <= 0.05, (semis.max() ?? 0) >= -0.05 else { continue }
            let tune = TuneInfo(address: p.address, name: p.displayName, original: original, values: values, semis: semis)
            EventLog.log(String(format: "renders: tuning control “%@” moves the pitch %.1f…%+.1f st", p.displayName, tune.minSemis, tune.maxSemis))
            if best == nil || span > best!.maxSemis - best!.minSemis { best = tune }
        }
        return best
    }

    /// One note bent by moving the tuning control along its curve (the copy plays only this note).
    func renderTune(_ stream: NoteStream, job: RenderJob, tune: TuneInfo, cancelled: () -> Bool) -> (samples: [Float], frames: Int, tail: Double)? {
        tempo = job.tempo
        let channel = UInt8(max(0, min(15, (job.channel ?? 1) - 1)))
        let slideCC = UInt8(max(0, min(127, job.slideCC ?? 74)))
        let renderStart = max(0, stream.startSec - 0.25)
        var events = resetEvents(at: renderStart, channel: channel, slideCC: slideCC)
        let timeline = ControllerTimeline(job: job)
        for c in timeline.state(at: renderStart) { events.append((renderStart + 1e-6, [0xB0 | channel, c.cc, c.value])) }
        for e in timeline.between(renderStart, stream.tailSec + 0.5) { events.append((e.sec, [0xB0 | channel, e.cc, e.value])) }
        var parameters: [(sec: Double, address: AUParameterAddress, value: AUValue)] = [(renderStart, tune.address, tune.value(for: stream.bendAt(stream.startSec)))]
        let controlCCs = job.controlCCs
        for c in controlCCs { events.append((renderStart + 2e-6, [0xB0 | channel, c.cc, UInt8((c.home * 127).rounded())])) }
        var lastControl: [UInt8: Int] = [:]
        var lastSlide = -1, lastPressure = -1
        var t = stream.startSec
        let until = stream.tailSec
        while t <= until {
            parameters.append((t, tune.address, tune.value(for: stream.bendAt(t))))
            if t <= stream.endSec {
                if !isHardware, stream.slide != nil {
                    let v = Int((stream.slideAt(t) * 127).rounded())
                    if v != lastSlide { events.append((t, [0xB0 | channel, slideCC, UInt8(v)])); lastSlide = v }
                }
                if !isHardware, stream.pressure != nil {
                    let v = Int((stream.pressureAt(t) * 127).rounded())
                    if v != lastPressure { events.append((t, [0xD0 | channel, UInt8(v)])); lastPressure = v }
                }
                for c in controlCCs {
                    let v = Int((stream.controlAt(c.cc, t) * 127).rounded())
                    if v != lastControl[c.cc] { events.append((t, [0xB0 | channel, c.cc, UInt8(v)])); lastControl[c.cc] = v }
                }
            }
            t += NoteStream.dt * 2
        }
        events.append((stream.startSec + 1e-6, [0x90 | channel, UInt8(stream.note.pitch), UInt8(max(1, min(127, stream.note.velocity)))]))
        events.append((stream.endSec, [0x80 | channel, UInt8(stream.note.pitch), 0]))
        defer {
            // Back to the patch's own tuning for the next render
            unit?.auAudioUnit.parameterTree?.parameter(withAddress: tune.address)?.value = tune.original
        }
        guard var r = play(events, start: renderStart, keepFrom: stream.startSec, lastOff: max(stream.endSec, stream.tailSec - 1),
                           parameters: parameters, cancelled: cancelled) else { return nil }
        if stream.pan != nil { Self.applyPan(&r.samples, frames: r.frames, stream: stream, sampleRate: sampleRate) }
        return r
    }

    /// Measures the bend range by ear: a test note at centre, full up and full down. nil: no clear pitch.
    func measureBend() -> (up: Double, down: Double)? {
        guard let centre = toneAt(8192), let up = toneAt(16383), let down = toneAt(0) else { return nil }
        func semis(_ ratio: Double) -> Double {
            let s = 12 * log2(ratio)
            let whole = s.rounded()
            return abs(s - whole) < 0.2 ? whole : (s * 10).rounded() / 10
        }
        return (max(0, semis(up / centre)), max(0, semis(centre / down)))
    }
}

// MARK: - The engine

nonisolated final class RenderEngine: @unchecked Sendable {
    static let shared = RenderEngine()

    private let root = URL(fileURLWithPath: "/private/tmp/MPEdrawDrops/helper-v2", isDirectory: true)
    private var jobsDir: URL { root.appendingPathComponent("jobs", isDirectory: true) }
    private var rendersDir: URL { root.appendingPathComponent("renders", isDirectory: true) }
    private let queue = DispatchQueue(label: "MPE Draw renders", qos: .utility)
    private var timer: Timer?
    /// The widest bend range the twins are set to (they bend renders as far as that).
    private static let twinTarget = 48.0

    // main thread
    private var seen: [String: Date] = [:]          // job file -> modification date handled
    /// Tracks whose MPE+ draws control lines (Cutoff…): a hardware synth's panel moves while Logic plays them
    /// (main thread).
    private(set) var tracksWithControls: Set<String> = []

    // render queue
    private var twins: [String: SynthTwin] = [:]
    private var bendByTwin: [String: BendInfo] = [:]
    private var statesByHash: [String: [String: Any]] = [:]
    private var releaseByPatch: [String: Double] = [:]
    private var latestJob: [String: Int] = [:]      // mpe id -> newest job version (older plans stop)
    private let latestLock = NSLock()
    private var manifestVersion: [String: Int] = [:]
    private var waitingForStop = Set<String>()      // hardware jobs held while Logic plays (under latestLock)
    // Hardware previews (render queue)
    private var previewSamples: [String: [PreviewSample]] = [:]    // sound (patch hash) -> samples
    private var previewSound: [String: String] = [:]               // MPE+ id -> its hardware sound
    private var previewFrames: [String: Int] = [:]                 // preview file -> frames (already written)
    private var lastFingerprints: [String: Set<String>] = [:]      // MPE+ id -> clusters of its last plan
    private var recordHandled: [String: Int] = [:]                 // MPE+ id -> "Record now" clicks done

    private var previousSound: [String: String] = [:]              // MPE+ id -> the sound before (its samples)

    /// The samples previews are made from: the synth's current sound when they cover every note, otherwise (its sound
    /// just changed) the previous sound's, so every preview comes from one sound. Second value: from the previous one.
    private func previewList(_ mpe: String, sound: String, plan: RenderPlan) -> ([PreviewSample], Bool) {
        let current = previewSamples[sound] ?? []
        // The current sound as soon as its first sample is in (its "Initialising" is over); until then the previous one
        if readySounds.contains(sound), !current.isEmpty { return (current, false) }
        if let old = previousSound[mpe], old != sound, let list = previewSamples[old], !list.isEmpty { return (list, true) }
        return (current, false)
    }

    private func addSample(_ sample: PreviewSample, sound: String) {
        var list = previewSamples[sound] ?? []
        // One per pitch and velocity range: the longest wins
        if let i = list.firstIndex(where: { $0.pitch == sample.pitch && abs($0.velocity - sample.velocity) <= 16 }) {
            if list[i].noteSec >= sample.noteSec { return }
            list[i] = sample
        } else {
            list.append(sample)
        }
        previewSamples[sound] = list
        if previewSamples.count > 4, let old = previewSamples.keys.first(where: { $0 != sound }) { previewSamples[old] = nil }
    }

    static func shortHash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// The playhead (beats) MPE+ last reported.
    static func logicPlayhead() -> Double {
        let file = URL(fileURLWithPath: "/private/tmp/MPEdrawDrops/helper-v2/transport.json")
        guard let d = try? Data(contentsOf: file), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return 0 }
        return (o["beat"] as? Double) ?? 0
    }

    // MARK: Logic's transport (hardware synths are recorded in real time: only while Logic is stopped)

    /// transport.json, written by MPE+: playing, refreshed every second while it plays.
    static func logicPlaying() -> Bool {
        let file = URL(fileURLWithPath: "/private/tmp/MPEdrawDrops/helper-v2/transport.json")
        guard let d = try? Data(contentsOf: file), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              (o["playing"] as? Bool) == true, let time = o["time"] as? Double else { return false }
        return Date().timeIntervalSince1970 - time < 3
    }

    private func holdUntilStopped(_ job: RenderJob) {
        latestLock.lock(); waitingForStop.insert(job.mpe); latestLock.unlock()
    }

    func start() {
        guard HelperFeatures.renders, timer == nil else { return }
        try? FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: rendersDir, withIntermediateDirectories: true)
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.poll() }
    }

    /// A patch was captured: plan every job again (main thread).
    // MARK: Learn synth (MPE+ Audio)

    /// Learns a hardware synth MPE+ doesn't know (or calibrates a built-in one): who it is, that its sound comes
    /// back, its bend range and how to set it, whether it reports knob moves, whether its sound can be read.
    func learn(track: String, port: String, inputs: [Int], mpe: String?, channel: UInt8?) {
        queue.async { self.runLearn(track: track, port: port, inputs: inputs, mpe: mpe, channel: channel) }
    }

    private func runLearn(track: String, port: String, inputs: [Int], mpe: String?, channel: UInt8?) {
        func status(_ text: String?) {
            DispatchQueue.main.async { MainActor.assumeIsolated { SessionMap.shared.setLearnStatus(track, text) } }
            if let text { EventLog.log("learn \(port): \(text)") }
        }
        // MPE+'s channel (from its last job), and its pop-down: the track's MIDI is held back meanwhile
        var ch = channel ?? 0
        if channel == nil, let mpe, let d = try? Data(contentsOf: jobsDir.appendingPathComponent("\(mpe).json")),
           let job = try? JSONDecoder().decode(RenderJob.self, from: d) {
            ch = UInt8(max(0, min(15, (job.channel ?? 1) - 1)))
        }
        let folder = mpe.map { rendersDir.appendingPathComponent($0, isDirectory: true) }
        func progress(_ phase: String) {
            guard let folder else { return }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let o: [String: Any] = ["active": true, "phase": phase, "done": 0, "total": 0, "passStarted": Date().timeIntervalSince1970,
                                    "passSeconds": 0, "time": Date().timeIntervalSince1970]
            if let d = try? JSONSerialization.data(withJSONObject: o) { try? d.write(to: folder.appendingPathComponent("progress.json"), options: .atomic) }
        }
        defer {
            if let folder { try? FileManager.default.removeItem(at: folder.appendingPathComponent("progress.json")) }
            unmuteLaterIfIdle()
        }
        progress("Learning \(port)…")
        Thread.sleep(forTimeInterval: 0.4)

        status("Saying hello to \(port)…")
        let hello = SynthProfiles.shared.inquiry(port: port)
        var profile = SynthProfiles.shared.profile(forPort: port)
            ?? SynthProfile.generic(name: hello.map { "\($0.name) synth (\(port))" } ?? port, port: port)
        for i in profile.bendControls.indices { profile.bendControls[i].semisAtMin = nil; profile.bendControls[i].semisAtMax = nil }
        profile.workingBend = nil
        SynthProfiles.shared.save(profile, port: port)

        status("Checking its sound comes back on input\(inputs.count > 1 ? "s" : "") \(inputs.map(String.init).joined(separator: "-"))…")
        let player: HardwarePlayer
        do { player = try HardwarePlayer(setup: HardwarePlayer.Setup(midiDestination: port, inputs: inputs, latencyOffsetMs: 0)) } catch {
            status("Couldn't learn it: \(error.localizedDescription).")
            return
        }
        let t = SynthTwin(key: "learn", hardware: player, sampleRate: player.sampleRate)
        t.testChannel = ch
        guard t.waitUntilItSounds(timeout: 2) else {
            status("Couldn't learn it: nothing came back on input\(inputs.count > 1 ? "s" : "") \(inputs.map(String.init).joined(separator: "-")) (MIDI channel \(ch + 1)). Check the cables and the synth's MIDI channel.")
            return
        }

        status("Measuring its pitch bend…")
        let before = t.measureBend()
        let wide = SynthProfiles.shared.widenBend(port: port, channel: ch) { t.measureBend() }
        SynthProfiles.shared.restoreBend(only: port)          // set back right away: renders widen it when they need it
        forgetHardware([port])

        status("Move a knob on \(port) now: listening for 6 seconds…")
        let knobBefore = SynthProfiles.shared.lastActivity(port: port)
        Thread.sleep(forTimeInterval: 6)
        let knobAfter = SynthProfiles.shared.lastActivity(port: port)
        let knobs = knobAfter != nil && knobAfter != knobBefore

        status("Reading its sound…")
        let sound = SynthProfiles.shared.soundHash(port: port)

        profile = SynthProfiles.shared.profile(forPort: port) ?? profile
        profile.transmitsParams = knobs
        profile.learnedAt = Date().timeIntervalSince1970
        SynthProfiles.shared.save(profile, port: port)

        func f(_ v: Double) -> String { String(format: "%g", v) }
        var parts: [String] = []
        if let w = wide, profile.setsBend { parts.append("bend range set to ±\(f(w.up)) while MPE+ uses it (yours: ±\(before.map { f($0.up) } ?? "?"), set back after)") }
        else if let b = before { parts.append("bend range ±\(f(b.up)) (MPE+ follows it)") }
        else { parts.append("its bend range couldn't be heard (use a patch with a clear pitch)") }
        parts.append(sound != nil ? "reads its sound" : (knobs ? "knob moves mean a new sound" : "use Record again after changing its sound"))
        status("Learned \(profile.name): " + parts.joined(separator: "; ") + ".")
        DispatchQueue.main.async { MainActor.assumeIsolated { RenderEngine.shared.patchChanged() } }
        Thread.sleep(forTimeInterval: 0.1)
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
            MainActor.assumeIsolated {
                if SessionMap.shared.trackRecord(track)?.learnStatus?.hasPrefix("Learned") == true { SessionMap.shared.setLearnStatus(track, nil) }
            }
        }
    }

    /// The bend range of these synths was set back (MPE+ closed on them): the next use widens it again.
    func forgetHardware(_ ports: [String]) {
        guard !ports.isEmpty else { return }
        queue.async {
            for p in ports {
                self.twins = self.twins.filter { !$0.key.hasPrefix("hwtwin|\(p)|") }
                self.bendByTwin = self.bendByTwin.filter { !$0.key.hasPrefix("hwtwin|\(p)|") }
            }
        }
    }

    func patchChanged() {
        latestLock.lock(); generation += 1; latestLock.unlock()
        seen = [:]
    }
    private var bounceHandled: [String: Int] = [:]
    /// Jobs not looked at yet (under latestLock): while the render queue is busy with a long hardware run (another
    /// track's samples or recordings), each pass first gives their previews at once (no synth needed).
    private var pendingQuick: [String: (job: RenderJob, context: RenderContext)] = [:]  // MPE+ id -> bounce clicks done (render queue)
    private var bendPending: Set<String> = []       // hardware twins whose bend range isn't measured yet (render queue)
    private var readySounds: Set<String> = []       // sounds sampled for previews (render queue)
    private var samplingNow: Set<String> = []       // MPE+ ids whose sound is being sampled the first time (render queue)
    private var generation = 0                      // bumped when a patch or MPE+ Audio setting changes (under latestLock)

    /// The MPE+ in use is on another track than the sound the synth holds: that track's own sound goes back into
    /// the synth, after whatever the helper is doing with it (render queue: never in the middle of a pass). Main thread.
    private var puttingBack: Set<String> = []
    func putBackSound(_ hash: String, port: String, track: String) {
        guard !puttingBack.contains(port) else { return }
        puttingBack.insert(port)
        queue.async {
            SynthProfiles.shared.loadSound(hash, port: port, track: track)
            DispatchQueue.main.async { self.puttingBack.remove(port) }
        }
    }

    /// The MPE+ in use on a hardware synth changed: jobs are looked at again (the new one's recordings may go on,
    /// the others' wait). Main thread.
    func activeChanged() { seen = [:] }

    /// Render queue, between two passes: the previews of jobs that arrived meanwhile (an edited note plays its new
    /// pitch and bend from the samples at once; its real recording waits its turn).
    private func servePendingPreviews() {
        latestLock.lock()
        let waiting = pendingQuick
        pendingQuick = [:]
        latestLock.unlock()
        for (_, w) in waiting where isCurrent(w.job) { quickPreview(w.job, w.context) }
    }

    private func quickPreview(_ incoming: RenderJob, _ context: RenderContext) {
        guard let hw = context.patch?.hardware, let patchHash = context.patch?.hash else { return }
        let channel = UInt8(max(0, min(15, (incoming.channel ?? 1) - 1)))
        let key = "hwtwin|\(hw.midiDestination)|\(hw.inputs)|ch\(channel)"
        // Only for the sound it has samples of already (a new sound goes the whole way: Initialising)
        guard let bend = bendByTwin[key], previewSound[incoming.mpe] == patchHash, !(previewSamples[patchHash] ?? []).isEmpty else { return }
        var job = incoming
        if context.sharedSynth || context.bounce > (bounceHandled[job.mpe] ?? 0) { job.renderAll = true }
        var planBend = bend
        switch context.method {
        case "varispeed": planBend.twinUp = 0; planBend.twinDown = 0; planBend.tune = nil
        case "tune": if planBend.tune != nil { planBend.twinUp = 0; planBend.twinDown = 0 }
        case "bend": planBend.tune = nil
        default: break
        }
        let sampleRate = context.sampleRate ?? job.sampleRate
        let folder = rendersDir.appendingPathComponent(job.mpe, isDirectory: true)
        let plan = RenderPlan.make(job: job, release: releaseByPatch[patchHash] ?? 1.0, patchHash: patchHash, sampleRate: sampleRate, bend: planBend)
        let done = plan.clusters.filter { (metaFrames(folder, $0.fingerprint) ?? 0) > 0
            && FileManager.default.fileExists(atPath: folder.appendingPathComponent("seg-\($0.fingerprint).f32").path) }
        publish(job, plan, done: done, folder: folder, sampleRate: sampleRate, context: context,
                status: done.count == plan.clusters.count ? "Up to date." : "Previews playing: recorded after the synth's current work.")
        EventLog.log("renders \(job.mpe): edit previewed at once (the synth is busy with another job)")
    }

    /// Main thread: new / changed / removed jobs.
    private func poll() {
        // Hardware jobs held while Logic played: plan them again once it stops
        latestLock.lock()
        let held = waitingForStop
        if !held.isEmpty, !Self.logicPlaying() { waitingForStop = []; for id in held { seen[id] = nil } }
        latestLock.unlock()
        let files = (try? FileManager.default.contentsOfDirectory(at: jobsDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var present = Set<String>()
        for f in files where f.pathExtension == "json" {
            let id = f.deletingPathExtension().lastPathComponent
            present.insert(id)
            // Only for an MPE+ that's actually loaded (an old job of a removed one waits, unread)
            guard MainActor.assumeIsolated({ SessionMap.shared.isLiveMIDI(id) }) else { continue }
            let date = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            guard seen[id] != date else { continue }
            seen[id] = date
            guard let data = try? Data(contentsOf: f), var job = try? JSONDecoder().decode(RenderJob.self, from: data) else { continue }
            latestLock.lock(); job.generation = generation; latestLock.unlock()
            if let track = job.track, !track.isEmpty {
                if job.controlCCs.isEmpty { tracksWithControls.remove(track) } else { tracksWithControls.insert(track) }
            }
            let context = MainActor.assumeIsolated { RenderContext.read(job: job) }
            latestLock.lock(); latestJob[id] = job.version; pendingQuick[id] = (job, context); latestLock.unlock()
            queue.async { self.run(job, context) }
        }
        // Job gone (back to MPE, or the plug-in was removed): its renders go too
        for id in seen.keys where !present.contains(id) {
            seen[id] = nil
            latestLock.lock(); latestJob[id] = nil; latestLock.unlock()
            let folder = rendersDir.appendingPathComponent(id, isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
            EventLog.log("renders: \(id) is back to MPE (or removed) -> its renders are deleted")
        }
    }

    /// Sample players whose copy loads a whole library (memory, sign-in).
    static func isSamplePlayer(_ name: String) -> Bool {
        let n = name.lowercased()
        if n == "play" || n.hasPrefix("play ") { return true }          // EastWest Play
        return ["kontakt", "musio", "spitfire", "bbc symphony", "labs", "opus", "sine player", "uvi workstation", "falcon",
                "omnisphere", "keyscape", "trilian", "hollywood", "cinesamples", "ezkeys", "superior drummer"].contains { n.contains($0) }
    }

    /// Memory macOS can hand out now (free + inactive + purgeable), in GB. Infinity if it can't be read.
    static func availableMemoryGB() -> Double {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        guard result == KERN_SUCCESS else { return .infinity }
        let pages = UInt64(stats.free_count) + UInt64(stats.inactive_count) + UInt64(stats.purgeable_count)
        return Double(pages) * Double(getpagesize()) / 1_000_000_000
    }

    private func isCurrent(_ job: RenderJob) -> Bool {
        latestLock.lock(); defer { latestLock.unlock() }
        return latestJob[job.mpe] == job.version && (job.generation ?? 0) == generation
    }

    // MARK: Render queue

    /// The twin for a patch + sample rate (loaded once), and how it bends (measured once).
    private func twin(for patch: RenderContext.Patch, sampleRate: Double, context: RenderContext, channel: UInt8) -> Result<(SynthTwin, BendInfo), Error> {
        // A hardware synth is one twin whatever its sound (its sound is in the patch hash, for the recordings)
        let key = patch.hardware.map { "hwtwin|\($0.midiDestination)|\($0.inputs)|ch\(channel)" } ?? "\(patch.hash)@\(Int(sampleRate))"
        if let t = twins[key], let b = bendByTwin[key] { return .success((t, b)) }
        if let setup = patch.hardware {
            // Hardware: only synths MPE+ knows (built-in profile, or learned in MPE+ Audio)
            guard SynthProfiles.shared.profile(forPort: setup.midiDestination) != nil else {
                return .failure(NSError(domain: "MPEDraw", code: 6, userInfo: [NSLocalizedDescriptionKey:
                    "MPE+ doesn't know \(setup.midiDestination) yet: click Learn synth in MPE+ Audio"]))
            }
            // Test note, then its bend range: as wide as its profile can set it (set back when MPE+ closes)
            let started = Date()
            let player: HardwarePlayer
            do { player = try HardwarePlayer(setup: setup) } catch { return .failure(error) }
            if abs(player.sampleRate - sampleRate) > 1 {
                EventLog.log("renders: hardware interface runs at \(Int(player.sampleRate)) Hz, Logic's track at \(Int(sampleRate)) Hz")
            }
            let t = SynthTwin(key: key, hardware: player, sampleRate: player.sampleRate)
            t.testChannel = channel
            let port = setup.midiDestination
            t.afterControls = { SynthProfiles.shared.restoreSound(port: port) }
            guard t.waitUntilItSounds(timeout: 1.5) else {
                let why = t.lastHardwareProblem ?? "nothing came back from \(player.destinationName) on input\(setup.inputs.count > 1 ? "s" : "") "
                    + setup.inputs.map(String.init).joined(separator: "-") + " of \(player.deviceName) (MIDI channel \(channel + 1))"
                return .failure(NSError(domain: "MPEDraw", code: 5, userInfo: [NSLocalizedDescriptionKey: why]))
            }
            // Its bend range is measured (and widened) after the first preview sample, not here: "Initialising" only
            // waits for that sample (previews don't bend the synth; the real recordings wait for the measurement)
            let bend = BendInfo(liveUp: nil, liveDown: nil, twinUp: 0, twinDown: 0)
            twins = twins.filter { !$0.key.hasPrefix("hwtwin|\(setup.midiDestination)|") }
            twins[key] = t
            bendByTwin[key] = bend
            bendPending.insert(key)
            EventLog.log("renders: hardware \(player.destinationName) answers on \(player.deviceName) inputs \(setup.inputs) "
                         + "(\(Int(Date().timeIntervalSince(started) * 1000)) ms); bend range measured after the first sample")
            return .success((t, bend))
        }
        guard let state = statesByHash[patch.hash] ?? PatchCapture.loadState(patch.file) else {
            return .failure(NSError(domain: "MPEDraw", code: 3, userInfo: [NSLocalizedDescriptionKey: "the captured patch can't be read"]))
        }
        statesByHash[patch.hash] = state
        let started = Date()
        // Sample players (Kontakt, Musio…) load their whole library again in the copy: only with room for it
        let name = context.instrument ?? "the synth"
        let sampler = Self.isSamplePlayer(name)
        let freeBefore = Self.availableMemoryGB()
        if freeBefore < (sampler ? 3 : 1) {
            return .failure(NSError(domain: "MPEDraw", code: 7, userInfo: [NSLocalizedDescriptionKey: String(format:
                "not enough free memory for a second copy of %@ (%.1f GB free%@). Close other apps or plug-ins, then edit a note to try again",
                name, freeBefore, sampler ? ", a sample player needs about 3 GB" : "")]))
        }
        switch SynthTwin.load(component: patch.component, state: state, sampleRate: sampleRate, key: key) {
        case .failure(let error):
            return .failure(error)
        case .success(let t):
            // 0. Sample-based instruments need a moment to load
            guard t.waitUntilItSounds(timeout: sampler ? 45 : 30) else {
                let why = sampler
                    ? "its private copy stays silent: the instrument or library didn't load there. Make sure \(name) is signed in / authorised in its own app (Native Access, the Musio app…), that the patch has an instrument loaded, then click Fetch patch again"
                    : "its private copy stays silent (it may need authorising in another app, or the patch makes no sound)"
                return .failure(NSError(domain: "MPEDraw", code: 4, userInfo: [NSLocalizedDescriptionKey: why]))
            }
            let used = freeBefore - Self.availableMemoryGB()
            EventLog.log("renders: \(name)'s private copy makes sound after \(Int(Date().timeIntervalSince(started) * 1000)) ms"
                         + (used > 0.5 ? String(format: ", about %.1f GB of memory", used) : ""))
            // 1. The patch as captured = what Logic's synth does live
            let params = t.bendSettings()
            let live = t.measureBend()
            var liveUp = live?.up, liveDown = live?.down
            if live == nil, !params.isEmpty {      // no clear pitch: trust the parameters
                liveUp = params.first { $0.name.lowercased().contains("down") == false }?.value
                liveDown = params.first { $0.name.lowercased().contains("down") }?.value ?? liveUp
            }
            // 2. The twin, as wide as it goes
            var twinUp = liveUp ?? 0, twinDown = liveDown ?? 0
            if t.setBendRange(Self.twinTarget), let wide = t.measureBend() {
                twinUp = wide.up; twinDown = wide.down
            } else if live == nil, params.isEmpty {
                twinUp = 0; twinDown = 0              // can't tell, and nothing to set: varispeed is safe
            }
            var bend = BendInfo(liveUp: liveUp, liveDown: liveDown, twinUp: twinUp, twinDown: twinDown)
            // No pitch bend: a tuning control moved along the curve beats varispeed (the synth's own sound)
            if !bend.canBend, HelperFeatures.tuneMethod { bend.tune = t.findTune() }
            twins = twins.filter { !$0.key.hasPrefix(patch.hash) }
            twins[key] = t
            bendByTwin[key] = bend
            func n(_ v: Double?) -> String { v.map { String(format: "%g", $0) } ?? "?" }
            EventLog.log("renders: twin of \(name) loaded in \(Int(Date().timeIntervalSince(started) * 1000)) ms; "
                         + "bend live +\(n(liveUp))/−\(n(liveDown)) (params: \(params.map { "\($0.name) \(n($0.value))" }.joined(separator: ", "))), "
                         + "renders +\(n(twinUp))/−\(n(twinDown)) -> \(bend.method)")
            return .success((t, bend))
        }
    }

    private func run(_ incoming: RenderJob, _ context: RenderContext) {
        guard isCurrent(incoming) else { return }
        latestLock.lock(); pendingQuick[incoming.mpe] = nil; latestLock.unlock()
        // Hardware: every note recorded when the synth is shared with other tracks (it holds one sound at a time, so
        // no note can play live on it), or while a bounce is asked for
        var adjusted = incoming
        if context.patch?.hardware != nil, context.sharedSynth || context.bounce > (bounceHandled[incoming.mpe] ?? 0) { adjusted.renderAll = true }
        let job = adjusted
        let t0 = Date()
        let folder = rendersDir.appendingPathComponent(job.mpe, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sampleRate = context.sampleRate ?? job.sampleRate
        let patchHash = context.patch?.hash ?? "none"
        let release = releaseByPatch[patchHash] ?? 1.0

        // The synth, and how it bends (live and in renders)
        var twin: SynthTwin?
        var bend: BendInfo?
        var loadProblem: String?
        let jobChannel = UInt8(max(0, min(15, (job.channel ?? 1) - 1)))
        // Hardware: MPE+ shows the progress and holds the track's MIDI back until it's done (playback can't
        // reach the synth while it's being recorded)
        let hardware = context.patch?.hardware != nil
        if hardware, let old = previewSound[job.mpe], old != patchHash, previewSamples[old] != nil {
            previousSound[job.mpe] = old         // its sound changed: previews keep using the previous one meanwhile
            EventLog.log("renders \(job.mpe): the synth's sound changed -> previews from the previous sound until it's sampled again")
        }
        previewSound[job.mpe] = hardware ? patchHash : nil
        // First sampling of this sound (MPE+ just opened, or the patch was tweaked): MPE+ shows "Initialising"
        // and holds all its MIDI, so it goes ahead even while Logic plays
        let initial = hardware && !readySounds.contains(patchHash)
        // The pop-down (and MPE+ holding the track's MIDI back) only while the synth is actually used: an edit that
        // needs no recording doesn't interrupt what's playing
        if let hw = context.patch?.hardware, twins["hwtwin|\(hw.midiDestination)|\(hw.inputs)|ch\(jobChannel)"] == nil,
           initial || !Self.logicPlaying(), !(context.recordPolicy == "manual" && context.recordRequest == (recordHandled[job.mpe] ?? 0)) {
            writeProgress(job, folder: folder, phase: "Listening to \(context.instrument ?? "the synth")…", done: 0, total: 0, passSeconds: 0)
        }
        defer { if hardware { clearProgress(job, folder: folder) } }
        // A hardware synth isn't played at all (not even test notes) against the recording policy
        if let hw = context.patch?.hardware, twins["hwtwin|\(hw.midiDestination)|\(hw.inputs)|ch\(jobChannel)"] == nil {
            if context.recordPolicy == "manual", context.recordRequest == (recordHandled[job.mpe] ?? 0) {
                publishStatusOnly(job, folder: folder, sampleRate: sampleRate, context: context, status: "Click Record now to record the synth.")
                return
            }
            if Self.logicPlaying(), !initial || context.recordPolicy == "stopped" {   // its test notes would interrupt playback: once Logic stops
                holdUntilStopped(job)
                publishStatusOnly(job, folder: folder, sampleRate: sampleRate, context: context, status: "Recorded when Logic stops.")
                return
            }
        }
        if let patch = context.patch {
            switch self.twin(for: patch, sampleRate: sampleRate, context: context, channel: jobChannel) {
            case .success(let (t, b)):
                twin = t; bend = b
                if let track = context.track { Self.publishBend(b, track: track) }
            case .failure(let error):
                loadProblem = "Couldn't load \(context.instrument ?? "the synth") for rendering (\(error.localizedDescription))."
            }
        }

        // The method chosen in MPE+ Audio (Automatic: the best one the synth allows)
        var planBend = bend
        switch context.method {
        case "varispeed": planBend?.twinUp = 0; planBend?.twinDown = 0; planBend?.tune = nil
        case "tune": if planBend?.tune != nil { planBend?.twinUp = 0; planBend?.twinDown = 0 }
        case "bend": planBend?.tune = nil
        default: break
        }
        if let b = bend, let pb = planBend, b != pb {
            EventLog.log("renders \(job.mpe): method chosen in MPE Draw Audio: \(context.method ?? "auto") -> \(pb.method)")
        }
        let plan = RenderPlan.make(job: job, release: release, patchHash: patchHash, sampleRate: sampleRate, bend: planBend)
        let toRender = plan.clusters.reduce(0) { $0 + $1.notes.count }
        let varispeedCount = plan.clusters.filter(\.varispeed).count
        var done: [RenderPlan.Cluster] = []
        var missing: [RenderPlan.Cluster] = []
        for c in plan.clusters {
            if (metaFrames(folder, c.fingerprint) ?? 0) == 0, let kept = context.projectRenders {
                // Rendered in an earlier session: kept in the project
                for ext in ["f32", "json"] {
                    try? FileManager.default.copyItem(at: kept.appendingPathComponent("seg-\(c.fingerprint).\(ext)"),
                                                      to: folder.appendingPathComponent("seg-\(c.fingerprint).\(ext)"))
                }
            }
            if (metaFrames(folder, c.fingerprint) ?? 0) > 0,
               FileManager.default.fileExists(atPath: folder.appendingPathComponent("seg-\(c.fingerprint).f32").path) { done.append(c) } else { missing.append(c) }
        }
        EventLog.log("renders \(job.track ?? job.mpe): \(job.notes.count) notes -> \(plan.passes) pass\(plan.passes == 1 ? "" : "es"), "
                     + "\(plan.liveCount) live, \(toRender) to render in \(plan.clusters.count) cluster(s) (\(varispeedCount) by varispeed, "
                     + "\(done.count) already rendered)\(job.renderAll == true ? ", render every note" : ""); planned in \(Int(Date().timeIntervalSince(t0) * 1000)) ms")

        guard !plan.clusters.isEmpty || hardware else {
            publish(job, plan, done: [], folder: folder, sampleRate: sampleRate, context: context,
                    status: plan.liveCount > 0 ? "No clashes: every note plays live." : "No notes yet.")
            return
        }
        guard context.patch != nil else {
            publish(job, plan, done: done, folder: folder, sampleRate: sampleRate, context: context,
                    status: "\(toRender) note\(toRender == 1 ? "" : "s") to render: capture the synth's patch in MPE+ Audio.")
            return
        }
        guard let twin, let renderBend = planBend else {
            publish(job, plan, done: done, folder: folder, sampleRate: sampleRate, context: context, status: loadProblem ?? "Couldn't load the synth.")
            return
        }
        publish(job, plan, done: done, folder: folder, sampleRate: sampleRate, context: context,
                status: missing.isEmpty ? "Up to date." : "Rendering \(missing.count) cluster\(missing.count == 1 ? "" : "s")…")
        guard !missing.isEmpty || twin.isHardware else { return }

        var longestTail = 0.0
        typealias Pass = (samples: [Float], frames: Int, tail: Double)
        var waitingForPreviews = false
        var yieldedToActive = false
        func yieldStatus() {
            publish(job, plan, done: done, folder: folder, sampleRate: sampleRate, context: context,
                    status: "Previews playing: recorded when this track's MPE+ is in use (or none is open).")
            EventLog.log("renders \(job.mpe): the synth is in use by another track's MPE Draw -> recordings wait")
        }
        /// Every note has something to play while the synth records: a recording, or a preview it can be made from
        func covered() -> Bool {
            let (list, _) = previewList(job.mpe, sound: patchHash, plan: plan)
            return HardwarePreview.covers(list, plan.streams)
        }
        func waitForStop() {
            holdUntilStopped(job)
            publish(job, plan, done: done, folder: folder, sampleRate: sampleRate, context: context,
                    status: "Recorded when Logic stops (the notes play live meanwhile).")
            EventLog.log("renders \(job.mpe): Logic plays and not every note has a preview yet -> recorded when it stops")
        }
        /// MPE+ Audio actually plays every note from previews now (its playing.json): MPE+ holds all its MIDI,
        /// so the synth is free while Logic plays. Until that switch has happened (at a quiet moment), the live notes
        /// still go to the synth: a pass then would cut them (popping notes) and record them.
        func previewApplied() -> Bool {
            guard let d = try? Data(contentsOf: folder.appendingPathComponent("playing.json")),
                  let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return false }
            return (o["mode"] as? String) == "preview"
        }
        // One pass on the synth. Hardware: Logic starting or stopping during a pass sends its reset messages straight
        // to the synth's port (they cut the notes): that pass is recorded again (up to 3 times)
        func pass(_ body: (() -> Bool) -> Pass?) -> Pass? {
            if twin.isHardware {
                // MPE+ needs a moment to hold the track's MIDI back before the first pass
                let wait = 0.35 - Date().timeIntervalSince(progressSince[job.mpe] ?? .distantPast)
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            }
            servePendingPreviews()
            if let hw = context.patch?.hardware, let track = context.track {
                // The synth belongs to the track whose MPE+ is in use: another track's pass waits (its first
                // samples excepted: without them it can't play at all)
                if let active = SynthProfiles.shared.active(port: hw.midiDestination), active != track, readySounds.contains(patchHash) {
                    yieldedToActive = true
                    return nil
                }
                // Its own sound back first (the synth may have been given to another track since the last pass)
                if let sound = context.sound, SynthProfiles.shared.currentSound(port: hw.midiDestination) != sound {
                    SynthProfiles.shared.loadSound(sound, port: hw.midiDestination, track: track)
                }
            }
            var result: Pass?
            for attempt in 0..<3 {
                // Logic playing: only if every note has something to play while the synth is busy (a preview or a
                // recording); otherwise this waits until Logic stops and the notes keep playing live meanwhile
                if twin.isHardware, Self.logicPlaying(), !initial {
                    // Give MPE+ Audio a moment to switch to previews (published just before), then only if it did
                    var waited = 0.0
                    while waited < 2.5, !previewApplied(), Self.logicPlaying(), isCurrent(job) { Thread.sleep(forTimeInterval: 0.1); waited += 0.1 }
                    if Self.logicPlaying(), !previewApplied() || !covered() {
                        waitingForPreviews = true
                        return nil
                    }
                }
                let wasPlaying = Self.logicPlaying()
                var transportMoved = false
                var sawPlaying = wasPlaying
                let stop: () -> Bool = {
                    if !self.isCurrent(job) { return true }
                    // Only a stop sends reset messages to the synth's port (they cut its notes); a start doesn't touch it
                    guard twin.isHardware else { return false }
                    let playing = Self.logicPlaying()
                    // Logic started and nothing covers the notes: the synth is needed live right now, this pass gives way
                    if playing, !sawPlaying, !initial, !covered() || !previewApplied() { waitingForPreviews = true; return true }
                    if playing { sawPlaying = true }
                    if sawPlaying, !playing { transportMoved = true; return true }
                    return false
                }
                result = body(stop)
                if waitingForPreviews { return nil }
                guard transportMoved, isCurrent(job) else { break }
                if context.recordPolicy == "stopped", Self.logicPlaying() { result = nil; holdUntilStopped(job); break }
                result = nil
                EventLog.log("renders \(job.mpe): Logic stopped during a hardware pass -> recording it again (\(attempt + 1))")
                if attempt == 2 { waitingForPreviews = true }      // still interrupted: once Logic stays stopped
                Thread.sleep(forTimeInterval: 0.3)
            }
            return result
        }

        // Recording policy (MPE+ Audio): only while Logic is stopped, or only on "Record now"
        if twin.isHardware {
            if context.recordPolicy == "manual", context.recordRequest == (recordHandled[job.mpe] ?? 0) {
                let left = missing.reduce(0) { $0 + $1.notes.count }
                publish(job, plan, done: done, folder: folder, sampleRate: sampleRate, context: context,
                        status: "\(left) note\(left == 1 ? "" : "s") to record: click Record now.")
                return
            }
            if context.recordPolicy == "stopped", Self.logicPlaying() {
                holdUntilStopped(job)
                publish(job, plan, done: done, folder: folder, sampleRate: sampleRate, context: context,
                        status: "Recorded when Logic stops.")
                return
            }
            recordHandled[job.mpe] = context.recordRequest
        }

        if twin.isHardware {
            // What you just edited first, then what's nearest the playhead
            let previous = lastFingerprints[job.mpe] ?? []
            let playhead = Self.logicPlayhead()
            missing.sort { x, y in
                let nx = !previous.contains(x.fingerprint), ny = !previous.contains(y.fingerprint)
                if nx != ny { return nx }
                return abs(x.startSec * job.tempo / 60 - playhead) < abs(y.startSec * job.tempo / 60 - playhead)
            }
            lastFingerprints[job.mpe] = Set(plan.clusters.map(\.fingerprint))
            // The synth needed for this track: its own sound back in it first (several tracks can share one synth)
            if let hw = context.patch?.hardware, let sound = context.sound, let track = context.track {
                let samplesLeft = !HardwarePreview.samplingPlan(notes: plan.streams.map(\.note.pitch),
                                                                have: (previewSamples[patchHash] ?? []).filter { $0.noteSec >= 2.9 }.map(\.pitch)).isEmpty
                let bendLeft = bendPending.contains("hwtwin|\(hw.midiDestination)|\(hw.inputs)|ch\(jobChannel)")
                let othersTurn = SynthProfiles.shared.active(port: hw.midiDestination).map { $0 != track } ?? false
                if othersTurn, readySounds.contains(patchHash), !missing.isEmpty || samplesLeft || bendLeft { yieldStatus(); return }
                if !missing.isEmpty || samplesLeft || bendLeft, SynthProfiles.shared.currentSound(port: hw.midiDestination) != sound {
                    if Self.logicPlaying(), !initial, !previewApplied() { waitForStop(); return }
                    if !SynthProfiles.shared.loadSound(sound, port: hw.midiDestination, track: track) {
                        EventLog.log("renders \(job.mpe): \(track)'s own sound was never read: recorded with the synth's current one")
                    }
                } else if SynthProfiles.shared.currentSound(port: hw.midiDestination) == sound {
                    SynthProfiles.shared.setOwner(port: hw.midiDestination, track: track)
                }
            }
            // Samples for the previews: taken once per sound over the notes' whole range (later edits don't need any),
            // at the notes' usual velocity; the ones nearest the notes first, so previews play as soon as possible
            let velocities = plan.streams.map(\.note.velocity).sorted()
            let velocity = velocities.isEmpty ? 100 : velocities[velocities.count / 2]
            let needed: [(pitch: Int, velocity: Int)] = HardwarePreview.samplingPlan(
                notes: plan.streams.map(\.note.pitch), have: (previewSamples[patchHash] ?? []).filter { $0.noteSec >= 2.9 }.map(\.pitch)
            ).map { (pitch: $0, velocity: velocity) }
            if initial { samplingNow.insert(job.mpe) }
            defer { samplingNow.remove(job.mpe) }
            for (k, need) in needed.enumerated() {
                guard isCurrent(job) else { return }
                if Self.logicPlaying(), !covered(), !initial { waitForStop(); return }   // while playing: only with previews to play
                // "Initialising": the samples near the notes (3 s held, release up to 2 s), until every note has one within
                // 3 semitones; then the previews play and the rest of the range is sampled in the background (longer)
                let first = !readySounds.contains(patchHash)
                let seconds = first ? 3.0 : 3.5, tailCap = first ? 2.0 : 6.0
                writeProgress(job, folder: folder, phase: first ? "Sampling \(context.instrument ?? "the synth")" : "Sampling \(context.instrument ?? "the synth") in the background",
                              done: k, total: needed.count, passSeconds: seconds + min(tailCap, 1.5))
                guard let r = pass({ stop in twin.renderFlat(pitch: need.pitch, velocity: need.velocity, seconds: seconds, channel: jobChannel,
                                                             maxTail: tailCap, cancelled: stop) }),
                      r.frames > 0 else {
                    if yieldedToActive { yieldStatus(); return }
                    if waitingForPreviews { waitForStop(); return }
                    continue
                }
                addSample(PreviewSample(pitch: need.pitch, velocity: need.velocity, noteSec: seconds, rate: twin.rate, samples: r.samples), sound: patchHash)
                let pitches = plan.streams.map(\.note.pitch)
                let near = (previewSamples[patchHash] ?? []).map(\.pitch)
                if first, pitches.allSatisfy({ p in near.contains { abs($0 - p) <= 3 } }) {
                    readySounds.insert(patchHash)
                    if readySounds.count > 16 { readySounds = [patchHash] }
                    samplingNow.remove(job.mpe)
                    EventLog.log("renders \(job.mpe): \(near.count) sample(s) near the notes -> previews play, the rest sampled in the background")
                    // Its bend range next (live notes and recordings need it), then the rest of the samples
                    if let hw = context.patch?.hardware, bendPending.contains("hwtwin|\(hw.midiDestination)|\(hw.inputs)|ch\(jobChannel)") { break }
                }
                publish(job, plan, done: done, folder: folder, sampleRate: sampleRate, context: context,
                        status: "Sampling \(context.instrument ?? "the synth") for previews (\(k + 1) of \(needed.count))…")
            }
            if !needed.isEmpty { EventLog.log("renders \(job.mpe): \(needed.count) sample(s) taken for previews") }
            guard isCurrent(job) else { return }
            if !(previewSamples[patchHash] ?? []).isEmpty {
                readySounds.insert(patchHash)
                samplingNow.remove(job.mpe)
                if readySounds.count > 16 { readySounds = [patchHash] }
            }
            clearProgress(job, folder: folder)
            publish(job, plan, done: done, folder: folder, sampleRate: sampleRate, context: context,
                    status: missing.isEmpty ? "Up to date." : "Previews playing: recording \(missing.count) cluster\(missing.count == 1 ? "" : "s")…")
        }

        // Hardware: its bend range, measured once the samples are in (the plan depends on it: planned again after)
        if twin.isHardware, let hw = context.patch?.hardware {
            let key = "hwtwin|\(hw.midiDestination)|\(hw.inputs)|ch\(jobChannel)"
            if bendPending.contains(key) {
                guard isCurrent(job) else { return }
                if let active = SynthProfiles.shared.active(port: hw.midiDestination), let track = context.track, active != track,
                   readySounds.contains(patchHash) { yieldStatus(); return }
                // Its test notes need the synth to itself: while Logic plays, only once every note plays from previews
                publish(job, plan, done: done, folder: folder, sampleRate: sampleRate, context: context, status: "Measuring the synth's bend range…")
                var waited = 0.0
                while waited < 2.5, Self.logicPlaying(), !previewApplied(), isCurrent(job) { Thread.sleep(forTimeInterval: 0.1); waited += 0.1 }
                if Self.logicPlaying(), !previewApplied() { waitForStop(); return }
                writeProgress(job, folder: folder, phase: "Measuring \(context.instrument ?? "the synth")'s bend range", done: 0, total: 0, passSeconds: 0)
                var range = SynthProfiles.shared.widenBend(port: hw.midiDestination, channel: jobChannel) { twin.measureBend() }
                if let k = SynthProfiles.shared.profile(forPort: hw.midiDestination)?.bendScale, let r = range {
                    range = (up: (r.up * k).rounded(), down: (r.down * k).rounded())     // corrected by its own recordings
                }
                bendPending.remove(key)
                let b = BendInfo(liveUp: range?.up, liveDown: range?.down, twinUp: range?.up ?? 0, twinDown: range?.down ?? 0)
                bendByTwin[key] = b
                if let track = context.track { Self.publishBend(b, track: track) }
                EventLog.log("renders: \(hw.midiDestination) bend +\(range.map { String(format: "%g", $0.up) } ?? "?")/−\(range.map { String(format: "%g", $0.down) } ?? "?") -> \(b.method)")
                clearProgress(job, folder: folder)
                if isCurrent(job) { run(job, context) }
                return
            }
        }

        // Hardware: the real recordings wait until the edits have settled (previews play meanwhile)
        if twin.isHardware, !missing.isEmpty {
            let age = Date().timeIntervalSince1970 - Double(job.version) / 1000
            let settle = 6.0
            if age >= 0, age < settle {
                clearProgress(job, folder: folder)
                publish(job, plan, done: done, folder: folder, sampleRate: sampleRate, context: context,
                        status: "Previews playing: recorded once your edits settle.")
                queue.asyncAfter(deadline: .now() + settle - age + 0.1) { [weak self] in
                    guard let self, self.isCurrent(job) else { return }
                    self.run(job, context)
                }
                return
            }
        }

        for (i, cluster) in missing.enumerated() {
            guard isCurrent(job) else { EventLog.log("renders \(job.mpe): newer notes arrived -> re-planning"); return }
            let started = Date()
            if twin.isHardware, Self.logicPlaying(), !covered() { waitForStop(); return }
            if twin.isHardware {
                writeProgress(job, folder: folder, phase: "Recording \(context.instrument ?? "the synth")", done: i, total: missing.count,
                              passSeconds: max(cluster.tailSec, cluster.endSec) - cluster.startSec + 0.6)
            }
            let result = pass { stop in
                if cluster.tune, let tune = renderBend.tune {
                    return twin.renderTune(plan.streams[cluster.notes[0]], job: job, tune: tune, cancelled: stop)
                } else if cluster.varispeed {
                    return twin.renderVarispeed(plan.streams[cluster.notes[0]], job: job, cancelled: stop)
                }
                return twin.render(cluster, plan: plan, job: job, bend: renderBend, cancelled: stop)
            }
            guard let result, result.frames > 0 else {
                if !isCurrent(job) { return }
                if yieldedToActive { yieldStatus(); return }
                if waitingForPreviews { waitForStop(); return }
                if twin.isHardware, context.recordPolicy == "stopped", Self.logicPlaying() {
                    holdUntilStopped(job)
                    publish(job, plan, done: done, folder: folder, sampleRate: sampleRate, context: context, status: "Recorded when Logic stops.")
                    return
                }
                if twin.isHardware, let why = twin.lastHardwareProblem {
                    publish(job, plan, done: done, folder: folder, sampleRate: sampleRate, context: context, status: "Hardware synth: \(why).")
                    return
                }
                EventLog.log("renders \(job.mpe): cluster \(cluster.fingerprint) failed to render")
                continue
            }
            // A hardware synth recorded at its interface's rate: converted to the project's if they differ
            var audio = result.samples, audioFrames = result.frames
            if twin.isHardware, abs(twin.rate - sampleRate) > 1 {
                (audio, audioFrames) = HardwarePreview.resample(audio, frames: audioFrames, from: twin.rate, to: sampleRate)
            }
            // Hardware, a bent note on the synth's own pitch bend: did it bend as far as planned? A wrong bend range
            // (a bad measurement) shows here: the range is corrected (and kept), and the notes recorded again
            if twin.isHardware, cluster.notes.count == 1, !cluster.varispeed, !cluster.tune, let hw = context.patch?.hardware,
               let reference = (previewSamples[patchHash] ?? []).filter({ !$0.flattened })
                   .min(by: { abs($0.pitch - plan.streams[cluster.notes[0]].note.pitch) < abs($1.pitch - plan.streams[cluster.notes[0]].note.pitch) }),
               let offset = Self.tuningOffset(reference),
               let check = Self.bendCheck(audio, frames: audioFrames, rate: sampleRate, stream: plan.streams[cluster.notes[0]], offset: offset) {
                let ratio = check.measured / check.expected
                let key = "hwtwin|\(hw.midiDestination)|\(hw.inputs)|ch\(jobChannel)"
                if abs(check.measured - check.expected) > 0.35, ratio > 0.2, ratio < 3, var b = bendByTwin[key], b.twinUp > 0 {
                    let up = (b.twinUp * ratio).rounded(), down = (b.twinDown * ratio).rounded()
                    EventLog.log(String(format: "renders: %@ bent %.2f instead of %.2f semitones -> its bend range is really +%.0f/−%.0f (not +%.0f/−%.0f): recorded again",
                                        hw.midiDestination, check.measured, check.expected, up, down, b.twinUp, b.twinDown))
                    if var p = SynthProfiles.shared.profile(forPort: hw.midiDestination) {
                        p.bendScale = (p.bendScale ?? 1) * up / max(1, b.twinUp)
                        SynthProfiles.shared.save(p, port: hw.midiDestination)
                    }
                    b.twinUp = up; b.twinDown = down
                    b.liveUp = up; b.liveDown = down
                    bendByTwin[key] = b
                    if let track = context.track { Self.publishBend(b, track: track) }
                    previewSamples[patchHash]?.removeAll { $0.flattened }       // made from recordings that bent wrong
                    if isCurrent(job) { run(job, context) }
                    return
                }
                EventLog.log(String(format: "renders %@: bend check ok (%.2f for %.2f semitones)", job.mpe, check.measured, check.expected))
            }
            let data = audio.withUnsafeBufferPointer { Data(buffer: $0) }
            try? data.write(to: folder.appendingPathComponent("seg-\(cluster.fingerprint).f32"), options: .atomic)
            let meta: [String: Any] = ["frames": audioFrames, "startSec": cluster.startSec]
            if let m = try? JSONSerialization.data(withJSONObject: meta) {
                try? m.write(to: folder.appendingPathComponent("seg-\(cluster.fingerprint).json"), options: .atomic)
                // Kept in the project too, so the next session doesn't render it again
                if let kept = context.projectRenders {
                    try? FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
                    try? data.write(to: kept.appendingPathComponent("seg-\(cluster.fingerprint).f32"), options: .atomic)
                    try? m.write(to: kept.appendingPathComponent("seg-\(cluster.fingerprint).json"), options: .atomic)
                }
            }
            if !cluster.varispeed && !cluster.tune { longestTail = max(longestTail, result.tail) }
            if twin.isHardware, cluster.notes.count == 1, !cluster.varispeed, !cluster.tune,
               let flat = HardwarePreview.flatten(audio, frames: audioFrames, rate: sampleRate, stream: plan.streams[cluster.notes[0]]) {
                addSample(flat, sound: patchHash)
            }
            done.append(cluster)
            let secs = Double(audioFrames) / sampleRate
            EventLog.log(String(format: "renders \(job.mpe): cluster %ld/%ld (%ld notes%@, %.2f s of audio) in %ld ms",
                                i + 1, missing.count, cluster.notes.count, cluster.tune ? ", tuning control" : (cluster.varispeed ? ", varispeed" : ""), secs,
                                Int(Date().timeIntervalSince(started) * 1000)))
            let left = missing.count - i - 1
            publish(job, plan, done: done, folder: folder, sampleRate: sampleRate, context: context,
                    status: left == 0 ? "Up to date." : "Rendering \(left) cluster\(left == 1 ? "" : "s")…")
        }
        // Everything rendered: the project keeps only what this plan uses
        if done.count == plan.clusters.count, isCurrent(job), let kept = context.projectRenders {
            let used = Set(plan.clusters.map(\.fingerprint))
            for f in (try? FileManager.default.contentsOfDirectory(at: kept, includingPropertiesForKeys: nil)) ?? [] {
                let name = f.deletingPathExtension().lastPathComponent
                if name.hasPrefix("seg-"), !used.contains(String(name.dropFirst(4))) { try? FileManager.default.removeItem(at: f) }
            }
        }
        // The synth's real release: next plans use it (longer tails = more notes that clash)
        if longestTail > 0 {
            let old = releaseByPatch[patchHash] ?? 1.0
            let measured = min(8, max(0.15, longestTail + 0.05))
            if measured > old * 1.2 || measured < old * 0.6 {
                releaseByPatch[patchHash] = measured
                EventLog.log(String(format: "renders: %@'s release measured at %.2f s (was %.2f) -> planning again", context.instrument ?? "synth", measured, old))
                if isCurrent(job) { run(job, context) }
            }
        }
    }

    /// How the track's synth bends, for MPE+ (scales its live bends) and MPE+ Audio (shows it).
    private static func publishBend(_ b: BendInfo, track: String) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                SessionMap.shared.updateTrack(track) {
                    $0.liveBendUp = b.liveUp
                    $0.liveBendDown = b.liveDown
                    $0.renderBendUp = b.twinUp
                    $0.renderBendDown = b.twinDown
                    $0.bendMethod = b.method
                    $0.methods = ["varispeed"] + (b.canBend ? ["bend"] : []) + (b.tune != nil ? ["tune"] : [])
                    $0.tuneName = b.tune?.name
                }
            }
        }
    }

    /// renders/<id>/progress.json: a hardware synth being recorded (MPE+ shows it and holds its MIDI back;
    /// MPE+ Audio holds the renders). `passStarted` + `passSeconds` let the bar move during a pass.
    private var progressSince: [String: Date] = [:]      // MPE+ id -> its pop-down appeared (render queue)

    /// The synth's live sound comes back once nothing has used it for a moment (its last release has died away).
    private func unmuteLaterIfIdle() {
        queue.asyncAfter(deadline: .now() + 0.6) {
            if self.progressSince.isEmpty { LiveInput.shared.muted = false }
        }
    }

    private func writeProgress(_ job: RenderJob, folder: URL, phase: String, done: Int, total: Int, passSeconds: Double) {
        if progressSince[job.mpe] == nil { progressSince[job.mpe] = Date() }
        let o: [String: Any] = ["active": true, "phase": phase, "done": done, "total": total,
                                "passStarted": Date().timeIntervalSince1970, "passSeconds": passSeconds,
                                "time": Date().timeIntervalSince1970]
        if let d = try? JSONSerialization.data(withJSONObject: o) {
            try? d.write(to: folder.appendingPathComponent("progress.json"), options: .atomic)
        }
    }

    private func clearProgress(_ job: RenderJob, folder: URL) {
        progressSince[job.mpe] = nil
        unmuteLaterIfIdle()
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("progress.json"))
    }

    /// Status only, before a plan (hardware waiting for Logic to stop): the previous manifest keeps its segments.
    private func publishStatusOnly(_ job: RenderJob, folder: URL, sampleRate: Double, context: RenderContext, status: String) {
        let file = folder.appendingPathComponent("manifest.json")
        var m = ((try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [
            "track": job.track ?? "", "jobVersion": job.version, "tempo": job.tempo, "sampleRate": sampleRate,
            "rendered": [String](), "segments": [[String: Any]](), "passes": 0, "liveNotes": job.notes.count, "renderedNotes": 0,
        ]
        let version = (manifestVersion[job.mpe] ?? 0) + 1
        manifestVersion[job.mpe] = version
        m["version"] = version
        m["status"] = status
        m["audioLinked"] = context.audioLinked
        if let data = try? JSONSerialization.data(withJSONObject: m, options: [.prettyPrinted]) {
            try? data.write(to: file, options: .atomic)
        }
    }

    private func metaFrames(_ folder: URL, _ fingerprint: String) -> Int? {
        guard let d = try? Data(contentsOf: folder.appendingPathComponent("seg-\(fingerprint).json")),
              let m = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return nil }
        return m["frames"] as? Int
    }

    /// renders/<id>/manifest.json: which notes are rendered (held back by MPE+) and the audio for them.
    private func publish(_ job: RenderJob, _ plan: RenderPlan, done: [RenderPlan.Cluster], folder: URL, sampleRate: Double,
                         context: RenderContext, status: String) {
        guard isCurrent(job) else { return }
        let version = (manifestVersion[job.mpe] ?? 0) + 1
        manifestVersion[job.mpe] = version
        var rendered: [String] = []
        var segments: [[String: Any]] = []
        var held: [[String: Any]] = []
        var previews = 0
        var previewNotes: [String] = []
        var mode = "real"
        var soundChanged = false
        func recordedSegments() {
            for c in done {
                guard let frames = metaFrames(folder, c.fingerprint), frames > 0 else { continue }
                rendered += c.notes.map { plan.streams[$0].note.key }
                segments.append(["file": "seg-\(c.fingerprint).f32", "startBeat": c.startSec * job.tempo / 60, "frames": frames])
            }
        }
        // Hardware: every note from the same source, and the fastest one until everything is recorded.
        // All recorded (same sound): the recordings + the live notes on the synth. Otherwise, as soon as the samples cover
        // every note: every note from previews, the live ones too (MPE+ holds its MIDI back the whole time, the synth
        // is free to be recorded meanwhile). No samples yet: every note live.
        if let sound = previewSound[job.mpe] {
            // "All recorded" also means the helper has nothing left to do on the synth (samples, bend range): until
            // then it's in use in the background, so the live notes can't go to it (they'd cut its passes and pop)
            let jobChannel = UInt8(max(0, min(15, (job.channel ?? 1) - 1)))
            let bendLeft = context.patch?.hardware.map { bendPending.contains("hwtwin|\($0.midiDestination)|\($0.inputs)|ch\(jobChannel)") } ?? false
            let gridLeft = !HardwarePreview.samplingPlan(notes: plan.streams.map(\.note.pitch),
                                                         have: (previewSamples[sound] ?? []).filter { $0.noteSec >= 2.9 }.map(\.pitch)).isEmpty
            let allRecorded = done.count == plan.clusters.count && !bendLeft && !gridLeft
            let (list, fromPrevious) = previewList(job.mpe, sound: sound, plan: plan)
            soundChanged = fromPrevious
            func previewFile(_ name: String, _ make: () -> [Float]) -> Int {
                if let f = previewFrames[name], FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) { return f }
                let audio = make()
                let data = audio.withUnsafeBufferPointer { Data(buffer: $0) }
                try? data.write(to: folder.appendingPathComponent(name), options: .atomic)
                previewFrames[name] = audio.count / 2
                if previewFrames.count > 4000 { previewFrames.removeAll() }
                return audio.count / 2
            }
            if allRecorded && !fromPrevious {
                recordedSegments()
            } else if !list.isEmpty, HardwarePreview.covers(list, plan.streams) {
                mode = "preview"
                for c in plan.clusters {
                    let notes = c.notes.map { plan.streams[$0] }
                    let picks = notes.compactMap { HardwarePreview.pick(list, pitch: $0.note.pitch, velocity: $0.note.velocity, length: $0.endSec - $0.startSec) }
                    guard picks.count == notes.count else { continue }
                    let name = "pre-\(c.fingerprint)-\(Self.shortHash(picks.map(\.id).joined(separator: ",")))-\(Int(sampleRate)).f32"
                    let frames = previewFile(name) {
                        var mix: [Float] = []
                        for (n, p) in zip(notes, picks) {
                            let a = HardwarePreview.render(n, sample: p, rate: sampleRate)
                            let off = max(0, Int(((n.startSec - c.startSec) * sampleRate).rounded())) * 2
                            if mix.count < off + a.count { mix += [Float](repeating: 0, count: off + a.count - mix.count) }
                            for k in a.indices { mix[off + k] += a[k] }
                        }
                        return mix
                    }
                    guard frames > 0 else { continue }
                    rendered += notes.map(\.note.key)
                    previewNotes += notes.map(\.note.key)
                    segments.append(["file": name, "startBeat": c.startSec * job.tempo / 60, "frames": frames, "preview": true])
                    previews += 1
                }
            } else if allRecorded {
                recordedSegments()           // previous sound's previews can't cover: the recordings of the new one
                soundChanged = false
            } else {
                mode = "live"                // nothing to play the rendered notes from yet: every note live
            }
            // The live notes as previews: played while the synth is busy recording, or always in "preview" mode
            if mode != "live" {
                for (i, n) in plan.streams.enumerated() where plan.passOf[i] == 0 {
                    guard let pick = HardwarePreview.pick(list, pitch: n.note.pitch, velocity: n.note.velocity, length: n.endSec - n.startSec) else { continue }
                    let fp = RenderPlan.fingerprint([n.note], job: job, patchHash: sound, sampleRate: sampleRate, extra: "held " + pick.id)
                    let name = "held-\(fp).f32"
                    let frames = previewFile(name) { HardwarePreview.render(n, sample: pick, rate: sampleRate) }
                    guard frames > 0 else { continue }
                    held.append(["file": name, "startBeat": n.startSec * job.tempo / 60, "frames": frames, "preview": true])
                    if mode == "preview" { previewNotes.append(n.note.key) }     // heard from a preview too
                }
            }
        } else {
            recordedSegments()
        }
        let total = plan.clusters.reduce(0) { $0 + $1.notes.count }
        var shown = status
        if !context.audioLinked && total > 0 {
            shown += " Add MPE+ Audio after the synth to hear the rendered notes (until then they play live)."
        }
        let manifest: [String: Any] = [
            "track": job.track ?? "", "version": version, "jobVersion": job.version, "tempo": job.tempo,
            "sampleRate": sampleRate, "audioLinked": context.audioLinked, "rendered": rendered, "segments": segments,
            "status": shown, "passes": plan.passes, "liveNotes": plan.liveCount, "renderedNotes": rendered.count,
            "heldSegments": held, "previews": previews, "previewNotes": previewNotes,
            "mode": mode, "soundChanged": soundChanged, "sampling": samplingNow.contains(job.mpe),
            "readyPatch": context.patch.map { readySounds.contains($0.hash) ? $0.hash : "" } ?? "",
        ]
        if let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted]) {
            try? data.write(to: folder.appendingPathComponent("manifest.json"), options: .atomic)
        }
    }
}

/// What the session map knows about the job's track (read on the main thread).
nonisolated struct RenderContext {
    struct Patch {
        var file: URL
        var hash: String
        var component: AudioComponentDescription
        var hardware: HardwarePlayer.Setup? = nil       // a hardware synth instead of a plug-in
    }
    var patch: Patch?
    var instrument: String?
    var audioLinked: Bool
    var projectRenders: URL? = nil      // MyProject.logicx/MPE Draw/renders/<MPE Draw id>
    var method: String? = nil           // chosen in MPE+ Audio: nil (Automatic), "bend", "tune", "varispeed"
    var recordPolicy: String? = nil     // hardware: nil (automatic), "stopped", "manual"
    var recordRequest: Int = 0          // hardware, manual: "Record now" clicks
    var sampleRate: Double?
    var track: String? = nil
    var sound: String? = nil            // hardware: the track's own sound (its edit buffer dump's hash)
    var sharedSynth = false             // hardware: another track uses the same synth (every note is recorded)
    var bounce: Int = 0                 // hardware: "Bounce to audio track" clicks (MPE+ Audio)

    @MainActor static func read(job: RenderJob) -> RenderContext {
        let track = SessionMap.shared.track(ofMIDI: job.mpe) ?? job.track
        // Its record is filed under its own id (the track only for old projects)
        guard let track, let record = SessionMap.shared.unit(job.mpe) ?? SessionMap.shared.trackRecord(track) else {
            return RenderContext(patch: nil, instrument: nil, audioLinked: false, sampleRate: nil, track: nil)
        }
        let audio = SessionMap.shared.liveAudio(onTrack: track)
        var patch: Patch?
        if let midi = record.hardwareMIDI, let inputs = record.hardwareInputs, !inputs.isEmpty, let hash = record.patchHash {
            patch = Patch(file: URL(fileURLWithPath: "/dev/null"), hash: hash,
                          component: AudioComponentDescription(),
                          hardware: HardwarePlayer.Setup(midiDestination: midi, inputs: inputs, latencyOffsetMs: 0))   // the offset is applied in MPE+ Audio
        } else if let file = SessionMap.shared.patchURL(record), let hash = record.patchHash, let c = record.component, c.count == 3 {
            patch = Patch(file: file, hash: hash,
                          component: AudioComponentDescription(componentType: c[0], componentSubType: c[1], componentManufacturer: c[2],
                                                               componentFlags: 0, componentFlagsMask: 0))
        }
        return RenderContext(patch: patch, instrument: record.instrument, audioLinked: audio != nil,
                             projectRenders: SessionMap.shared.projectRendersFolder(mpeID: job.mpe), method: record.renderMethod,
                             recordPolicy: record.recordPolicy, recordRequest: record.recordRequest ?? 0,
                             sampleRate: audio?.sampleRate, track: track, sound: record.soundHash,
                             sharedSynth: SessionMap.shared.sharedHardwareTracks.contains(track),
                             bounce: record.bounceRequest ?? 0)
    }
}
#endif

//
//  HardwarePreview.swift
//  MPEdraw (helper)
//
//  Instant previews for hardware synths. A hardware synth can only be recorded in real time, one pass after another,
//  so after an edit the helper first plays a preview made from samples of the synth's current sound, and records the
//  real notes in the background; each real recording replaces its preview when it's done.
//
//  Samples: a 3.5 s flat note every 6 semitones, taken once per sound (when MPE+ opens, and after a patch tweak),
//  plus every single-note real recording "un-bent" back to a flat note (its curve is known).
//  A preview note: the nearest sample, varispeeded along the note's pitch curve (like tape), its sustain looped past
//  the sample's held part if the note is longer (long loop, matched join, long crossfade), then the sample's own
//  release at the note's level.
//

#if os(macOS)
import Foundation

nonisolated struct PreviewSample {
    var pitch: Int
    var velocity: Int
    var noteSec: Double          // where the sample's note-off is
    var rate: Double
    var samples: [Float]         // interleaved stereo, from the note-on
    var flattened = false        // made from a real recording (un-bent), not a flat sampling pass
    var frames: Int { samples.count / 2 }
    var id: String { "\(pitch)v\(velocity)n\(Int(noteSec * 1000))f\(frames)" }
}

nonisolated enum HardwarePreview {
    /// Samples a note at (pitch, velocity) can be made from: closest pitch (within 4 semitones), similar velocity, longer.
    /// The closest sample in pitch (then velocity, then the longest). Within 4 semitones normally; up to an octave
    /// rather than none, so a new note outside the sampled range still has a preview (and is sampled in the background).
    static func pick(_ list: [PreviewSample], pitch: Int, velocity: Int, within: Int = 127, length: Double = 0) -> PreviewSample? {
        // A sample shorter than the note has to loop: worth about 2 semitones per second it's short
        func score(_ s: PreviewSample) -> Double {
            Double(abs(s.pitch - pitch)) * 10 + Double(abs(s.velocity - velocity)) / 8 - min(s.noteSec, 8) * 0.5
                + max(0, length - s.noteSec) * 20
        }
        return list.filter { abs($0.pitch - pitch) <= within }.min { score($0) < score($1) }
    }

    /// Pitches sampled once per sound for previews: every 6 semitones (a preview reads at most 3 semitones away) over
    /// C2–C6 and the notes' range, the ones nearest the notes (or middle C) first.
    static func samplingPlan(notes: [Int], have: [Int]) -> [Int] {
        let lo = min(36, (notes.min() ?? 60) - 6), hi = max(84, (notes.max() ?? 60) + 6)
        let from = max(24, lo), to = min(108, hi)
        let notes = notes.isEmpty ? [60] : notes
        var grid: [Int] = []
        var p = from
        while p <= to { grid.append(p); p += 6 }
        if let last = grid.last, last < hi { grid.append(hi) }
        let wanted = grid.filter { g in !have.contains { abs($0 - g) <= 3 } }
        func distance(_ g: Int) -> Int { notes.map { abs($0 - g) }.min() ?? 0 }
        return wanted.sorted { distance($0) < distance($1) }
    }

    /// Interleaved stereo from one sample rate to another (band-limited).
    static func resample(_ s: [Float], frames: Int, from: Double, to: Double) -> ([Float], Int) {
        guard from > 0, to > 0, abs(from - to) > 0.5 else { return (s, frames) }
        let step = from / to
        let n = Int(Double(frames) / step)
        var out = [Float](repeating: 0, count: n * 2)
        for j in 0..<n {
            let pos = Double(j) * step
            out[j * 2] = read(s, frames, pos, 0, scale: max(1, step))
            out[j * 2 + 1] = read(s, frames, pos, 1, scale: max(1, step))
        }
        return (out, n)
    }

    /// Every note can be made from these samples.
    /// Every note can be made from these samples (`within` 4: well, from a sample near enough).
    static func covers(_ list: [PreviewSample], _ streams: [NoteStream], within: Int = 127) -> Bool {
        !list.isEmpty && streams.allSatisfy { pick(list, pitch: $0.note.pitch, velocity: $0.note.velocity, within: within) != nil }
    }

    /// Is there a sample close enough already (or one about to be taken) for this note?
    static func covered(_ pitches: [(pitch: Int, velocity: Int)], pitch: Int, velocity: Int) -> Bool {
        pitches.contains { abs($0.pitch - pitch) <= 2 && abs($0.velocity - velocity) <= 32 }
    }

    // Band-limited reading (Lanczos, a = 4, from a table). `scale` > 1 when reading faster than real time: the kernel
    // widens so what would fold back above the new Nyquist is cut first (linear reading aliased: a "fried" sound).
    private static let taps = 4.0
    private static let tableSteps = 512
    private static let table: [Double] = {
        let n = Int(taps) * tableSteps
        return (0...n).map { k -> Double in
            let x = Double(k) / Double(tableSteps)
            if x == 0 { return 1 }
            let px = Double.pi * x
            return (sin(px) / px) * (sin(px / taps) / (px / taps))
        }
    }()

    private static func kernel(_ x: Double) -> Double {
        let ax = abs(x) * Double(tableSteps)
        let k = Int(ax)
        guard k + 1 < table.count else { return 0 }
        let f = ax - Double(k)
        return table[k] * (1 - f) + table[k + 1] * f
    }

    /// Band-limited read of channel `c` (interleaved stereo) at fractional frame `pos`; `scale`: source frames per
    /// output frame when that's above 1 (reading faster than real time).
    static func read(_ s: [Float], _ frames: Int, _ pos: Double, _ c: Int, scale: Double = 1) -> Float {
        guard frames > 1, pos > -taps * scale, pos < Double(frames) + taps * scale else { return 0 }
        let width = taps * scale
        let lo = max(0, Int((pos - width).rounded(.up))), hi = min(frames - 1, Int((pos + width).rounded(.down)))
        guard lo <= hi else { return 0 }
        var acc = 0.0, sum = 0.0
        for i in lo...hi {
            let w = kernel((Double(i) - pos) / scale)
            acc += Double(s[i * 2 + c]) * w
            sum += w
        }
        return sum > 1e-9 ? Float(acc / sum) : 0
    }

    /// A note made from `sample`, bent along its curve. Interleaved stereo at `outRate`, from the note-on.
    static func render(_ stream: NoteStream, sample: PreviewSample, rate outRate: Double) -> [Float] {
        let src = sample.samples, frames = sample.frames, sr = sample.rate
        let length = max(0.01, stream.endSec - stream.startSec)
        let noteOff = min(sample.noteSec, Double(frames) / sr)
        let release = max(0, Double(frames) / sr - noteOff)
        let shift = Double(stream.note.pitch - sample.pitch)
        // The sustain, looped past the end of the sample's held part: a long loop (the most alike join, a long crossfade)
        let loop = loopPoints(sample)
        func sustain(_ tau: Double, _ c: Int, _ k: Double) -> Float {
            guard let lp = loop else { return read(src, frames, min(tau, noteOff) * sr, c, scale: k) }
            let start = lp.end - lp.fade
            if tau < start { return read(src, frames, tau * sr, c, scale: k) }
            let s = (tau - start).truncatingRemainder(dividingBy: lp.length)
            if s < lp.fade {
                let u = start + s, w = s / lp.fade
                let gOut = lp.linear ? 1 - w : cos(w * .pi / 2), gIn = lp.linear ? w : sin(w * .pi / 2)
                return read(src, frames, u * sr, c, scale: k) * Float(gOut) + read(src, frames, (u - lp.length) * sr, c, scale: k) * Float(gIn)
            }
            return read(src, frames, (lp.end - lp.length + s - lp.fade) * sr, c, scale: k)
        }
        let noteFrames = Int(length * outRate)
        let endRate = pow(2, (stream.bendAt(stream.endSec) + shift) / 12)
        let releaseFrames = Int(release / max(0.25, endRate) * outRate) + 1
        var out = [Float](repeating: 0, count: (noteFrames + releaseFrames) * 2)
        let dt = 1.0 / outRate
        var tau = 0.0
        let srcPerOut = sr / outRate
        for i in 0..<noteFrames {
            let rate = pow(2, (stream.bendAt(stream.startSec + Double(i) * dt) + shift) / 12)
            let k = max(1, rate * srcPerOut)            // source frames per output frame
            out[i * 2] = sustain(tau, 0, k)
            out[i * 2 + 1] = sustain(tau, 1, k)
            tau += rate * dt
        }
        // The sample's own release, at the level the note got to (a short note ends before the sustain has settled),
        // crossfaded in over 60 ms
        func level(_ s: [Float], _ lo: Int, _ hi: Int) -> Double {
            let a = max(0, lo), b = min(s.count / 2, hi)
            guard b > a else { return 0 }
            var e = 0.0
            for i in a..<b { e += Double(s[i * 2] * s[i * 2] + s[i * 2 + 1] * s[i * 2 + 1]) }
            return (e / Double(b - a)).squareRoot()
        }
        let win = 0.02
        let atEnd = level(out, noteFrames - Int(win * outRate), noteFrames)
        let atOff = level(src, Int((noteOff - win) * sr), Int(noteOff * sr))
        let gain = Float(atOff > 1e-5 && atEnd > 1e-6 ? min(2, max(0.25, atEnd / atOff)) : 1)
        let xf = 0.06
        let kEnd = max(1, endRate * srcPerOut)
        for j in 0..<releaseFrames {
            let t = Double(j) * dt
            let pos = (noteOff + t * endRate) * sr
            var l = read(src, frames, pos, 0, scale: kEnd) * gain, r = read(src, frames, pos, 1, scale: kEnd) * gain
            if t < xf {
                let w = t / xf
                let gIn = Float(sin(w * .pi / 2)), gOut = Float(cos(w * .pi / 2))
                l = l * gIn + sustain(tau + t * endRate, 0, kEnd) * gOut
                r = r * gIn + sustain(tau + t * endRate, 1, kEnd) * gOut
            }
            out[(noteFrames + j) * 2] = l
            out[(noteFrames + j) * 2 + 1] = r
        }
        return out
    }

    /// Where a sample's sustain loops (seconds): from `end - length` to `end`, the last `fade` crossfaded. The length is
    /// searched (up to 25 ms shorter) for the one whose join is most alike, so the loop doesn't thump or phase;
    /// linear crossfade when the join matches well, equal-power otherwise. Cached per sample.
    struct Loop { var end: Double; var length: Double; var fade: Double; var linear: Bool }
    nonisolated(unsafe) private static var loopCache: [String: Loop?] = [:]     // under loopLock
    private static let loopLock = NSLock()

    static func loopPoints(_ s: PreviewSample) -> Loop? {
        loopLock.lock()
        if let cached = loopCache[s.id] { loopLock.unlock(); return cached }
        loopLock.unlock()
        let found = findLoop(s)
        loopLock.lock()
        if loopCache.count > 256 { loopCache.removeAll() }
        loopCache[s.id] = found
        loopLock.unlock()
        return found
    }

    private static func findLoop(_ s: PreviewSample) -> Loop? {
        let sr = s.rate, frames = s.frames
        let noteOff = min(s.noteSec, Double(frames) / sr)
        let end = noteOff - 0.08
        let begin = max(min(0.6, noteOff * 0.5), noteOff * 0.4)     // past the attack and most of the decay
        guard end - begin > 0.12 else { return nil }
        let fade = min(0.25, (end - begin) / 3)
        let base = Int((end - begin) * sr), search = Int(min(0.025, (end - begin) / 4) * sr)
        let win = Int(0.03 * sr), centre = Int((end - fade / 2) * sr) - win / 2
        guard centre - base - win >= 0, centre + win < frames else { return nil }
        var mono = [Double](repeating: 0, count: frames)
        for i in 0..<frames { mono[i] = Double(s.samples[i * 2] + s.samples[i * 2 + 1]) }
        var eA = 0.0
        for i in 0..<win { eA += mono[centre + i] * mono[centre + i] }
        var best = base, bestCorr = -2.0
        for lag in max(win, base - search)...base {
            var dot = 0.0, eB = 0.0
            for i in 0..<win {
                let b = mono[centre - lag + i]
                dot += mono[centre + i] * b
                eB += b * b
            }
            let corr = eA > 1e-12 && eB > 1e-12 ? dot / (eA * eB).squareRoot() : 0
            if corr > bestCorr { bestCorr = corr; best = lag }
        }
        return Loop(end: end, length: Double(best) / sr, fade: fade, linear: bestCorr > 0.8)
    }

    /// A single-note real recording (from its note-on), un-bent back to a flat note: a sample for later previews.
    static func flatten(_ recording: [Float], frames n: Int, rate: Double, stream: NoteStream) -> PreviewSample? {
        guard n > Int(rate * 0.2) else { return nil }
        var tau = [Double](repeating: 0, count: n)
        var acc = 0.0
        for i in 0..<n {
            tau[i] = acc
            acc += pow(2, stream.bendAt(stream.startSec + Double(i) / rate) / 12) / rate
        }
        let m = Int(acc * rate)
        guard m > 10 else { return nil }
        var out = [Float](repeating: 0, count: m * 2)
        var k = 0
        for j in 0..<m {
            let target = Double(j) / rate
            while k + 1 < n && tau[k + 1] < target { k += 1 }
            guard k + 1 < n else { break }
            let span = tau[k + 1] - tau[k]
            let pos = Double(k) + (span > 0 ? (target - tau[k]) / span : 0)
            // Reading the recording at 1/rate of its speed: band-limited when that's faster than real time
            let speed = span > 0 ? 1 / (span * rate) : 1
            out[j * 2] = read(recording, n, pos, 0, scale: max(1, speed))
            out[j * 2 + 1] = read(recording, n, pos, 1, scale: max(1, speed))
        }
        let offIndex = min(n - 1, Int((stream.endSec - stream.startSec) * rate))
        return PreviewSample(pitch: stream.note.pitch, velocity: stream.note.velocity, noteSec: tau[offIndex], rate: rate, samples: out,
                             flattened: true)
    }
}
#endif

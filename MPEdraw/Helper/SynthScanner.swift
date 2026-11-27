//
//  SynthScanner.swift
//  MPEdraw (helper)
//
//  Finds out what the instrument on a track can do with MPE:
//  1. reads the instrument's name from the track's channel strip in Logic (Accessibility)
//  2. finds that Audio Unit among the installed ones and loads a PRIVATE copy (out of process,
//     never touches Logic's copy, no sound), reads its "supports MPE" flag and any
//     bend-range parameters (name, min, max, default)
//  3. adds hand-checked notes for instruments we know
//  Results are cached (Application Support/MPEdraw/synth-scan.json) so each instrument is loaded once,
//  and published per track to /private/tmp/MPEdrawDrops/helper-v2/synths.json for the plugin.
//
//  Switch: HelperFeatures.synthScan
//

#if os(macOS)
import AppKit
import AVFoundation
import ApplicationServices

struct SynthInfo: Codable {
    struct Param: Codable { var name: String; var min: Double; var max: Double; var defaultValue: Double; var unit: String }
    var instrument: String
    var found = false             // matching Audio Unit installed
    var loaded = false            // private copy could be loaded
    var manufacturer: String?
    var supportsMPE: Bool?        // the AU's own MPE flag (many third-party synths never set it)
    var bendParams: [Param] = []
    var knownNote: String?        // hand-checked note
    var maxBendRange: Double?     // best guess from the parameters / known notes
    var problem: String?
    var live: LiveSynthSettings? = nil   // this track's actual settings (Logic's own instruments)
    /// The helper's own MPE test on a private copy (two notes on two channels, one bent): true per-note bends,
    /// false one bend for all notes, nil not tested / couldn't tell.
    var mpeTest: Bool? = nil
    var mpeTestNote: String? = nil
    /// The helper is analysing this synth right now (MPE+ shows "Analysing <synth>…"); nothing is decided yet.
    var analysing: Bool? = nil

    /// Does it take per-note bends (MPE)? true: MPE+ plays it directly (no MPE+ Audio needed); false: one bend
    /// for all its notes (One channel + MPE+ Audio); nil: can't tell. Same reading as MPE+'s set-up pop-up.
    var mpeCapable: Bool? {
        guard instrument != "No instrument", instrument != "?", !instrument.hasPrefix("External"), analysing != true else { return nil }
        if let tested = mpeTest {
            if tested { return true }
            // Its own MPE switch is just off in the default sound (MPE+'s set-up turns it on)
            if live?.mpeOn != nil || live?.mpeSwitchName != nil || live?.followsMPE == true { return true }
            if knownNote?.contains("“MPE”") == true { return true }
            return false
        }
        if supportsMPE == true || live?.monoMode != nil || live?.mpeOn != nil || live?.mpeSwitchName != nil || live?.followsMPE == true { return true }
        if let note = knownNote, note.contains("Mono Mode") || note.localizedCaseInsensitiveContains("MPE") { return true }
        let maker = (manufacturer ?? "").lowercased()
        if maker.contains("u-he") || maker.contains("arturia") { return true }
        if supportsMPE == false, knownNote == nil, bendParams.isEmpty, live?.mpeOn == nil { return false }
        return nil
    }
}

final class SynthScanner {
    static let shared = SynthScanner()

    private let publishFile = URL(fileURLWithPath: "/private/tmp/MPEdrawDrops/helper-v2/synths.json")
    private let cacheFile: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MPEdraw", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("synth-scan-v3.json")      // v3: MPE test on a private copy
    }()
    private var cache: [String: SynthInfo] = [:]
    private var byTrack: [String: SynthInfo] = [:]
    private var scanning = Set<String>()

    init() {
        if let data = try? Data(contentsOf: cacheFile),
           let saved = try? JSONDecoder().decode([String: SynthInfo].self, from: data) { cache = saved }
    }

    /// Hand-checked notes (Apple's docs for Logic's own instruments). Extend only with verified facts.
    nonisolated private static let testQueue = DispatchQueue(label: "MPE Draw MPE test", qos: .utility)

    private let known: [String: (note: String, maxRange: Double?)] = [
        "Alchemy": ("Turn on MIDI Mono Mode (base channel 1) for per-note bends.", nil),
        "Sculpture": ("Turn on MIDI Mono Mode (base channel 1). Bend range 0-96.", 96),
        "Retro Synth": ("Turn on MIDI Mono Mode (base channel 1). Bend range 0-96.", 96),
        "ES2": ("Turn on MIDI Mono Mode (base channel 1).", nil),
        "Vintage Clav": ("Turn on MIDI Mono Mode (base channel 1).", nil),
        "EFM1": ("Turn on MIDI Mono Mode (base channel 1).", nil),
        "Sample Alchemy": ("Turn on MIDI Mono Mode (base channel 1).", nil),
    ]

    // MARK: - Entry point (called after the helper selected the track's region)

    /// Reads the instrument on the track's channel strip and scans it (cached).
    func scan(track: String, app: AXUIElement) async {
        guard HelperFeatures.synthScan else { return }
        guard let label = instrumentName(track: track, app: app) else {
            publish(track, SynthInfo(instrument: "?", problem: "Couldn't read the instrument from the channel strip."))
            return
        }
        let instrument = canonical(label)
        if instrument == Self.noInstrument {
            publish(track, SynthInfo(instrument: Self.noInstrument, problem: "No instrument is loaded on this track."))
            return
        }
        if var cached = cache[instrument], cached.found {
            cached.knownNote = known[instrument]?.note ?? cached.knownNote
            cached.live = await liveSettings(track: track, instrument: instrument, app: app, hasBendParams: !cached.bendParams.isEmpty)
            publish(track, cached)
            return
        }
        guard !scanning.contains(instrument) else { return }
        scanning.insert(instrument)
        // A synth MPE+ hasn't met: "Analysing <synth>…" in MPE+ while its copy is tested
        if HelperFeatures.mpeTest, Self.component(named: instrument) != nil {
            var analysing = SynthInfo(instrument: instrument)
            analysing.analysing = true
            publish(track, analysing)
        }
        let info = await inspect(instrument)
        scanning.remove(instrument)
        cache[instrument] = info
        if let data = try? JSONEncoder().encode(cache) { try? data.write(to: cacheFile, options: .atomic) }
        var withLive = info
        withLive.live = await liveSettings(track: track, instrument: instrument, app: app, hasBendParams: !info.bendParams.isEmpty)
        publish(track, withLive)
    }

    /// Logic's own instruments: their real MIDI Mono Mode / bend range, read once per track and instrument
    /// (opening their window flashes it briefly), again on request ("check"/"fix").
    private var liveByTrack: [String: LiveSynthSettings] = [:]

    private func liveSettings(track: String, instrument: String, app: AXUIElement, force: Bool = false, fixRange: Double? = nil,
                              hasBendParams: Bool = false) async -> LiveSynthSettings? {
        // Logic's own instruments, or third-party synths with a bend-range parameter
        guard known[instrument] != nil || hasBendParams else { return nil }
        if !force, let have = liveByTrack[track], have.instrument == instrument { return have }
        guard let read = await SynthSettings.shared.read(track: track, instrument: instrument, app: app, fixRange: fixRange,
                                                         userAsked: force) else {
            // Couldn't read (e.g. its window is open): never fall back to another instrument's reading
            if let have = liveByTrack[track], have.instrument == instrument { return have }
            liveByTrack[track] = nil
            return nil
        }
        liveByTrack[track] = read
        return read
    }

    /// Values seen in an instrument window the user has open: publish if they changed.
    func updateLive(track: String, instrument: String, monoMode: String?, bendRange: Double?) {
        var live = liveByTrack[track] ?? LiveSynthSettings(instrument: instrument, readAt: Date())
        guard live.instrument != instrument || live.monoMode != monoMode || live.bendRange != bendRange else { return }
        live.instrument = instrument
        live.monoMode = monoMode
        live.bendRange = bendRange
        live.readAt = Date()
        live.note = nil
        liveByTrack[track] = live
        EventLog.log("synth settings \(track) \(instrument) changed in its window: mono mode \(monoMode ?? "?"), bend range \(bendRange.map { "\(Int($0))" } ?? "?")")
        var info = byTrack[track] ?? cache[instrument] ?? SynthInfo(instrument: instrument)
        info.live = live
        publish(track, info)
    }

    var knownInstruments: Set<String> { Set(known.keys) }

    /// The instrument last read on a track.
    func instrumentName(forTrack track: String) -> String? { byTrack[track]?.instrument }

    /// An installed Audio Unit instrument by name (for the render twins).
    static func component(named instrument: String) -> AudioComponentDescription? {
        let any = AudioComponentDescription(componentType: kAudioUnitType_MusicDevice, componentSubType: 0,
                                            componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0)
        let all = AVAudioUnitComponentManager.shared().components(matching: any)
        let match = all.first { $0.name.caseInsensitiveCompare(instrument) == .orderedSame }
            ?? all.first { $0.name.localizedCaseInsensitiveContains(instrument) }
        return match?.audioComponentDescription
    }

    /// The plugin asked: read the settings again, or fix them (MIDI Mono Mode on + this bend range).
    func check(track: String, app: AXUIElement, fixRange: Double?) async {
        guard let label = instrumentName(track: track, app: app) else { return }
        let instrument = canonical(label)
        if instrument == Self.noInstrument {
            publish(track, SynthInfo(instrument: Self.noInstrument, problem: "No instrument is loaded on this track."))
            return
        }
        // (what we had for this track only counts if it's still the same instrument)
        var info = byTrack[track].flatMap { $0.instrument == instrument ? $0 : nil } ?? cache[instrument] ?? SynthInfo(instrument: instrument)
        info.live = await liveSettings(track: track, instrument: instrument, app: app, force: true, fixRange: fixRange,
                                       hasBendParams: !info.bendParams.isEmpty)
        publish(track, info)
        // The synth can't go as high as MPE+ asked: bring MPE+ down to what the synth does
        // (only when the synth's real maximum is known and that's what it's now set to)
        if let wanted = fixRange, let got = info.live?.bendRange, let max = info.live?.maxAvailable,
           known[instrument] == nil, got < wanted, got == max, got >= 1 {
            EventLog.log("fix: \(instrument) tops out at \(Int(got)) -> setting MPE Draw on \(track) to \(Int(got))")
            SessionMap.shared.sendToPlugins(onTrack: track, ["action": "setbend", "value": "\(Int(got))"])
        }
    }

    func renumber(_ mapping: [String: String]) {
        var moved: [String: SynthInfo] = [:]
        for (t, info) in byTrack { moved[mapping[t] ?? t] = info }
        byTrack = moved
        var movedLive: [String: LiveSynthSettings] = [:]
        for (t, l) in liveByTrack { movedLive[mapping[t] ?? t] = l }
        liveByTrack = movedLive
        if let data = try? JSONEncoder().encode(byTrack) { try? data.write(to: publishFile, options: .atomic) }
    }

    private func publish(_ track: String, _ info: SynthInfo) {
        EventLog.log("synth \(track): \(info.instrument) mpe=\(info.supportsMPE.map { "\($0)" } ?? "?") max=\(info.maxBendRange.map { "\(Int($0))" } ?? "?") \(info.problem ?? "")")
        byTrack[track] = info
        if let data = try? JSONEncoder().encode(byTrack) { try? data.write(to: publishFile, options: .atomic) }
        SessionMap.shared.setStripInstrument(track: track, instrument: info.instrument)      // kept in the session map
        SessionMap.shared.setMPECapable(track: track, instrument: info.instrument, info.mpeCapable)
    }

    /// Called every 1.5 s: if a tracked track's instrument changed (e.g. Alchemy -> Diva), rescan.
    /// Needs the track's channel strip on screen (inspector of the selected track, or the Mixer);
    /// when it isn't, the last result is kept.
    private var watching = false
    func refreshIfInstrumentChanged(app: AXUIElement) async {
        guard HelperFeatures.synthScan, !watching else { return }      // (every 1.5 s: never two at once)
        watching = true
        defer { watching = false }
        for (track, info) in byTrack {
            guard let label = instrumentName(track: track, app: app),
                  canonical(label) != info.instrument else { continue }
            await scan(track: track, app: app)
        }
    }

    // MARK: - 1. Which instrument is on the track?

    /// Channel strips (inspector or Mixer) are AXLayoutItems named after the track. The instrument is the
    /// plug-in group just before the "MIDI plug-in" slot button.
    private func instrumentName(track: String, app: AXUIElement) -> String? {
        // The track's own strip (the session map knows which strip is which track): an empty
        // instrument slot there means nothing is loaded
        if let strip = SessionMap.shared.stripElement(forTrack: track, app: app) {
            return Self.instrument(on: strip) ?? Self.noInstrument
        }
        // Otherwise by name, but only when the name is unique (same-named tracks would give another track's synth)
        let trackName = PianoRollMirror.displayName(track)
        let strips = LogicAX.elements(app, kAXWindowsAttribute)
            .filter { (LogicAX.attribute($0, kAXSubroleAttribute) as String?) == "AXStandardWindow" && !LogicAX.title($0).contains("Piano Roll") }
            .flatMap { LogicAX.channelStrips(in: $0) }
            .filter { LogicAX.desc($0).caseInsensitiveCompare(trackName) == .orderedSame
                && !((LogicAX.attribute($0, kAXHelpAttribute) as String?) ?? "").contains("inspector") }
        guard strips.count == 1 else { return nil }
        return Self.instrument(on: strips[0]) ?? Self.noInstrument
    }

    static let noInstrument = "No instrument"

    /// The instrument plug-in group just before the strip's "MIDI plug-in" slot.
    static func instrument(on strip: AXUIElement) -> String? {
        let children = LogicAX.elements(strip, kAXChildrenAttribute)
        guard let midiSlot = children.firstIndex(where: { LogicAX.desc($0) == "MIDI plug-in" }) else { return nil }
        for i in stride(from: midiSlot - 1, through: 0, by: -1) {
            let c = children[i]
            let isPlugin = LogicAX.role(c) == "AXGroup"
                && LogicAX.elements(c, kAXChildrenAttribute).contains { LogicAX.desc($0) == "bypass" }
            if isPlugin { return LogicAX.desc(c) }
            if LogicAX.desc(c) == "audio plug-in" { break }
        }
        return nil
    }

    /// Narrow Mixer strips cut names short ("RetroSyn"): map them back to a known instrument's full name.
    private func canonical(_ label: String) -> String {
        let squash = { (s: String) in s.lowercased().filter { !$0.isWhitespace } }
        let l = squash(label)
        return known.keys.first { squash($0) == l } ?? known.keys.first { l.count >= 4 && squash($0).hasPrefix(l) } ?? label.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - 2. Load a private copy and read its capabilities

    private func inspect(_ instrument: String) async -> SynthInfo {
        var info = SynthInfo(instrument: instrument)
        info.knownNote = known[instrument]?.note
        info.maxBendRange = known[instrument]?.maxRange

        let any = AudioComponentDescription(componentType: kAudioUnitType_MusicDevice, componentSubType: 0,
                                            componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0)
        let all = AVAudioUnitComponentManager.shared().components(matching: any)
        guard let component = all.first(where: { $0.name.caseInsensitiveCompare(instrument) == .orderedSame })
                ?? all.first(where: { $0.name.localizedCaseInsensitiveContains(instrument) }) else {
            if known[instrument] != nil {
                // Logic's own instruments aren't system Audio Units: they live inside Logic. Apple documents
                // MPE for them (per-note bends with MIDI Mono Mode on).
                info.found = true
                info.manufacturer = "Apple (built into Logic)"
                info.supportsMPE = true
                return info
            }
            info.problem = "Not found among installed Audio Unit instruments."
            return info
        }
        info.found = true
        info.manufacturer = component.manufacturerName

        // The real test (does each channel get its own bend?) on a second private copy, default sound, no window:
        // started now so it runs while the parameters are read below
        var test: Task<(answer: Bool?, note: String), Never>?
        if HelperFeatures.mpeTest {
            let desc = component.audioComponentDescription
            let name = instrument
            test = Task.detached {
                await withCheckedContinuation { cont in
                    Self.testQueue.async { cont.resume(returning: SynthTwin.testMPE(component: desc, name: name)) }
                }
            }
        }
        // Out of process, with a timeout (some plug-ins show licence windows or take long to load)
        let au: AUAudioUnit? = await withCheckedContinuation { cont in
            var resumed = false
            let lock = NSLock()
            func finish(_ unit: AUAudioUnit?) {
                lock.lock(); defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                cont.resume(returning: unit)
            }
            AUAudioUnit.instantiate(with: component.audioComponentDescription, options: [.loadOutOfProcess]) { unit, _ in
                finish(unit)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 12) { finish(nil) }
        }
        if let test {
            let r = await test.value
            info.mpeTest = r.answer
            info.mpeTestNote = r.note
            EventLog.log("synth MPE test \(instrument): \(r.answer.map { $0 ? "MPE (per-note bends)" : "no MPE (one bend for all notes)" } ?? "can't tell") - \(r.note)")
        }
        guard let au else {
            info.problem = "Couldn't load a copy to inspect (timed out or refused)."
            return info
        }
        info.loaded = true
        info.supportsMPE = au.supportsMPE

        let words = ["bend", "pb range", "pbrange", "pitchbend", "pitch wheel", "pw range"]
        var offersMPE = false
        var labelledMax: Double?
        for p in au.parameterTree?.allParameters ?? [] {
            let n = p.displayName.lowercased()
            guard words.contains(where: { n.contains($0) }) else { continue }
            // What the values MEAN: a list parameter's labels ("0"…"24", "MPE"), or the label of its maximum.
            // (The raw range of a list is just positions: Diva's 0…27 is "0"…"24" plus extras.)
            var labels: [String] = p.valueStrings ?? []
            if labels.isEmpty { var top = p.maxValue; labels = [p.string(fromValue: &top)] }
            if labels.contains(where: { $0.trimmingCharacters(in: .whitespaces).uppercased() == "MPE" }) { offersMPE = true }
            let numbers = labels.compactMap { SynthSettings.number(in: $0) }
            let realMax = numbers.max() ?? Double(p.maxValue)
            if !n.contains("down") { labelledMax = max(labelledMax ?? 0, realMax) }
            info.bendParams.append(.init(name: p.displayName, min: Double(p.minValue), max: realMax,
                                         defaultValue: Double(p.value), unit: p.unitName ?? Self.unitName(p.unit)))
        }
        if offersMPE {
            info.knownNote = (info.knownNote.map { $0 + " " } ?? "") + "Its bend range can be set to “MPE” (follows MPE+'s range): Fix does that."
        } else if info.maxBendRange == nil, let best = labelledMax, best >= 1, best <= 96 {
            info.maxBendRange = best
        }
        return info
    }

    private static func unitName(_ unit: AudioUnitParameterUnit) -> String {
        switch unit {
        case .relativeSemiTones: return "semitones"
        case .indexed: return "steps"
        case .generic: return ""
        default: return "\(unit.rawValue)"
        }
    }
}
#endif

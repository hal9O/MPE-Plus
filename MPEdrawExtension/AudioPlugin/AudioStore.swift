//
//  AudioStore.swift
//  MPEdrawExtension
//
//  MPE+ Audio's side of the session map: who it is (id, saved with the project), which track it's on
//  (the helper works that out from the channel strips), and which rendered audio to play (the render index
//  the helper publishes for the MPE+ on the same track).
//

import Combine
import Foundation

final class AudioStore: ObservableObject, @unchecked Sendable {
    @Published private(set) var track: String?
    @Published private(set) var info: HelperBridge.TrackInfo?
    @Published private(set) var manifest: HelperBridge.RenderManifest?
    @Published private(set) var helperState: HelperState = .notRunning
    @Published private(set) var playing = false
    /// 0 nothing rendered, 1 rendered audio in use, 2 waiting (rendered for another tempo / sample rate)
    @Published private(set) var mixState = 0
    @Published private(set) var segmentsLoaded = 0
    /// The user clicked Capture: until the helper reports back
    @Published private(set) var captureAsked: Date?

    // Chosen here, saved with the project, handed to the helper (audio-settings/<id>.json)
    /// "auto", "bend", "tune", "varispeed"
    @Published var method = "auto" { didSet { if method != oldValue { settingsChanged() } } }
    @Published var hardwareOn = false { didSet { if hardwareOn != oldValue { settingsChanged() } } }
    @Published var hardwareMIDI = "" { didSet { if hardwareMIDI != oldValue { settingsChanged() } } }
    /// Interface inputs the synth comes back on (1-based): one (mono) or two (stereo)
    @Published var hardwareInputs: [Int] = [1, 2] {
        didSet { if hardwareInputs != oldValue { if !applyingSaved { inputsSet = true }; settingsChanged() } }
    }
    /// The inputs were chosen (here, read from External Instrument, or saved): until then they're asked for, and the
    /// helper isn't told (a default 1–2 would make it listen to the wrong inputs)
    @Published private(set) var inputsSet = false
    @Published var latencyMs: Double = 0 { didSet { if latencyMs != oldValue { settingsChanged() } } }
    @Published private(set) var take = 0
    /// The synth's MIDI channel: External Instrument's, and MPE+ follows it
    @Published var hardwareChannel = 1 { didSet { if hardwareChannel != oldValue { settingsChanged() } } }
    /// When the helper may play the synth to record: "auto", "stopped" (only while Logic is stopped), "manual"
    @Published var recordPolicy = "auto" { didSet { if recordPolicy != oldValue { settingsChanged() } } }
    @Published private(set) var recordRequest = 0
    /// What the helper is recording now (the same pop-down MPE+ shows)
    @Published private(set) var progress: HelperBridge.RenderProgress?
    /// What the helper sees: MIDI destinations, Logic's interface and how many inputs it has
    @Published private(set) var hardwareIO: HelperBridge.HardwareIO?

    private(set) var instanceID: String?
    let runtimeToken = String(UUID().uuidString.prefix(12))
    private let createdAt = Date()
    private var restored = false
    private var gateOpen = false
    var inDAW = false
    var sampleRate: Double = 48_000

    // Wired by the Audio Unit
    var readTransport: (() -> (beat: Double, playing: Bool, tempo: Double))?
    var readMixState: (() -> (state: Int, segments: Int))?
    var loadMix: ((HelperBridge.RenderManifest, URL, @escaping (Int) -> Void) -> Void)?
    var setLive: ((URL?) -> Void)?
    var updateLatency: ((Bool, Double) -> Void)?
    var readLive: (() -> (state: Int, latencyMs: Double))?
    var holdRenders: ((Bool) -> Void)?
    var setSilent: ((Bool) -> Void)?
    private var silent = false
    var readApplied: (() -> Int)?
    var readLiveJumps: (() -> (jumps: Int, delay: Int))?
    private var loggedJumps = 0
    private var lastJumpLog = Date.distantPast
    /// The set loaded last (it plays once the engine swaps it in, at a quiet moment) and the one playing
    private var loadedPlaying: (mpe: String, info: HelperBridge.Playing)?
    private var lastApplied = 0
    private var rendersHeld = false
    private var lastProgressSeen = Date.distantPast

    /// Live sound of a hardware synth: 0 off, 1 playing, 2 External Instrument brings it in, 3 no stream, 4 other sample rate
    @Published private(set) var liveState = 0
    @Published private(set) var liveLatencyMs = 0.0

    private var timer: Timer?
    private let lock = NSLock()
    private var encoded = Data()
    private var lastHeartbeat = Date.distantPast
    private var lastCommandCheck = Date.distantPast
    private var lastInfoCheck = Date.distantPast
    private var lastIOCheck = Date.distantPast
    private var loadedKey: String?
    private var loading = false

    private struct Saved: Codable {
        var id: String?
        var track: String?
        var method: String?
        var hardwareOn: Bool?
        var hardwareMIDI: String?
        var hardwareInputs: [Int]?
        var latencyMs: Double?
        var take: Int?
        var hardwareChannel: Int?
        var recordPolicy: String?
        var inputsSet: Bool?
        var partner: String?
    }
    private var applyingSaved = false
    /// The MPE+ this belongs to (its id): set by the helper when that MPE+ claims it, saved with the project.
    /// Unlinked until then. A copy (duplicated track) keeps its original's partner: that's how its MPE+ copy finds it.
    private(set) var partner: String?
    private var channelSet = false          // External Instrument's channel taken once (then it's changed here)
    private var settingsWritten = false

    init() {
        let start: () -> Void = { [weak self] in
            self?.timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        }
        if Thread.isMainThread { start() } else { DispatchQueue.main.async(execute: start) }
        HelperBridge.launchHelper()
    }

    deinit { timer?.invalidate() }

    private(set) var gone = false

    func goingAway() {
        gone = true
        DispatchQueue.main.async { [weak self] in self?.timer?.invalidate(); self?.timer = nil }
        HelperBridge.removeHeartbeat(token: runtimeToken)
    }

    // MARK: - Saved with the project

    var stateData: Data {
        lock.lock(); defer { lock.unlock() }
        return encoded
    }

    private func encode() {
        let saved = Saved(id: instanceID, track: track, method: method, hardwareOn: hardwareOn, hardwareMIDI: hardwareMIDI,
                          hardwareInputs: hardwareInputs, latencyMs: latencyMs, take: take,
                          hardwareChannel: hardwareChannel, recordPolicy: recordPolicy, inputsSet: inputsSet, partner: partner)
        if let data = try? JSONEncoder().encode(saved) {
            lock.lock(); encoded = data; lock.unlock()
        }
    }

    func load(_ data: Data?) {
        let saved = data.flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        let apply: () -> Void = { [weak self] in
            guard let self, !self.gateOpen else { return }
            self.gateOpen = true
            self.restored = true
            self.instanceID = saved?.id ?? String(UUID().uuidString.prefix(8))
            self.track = saved?.track
            self.applyingSaved = true
            self.method = saved?.method ?? "auto"
            self.hardwareOn = saved?.hardwareOn ?? false
            self.hardwareMIDI = saved?.hardwareMIDI ?? ""
            self.hardwareInputs = saved?.hardwareInputs ?? [1, 2]
            self.inputsSet = saved?.inputsSet ?? (saved?.hardwareInputs != nil && saved?.hardwareMIDI?.isEmpty == false)
            self.partner = saved?.partner
            self.latencyMs = saved?.latencyMs ?? 0
            self.take = saved?.take ?? 0
            self.hardwareChannel = saved?.hardwareChannel ?? 1
            self.recordPolicy = saved?.recordPolicy ?? "auto"
            self.applyingSaved = false
            self.encode()
            EventLog.log("settings restored by Logic -> id \(self.instanceID ?? "?"), track \(self.track ?? "none")", source: "audio")
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    // MARK: - Render method and hardware synth

    /// Inputs picked here (even the same as shown: choosing confirms them).
    func chooseInputs(_ inputs: [Int]) {
        inputsSet = true
        if inputs != hardwareInputs { hardwareInputs = inputs } else { settingsChanged() }
    }

    private func settingsChanged() {
        guard !applyingSaved else { return }
        encode()
        settingsDirtyAt = Date()        // written to the helper 0.6 s after the last change (a stepper clicked several times = one re-render)
    }
    private var settingsDirtyAt: Date?

    /// "Record again": the synth's sound changed, so every render is recorded again.
    func recordAgain() {
        take += 1
        settingsChanged()
        EventLog.log("user: record the hardware synth again (take \(take))", source: "audio \(instanceID ?? "?")")
    }

    private func writeSettings() {
        guard gateOpen, let id = instanceID else { return }
        var o: [String: Any] = ["method": method]
        if hardwareOn, !hardwareMIDI.isEmpty, !hardwareInputs.isEmpty, inputsSet {
            o["hardware"] = ["midi": hardwareMIDI, "inputs": hardwareInputs, "latencyMs": latencyMs, "take": take,
                             "channel": hardwareChannel] as [String: Any]
            o["policy"] = recordPolicy
            o["recordRequest"] = recordRequest
        }
        HelperBridge.writeAudioSettings(id: id, o)
        settingsWritten = true
    }

    // MARK: - Capture

    /// The user clicked Capture patch: the helper opens the synth's window, saves its patch, closes it.
    func capturePatch() {
        guard let track else { return }
        captureAsked = Date()
        _ = HelperBridge.requestCapture(track: track, audioID: instanceID)
        EventLog.log("user: capture the synth's patch on \(track)", source: "audio \(instanceID ?? "?")")
    }

    /// "Record now" (recording policy Manual): the helper records what's waiting.
    func recordNow() {
        recordRequest += 1
        settingsChanged()
        EventLog.log("user: record now (\(recordRequest))", source: "audio \(instanceID ?? "?")")
    }

    /// "Learn synth": the helper plays a few test notes on it and asks it a few questions.
    func learnSynth() {
        guard let track, let id = instanceID else { return }
        learnAsked = Date()
        HelperBridge.requestLearn(track: track, audioID: id, channel: hardwareChannel)
        EventLog.log("user: learn the hardware synth on \(track)", source: "audio \(id)")
    }
    @Published private(set) var learnAsked: Date?
    var learning: Bool {
        if let s = info?.learnStatus, !s.hasPrefix("Learned"), !s.hasPrefix("Couldn't") { return true }
        if let asked = learnAsked, Date().timeIntervalSince(asked) < 3 { return true }
        return false
    }

    var capturing: Bool {
        if info?.patchStatus == "capturing" { return true }
        if let asked = captureAsked, Date().timeIntervalSince(asked) < 4 { return true }
        return false
    }

    // MARK: - Loop

    private func tick() {
        guard !gone else { return }
        if let t = readTransport?(), t.playing != playing { playing = t.playing }
        if let m = readMixState?() {
            if m.state != mixState { mixState = m.state }
        }
        // Clicks in the live stream (Logic asked for audio the helper hadn't delivered yet): in the log, every few seconds
        if let j = readLiveJumps?(), j.jumps != loggedJumps, Date().timeIntervalSince(lastJumpLog) > 5 {
            EventLog.log("live sound: \(j.jumps - loggedJumps) jump(s) in the stream (each one clicks), delay now \(j.delay) frames",
                         source: "audio \(instanceID ?? "?")")
            loggedJumps = j.jumps
            lastJumpLog = Date()
        }
        // The engine swapped the last loaded set in: tell MPE+ which notes it plays now
        if let applied = readApplied?(), applied != lastApplied, let p = loadedPlaying {
            lastApplied = applied
            HelperBridge.writePlaying(p.info, mpeID: p.mpe)
        }
        // Hardware synth: the helper's stream of its inputs, and the delay that goes with it
        let wantsLive = Features.liveInput && hardwareOn && !hardwareMIDI.isEmpty && instanceID != nil && inDAW
        setLive?(wantsLive ? HelperBridge.liveRing(audioID: instanceID!) : nil)
        updateLatency?(hardwareOn, latencyMs)
        if let l = readLive?() {
            if l.state != liveState { liveState = l.state }
            if abs(l.latencyMs - liveLatencyMs) > 0.05 { liveLatencyMs = l.latencyMs }
        }
        // The gate: Logic hands saved settings over right after creating us; none within 1.5 s = freshly inserted
        if !gateOpen {
            guard Date().timeIntervalSince(createdAt) > 1.5 else { return }
            gateOpen = true
            instanceID = String(UUID().uuidString.prefix(8))
            encode()
            EventLog.log("no settings from Logic -> new MPE Draw Audio, id \(instanceID ?? "?")", source: "audio")
        }
        guard inDAW, let id = instanceID else { return }
        let now = Date()
        if now.timeIntervalSince(lastHeartbeat) > 2 {
            lastHeartbeat = now
            HelperBridge.writeHeartbeat(id: id, token: runtimeToken, since: createdAt.timeIntervalSince1970,
                                        track: track, known: track, wants: track == nil, restored: restored, kind: "audio",
                                        sampleRate: sampleRate, partner: partner)
            let state = HelperBridge.state
            if state != helperState { helperState = state }
            if state == .notRunning { HelperBridge.launchHelper() }
        }
        if now.timeIntervalSince(lastCommandCheck) > (track == nil ? 0.25 : 0.75) {
            lastCommandCheck = now
            if let command = HelperBridge.takeCommand(token: runtimeToken) { run(command) }
        }
        if now.timeIntervalSince(lastInfoCheck) > 0.5 {
            lastInfoCheck = now
            refresh()
        }
        // The helper reads our settings once we're on a track (and again whenever they change)
        if !settingsWritten, track != nil { writeSettings() }
        if let at = settingsDirtyAt, now.timeIntervalSince(at) > 0.6 {
            settingsDirtyAt = nil
            writeSettings()
        }
        if now.timeIntervalSince(lastIOCheck) > 2 {
            lastIOCheck = now
            let io = HelperBridge.hardwareIO()
            if io != hardwareIO { hardwareIO = io }
        }
    }

    private func run(_ command: [String: String]) {
        switch command["action"] {
        case "pair":
            // An MPE+ claimed this one: it belongs to that MPE+ (and its track) from now on
            guard let mpe = command["mpe"] else { return }
            if partner != mpe || (command["track"] != nil && track != command["track"]) {
                EventLog.log("helper: claimed by MPE Draw \(mpe)\(command["track"].map { " on \($0)" } ?? "")", source: "audio \(instanceID ?? "?")")
                partner = mpe
                if let t = command["track"] { track = t }
                encode()
                loadedKey = nil
                lastHeartbeat = .distantPast
            }
        case "assign":
            guard let t = command["track"] else { return }
            if track != t {
                EventLog.log("helper: my track is \(t)", source: "audio \(instanceID ?? "?")")
                track = t
                encode()
                loadedKey = nil
                lastHeartbeat = .distantPast
            }
        case "newid":
            let old = instanceID
            instanceID = String(UUID().uuidString.prefix(8))
            track = command["track"]
            encode()
            settingsWritten = false
            lastHeartbeat = .distantPast
            EventLog.log("helper: id \(old ?? "?") is taken (copied track?) -> new id \(instanceID ?? "?")", source: "audio")
        default:
            break
        }
    }

    /// What the helper knows about our track, and the rendered audio of the MPE+ on it.
    private func refresh() {
        // Only through the MPE+ that claimed it (the session map files it under this plug-in's id once paired)
        guard let id = instanceID, let found = HelperBridge.tracksInfo()["audio:\(id)"] else {
            // Unlinked: nothing plays from here (the sound passes through)
            if info != nil { info = nil }
            if manifest != nil { manifest = nil }
            if silent { silent = false; setSilent?(false) }
            if loadedKey != nil, !loading {
                loadedKey = nil
                let empty = HelperBridge.RenderManifest.empty(sampleRate: sampleRate)
                loading = true
                loadMix?(empty, HelperBridge.rendersDir, { [weak self] n in self?.loading = false; self?.segmentsLoaded = n })
            }
            return
        }
        let newInfo: HelperBridge.TrackInfo? = found
        if newInfo != info {
            if newInfo?.patchStatus != info?.patchStatus, newInfo?.patchStatus != "capturing" { captureAsked = nil }
            info = newInfo
        }
        // External Instrument's own settings: the synth's I/O, taken as long as nothing was chosen here
        if let info = newInfo, hardwareOn || info.external == true {
            if hardwareMIDI.isEmpty, let m = info.eiMIDI, !m.isEmpty {
                hardwareMIDI = m
                EventLog.log("MIDI out from External Instrument: \(m)", source: "audio \(instanceID ?? "?")")
            }
            if let c = info.eiChannel, !channelSet, c != hardwareChannel { hardwareChannel = c; channelSet = true }
            if !inputsSet, let i = info.eiInputs, !i.isEmpty {
                inputsSet = true
                hardwareInputs = i
                EventLog.log("audio in from External Instrument: inputs \(i.map(String.init).joined(separator: "-"))", source: "audio \(instanceID ?? "?")")
            }
        }
        // External Instrument on the track = a hardware synth: on by itself (and off when the track's instrument isn't)
        if let external = newInfo?.external, external != hardwareOn {
            hardwareOn = external
            EventLog.log(external ? "External Instrument on the track -> hardware synth" : "not an External Instrument -> software synth",
                         source: "audio \(instanceID ?? "?")")
        }
        guard let midi = newInfo?.midi, let m = HelperBridge.renderManifest(mpeID: midi) else {
            if manifest != nil { manifest = nil }
            if silent { silent = false; setSilent?(false) }
            if loadedKey != nil, !loading {
                loadedKey = nil
                let empty = HelperBridge.RenderManifest.empty(sampleRate: sampleRate)
                loading = true
                loadMix?(empty, HelperBridge.rendersDir, { [weak self] n in self?.loading = false; self?.segmentsLoaded = n })
            }
            return
        }
        if m != manifest { manifest = m }
        // A hardware synth being recorded: the rendered notes wait (they'd be incomplete)
        let current = HelperBridge.renderProgress(mpeID: midi)
        if current != nil { lastProgressSeen = Date() }
        if current != progress, current != nil || Date().timeIntervalSince(lastProgressSeen) >= 1.2 { progress = current }
        let held = Date().timeIntervalSince(lastProgressSeen) < 1.2       // same grace as MPE+'s hold
        if held != rendersHeld { rendersHeld = held; holdRenders?(held) }
        // Initialising (first sampling of the synth's sound, or after a patch tweak): nothing plays from the track
        let quiet = hardwareOn && HelperBridge.initialising(info: newInfo, manifest: m, progress: current ?? progress)
        if quiet != silent {
            silent = quiet
            setSilent?(quiet)
            EventLog.log(quiet ? "initialising the synth -> track silent" : "synth ready -> track plays", source: "audio \(self.track ?? "?")")
        }
        let key = "\(midi)#\(m.version)"
        guard key != loadedKey, !loading else { return }
        loading = true
        let info = HelperBridge.Playing(mode: m.mode, rendered: m.rendered, previews: m.previewNotes ?? [])
        loadMix?(m, HelperBridge.renderFolder(mpeID: midi)) { [weak self] n in
            guard let self else { return }
            self.loadedPlaying = (midi, info)
            self.loading = false
            self.loadedKey = key
            self.segmentsLoaded = n
            EventLog.log("loaded render v\(m.version) for \(track): \(n) of \(m.segments.count) segments", source: "audio \(self.instanceID ?? "?")")
        }
    }
}

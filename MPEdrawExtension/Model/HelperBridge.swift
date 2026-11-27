//
//  HelperBridge.swift
//  MPEdrawExtension
//
//  Talks to the MPE+ helper (the MPEdraw app running in the background).
//  The helper isn't sandboxed, so it can drive Logic's "Export Selection as MIDI File".
//  Both sides meet in /private/tmp/MPEdrawDrops (see MPEdrawExtension.entitlements):
//    requests/<id>.request   plugin -> helper: "export the selected region"
//    exports/<id>/*.mid      helper -> plugin: the exported region
//    exports/<id>/error.txt  helper -> plugin: what went wrong
//    helper/status.txt       helper heartbeat: "<state> <unix time>"
//

import Foundation
#if os(macOS)
import AppKit
#endif

enum HelperState: Equatable {
    case notRunning
    case running
    case needsPermission
}

enum HelperBridge {
    static let helperBundleID = "com.hal.MPEdraw"
    static let root = URL(fileURLWithPath: "/private/tmp/MPEdrawDrops", isDirectory: true)
    static var requests: URL { root.appendingPathComponent("requests-v2", isDirectory: true) }
    static var exports: URL { root.appendingPathComponent("exports", isDirectory: true) }
    static var statusFile: URL { root.appendingPathComponent("helper-v2/status.txt") }

    /// Starts the helper in the background (no window, no Dock icon). Safe to call repeatedly.
    private static var lastLaunch = Date.distantPast

    static func launchHelper() {
        #if os(macOS)
        // (several MPE+s load at once with a project: one launch is enough)
        guard Date().timeIntervalSince(lastLaunch) > 4, state != .running && state != .needsPermission,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: helperBundleID) else { return }
        lastLaunch = Date()
        // When it was asked for, so the helper can log how long it took to start
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("helper-v2"), withIntermediateDirectories: true)
        try? "\(Date().timeIntervalSince1970)".write(to: root.appendingPathComponent("helper-v2/launch-requested.txt"), atomically: true, encoding: .utf8)
        EventLog.log("launching the helper", source: "plugin")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        config.addsToRecentItems = false
        config.arguments = ["--helper"]
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
        #endif
    }

    /// Helper heartbeat (updated by the helper every second).
    static var state: HelperState {
        guard let text = try? String(contentsOf: statusFile, encoding: .utf8) else { return .notRunning }
        let parts = text.split(separator: " ")
        guard parts.count == 2, let stamp = Double(parts[1]),
              Date().timeIntervalSince1970 - stamp < 3 else { return .notRunning }
        return parts[0] == "needs-accessibility" ? .needsPermission : .running
    }

    /// While the editor is open, tell the helper this track's Piano Roll window is still wanted.
    static func markVisible(track: String) {
        let dir = root.appendingPathComponent("helper-v2/visible", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = (track.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "track") + ".txt"
        try? "\(Date().timeIntervalSince1970)".write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    /// What the helper found out about each track's instrument (see SynthScanner in the helper).
    struct SynthInfo: Decodable, Equatable {
        struct Param: Decodable, Equatable { var name: String; var min: Double; var max: Double; var defaultValue: Double; var unit: String }
        var instrument: String
        var found: Bool
        var loaded: Bool
        var manufacturer: String?
        var supportsMPE: Bool?
        /// The helper's own test on a private copy (two notes on two channels, one bent): true per-note bends,
        /// false one bend for all notes, nil not tested / couldn't tell.
        var mpeTest: Bool?
        var mpeTestNote: String?
        var analysing: Bool?             // the helper is testing it right now
        var bendParams: [Param]
        var knownNote: String?
        var maxBendRange: Double?
        var problem: String?
        /// The track's real settings, read from the instrument's window (Logic's own instruments)
        struct Live: Decodable, Equatable {
            var instrument: String; var monoMode: String?; var bendRange: Double?; var note: String?
            var bendParams: [String: String]?     // third-party: bend parameters as Logic shows them
            var maxAvailable: Double?
            var followsMPE: Bool?                  // bend parameter set to "MPE": uses MPE+'s range
            var mpeSwitchName: String?             // the synth's own MPE on/off ("MPE Support")
            var mpeSwitch: String?
            var mpeOn: Bool?
            var readAt: Date?
        }
        var live: Live?
    }

    /// Ask the helper to read the synth's settings again, or (with fixRange) to fix them.
    static func requestSynthCheck(track: String, fixRange: Double?) {
        let id = "synthcheck-" + UUID().uuidString
        try? FileManager.default.createDirectory(at: requests, withIntermediateDirectories: true)
        let text = track + "\n" + (fixRange.map { "\(Int($0))" } ?? "")
        try? text.write(to: requests.appendingPathComponent("\(id).request"), atomically: true, encoding: .utf8)
    }

    static func synthInfo(track: String) -> SynthInfo? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("helper-v2/synths.json")),
              let all = try? JSONDecoder().decode([String: SynthInfo].self, from: data) else { return nil }
        return all[track]
    }

    static var mirrorFile: URL { root.appendingPathComponent("pianoroll-v2.json") }

    /// When the helper last wrote what it sees in Logic's Piano Roll.
    static var mirrorModified: Date? {
        (try? FileManager.default.attributesOfItem(atPath: mirrorFile.path))?[.modificationDate] as? Date
    }

    static func readMirror() -> MirrorSnapshot? {
        guard let data = try? Data(contentsOf: mirrorFile) else { return nil }
        return try? JSONDecoder().decode(MirrorSnapshot.self, from: data)
    }

    struct OpenRollResult: Decodable {
        var ok: Bool
        var track: String?
        var window: String?
        var message: String?
        var reason: String?
    }

    /// Asks the helper to open a separate Piano Roll window for a track's regions
    /// (or, with no track, for the track selected in Logic). Returns the request id.
    static func requestOpenRoll(track: String?, placement: String = "background", mpeID: String? = nil, refresh: Bool = false) -> String? {
        let id = "openroll-" + UUID().uuidString
        do {
            try FileManager.default.createDirectory(at: requests, withIntermediateDirectories: true)
            try ((track ?? "") + "\n" + placement + "\n" + (mpeID ?? "") + "\n" + (refresh ? "refresh" : "")).write(to: requests.appendingPathComponent("\(id).request"), atomically: true, encoding: .utf8)
            return id
        } catch {
            return nil
        }
    }

    /// The plugin is going away: ask the helper to close this track's Piano Roll window.
    static func requestCloseRoll(track: String, mpeID: String? = nil) {
        let id = "closeroll-" + UUID().uuidString
        try? FileManager.default.createDirectory(at: requests, withIntermediateDirectories: true)
        try? (track + "\n" + (mpeID ?? "")).write(to: requests.appendingPathComponent("\(id).request"), atomically: true, encoding: .utf8)
    }

    // MARK: Session map

    static var instancesDir: URL { root.appendingPathComponent("helper-v2/instances", isDirectory: true) }
    static var commandsDir: URL { root.appendingPathComponent("helper-v2/commands", isDirectory: true) }
    static var newSlotsFile: URL { root.appendingPathComponent("helper-v2/newslots.json") }

    /// "I'm alive": id, this runtime instance's token, and what it's linked to.
    static func writeHeartbeat(id: String, token: String, since: Double, track: String?, known: String?, wants: Bool = false, restored: Bool,
                               kind: String? = nil, sampleRate: Double? = nil, visible: Bool? = nil, used: Double? = nil,
                               partner: String? = nil, copyOf: String? = nil) {
        var beat: [String: Any] = ["id": id, "token": token, "since": since,
                                   "time": Date().timeIntervalSince1970, "restored": restored]
        if let kind { beat["kind"] = kind }
        if let sampleRate { beat["sampleRate"] = sampleRate }          // "audio" = MPE+ Audio (nil = MPE+, the MIDI plug-in)
        if let track { beat["track"] = track }
        if let known { beat["known"] = known }
        if wants { beat["wants"] = true }
        if let visible { beat["visible"] = visible }          // MPE+: its window is open
        if let used { beat["used"] = used }                   // …and last opened / clicked / typed in
        if let partner { beat["partner"] = partner }          // MPE+ Audio: the MPE+ it belongs to (its id)
        if let copyOf { beat["copyOf"] = copyOf }             // a copy (duplicated track): the id it was copied from
        guard let data = try? JSONSerialization.data(withJSONObject: beat) else { return }
        try? FileManager.default.createDirectory(at: instancesDir, withIntermediateDirectories: true)
        try? data.write(to: instancesDir.appendingPathComponent("\(token).json"), options: .atomic)
    }

    struct RegionSpan: Decodable, Equatable { var name: String; var start: Double; var end: Double }

    /// Where a track's regions are (quarter notes from bar 1), published by the helper.
    static func regionSpans(track: String) -> [RegionSpan] {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("helper-v2/regions.json")),
              let all = try? JSONDecoder().decode([String: [RegionSpan]].self, from: data) else { return [] }
        return all[track] ?? []
    }

    /// Regions per track ("3:inst 1": 0), published by the helper.
    static func regionCount(track: String) -> Int? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("helper-v2/tracks.json")),
              let counts = (try? JSONSerialization.jsonObject(with: data)) as? [String: Int] else { return nil }
        return counts[track]
    }

    static func removeHeartbeat(token: String) {
        try? FileManager.default.removeItem(at: instancesDir.appendingPathComponent("\(token).json"))
    }

    /// A command from the helper for this runtime instance (read once, then deleted).
    static func takeCommand(token: String) -> [String: String]? {
        let file = commandsDir.appendingPathComponent("\(token).json")
        guard let data = try? Data(contentsOf: file) else { return nil }
        try? FileManager.default.removeItem(at: file)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: String]
    }

    /// The helper's latest "an MPE+ slot was just inserted on track X" notice.
    static func newSlotNotice() -> (track: String, time: Double)? {
        guard let data = try? Data(contentsOf: newSlotsFile),
              let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
              let last = list.last, let track = last["track"] as? String, let time = last["time"] as? Double else { return nil }
        return (track, time)
    }

    static func openRollResult(_ id: String) -> OpenRollResult? {
        let file = exports.appendingPathComponent(id, isDirectory: true).appendingPathComponent("openroll.json")
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(OpenRollResult.self, from: data)
    }

    /// Asks the helper to export Logic's selected region. Returns the request id.
    static func requestExport() -> String? {
        let id = UUID().uuidString
        do {
            try FileManager.default.createDirectory(at: requests, withIntermediateDirectories: true)
            try id.write(to: requests.appendingPathComponent("\(id).request"), atomically: true, encoding: .utf8)
            return id
        } catch {
            return nil
        }
    }

    enum ExportResult {
        case pending
        case done(Data)
        case failed(String)
    }

    static func result(for id: String) -> ExportResult {
        let dir = exports.appendingPathComponent(id, isDirectory: true)
        if let error = try? String(contentsOf: dir.appendingPathComponent("error.txt"), encoding: .utf8) {
            return .failed(error)
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        if let mid = files.first(where: { $0.pathExtension.lowercased() == "mid" }),
           let data = try? Data(contentsOf: mid), data.count > 14 {
            return .done(data)
        }
        return .pending
    }

    // MARK: Rendering (synths without MPE)
    //   helper-v2/jobs/<MPE+ id>.json            MPE+ -> helper: notes, curves, tempo (one-channel mode)
    //   helper-v2/renders/<MPE+ id>/manifest.json helper -> both plug-ins: what's rendered + the audio segments
    //   helper-v2/tracks-info.json                    helper -> both plug-ins: per track: its plug-ins, synth, patch

    static var jobsDir: URL { root.appendingPathComponent("helper-v2/jobs", isDirectory: true) }
    static var rendersDir: URL { root.appendingPathComponent("helper-v2/renders", isDirectory: true) }
    static func renderFolder(mpeID: String) -> URL { rendersDir.appendingPathComponent(mpeID, isDirectory: true) }

    static func writeJob(_ data: Data, mpeID: String) {
        try? FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true)
        try? data.write(to: jobsDir.appendingPathComponent("\(mpeID).json"), options: .atomic)
    }

    /// The running copy of an MPE+'s settings (see MPEdrawStore.writeRunningCopy).
    static var runningStateDir: URL { root.appendingPathComponent("helper-v2/plugin-state", isDirectory: true) }

    static func writeRunningState(_ data: Data, mpeID: String) {
        try? FileManager.default.createDirectory(at: runningStateDir, withIntermediateDirectories: true)
        try? data.write(to: runningStateDir.appendingPathComponent("\(mpeID).json"), options: .atomic)
    }

    static func runningState(mpeID: String, maxAge: Double) -> Data? {
        let file = runningStateDir.appendingPathComponent("\(mpeID).json")
        guard let date = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date,
              Date().timeIntervalSince(date) < maxAge else { return nil }
        return try? Data(contentsOf: file)
    }

    /// The session map's copy of an MPE+'s drawings, put back by the helper when the project opens.
    static func recoverState(mpeID: String) -> Data? {
        try? Data(contentsOf: runningStateDir.appendingPathComponent("\(mpeID).recover.json"))
    }

    static func removeRecoverState(mpeID: String) {
        try? FileManager.default.removeItem(at: runningStateDir.appendingPathComponent("\(mpeID).recover.json"))
    }

    /// The newest kept copy of any MPE+ that drew on this track (same file-safe name as the helper's).
    static func recoverState(track: String) -> Data? {
        let safe = String(track.map { $0.isLetter || $0.isNumber ? $0 : "-" }.prefix(60))
        return try? Data(contentsOf: runningStateDir.appendingPathComponent("track-\(safe).recover.json"))
    }

    static func removeRecoverState(track: String) {
        let safe = String(track.map { $0.isLetter || $0.isNumber ? $0 : "-" }.prefix(60))
        try? FileManager.default.removeItem(at: runningStateDir.appendingPathComponent("track-\(safe).recover.json"))
    }

    static func removeJob(mpeID: String) {
        try? FileManager.default.removeItem(at: jobsDir.appendingPathComponent("\(mpeID).json"))
    }

    struct RenderManifest: Decodable, Equatable {
        struct Segment: Decodable, Equatable { var file: String; var startBeat: Double; var frames: Int }
        var track: String?
        var version: Int
        var jobVersion: Int?
        var tempo: Double
        var sampleRate: Double
        var audioLinked: Bool?
        var rendered: [String]
        var segments: [Segment]
        var status: String?
        var passes: Int?
        var liveNotes: Int?
        var renderedNotes: Int?
        var heldSegments: [Segment]?    // hardware: previews of the live notes, played while the synth records
        var previews: Int?
        var previewNotes: [String]?     // rendered notes heard from a preview for now (not recorded yet)
        var mode: String?               // hardware: "preview" (every note from previews), "real" (live + recordings), "live"
        var soundChanged: Bool?         // hardware: its sound changed, previews still use the previous one
        var sampling: Bool?             // hardware: its sound is being sampled for the first time (MPE+: "Initialising")
        var readyPatch: String?         // hardware: the sound (patch hash) the previews are sampled from, "" if none yet

        static func empty(sampleRate: Double) -> RenderManifest {
            RenderManifest(track: nil, version: 0, jobVersion: nil, tempo: 120, sampleRate: sampleRate, audioLinked: nil,
                           rendered: [], segments: [], status: nil, passes: nil, liveNotes: nil, renderedNotes: nil,
                           heldSegments: nil, previews: nil, previewNotes: nil, mode: nil, soundChanged: nil,
                           sampling: nil, readyPatch: nil)
        }
    }

    /// A hardware synth being recorded by the helper (renders/<id>/progress.json). nil: not recording.
    struct RenderProgress: Decodable, Equatable {
        var active: Bool
        var phase: String
        var done: Int
        var total: Int
        var passStarted: Double
        var passSeconds: Double
        var time: Double
    }

    static func renderProgress(mpeID: String) -> RenderProgress? {
        guard let data = try? Data(contentsOf: renderFolder(mpeID: mpeID).appendingPathComponent("progress.json")),
              let p = try? JSONDecoder().decode(RenderProgress.self, from: data), p.active else { return nil }
        // A helper that quit mid-pass leaves the file: ignore it once the pass should long be over
        guard Date().timeIntervalSince1970 - p.time < max(20, p.passSeconds + 15) else { return nil }
        return p
    }

    /// What MPE+ Audio is actually playing (its set swaps at a quiet moment): MPE+ holds back the same notes.
    struct Playing: Codable, Equatable {
        var mode: String?
        var rendered: [String]
        var previews: [String]
    }

    static func writePlaying(_ p: Playing, mpeID: String) {
        if let d = try? JSONEncoder().encode(p) {
            try? d.write(to: renderFolder(mpeID: mpeID).appendingPathComponent("playing.json"), options: .atomic)
        }
    }

    static func playing(mpeID: String) -> Playing? {
        guard let d = try? Data(contentsOf: renderFolder(mpeID: mpeID).appendingPathComponent("playing.json")) else { return nil }
        return try? JSONDecoder().decode(Playing.self, from: d)
    }

    static func renderManifest(mpeID: String) -> RenderManifest? {
        guard let data = try? Data(contentsOf: renderFolder(mpeID: mpeID).appendingPathComponent("manifest.json")) else { return nil }
        return try? JSONDecoder().decode(RenderManifest.self, from: data)
    }

    /// What the helper's session map knows about a track (both plug-ins read it).
    struct TrackInfo: Decodable, Equatable {
        var midi: String?
        var audio: String?
        var instrument: String?
        var patchStatus: String?        // "none", "capturing", "ok", or "failed: …"
        var patchCapturedAt: Double?
        var patchNote: String?
        var renderStatus: String?
        // How the synth bends (measured by the helper's render twin; semitones, 0 = no pitch bend)
        var liveBendUp: Double?
        var liveBendDown: Double?
        var renderBendUp: Double?
        var renderBendDown: Double?
        var bendMethod: String?
        var methods: [String]?          // render methods this synth allows: "bend", "tune", "varispeed"
        var tuneName: String?           // the tuning control "tune" moves
        var renderMethod: String?       // what MPE+ Audio chose (nil = Automatic)
        var hardwareMIDI: String?       // hardware synth: the MIDI destination
        // Its profile (how MPE+ talks to it): built in, or learned with "Learn synth"
        var profileName: String?
        var profileBuiltIn: Bool?
        var profileLearned: Bool?
        var profileReadsSound: Bool?
        var profileSetsBend: Bool?
        var profileKnobs: Bool?
        var learnStatus: String?
        var soundChangedAt: Double?
        var hardwareChannel: Int?       // the synth's MIDI channel (set in MPE+ Audio; MPE+ follows it)
        var recordPolicy: String?       // nil (automatic), "stopped", "manual"
        var hardwarePatch: String?      // hardware: its current sound (patch hash), compared with the manifest's readyPatch
        var external: Bool?             // the track's instrument is Logic's External Instrument (a hardware synth)
        var mpeCapable: Bool?           // its synth takes per-note bends: MPE+ Audio isn't needed (false: it is)
        var eiMIDI: String?             // External Instrument's own MIDI destination, channel and input (read when its
        var eiChannel: Int?             // window is open; inputs [] = None)
        var eiInputs: [Int]?
    }

    /// Hardware: the synth's current sound isn't sampled yet (MPE+ just opened, or the patch was tweaked) and the
    /// helper is on it: both plug-ins show "Initialising" and nothing plays from the track meanwhile.
    static func initialising(info: TrackInfo?, manifest: RenderManifest?, progress: RenderProgress?) -> Bool {
        guard let info, info.hardwareMIDI != nil, info.recordPolicy != "manual" else { return false }
        guard let manifest else { return progress != nil }
        if manifest.sampling == true { return true }
        guard let want = info.hardwarePatch, manifest.readyPatch != want else { return false }
        let justChanged = info.soundChangedAt.map { Date().timeIntervalSince1970 - $0 < 3 } ?? false
        return progress != nil || justChanged
    }

    // MARK: One status, worded the same in both plug-ins (hardware synths and renders)

    enum TrackState: Equatable {
        case needsSetup(String)         // what's missing
        case learning(String)
        case recording(String)          // what the helper is doing (previews play meanwhile)
        case waiting(String)            // renders wait (Record now / Logic stops)
        case soundChanged(String)       // the synth's sound changed: sampled again, the previous sound plays meanwhile
        case upToDate
        case ready

        var title: String {
            switch self {
            case .needsSetup: return "Needs setup"
            case .learning: return "Learning"
            case .recording: return "Recording · previews playing"
            case .waiting: return "Waiting"
            case .soundChanged: return "Sound changed"
            case .upToDate: return "Up to date"
            case .ready: return "Ready"
            }
        }
        var detail: String? {
            switch self {
            case .needsSetup(let s), .learning(let s), .recording(let s), .waiting(let s), .soundChanged(let s): return s
            default: return nil
            }
        }
        var symbol: String {
            switch self {
            case .needsSetup: return "exclamationmark.circle"
            case .learning: return "ear"
            case .recording: return "waveform"
            case .waiting: return "pause.circle"
            case .soundChanged: return "exclamationmark.triangle"
            case .upToDate: return "checkmark.circle"
            case .ready: return "circle"
            }
        }
    }

    static func trackState(info: TrackInfo?, manifest: RenderManifest?, progress: RenderProgress?) -> TrackState {
        if manifest?.soundChanged == true {
            return .soundChanged("\(info?.instrument ?? "The synth")'s sound changed: it's sampled again for previews. Every note plays the previous sound until then.")
        }
        if let p = progress { return .recording(p.phase) }
        if let l = info?.learnStatus, !l.hasPrefix("Learned"), !l.hasPrefix("Couldn't") { return .learning(l) }
        if let info, info.hardwareMIDI != nil {
            if info.profileName == nil { return .needsSetup("Learn the synth") }
            if info.audio == nil { return .needsSetup("Put MPE+ Audio after the synth") }
            if info.midi == nil { return .needsSetup("Put MPE+ on this track") }
        }
        guard let m = manifest else { return .ready }
        let status = m.status ?? ""
        if status.hasPrefix("Click Record now") || status.contains("to record: click Record now") || status.hasPrefix("Recorded when Logic stops") {
            return .waiting(status)
        }
        if status.hasPrefix("Up to date") || status.hasPrefix("No clashes") { return .upToDate }
        return .ready
    }

    /// "Learn synth" clicked: the helper learns the hardware synth on `track` (on MIDI channel `channel`).
    static func requestLearn(track: String, audioID: String, channel: Int) {
        let dir = root.appendingPathComponent("helper-v2/learn", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let o: [String: Any] = ["track": track, "channel": channel, "time": Date().timeIntervalSince1970]
        if let d = try? JSONSerialization.data(withJSONObject: o) { try? d.write(to: dir.appendingPathComponent("\(audioID).json"), options: .atomic) }
    }



    // MARK: Hardware synths and render method (MPE+ Audio)
    //   helper-v2/hardware-io.json             helper -> MPE+ Audio: MIDI destinations, Logic's interface and its inputs
    //   helper-v2/audio-settings/<id>.json     MPE+ Audio -> helper: render method, hardware synth I/O
    //   helper-v2/transport.json               MPE+ -> helper: Logic is playing (hardware is recorded only when stopped)

    struct HardwareIO: Decodable, Equatable {
        var midi: [String]
        var device: String?
        var inputs: Int?
        var micAllowed: Bool?
    }

    /// The hardware synth's live sound, streamed by the helper for MPE+ Audio `id`.
    static func liveRing(audioID id: String) -> URL { root.appendingPathComponent("helper-v2/live/\(id).ring") }

    static func hardwareIO() -> HardwareIO? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("helper-v2/hardware-io.json")) else { return nil }
        return try? JSONDecoder().decode(HardwareIO.self, from: data)
    }

    static func writeAudioSettings(id: String, _ settings: [String: Any]) {
        let dir = root.appendingPathComponent("helper-v2/audio-settings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys]) {
            try? data.write(to: dir.appendingPathComponent("\(id).json"), options: .atomic)
        }
    }

    static func writeTransport(playing: Bool, beat: Double) {
        let file = root.appendingPathComponent("helper-v2/transport.json")
        let o: [String: Any] = ["playing": playing, "beat": beat, "time": Date().timeIntervalSince1970]
        if let data = try? JSONSerialization.data(withJSONObject: o) { try? data.write(to: file, options: .atomic) }
    }

    static func tracksInfo() -> [String: TrackInfo] {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("helper-v2/tracks-info.json")),
              let all = try? JSONDecoder().decode([String: TrackInfo].self, from: data) else { return [:] }
        return all
    }

    /// The user clicked Capture patch: the helper opens the track's synth window, saves the patch, closes it.
    /// Space pressed in MPE+'s window: Logic plays (true) or stops.
    static func requestTransport(play: Bool) {
        let id = "transport-" + UUID().uuidString
        try? FileManager.default.createDirectory(at: requests, withIntermediateDirectories: true)
        try? (play ? "play" : "stop").write(to: requests.appendingPathComponent("\(id).request"), atomically: true, encoding: .utf8)
    }

    static func requestCapture(track: String, audioID: String?, automatic: Bool = false) -> String? {
        let id = "capture-" + UUID().uuidString
        do {
            try FileManager.default.createDirectory(at: requests, withIntermediateDirectories: true)
            try (track + "\n" + (audioID ?? "") + (automatic ? "\nauto" : "")).write(to: requests.appendingPathComponent("\(id).request"), atomically: true, encoding: .utf8)
            return id
        } catch {
            return nil
        }
    }
}

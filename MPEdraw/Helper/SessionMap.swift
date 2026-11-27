//
//  SessionMap.swift
//  MPEdraw (helper)
//
//  MPE+'s session map: one per Logic project, stored INSIDE the project package
//  (MyProject.logicx/MPE Draw/session.json) with a backup in
//  ~/Library/Application Support/MPEdraw/sessions/.
//
//  It records, for each MPE+ instance (by its id), which track/region it belongs to, with
//  anchors to find that region again: track number + name, region name + bars, note fingerprint.
//
//  Talking to the plugins (all files in /private/tmp/MPEdrawDrops/helper-v2/):
//    instances/<token>.json   plugin heartbeat (written only after its gate opened)
//    commands/<token>.json    helper -> plugin: {"action":"assign","track":"13:inst 1"} / {"action":"newid"}
//    newslots.json            helper -> plugins: "a channel strip just gained an MPE+ slot on track X"
//                             (read by brand-new plugins that got no settings from Logic)
//    tracks-info.json         helper -> both plug-ins: per track: its MPE+ + MPE+ Audio, synth, captured patch
//
//  MPE+ Audio (kind "audio" in its heartbeat) is placed by counting "MPE+ Audio" slots per track.
//  Per-track records (synth, patch, linked plug-ins) live in `tracks` and follow renumbering like the entries.
//

#if os(macOS)
import AppKit
import ApplicationServices
import CoreMIDI

struct SessionEntry: Codable {
    struct Track: Codable, Equatable { var number: Int; var name: String }
    struct Region: Codable, Equatable { var name: String; var startBar: Double; var endBar: Double }
    var mpe: String                    // MPE+ instance id
    var track: Track
    var region: Region?
    var fingerprint: String?
    var windowRegions: [String]? = nil     // the regions its Piano Roll window was set to (name@start-end)
    var certain: Bool
    var updated: Date
    var orphanedAt: Date?              // plugin unloaded; deleted if it doesn't come back while the project stays open
}

/// What the map keeps per track (beyond the MPE+ entries): the synth, its captured patch, the plug-ins.
struct TrackRecord: Codable, Equatable {
    var midi: String?                  // MPE+ (MIDI FX) id
    var audio: String?                 // MPE+ Audio id
    var instrument: String?
    var component: [UInt32]?           // Audio Unit type, subtype, manufacturer (from the captured patch)
    var patchFile: String?             // relative to "MPE Draw/" in the project package
    var patchHash: String?
    var patchCapturedAt: Date?
    var patchStatus: String?           // none / capturing / ok / failed
    var patchNote: String?
    // How the synth bends, measured by the render twin (semitones; 0 = no pitch bend)
    var liveBendUp: Double?            // the captured patch's own range: Logic's synth, live
    var liveBendDown: Double?
    var renderBendUp: Double?          // the twin's range once MPE+ widened it (renders)
    var renderBendDown: Double?
    var bendMethod: String?            // "bend", "tune" or "varispeed" (what Automatic uses for renders)
    var methods: [String]?             // methods this synth allows ("bend", "tune", "varispeed")
    var tuneName: String?              // the tuning control the "tune" method moves
    // Chosen in MPE+ Audio
    var renderMethod: String?          // "auto" (nil), "bend", "tune", "varispeed"
    var hardwareMIDI: String?          // hardware synth: the MIDI destination it listens on
    var hardwareInputs: [Int]?         // …and the interface inputs it comes back on (1-based)
    var hardwareLatencyMs: Double?
    var hardwareTake: Int?             // "Record again" (after changing the synth's sound)
    var soundHash: String?             // hardware: its current sound (edit buffer dump), read through its profile
    var soundFile: String?             // hardware: that sound's dump, relative to "MPE Draw/" (sounds/<hash>.syx): the
                                       // track's own patch, put back into the synth when the track needs it
    var soundChangedAt: Date?
    var learnStatus: String?           // "Learn synth" in progress (shown in MPE+ Audio)
    var hardwareChannel: Int?          // the synth's MIDI channel (1-16), set in MPE+ Audio; MPE+ follows it
    var recordPolicy: String?          // nil/"auto", "stopped" (only while Logic is stopped), "manual" (Record now)
    var recordRequest: Int?            // "Record now" clicks
    var bounceRequest: Int?            // "Bounce to audio track" clicks (MPE+ Audio)
    // External Instrument's own settings (read when its window is open): MPE+ Audio takes them as the synth's I/O
    var stripInstrument: String?       // the instrument on the track's channel strip, as last read ("External" = hardware)
    var eiMIDI: String?
    var eiChannel: Int?
    var eiInputs: [Int]?               // [] = its Input is None (MPE+ Audio brings the sound in)
    /// The track's synth takes per-note bends (MPE): MPE+ plays it directly and MPE+ Audio isn't needed.
    /// false: one bend for all its notes (One channel + MPE+ Audio). nil: not known.
    var mpeCapable: Bool?

    /// A hardware synth's patch hash: its I/O, the "Record again" take and its current sound.
    static func hardwareHash(_ r: TrackRecord) -> String {
        "hw-\(r.hardwareMIDI ?? "?")-\((r.hardwareInputs ?? []).map(String.init).joined(separator: "."))-take\(r.hardwareTake ?? 0)-s\(r.soundHash ?? "?")"
    }

    /// Another synth: its bend is measured again.
    mutating func clearBend() {
        liveBendUp = nil; liveBendDown = nil; renderBendUp = nil; renderBendDown = nil
        bendMethod = nil; methods = nil; tuneName = nil
    }
}

struct SessionFile: Codable {
    var project: String
    var nextNumber: Int = 1
    var entries: [String: SessionEntry] = [:]   // "region1", "region2", ...
    var tracks: [String: TrackRecord]? = nil    // "13:Lead" -> synth, patch, plug-ins (before units: kept for old projects)
    /// The reference: one record per MPE+, filed under its own id (saved in the plug-in: it never changes when
    /// tracks are renumbered, renamed or share a name). Its synth, patch, sound, settings and MPE+ Audio.
    var units: [String: TrackRecord]? = nil
    /// MPE+ Audio id -> the MPE+ id that claimed it
    var audioPairs: [String: String]? = nil
}

struct InstanceBeat: Codable {
    var id: String
    var token: String          // changes every time the plugin is created (one per live instance)
    var since: Double
    var time: Double
    var track: String?         // what the plugin is linked to
    var known: String?         // a track it knows for sure (seen at insertion / given by the helper)
    var wants: Bool?           // fresh, but nobody saw where it was inserted: "which track am I on?"
    var restored: Bool         // got its settings from Logic
    var kind: String? = nil    // "audio" = MPE+ Audio; nil = MPE+ (MIDI FX)
    var sampleRate: Double? = nil
    var visible: Bool? = nil   // MPE+: its window is open
    var used: Double? = nil    // …last opened / clicked / typed in (the one in use)
    var partner: String? = nil // MPE+ Audio: the MPE+ it belongs to (saved in the plug-in)
    var copyOf: String? = nil  // a copy (duplicated track): the id it was copied from
}

final class SessionMap {
    static let shared = SessionMap()

    private let dir = URL(fileURLWithPath: "/private/tmp/MPEdrawDrops/helper-v2", isDirectory: true)
    private var instancesDir: URL { dir.appendingPathComponent("instances", isDirectory: true) }
    private var commandsDir: URL { dir.appendingPathComponent("commands", isDirectory: true) }
    private var newSlotsFile: URL { dir.appendingPathComponent("newslots.json") }

    private var timer: Timer?
    private(set) var projectPath: String?
    private var session: SessionFile?
    private var projectOpenedAt = Date.distantPast

    // New-slot detection: MPE+ slots per visible channel strip
    private var slotBaseline: [String: Int]?          // strip key -> number of MPE+ slots
    private var baselineSince = Date.distantPast

    func start() {
        guard timer == nil else { return }
        for d in [instancesDir, commandsDir] { try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in   // heavy parts run less often
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    // MARK: - Loop

    private func tick() {
        guard AXIsProcessTrusted(), let logic = LogicAX.findLogic() else {
            // Logic isn't running: no MPE plug-in uses a hardware synth any more (their bend range is set back)
            audioBeats = []
            hardwareTick()
            return
        }
        let app = AXUIElementCreateApplication(logic.processIdentifier)
        Perf.measure("map:project") { trackProject(app) }
        guard session != nil else { return }
        Perf.measure("map:tracks") { refreshTracks(app) }
        let allBeats = Perf.measure("map:instances") { liveInstances() }
        let beats = allBeats.filter { $0.kind != "audio" }
        midiBeats = beats
        audioBeats = allBeats.filter { $0.kind == "audio" }
        // Slot watching twice a second is enough to catch a fresh insert (the plugin waits up to 3 s)
        slotTick += 1
        if slotTick % 2 == 0 { Perf.measure("map:slots") { detectNewSlots(app) } }   // before duplicates: a copy gets its new track from this
        Perf.measure("synth watch") { SynthSettings.shared.watch(app: app, knownInstruments: SynthScanner.shared.knownInstruments) }
        Perf.measure("map:rest") {
            resolveDuplicates(beats, app: app)
            register(beats, app: app)
            reconcile(beats)
            placeCopies(app)
        }
        Perf.measure("map:audio") { audioTick(app) }
        Perf.measure("map:hardware") { hardwareTick() }
        Perf.measure("patch watch") { PatchCapture.shared.watch(app: app) }
        Perf.measure("map:drawings") { backUpDrawings() }
        publishTracksInfo()
    }

    // MARK: - Project + file

    private func trackProject(_ app: AXUIElement) {
        let main = LogicAX.elements(app, kAXWindowsAttribute).first { LogicAX.title($0).localizedCaseInsensitiveContains("Tracks") }
        guard let main, let doc: String = LogicAX.attribute(main, kAXDocumentAttribute),
              let url = URL(string: doc), url.pathExtension == "logicx" else {
            // No project open (closed, or between projects): stop, keep the file as it is
            if projectPath != nil {
                EventLog.log("project closed — session map kept")
                projectPath = nil; session = nil; slotBaseline = nil
            }
            return
        }
        let path = url.standardizedFileURL.path
        guard path != projectPath else { return }
        projectPath = path
        projectOpenedAt = Date()
        slotBaseline = nil
        trackRows = []
        recentNewTracks = []
        session = load(path) ?? SessionFile(project: path)
        migrateToUnits()
        restoreDrawings(path)
        // Entries orphaned last time get a fresh chance: their plugins log back in while the project loads
        for (k, e) in session?.entries ?? [:] where e.orphanedAt != nil { session?.entries[k]?.orphanedAt = Date() }
        EventLog.log("project: \(url.lastPathComponent) — session map has \(session?.entries.count ?? 0) entries (helper ready)")
    }

    private func packageFile(_ project: String) -> URL {
        URL(fileURLWithPath: project, isDirectory: true).appendingPathComponent("MPE Draw/session.json")
    }

    private func backupFile(_ project: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MPEdraw/sessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let name = (project.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "project").suffix(180)
        return base.appendingPathComponent("\(name).json")
    }

    private func load(_ project: String) -> SessionFile? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let d = try? Data(contentsOf: packageFile(project)), let s = try? decoder.decode(SessionFile.self, from: d) { return s }
        if let d = try? Data(contentsOf: backupFile(project)), let s = try? decoder.decode(SessionFile.self, from: d) {
            EventLog.log("session map: package copy missing, using the backup")
            return s
        }
        return nil
    }

    private func save() {
        guard let session, let project = projectPath else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(session) else { return }
        let pkg = packageFile(project)
        try? FileManager.default.createDirectory(at: pkg.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: pkg, options: .atomic)
        try? data.write(to: backupFile(project), options: .atomic)
    }

    // MARK: - Instances

    private func liveInstances() -> [InstanceBeat] {
        let now = Date().timeIntervalSince1970
        let files = (try? FileManager.default.contentsOfDirectory(at: instancesDir, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { f in
            guard let d = try? Data(contentsOf: f), let b = try? JSONDecoder().decode(InstanceBeat.self, from: d) else { return nil }
            if now - b.time > 6 { try? FileManager.default.removeItem(at: f); return nil }
            return b
        }
    }

    private func send(_ token: String, _ command: [String: String]) {
        guard let data = try? JSONSerialization.data(withJSONObject: command) else { return }
        try? data.write(to: commandsDir.appendingPathComponent("\(token).json"), options: .atomic)
    }

    private var duplicatedIDs: Set<String> = []
    private var commanded: [String: Date] = [:]      // token -> when a newid was sent (don't repeat it every tick)
    private var lastNotice: (track: String, time: Date)?

    /// Duplicated tracks / pasted slots copy the id: the newest copy gets a fresh id
    /// (and, if a slot was just inserted somewhere, that track).
    /// Tracks whose channel strip (on screen) has more MPE+s than live MPE+s claim them.
    private func unclaimedMIDISlots(_ app: AXUIElement) -> [String] {
        var slots: [String: Int] = [:]
        let stripTracks = trackKeysForStrips(lastStrips.map(\.key), app: app)
        for st in lastStrips { if let t = stripTracks[st.key] { slots[t] = max(slots[t] ?? 0, st.count) } }
        var claimed: [String: Int] = [:]
        for b in midiBeats where !duplicatedIDs.contains(b.id) { if let t = track(ofMIDI: b.id) ?? b.track { claimed[t, default: 0] += 1 } }
        // a duplicated id: the original keeps its track, the copy claims nothing yet
        for (_, group) in Dictionary(grouping: midiBeats.filter { duplicatedIDs.contains($0.id) }, by: \.id) {
            if let first = group.min(by: { $0.since < $1.since }), let t = track(ofMIDI: first.id) ?? first.track { claimed[t, default: 0] += 1 }
        }
        return slots.filter { $0.value > (claimed[$0.key] ?? 0) }.map(\.key)
    }

    private var recentCopies: [String: Date] = [:]          // token -> given a new id as a copy (main thread)

    private func resolveDuplicates(_ beats: [InstanceBeat], app: AXUIElement) {
        duplicatedIDs = []
        for (id, group) in Dictionary(grouping: beats, by: \.id) where group.count > 1 {
            duplicatedIDs.insert(id)
            for copy in group.sorted(by: { $0.since < $1.since }).dropFirst() {
                if let sent = commanded[copy.token], Date().timeIntervalSince(sent) < 5 { continue }
                // Give the new-track/new-slot detection a moment to say where the copy is
                let noticed = lastNotice.map { Date().timeIntervalSince($0.time) < 8 } ?? false
                if !noticed, Date().timeIntervalSince1970 - copy.since < 2 { continue }
                commanded[copy.token] = Date()
                recentCopies[copy.token] = Date()
                var command = ["action": "newid"]
                // Its track: the one with an MPE+ slot nobody claims (plug-in slots don't lie; same-named tracks do),
                // else the track that just appeared
                let unclaimed = unclaimedMIDISlots(app)
                if unclaimed.count == 1 { command["track"] = unclaimed[0] }
                else if let n = lastNotice, Date().timeIntervalSince(n.time) < 8 { command["track"] = n.track }
                EventLog.log("duplicate id \(id) (track copied?) -> instance \(copy.token.prefix(6)) gets a new id\(command["track"].map { " on \($0)" } ?? "")")
                send(copy.token, command)
            }
        }
    }

    private var copiesToPlace: [String: (beat: InstanceBeat, wrong: String)] = [:]   // token -> a copy on the wrong track
    private var copyPlacedLog: [String: Date] = [:]
    private var conflictSince: [String: Date] = [:]   // "track|ids" -> two MPE+s seen on one track since
    private var registered: Set<String> = []     // tokens already given their map entry

    /// A fresh MPE+ knows its track (from the insertion) but isn't in the map yet: identify the
    /// track's region, write the entry, and tell the plugin it may now ask for its window.
    private func register(_ beats: [InstanceBeat], app: AXUIElement) {
        for b in beats where !registered.contains(b.token) && !duplicatedIDs.contains(b.id) {
            if b.wants == true, b.known == nil, entry(for: b.id) == nil { census(for: b, beats: beats, app: app); continue }
            // Restored from the project but not in the map (project saved under a new name, or made before
            // the map existed): adopt it on the track it saved, with that track's region as anchor.
            if b.restored, b.known == nil, let saved = b.track, entry(for: b.id) == nil {
                registered.insert(b.token)
                guard trackRows.contains(where: { $0.key == saved }) else {
                    EventLog.log("map: restored MPE Draw \(b.id) says \(saved), but there's no such track now — left for its window request")
                    continue
                }
                let lane = LogicAX.trackLanes(app).first { RegionWindows.trackKey(LogicAX.desc($0)) == saved }
                let region = lane.flatMap { LogicAX.elements($0, kAXChildrenAttribute).first { LogicAX.role($0) == "AXLayoutItem" } }
                record(id: b.id, track: saved, regionName: region.map { LogicAX.regionName($0) },
                       regionHelp: region.flatMap { LogicAX.attribute($0, kAXHelpAttribute) }, certain: false)
                EventLog.log("map: adopted restored MPE Draw \(b.id) on \(saved) (from its saved settings)")
                continue
            }
            guard let known = b.known, entry(for: b.id) == nil else { continue }
            registered.insert(b.token)
            let lane = LogicAX.trackLanes(app).first { RegionWindows.trackKey(LogicAX.desc($0)) == known }
            let region = lane.flatMap { LogicAX.elements($0, kAXChildrenAttribute).first { LogicAX.role($0) == "AXLayoutItem" } }
            record(id: b.id, track: known, regionName: region.map { LogicAX.regionName($0) },
                   regionHelp: region.flatMap { LogicAX.attribute($0, kAXHelpAttribute) }, certain: true)
            if region == nil { EventLog.log("map: \(known) has no region yet — entry written with the track only") }
            let key = entry(for: b.id)?.key ?? "?"
            commanded[b.token] = Date()
            send(b.token, ["action": "mapped", "track": known, "entry": key])
            // (the synth check runs after the plugin's window request, not here)
        }
    }

    private var censusTries: [String: (count: Int, last: Date)] = [:]

    /// Nobody saw where this MPE+ was inserted (helper started later, strips hidden...): count.
    /// A track with more MPE+ slots than MPE+s that claim it is where the unclaimed one lives.
    private func census(for b: InstanceBeat, beats: [InstanceBeat], app: AXUIElement) {
        let tries = censusTries[b.token] ?? (0, .distantPast)
        guard Date().timeIntervalSince(tries.last) > 1.5 else { return }
        censusTries[b.token] = (tries.count + 1, Date())

        let list = strips(app)
        let stripTracks = trackKeysForStrips(list.map(\.key), app: app)
        var slots: [String: Int] = [:]
        let mixer = list.filter { $0.key.hasPrefix("mixer:") && stripTracks[$0.key] != nil }
        for s in list {                    // the Mixer's strips it can place, plus the inspector (= selected track)
            if let t = stripTracks[s.key] { slots[t] = max(slots[t] ?? 0, s.count) }
        }
        var claimed: [String: Int] = [:]
        for other in beats where other.token != b.token {
            let t = entry(for: other.id).map { "\($0.entry.track.number):\($0.entry.track.name)" } ?? other.known ?? other.track
            if let t { claimed[t, default: 0] += 1 }
        }
        let surplus = slots.filter { $0.value > (claimed[$0.key] ?? 0) }.map(\.key)
        let unclaimedCount = beats.filter { $0.wants == true && $0.known == nil && entry(for: $0.id) == nil }.count
        let detail = "slots \(slots.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")), claimed \(claimed.map { "\($0.key)=\($0.value)" }.joined(separator: " "))"
        if surplus.count == 1, mixer.isEmpty == false || unclaimedCount == 1, let track = surplus.first {
            EventLog.log("census: MPE Draw \(b.id) must be on \(track) (\(detail))")
            registered.insert(b.token)
            let lane = LogicAX.trackLanes(app).first { RegionWindows.trackKey(LogicAX.desc($0)) == track }
            let region = lane.flatMap { LogicAX.elements($0, kAXChildrenAttribute).first { LogicAX.role($0) == "AXLayoutItem" } }
            record(id: b.id, track: track, regionName: region.map { LogicAX.regionName($0) },
                   regionHelp: region.flatMap { LogicAX.attribute($0, kAXHelpAttribute) }, certain: !mixer.isEmpty)
            commanded[b.token] = Date()
            send(b.token, ["action": "mapped", "track": track, "entry": entry(for: b.id)?.key ?? "?"])
        } else if tries.count + 1 >= 3 {
            EventLog.log("census: can't tell where MPE Draw \(b.id) is (\(surplus.isEmpty ? "no track with a spare slot" : "candidates \(surplus.joined(separator: ", "))"); \(detail))")
            registered.insert(b.token)
            send(b.token, ["action": "unknown"])
        }
    }

    private var mixerInTracksMode = false
    private var stripTrackKeys: [String: String] = [:]
    private var stripTrackKeysTime = Date.distantPast

    /// Sends a command to every live MPE+ on a track.
    func sendToPlugins(onTrack track: String, _ command: [String: String]) {
        for b in liveInstances() {
            let t = entry(for: b.id).map { "\($0.entry.track.number):\($0.entry.track.name)" } ?? b.known ?? b.track
            if t == track { send(b.token, command) }
        }
    }

    /// Selects a Mixer channel strip so Logic selects its track, and returns that track (if its name matches).
    /// Silent Accessibility selection first; a single click on the strip's name only if Logic ignores that.
    private func trackBySelecting(strip: AXUIElement, name: String, app: AXUIElement) -> String? {
        func check(_ how: String) -> String? {
            guard let sel = selectedTrack(app: app), RegionWindows.displayName(sel) == name else { return nil }
            EventLog.log("new MPE Draw slot on a “\(name)” Mixer strip -> selected the strip (\(how)): \(sel)")
            return sel
        }
        if let area: AXUIElement = LogicAX.attribute(strip, kAXParentAttribute) {
            AXUIElementSetAttributeValue(area, kAXSelectedChildrenAttribute as CFString, [strip] as CFArray)
            usleep(200_000)
            if let t = check("accessibility") { return t }
        }
        if let field = LogicAX.elements(strip, kAXChildrenAttribute).first(where: { LogicAX.role($0) == "AXTextField" && LogicAX.desc($0) == "name" }),
           let f = RegionWindows.frame(field) {
            RegionWindows.click(at: CGPoint(x: f.midX, y: f.midY))
            usleep(250_000)
            if let t = check("click") { return t }
        }
        EventLog.log("new MPE Draw slot on a “\(name)” Mixer strip: selecting it didn't tell the track")
        return nil
    }

    /// The selected track (highlighted header), if any.
    func selectedTrack(app: AXUIElement) -> String? {
        let header = LogicAX.trackHeaders(app).first { (LogicAX.attribute($0, kAXSelectedAttribute) as Bool?) ?? false }
        return header.flatMap { RegionWindows.trackKey(LogicAX.desc($0)) }
    }

    /// The single track with this name, if exactly one exists.
    func onlyTrack(named name: String) -> String? {
        let matches = trackRows.filter { $0.name == name }
        return matches.count == 1 ? matches[0].key : nil
    }

    /// The channel strip (Mixer, else inspector) currently showing this track, if any is on screen.
    func stripElement(forTrack track: String, app: AXUIElement) -> AXUIElement? {
        if Date().timeIntervalSince(stripCacheTime) > 2 || stripCache.contains(where: { !LogicAX.isValid($0.element) }) {
            stripCache = findStrips(app); stripCacheTime = Date()
        }
        if Date().timeIntervalSince(stripTrackKeysTime) > 2 {
            stripTrackKeys = trackKeysForStrips(stripCache.map(\.key), app: app); stripTrackKeysTime = Date()
        }
        let keys = stripTrackKeys
        let matches = stripCache.filter { keys[$0.key] == track }
        return (matches.first { $0.key.hasPrefix("mixer:") } ?? matches.first)?.element
    }

    /// Strip key -> track key ("2:inst 1"), reading the track headers once.
    private func trackKeysForStrips(_ keys: [String], app: AXUIElement) -> [String: String] {
        let headers = LogicAX.trackHeaders(app)
        var trackKeys: [String] = []
        for h in headers { if let k = RegionWindows.trackKey(LogicAX.desc(h)), !trackKeys.contains(k) { trackKeys.append(k) } }
        trackKeys.sort { (Int($0.split(separator: ":")[0]) ?? 0) < (Int($1.split(separator: ":")[0]) ?? 0) }
        let selected = headers.first { (LogicAX.attribute($0, kAXSelectedAttribute) as Bool?) ?? false }
            .flatMap { RegionWindows.trackKey(LogicAX.desc($0)) }
        var out: [String: String] = [:]
        for key in keys {
            if key.hasPrefix("inspector:") { out[key] = selected; continue }
            guard let hash = key.lastIndex(of: "#"), let k = Int(key[key.index(after: hash)...]) else { continue }
            let name = String(key[key.index(key.startIndex, offsetBy: 6)..<hash])
            let same = trackKeys.filter { RegionWindows.displayName($0) == name }
            // A unique name is unambiguous; otherwise the Mixer's order only means track order in "Tracks" mode
            if same.count == 1 { out[key] = same[0] }
            else if mixerInTracksMode, k < same.count { out[key] = same[k] }
        }
        return out
    }

    /// Entries <-> live plugins: clear orphans that came back, drop orphans gone while the project stayed open.
    private func reconcile(_ beats: [InstanceBeat]) {
        guard var s = session else { return }
        var changed = false
        let liveIDs = Set(beats.map(\.id))
        for (key, var e) in s.entries {
            if liveIDs.contains(e.mpe), e.orphanedAt != nil {
                e.orphanedAt = nil; s.entries[key] = e; changed = true
            } else if let gone = e.orphanedAt, Date().timeIntervalSince(gone) > 30, !liveIDs.contains(e.mpe),
                      Date().timeIntervalSince(projectOpenedAt) > 90 {
                EventLog.log("session map: removed \(key) (MPE Draw \(e.mpe) was removed from \(e.track.number):\(e.track.name))")
                s.entries[key] = nil; changed = true
            }
        }
        // Plugins whose link the map knows better (e.g. after a re-find) get told
        for b in beats where !duplicatedIDs.contains(b.id) {
            if let sent = commanded[b.token], Date().timeIntervalSince(sent) < 5 { continue }
            guard let entry = s.entries.values.first(where: { $0.mpe == b.id }) else { continue }
            let key = "\(entry.track.number):\(entry.track.name)"
            if b.track != key {
                commanded[b.token] = Date()
                EventLog.log("map: telling MPE Draw \(b.id) its track is \(key) (it thought \(b.track ?? "none"))")
                send(b.token, ["action": "assign", "track": key])
            }
        }
        // One MPE+ per track (and so one MPE+ Audio, one patch): two live ones on the same track means one is
        // a copy that took the wrong track (a duplicated track). The newer one is placed again by its own slot.
        var byTrack: [String: [InstanceBeat]] = [:]
        for b in beats where !duplicatedIDs.contains(b.id) {
            if let t = s.entries.values.first(where: { $0.mpe == b.id }).map({ "\($0.track.number):\($0.track.name)" }) ?? b.track {
                byTrack[t, default: []].append(b)
            }
        }
        conflictSince = conflictSince.filter { byTrack[$0.key.components(separatedBy: "|")[0]].map { $0.count > 1 } ?? false }
        for (t, group) in byTrack where group.count > 1 {
            let key = "\(t)|" + group.map(\.id).sorted().joined(separator: ",")
            let first = conflictSince[key] ?? Date()
            conflictSince[key] = first
            guard Date().timeIntervalSince(first) > 4 else { continue }
            for copy in group.sorted(by: { $0.since < $1.since }).dropFirst() { copiesToPlace[copy.token] = (copy, t) }
        }
        if changed { session = s; save() }
    }

    // MARK: - Track numbers (they shift when tracks are inserted/removed above)

    /// A track as seen in the Tracks area: its key, name, and what's on it (regions: name + bars).
    private struct TrackRow: Equatable { var key: String; var name: String; var regions: [String] }
    private var trackRows: [TrackRow] = []
    private var trackListTime = Date.distantPast
    private var recentNewTracks: [(key: String, time: Date)] = []

    /// Notices renumbering and new tracks. Logic reuses its row objects by POSITION (row 4 stays "row 4"
    /// whatever track is in it), so tracks are followed by content instead: the old and new track lists
    /// are aligned in order, matching name + regions. Ties match from the top, because Logic puts a
    /// duplicate BELOW its original: the original keeps its MPE+, the copy is the new track.
    private func refreshTracks(_ app: AXUIElement, force: Bool = false) {
        guard force || Date().timeIntervalSince(trackListTime) > 1 else { return }
        trackListTime = Date()
        let lanes = LogicAX.trackLanes(app)
        guard !lanes.isEmpty else { return }
        // Logic lists only the regions that are on screen (rows scrolled away list none; regions scrolled
        // off left/right aren't listed). Keep what we saw before unless it should be visible and isn't.
        var viewport: CGRect?
        if let first = lanes.first {
            var current = first
            for _ in 0..<12 {
                guard let parent: AXUIElement = LogicAX.attribute(current, kAXParentAttribute) else { break }
                if LogicAX.role(parent) == "AXScrollArea" { viewport = RegionWindows.frame(parent); break }
                current = parent
            }
        }
        var now: [TrackRow] = []
        // A track added or removed: the same "number:name" is another track now (a duplicated track pushes the next
        // ones down), so regions seen before under that key aren't carried over (they made an empty copy look like
        // the track it pushed down, and the copy's plug-ins were put on the wrong track)
        let laneKeys = Set(lanes.compactMap { RegionWindows.trackKey(LogicAX.desc($0)) })
        let sameTracks = laneKeys.count == trackRows.count
        for lane in lanes {
            guard let key = RegionWindows.trackKey(LogicAX.desc(lane)), !now.contains(where: { $0.key == key }) else { continue }
            let items = LogicAX.elements(lane, kAXChildrenAttribute).filter { LogicAX.role($0) == "AXLayoutItem" }
            var regions = Self.regionSignature(items)
            for item in items { learnBarScale(item) }
            if sameTracks, let previous = trackRows.first(where: { $0.key == key }) {
                let rowHidden = viewport.map { v in RegionWindows.frame(lane).map { $0.maxY <= v.minY || $0.minY >= v.maxY } ?? false } ?? false
                for old in previous.regions where !regions.contains(old) {
                    // gone for real only if it should be on screen now
                    if rowHidden || !barRangeOnScreen(Self.parseRegion(old), viewport: viewport) { regions.append(old) }
                }
                regions.sort { (Self.parseRegion($0)?.start ?? 0) < (Self.parseRegion($1)?.start ?? 0) }
            }
            now.append(TrackRow(key: key, name: RegionWindows.displayName(key), regions: regions))
        }
        now.sort { (Int($0.key.split(separator: ":")[0]) ?? 0) < (Int($1.key.split(separator: ":")[0]) ?? 0) }
        let before = trackRows
        trackRows = now
        if before != now {
            // For plugins waiting on an empty track: regions per track (cheap for them to read)
            let counts = Dictionary(now.map { ($0.key, $0.regions.count) }, uniquingKeysWith: { a, _ in a })
            if let data = try? JSONSerialization.data(withJSONObject: counts) { try? data.write(to: dir.appendingPathComponent("tracks.json"), options: .atomic) }
            // Where each track's regions are, in quarter notes from bar 1 (MPE+ draws them)
            let sig = PianoRollMirror.shared.currentSignature
            let barLength = Double(sig.beats) * 4 / Double(max(1, sig.unit))
            var spans: [String: [[String: Any]]] = [:]
            for row in now {
                spans[row.key] = row.regions.compactMap { r -> [String: Any]? in
                    guard let p = Self.parseRegion(r), let at = r.lastIndex(of: "@") else { return nil }
                    return ["name": String(r[..<at]), "start": (p.start - 1) * barLength, "end": (p.end - 1) * barLength]
                }
            }
            if let data = try? JSONSerialization.data(withJSONObject: spans) { try? data.write(to: dir.appendingPathComponent("regions.json"), options: .atomic) }
        }
        guard !before.isEmpty, !now.isEmpty, before.map(\.key) != now.map(\.key) else { return }

        // Order-preserving alignment (longest common subsequence on name + regions), ties from the top
        let n = before.count, m = now.count
        var lcs = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                lcs[i][j] = (before[i].name == now[j].name && before[i].regions == now[j].regions)
                    ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
            }
        }
        var pairs: [(Int, Int)] = []
        var i = 0, j = 0
        while i < n && j < m {
            if before[i].name == now[j].name && before[i].regions == now[j].regions && lcs[i][j] == lcs[i + 1][j + 1] + 1 {
                pairs.append((i, j)); i += 1; j += 1
            } else if lcs[i][j + 1] >= lcs[i + 1][j] {
                j += 1      // now[j] is new
            } else {
                i += 1      // before[i] is gone
            }
        }
        // Renamed tracks (same regions, same place between matches): unmatched old/new side by side
        var matchedOld = Set(pairs.map { $0.0 }), matchedNew = Set(pairs.map { $0.1 })
        for oi in 0..<n where !matchedOld.contains(oi) {
            let pairsAbove = pairs.filter { $0.0 < oi }.count
            if let nj = (0..<m).first(where: { nj in
                !matchedNew.contains(nj) && !before[oi].regions.isEmpty && now[nj].regions == before[oi].regions
                    && pairs.filter { $0.1 < nj }.count == pairsAbove      // same place between matched tracks
            }) {
                pairs.append((oi, nj)); matchedOld.insert(oi); matchedNew.insert(nj)
            }
        }
        var mapping: [String: String] = [:]
        for (oi, nj) in pairs where before[oi].key != now[nj].key { mapping[before[oi].key] = now[nj].key }
        let added = (0..<m).filter { !matchedNew.contains($0) }.map { now[$0].key }
        let removed = (0..<n).filter { !matchedOld.contains($0) }.map { before[$0].key }
        recentNewTracks = recentNewTracks.filter { Date().timeIntervalSince($0.time) < 10 } + added.map { (key: $0, time: Date()) }
        if !added.isEmpty || !removed.isEmpty {
            EventLog.log("tracks: added \(added.isEmpty ? "-" : added.joined(separator: ", ")), removed \(removed.isEmpty ? "-" : removed.joined(separator: ", "))")
        }
        if !mapping.isEmpty { applyRenumbering(mapping) }
        // One new track (a duplicated track, say): a copied plug-in's id clash right after is on that track. Set after
        // the renumbering (which would otherwise move it to the track that was pushed down)
        if added.count == 1 { lastNotice = (added[0], Date()) }
    }

    /// A copied MPE+ sitting on the wrong track (same-named tracks: its region name can't tell): its real track is
    /// the one with an MPE+ slot that no live MPE+ claims. Placed there (once found; never by guessing again).
    private var lastPlaceCheck = Date.distantPast
    private func placeCopies(_ app: AXUIElement) {
        let live = Set(midiBeats.map(\.token))
        copiesToPlace = copiesToPlace.filter { live.contains($0.key) }
        guard !copiesToPlace.isEmpty || Date().timeIntervalSince(lastPlaceCheck) > 3 else { return }
        lastPlaceCheck = Date()
        var slots: [String: Int] = [:]
        let stripTracks = trackKeysForStrips(lastStrips.map(\.key), app: app)
        for st in lastStrips { if let t = stripTracks[st.key] { slots[t] = max(slots[t] ?? 0, st.count) } }
        var claimed: [String: Int] = [:]
        for b in midiBeats { if let t = track(ofMIDI: b.id) ?? b.track { claimed[t, default: 0] += 1 } }
        let surplus = slots.filter { $0.value > (claimed[$0.key] ?? 0) }.map(\.key)
        // An MPE+ on a track whose channel strip (on screen) has no MPE+ at all: it's on the wrong track
        // (a copy placed by a same-named track); with one track having an MPE+ nobody claims, that's its own
        if surplus.count == 1 {
            for b in midiBeats where copiesToPlace[b.token] == nil {
                guard let t = track(ofMIDI: b.id) ?? b.track, slots[t] == 0 else { continue }
                if let sent = commanded[b.token], Date().timeIntervalSince(sent) < 10 { continue }
                copiesToPlace[b.token] = (b, t)
            }
        }
        // A copy (last minute) whose MPE+ Audio (claimed by id) sits on another track, by its counted slot: the copy
        // is on that track (they were copied together); its own guess came from same-named tracks
        recentCopies = recentCopies.filter { Date().timeIntervalSince($0.value) < 60 && live.contains($0.key) }
        for b in midiBeats where recentCopies[b.token] != nil && copiesToPlace[b.token] == nil {
            guard let t = track(ofMIDI: b.id) ?? b.track,
                  let audio = audioBeats.first(where: { partner(ofAudio: $0) == b.id }), let target = audio.track, target != t,
                  mpeID(onTrack: target) == nil || mpeID(onTrack: target) == b.id else { continue }
            if let sent = commanded[b.token], Date().timeIntervalSince(sent) < 5 { continue }
            commanded[b.token] = Date()
            recentCopies[b.token] = nil
            if var sm = session {
                for (k, e) in sm.entries where e.mpe == b.id { sm.entries[k] = nil }
                session = sm
                save()
            }
            registered.remove(b.token)
            EventLog.log("map: copied MPE Draw \(b.id) thought \(t); its MPE Draw Audio \(audio.id) is on \(target) -> it's there")
            send(b.token, ["action": "assign", "track": target])
        }
        guard !copiesToPlace.isEmpty else { return }
        for (token, c) in copiesToPlace {
            if surplus.count == 1, let track = surplus.first {
                copiesToPlace[token] = nil
                guard var sm = session else { return }
                for (k, e) in sm.entries where e.mpe == c.beat.id { sm.entries[k] = nil }
                session = sm
                save()
                registered.remove(token)
                commanded[token] = Date()
                EventLog.log("map: two MPE Draws on \(c.wrong) -> \(c.beat.id) is a copy: its slot is on \(track)")
                send(token, ["action": "assign", "track": track])
            } else if Date().timeIntervalSince(copyPlacedLog[token] ?? .distantPast) > 20 {
                copyPlacedLog[token] = Date()
                EventLog.log("map: two MPE Draws on \(c.wrong) (\(c.beat.id) is a copy), its track can't be told: "
                             + (surplus.isEmpty ? "show its channel strip (select the track, or open the Mixer)" : "candidates \(surplus.joined(separator: ", "))"))
            }
        }
    }

    private func applyRenumbering(_ mapping: [String: String]) {
        EventLog.log("tracks renumbered: \(mapping.sorted { $0.key < $1.key }.map { "\($0.key) -> \($0.value)" }.joined(separator: ", "))")
        if var s = session {
            for (k, e) in s.entries {
                let old = "\(e.track.number):\(e.track.name)"
                guard let new = mapping[old], let number = Int(new.split(separator: ":")[0]) else { continue }
                s.entries[k]?.track = .init(number: number, name: RegionWindows.displayName(new))
            }
            if let tracks = s.tracks {
                var moved: [String: TrackRecord] = [:]
                for (k, r) in tracks { moved[mapping[k] ?? k] = r }
                s.tracks = moved
            }
            session = s
            save()
        }
        audioRemap.merge(mapping) { _, new in new }
        PianoRollMirror.shared.renumber(mapping)
        SynthScanner.shared.renumber(mapping)
        if let n = lastNotice, let new = mapping[n.track] { lastNotice = (new, n.time) }
        // Live plugins get "assign" from reconcile (their track no longer matches the map)
    }

    // MARK: - New slot detection (the moment a plugin is inserted)

    private func detectNewSlots(_ app: AXUIElement) {
        // Don't read "lots of strips appearing" right after a project opens as many inserts
        guard Date().timeIntervalSince(projectOpenedAt) > 4 else { slotBaseline = nil; return }
        let counts = slotCounts(app)
        defer { slotBaseline = counts; if counts.isEmpty { baselineSince = Date() } }
        guard let before = slotBaseline else { baselineSince = Date(); return }
        // A strip that wasn't there before only counts when exactly one strip appeared (duplicated track)
        let oneNewStrip = counts.count == before.count + 1
        let gained = counts.filter { $0.value > (before[$0.key] ?? (oneNewStrip ? 0 : Int.max)) }
        // The same track can show in the inspector AND the Mixer: one track gaining = one name gaining
        let names = Set(gained.keys.map { $0.hasPrefix("inspector:") ? String($0.dropFirst(10)) : String($0.dropFirst(6).prefix { $0 != "#" }) })
        let mixerGains = gained.keys.filter { $0.hasPrefix("mixer:") }
        _ = mixerGains
        // A whole new strip (duplicated track): the track that just appeared is the one
        if oneNewStrip {
            refreshTracks(app, force: true)
            let fresh = recentNewTracks.filter { Date().timeIntervalSince($0.time) < 3 }.map(\.key)
            if fresh.count == 1, let track = fresh.first {
                EventLog.log("new MPE Draw slot on a new track: \(track)")
                lastNotice = (track, Date())
                let note: [String: Any] = ["track": track, "time": Date().timeIntervalSince1970]
                if let data = try? JSONSerialization.data(withJSONObject: [note]) { try? data.write(to: newSlotsFile, options: .atomic) }
                return
            }
        }
        guard names.count == 1, Date().timeIntervalSince(baselineSince) > 1 else {
            if !gained.isEmpty { EventLog.log("MPE Draw slots appeared on several strips at once (\(gained.keys.sorted().joined(separator: ", "))) — not attributing") }
            return
        }
        // Inspector + Mixer strips of the same track both gain: they must all point at ONE track
        let resolved = trackKeysForStrips(Array(gained.keys), app: app)
        var tracks = Set(resolved.values)
        // Mixer in "All" mode with same-named tracks: the strip's order says nothing. But inserting a plug-in
        // on a Mixer strip selects its track in Logic, so the selected track (with that name) is the one.
        if tracks.isEmpty, let name = names.first, let selected = selectedTrack(app: app),
           RegionWindows.displayName(selected) == name {
            EventLog.log("new MPE Draw slot on a “\(name)” Mixer strip -> the selected track \(selected)")
            tracks = [selected]
        }
        // Still unknown: select that strip ourselves (Logic then selects its track) and read the track
        if tracks.isEmpty, let name = names.first, mixerGains.count == 1, let key = mixerGains.first,
           let strip = stripCache.first(where: { $0.key == key })?.element,
           let found = trackBySelecting(strip: strip, name: name, app: app) {
            tracks = [found]
        }
        guard tracks.count == 1, let track = tracks.first else {
            EventLog.log("new MPE Draw slot on \(gained.keys.sorted().joined(separator: ", ")), but couldn't tell the track (\(resolved))")
            return
        }
        EventLog.log("new MPE Draw slot detected on \(track)")
        lastNotice = (track, Date())
        let note: [String: Any] = ["track": track, "time": Date().timeIntervalSince1970]
        if let data = try? JSONSerialization.data(withJSONObject: [note]) { try? data.write(to: newSlotsFile, options: .atomic) }
    }

    /// Every visible channel strip that has a MIDI FX section: key + number of MPE+ slots.
    /// Key: "inspector:<name>" for the inspector's strip (= the selected track), "mixer:<name>#<k>" for the
    /// k-th Mixer strip with that name (Mixer strips are in track order; inserting other tracks doesn't shift it).
    /// Channel strips found by the last full search (slow, ~100 ms): redone every 2 s or when one goes stale.
    /// Between searches only the slots of the known strips are counted (fast).
    private var stripCache: [(key: String, name: String, element: AXUIElement)] = []
    private var slotCounts: [(element: AXUIElement, children: CFIndex, count: Int)] = []
    private var stripCacheTime = Date.distantPast

    private func strips(_ app: AXUIElement) -> [(key: String, name: String, count: Int)] {
        if Date().timeIntervalSince(stripCacheTime) > 2 || stripCache.contains(where: { !LogicAX.isValid($0.element) }) {
            stripCache = findStrips(app)
            stripCacheTime = Date()
        }
        return stripCache.map { strip in
            // Count MPE+ slots only when the strip's contents changed (child count), except the
            // inspector strip, which shows whichever track is selected
            var childCount: CFIndex = 0
            AXUIElementGetAttributeValueCount(strip.element, kAXChildrenAttribute as CFString, &childCount)
            let n: Int
            if !strip.key.hasPrefix("inspector:"),
               let cached = slotCounts.first(where: { CFEqual($0.element, strip.element) }), cached.children == childCount {
                n = cached.count
            } else {
                n = Self.mpeSlots(on: strip.element).midi
                slotCounts.removeAll { CFEqual($0.element, strip.element) }
                slotCounts.append((strip.element, childCount, n))
            }
            // The inspector strip shows whichever track is selected: re-read its name every time
            if strip.key.hasPrefix("inspector:") {
                let name = LogicAX.desc(strip.element)
                return ("inspector:\(name)", name, n)
            }
            return (strip.key, strip.name, n)
        }
    }

    private func findStrips(_ app: AXUIElement) -> [(key: String, name: String, element: AXUIElement)] {
        var out: [(key: String, name: String, element: AXUIElement)] = []
        mixerInTracksMode = false
        var ordinal: [String: Int] = [:]
        for window in LogicAX.elements(app, kAXWindowsAttribute) {
            // Plugin windows and Piano Roll windows have no channel strips
            guard (LogicAX.attribute(window, kAXSubroleAttribute) as String?) == "AXStandardWindow",
                  !LogicAX.title(window).contains("Piano Roll") else { continue }
            // Mixer filter: only "Tracks" lists strips in track order ("All" = creation order, with Preview etc.)
            if let tracksButton = LogicAX.find(in: window, maxDepth: 8, where: { LogicAX.role($0) == "AXRadioButton" && LogicAX.desc($0) == "Tracks" }),
               (LogicAX.attribute(tracksButton, kAXValueAttribute) as Int?) == 1 {
                mixerInTracksMode = true
            }
            let all = LogicAX.channelStrips(in: window).filter { Self.isStrip($0) }
            for strip in all {
                let name = LogicAX.desc(strip)
                // The inspector's strip says so in its help text ("Left inspector channel strip. ...")
                let help: String = LogicAX.attribute(strip, kAXHelpAttribute) ?? ""
                if help.localizedCaseInsensitiveContains("inspector channel strip") {
                    out.append(("inspector:\(name)", name, strip))
                } else {
                    let k = ordinal[name, default: 0]
                    ordinal[name] = k + 1
                    out.append(("mixer:\(name)#\(k)", name, strip))
                }
            }
        }
        return out
    }

    private static func isStrip(_ el: AXUIElement) -> Bool {
        LogicAX.role(el) == "AXLayoutItem"
            && LogicAX.findAll(in: el, maxDepth: 3) { LogicAX.desc($0) == "MIDI plug-in" }.isEmpty == false
    }

    private var slowWarned = Date.distantPast

    private func slotCounts(_ app: AXUIElement) -> [String: Int] {
        let t0 = Date()
        let list = strips(app)
        lastStrips = list
        let ms = Date().timeIntervalSince(t0) * 1000
        if ms > 60, Date().timeIntervalSince(slowWarned) > 30 {
            slowWarned = Date()
            EventLog.log("perf: slot scan took \(Int(ms)) ms over \(list.count) strips")
        }
        return Dictionary(list.map { ($0.key, $0.count) }, uniquingKeysWith: { a, _ in a })
    }
    private var lastStrips: [(key: String, name: String, count: Int)] = []

    private func trackKey(forStrip strip: String, app: AXUIElement) -> String? {
        let windows = LogicAX.elements(app, kAXWindowsAttribute)
        _ = windows
        let headers = LogicAX.trackHeaders(app)
        if strip.hasPrefix("inspector:") {
            let selected = headers.first { (LogicAX.attribute($0, kAXSelectedAttribute) as Bool?) ?? false }
            return selected.flatMap { RegionWindows.trackKey(LogicAX.desc($0)) }
        }
        // Mixer strip: the k-th strip named X -> the k-th track named X (both in track order)
        guard strip.hasPrefix("mixer:"), let hash = strip.lastIndex(of: "#"),
              let sameNameBefore = Int(strip[strip.index(after: hash)...]) else { return nil }
        let name = String(strip[strip.index(strip.startIndex, offsetBy: 6)..<hash])
        let keys = headers.compactMap { RegionWindows.trackKey(LogicAX.desc($0)) }
            .filter { RegionWindows.displayName($0) == name }
            .sorted { (Int($0.split(separator: ":")[0]) ?? 0) < (Int($1.split(separator: ":")[0]) ?? 0) }
        var unique: [String] = []
        for k in keys where !unique.contains(k) { unique.append(k) }
        return sameNameBefore < unique.count ? unique[sameNameBefore] : nil
    }

    // MARK: - MPE+ Audio + per-track records

    private var audioBeats: [InstanceBeat] = []
    private var midiBeats: [InstanceBeat] = []
    private var audioCommanded: [String: Date] = [:]
    private var audioRemap: [String: String] = [:]
    private var lastAudioCensus = Date.distantPast
    private var lastAudioCensusLog = Date.distantPast
    private var lastTracksInfo = Data()

    /// Old projects: each track record that names its MPE+ becomes that MPE+'s unit (once).
    private func migrateToUnits() {
        guard var s = session, let tracks = s.tracks else { return }
        var moved = 0
        for (_, r) in tracks {
            guard let id = r.midi, s.units?[id] == nil else { continue }
            if s.units == nil { s.units = [:] }
            s.units?[id] = r
            if let a = r.audio {
                if s.audioPairs == nil { s.audioPairs = [:] }
                if s.audioPairs?[a] == nil { s.audioPairs?[a] = id }
            }
            moved += 1
        }
        guard moved > 0 else { return }
        session = s
        save()
        EventLog.log("session map: \(moved) track record(s) filed under their MPE Draw's id")
    }

    /// The MPE+ an MPE+ Audio belongs to (live), if it's been claimed.
    func partner(ofAudio b: InstanceBeat) -> String? {
        let live = Set(midiBeats.map(\.id))
        if let p = session?.audioPairs?[b.id], live.contains(p) { return p }
        if let p = b.partner, live.contains(p), session?.audioPairs?[b.id] == nil || session?.audioPairs?[b.id] == p {
            // claimed before (saved in the plug-in) and nobody else has it now
            let taken = audioBeats.contains { $0.token != b.token && (session?.audioPairs?[$0.id] == p) }
            return taken ? nil : p
        }
        return nil
    }

    /// An MPE+ Audio's track = its MPE+'s track (unlinked: none).
    func track(ofAudio b: InstanceBeat) -> String? {
        partner(ofAudio: b).flatMap { track(ofMIDI: $0) }
    }

    private func pair(_ audio: InstanceBeat, with mpe: String, why: String) {
        guard var s = session else { return }
        if s.audioPairs == nil { s.audioPairs = [:] }
        for (a, m) in s.audioPairs ?? [:] where m == mpe && a != audio.id { s.audioPairs?[a] = nil }    // one each
        s.audioPairs?[audio.id] = mpe
        session = s
        updateUnit(mpe) { $0.audio = audio.id }
        var command = ["action": "pair", "mpe": mpe]
        if let t = track(ofMIDI: mpe) { command["track"] = t }
        send(audio.token, command)
        audioCommanded[audio.token] = Date()
        EventLog.log("map: MPE Draw \(mpe) claims MPE Draw Audio \(audio.id)\(command["track"].map { " (\($0))" } ?? "") — \(why)")
    }

    /// MPE+s claim their MPE+ Audios, by id, never by track name:
    /// 1. it was claimed before (its saved partner), 2. a copy pairs with the copy of its original's MPE+,
    /// 3. the MPE+ on the track where its slot was counted (otherwise it stays unlinked: never a guess).
    private func pairAudios() {
        let liveMIDI = midiBeats.filter { !duplicatedIDs.contains($0.id) }
        var mpeWithAudio = Set(audioBeats.compactMap { partner(ofAudio: $0) })
        var unpaired = audioBeats.filter { partner(ofAudio: $0) == nil && Date().timeIntervalSince1970 - $0.since > 1 }
        unpaired.removeAll { b in
            if let sent = audioCommanded[b.token], Date().timeIntervalSince(sent) < 2 { return true }
            return false
        }
        for a in unpaired {
            var choice: (String, String)?
            // 2. a copy: its saved partner is the original MPE+ (paired with the original MPE+ Audio)
            if let p = a.partner, let copy = liveMIDI.first(where: { $0.copyOf == p && !mpeWithAudio.contains($0.id) }) {
                choice = (copy.id, "copied together from \(p)")
            }
            // 1. its saved partner, free
            else if let p = a.partner, liveMIDI.contains(where: { $0.id == p }), !mpeWithAudio.contains(p) {
                choice = (p, "its saved MPE+")
            }
            // 3. where its slot was counted
            else if let t = a.track, let m = mpeID(onTrack: t), !mpeWithAudio.contains(m) {
                choice = (m, "same track (\(t))")
            }
            if let c = choice {
                pair(a, with: c.0, why: c.1)
                mpeWithAudio.insert(c.0)
            }
        }
    }

    /// A copied MPE+ (duplicated track) gets its original's record: synth, patch, sound, settings (not its
    /// MPE+ Audio: the copy's own claims it).
    private func cloneCopiedUnits() {
        for b in midiBeats {
            guard let from = b.copyOf, from != b.id, session?.units?[b.id] == nil, var r = session?.units?[from] else { continue }
            r.midi = b.id
            r.audio = nil
            updateUnit(b.id) { $0 = r }
            EventLog.log("map: copied MPE Draw \(b.id) gets \(from)'s record (\(r.hardwareMIDI ?? r.instrument ?? "synth"))")
        }
    }

    /// Tracks with a live MPE+: an MPE+ Audio only works for its track's MPE+ (MPE+ is the one that
    /// knows its track; an MPE+ Audio without one is "unlinked" and does nothing until one claims it).
    func pairedTracks() -> Set<String> {
        Set(midiBeats.compactMap { track(ofMIDI: $0.id) ?? $0.track })
    }

    private func audioTick(_ app: AXUIElement) {
        // A copied MPE+ Audio (duplicated track): the newest copy gets a new id
        for (_, group) in Dictionary(grouping: audioBeats, by: \.id) where group.count > 1 {
            for copy in group.sorted(by: { $0.since < $1.since }).dropFirst() {
                if let sent = audioCommanded[copy.token], Date().timeIntervalSince(sent) < 5 { continue }
                audioCommanded[copy.token] = Date()
                send(copy.token, ["action": "newid"])
                EventLog.log("MPE Draw Audio id \(copy.id) is copied -> instance \(copy.token.prefix(6)) gets a new id")
            }
        }
        // Tracks renumbered: tell them their new track (only where they physically are; what they do follows their MPE+)
        if !audioRemap.isEmpty {
            for b in audioBeats { if let t = b.track, let new = audioRemap[t] { send(b.token, ["action": "assign", "track": new]) } }
            audioRemap = [:]
        }
        cloneCopiedUnits()
        pairAudios()
        // Claimed ones: what was chosen in their window goes to their MPE+'s record (unlinked: it waits)
        for b in audioBeats {
            guard let m = partner(ofAudio: b), let t = track(ofMIDI: m) else { continue }
            if unit(m)?.audio != b.id { updateUnit(m) { $0.audio = b.id } }
            readAudioSettings(b.id, track: t, mpe: m)
        }
        // Hardware synths: their live sound streamed to MPE+ Audio
        LiveInput.shared.update(audioBeats.compactMap { b in
            guard let m = partner(ofAudio: b), let r = unit(m), r.hardwareMIDI != nil, let inputs = r.hardwareInputs, !inputs.isEmpty else { return nil }
            return LiveInput.Route(id: b.id, inputs: inputs)
        }.sorted { $0.id < $1.id })
        publishHardwareIO()
        // Fresh ones: the track with more MPE+ Audio slots than MPE+ Audios that claim it
        let waiting = audioBeats.filter { $0.track == nil && Date().timeIntervalSince1970 - $0.since > 1 }
        guard !waiting.isEmpty, Date().timeIntervalSince(lastAudioCensus) > 1 else { return }
        lastAudioCensus = Date()
        _ = strips(app)                         // fresh list of channel strips
        let counts = audioSlotCounts()
        let stripTracks = trackKeysForStrips(Array(counts.keys), app: app)
        var slots: [String: Int] = [:]
        for (strip, n) in counts where n > 0 {
            if let t = stripTracks[strip] { slots[t] = max(slots[t] ?? 0, n) }
        }
        var claimed: [String: Int] = [:]
        for b in audioBeats { if let t = b.track { claimed[t, default: 0] += 1 } }
        let surplus = slots.filter { $0.value > (claimed[$0.key] ?? 0) }.map(\.key)
        if waiting.count == 1, surplus.count == 1 {
            let b = waiting[0], track = surplus[0]
            if let sent = audioCommanded[b.token], Date().timeIntervalSince(sent) < 3 { return }
            audioCommanded[b.token] = Date()
            send(b.token, ["action": "assign", "track": track])
            EventLog.log("MPE Draw Audio \(b.id) is on \(track) (counted its slot)")
        } else if Date().timeIntervalSince(lastAudioCensusLog) > 10 {
            lastAudioCensusLog = Date()
            EventLog.log("MPE Draw Audio: \(waiting.count) without a track; tracks with an unclaimed slot: \(surplus.isEmpty ? "none on screen" : surplus.joined(separator: ", "))"
                         + " (show the track's channel strip: select it, or open the Mixer)")
        }
    }

    /// MPE+ slots on a channel strip, by kind. Narrow strips cut names short ("MPE+ A"), so the kind
    /// comes from WHERE the slot is: the strip lists its audio effects, then the instrument, then the
    /// "MIDI plug-in" button followed by the MIDI effects.
    static func mpeSlots(on strip: AXUIElement) -> (midi: Int, audio: Int) {
        let children = LogicAX.elements(strip, kAXChildrenAttribute)
        guard let midiButton = children.firstIndex(where: { LogicAX.desc($0) == "MIDI plug-in" }) else { return (0, 0) }
        var midi = 0, audio = 0
        for (i, c) in children.enumerated() where LogicAX.role(c) == "AXGroup" && (LogicAX.desc(c).hasPrefix("MPE+") || LogicAX.desc(c).hasPrefix("MPE Draw")) {
            if i > midiButton { midi += 1 } else { audio += 1 }
        }
        return (midi, audio)
    }

    // MARK: Settings chosen in MPE+ Audio (audio-settings/<id>.json): render method, hardware synth

    private var audioSettingsSeen: [String: Date] = [:]

    private func readAudioSettings(_ id: String, track: String, mpe: String) {
        let file = dir.appendingPathComponent("audio-settings/\(id).json")
        guard let date = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date,
              audioSettingsSeen[id] != date else { return }
        audioSettingsSeen[id] = date
        guard let d = try? Data(contentsOf: file), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return }
        let method = o["method"] as? String
        let hw = o["hardware"] as? [String: Any]
        updateUnit(mpe) { r in
            r.renderMethod = (method == nil || method == "auto") ? nil : method
            let policy = o["policy"] as? String
            r.recordPolicy = (policy == nil || policy == "auto") ? nil : policy
            r.recordRequest = o["recordRequest"] as? Int
            r.bounceRequest = o["bounceRequest"] as? Int
            r.hardwareChannel = hw?["channel"] as? Int
            if let hw, let midi = hw["midi"] as? String, !midi.isEmpty, let inputs = hw["inputs"] as? [Int], !inputs.isEmpty {
                let latency = (hw["latencyMs"] as? Double) ?? 0
                let take = (hw["take"] as? Int) ?? 0
                if r.hardwareMIDI != midi || r.hardwareInputs != inputs || r.hardwareLatencyMs != latency || r.hardwareTake != take {
                    if r.hardwareMIDI != midi { r.soundHash = nil }      // another synth: its sound is read again
                    r.hardwareMIDI = midi
                    r.hardwareInputs = inputs
                    r.hardwareLatencyMs = latency
                    r.hardwareTake = take
                    r.patchHash = TrackRecord.hardwareHash(r)   // latency: applied by MPE+ Audio, no new recording
                    r.patchStatus = "ok"
                    r.patchCapturedAt = Date()
                    r.instrument = midi
                    r.patchNote = nil
                    r.patchFile = nil
                    r.clearBend()
                }
            } else if r.hardwareMIDI != nil {
                r.hardwareMIDI = nil; r.hardwareInputs = nil; r.hardwareLatencyMs = nil; r.hardwareTake = nil
                r.patchHash = nil; r.patchStatus = "none"; r.patchCapturedAt = nil
                r.instrument = nil
                r.clearBend()
            }
        }
        DispatchQueue.main.async { RenderEngine.shared.patchChanged() }
        let hwText = hw.map { " — hardware \($0["midi"] as? String ?? "?"), inputs " + ((($0["inputs"] as? [Int]) ?? []).map(String.init).joined(separator: "-")) } ?? ""
        EventLog.log("MPE Draw Audio \(id) on \(track): render method \(method ?? "auto")\(hwText)")
    }

    // MARK: Hardware synths: their profiles (sound, bend range set back), Learn synth

    private var lastRestoreCheck = Date.distantPast
    private var soundChecking: Set<String> = []
    private var lastSoundCheck: [String: Date] = [:]
    private var activityHandled: [String: Date] = [:]
    private let profileQueue = DispatchQueue(label: "MPE Draw synth profiles", qos: .utility)

    private func hardwareTick() {
        // Hardware synths an MPE plug-in uses right now
        var inUse: [String: String] = [:]                 // MIDI port -> the track whose sound the synth holds
        var users: [String: [String]] = [:]               // MIDI port -> every track using it
        loadProjectSounds()
        for b in audioBeats { if let t = track(ofAudio: b), let m = trackRecord(t)?.hardwareMIDI { users[m, default: []].append(t) } }
        for (port, tracks) in users {
            // A track new on this synth: its sound is what the synth holds now (edited from there)
            if let current = SynthProfiles.shared.currentSound(port: port) {
                for t in tracks where trackRecord(t)?.soundHash == nil { setSound(track: t, port: port, hash: current) }
            }
            // The MPE+ in use (window open, last opened or clicked) is the only one whose patch the synth's knobs
            // change: its sound is put back into the synth, and changes count only while the synth holds it. With no
            // MPE+ open on this synth, a change belongs to no track (nothing is sampled again).
            let open = midiBeats.filter { $0.visible == true }.compactMap { b -> (track: String, used: Double)? in
                guard let t = track(ofMIDI: b.id) ?? b.track, tracks.contains(t) else { return nil }
                return (t, b.used ?? 0)
            }
            // Never read yet: read it once (it becomes the sound of the tracks that have none)
            if SynthProfiles.shared.currentSound(port: port) == nil, let first = tracks.sorted().first { inUse[port] = first }
            let inUseNow = open.max(by: { $0.used < $1.used })?.track
            if SynthProfiles.shared.setActive(port: port, track: inUseNow) {
                RenderEngine.shared.activeChanged()        // waiting recordings of the other tracks go on, or wait
            }
            guard let active = inUseNow else { continue }
            let own = trackRecord(active)?.soundHash
            let current = SynthProfiles.shared.currentSound(port: port)
            if let own, current != nil, current != own {
                RenderEngine.shared.putBackSound(own, port: port, track: active)
            } else if SynthProfiles.shared.owner(port: port) != active, own == nil || current == own {
                SynthProfiles.shared.setOwner(port: port, track: active)
            }
            if SynthProfiles.shared.owner(port: port) == active, own == nil || current == own || current == nil { inUse[port] = active }
            if lastActive[port] != active {
                lastActive[port] = active
                EventLog.log("hardware: \(port)'s patch belongs to \(active) now (its MPE Draw is the one in use)")
            }
        }
        // Several tracks on one synth: every note of theirs is recorded (the synth holds one sound at a time, so none
        // can play live); planned again when that changes
        let shared = Set(users.filter { $0.value.count > 1 }.flatMap(\.value))
        if shared != sharedHardwareTracks {
            sharedHardwareTracks = shared
            EventLog.log("hardware: tracks sharing a synth: \(shared.isEmpty ? "none" : shared.sorted().joined(separator: ", "))")
            RenderEngine.shared.patchChanged()
        }
        if Date().timeIntervalSince(lastRestoreCheck) > 1 {
            lastRestoreCheck = Date()
            RenderEngine.shared.forgetHardware(SynthProfiles.shared.restoreBend(except: Set(users.keys)))
        }
        learnTick()
        for (port, track) in inUse { watchSound(port: port, track: track) }
    }

    /// The synth's sound: asked for when Logic stops, after knob moves and every few seconds while stopped.
    /// Synths without a readable sound but reporting knob moves: a knob move = a new sound.
    /// The track's own patch (the synth's edit buffer dump) kept in the project: MPE Draw/sounds/<hash>.syx.
    private func saveSound(track: String, hash: String) {
        guard let project = projectPath, let bytes = SynthProfiles.shared.dumpBytes(hash) else { return }
        let relative = "sounds/\(hash).syx"
        let file = URL(fileURLWithPath: project, isDirectory: true).appendingPathComponent("MPE Draw/\(relative)")
        if !FileManager.default.fileExists(atPath: file.path) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(bytes).write(to: file, options: .atomic)
        }
        if trackRecord(track)?.soundFile != relative { updateTrack(track) { $0.soundFile = relative } }
    }

    /// The tracks' own patches saved in the project, known to the synth profiles (to be put back into the synth).
    private var soundsLoaded: Set<String> = []
    private func loadProjectSounds() {
        guard let project = projectPath, let s = session else { return }
        var tracks = s.tracks ?? [:]
        for (id, r) in s.units ?? [:] { if let t = track(ofMIDI: id) { tracks[t] = r } }
        for (key, r) in tracks {
            if let hash = r.soundHash, r.soundFile == nil, r.hardwareMIDI != nil, SynthProfiles.shared.dumpBytes(hash) != nil {
                saveSound(track: key, hash: hash)          // read before sounds were kept in the project
            }
            guard let hash = r.soundHash, let relative = r.soundFile, !soundsLoaded.contains(hash) else { continue }
            soundsLoaded.insert(hash)
            let file = URL(fileURLWithPath: project, isDirectory: true).appendingPathComponent("MPE Draw/\(relative)")
            if let d = try? Data(contentsOf: file) { SynthProfiles.shared.remember([UInt8](d), hash: hash) }
        }
    }

    /// The instrument read on the track's channel strip (SynthScanner). A change is the track's synth changing: a hardware
    /// set-up goes when it's no longer External Instrument, a captured patch goes when it's another synth (MPE+ and
    /// MPE+ Audio then show what the new one needs).
    func setMPECapable(track: String, instrument: String, _ capable: Bool?) {
        guard let r = trackRecord(track), r.mpeCapable != capable || (capable == nil && r.mpeCapable != nil) else { return }
        updateTrack(track) { $0.mpeCapable = capable }
        if let capable {
            EventLog.log("synth: \(instrument) on \(track) \(capable ? "does MPE -> MPE Draw Audio not needed" : "has no MPE -> One channel + MPE Draw Audio")")
        }
    }

    func setStripInstrument(track: String, instrument: String) {
        guard instrument != "?", let r = trackRecord(track), r.stripInstrument != instrument else { return }
        let old = r.stripInstrument
        let external = instrument == "External" || instrument.hasPrefix("External Instrument")
        let staleHardware = !external && r.hardwareMIDI != nil     // a plug-in synth now: the hardware set-up is gone
        updateTrack(track) { r in
            r.stripInstrument = instrument
            // Another synth: an old capture failure isn't about this one
            if old != nil, old != instrument, r.patchStatus?.hasPrefix("failed") == true { r.patchStatus = "none"; r.patchNote = nil }
            if !external, r.hardwareMIDI != nil {
                r.hardwareMIDI = nil; r.hardwareInputs = nil; r.hardwareLatencyMs = nil; r.hardwareTake = nil
                r.soundHash = nil; r.soundFile = nil; r.eiMIDI = nil; r.eiChannel = nil; r.eiInputs = nil
                r.patchHash = nil; r.patchStatus = "none"; r.patchCapturedAt = nil; r.patchFile = nil; r.patchNote = nil
                r.instrument = instrument
                r.clearBend()
            } else if old != nil, !external, let was = r.instrument, was != instrument {
                r.patchHash = nil; r.patchStatus = "none"; r.patchCapturedAt = nil; r.patchFile = nil; r.patchNote = nil
                r.component = nil
                r.instrument = instrument
                r.clearBend()
            }
        }
        if old != nil || staleHardware {
            EventLog.log("synth: \(track)'s instrument changed: \(old ?? "hardware") -> \(instrument)\(external ? " (hardware)" : "")")
            RenderEngine.shared.patchChanged()
        }
    }

    func setExternalInstrument(track: String, midi: String?, channel: Int?, inputs: [Int]?) {
        guard let r = trackRecord(track) else { return }
        if r.eiMIDI == midi ?? r.eiMIDI, r.eiChannel == channel ?? r.eiChannel, r.eiInputs == inputs ?? r.eiInputs { return }
        updateTrack(track) { r in
            if let midi { r.eiMIDI = midi }
            if let channel { r.eiChannel = channel }
            if let inputs { r.eiInputs = inputs }
        }
    }

    private var lastActive: [String: String] = [:]           // port -> track whose MPE+ is in use (logged)
    private(set) var sharedHardwareTracks: Set<String> = []   // tracks on a hardware synth another track uses too
    private var soundPending: Set<String> = []          // ports whose sound may be changing (main thread)
    private var controlsPlayedOn: Set<String> = []      // ports whose panel MPE+'s control lines moved this playback

    private func watchSound(port: String, track: String) {
        guard let profile = SynthProfiles.shared.profile(forPort: port), !soundChecking.contains(port) else { return }
        // Control lines (Cutoff…) move the synth's panel while Logic plays: not the user's tweak. Nothing is read
        // meanwhile; when it stops, the track's own sound goes back in.
        if RenderEngine.shared.tracksWithControls.contains(track) {
            if RenderEngine.logicPlaying() { controlsPlayedOn.insert(port); return }
            if controlsPlayedOn.remove(port) != nil {
                soundChecking.insert(port)
                profileQueue.async {
                    SynthProfiles.shared.restoreSound(port: port)
                    DispatchQueue.main.async { MainActor.assumeIsolated { self.soundChecking.remove(port) } }
                }
                return
            }
        }
        let now = Date()
        let activity = SynthProfiles.shared.lastActivity(port: port)
        if profile.editBufferRequests.isEmpty {
            guard profile.transmitsParams == true, let a = activity, a != activityHandled[port], now.timeIntervalSince(a) > 1.5 else { return }
            activityHandled[port] = a
            setSound(track: track, port: port, hash: "k\(Int(a.timeIntervalSince1970))")
            return
        }
        // Read every second, and every 0.3 s while a knob is touched or a change isn't decided: a tweak is followed
        // live (and seen being brought back) and decided as soon as the hand is off
        let last = lastSoundCheck[port] ?? .distantPast
        let touching = activity.map { now.timeIntervalSince($0) < 1 } ?? false
        let first = trackRecord(track)?.soundHash == nil && now.timeIntervalSince(last) > 2
        let periodic = now.timeIntervalSince(last) > (soundPending.contains(port) || touching ? 0.3 : 1)
        guard first || periodic else { return }
        soundChecking.insert(port)
        lastSoundCheck[port] = now
        profileQueue.async {
            let h = SynthProfiles.shared.soundHash(port: port)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.soundChecking.remove(port)
                    if h?.pending == true { self.soundPending.insert(port) } else { self.soundPending.remove(port) }
                    if let h, !h.pending { self.setSound(track: track, port: port, hash: h.hash) }
                }
            }
        }
    }

    private func setSound(track: String, port: String, hash: String) {
        guard let r = trackRecord(track), r.hardwareMIDI == port, r.soundHash != hash else { return }
        let first = r.soundHash == nil
        updateTrack(track) { r in
            r.soundHash = hash
            r.soundChangedAt = Date()
            r.patchHash = TrackRecord.hardwareHash(r)
        }
        EventLog.log("profiles: \(port)'s sound \(first ? "read" : "changed") (\(hash))\(first ? "" : " -> its notes are recorded again")")
        saveSound(track: track, hash: hash)
        RenderEngine.shared.patchChanged()
    }

    /// "Learn synth" clicked in MPE+ Audio (helper-v2/learn/<audio id>.json).
    private func learnTick() {
        let learnDir = dir.appendingPathComponent("learn", isDirectory: true)
        for f in (try? FileManager.default.contentsOfDirectory(at: learnDir, includingPropertiesForKeys: nil)) ?? [] where f.pathExtension == "json" {
            defer { try? FileManager.default.removeItem(at: f) }
            guard let d = try? Data(contentsOf: f), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  let track = o["track"] as? String, let r = trackRecord(track), let port = r.hardwareMIDI, let inputs = r.hardwareInputs else { continue }
            let channel = (o["channel"] as? Int).map { UInt8(max(0, min(15, $0 - 1))) }
            setLearnStatus(track, "Starting…")
            EventLog.log("user: learn the synth on \(port) (track \(track))")
            RenderEngine.shared.learn(track: track, port: port, inputs: inputs, mpe: r.midi, channel: channel)
        }
    }

    func setLearnStatus(_ track: String, _ status: String?) {
        updateTrack(track) { $0.learnStatus = status }
        publishTracksInfo()
    }

    /// hardware-io.json: MIDI destinations and the interface's inputs, for MPE+ Audio's pickers.
    private var lastHardwareIO = Date.distantPast
    private func publishHardwareIO() {
        guard Date().timeIntervalSince(lastHardwareIO) > 4 else { return }
        lastHardwareIO = Date()
        var midi: [String] = []
        for i in 0..<MIDIGetNumberOfDestinations() {
            let n = HardwarePlayer.name(of: MIDIGetDestination(i))
            if !n.isEmpty, !n.localizedCaseInsensitiveContains("MPE Draw") && !n.localizedCaseInsensitiveContains("MPE+") { midi.append(n) }
        }
        var out: [String: Any] = ["midi": midi, "micAllowed": LiveInput.shared.micAllowed]
        if let device = HardwarePlayer.logicInputDevice() {
            out["device"] = device.name
            out["inputs"] = HardwarePlayer.inputCount(device.id)
        }
        if let data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) {
            try? data.write(to: dir.appendingPathComponent("hardware-io.json"), options: .atomic)
        }
    }

    /// "MPE+ Audio" slots on each visible channel strip.
    private func audioSlotCounts() -> [String: Int] {
        var out: [String: Int] = [:]
        for strip in stripCache where LogicAX.isValid(strip.element) {
            let key = strip.key.hasPrefix("inspector:") ? "inspector:\(LogicAX.desc(strip.element))" : strip.key
            out[key] = Self.mpeSlots(on: strip.element).audio
        }
        return out
    }

    /// A track's record = the record of the MPE+ on it (filed under that MPE+'s id). A track with no MPE+
    /// keeps an old-style record under its "number:name" (read only for old projects).
    func trackRecord(_ track: String) -> TrackRecord? {
        if let id = mpeID(onTrack: track) { return session?.units?[id] ?? session?.tracks?[track] }
        return session?.tracks?[track]
    }

    func unit(_ id: String) -> TrackRecord? { session?.units?[id] }

    /// The MPE+ on a track: the live one (the oldest, if a copy hasn't moved yet), else the map's entry.
    func mpeID(onTrack track: String) -> String? {
        if let live = midiBeats.filter({ (self.track(ofMIDI: $0.id) ?? $0.track) == track }).min(by: { $0.since < $1.since }) { return live.id }
        return session?.entries.values.first { "\($0.track.number):\($0.track.name)" == track }?.mpe
    }

    func updateUnit(_ id: String, _ change: (inout TrackRecord) -> Void) {
        guard var s = session else { return }
        var record = s.units?[id] ?? TrackRecord()
        let before = record
        change(&record)
        record.midi = id
        guard record != before else { return }
        if s.units == nil { s.units = [:] }
        s.units?[id] = record
        session = s
        save()
        publishTracksInfo()
    }

    func updateTrack(_ track: String, _ change: (inout TrackRecord) -> Void) {
        guard var s = session else { return }
        if let id = mpeID(onTrack: track) {
            if s.units?[id] == nil, let old = s.tracks?[track] {           // first write: the old record moves in
                if s.units == nil { s.units = [:] }
                s.units?[id] = old
                session = s
            }
            updateUnit(id, change)
            return
        }
        var record = s.tracks?[track] ?? TrackRecord()
        let before = record
        change(&record)
        guard record != before else { return }
        if s.tracks == nil { s.tracks = [:] }
        s.tracks?[track] = record
        session = s
        save()
        publishTracksInfo()
    }

    /// The track of an MPE+ (MIDI FX), from its map entry.
    func track(ofMIDI id: String) -> String? {
        entry(for: id).map { "\($0.entry.track.number):\($0.entry.track.name)" }
    }

    // MARK: - MPE Draw's drawings, kept in the project (MyProject.logicx/MPE Draw/drawings/<id>.json)
    //
    // Every MPE+ keeps a running copy of its settings + curves (plugin-state/<id>.json, at most twice a
    // second). The map copies it into the project every few seconds, so a crash or a close without saving loses
    // nothing. When the project opens, those copies are put back as <id>.recover.json: an MPE+ whose copy is
    // newer than what Logic restored asks whether to recover it.

    private var lastDrawingsBackup = Date.distantPast
    private var backedUp: [String: Date] = [:]
    private var runningStateDir: URL { dir.appendingPathComponent("plugin-state", isDirectory: true) }

    private func drawingsDir(_ project: String) -> URL {
        URL(fileURLWithPath: project, isDirectory: true).appendingPathComponent("MPE Draw/drawings", isDirectory: true)
    }

    private func backUpDrawings() {
        guard let project = projectPath, Date().timeIntervalSince(lastDrawingsBackup) > 3 else { return }
        lastDrawingsBackup = Date()
        let fm = FileManager.default
        for b in midiBeats {
            let running = runningStateDir.appendingPathComponent("\(b.id).json")
            guard let date = (try? fm.attributesOfItem(atPath: running.path))?[.modificationDate] as? Date,
                  backedUp[b.id] != date, let data = try? Data(contentsOf: running) else { continue }
            let target = drawingsDir(project)
            try? fm.createDirectory(at: target, withIntermediateDirectories: true)
            try? data.write(to: target.appendingPathComponent("\(b.id).json"), options: .atomic)
            backedUp[b.id] = date
        }
    }

    /// Project opened: its kept drawings go next to the running copies, for the MPE+s to compare.
    private func restoreDrawings(_ project: String) {
        let fm = FileManager.default
        backedUp = [:]
        try? fm.createDirectory(at: runningStateDir, withIntermediateDirectories: true)
        let files = (try? fm.contentsOfDirectory(at: drawingsDir(project), includingPropertiesForKeys: nil)) ?? []
        var n = 0
        // Also the newest copy per TRACK: the MPE+ Logic restores may be another one than the one that drew
        // (removed and inserted again without saving), so it can recover by its track too
        var newestByTrack: [String: (savedAt: Double, file: URL)] = [:]
        for f in files where f.pathExtension == "json" {
            let id = f.deletingPathExtension().lastPathComponent
            let target = runningStateDir.appendingPathComponent("\(id).recover.json")
            try? fm.removeItem(at: target)
            if (try? fm.copyItem(at: f, to: target)) != nil { n += 1 }
            if let d = try? Data(contentsOf: f), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
               let track = o["linkedTrack"] as? String, let at = o["savedAt"] as? Double, at > (newestByTrack[track]?.savedAt ?? 0) {
                newestByTrack[track] = (at, f)
            }
        }
        for (track, newest) in newestByTrack {
            let target = runningStateDir.appendingPathComponent("track-\(Self.fileSafe(track)).recover.json")
            try? fm.removeItem(at: target)
            try? fm.copyItem(at: newest.file, to: target)
        }
        if n > 0 { EventLog.log("drawings: \(n) MPE Draw copies kept in the project are ready to compare") }
    }

    /// "13:Lead" -> "13-Lead" (file names)
    static func fileSafe(_ track: String) -> String {
        String(track.map { $0.isLetter || $0.isNumber ? $0 : "-" }.prefix(60))
    }

    /// Tracks with a captured patch, and their instrument (to capture again when its window closes).
    func capturedTracks() -> [(track: String, instrument: String)] {
        // Each MPE+'s own record, on its track now; old-style records only for tracks without one
        var byTrack: [String: TrackRecord] = [:]
        for (k, r) in session?.tracks ?? [:] where mpeID(onTrack: k) == nil { byTrack[k] = r }
        for (id, r) in session?.units ?? [:] { if let t = track(ofMIDI: id) { byTrack[t] = r } }
        return byTrack.compactMap { k, r in
            guard r.patchStatus == "ok", r.hardwareMIDI == nil, let i = r.instrument else { return nil }
            return (k, i)
        }
    }

    /// Where an MPE Draw's renders are kept in the project (MyProject.logicx/MPE Draw/renders/<id>).
    func projectRendersFolder(mpeID: String) -> URL? {
        guard let project = projectPath else { return nil }
        return URL(fileURLWithPath: project, isDirectory: true).appendingPathComponent("MPE Draw/renders/\(mpeID)", isDirectory: true)
    }

    /// Is this MPE+ (MIDI FX) loaded right now?
    func isLiveMIDI(_ id: String) -> Bool { midiBeats.contains { $0.id == id } }

    /// The live MPE+ Audio on a track, if there is one.
    func liveAudio(onTrack track: String) -> InstanceBeat? { audioBeats.first { self.track(ofAudio: $0) == track } }

    /// A captured patch, kept inside the project: MyProject.logicx/MPE Draw/patches/<track>-<hash>.plist
    func storePatch(_ data: Data, track: String, hash: String) -> String? {
        guard let project = projectPath else { return nil }
        let dir = URL(fileURLWithPath: project, isDirectory: true).appendingPathComponent("MPE Draw/patches", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = String(track.map { $0.isLetter || $0.isNumber ? $0 : "-" }.prefix(40))
        let name = "\(safe)-\(hash).plist"
        do { try data.write(to: dir.appendingPathComponent(name), options: .atomic) } catch { return nil }
        return "patches/\(name)"
    }

    func patchURL(_ record: TrackRecord) -> URL? {
        guard let file = record.patchFile, let project = projectPath else { return nil }
        return URL(fileURLWithPath: project, isDirectory: true).appendingPathComponent("MPE Draw").appendingPathComponent(file)
    }

    /// tracks-info.json for both plug-ins (written only when it changes).
    private func publishTracksInfo() {
        guard let s = session else { return }
        var midiByTrack: [String: String] = [:]
        for e in s.entries.values where e.orphanedAt == nil { midiByTrack["\(e.track.number):\(e.track.name)"] = e.mpe }
        // A live MPE+ wins over old entries for the same track
        for b in midiBeats {
            if let t = track(ofMIDI: b.id) ?? b.track { midiByTrack[t] = b.id }
        }
        var audioByTrack: [String: String] = [:]
        for b in audioBeats { if let t = track(ofAudio: b) { audioByTrack[t] = b.id } }
        var out: [String: [String: Any]] = [:]
        for k in Set(midiByTrack.keys).union(audioByTrack.keys).union(s.tracks.map { Array($0.keys) } ?? []) {
            let r = trackRecord(k)            // the MPE+'s own record (filed under its id)
            var d: [String: Any] = ["patchStatus": r?.patchStatus ?? "none"]
            if let v = midiByTrack[k] { d["midi"] = v }
            if let v = audioByTrack[k] { d["audio"] = v }
            // What's on the track's channel strip (kept in the map) wins over what was captured / set up before
            let strip = r?.stripInstrument ?? SynthScanner.shared.instrumentName(forTrack: k).flatMap { $0 == "?" ? nil : $0 }
            let external = strip.map { $0 == "External" || $0.hasPrefix("External Instrument") }
            if let v = (external == true ? r?.hardwareMIDI : nil) ?? (external == false ? strip : nil) ?? r?.instrument ?? strip { d["instrument"] = v }
            // Logic's External Instrument on the track = a hardware synth (both plug-ins switch to it by themselves);
            // only said when the channel strip's instrument was read
            if let external { d["external"] = external } else if r?.hardwareMIDI != nil { d["external"] = true }
            if let v = r?.patchCapturedAt { d["patchCapturedAt"] = v.timeIntervalSince1970 }
            if let v = r?.patchNote { d["patchNote"] = v }
            if let v = r?.liveBendUp { d["liveBendUp"] = v }
            if let v = r?.liveBendDown { d["liveBendDown"] = v }
            if let v = r?.renderBendUp { d["renderBendUp"] = v }
            if let v = r?.renderBendDown { d["renderBendDown"] = v }
            if let v = r?.bendMethod { d["bendMethod"] = v }
            if let v = r?.methods { d["methods"] = v }
            if let v = r?.tuneName { d["tuneName"] = v }
            if let v = r?.renderMethod { d["renderMethod"] = v }
            if let v = r?.hardwareMIDI {
                d["hardwareMIDI"] = v
                if let p = SynthProfiles.shared.profile(forPort: v) {
                    d["profileName"] = p.name
                    d["profileBuiltIn"] = p.builtIn
                    d["profileLearned"] = p.learnedAt != nil
                    d["profileReadsSound"] = p.readsSound || (!p.editBufferRequests.isEmpty && p.workingRequest == nil)
                    d["profileSetsBend"] = p.setsBend
                    if let t = p.transmitsParams { d["profileKnobs"] = t }
                }
            }
            if let v = r?.learnStatus { d["learnStatus"] = v }
            if let v = r?.hardwareChannel { d["hardwareChannel"] = v }
            if let v = r?.recordPolicy { d["recordPolicy"] = v }
            if let v = r?.soundChangedAt { d["soundChangedAt"] = v.timeIntervalSince1970 }
            if r?.hardwareMIDI != nil, let v = r?.patchHash { d["hardwarePatch"] = v }
            if let v = r?.eiMIDI { d["eiMIDI"] = v }
            if let v = r?.eiChannel { d["eiChannel"] = v }
            if let v = r?.eiInputs { d["eiInputs"] = v }
            if let v = r?.mpeCapable, r?.hardwareMIDI == nil { d["mpeCapable"] = v }
            out[k] = d
        }
        // The plug-ins look themselves up by their own id: "mpe:<MPE+ id>", "audio:<MPE+ Audio id>" (claimed only)
        for b in midiBeats { if let t = track(ofMIDI: b.id) ?? b.track, let d = out[t] { out["mpe:\(b.id)"] = d } }
        for b in audioBeats { if let t = track(ofAudio: b), let d = out[t] { out["audio:\(b.id)"] = d } }
        guard let data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]), data != lastTracksInfo else { return }
        lastTracksInfo = data
        try? data.write(to: dir.appendingPathComponent("tracks-info.json"), options: .atomic)
    }

    // MARK: - Recording + looking up

    /// The track of an insertion seen in the last few seconds (for an MPE+ the map doesn't know yet).
    func recentInsertion(within seconds: Double = 5) -> String? {
        guard let n = lastNotice, Date().timeIntervalSince(n.time) < seconds else { return nil }
        return n.track
    }

    func entry(for id: String) -> (key: String, entry: SessionEntry)? {
        guard let s = session else { return nil }
        return s.entries.first { $0.value.mpe == id }.map { ($0.key, $0.value) }
    }

    /// Called when the helper has opened/confirmed a track's region for an MPE+.
    func record(id: String, track: String, regionName: String?, regionHelp: String?, certain: Bool, windowRegions: [String]? = nil) {
        guard var s = session, let number = Int(track.split(separator: ":")[0]) else { return }
        let name = RegionWindows.displayName(track)
        let region = regionName.map { SessionEntry.Region(name: $0, startBar: Self.bar(regionHelp, "starts at") ?? 0,
                                                           endBar: Self.bar(regionHelp, "ends at") ?? 0) }
        if let existing = entry(for: id) {
            var e = existing.entry
            e.track = .init(number: number, name: name)
            e.region = region ?? e.region
            e.certain = e.certain || certain
            if let windowRegions { e.windowRegions = windowRegions }
            e.updated = Date()
            s.entries[existing.key] = e
        } else {
            let key = "region\(s.nextNumber)"
            s.nextNumber += 1
            s.entries[key] = SessionEntry(mpe: id, track: .init(number: number, name: name), region: region,
                                          fingerprint: nil, windowRegions: windowRegions, certain: certain, updated: Date())
            EventLog.log("session map: added \(key) = MPE Draw \(id) on \(track)\(region.map { ", region “\($0.name)” bars \(Int($0.startBar))–\(Int($0.endBar))" } ?? "")")
        }
        session = s
        save()
    }

    func updateFingerprint(track: String, notes: [PianoRollSnapshot.Note]) {
        guard var s = session else { return }
        var h: UInt64 = 1469598103934665603
        for n in notes.sorted(by: { ($0.start, $0.pitch) < ($1.start, $1.pitch) }) {
            for v in [UInt64(n.pitch), UInt64((n.start * 960).rounded()), UInt64((n.length * 960).rounded())] {
                h = (h ^ v) &* 1099511628211
            }
        }
        let fp = String(h, radix: 16)
        var changed = false
        for (k, var e) in s.entries where "\(e.track.number):\(e.track.name)" == track && e.fingerprint != fp {
            e.fingerprint = fp; s.entries[k] = e; changed = true
        }
        if changed { session = s; save() }
    }

    func markOrphaned(id: String) {
        guard var s = session, let found = entry(for: id) else { return }
        var e = found.entry
        e.orphanedAt = Date()
        s.entries[found.key] = e
        session = s
        save()
    }

    /// Re-find: if `track` no longer has the recorded region, look for it on other tracks.
    func refind(id: String, lanes: [AXUIElement]) -> String? {
        guard let e = entry(for: id)?.entry, let region = e.region else { return nil }
        func matches(_ lane: AXUIElement) -> Bool {
            LogicAX.elements(lane, kAXChildrenAttribute).contains { r in
                LogicAX.role(r) == "AXLayoutItem" && LogicAX.regionName(r) == region.name
                    && Self.bar(LogicAX.attribute(r, kAXHelpAttribute), "starts at") == region.startBar
                    && Self.bar(LogicAX.attribute(r, kAXHelpAttribute), "ends at") == region.endBar
            }
        }
        let recorded = "\(e.track.number):\(e.track.name)"
        // The recorded track is still there (same number and name): MPE+ sits on that strip, so it stays there,
        // even if its region was renamed, moved or deleted. Another track with a look-alike region (a copy) is never its own.
        if lanes.contains(where: { RegionWindows.trackKey(LogicAX.desc($0)) == recorded }) { return recorded }
        let candidates = lanes.filter(matches)
        // Prefer the same track name; must be unambiguous
        let sameName = candidates.filter { RegionWindows.trackKey(LogicAX.desc($0)).map(RegionWindows.displayName) == e.track.name }
        let pick = sameName.count == 1 ? sameName : (candidates.count == 1 ? candidates : [])
        guard let lane = pick.first, let key = RegionWindows.trackKey(LogicAX.desc(lane)) else { return nil }
        if key != recorded { EventLog.log("re-found MPE Draw \(id)'s region: \(recorded) -> \(key)") }
        return key
    }

    // Bars <-> screen x, learned from any region on screen: x = x0 + (bar - bar0) * pixelsPerBar
    private var barScale: (x0: CGFloat, bar0: Double, perBar: CGFloat)?

    private func learnBarScale(_ region: AXUIElement) {
        let help: String = LogicAX.attribute(region, kAXHelpAttribute) ?? ""
        guard let f = RegionWindows.frame(region), let s = Self.bar(help, "starts at"), let e = Self.bar(help, "ends at"), e > s else { return }
        barScale = (f.minX, s, f.width / CGFloat(e - s))
    }

    /// Would a region spanning these bars be (at least partly) on screen right now?
    private func barRangeOnScreen(_ r: (start: Double, end: Double)?, viewport: CGRect?) -> Bool {
        guard let r, let v = viewport, let k = barScale else { return true }     // unknown: treat as visible
        let x1 = k.x0 + CGFloat(r.start - k.bar0) * k.perBar
        let x2 = k.x0 + CGFloat(r.end - k.bar0) * k.perBar
        return x2 > v.minX + 4 && x1 < v.maxX - 4
    }

    /// "inst 1@5.0-8.0" -> (5, 8)
    static func parseRegion(_ sig: String) -> (start: Double, end: Double)? {
        guard let at = sig.lastIndex(of: "@") else { return nil }
        let parts = sig[sig.index(after: at)...].split(separator: "-")
        guard parts.count == 2, let s = Double(parts[0]), let e = Double(parts[1]) else { return nil }
        return (s, e)
    }

    /// The track's regions RIGHT NOW: the ones on screen read fresh from its lane, the ones Logic doesn't list
    /// (scrolled away) as last seen. Updates the remembered list too. Cheap enough to call with every note read.
    func regionsNow(track: String, app: AXUIElement) -> [String] {
        guard let lane = LogicAX.trackLanes(app).first(where: { RegionWindows.trackKey(LogicAX.desc($0)) == track }) else {
            return knownRegions(track: track) ?? []
        }
        let items = LogicAX.elements(lane, kAXChildrenAttribute).filter { LogicAX.role($0) == "AXLayoutItem" }
        var regions = Self.regionSignature(items)
        for item in items { learnBarScale(item) }
        if let i = trackRows.firstIndex(where: { $0.key == track }) {
            if Date().timeIntervalSince(viewportTime) > 1 {
                viewportTime = Date()
                cachedViewport = nil
                var current = lane
                for _ in 0..<12 {
                    guard let parent: AXUIElement = LogicAX.attribute(current, kAXParentAttribute) else { break }
                    if LogicAX.role(parent) == "AXScrollArea" { cachedViewport = RegionWindows.frame(parent); break }
                    current = parent
                }
            }
            let rowHidden = cachedViewport.map { v in RegionWindows.frame(lane).map { $0.maxY <= v.minY || $0.minY >= v.maxY } ?? false } ?? false
            for old in trackRows[i].regions where !regions.contains(old) {
                if rowHidden || !barRangeOnScreen(Self.parseRegion(old), viewport: cachedViewport) { regions.append(old) }
            }
            regions.sort { (Self.parseRegion($0)?.start ?? 0) < (Self.parseRegion($1)?.start ?? 0) }
            trackRows[i].regions = regions
        }
        return regions
    }
    private var slotTick = 0
    private var cachedViewport: CGRect?
    private var viewportTime = Date.distantPast

    /// How many regions the track's window was set up with (nil if unknown).
    func windowRegionCount(track: String) -> Int? {
        session?.entries.values.first { "\($0.track.number):\($0.track.name)" == track && $0.windowRegions != nil }?.windowRegions?.count
    }

    /// Every region known on a track (including ones scrolled out of view), "name@start-end" in time order.
    func knownRegions(track: String) -> [String]? { trackRows.first { $0.key == track }?.regions }

    /// A lane's regions as "name@start-end", in time order.
    static func regionSignature(_ regions: [AXUIElement]) -> [String] {
        regions.map { r -> (Double, String) in
            let help: String = LogicAX.attribute(r, kAXHelpAttribute) ?? ""
            let start = bar(help, "starts at") ?? -1
            return (start, "\(LogicAX.regionName(r))@\(start)-\(bar(help, "ends at") ?? -1)")
        }.sorted { $0.0 < $1.0 }.map { $0.1 }
    }

    /// "Region starts at 1 bar  and ends at 5 bars , ..." -> 1 / 5
    /// A position from a region's help text, in bars, including beats/divisions/ticks:
    /// "starts at 5 bars 4 beats" -> 5.75 in 4/4 (bar 1 = 1.0).
    static func bar(_ help: String?, _ marker: String) -> Double? {
        guard let help, let r = help.range(of: marker) else { return nil }
        var rest = help[r.upperBound...]
        if let stop = rest.range(of: " and ") { rest = rest[..<stop.lowerBound] }
        if let comma = rest.firstIndex(of: ",") { rest = rest[..<comma] }
        let words = rest.split(separator: " ")
        var bars: Double?, beats = 1.0, divisions = 1.0, ticks = 0.0
        for i in 0..<max(0, words.count - 1) {
            guard let n = Double(words[i]) else { continue }
            let unit = words[i + 1].lowercased()
            if unit.hasPrefix("bar") { bars = n }
            else if unit.hasPrefix("beat") { beats = n }
            else if unit.hasPrefix("division") { divisions = n }
            else if unit.hasPrefix("tick") { ticks = n }
        }
        guard let bars else { return nil }
        let sig = PianoRollMirror.shared.currentSignature
        // Divisions per beat from Logic's Division setting (ticks per division; 960 ticks per quarter)
        let ticksPerDivision = Double(PianoRollMirror.shared.divisionTicks ?? 240)
        let divisionsPerBeat = max(1, (960 * 4 / Double(max(1, sig.unit))) / ticksPerDivision)
        let inBeats = (beats - 1) + (divisions - 1) / divisionsPerBeat + ticks / ticksPerDivision / divisionsPerBeat
        return bars + inBeats / Double(max(1, sig.beats))
    }
}
#endif

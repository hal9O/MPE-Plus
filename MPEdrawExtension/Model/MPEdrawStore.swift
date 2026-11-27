//
//  MPEdrawStore.swift
//  MPEdrawExtension
//
//  Logic owns the notes, MPE+ owns the curves.
//  Notes come live from Logic's Piano Roll (read by the helper, see PianoRollMirror.swift
//  in the app target). Curves are attached to notes by pitch + start, and carried along
//  when a note is moved or transposed in Logic. Saved inside the Logic project via fullState.
//

import Foundation
import Combine

// CurvePoint (with its segment bend) lives in Curves.swift.

struct DrawNote: Codable, Identifiable, Hashable {
    var pitch: Int
    var start: Double   // song position in quarter notes from bar 1
    var length: Double
    var points: [CurvePoint] = []          // the Pitch lane
    var pitchSmooth: Bool? = nil           // Pitch lane drawn as one smooth curve
    var vibratoDepth: Curve? = nil         // Vibrato lane: depth over time (0…1), multiplies the vibrato
    var slide: Curve? = nil                // Slide lane: CC74 (0…1)
    var pressure: Curve? = nil             // Pressure lane: channel pressure (0…1)
    var vibrato: Vibrato? = nil            // organic vibrato settings (nil = no vibrato)
    var controls: [String: Curve]? = nil   // control lanes (Cutoff, Pan, CC A…; Lane.rawValue -> 0…1)

    var id: String { Self.key(pitch: pitch, start: start) }
    var end: Double { start + length }

    static func key(pitch: Int, start: Double) -> String { "\(pitch)@\(Int((start * 960).rounded()))" }

    /// Drawn pitch bend in semitones at `t` beats after the note start (segment shapes included,
    /// vibrato and Intensity not).
    func bend(at t: Double) -> Double {
        curve(.pitch).evaluator(startsAtZero: true).value(at: t)
    }

    static func name(of pitch: Int) -> String {
        let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        return "\(names[pitch % 12])\(pitch / 12 - 2)"   // Logic naming: 60 = C3
    }
}

/// What the helper last saw in Logic's Piano Roll.
struct MirrorSnapshot: Decodable {
    struct Note: Decodable { var pitch: Int; var start: Double; var length: Double }
    struct View: Decodable {
        var window: String
        var dedicated: Bool
        var track: String?
        var region: String?
        var notes: [Note]
        var check: String?
        var regions: [HelperBridge.RegionSpan]?
        var missing: Int?
    }
    var time: Double
    var views: [View]
    var beatsPerBar: Int?
    var beatUnit: Int?
}

enum FollowState: Equatable {
    case helperOff
    case noPianoRoll
    case opening
    case otherTrack(String)
    case live(String, ownWindow: Bool)
}

/// What gets saved in the Logic project.
private struct SavedState: Codable {
    var notes: [DrawNote]
    var linkedTrack: String?
    var instanceID: String?      // this MPE+'s id (session map key)
    var parked: [DrawNote]?      // curves of notes not currently on the track (e.g. their region moved away)
    var confirmedSynths: [String: Date]?   // synths the user said they set up for MPE ("I've Done It")
    var intensities: [String: LaneIntensity]?   // per lane (Lane.rawValue)
    var outputMode: String?          // "mpe" (default) or "oneChannel" (synths without MPE)
    var outputChannel: Int?          // one-channel mode: MIDI channel 1-16
    var renderAll: Bool?             // one-channel mode: render every note (nothing played live)
    var velocities: [String: Int]?   // note key -> velocity, as last played (for the helper's renders)
    var savedAt: Double?             // when this copy was made (the running copy wins over an older one from Logic)
    var controllers: [String: [String: Int]]?   // CC number -> tick (960 per beat) -> value, as last played
    var controlSettings: [String: ControlSetting]?   // control lanes' CC numbers and home values (Lane.rawValue)
}

/// How MPE+ sends to the synth.
enum OutputMode: String, Codable {
    /// One MIDI channel per note (2-16): synths with MPE.
    case mpe
    /// Every note on one channel, for synths without MPE. Notes that clash (overlap with different bends) are
    /// rendered by the helper and played by MPE+ Audio; the rest share the channel's bend live.
    case oneChannel
}

final class MPEdrawStore: ObservableObject, @unchecked Sendable {
    @Published var notes: [String: DrawNote] = [:] {
        didSet { notesChanged() }
    }
    @Published var selection: Set<String> = []
    @Published var importMessage: String?
    /// Our track exists but has no region (e.g. a duplicated empty track): shown instead of any notes.
    @Published var emptyTrack: String?
    /// Only when the user chose "Follow it": take notes from Logic's main editor (it only knows track
    /// NAMES, and same-named tracks would show another track's region).
    private var followsMainEditor = false
    @Published var isDropTargeted = false
    @Published var playhead: Double = 0
    @Published var isPlaying = false
    @Published var heldPitches: Set<Int> = []
    /// Logic's time signature (from the helper), for the bar grid and ruler.
    /// The linked track's regions (quarter notes), drawn as bands so you can see what's where.
    @Published var regionSpans: [HelperBridge.RegionSpan] = []
    /// The helper's check of our window: "ok", or what doesn't add up.
    @Published var windowCheck: String?
    /// Notes in our window that aren't inside our track's regions right now (their region moved to another
    /// track): not shown, not bent.
    @Published var hiddenNotes = 0
    /// Curves of notes that disappeared (region moved away, notes deleted): restored if they come back.
    private var parked: [String: DrawNote] = [:]
    /// New regions on our track that our window doesn't show yet (the user decides when to include them).
    @Published var missingRegions = 0
    /// Our empty track got a region: the user decides when to use it.
    @Published var regionAppeared = false
    private var lastSpanRead = Date.distantPast
    @Published var beatsPerBar = 4
    @Published var beatUnit = 4
    /// One bar and one beat, in quarter notes (the unit of note positions).
    var barLength: Double { Double(beatsPerBar) * 4 / Double(beatUnit) }
    var beatLength: Double { 4 / Double(beatUnit) }
    @Published var helperState: HelperState = .notRunning
    @Published var followState: FollowState = .helperOff {
        didSet { if followState != oldValue { EventLog.log("follow: \(followState)", source: "plugin \(linkedTrack ?? "?")") } }
    }
    /// The track's instrument and what it can do (helper scan; Features.synthScan).
    @Published var synthInfo: HelperBridge.SynthInfo?
    /// Synth set-up pop-up: synths the user confirmed (saved with the plugin), ones put off with "Later"
    /// (this session), and whether the badge asked to show it.
    @Published var confirmedSynths: [String: Date] = [:] { didSet { encodeState() } }
    @Published var synthPromptLater: Set<String> = []
    @Published var showSynthPrompt = false
    /// The Logic track whose Piano Roll this plugin follows.
    @Published var linkedTrack: String? {
        didSet {
            notesChanged()
            if linkedTrack != oldValue { EventLog.log("linked: \(oldValue ?? "none") -> \(linkedTrack ?? "none")", source: "plugin") }
        }
    }

    // MARK: Loading screen
    /// What MPE+ is doing while it opens (nil: ready, or waiting for something only the user can do).
    struct LoadingStep: Equatable {
        var title: String
        var detail: String
        var index: Int          // 0…4, for the progress dots
    }
    @Published private(set) var loading: LoadingStep? = LoadingStep(
        title: "Waking up", detail: "Checking whether Logic saved settings for this MPE+…", index: 0)

    // MARK: Tour
    /// The guided tour's current step (nil = not running). Runs by itself the first time MPE+ is used.
    @Published var tourStep: Int?
    static let tourSeenKey = "MPEDrawTourSeen"
    private var tourOffered = false

    func startTour() { tourStep = 0 }

    func endTour() {
        tourStep = nil
        UserDefaults.standard.set(true, forKey: Self.tourSeenKey)
    }

    /// The Piano Roll has been read at least once (notes are current): the interface can show.
    @Published private(set) var ready = false
    private var readyAt: Date?
    /// The synth set-up pop-up waits until everything else is done and shown (ready + a moment).
    @Published private(set) var synthPromptAllowed = false
    /// When the editor first opened (the loading screen's 20 s cap counts from here).
    private var editorShownAt: Date?

    /// Waiting for something only the user can do: no loading screen, the screen with the buttons instead.
    private var waitingOnUser: Bool {
        if emptyTrack != nil || needsManualOpen || helperState == .needsPermission { return true }
        if case .otherTrack = followState { return true }
        return false
    }

    private func currentLoadingStep() -> LoadingStep {
        if !settingsChecked {
            return LoadingStep(title: "Waking up", detail: "Checking whether Logic saved settings for this MPE+…", index: 0)
        }
        if helperState == .notRunning {
            return LoadingStep(title: "Starting the helper", detail: "It reads Logic's Piano Roll for MPE+, so your notes show up here live.", index: 1)
        }
        if awaitingMap || identifying {
            return LoadingStep(title: "Finding your track", detail: "Working out which track and region this MPE+ sits on in your session…", index: 2)
        }
        if openRollRequest != nil || followState == .opening {
            return LoadingStep(title: "Opening the Piano Roll", detail: "Opening this track's own Piano Roll window in Logic, tucked away in the background…", index: 3)
        }
        if case .live = followState {
            return LoadingStep(title: "Reading your notes", detail: "Copying the region's notes from Logic…", index: 4)
        }
        return loading ?? LoadingStep(title: "Getting ready", detail: "Almost there…", index: 2)
    }

    /// Called from the tick. The interface shows only once the Piano Roll has been read (`ready`); the loading
    /// screen never stays up more than 20 s after the editor opened (then the screen with buttons takes over).
    private func updateLoading() {
        if ready {
            if loading != nil { loading = nil }
            // First use: the tour starts by itself once the interface is up
            if !tourOffered, let at = readyAt, Date().timeIntervalSince(at) > 0.6 {
                tourOffered = true
                if !UserDefaults.standard.bool(forKey: Self.tourSeenKey), !notes.isEmpty { tourStep = 0 }
            }
            // The synth pop-up comes last: after the tour
            if !synthPromptAllowed, tourOffered, tourStep == nil, let at = readyAt, Date().timeIntervalSince(at) > 1.2 {
                synthPromptAllowed = true
            }
            return
        }
        let since = editorShownAt ?? createdAt
        let step: LoadingStep? = (waitingOnUser || Date().timeIntervalSince(since) > 20) ? nil : currentLoadingStep()
        if step != loading { loading = step }
        if step == nil, !synthPromptAllowed, !waitingOnUser { synthPromptAllowed = true }   // gave up waiting
    }

    /// The first read of our Piano Roll window has been applied.
    private func markReady() {
        guard !ready else { return }
        ready = true
        readyAt = Date()
        EventLog.log("ready: Piano Roll read, showing the interface", source: "plugin \(linkedTrack ?? instanceID ?? "?")")
    }

    // MARK: Deleted lines dissolving
    /// A line that was just deleted, drawn fading/dissolving for a moment.
    struct CurveGhost: Identifiable {
        let id = UUID()
        let note: DrawNote          // the note as it was, before the delete
        let lane: Lane              // .vibrato in the roll = the vibrato (orange) line went away
        let start = Date()
    }
    static let ghostDuration: TimeInterval = 0.32
    @Published var ghosts: [CurveGhost] = []

    /// Remember how these notes' lines looked, so they dissolve instead of just disappearing.
    private func addGhosts(_ old: [DrawNote], lanes: [Lane]) {
        let fresh = old.flatMap { n in lanes.filter { n.hasCurve($0) }.map { CurveGhost(note: n, lane: $0) } }
        guard !fresh.isEmpty else { return }
        ghosts.append(contentsOf: fresh)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.ghostDuration + 0.05) { [weak self] in
            guard let self else { return }
            let now = Date()
            self.ghosts.removeAll { now.timeIntervalSince($0.start) >= Self.ghostDuration }
        }
    }

    // MARK: Drawing state
    /// The lane being drawn: Pitch in the roll; Vibrato / Slide / Pressure in the strip under it.
    @Published var activeLane: Lane = .pitch
    /// How strongly each lane plays, for the whole MPE+ (saved with it).
    @Published var intensities: [Lane: LaneIntensity] = MPEdrawStore.defaultIntensities {
        didSet { notesChanged() }
    }
    static var defaultIntensities: [Lane: LaneIntensity] {
        Dictionary(uniqueKeysWithValues: Lane.allCases.map { ($0, LaneIntensity.defaults($0)) })
    }
    /// Host tempo (for drawing the vibrato, which runs in seconds).
    @Published var tempo: Double = 120
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published private(set) var canPaste = MPEdrawStore.clipboard != nil
    private var undoStack: [[String: NoteCurves]] = []
    private var redoStack: [[String: NoteCurves]] = []
    private var lastCheckpoint: (key: String, at: Date)?
    /// Copied curves, shared by every MPE+ in this process: (curves, length of the note they came from).
    private static var clipboard: (curves: NoteCurves, length: Double)?

    /// Wired up by the Audio Unit.
    var pushCurves: (([EngineNote]) -> Void)?
    /// Control lanes' set-up for the engine: (engine lane index, CC number or -1, home value 0-127).
    var pushControls: (([(lane: Int32, cc: Int32, home: Int32)]) -> Void)?
    /// Per control lane: which CC it sends and where it goes back to (no line = no effect).
    @Published var controlSettings: [Lane: ControlSetting] = [:] {
        didSet { if controlSettings != oldValue { notesChanged() } }
    }
    func controlSetting(_ lane: Lane) -> ControlSetting { controlSettings[lane] ?? ControlSetting.defaults(lane) }
    func setControlSetting(_ lane: Lane, _ change: (inout ControlSetting) -> Void) {
        var s = controlSetting(lane)
        change(&s)
        s.cc = max(0, min(119, s.cc))
        s.home = max(0, min(1, s.home))
        controlSettings[lane] = s
    }
    var readTempo: (() -> Double)?
    var readTransport: (() -> (beat: Double, playing: Bool))?
    var readHeld: (() -> (UInt64, UInt64))?
    /// Engine diagnostics: counters (notes in, passed through, matched, bends, curves loaded, while stopped),
    /// nearest curve for the last unmatched note, beat of the last note.
    var readDiag: (() -> (counts: [UInt64], missDiff: Double, lastBeat: Double))?
    private var lastDiag: [UInt64] = []
    private var hideCandidate: Set<String> = []
    private var hideCandidateSince = Date.distantPast
    private var confirmedHidden: Set<String> = []
    private var lastDiagLog = Date.distantPast
    /// The host's name for this plugin's track, if Logic provides one.
    var readContextName: (() -> String?)?
    /// Running inside a DAW (Logic gives a musical context). Xcode's test host doesn't: such an instance
    /// stays out of the session map entirely.
    var inDAW = false
    /// Sets MPE+'s own Bend range parameter (wired by the Audio Unit).
    var setBendRange: ((Double) -> Void)?

    // MARK: Output (one channel for synths without MPE) + renders
    @Published var outputMode: OutputMode = .mpe {
        didSet { if outputMode != oldValue { outputChanged() } }
    }
    @Published var outputChannel: Int = 1 {
        didSet { if outputChannel != oldValue { outputChanged() } }
    }
    /// One channel: render every note (the synth's own pitch bend never matters; edits wait for a render).
    @Published var renderAll = false {
        didSet { if renderAll != oldValue { notesChanged() } }
    }
    /// What the helper knows about our track (synth, patch, how it bends, MPE+ Audio).
    @Published private(set) var trackInfo: HelperBridge.TrackInfo?
    /// The pop-up shown the first time playback starts (one-channel mode) when the patch or MPE+ Audio is missing.
    @Published var showBendPrompt = false
    private var bendPromptDone = false
    private var wasPlaying = false
    private var lastInfoRead = Date.distantPast
    private var appliedLiveBend: (Double, Double)?
    /// What the helper says about the renders (one-channel mode).
    @Published private(set) var renderStatus: String?
    /// Notes the helper rendered (MPE+ Audio plays them; the engine holds them back).
    private(set) var renderedKeys: Set<String> = []
    /// What the helper said last (the status both plug-ins show) and which rendered notes are previews for now
    @Published private(set) var lastManifest: HelperBridge.RenderManifest?
    @Published private(set) var previewKeys: Set<String> = []
    /// Notes rendered (recorded) or previewed, for the marks in the piano roll
    var renderMarks: [String: Bool] {                // key -> true: preview, false: recorded / rendered
        var out: [String: Bool] = [:]
        for k in renderedKeys { out[k] = previewKeys.contains(k) }
        for k in previewKeys { out[k] = true }          // every note from previews: the live ones too
        return out
    }
    /// A hardware synth is set up in MPE+ Audio: output and channel follow it
    var followsHardware: Bool { trackInfo?.hardwareMIDI != nil }
    /// Synth controls, Advanced CCs and Pan: not with a hardware synth (its panel would move and the recordings,
    /// previews and patch tracking can't follow). What's drawn stays, inactive, and comes back on a plug-in synth.
    var controlsAvailable: Bool { !followsHardware && trackInfo?.external != true }

    /// The track's instrument needs MPE+ Audio and there's none on the track: MPE+ shows why, over its window.
    enum NeedsAudio: Equatable { case hardware, renders }
    @Published var needsAudioDismissed = false
    /// The synth whose set-up (MPE+ Audio + captured patch + learned bend) was completed: the set-up card doesn't
    /// come back for it when its patch is captured again later (only if MPE+ Audio goes away).
    @Published var setupDoneFor: String?
    /// Patch captured 20 s ago and still no pitch bend learned: the card offers "Continue anyway".
    @Published private(set) var bendSlow = false
    private var patchReadyAt: Date?
    /// The synth does MPE and MPE+ plays it in MPE, but MPE+ Audio is still on the track: say it isn't needed
    /// (like MPE+ Audio's own screen). "OK" hides it for that synth (this session).
    @Published var audioNotNeededDismissed: String?
    var audioNotNeeded: Bool {
        guard let info = trackInfo, info.mpeCapable == true, info.audio != nil, outputMode == .mpe, !analysingSynth,
              info.hardwareMIDI == nil, info.external != true, let name = info.instrument else { return false }
        return audioNotNeededDismissed != name
    }
    /// The set-up card's steps, for a synth played on one channel with renders.
    var setupAudioReady: Bool { trackInfo?.audio != nil }
    var setupPatchReady: Bool { trackInfo?.patchStatus == "ok" }
    /// The synth the user clicked Fetch patch for (this session).
    @Published var fetchAskedFor: String?
    /// The synth the set-up fetched the patch of by itself (once per synth, this session).
    private var autoFetchedFor: String?
    var setupFetchFailed: Bool {
        guard let s = trackInfo?.patchStatus, s.hasPrefix("failed"), let name = trackInfo?.instrument else { return false }
        return fetchAskedFor == name
    }
    var setupBendReady: Bool { trackInfo?.bendMethod != nil }
    /// Something in the set-up failed (capture, or loading the synth's copy): the card offers "Continue anyway".
    var setupProblem: String? {
        // A failure only counts after the user clicked Fetch patch for this synth (automatic or old attempts: the
        // card just shows the button)
        if setupFetchFailed { return trackInfo?.patchNote ?? "Fetching the patch didn't work." }
        if setupPatchReady, !setupBendReady, let s = lastManifest?.status, s.hasPrefix("Couldn't load") { return s }
        if setupPatchReady, !setupBendReady, bendSlow { return "\(trackInfo?.instrument ?? "The synth")'s pitch bend isn't learned yet." }
        return nil
    }
    var needsAudio: NeedsAudio? {
        guard linkedTrack != nil, settingsChecked, !analysingSynth, let info = trackInfo else { return nil }
        // An external synth: its sound only comes back through MPE+ Audio (not dismissable: nothing works without it)
        if info.external == true || info.hardwareMIDI != nil { return info.audio == nil ? .hardware : nil }
        // One channel with renders: the window opens only once MPE+ Audio is there, the patch captured and
        // the synth's pitch bend learned (the set-up card walks through it)
        if outputMode == .oneChannel, (lastManifest?.passes ?? 1) > 1 || info.mpeCapable == false, !needsAudioDismissed {
            if info.audio == nil { return .renders }
            if setupDoneFor != nil, setupDoneFor == info.instrument { return nil }
            // (no notes yet: nothing to learn the bend with, so that step waits for the first notes)
            if !setupPatchReady || (!setupBendReady && !notes.isEmpty) { return .renders }
            return nil
        }
        return nil
    }
    private var appliedNoExpression = false
    private var appliedControlsAvailable = true
    /// A hardware synth's first round: nothing can play every note yet (no previews, nothing recorded) and the helper
    /// is working on it. The window is blurred with "Initialising <synth>…" until playback is guaranteed.
    /// The helper is testing the track's synth (a new one): "Analysing <synth>…" over the window, a few seconds.
    var analysingSynth: Bool { synthInfo?.analysing == true }
    var initialisingSynth: Bool {
        guard followsHardware, outputMode == .oneChannel, trackInfo?.audio != nil else { return false }
        // Only while the synth's current sound is being sampled for previews: the first time, or after a patch tweak.
        // Edits never bring it back (previews already cover them; recordings happen behind the scenes).
        if lastManifest == nil { return trackInfo?.recordPolicy != "manual" }
        return HelperBridge.initialising(info: trackInfo, manifest: lastManifest, progress: hardwareProgress)
    }
    var trackState: HelperBridge.TrackState {
        HelperBridge.trackState(info: trackInfo, manifest: lastManifest, progress: hardwareProgress)
    }
    private var velocities: [String: Int] = [:]
    private var velocityCursor: UInt32 = 0
    private var jobDirtyAt: Date?
    private var lastJobTempo = 0.0
    private var lastJobBendRange = 0.0
    private var lastManifestCheck = Date.distantPast
    // Wired by the Audio Unit
    var setOutput: ((Int, Int, Int) -> Void)?
    var setLiveBend: ((Double, Double) -> Void)?
    /// A hardware synth is being recorded: hold the track's MIDI back (the engine releases what's sounding).
    var setHold: ((Bool, Bool) -> Void)?
    /// What the helper is recording on a hardware synth (the pop-down at the top of the window).
    @Published var hardwareProgress: HelperBridge.RenderProgress?
    private var lastProgressRead = Date.distantPast
    private var lastProgressSeen = Date.distantPast
    private var holding = false
    private var holdingAlways = false
    var readControllers: ((UInt32) -> (UInt32, [(number: Int, beat: Double, value: Int)]))?
    /// Controllers heard while playing (sustain pedal, mod wheel…): CC -> tick (960/beat) -> value. The renders
    /// get them. Learnt like velocities: a stretch played through without one forgets it (it was deleted).
    private var controllers: [Int: [Int: Int]] = [:]
    private var controllerCursor: UInt32 = 0
    private var runStart: Double?
    private var runEnd = 0.0
    private var runSeen: [Int: Set<Int>] = [:]
    var readBendRange: (() -> Double)?
    var readSampleRate: (() -> Double)?
    var readVelocities: ((UInt32) -> (UInt32, [(pitch: Int, beat: Double, velocity: Int)]))?

    /// This MPE+'s id. Comes from the saved settings, or is created when it's new.
    private(set) var instanceID: String?
    /// The gate: no talking to the helper until we know whether Logic restored saved settings.
    /// Opens when settings arrive (reopened / duplicated / pasted) or when the editor opens without
    /// any (freshly inserted).
    private(set) var settingsChecked = false
    /// Was this plugin restored from saved settings (vs freshly inserted)?
    private(set) var wasRestored = false
    /// One per runtime instance (an id can be copied by duplicating a track; a token can't).
    let runtimeToken = String(UUID().uuidString.prefix(12))
    private let createdAt = Date()
    /// A track we know for sure (the helper saw this plugin being inserted there, or the session map said so).
    private var knownTrack: String?
    private var lastHeartbeat = Date.distantPast
    private var lastCommandCheck = Date.distantPast
    private var lastNoticeCheck = Date.distantPast
    /// Editor opened before we knew whether we're fresh: wait briefly for the helper's "inserted on" notice.
    private var editorWaitingSince: Date?
    /// Fresh plugin: track known from the insertion, waiting for the helper to put track + region in the map.
    private var awaitingMap = false
    private var claimedAt = Date.distantPast
    /// We couldn't tell where this fresh plugin was inserted: only the "Open this track's Piano Roll" button asks.
    private var needsManualOpen = false
    /// Fresh, nobody saw the insertion: asking the helper to work out our track by counting slots.
    private var identifying = false
    /// Our track has no region yet: look again every few seconds while the editor is open.
    private var waitingForRegionSince: Date?
    private var lastRegionCount: Int?
    private var lastRegionCheck = Date.distantPast

    private var timer: Timer?
    private let lock = NSLock()
    private var encoded = Data()
    private var lastHelperCheck = Date.distantPast
    private var lastMirrorDate = Date.distantPast
    private var openRollRequest: String?
    private var wantsOwnWindow = false
    /// The editor window is on screen (set by the view controller).
    var editorVisible = false {
        didSet {
            if editorVisible && !oldValue { repairAttempts = 0; editorOpenedAt = Date(); usedAt = Date() }
            if editorVisible != oldValue { lastHeartbeat = .distantPast }       // the helper learns it at once
        }
    }
    /// Last time the window was opened, clicked or typed in: the open MPE+ in use is the one whose track owns a
    /// shared hardware synth (its patch changes go to that track, its sound is put back into the synth).
    private(set) var usedAt = Date.distantPast
    /// A copy (duplicated track): the id it was copied from, until the helper has copied that record
    private var copyOf: String?
    func used() {
        let first = Date().timeIntervalSince(usedAt) > 2
        usedAt = Date()
        if first { lastHeartbeat = .distantPast }
    }
    private var repairAttempts = 0
    private var editorOpenedAt = Date.distantPast
    private var lastVisibleMark = Date.distantPast
    private var openRollStarted = Date.distantPast

    init() {
        let start: () -> Void = { [weak self] in
            guard let self else { return }
            self.timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                self?.tick()
            }
        }
        if Thread.isMainThread { start() } else { DispatchQueue.main.async(execute: start) }
        // Start the helper right away (starting it isn't talking to it: nothing is sent before the gate opens)
        HelperBridge.launchHelper()
    }

    /// Opens the gate. `restored` = Logic handed us saved settings.
    private func openGate(restored: Bool, savedID: String?) {
        guard !settingsChecked else { return }
        if let savedID {
            instanceID = savedID
        } else {
            instanceID = String(UUID().uuidString.prefix(8))
        }
        settingsChecked = true
        wasRestored = restored
        EventLog.log(restored
                     ? "settings restored by Logic -> id \(instanceID ?? "?")\(savedID == nil ? " (none saved before, new id)" : "")"
                     : "no settings from Logic -> new MPE+, id \(instanceID ?? "?")",
                     source: "plugin")
        notesChanged()          // save the id with the plugin's settings
        HelperBridge.launchHelper()
    }

    deinit { timer?.invalidate() }

    /// The plugin is being removed (or the project closed).
    /// The plug-in is gone (removed from its track): its window can outlive it for a moment, so the store stops
    /// ticking at once (its engine closures now answer with empty values; reading them crashed every instance).
    private(set) var gone = false

    func goingAway() {
        gone = true
        DispatchQueue.main.async { [weak self] in self?.timer?.invalidate(); self?.timer = nil }
        HelperBridge.removeHeartbeat(token: runtimeToken)
        // Its render job goes with it (written again if the project is reopened in one-channel mode)
        if let id = instanceID { HelperBridge.removeJob(mpeID: id) }
        if settingsChecked, let track = linkedTrack {
            HelperBridge.requestCloseRoll(track: track, mpeID: instanceID)
        }
    }

    /// The user asked: re-point our window so it also shows the track's new regions (selects them in Logic).
    func includeNewRegions() {
        guard openRollRequest == nil else { return }
        EventLog.log("user: show the new region(s) -> re-pointing my window", source: "plugin \(instanceID ?? "?")")
        openRollRequest = HelperBridge.requestOpenRoll(track: knownTrack ?? linkedTrack, mpeID: instanceID, refresh: true)
        openRollStarted = Date()
        if openRollRequest != nil { followState = .opening }
    }

    /// The user asked to use the region that appeared on our (empty) track.
    func useNewRegion() {
        regionAppeared = false
        waitingForRegionSince = nil
        emptyTrack = nil
        editorOpened(manual: true)
    }

    // MARK: - Session map

    private func sessionMapTick() {
        let now = Date()
        // Before the gate: listen (read-only) for "an MPE+ was just inserted on track X".
        // A plugin that got no settings from Logic and is that fresh is the one that was inserted.
        if !settingsChecked {
            guard now.timeIntervalSince(lastNoticeCheck) > 0.25 else { return }
            lastNoticeCheck = now
            if let notice = HelperBridge.newSlotNotice(),
               notice.time > createdAt.timeIntervalSince1970 - 1,
               now.timeIntervalSince1970 - notice.time < 5 {
                openGate(restored: false, savedID: nil)
                knownTrack = notice.track
                linkedTrack = notice.track
                awaitingMap = true
                claimedAt = now
                lastHeartbeat = .distantPast        // announce ourselves (with the track) right away
                EventLog.log("inserted on \(notice.track) (seen by the helper) -> id \(instanceID ?? "?"), waiting for the map entry", source: "plugin")
                notesChanged()
            } else if let since = editorWaitingSince, now.timeIntervalSince(since) > 3, !inDAW {
                // Not inside Logic (Xcode's test window): no session map, no census
                editorWaitingSince = nil
                openGate(restored: false, savedID: nil)
                needsManualOpen = true
                importMessage = "MPE+ isn't running inside Logic here, so it can't follow a track."
                EventLog.log("not inside a DAW -> staying out of the session map", source: "plugin \(instanceID ?? "?")")
            } else if let since = editorWaitingSince, now.timeIntervalSince(since) > 3 {
                // No notice (helper wasn't running, no channel strip visible...): ask the helper to count slots
                openGate(restored: false, savedID: nil)
                identifying = true
                lastHeartbeat = .distantPast
                EventLog.log("no insert notice within 3 s -> asking the helper to find my track (census)", source: "plugin \(instanceID ?? "?")")
            }
            return
        }
        if awaitingMap, now.timeIntervalSince(claimedAt) > 5 {
            // The helper didn't confirm in time: go ahead with the track seen at insertion
            awaitingMap = false
            EventLog.log("no map entry after 5 s -> asking for \(knownTrack ?? "?") anyway", source: "plugin \(instanceID ?? "?")")
            if editorVisible || editorWaitingSince != nil { editorWaitingSince = nil; editorOpened() }
        }
        guard let id = instanceID, inDAW else { return }
        if now.timeIntervalSince(lastHeartbeat) > 2 {
            lastHeartbeat = now
            HelperBridge.writeHeartbeat(id: id, token: runtimeToken, since: createdAt.timeIntervalSince1970,
                                        track: linkedTrack, known: knownTrack, wants: identifying, restored: wasRestored,
                                        visible: editorVisible, used: usedAt.timeIntervalSince1970, copyOf: copyOf)
        }
        // Waiting on the helper (map entry / census): check its replies often
        if now.timeIntervalSince(lastCommandCheck) > ((awaitingMap || identifying) ? 0.15 : 0.5) {
            lastCommandCheck = now
            if let command = HelperBridge.takeCommand(token: runtimeToken) { run(command) }
        }
    }

    private func run(_ command: [String: String]) {
        switch command["action"] {
        case "newid":
            let old = instanceID
            copyOf = old                                     // the helper copies the original's record (synth, patch)
            instanceID = String(UUID().uuidString.prefix(8))
            if let track = command["track"] {
                knownTrack = track; linkedTrack = track
                awaitingMap = true; claimedAt = Date()      // let the helper map the copy before asking for a window
            } else {
                // A copy: the track it saved is the original's, not its own; the helper places it by its slot
                knownTrack = nil
                wasRestored = false
            }
            EventLog.log("helper: id \(old ?? "?") is taken by another MPE Draw (copied track?) -> new id \(instanceID ?? "?")\(command["track"].map { " on \($0)" } ?? "")", source: "plugin")
            notesChanged()
            lastHeartbeat = .distantPast
        case "mapped":
            guard let track = command["track"] else { return }
            EventLog.log("helper: map entry written (\(command["entry"] ?? "?") on \(track)) -> now asking for my window", source: "plugin \(instanceID ?? "?")")
            awaitingMap = false
            identifying = false
            knownTrack = track
            if linkedTrack != track { linkedTrack = track; notesChanged() }
            if editorVisible || editorWaitingSince != nil { editorWaitingSince = nil; editorOpened() }
        case "setbend":
            guard let value = command["value"].flatMap(Double.init) else { return }
            EventLog.log("helper: the synth tops out at \(Int(value)) -> Bend range set to \(Int(value))", source: "plugin \(instanceID ?? "?")")
            setBendRange?(value)
        case "unknown":
            identifying = false
            needsManualOpen = true
            EventLog.log("helper couldn't work out my track -> asking the user", source: "plugin \(instanceID ?? "?")")
            importMessage = "Couldn't tell which track this MPE+ is on. Select its track in Logic, then click “Open this track's Piano Roll”."
        case "assign":
            guard let track = command["track"] else { return }
            EventLog.log("helper: session map says my track is \(track)", source: "plugin \(instanceID ?? "?")")
            knownTrack = track
            if linkedTrack != track {
                linkedTrack = track; notesChanged(); lastMirrorDate = .distantPast
                if editorVisible { editorOpened() }          // its own track's Piano Roll window now
            }
            lastHeartbeat = .distantPast
        default:
            break
        }
    }


    /// The single selected note (curve editing works on one note at a time).
    var singleSelected: DrawNote? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return notes[id]
    }

    // MARK: - Sync with the engine + saving

    func syncToKernel() { notesChanged() }

    private func notesChanged() {
        pushToEngine()
        encodeState()
        if outputMode == .oneChannel { jobDirtyAt = Date() }      // the helper re-plans 0.3 s after the last change
    }

    /// The curves to the engine. One-channel mode: every note (rendered ones flagged, so they're held back).
    private func pushToEngine() {
        // Control lanes in use (drawn on some note): their CC and home value; the rest send nothing
        let used = controlsAvailable ? Set(notes.values.flatMap { n in Lane.controls.filter { n.hasCurve($0) } }) : []
        pushControls?(Lane.controls.map { lane in
            let s = controlSetting(lane)
            return (lane.engineIndex, used.contains(lane) ? Int32(s.cc) : -1, Int32((s.home * 127).rounded()))
        })
        let intensity = intensities
        if outputMode == .oneChannel {
            let rendered = renderedKeys
            pushCurves?(notes.values.map { n in
                var e = n.engineNote(intensity)
                e.rendered = rendered.contains(n.id)
                return e
            })
        } else {
            pushCurves?(notes.values.filter { $0.hasAnyCurve }.map { $0.engineNote(intensity) })
        }
    }

    private func outputChanged() {
        // Hardware synth: no Slide (CC74) or Pressure sent to it (it may map them to its cutoff); drawn lines for its
        // controls come with the controller lines
        appliedNoExpression = followsHardware
        setOutput?(outputMode == .oneChannel ? 1 : 0, outputChannel, followsHardware ? 255 : 74)
        EventLog.log("output: \(outputMode == .oneChannel ? "one channel (\(outputChannel))" : "MPE")", source: "plugin \(linkedTrack ?? instanceID ?? "?")")
        if outputMode == .mpe {
            renderedKeys = []
            renderStatus = nil
            if let id = instanceID { HelperBridge.removeJob(mpeID: id) }
        }
        notesChanged()
    }

    // MARK: Renders (one-channel mode)

    /// Hardware synth being recorded: show it, and hold this track's MIDI back so playback can't reach the synth.
    private func hardwareTick() {
        guard Date().timeIntervalSince(lastProgressRead) > 0.2 else { return }
        lastProgressRead = Date()
        var progress: HelperBridge.RenderProgress?
        var previewMode = false
        if outputMode == .oneChannel, trackInfo?.hardwareMIDI != nil, let id = instanceID {
            progress = HelperBridge.renderProgress(mpeID: id)
            // MPE+ Audio plays every note from previews (all from the same source): nothing live meanwhile
            let playing = HelperBridge.playing(mpeID: id)
            previewMode = playing?.mode == "preview" && trackInfo?.audio != nil
            if let playing, trackInfo?.audio != nil {
                let keys = Set(playing.rendered)
                if keys != renderedKeys { renderedKeys = keys; pushToEngine() }
                let previews = Set(playing.previews)
                if previews != previewKeys { previewKeys = previews }
            }
        }
        if progress != nil { lastProgressSeen = Date() }
        if progress != hardwareProgress { hardwareProgress = progress }
        // Every note from previews: held the whole time. The helper recording the synth: held only while Logic is
        // stopped (playback takes the synth back at once; the engine decides on its render thread)
        let busy = progress != nil
        let always = previewMode || initialisingSynth      // initialising: nothing plays, even while Logic plays
        let hold = always || busy
        if hold != holding || always != holdingAlways {
            holding = hold
            holdingAlways = always
            setHold?(always, busy)
            EventLog.log(hold ? (previewMode ? "every note from previews -> MIDI held back" : "hardware synth being recorded -> MIDI held back")
                              : "real sound again (live + recordings) -> MIDI plays",
                         source: "plugin \(linkedTrack ?? instanceID ?? "?")")
        }
    }

    private func renderTick() {
        hardwareTick()
        // Velocities as notes play: the renders use them
        if let read = readVelocities {
            let (end, events) = read(velocityCursor)
            velocityCursor = end
            for e in events {
                let key = DrawNote.key(pitch: e.pitch, start: e.beat)
                guard notes[key] != nil, velocities[key] != e.velocity else { continue }
                velocities[key] = e.velocity
                if outputMode == .oneChannel { jobDirtyAt = Date() }
            }
        }
        // The track's info: the synth's measured bend range is what live bends are scaled to
        if Date().timeIntervalSince(lastInfoRead) > 1, let track = linkedTrack {
            lastInfoRead = Date()
            // Filed under this MPE+'s own id in the session map (its track only as a fallback)
            let all = HelperBridge.tracksInfo()
            let info = instanceID.flatMap { all["mpe:\($0)"] } ?? all[track]
            // Another synth loaded (or its MPE support just read): the output follows it by itself. MPE synth: MPE (it
            // plays every note's bend itself, no MPE+ Audio). No MPE: One channel (notes that bend differently are
            // rendered and MPE+ Audio plays them). A choice made by hand stays until the synth changes again.
            if let info, info.hardwareMIDI == nil, trackInfo != nil,
               info.instrument != trackInfo?.instrument || info.mpeCapable != trackInfo?.mpeCapable, let mpe = info.mpeCapable {
                if mpe, outputMode == .oneChannel {
                    outputMode = .mpe
                    EventLog.log("\(info.instrument ?? "the synth") does MPE -> MPE (no MPE Draw Audio needed)", source: "plugin \(track)")
                } else if !mpe, outputMode == .mpe {
                    outputMode = .oneChannel
                    needsAudioDismissed = false
                    EventLog.log("\(info.instrument ?? "the synth") has no MPE -> One channel (+ MPE Draw Audio)", source: "plugin \(track)")
                }
            }
            if info != trackInfo { trackInfo = info }
        }
        let live: (Double, Double) = outputMode == .oneChannel && trackInfo?.liveBendUp != nil && trackInfo?.liveBendDown != nil
            ? (trackInfo!.liveBendUp!, trackInfo!.liveBendDown!) : (-1, -1)
        if appliedLiveBend == nil || appliedLiveBend! != live {
            appliedLiveBend = live
            setLiveBend?(live.0, live.1)
            if live.0 >= 0 {
                EventLog.log("live bends follow the synth's own range: +\(live.0)/−\(live.1)", source: "plugin \(linkedTrack ?? instanceID ?? "?")")
            }
        }
        // A hardware synth set up in MPE+ Audio: MPE+ follows it (one channel, the synth's MIDI channel)
        if let info = trackInfo, info.hardwareMIDI != nil {
            if outputMode != .oneChannel {
                outputMode = .oneChannel
                EventLog.log("hardware synth on this track -> one channel (follows MPE Draw Audio)", source: "plugin \(linkedTrack ?? instanceID ?? "?")")
            }
            if let ch = info.hardwareChannel, ch != outputChannel { outputChannel = ch }
        }
        if followsHardware != appliedNoExpression { outputChanged() }
        // Set-up: MPE+ Audio is in and the patch isn't fetched yet -> fetch it (once per synth; a failure just
        // leaves the Fetch patch button)
        if needsAudio == .renders, let info = trackInfo, info.audio != nil, let name = info.instrument,
           info.patchStatus != "ok", info.patchStatus != "capturing", autoFetchedFor != name, let track = linkedTrack {
            autoFetchedFor = name
            _ = HelperBridge.requestCapture(track: track, audioID: nil, automatic: true)
            EventLog.log("set-up: MPE Draw Audio is in -> fetching \(name)'s patch", source: "plugin \(track)")
        }
        // The set-up card's steps all done for this synth: it stays released
        if setupPatchReady && !setupBendReady {
            if patchReadyAt == nil { patchReadyAt = Date() }
            else if !bendSlow, Date().timeIntervalSince(patchReadyAt!) > 20 { bendSlow = true }
        } else {
            patchReadyAt = nil
            if bendSlow { bendSlow = false }
        }
        if let info = trackInfo, info.audio != nil, setupPatchReady, setupBendReady, let name = info.instrument, setupDoneFor != name {
            setupDoneFor = name
            EventLog.log("set-up done for \(name): MPE Draw Audio, patch, pitch bend -> showing the editor", source: "plugin \(linkedTrack ?? instanceID ?? "?")")
        }
        // First play after loading (one channel): ask for what's missing (not for hardware: MPE+ Audio has its checklist)
        if isPlaying && !wasPlaying && !bendPromptDone && outputMode == .oneChannel && linkedTrack != nil && trackInfo?.hardwareMIDI == nil {
            bendPromptDone = true
            // Only the patch (MPE+ Audio has its own card); not while it's being captured
            if trackInfo?.patchStatus != "ok", trackInfo?.patchStatus != "capturing" { showBendPrompt = true }
        }
        wasPlaying = isPlaying
        // Hardware synth: no control lanes (back to Pitch if one was open); the engine gets them again on a plug-in synth
        if controlsAvailable != appliedControlsAvailable {
            appliedControlsAvailable = controlsAvailable
            if !controlsAvailable, activeLane.isControl { activeLane = .pitch }
            notesChanged()
        }
        learnControllers()
        guard outputMode == .oneChannel, settingsChecked, let id = instanceID else { return }
        let bend = readBendRange?() ?? 48
        if abs(tempo - lastJobTempo) > 0.01 || abs(bend - lastJobBendRange) > 0.01, jobDirtyAt == nil { jobDirtyAt = Date() }
        if let at = jobDirtyAt, Date().timeIntervalSince(at) > 0.3 {
            jobDirtyAt = nil
            writeJob(id, bendRange: bend)
        }
        if Date().timeIntervalSince(lastManifestCheck) > 0.5 {
            lastManifestCheck = Date()
            readManifest(id)
        }
    }

    /// Everything the helper needs to render this track's clashing notes exactly as the engine would play them.
    private func writeJob(_ id: String, bendRange: Double) {
        lastJobTempo = tempo
        lastJobBendRange = bendRange
        encodeState()
        let intensity = intensities
        let list: [[String: Any]] = notes.values.sorted { $0.start < $1.start }.map { n in
            let e = n.engineNote(intensity)
            var lanes: [String: [[Double]]] = [:]
            for (lane, points) in e.lanes { lanes[lane.rawValue] = points.map { [$0.0, $0.1] } }
            var d: [String: Any] = ["key": n.id, "pitch": n.pitch, "start": n.start, "length": n.length,
                                    "velocity": velocities[n.id] ?? 100, "lanes": lanes, "seed": Int(e.seed)]
            if let v = e.vibrato, e.vibratoDepthSemis > 0 {
                d["vibrato"] = ["rate": v.rate, "delay": v.delay, "rise": v.rise, "organic": v.organic, "depthSemis": e.vibratoDepthSemis]
            }
            return d
        }
        var jobControllers: [String: [[Double]]] = [:]
        for (number, ticks) in controllers {
            jobControllers[String(number)] = ticks.keys.sorted().map { [Double($0) / 960, Double(ticks[$0] ?? 0)] }
        }
        // Control lanes: lane name -> [CC, home 0…1] (only the ones drawn)
        var controlsInJob: [String: [Double]] = [:]
        for lane in Lane.controls where controlsAvailable && notes.values.contains(where: { $0.hasCurve(lane) }) {
            let s = controlSetting(lane)
            controlsInJob[lane.rawValue] = [Double(s.cc), s.home]
        }
        let job: [String: Any] = ["mpe": id, "track": linkedTrack ?? "", "version": Int(Date().timeIntervalSince1970 * 1000),
                                  "sampleRate": readSampleRate?() ?? 48_000, "tempo": tempo, "bendRange": bendRange,
                                  "channel": outputChannel, "slideCC": followsHardware ? -1 : 74, "renderAll": renderAll, "notes": list,
                                  "ccs": jobControllers, "controls": controlsInJob]
        if let data = try? JSONSerialization.data(withJSONObject: job) { HelperBridge.writeJob(data, mpeID: id) }
    }

    private func learnControllers() {
        if let read = readControllers {
            let (end, events) = read(controllerCursor)
            controllerCursor = end
            var changed = false
            for e in events {
                let tick = Int((e.beat * 960).rounded())
                runSeen[e.number, default: []].insert(tick)
                if controllers[e.number]?[tick] != e.value { controllers[e.number, default: [:]][tick] = e.value; changed = true }
            }
            if changed, outputMode == .oneChannel { jobDirtyAt = Date() }
        }
        // A stretch played straight through: controllers not heard in it were deleted in Logic
        if isPlaying {
            if let start = runStart, playhead < runEnd - 0.1 || playhead > runEnd + 2 {
                finishRun(start, runEnd)
                runStart = playhead
            } else if runStart == nil {
                runStart = playhead
            }
            runEnd = playhead
        } else if let start = runStart {
            finishRun(start, runEnd)
            runStart = nil
        }
    }

    private func finishRun(_ from: Double, _ to: Double) {
        defer { runSeen = [:] }
        guard to - from > 0.5 else { return }
        let a = Int(((from + 0.05) * 960).rounded()), b = Int(((to - 0.05) * 960).rounded())
        var removed = 0
        for (cc, ticks) in controllers {
            let seen = runSeen[cc] ?? []
            let stale = ticks.keys.filter { $0 >= a && $0 <= b && !seen.contains($0) }
            for t in stale { controllers[cc]?[t] = nil }
            removed += stale.count
        }
        if removed > 0 {
            if outputMode == .oneChannel { jobDirtyAt = Date() }
            encodeState()
        }
    }

    /// Space in MPE+'s window: Logic plays or stops (the helper picks Transport ▸ Play / Stop in Logic's menu).
    func toggleLogicPlayback() {
        HelperBridge.requestTransport(play: !isPlaying)
        EventLog.log("user: space -> \(isPlaying ? "stop" : "play") Logic", source: "plugin \(linkedTrack ?? instanceID ?? "?")")
    }

    /// The pop-up's Capture button: same as MPE+ Audio's.
    func capturePatchFromPrompt() {
        showBendPrompt = false
        guard let track = linkedTrack else { return }
        fetchAskedFor = trackInfo?.instrument
        _ = HelperBridge.requestCapture(track: track, audioID: nil)
        EventLog.log("user: capture the synth's patch (from the first-play pop-up)", source: "plugin \(track)")
    }

    /// One line about how the synth bends, for the Output section.
    var bendSummary: String? {
        guard let info = trackInfo else { return nil }
        let name = info.instrument ?? "The synth"
        func f(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v) }
        var parts: [String] = []
        if let up = info.liveBendUp, let down = info.liveBendDown {
            parts.append(up == 0 && down == 0
                         ? "\(name) doesn't bend live: curved notes are rendered."
                         : "\(name) bends +\(f(up))/−\(f(down)) live: MPE+ follows that, wider curves are rendered.")
        } else if info.patchStatus != "ok" {
            parts.append("Capture \(name)'s patch (in MPE+ Audio) so MPE+ can learn its pitch bend.")
        }
        if let method = info.bendMethod {
            if method == "varispeed" { parts.append("Renders: \(name) has no pitch bend, so rendered notes are bent by varispeed.") }
            else if method == "tune" { parts.append("Renders: \(name) has no pitch bend, so rendered notes are bent with its tuning control (varispeed beyond its range).") }
            else if let up = info.renderBendUp, let down = info.renderBendDown { parts.append("Renders bend up to +\(f(up))/−\(f(down)); beyond that, varispeed.") }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private func readManifest(_ id: String) {
        let m = HelperBridge.renderManifest(mpeID: id)
        // Held back only when MPE+ Audio is there to play them
        // Hardware: MPE+ Audio says what it actually plays (hardwareTick); otherwise the manifest
        if trackInfo?.hardwareMIDI != nil, trackInfo?.audio != nil, HelperBridge.playing(mpeID: id) != nil {
            if m != lastManifest { lastManifest = m }
            let status = m?.status ?? (helperState == .running ? "Planning…" : "Waiting for the helper…")
            if status != renderStatus { renderStatus = status }
            return
        }
        let keys: Set<String> = m?.audioLinked == true ? Set(m?.rendered ?? []) : []
        let status = m?.status ?? (helperState == .running ? "Planning…" : "Waiting for the helper…")
        if status != renderStatus { renderStatus = status }
        if m != lastManifest { lastManifest = m }
        let previews = Set(m?.previewNotes ?? [])
        if previews != previewKeys { previewKeys = previews }
        if keys != renderedKeys {
            renderedKeys = keys
            pushToEngine()
        }
    }

    private func encodeState() {
        var cc: [String: [String: Int]] = [:]
        for (number, ticks) in controllers {
            var byTick: [String: Int] = [:]
            for (t, v) in ticks { byTick[String(t)] = v }
            cc[String(number)] = byTick
        }
        let savedControllers: [String: [String: Int]]? = cc.isEmpty ? nil : cc
        if let data = try? JSONEncoder().encode(SavedState(notes: Array(notes.values), linkedTrack: linkedTrack, instanceID: instanceID,
                                                           parked: parked.isEmpty ? nil : Array(parked.values),
                                                           confirmedSynths: confirmedSynths.isEmpty ? nil : confirmedSynths,
                                                           intensities: Dictionary(uniqueKeysWithValues: intensities.map { ($0.key.rawValue, $0.value) }),
                                                           outputMode: outputMode == .mpe ? nil : outputMode.rawValue,
                                                           outputChannel: outputChannel == 1 ? nil : outputChannel,
                                                           renderAll: renderAll ? true : nil,
                                                           velocities: velocities.isEmpty ? nil : velocities,
                                                           savedAt: Date().timeIntervalSince1970,
                                                           controllers: savedControllers,
                                                           controlSettings: controlSettings.isEmpty ? nil
                                                               : Dictionary(uniqueKeysWithValues: controlSettings.map { ($0.key.rawValue, $0.value) }))) {
            lock.lock(); encoded = data; lock.unlock()
            runningCopyDirty = true
        }
    }

    /// The running copy of our settings (a file per MPE+, written at most twice a second). Logic only keeps
    /// what it last asked us for: after "Recover" (or Xcode replacing the plug-in) it hands back an older copy.
    private var runningCopyDirty = false
    private var lastRunningCopy = Date.distantPast

    private func writeRunningCopy() {
        guard runningCopyDirty, Date().timeIntervalSince(lastRunningCopy) > 0.5, let id = instanceID else { return }
        runningCopyDirty = false
        lastRunningCopy = Date()
        HelperBridge.writeRunningState(stateData, mpeID: id)
    }

    /// "I've Done It" in the synth pop-up: remember it, and read the synth again to check what can be checked.
    /// A synth without MPE: One channel (MPE+ renders the notes that bend differently); MPE+ Audio is asked
    /// for next if the track has none.
    func useOneChannel(for instrument: String) {
        EventLog.log("user: \(instrument) has no MPE -> One channel + MPE Draw Audio", source: "plugin \(linkedTrack ?? instanceID ?? "?")")
        needsAudioDismissed = false
        outputMode = .oneChannel
        confirmSynthSetup(instrument)
        // The same click captures its patch (the helper opens its window for a moment): the renders come from a
        // private copy of the synth with that patch, so there's no separate "Capture patch" step to ask for
        bendPromptDone = true
        if let track = linkedTrack, trackInfo?.patchStatus != "ok" {
            _ = HelperBridge.requestCapture(track: track, audioID: nil)
            EventLog.log("capturing \(instrument)'s patch for the renders", source: "plugin \(track)")
        }
    }

    func confirmSynthSetup(_ instrument: String) {
        confirmedSynths[instrument] = Date()
        showSynthPrompt = false
        if let track = linkedTrack { HelperBridge.requestSynthCheck(track: track, fixRange: nil) }
        EventLog.log("user confirmed \(instrument) is set up for MPE", source: "plugin \(linkedTrack ?? instanceID ?? "?")")
    }

    func synthSetupLater(_ instrument: String) {
        synthPromptLater.insert(instrument)
        showSynthPrompt = false
    }

    /// Safe to call from any thread (Logic may ask for state off the main thread).
    var stateData: Data {
        lock.lock(); defer { lock.unlock() }
        return encoded
    }

    /// Logic restored the plugin's settings (project opened, track duplicated, slot pasted, undo...).
    /// `data` is nil when Logic restored settings that contain nothing of ours.
    func load(_ data: Data?) {
        var saved = data.flatMap { try? JSONDecoder().decode(SavedState.self, from: $0) }
        // A newer running copy of the same MPE+ from the last 2 minutes: Logic just handed back an older
        // copy (Recover, or the plug-in was replaced): take ours
        if let id = saved?.instanceID, let running = HelperBridge.runningState(mpeID: id, maxAge: 120),
           let newer = try? JSONDecoder().decode(SavedState.self, from: running),
           (newer.savedAt ?? 0) > (saved?.savedAt ?? 0) + 0.5 {
            EventLog.log("Logic's copy of my settings is older than my running copy (after Recover?) -> using the running copy", source: "plugin \(id)")
            saved = newer
        }
        loadedSavedAt = saved?.savedAt
        if saved != nil, let encodedNow = saved.flatMap({ try? JSONEncoder().encode($0) }) { lock.lock(); encoded = encodedNow; lock.unlock() }
        let restored = saved
        let apply: () -> Void = { [weak self] in
            guard let self else { return }
            self.openGate(restored: true, savedID: restored?.instanceID)
            guard let saved = restored else { return }
            self.applySaved(saved)
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    private func applySaved(_ saved: SavedState) {
        self.linkedTrack = saved.linkedTrack
        self.notes = Dictionary(saved.notes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        self.parked = Dictionary((saved.parked ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        self.confirmedSynths = saved.confirmedSynths ?? [:]
        var levels = MPEdrawStore.defaultIntensities
        for (key, value) in saved.intensities ?? [:] { if let lane = Lane(rawValue: key) { levels[lane] = value } }
        self.intensities = levels
        var settings: [Lane: ControlSetting] = [:]
        for (key, value) in saved.controlSettings ?? [:] { if let lane = Lane(rawValue: key) { settings[lane] = value } }
        self.controlSettings = settings
        self.velocities = saved.velocities ?? [:]
        var learnt: [Int: [Int: Int]] = [:]
        for (cc, ticks) in saved.controllers ?? [:] {
            guard let n = Int(cc) else { continue }
            for (t, v) in ticks { if let tick = Int(t) { learnt[n, default: [:]][tick] = v } }
        }
        self.controllers = learnt
        self.outputChannel = saved.outputChannel ?? 1
        self.renderAll = saved.renderAll ?? false
        self.outputMode = saved.outputMode.flatMap(OutputMode.init(rawValue:)) ?? .mpe
        // MPE output: no renders for this MPE+ (an old request would keep MPE+ Audio playing them)
        if self.outputMode == .mpe, let id = self.instanceID { HelperBridge.removeJob(mpeID: id) }
        self.selection = []
    }

    // MARK: - Recovering drawings (crash, Recover, closed without saving)

    /// When the copy Logic restored was made (to compare with the session map's copy).
    private var loadedSavedAt: Double?

    /// "Recover drawings from 17:32?" (shown in MPE+'s window)
    struct RecoveryOffer: Equatable { var date: Date; var curved: Int; fileprivate var data: Data }
    @Published var recoveryOffer: RecoveryOffer?
    private var recoveryChecks = 0
    private var lastRecoveryCheck = Date.distantPast

    private func offerRecovery(_ copy: SavedState) {
        guard let data = try? JSONEncoder().encode(copy) else { return }
        let curved = copy.notes.filter { $0.hasAnyCurve }.count
        recoveryOffer = RecoveryOffer(date: Date(timeIntervalSince1970: copy.savedAt ?? 0), curved: curved, data: data)
        EventLog.log("found newer drawings (\(curved) curved notes, from \(recoveryOffer!.date)) than Logic's: asking", source: "plugin \(instanceID ?? "?")")
    }

    func acceptRecovery() {
        guard let offer = recoveryOffer, let copy = try? JSONDecoder().decode(SavedState.self, from: offer.data) else { return }
        recoveryOffer = nil
        if let id = instanceID { HelperBridge.removeRecoverState(mpeID: id) }
        if let track = linkedTrack { HelperBridge.removeRecoverState(track: track) }
        checkpoint("recover drawings")
        applySaved(copy)
        EventLog.log("user: recovered the newer drawings", source: "plugin \(instanceID ?? "?")")
    }

    func declineRecovery() {
        recoveryOffer = nil
        if let id = instanceID { HelperBridge.removeRecoverState(mpeID: id) }
        if let track = linkedTrack { HelperBridge.removeRecoverState(track: track) }
        encodeState()                      // ours becomes the newest copy
        EventLog.log("user: kept Logic's drawings", source: "plugin \(instanceID ?? "?")")
    }

    /// When the project opens, the helper puts the copy the session map keeps in the project next to our
    /// running copy (<id>.recover.json). Newer than what Logic restored = Logic crashed or closed without saving:
    /// ask. Looked for a few times in the first seconds (the helper may notice the project after Logic restored us).
    private func recoveryTick() {
        guard wasRestored, recoveryOffer == nil, recoveryChecks < 6, let id = instanceID,
              Date().timeIntervalSince(lastRecoveryCheck) > 2.5 else { return }
        lastRecoveryCheck = Date()
        recoveryChecks += 1
        // Our own kept copy, else the newest one drawn on our track (by an MPE+ that's no longer there)
        let own = HelperBridge.recoverState(mpeID: id).flatMap { try? JSONDecoder().decode(SavedState.self, from: $0) }
        let byTrack = linkedTrack.flatMap { HelperBridge.recoverState(track: $0) }.flatMap { try? JSONDecoder().decode(SavedState.self, from: $0) }
        for copy in [own, byTrack].compactMap({ $0 }) {
            if (copy.savedAt ?? 0) > (loadedSavedAt ?? 0) + 0.5, copy.notes.contains(where: { $0.hasAnyCurve }) {
                offerRecovery(copy)
                return
            }
        }
        HelperBridge.removeRecoverState(mpeID: id)               // nothing newer: Logic's copy is the latest
    }

    // MARK: - Following Logic's Piano Roll

    /// The editor window opened: give this plugin its own Piano Roll window in Logic.
    func editorOpened(manual: Bool = false) {
        if editorShownAt == nil { editorShownAt = Date() }
        // Logic opens a plugin's window the moment it's inserted, before the helper has spotted the new
        // slot: wait (up to 1.5 s, see sessionMapTick) for "inserted on track X" instead of guessing.
        if !settingsChecked {
            if editorWaitingSince == nil {
                editorWaitingSince = Date()
                EventLog.log("editor opened before settings/insert notice -> waiting for the helper's notice", source: "plugin")
            }
            return
        }
        // Fresh plugin: no window request until the helper has identified our track + region (map entry)
        if awaitingMap || identifying {
            if editorWaitingSince == nil {
                editorWaitingSince = Date()
                EventLog.log("editor open -> waiting for the map entry before asking for a window", source: "plugin \(instanceID ?? "?")")
            }
            return
        }
        if needsManualOpen && !manual { return }
        if manual { needsManualOpen = false; importMessage = nil }
        guard openRollRequest == nil else { return }
        guard HelperBridge.state == .running else {
            wantsOwnWindow = true   // do it as soon as the helper is up
            return
        }
        wantsOwnWindow = false
        // The helper looks this id up in the session map first. If the map doesn't know it yet, we send
        // the track we know for sure (seen at insertion / told by the map), else it uses the selected track.
        // Whatever comes back is our track.
        openRollRequest = HelperBridge.requestOpenRoll(track: knownTrack, mpeID: instanceID)
        EventLog.log("editor opened -> asking for my window (id \(instanceID ?? "?"), known track \(knownTrack ?? "none, use selected"))", source: "plugin \(linkedTrack ?? "?")")
        openRollStarted = Date()
        if openRollRequest != nil { followState = .opening }
    }

    /// The last window request failed: the next try comes sooner.
    private var lastOpenFailed = false

    private func checkOpenRoll() {
        guard let id = openRollRequest else { return }
        if let result = HelperBridge.openRollResult(id) {
            openRollRequest = nil
            lastOpenFailed = !result.ok
            if result.ok, let track = result.track {
                // The helper's answer (map / known / selected track) is this plugin's track: (re)link to it
                knownTrack = track
                if waitingForRegionSince != nil { waitingForRegionSince = nil; importMessage = nil }
                emptyTrack = nil
                followsMainEditor = false
                if linkedTrack != track { linkedTrack = track; notesChanged() }
                lastMirrorDate = .distantPast   // re-read the mirror now
            } else if result.reason == "noRegions", let track = result.track {
                // Empty track (e.g. a duplicated track without its regions): the notes we carry were copied
                // from another track's region, so drop them, and pick up the first region that appears.
                if linkedTrack != track { linkedTrack = track }
                knownTrack = track
                if !notes.isEmpty {
                    EventLog.log("track \(track) has no region -> dropping \(notes.count) copied notes", source: "plugin \(instanceID ?? "?")")
                    notes = [:]; selection = []; notesChanged()
                }
                if waitingForRegionSince == nil { waitingForRegionSince = Date() }
                followState = .noPianoRoll
                emptyTrack = track
                importMessage = nil
            } else {
                importMessage = result.message ?? "Couldn't open a Piano Roll window."
            }
        } else if Date().timeIntervalSince(openRollStarted) > 8 {
            openRollRequest = nil
            importMessage = "The helper didn't open a Piano Roll window in time."
        }
    }

    /// Follow whatever track is open in Logic's main Piano Roll right now.
    func followCurrentPianoRoll() {
        guard let snapshot = HelperBridge.readMirror(),
              let view = snapshot.views.first(where: { !$0.dedicated && $0.track != nil }) ?? snapshot.views.first(where: { $0.track != nil }),
              let track = view.track else {
            importMessage = "Open the region in Logic's Piano Roll first."
            return
        }
        linkedTrack = track
        followsMainEditor = true
        emptyTrack = nil
        apply(snapshot)
    }

    private func pollMirror() {
        guard helperState != .notRunning else {
            if followState != .helperOff { followState = .helperOff }
            return
        }
        // A pending "notes outside the regions" verdict that has now held long enough: re-apply the last read
        if hideCandidate != confirmedHidden, Date().timeIntervalSince(hideCandidateSince) >= 1.5 { lastMirrorDate = .distantPast }
        guard let modified = HelperBridge.mirrorModified, modified != lastMirrorDate else { return }
        lastMirrorDate = modified
        guard let snapshot = HelperBridge.readMirror() else { return }
        apply(snapshot)
    }

    private func apply(_ snapshot: MirrorSnapshot) {
        if let b = snapshot.beatsPerBar, let u = snapshot.beatUnit, b > 0, u > 0, (b, u) != (beatsPerBar, beatUnit) {
            beatsPerBar = b; beatUnit = u
        }
        let views = snapshot.views.filter { $0.track != nil }
        // Not linked yet: wait for our own window (opened for the selected track), or "Follow it".
        guard let linked = linkedTrack else {
            if openRollRequest == nil, followState != .noPianoRoll { followState = .noPianoRoll }
            return
        }
        // Own window: exact track ("3:inst 1"). Main editor: only knows the name ("inst 1").
        let linkedName = Self.displayName(linked)
        let own = views.first { $0.dedicated && $0.track == linked }
        if emptyTrack != nil {            // no region on our track: show nothing from Logic's windows
            if followState != .noPianoRoll { followState = .noPianoRoll }
            return
        }
        let main = followsMainEditor ? views.first(where: { !$0.dedicated && $0.track == linkedName }) : nil
        guard let view = own ?? main else {
            if openRollRequest != nil { return }
            if let other = views.first(where: { !$0.dedicated })?.track {
                if followState != .otherTrack(other) { followState = .otherTrack(other) }
            } else if followState != .noPianoRoll {
                followState = .noPianoRoll
            }
            return
        }
        let state = FollowState.live(linkedName, ownWindow: view.dedicated)
        if followState != state { followState = state }
        if view.check != windowCheck { windowCheck = view.check }
        if (view.missing ?? 0) != missingRegions { missingRegions = view.missing ?? 0 }
        // Regions from the same read as the notes: they move together
        if let spans = view.regions {
            lastSpanRead = Date()
            if spans != regionSpans { regionSpans = spans }
        }
        // Only the notes inside our track's regions right now (read in the same instant as the notes):
        // a region dragged to another track takes its notes with it. Logic rounds region positions to the
        // beat, so allow half a beat.
        var incoming = view.notes.map { DrawNote(pitch: $0.pitch, start: $0.start, length: $0.length) }
        if let spans = view.regions, !spans.isEmpty {
            let slack = beatLength / 2 + 0.01
            let outside = Set(incoming.filter { n in !spans.contains { n.start >= $0.start - slack && n.start < $0.end + slack } }.map(\.id))
            // Logic's region list can blink (a region briefly missing while it scrolls): only act on an
            // "outside" verdict that holds for 1.5 s, so curves aren't parked and lost mid-playback.
            if outside != hideCandidate { hideCandidate = outside; hideCandidateSince = Date() }
            if outside != confirmedHidden, Date().timeIntervalSince(hideCandidateSince) >= 1.5 {
                confirmedHidden = outside
            }
            let inside = incoming.filter { !confirmedHidden.contains($0.id) }
            let hidden = incoming.count - inside.count
            if hidden != hiddenNotes { hiddenNotes = hidden }
            incoming = inside
        } else {
            confirmedHidden = []; hideCandidate = []
            if hiddenNotes != 0 { hiddenNotes = 0 }
        }
        merge(incoming)
        markReady()
    }

    /// Replaces the notes with Logic's, keeping curves: same note -> same curve;
    /// a note moved in time or transposed in Logic takes its curve along.
    private func merge(_ incoming: [DrawNote]) {
        var result: [String: DrawNote] = [:]
        var unmatchedNew: [DrawNote] = []
        var leftovers = notes   // old notes not yet matched

        for var n in incoming {
            if let old = leftovers.removeValue(forKey: n.id) {
                n.curves = old.curves
                result[n.id] = n
            } else {
                unmatchedNew.append(n)
            }
        }

        // Carry curves of notes that moved or were transposed
        let curved = leftovers.values.filter { $0.hasAnyCurve }.sorted { $0.start < $1.start }
        for old in curved {
            let moved = unmatchedNew.indices.filter {
                unmatchedNew[$0].pitch == old.pitch && abs(unmatchedNew[$0].length - old.length) < 0.01
            }
            let transposed = unmatchedNew.indices.filter {
                abs(unmatchedNew[$0].start - old.start) < 0.01 && abs(unmatchedNew[$0].length - old.length) < 0.01
            }
            let candidates = transposed.count == 1 ? transposed : moved
            guard let best = candidates.min(by: {
                abs(unmatchedNew[$0].start - old.start) < abs(unmatchedNew[$1].start - old.start)
            }) else { continue }
            var n = unmatchedNew.remove(at: best)
            n.curves = old.curves
            if selection.contains(old.id) { selection.remove(old.id); selection.insert(n.id) }
            result[n.id] = n
        }
        // Notes that came back (e.g. their region returned to this track) get their parked curves again
        for var n in unmatchedNew {
            if let back = parked.removeValue(forKey: n.id) { n.curves = back.curves }
            result[n.id] = n
        }
        // Curved notes that went away are parked, not forgotten
        let carried = Set(result.keys)
        for old in leftovers.values where old.hasAnyCurve && !carried.contains(old.id) {
            if !result.values.contains(where: { $0.curves == old.curves && $0.pitch == old.pitch }) { parked[old.id] = old }
        }
        if parked.count > 2000 {
            parked = Dictionary(parked.sorted { $0.key < $1.key }.suffix(2000).map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
        }

        if result != notes {
            notes = result
            selection = selection.filter { result[$0] != nil }
        }
    }

    /// "3:inst 1" -> "inst 1"
    static func displayName(_ key: String) -> String {
        guard let colon = key.firstIndex(of: ":"), key[..<colon].allSatisfy(\.isNumber) else { return key }
        return String(key[key.index(after: colon)...])
    }

    // MARK: - MIDI file (backup when the helper can't run)

    func importMIDI(_ data: Data) {
        do {
            let file = try MIDIFileParser.parse(data)
            guard !file.notes.isEmpty else {
                importMessage = "That file has no notes."
                return
            }
            merge(file.notes.map { DrawNote(pitch: $0.pitch, start: $0.start, length: $0.length) })
            importMessage = nil
        } catch {
            importMessage = error.localizedDescription
        }
    }

    // MARK: - Polling

    /// Every 2 s, when the engine counters moved: what the engine did with the notes it got.
    private func logDiagnostics() {
        guard let read = readDiag, Date().timeIntervalSince(lastDiagLog) > 2 else { return }
        let d = read()
        guard d.counts.count >= 6, d.counts != lastDiag else { return }      // empty: the plug-in is gone
        lastDiagLog = Date()
        let old = lastDiag.count == 6 ? lastDiag : Array(repeating: 0, count: 6)
        lastDiag = d.counts
        let delta = (0..<6).map { d.counts[$0] &- old[$0] }
        guard [0, 1, 2, 3, 5].contains(where: { delta[$0] > 0 }) else { return }   // nothing played: stay quiet
        let curved = notes.values.filter { $0.hasAnyCurve }.sorted { $0.start < $1.start }
        let starts = curved.prefix(6).map { "\($0.pitch)@\(String(format: "%.3f", $0.start))" }.joined(separator: " ")
        var line = "engine: +\(delta[0]) notes in (ch1), +\(delta[1]) passed through (ch2-16), +\(delta[2]) matched a curve, "
            + "+\(delta[3]) bends sent, +\(delta[5]) while stopped; curves loaded \(d.counts[4]) (store: \(curved.count) curved, "
            + "\(hiddenNotes) hidden, \(parked.count) parked); last note at beat \(String(format: "%.3f", d.lastBeat))"
        if d.missDiff >= 0 { line += "; last miss: nearest same-pitch curve \(String(format: "%.3f", d.missDiff)) beats away" }
        if !starts.isEmpty { line += "; curved: \(starts)" }
        EventLog.log(line, source: "plugin \(linkedTrack ?? instanceID ?? "?")")
    }

    /// transport.json: the helper records hardware synths only while Logic is stopped. Written when playback
    /// starts or stops, and every second while it plays (a stale "playing" is ignored after 3 s).
    private var lastTransportWrite = Date.distantPast
    private var lastTransportPlaying = false
    private var lastTransportBeat = -1.0
    private func transportTick() {
        guard inDAW else { return }
        let now = Date()
        // Also the playhead when it's moved while stopped: the helper records what's near it first
        let moved = !isPlaying && abs(playhead - lastTransportBeat) > 0.05 && now.timeIntervalSince(lastTransportWrite) > 0.5
        if isPlaying != lastTransportPlaying || (isPlaying && now.timeIntervalSince(lastTransportWrite) > 1) || moved {
            lastTransportPlaying = isPlaying
            lastTransportWrite = now
            lastTransportBeat = playhead
            HelperBridge.writeTransport(playing: isPlaying, beat: playhead)
        }
    }

    private func tick() {
        guard !gone else { return }
        if let read = readHeld?() {
            var held = Set<Int>()
            for p in 0..<64 where read.0 & (UInt64(1) << UInt64(p)) != 0 { held.insert(p) }
            for p in 0..<64 where read.1 & (UInt64(1) << UInt64(p)) != 0 { held.insert(p + 64) }
            if held != heldPitches { heldPitches = held }
        }
        logDiagnostics()
        if let read = readTransport {
            let t = read()
            if abs(t.beat - playhead) > 0.0001 { playhead = t.beat }
            if t.playing != isPlaying { isPlaying = t.playing }
        }
        if let bpm = readTempo?(), bpm > 0, abs(bpm - tempo) > 0.01 { tempo = bpm }
        transportTick()
        updateLoading()
        recoveryTick()
        writeRunningCopy()
        renderTick()
        sessionMapTick()                           // before the gate it only listens (read-only)
        guard settingsChecked else { return }     // the gate: nothing helper-related before it opens
        // Once a second; 4× a second while the helper isn't up yet (so it's picked up as soon as it is)
        if Date().timeIntervalSince(lastHelperCheck) > (helperState == .running ? 1 : 0.25) {
            lastHelperCheck = Date()
            let state = HelperBridge.state
            if state != helperState { helperState = state }
            if state == .notRunning { HelperBridge.launchHelper() }   // (throttled inside)
            if state == .running && wantsOwnWindow { editorOpened() }
            if Features.synthScan, let track = linkedTrack {
                var info = HelperBridge.synthInfo(track: track)
                // A reading taken from a different instrument (the synth was swapped) doesn't count
                if let live = info?.live, live.instrument != info?.instrument { info?.live = nil }
                if info != synthInfo { synthInfo = info }
            }
        }
        checkOpenRoll()
        // Empty track: ask again only once the helper reports a region on it (checked once a second)
        if waitingForRegionSince != nil, editorVisible, openRollRequest == nil,
           Date().timeIntervalSince(openRollStarted) > 1, let track = linkedTrack {
            openRollStarted = Date()
            let appeared = (HelperBridge.regionCount(track: track) ?? 0) > 0
            if appeared != regionAppeared { regionAppeared = appeared }
        }
        // Fallback only (main editor / older helper): the regions file, when the mirror hasn't sent any lately
        if editorVisible, let track = linkedTrack, Date().timeIntervalSince(lastSpanRead) > 3 {
            lastSpanRead = Date()
            let spans = HelperBridge.regionSpans(track: track)
            if spans != regionSpans { regionSpans = spans }
        }
        // (New regions on our track are NOT picked up automatically: that would select things in Logic.
        //  The view shows "Show N new region(s)" and the user clicks it: includeNewRegions().)
        pollMirror()
        // Self-repair: editor open but no correct window of our own -> ask again every few seconds
        // (only right after opening: later the selected track may be a different one)
        if editorVisible, helperState == .running, openRollRequest == nil, repairAttempts < 3,
           Date().timeIntervalSince(editorOpenedAt) < 40,
           Date().timeIntervalSince(openRollStarted) > (lastOpenFailed ? 2.5 : 5) {
            if case .live(_, ownWindow: true) = followState {} else {
                repairAttempts += 1      // at most 3 retries per time the editor is opened
                EventLog.log("no window of my own yet -> asking again (\(repairAttempts)/3)", source: "plugin \(linkedTrack ?? instanceID ?? "?")")
                editorOpened()
            }
        }
        if editorVisible, let track = linkedTrack, Date().timeIntervalSince(lastVisibleMark) > 2 {
            lastVisibleMark = Date()
            HelperBridge.markVisible(track: track)
        }
    }

    // MARK: - Editing curves

    /// Adds a point and returns its index.
    // MARK: - Editing curves (per lane)

    func addPoint(_ lane: Lane, to noteID: String, t: Double, value: Double) -> Int? {
        guard var note = notes[noteID] else { return nil }
        var c = note.curve(lane)
        c.points.append(CurvePoint(t: t, semis: value))
        if lane == .vibrato, note.vibrato == nil { note.vibrato = .defaults }   // drawing its depth adds vibrato
        note.setCurve(lane, c)
        notes[noteID] = note
        return c.points.count - 1
    }

    func movePoint(_ lane: Lane, in noteID: String, index: Int, t: Double, value: Double) {
        guard var note = notes[noteID] else { return }
        var c = note.curve(lane)
        guard c.points.indices.contains(index) else { return }
        c.points[index].t = t
        c.points[index].semis = value
        note.setCurve(lane, c)
        notes[noteID] = note
    }

    func deletePoint(_ lane: Lane, in noteID: String, index: Int) {
        guard var note = notes[noteID] else { return }
        var c = note.curve(lane)
        guard c.points.indices.contains(index) else { return }
        checkpoint()
        addGhosts([note], lanes: [lane])            // the old line dissolves as the new one takes its place
        c.points.remove(at: index)
        note.setCurve(lane, c)
        notes[noteID] = note
    }

    /// Points in time order after a drag; returns where `index` ended up.
    @discardableResult
    func sortPoints(_ lane: Lane, in noteID: String, keeping index: Int? = nil) -> Int? {
        guard var note = notes[noteID] else { return nil }
        var c = note.curve(lane)
        let tracked = index.flatMap { c.points.indices.contains($0) ? c.points[$0] : nil }
        c.points.sort { $0.t < $1.t }
        note.setCurve(lane, c)
        notes[noteID] = note
        return tracked.flatMap { p in c.points.firstIndex(of: p) }
    }

    /// Bend of the segment arriving at point `index` (-1…1; 0 = straight).
    func setBend(_ lane: Lane, in noteID: String, index: Int, bend: Double) {
        guard var note = notes[noteID] else { return }
        var c = note.curve(lane)
        guard c.points.indices.contains(index) else { return }
        let b = min(1, max(-1, bend))
        c.points[index].bend = abs(b) < 0.01 ? nil : b
        note.setCurve(lane, c)
        notes[noteID] = note
    }

    func setSmooth(_ lane: Lane, _ ids: Set<String>, _ on: Bool) {
        checkpoint()
        var updated = notes
        for id in ids {
            guard var note = updated[id] else { continue }
            var c = note.curve(lane)
            c.smooth = on ? true : nil
            note.setCurve(lane, c)
            updated[id] = note
        }
        notes = updated
    }

    /// Clears a lane (default: the one being drawn). Clearing Vibrato also removes the vibrato itself.
    func clearCurves(_ ids: Set<String>, lanes: [Lane]? = nil) {
        checkpoint()
        let which = lanes ?? [activeLane]
        addGhosts(ids.compactMap { notes[$0] }, lanes: which)
        var updated = notes
        for id in ids {
            guard var note = updated[id] else { continue }
            for lane in which {
                note.setCurve(lane, Curve())
                if lane == .vibrato { note.vibrato = nil }
            }
            updated[id] = note
        }
        notes = updated
    }

    /// Changes the vibrato of the notes (turning it on with the defaults where there was none).
    func setVibrato(_ ids: Set<String>, coalesce key: String = "vibrato", _ change: (inout Vibrato) -> Void) {
        checkpoint(key)
        var updated = notes
        for id in ids {
            guard var note = updated[id] else { continue }
            var v = note.vibrato ?? .defaults
            change(&v)
            note.vibrato = v
            // Vibrato plays only where its depth line is: a setting moved on a note without one draws it (full depth,
            // the whole note), so what you hear is always a line you can see and edit
            if note.vibratoDepth?.isEmpty ?? true {
                note.vibratoDepth = Curve(points: [CurvePoint(t: 0, semis: 1), CurvePoint(t: note.length, semis: 1)])
            }
            updated[id] = note
        }
        notes = updated
    }

    /// Vibrato off: its depth curve goes too (on its own it would do nothing).
    func removeVibrato(_ ids: Set<String>) {
        checkpoint()
        addGhosts(ids.compactMap { notes[$0] }, lanes: [.vibrato])
        var updated = notes
        for id in ids {
            updated[id]?.vibrato = nil
            updated[id]?.vibratoDepth = nil
        }
        notes = updated
    }

    /// Notes a Reset button acts on: the selected ones, or all of them when nothing is selected.
    func resetTargets(_ lane: Lane) -> Set<String> {
        let ids = selection.isEmpty ? Set(notes.keys) : selection
        return ids.filter { notes[$0]?.hasCurve(lane) ?? false }
    }

    func setIntensity(_ lane: Lane, _ change: (inout LaneIntensity) -> Void) {
        var level = intensities[lane] ?? LaneIntensity.defaults(lane)
        change(&level)
        intensities[lane] = level
    }

    // MARK: - Undo / redo (curves only: the notes themselves belong to Logic)

    /// Call before an edit. Edits with the same key within a second (one slider drag) make one undo step.
    func checkpoint(_ key: String? = nil) {
        if let key, let last = lastCheckpoint, last.key == key, Date().timeIntervalSince(last.at) < 1 {
            lastCheckpoint = (key: key, at: Date())
            return
        }
        if let key { lastCheckpoint = (key: key, at: Date()) } else { lastCheckpoint = nil }
        undoStack.append(notes.mapValues(\.curves))
        if undoStack.count > 200 { undoStack.removeFirst() }
        redoStack.removeAll()
        canUndo = true
        canRedo = false
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(notes.mapValues(\.curves))
        restoreCurves(previous)
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(notes.mapValues(\.curves))
        restoreCurves(next)
    }

    private func restoreCurves(_ snapshot: [String: NoteCurves]) {
        lastCheckpoint = nil
        var updated = notes
        for id in updated.keys { updated[id]?.curves = snapshot[id] ?? NoteCurves() }
        notes = updated
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    // MARK: - Copy / paste

    /// Copies everything drawn on the single selected note.
    func copyCurves() {
        guard let note = singleSelected else { return }
        Self.clipboard = (note.curves, note.length)
        canPaste = true
    }

    /// Pastes onto every selected note: keeping the timing (cut at the note's end), or stretched to its length.
    func pasteCurves(stretch: Bool) {
        guard let clip = Self.clipboard, !selection.isEmpty else { return }
        checkpoint()
        var updated = notes
        for id in selection {
            guard var note = updated[id] else { continue }
            let scale = stretch && clip.length > 0 ? note.length / clip.length : 1
            func fit(_ c: Curve?) -> Curve? {
                guard var c else { return nil }
                c.points = c.points.compactMap { p in
                    var q = p
                    q.t = p.t * scale
                    return q.t <= note.length + 1e-6 ? q : nil
                }
                return c.isEmpty && !c.isSmooth ? nil : c
            }
            var pasted = clip.curves
            pasted.pitch = fit(pasted.pitch) ?? Curve()
            pasted.vibratoDepth = fit(pasted.vibratoDepth)
            pasted.slide = fit(pasted.slide)
            pasted.pressure = fit(pasted.pressure)
            pasted.controls = pasted.controls.map { all in all.compactMapValues { fit($0) } }.flatMap { $0.isEmpty ? nil : $0 }
            note.curves = pasted
            updated[id] = note
        }
        notes = updated
    }
}

//
//  PianoRollMirror.swift
//  MPEdraw (helper)
//
//  Reads the notes in every Piano Roll open in Logic (the main editor and any separate
//  Piano Roll windows) through Accessibility, and writes them to
//  /private/tmp/MPEdrawDrops/pianoroll-v2.json for the plugin(s).
//
//  Logic describes each note like:
//    "Note at 1 bar 4 beats 3 divisions 41 ticks , D4"   (position, 1-based fields)
//    "Note Length 2 beats 1 division 97 ticks"            (length, counts)
//  Omitted fields are 1 (position) or 0 (length).
//
//  Updates are driven by Logic's Accessibility change notifications, with a backup poll,
//  and a short grace period so Logic rebuilding its UI doesn't make the view flicker.
//

#if os(macOS)
import AppKit
import ApplicationServices

struct PianoRollSnapshot: Codable, Equatable {
    struct Note: Codable, Equatable {
        var pitch: Int
        var start: Double    // quarter notes from bar 1
        var length: Double   // quarter notes
    }
    struct View: Codable, Equatable {
        var window: String       // window title
        var dedicated: Bool      // a separate Piano Roll window (not the main window's editor)
        var track: String?
        var region: String?
        var notes: [Note]
        var check: String? = nil   // "ok", or what doesn't add up (notes outside the track's regions)
        var regions: [Span]? = nil // the track's regions, read in the same instant as the notes
        var missing: Int? = nil    // regions on the track that its window wasn't set up with (new ones)
    }
    struct Span: Codable, Equatable { var name: String; var start: Double; var end: Double }   // quarter notes
    var time: Double
    var views: [View]
    var beatsPerBar: Int = 4       // Logic's time signature (e.g. 6/8 -> 6, 8)
    var beatUnit: Int = 4

    func sameContent(as other: PianoRollSnapshot) -> Bool {
        views == other.views && beatsPerBar == other.beatsPerBar && beatUnit == other.beatUnit
    }
}

/// Accessibility observer callback (plain C function): forwards to the mirror.
nonisolated private func mirrorObserverCallback(_ observer: AXObserver, _ element: AXUIElement,
                                                _ notification: CFString, _ refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    let mirror = Unmanaged<PianoRollMirror>.fromOpaque(refcon).takeUnretainedValue()
    MainActor.assumeIsolated { mirror.logicChanged() }
}

final class PianoRollMirror {
    static let shared = PianoRollMirror()

    private let outFile = URL(fileURLWithPath: "/private/tmp/MPEdrawDrops/pianoroll-v2.json")
    private var timer: Timer?

    /// One open piano roll: its window, the note area, and the legend with region/track names.
    private struct Found {
        var window: AXUIElement
        var key: String          // stable id for this window (titles aren't unique)
        var title: String
        var dedicated: Bool
        var area: AXUIElement
        var legend: AXUIElement?
    }

    /// Windows we know: a stable key each, and the track they show.
    /// Dedicated windows get their track when the helper opens them; for the main editor
    /// we remember the last "on Track …" label (Logic replaces it with "One note selected" etc.).
    private struct KnownWindow { var element: AXUIElement; var key: String; var track: String?; var pinned: Bool; var pinnedAt = Date() }
    private var known: [KnownWindow] = []

    private func knownIndex(_ window: AXUIElement) -> Int {
        if let i = known.firstIndex(where: { CFEqual($0.element, window) }) { return i }
        known.append(KnownWindow(element: window, key: UUID().uuidString, track: nil, pinned: false))
        return known.count - 1
    }

    /// True if this window already belongs to a track (opened earlier by the helper).
    func isPinned(_ window: AXUIElement) -> Bool {
        known.contains { $0.pinned && CFEqual($0.element, window) }
    }

    /// Called by RegionWindows after it opens a window for a track.
    func assign(window: AXUIElement, track: String) {
        let i = knownIndex(window)
        known[i].track = track
        known[i].pinned = true
        known[i].pinnedAt = Date()
        invalidate()
    }

    /// Windows the helper opened for tracks (for the idle-close / quit cleanup).
    func pinnedWindows() -> [(window: AXUIElement, track: String, since: Date)] {
        known.filter { $0.pinned && LogicAX.isValid($0.element) }
            .compactMap { k in k.track.map { (k.element, $0, k.pinnedAt) } }
    }

    func unpin(_ window: AXUIElement) {
        known.removeAll { CFEqual($0.element, window) }
        invalidate()
    }
    private var found: [Found] = []
    private var timeSignature: AXUIElement?
    private var divisionDisplay: AXUIElement?
    /// Ticks per division from Logic's Division display (960 per quarter note): /16 -> 240, /8 -> 480…
    private(set) var divisionTicks: Int?
    private var lastSearch = Date.distantPast
    private var lastWindowCount = -1

    private var last: PianoRollSnapshot?
    private var lastWrite = Date.distantPast
    private var lastGoodViews: [String: PianoRollSnapshot.View] = [:]   // by window title
    private var signature: (beats: Int, unit: Int) = (4, 4)
    /// Logic's time signature as last read (e.g. (6, 8)).
    var currentSignature: (beats: Int, unit: Int) { signature }
    private var lastSeen: [String: Date] = [:]
    private let graceSeconds = 1.5

    // Read budget: windows whose MPE+ editor is open are read on every change; the others
    // at most every `slowInterval` (their last result is reused in between).
    private let slowInterval: TimeInterval = 2
    private var lastRead: [String: Date] = [:]
    private var lastChange: [String: Date] = [:]                     // window key -> when its content last changed                       // window key -> last full read
    private var lastViews: [String: PianoRollSnapshot.View] = [:]    // window key -> last result

    // Timing log (helper-v2/perf.txt): how much the reading costs in real projects
    private var perfReads = 0, perfSkipped = 0, perfNotes = 0
    private var perfTotal: Double = 0, perfMax: Double = 0
    private var perfSince = Date()

    private func isActive(track: String?) -> Bool {
        guard let track else { return false }
        let file = URL(fileURLWithPath: "/private/tmp/MPEdrawDrops/helper-v2/visible")
            .appendingPathComponent(WindowJanitor.visibleFileName(track))
        guard let date = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date else { return false }
        return Date().timeIntervalSince(date) < 4
    }

    private func logPerf(windows: Int) {
        guard Date().timeIntervalSince(perfSince) >= 10 else { return }
        let avg = perfReads > 0 ? perfTotal / Double(perfReads) : 0
        // The helper's own CPU use over this period (user + system time)
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        let cpuPercent = (cpu - cpuAtLastLog) / max(Date().timeIntervalSince(perfSince), 1) * 100
        cpuAtLastLog = cpu
        let line = String(format: "%@ windows %d | reads %d (skipped %d) | avg %.1f ms, max %.1f ms | notes read %d | helper CPU %.1f%% | %@\n",
                          ISO8601DateFormatter().string(from: Date()), windows, perfReads, perfSkipped, avg, perfMax, perfNotes, cpuPercent, Perf.report())
        let file = URL(fileURLWithPath: "/private/tmp/MPEdrawDrops/helper-v2/perf.txt")
        if let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int, size > 200_000 {
            try? FileManager.default.removeItem(at: file)
        }
        if let h = try? FileHandle(forWritingTo: file) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        } else {
            try? line.write(to: file, atomically: true, encoding: .utf8)
        }
        perfReads = 0; perfSkipped = 0; perfNotes = 0; perfTotal = 0; perfMax = 0; perfSince = Date()
    }

    // Change notifications from Logic
    private var observer: AXObserver?
    private var observedPID: pid_t = 0
    private var observedAreas: [AXUIElement] = []
    private var readScheduled = false
    /// Logic signalled a change since the last read. Without one, windows are only re-read by the
    /// safety poll (once a second), not on every tick.
    private var dirty = true
    private let safetyInterval: TimeInterval = 1.0
    private var cpuAtLastLog: Double = 0

    func start() {
        guard timer == nil else { return }
        // Updates come from Logic's change notifications; this tick only catches the rare missed one
        // (each window is re-read at most once a second without a notification).
        timer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    /// Tracks were renumbered (a track inserted/removed above, or renamed): keep each window on its track.
    func renumber(_ mapping: [String: String]) {
        for i in known.indices { if let t = known[i].track, let n = mapping[t] { known[i].track = n } }
        for (title, var view) in lastGoodViews { if let t = view.track, let n = mapping[t] { view.track = n; lastGoodViews[title] = view } }
        last = nil      // publish again right away
        invalidate()
    }

    /// Tracks that currently have their own Piano Roll window.
    var dedicatedTracks: [String] {
        known.filter { $0.pinned && LogicAX.isValid($0.element) }.compactMap(\.track)
    }

    /// Forces a fresh search for piano rolls (e.g. right after opening a new Piano Roll window).
    func invalidate() {
        found = []
        lastSearch = .distantPast
    }

    fileprivate func logicChanged() {
        dirty = true
        guard !readScheduled else { return }
        readScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            MainActor.assumeIsolated {
                self?.readScheduled = false
                self?.tick()
            }
        }
    }

    // MARK: - Loop

    private func tick() {
        let fresh = Perf.measure("mirror") { read() }
        let nowDate = Date()
        var views: [PianoRollSnapshot.View] = []
        var titlesSeen = Set<String>()
        for var view in fresh ?? [] {
            titlesSeen.insert(view.window)
            if view.track == nil, let good = lastGoodViews[view.window],
               nowDate.timeIntervalSince(lastSeen[view.window] ?? .distantPast) < graceSeconds {
                view.track = good.track
                view.region = view.region ?? good.region
            }
            if view.track != nil {
                lastGoodViews[view.window] = view
                lastSeen[view.window] = nowDate
            }
            views.append(view)
        }
        // Views that vanished a moment ago: hold them briefly (Logic rebuilding its UI)
        for (title, good) in lastGoodViews where !titlesSeen.contains(title) {
            if nowDate.timeIntervalSince(lastSeen[title] ?? .distantPast) < graceSeconds {
                views.append(good)
            } else {
                lastGoodViews[title] = nil
                lastSeen[title] = nil
            }
        }
        let snapshot = PianoRollSnapshot(time: nowDate.timeIntervalSince1970, views: views,
                                         beatsPerBar: signature.beats, beatUnit: signature.unit)
        let changed = last.map { !$0.sameContent(as: snapshot) } ?? true
        if changed {
            for v in views where v.dedicated { if let t = v.track { SessionMap.shared.updateFingerprint(track: t, notes: v.notes) } }
        }
        if changed || nowDate.timeIntervalSince(lastWrite) > 1 {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: outFile, options: .atomic)
                lastWrite = nowDate
            }
            last = snapshot
        }
    }

    // MARK: - Reading

    private func read() -> [PianoRollSnapshot.View]? {
        guard AXIsProcessTrusted(), let logic = LogicAX.findLogic() else { return nil }
        let app = AXUIElementCreateApplication(logic.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.3)

        let windows = LogicAX.elements(app, kAXWindowsAttribute)
        known = known.filter { LogicAX.isValid($0.element) }   // forget closed windows
        let needSearch = found.isEmpty || windows.count != lastWindowCount || found.contains { !LogicAX.isValid($0.area) }
        if needSearch {
            guard Date().timeIntervalSince(lastSearch) > 0.3 else { return nil }
            lastSearch = Date()
            lastWindowCount = windows.count
            found = []
            for window in windows {
                let title: String = LogicAX.attribute(window, kAXTitleAttribute) ?? ""
                guard let area = LogicAX.find(in: window, where: { LogicAX.role($0) == "AXLayoutArea" && LogicAX.desc($0) == "Piano Roll" })
                else { continue }
                let legend = LogicAX.find(in: window, where: { LogicAX.desc($0) == "Piano Roll legend" })
                let isMain: Bool = LogicAX.attribute(window, kAXMainAttribute) ?? false
                let dedicated = title.localizedCaseInsensitiveContains("Piano Roll") && !title.localizedCaseInsensitiveContains("Tracks")
                _ = isMain
                let key = known[knownIndex(window)].key
                found.append(Found(window: window, key: key, title: title, dedicated: dedicated, area: area, legend: legend))
                if timeSignature == nil || !LogicAX.isValid(timeSignature) {
                    timeSignature = LogicAX.find(in: window, where: { LogicAX.role($0) == "AXPopUpButton" && LogicAX.desc($0) == "Time Signature" })
                }
                if divisionDisplay == nil || !LogicAX.isValid(divisionDisplay) {
                    // Control bar: "Division display" ("/16"): the grid unit Logic's note positions count in
                    divisionDisplay = LogicAX.find(in: window, where: {
                        LogicAX.role($0) == "AXPopUpButton" && ((LogicAX.attribute($0, kAXHelpAttribute) as String?)?.hasPrefix("Division") ?? false)
                    })
                }
            }
        }
        // The control bar (time signature, division) is in the Tracks window, editor shown or not
        if let main = LogicAX.tracksWindow(app) {
            if timeSignature == nil || !LogicAX.isValid(timeSignature) {
                timeSignature = LogicAX.find(in: main, maxDepth: 8, where: { LogicAX.role($0) == "AXPopUpButton" && LogicAX.desc($0) == "Time Signature" })
            }
            if divisionDisplay == nil || !LogicAX.isValid(divisionDisplay) {
                divisionDisplay = LogicAX.find(in: main, maxDepth: 8, where: {
                    LogicAX.role($0) == "AXPopUpButton" && ((LogicAX.attribute($0, kAXHelpAttribute) as String?)?.hasPrefix("Division") ?? false)
                })
            }
        }
        observe(pid: logic.processIdentifier, app: app)

        // Time signature, e.g. "4/4" or "6/8"
        var beatsPerBar = 4, beatUnit = 4
        if let ts = timeSignature, let value: String = LogicAX.attribute(ts, kAXValueAttribute) {
            let parts = value.split(separator: "/").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if parts.count == 2, parts[0] > 0, parts[1] > 0 { beatsPerBar = parts[0]; beatUnit = parts[1] }
        }
        signature = (beatsPerBar, beatUnit)
        if let d = divisionDisplay, let value: String = LogicAX.attribute(d, kAXValueAttribute),
           let n = Int(value.filter(\.isNumber)), n > 0 {
            divisionTicks = 960 * 4 / n
        }

        var views: [PianoRollSnapshot.View] = []
        for i in found.indices {
            // Logic sometimes replaces the legend: re-find it inside the same window
            if !LogicAX.isValid(found[i].legend) {
                found[i].legend = LogicAX.find(in: found[i].window, where: { LogicAX.desc($0) == "Piano Roll legend" })
            }
            var region: String?, track: String?
            let k = knownIndex(found[i].window)
            if let legend = found[i].legend {
                let texts = LogicAX.elements(legend, kAXChildrenAttribute).map { LogicAX.desc($0) }.filter { !$0.isEmpty }
                if let t = texts.first(where: { $0.hasPrefix("on Track ") }) {
                    region = texts.first
                    let shown = String(t.dropFirst("on Track ".count))
                    if !known[k].pinned {
                        known[k].track = shown
                    } else if let pinnedTrack = known[k].track, Self.displayName(pinnedTrack).caseInsensitiveCompare(shown) != .orderedSame {
                        // A window we opened now shows another track: stop trusting it
                        known[k].pinned = false
                        known[k].track = shown
                    }
                }
            }
            track = known[k].track
            let key = found[i].key
            // Budget: only the main editor and windows whose MPE+ is open are read on changes;
            // the others every `slowInterval`. Nothing signalled: reuse the last read (safety re-read each second).
            let active = !found[i].dedicated || isActive(track: track)
            let age = Date().timeIntervalSince(lastRead[key] ?? .distantPast)
            // Logic doesn't signal every change (e.g. a region moved in the Tracks area): windows whose
            // MPE+ is on screen are read ~8×/s anyway; the rest every 2 s (or on a signal)
            // …and while nothing has changed for 3 s, ~2×/s: back to fast as soon as something moves
            let settled = Date().timeIntervalSince(lastChange[key] ?? .distantPast) > 3
            let interval = active ? (dirty ? 0 : (settled ? 0.45 : 0.12)) : (dirty ? safetyInterval : slowInterval)
            if let previous = lastViews[key], age < interval {
                var reused = previous
                reused.track = track
                views.append(reused)
                perfSkipped += 1
                continue
            }
            let t0 = CFAbsoluteTimeGetCurrent()
            let notes = readNotes(found[i].area, beatsPerBar: beatsPerBar, beatUnit: beatUnit)
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            perfReads += 1; perfTotal += ms; perfMax = max(perfMax, ms); perfNotes += notes.count
            var view = PianoRollSnapshot.View(window: key, dedicated: found[i].dedicated, track: track, region: region, notes: notes)
            if found[i].dedicated, let track {
                // Notes and regions from the same moment, so they can't drift apart (e.g. while a region is dragged)
                let barLength = Double(beatsPerBar) * 4 / Double(beatUnit)
                let spans = SessionMap.shared.regionsNow(track: track, app: app).compactMap { sig -> PianoRollSnapshot.Span? in
                    guard let p = SessionMap.parseRegion(sig), let at = sig.lastIndex(of: "@") else { return nil }
                    return .init(name: String(sig[..<at]), start: (p.start - 1) * barLength, end: (p.end - 1) * barLength)
                }
                view.regions = spans
                if let shown = SessionMap.shared.windowRegionCount(track: track) { view.missing = max(0, spans.count - shown) }
                view.check = verify(notes: notes, spans: spans, track: track, beatUnit: beatUnit)
            }
            if lastViews[key]?.notes != view.notes || lastViews[key]?.regions != view.regions { lastChange[key] = Date() }
            lastViews[key] = view
            lastRead[key] = Date()
            views.append(view)
        }
        dirty = false
        logPerf(windows: found.count)
        return views
    }

    /// Does the window really show this track? Every note must lie in one of the track's regions.
    private var lastCheckLogged: [String: String] = [:]
    private func verify(notes: [PianoRollSnapshot.Note], spans regionSpans: [PianoRollSnapshot.Span], track: String, beatUnit: Int) -> String {
        guard !regionSpans.isEmpty else { return "ok" }
        let spans = regionSpans.map { ($0.start, $0.end) }
        // Logic describes regions rounded to the beat ("5 bars" for 4.4.4.120): allow half a beat each side
        let slack = 0.5 * 4 / Double(beatUnit) + 0.01
        let outside = notes.filter { n in !spans.contains { n.start >= $0.0 - slack && n.start < $0.1 + slack } }
        let result = outside.isEmpty ? "ok" : "\(outside.count) of \(notes.count) notes are outside the track's regions"
        if lastCheckLogged[track] != result {
            lastCheckLogged[track] = result
            EventLog.log("verify \(track): \(result == "ok" ? "window matches its \(spans.count) region(s)" : result)")
        }
        return result
    }

    private func readNotes(_ area: AXUIElement, beatsPerBar: Int, beatUnit: Int) -> [PianoRollSnapshot.Note] {
        struct Raw { var pitch: Int; var pos: [String: Int]; var len: [String: Int]; var x: CGFloat }
        var raws: [Raw] = []
        let wanted = [kAXRoleAttribute, kAXDescriptionAttribute, "AXSizeDescription", kAXPositionAttribute] as CFArray
        for item in LogicAX.elements(area, kAXChildrenAttribute) {
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(item, wanted, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
                  let list = values as? [AnyObject], list.count == 4 else { continue }
            guard (list[0] as? String) == "AXLayoutItem", let d = list[1] as? String, d.hasPrefix("Note at ") else { continue }
            guard let comma = d.range(of: " , ", options: .backwards),
                  let pitch = Self.pitch(from: String(d[comma.upperBound...])) else { continue }
            let pos = Self.components(String(d[d.index(d.startIndex, offsetBy: 8)..<comma.lowerBound]))
            let sizeText = (list[2] as? String) ?? ""
            let len = Self.components(sizeText.replacingOccurrences(of: "Note Length", with: ""))
            var x: CGFloat = 0
            let posValue = list[3] as CFTypeRef
            if CFGetTypeID(posValue) == AXValueGetTypeID() {
                var p = CGPoint.zero
                AXValueGetValue(posValue as! AXValue, .cgPoint, &p)
                x = p.x
            }
            raws.append(Raw(pitch: pitch, pos: pos, len: len, x: x))
        }

        let quarterPerBeat = 4.0 / Double(beatUnit)
        // Logic's own Division setting; the old pixel-based estimate only if it can't be read
        let divisionTicks = self.divisionTicks
            ?? Self.calibrateDivision(raws.map { ($0.pos, $0.x) }, beatsPerBar: beatsPerBar, quarterPerBeat: quarterPerBeat)
        func start(_ p: [String: Int]) -> Double {
            Double((p["bar", default: 1] - 1) * beatsPerBar + (p["beat", default: 1] - 1)) * quarterPerBeat
                + Double((p["division", default: 1] - 1) * divisionTicks + (p["tick", default: 1] - 1)) / 960
        }
        func length(_ l: [String: Int]) -> Double {
            Double(l["bar", default: 0] * beatsPerBar + l["beat", default: 0]) * quarterPerBeat
                + Double(l["division", default: 0] * divisionTicks + l["tick", default: 0]) / 960
        }
        return raws.map { PianoRollSnapshot.Note(pitch: $0.pitch, start: start($0.pos), length: max(1.0 / 960, length($0.len))) }
            .sorted { ($0.start, $0.pitch) < ($1.start, $1.pitch) }
    }

    // MARK: - Notifications

    private func observe(pid: pid_t, app: AXUIElement) {
        if observedPID != pid {
            if let old = observer {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(old), .defaultMode)
            }
            observer = nil
            observedAreas = []
            var created: AXObserver?
            guard AXObserverCreate(pid, mirrorObserverCallback, &created) == .success, let obs = created else { return }
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            for name in [kAXValueChangedNotification, kAXUIElementDestroyedNotification, kAXCreatedNotification,
                         kAXLayoutChangedNotification, kAXSelectedChildrenChangedNotification,
                         kAXMovedNotification, kAXResizedNotification, kAXFocusedWindowChangedNotification,
                         kAXWindowCreatedNotification] {
                AXObserverAddNotification(obs, app, name as CFString, refcon)
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
            observer = obs
            observedPID = pid
        }
        guard let obs = observer else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for f in found where !observedAreas.contains(where: { CFEqual($0, f.area) }) {
            for name in [kAXLayoutChangedNotification, kAXCreatedNotification, kAXUIElementDestroyedNotification,
                         kAXValueChangedNotification, kAXSelectedChildrenChangedNotification] {
                AXObserverAddNotification(obs, f.area, name as CFString, refcon)
            }
            observedAreas.append(f.area)
        }
        observedAreas = observedAreas.filter { LogicAX.isValid($0) }
    }

    /// "2:inst 1" -> "inst 1"
    static func displayName(_ key: String) -> String {
        guard let colon = key.firstIndex(of: ":"), key[..<colon].allSatisfy(\.isNumber) else { return key }
        return String(key[key.index(after: colon)...])
    }

    // MARK: - Parsing

    /// "1 bar 4 beats 3 divisions 41 ticks" -> ["bar": 1, "beat": 4, "division": 3, "tick": 41]
    static func components(_ text: String) -> [String: Int] {
        var result: [String: Int] = [:]
        var pendingNumber: Int?
        var digits = ""
        let cleaned = text.replacingOccurrences(of: "\u{202F}", with: "").replacingOccurrences(of: "\u{00A0}", with: "")
        for word in cleaned.split(whereSeparator: { $0 == " " || $0 == "," }) {
            if word.allSatisfy(\.isNumber) {
                digits += word          // tolerate "1 234" style grouping
                pendingNumber = Int(digits)
                continue
            }
            let w = word.lowercased()
            if let n = pendingNumber {
                for unit in ["bar", "beat", "division", "tick"] where w.hasPrefix(unit) { result[unit] = n }
            }
            pendingNumber = nil
            digits = ""
        }
        return result
    }

    /// "C3", "C#3", "D♭-1" -> MIDI note (Logic: C3 = 60). Handles Logic's odd unsigned octaves for very low notes.
    static func pitch(from name: String) -> Int? {
        let s = name.filter { !$0.isWhitespace && $0 != "\u{202F}" }
        guard let first = s.first else { return nil }
        let base: [Character: Int] = ["C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11]
        guard var pc = base[Character(first.uppercased())] else { return nil }
        var rest = s.dropFirst()
        while let c = rest.first, "#♯b♭".contains(c) {
            pc += (c == "#" || c == "♯") ? 1 : -1
            rest = rest.dropFirst()
        }
        let octaveText = String(rest)
        let octave: Int
        if let o = Int(octaveText) { octave = o }
        else if let u = UInt64(octaveText) { octave = Int(Int64(bitPattern: u)) }
        else { return nil }
        let midi = (octave + 2) * 12 + pc
        return (0...127).contains(midi) ? midi : nil
    }

    /// The length of a "division" depends on the project setting (16ths by default).
    /// Pick the value that best matches the notes' on-screen positions.
    static func calibrateDivision(_ notes: [([String: Int], CGFloat)], beatsPerBar: Int, quarterPerBeat: Double) -> Int {
        let withDivisions = notes.filter { ($0.0["division"] ?? 1) > 1 }
        guard notes.count >= 2, !withDivisions.isEmpty else { return 240 }
        var best = 240, bestError = Double.greatestFiniteMagnitude
        for candidate in [240, 120, 480, 160, 80, 320, 60] {
            let xs = notes.map { Double($0.1) }
            let ts = notes.map { p -> Double in
                Double((p.0["bar", default: 1] - 1) * beatsPerBar + (p.0["beat", default: 1] - 1)) * quarterPerBeat
                    + Double((p.0["division", default: 1] - 1) * candidate + (p.0["tick", default: 1] - 1)) / 960
            }
            let n = Double(ts.count)
            let mt = ts.reduce(0, +) / n, mx = xs.reduce(0, +) / n
            var stt = 0.0, stx = 0.0
            for i in ts.indices { stt += (ts[i] - mt) * (ts[i] - mt); stx += (ts[i] - mt) * (xs[i] - mx) }
            guard stt > 0 else { continue }
            let b = stx / stt, a = mx - b * mt
            let error = ts.indices.reduce(0.0) { $0 + pow(xs[$1] - (a + b * ts[$1]), 2) }
            if error < bestError { bestError = error; best = candidate }
        }
        return best
    }
}

// MARK: - Shared Accessibility helpers for talking to Logic

enum LogicAX {
    /// Logic's running app. Listing every running app is costly and everything asks several times a
    /// second, so the answer is kept while Logic is still running (re-checked every 2 s otherwise).
    private static var cachedLogic: NSRunningApplication?
    private static var lastLookup = Date.distantPast

    static func findLogic() -> NSRunningApplication? {
        if let app = cachedLogic, !app.isTerminated { return app }
        guard Date().timeIntervalSince(lastLookup) > 2 else { return nil }
        lastLookup = Date()
        cachedLogic = NSWorkspace.shared.runningApplications.first { app in
            let id = (app.bundleIdentifier ?? "").lowercased()
            return id.hasPrefix("com.apple.logic") || id == "com.apple.mobilelogic"
                || (app.localizedName ?? "").lowercased().contains("logic pro")
        }
        return cachedLogic
    }

    static func isValid(_ element: AXUIElement?) -> Bool {
        guard let element else { return false }
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .success
    }

    static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    static func elements(_ element: AXUIElement, _ name: String) -> [AXUIElement] {
        attribute(element, name) ?? []
    }

    static func role(_ element: AXUIElement) -> String { attribute(element, kAXRoleAttribute) ?? "" }
    static func desc(_ element: AXUIElement) -> String { attribute(element, kAXDescriptionAttribute) ?? "" }
    static func title(_ element: AXUIElement) -> String { attribute(element, kAXTitleAttribute) ?? "" }

    /// Depth-first search. Skips the insides of big layout areas (note lists, track lanes) unless they match.
    static func find(in element: AXUIElement, depth: Int = 0, maxDepth: Int = 25,
                     where match: (AXUIElement) -> Bool) -> AXUIElement? {
        if depth > maxDepth { return nil }
        if match(element) { return element }
        if depth > 0 && role(element) == "AXLayoutArea" { return nil }
        for child in elements(element, kAXChildrenAttribute) {
            if let found = find(in: child, depth: depth + 1, maxDepth: maxDepth, where: match) { return found }
        }
        return nil
    }

    /// All matches (same pruning as `find`, but can optionally look inside layout areas).
    static func findAll(in element: AXUIElement, depth: Int = 0, maxDepth: Int = 25, enterLayoutAreas: Bool = false,
                        where match: (AXUIElement) -> Bool) -> [AXUIElement] {
        if depth > maxDepth { return [] }
        var out: [AXUIElement] = []
        if match(element) { out.append(element) }
        if depth > 0 && role(element) == "AXLayoutArea" && !enterLayoutAreas { return out }
        for child in elements(element, kAXChildrenAttribute) {
            out += findAll(in: child, depth: depth + 1, maxDepth: maxDepth, enterLayoutAreas: enterLayoutAreas, where: match)
        }
        return out
    }

    /// Menu bar item path, e.g. ["Window", "Open Piano Roll"]; the last title is matched by prefix.
    static func menuItem(_ app: AXUIElement, _ path: [String]) -> AXUIElement? {
        guard let bar: AXUIElement = attribute(app, kAXMenuBarAttribute) else { return nil }
        var current: [AXUIElement] = elements(bar, kAXChildrenAttribute)
        var found: AXUIElement?
        for (i, name) in path.enumerated() {
            let isLast = i == path.count - 1
            guard let item = current.first(where: {
                let t = title($0)
                return isLast ? t.hasPrefix(name) : t == name
            }) else { return nil }
            found = item
            current = elements(item, kAXChildrenAttribute).flatMap { elements($0, kAXChildrenAttribute) }
        }
        return found
    }
}
#endif

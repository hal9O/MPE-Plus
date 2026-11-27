//
//  SynthSettings.swift
//  MPEdraw (helper)
//
//  Reads (and on request fixes) the MPE-relevant settings of Logic's own instruments, which live in
//  the instrument window's extended parameters (disclosure triangle at the bottom):
//    "MIDI Mono Mode:"        pop-up, e.g. "Off" / "On (Base Channel 1)"
//    "Mono Mode Bend Range:"  slider 0…96
//  The helper opens the track's instrument window itself (so it knows the window is the right one: titles
//  are just track names), reads/sets, and closes it again. A window that was already open is left open.
//
//  Switch: HelperFeatures.synthSettings
//

#if os(macOS)
import AppKit
import ApplicationServices
import CoreMIDI

struct LiveSynthSettings: Codable, Equatable {
    var instrument: String
    var monoMode: String?        // as Logic shows it
    var bendRange: Double?
    var readAt: Date
    var note: String?            // what went wrong, or what was changed
    var bendParams: [String: String]? = nil   // third-party: bend-related parameters as Logic shows them
    var maxAvailable: Double? = nil           // highest bend range the synth's parameter offers
    var followsMPE: Bool? = nil               // bend parameter set to "MPE": the synth uses the range MPE+ sends
    var mpeSwitchName: String? = nil          // the synth's own MPE on/off parameter ("MPE Support"), if it has one
    var mpeSwitch: String? = nil              // its value as Logic shows it
    var mpeOn: Bool? = nil
}

final class SynthSettings {
    static let shared = SynthSettings()
    private var busy = false

    /// Reads the settings; with `fixRange`, also turns MIDI Mono Mode on (base channel 1) and sets the bend range.
    /// `userAsked`: the user clicked the badge or Fix, so a window they have open may be switched to Controls
    /// for a moment (and back). Automatic reads never touch a window the user has open.
    func read(track: String, instrument: String, app: AXUIElement, fixRange: Double? = nil, userAsked: Bool = false) async -> LiveSynthSettings? {
        guard HelperFeatures.synthSettings, !busy else { return nil }
        busy = true
        await LogicUILock.shared.acquire("synth check")
        defer { busy = false; LogicUILock.shared.release() }
        var result = LiveSynthSettings(instrument: instrument, readAt: Date())
        let started = Date()

        guard let strip = SessionMap.shared.stripElement(forTrack: track, app: app),
              let slot = Self.instrumentSlot(on: strip),
              let open = LogicAX.elements(slot, kAXChildrenAttribute).first(where: { LogicAX.desc($0) == "open" }) else {
            result.note = "The track's channel strip isn't on screen (show the Mixer or select the track)."
            EventLog.log("synth settings \(track): \(result.note!)")
            return result
        }
        // Already open (titled with the track's name, showing this instrument)? Use it and leave it open.
        // Otherwise open it ourselves: the window that appears is the right one. ("open" toggles in Logic,
        // so never press it on a window that's already open.)
        let before = LogicAX.elements(app, kAXWindowsAttribute)
        let trackName = RegionWindows.displayName(track)
        let existing = before.filter { w in
            (LogicAX.attribute(w, kAXSubroleAttribute) as String?) == "AXDialog" && LogicAX.title(w) == trackName
                && LogicAX.elements(w, kAXChildrenAttribute).contains {
                    // the header names the plug-in in full; strips cut names short ("UADx PolyM")
                    LogicAX.role($0) == "AXStaticText" && ((LogicAX.attribute($0, kAXValueAttribute) as String?) ?? "").hasPrefix(instrument)
                }
        }
        var window: AXUIElement?
        var openedByUs = false
        if existing.count == 1 {
            // The user's own window: read it only if it already shows Controls (or extended parameters);
            // never switch a window the user is looking at.
            let viewTitle = LogicAX.find(in: existing[0], maxDepth: 3, where: { LogicAX.desc($0) == "view" && LogicAX.role($0) == "AXMenuButton" }).map(LogicAX.title)
            if !SynthScanner.shared.knownInstruments.contains(instrument), viewTitle != "Controls" {
                result.note = "\(instrument)'s window is open: close it (or set View to Controls) so MPE+ can read it."
                EventLog.log("synth settings \(track): \(result.note!)")
                return nil
            }
            window = existing[0]
        } else if existing.isEmpty {
            guard HelperFeatures.synthOpensWindows else { return nil }      // never open a synth window by ourselves
            AXUIElementPerformAction(open, kAXPressAction as CFString)
            openedByUs = true
            let openedAt = Date()
            defer { EventLog.log("synth settings: \(instrument)'s window \(window == nil ? "never appeared" : "appeared") after \(Int(Date().timeIntervalSince(openedAt) * 1000)) ms") }
            for _ in 0..<240 where window == nil {         // check often (hide it the moment it appears), up to 6 s
                try? await Task.sleep(nanoseconds: 25_000_000)
                window = LogicAX.elements(app, kAXWindowsAttribute).first { w in
                    (LogicAX.attribute(w, kAXSubroleAttribute) as String?) == "AXDialog" && !before.contains { CFEqual($0, w) }
                }
            }
        }
        // A window we opened goes off-screen while we work, and back where it was just before closing
        // (so Logic remembers its normal place).
        var originalPosition: CGPoint?
        var hiddenPosition: CGPoint?
        let openedWindow = window
        // Logic rebuilds a plug-in window when its view changes: the window we opened is then the dialog
        // that wasn't open before.
        func ourWindow() -> AXUIElement? {
            if let w = openedWindow, LogicAX.isValid(w) { return w }
            guard openedByUs else { return openedWindow }
            return LogicAX.elements(app, kAXWindowsAttribute).first { w in
                (LogicAX.attribute(w, kAXSubroleAttribute) as String?) == "AXDialog" && !before.contains { CFEqual($0, w) }
            }
        }
        func keepHidden() {
            guard openedByUs, var p = hiddenPosition, let w = ourWindow(), let v = AXValueCreate(.cgPoint, &p) else { return }
            AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v)
        }
        if openedByUs, let w = window, let frame = RegionWindows.frame(w) {
            originalPosition = frame.origin
            let farRight = (NSScreen.screens.map { $0.frame.maxX }.max() ?? 5000) + 4000
            hiddenPosition = CGPoint(x: farRight, y: frame.origin.y)
            keepHidden()
        }
        guard let window else {
            result.note = existing.count > 1
                ? "Several \(instrument) windows named “\(trackName)” are open: close them and check again."
                : "Couldn't open \(instrument)'s window."
            EventLog.log("synth settings \(track): \(result.note!)")
            return result
        }
        defer {
            if openedByUs, let w = ourWindow() {
                if var back = originalPosition, let v = AXValueCreate(.cgPoint, &back) {
                    AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v)
                }
                Self.closeWindow(w)
                if let still = ourWindow(), LogicAX.isValid(still) {
                    Self.closeWindow(still)
                    if LogicAX.isValid(still) { EventLog.log("synth settings: couldn't close \(instrument)'s window") }
                }
            }
        }
        // Third-party synths: Logic's generic Controls view (the same table for every plug-in)
        if !SynthScanner.shared.knownInstruments.contains(instrument) {
            result = await thirdParty(win: { ourWindow() ?? window }, rehide: keepHidden, restoreView: openedByUs,
                                      app: app, base: result, fixRange: fixRange)
            EventLog.log("synth settings \(track) \(instrument) [\(Int(Date().timeIntervalSince(started) * 1000)) ms]: bend \(result.bendParams.map { $0.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ", ") } ?? "none")\(result.note.map { " — \($0)" } ?? "")")
            return result
        }
        // Extended parameters: expand if needed (and collapse again afterwards)
        let triangle = LogicAX.elements(window, kAXChildrenAttribute).first { LogicAX.role($0) == "AXDisclosureTriangle" }
        let wasOpen: Int = triangle.flatMap { t -> Int? in LogicAX.attribute(t, kAXValueAttribute) } ?? 1
        if let triangle, wasOpen == 0 {
            AXUIElementPerformAction(triangle, kAXPressAction as CFString)
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        defer { if let triangle, wasOpen == 0 { AXUIElementPerformAction(triangle, kAXPressAction as CFString) } }

        func control(after label: String, role: String) -> AXUIElement? {
            guard let text = LogicAX.find(in: window, maxDepth: 10, where: {
                LogicAX.role($0) == "AXStaticText" && ((LogicAX.attribute($0, kAXValueAttribute) as String?) ?? "").hasPrefix(label)
            }), let cell: AXUIElement = LogicAX.attribute(text, kAXParentAttribute) else { return nil }
            return LogicAX.findAll(in: cell, maxDepth: 3) { LogicAX.role($0) == role }.last
        }
        let modePopup = control(after: "MIDI Mono Mode", role: "AXPopUpButton")
        let rangeSlider = control(after: "Mono Mode Bend Range", role: "AXSlider")
        result.monoMode = modePopup.flatMap { p -> String? in LogicAX.attribute(p, kAXValueAttribute) }
        result.bendRange = rangeSlider.flatMap { r -> Double? in (LogicAX.attribute(r, kAXValueAttribute) as NSNumber?)?.doubleValue }
        if modePopup == nil && rangeSlider == nil {
            result.note = "\(instrument) has no MIDI Mono Mode setting in its window."
        }

        if HelperFeatures.synthFix, let wanted = fixRange {
            var changes: [String] = []
            if let popup = modePopup, !Self.isMonoBase1(result.monoMode ?? "") {
                // Wording differs per instrument: "On (Base Channel 1)" (Alchemy), "On (Common Base Channel 1)" (Retro Synth)
                let items = await Self.openMenu(popup, app: app)
                if let item = items.first(where: { Self.isMonoBase1(LogicAX.title($0)) }) {
                    AXUIElementPerformAction(item, kAXPressAction as CFString)
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    changes.append("MIDI Mono Mode on (base channel 1)")
                } else {
                    EventLog.log("synth settings: no “On … Channel 1” item (\(items.map(LogicAX.title).joined(separator: " | ")))")
                    Self.closeMenu(items, control: popup)
                }
            }
            if let slider = rangeSlider, result.bendRange != wanted {
                if await Self.set(slider, to: wanted) { changes.append("bend range \(Int(wanted))") }
            }
            result.monoMode = modePopup.flatMap { p -> String? in LogicAX.attribute(p, kAXValueAttribute) }
            result.bendRange = rangeSlider.flatMap { r -> Double? in (LogicAX.attribute(r, kAXValueAttribute) as NSNumber?)?.doubleValue }
            result.note = changes.isEmpty ? "Nothing to change." : "Set " + changes.joined(separator: ", ") + "."
        }
        EventLog.log("synth settings \(track) \(instrument): mono mode \(result.monoMode ?? "?"), bend range \(result.bendRange.map { "\(Int($0))" } ?? "?")\(result.note.map { " — \($0)" } ?? "")")
        return result
    }

    // MARK: - Live: follow instrument windows the user has open

    /// Open instrument windows, each tied to its track. A window's title is only the track NAME, so the
    /// track is taken when the window first appears: opening a plug-in from a channel strip selects that
    /// track. (Windows found already open fall back to "the only track with that name and instrument".)
    private var watched: [(window: AXUIElement, track: String)] = []
    private var unresolved: [AXUIElement] = []
    private var lastWatch = Date.distantPast

    func watch(app: AXUIElement, knownInstruments: Set<String>) {
        guard HelperFeatures.synthSettings, !busy, !LogicUILock.shared.isBusy, Date().timeIntervalSince(lastWatch) > 1 else { return }
        lastWatch = Date()
        let dialogs = LogicAX.elements(app, kAXWindowsAttribute).filter { (LogicAX.attribute($0, kAXSubroleAttribute) as String?) == "AXDialog" }
        watched.removeAll { w in !dialogs.contains { CFEqual($0, w.window) } }
        unresolved.removeAll { u in !dialogs.contains { CFEqual($0, u) } }
        // External Instrument's window, opened by the user: its MIDI destination, channel and input are the hardware
        // synth's I/O (MPE+ Audio only asks for what isn't there)
        for d in dialogs {
            guard let instrument = Self.instrumentShown(in: d), instrument.hasPrefix("External") else { continue }
            let title = LogicAX.title(d)
            let track = SessionMap.shared.selectedTrack(app: app).flatMap { RegionWindows.displayName($0) == title ? $0 : nil }
                ?? SessionMap.shared.onlyTrack(named: title)
            guard let track else { continue }
            Self.readExternalInstrument(d, track: track)
        }
        for d in dialogs where !watched.contains(where: { CFEqual($0.window, d) }) && !unresolved.contains(where: { CFEqual($0, d) }) {
            guard let instrument = Self.instrumentShown(in: d), knownInstruments.contains(instrument) else { continue }
            let title = LogicAX.title(d)
            if let selected = SessionMap.shared.selectedTrack(app: app), RegionWindows.displayName(selected) == title {
                watched.append((d, selected))
                EventLog.log("watching \(instrument) window for \(selected)")
            } else if let only = SessionMap.shared.onlyTrack(named: title) {
                watched.append((d, only))
                EventLog.log("watching \(instrument) window for \(only) (only track with that name)")
            } else {
                unresolved.append(d)
                EventLog.log("\(instrument) window “\(title)”: can't tell which same-named track it belongs to — not following it")
            }
        }
        for w in watched {
            guard let instrument = Self.instrumentShown(in: w.window) else { continue }
            let (mode, range) = Self.readControls(in: w.window)
            guard mode != nil || range != nil else { continue }        // extended parameters collapsed
            SynthScanner.shared.updateLive(track: w.track, instrument: instrument, monoMode: mode, bendRange: range)
        }
    }

    private static var externalSeen: [String: String] = [:]     // track -> last readout (logged once)

    /// External Instrument's pop-ups, by their labels: "MIDI Destination" (port, maybe with its channel), "Input"
    /// (interface inputs, or None), a channel if shown on its own.
    static func readExternalInstrument(_ window: AXUIElement, track: String) {
        var fields: [(label: String, value: String)] = []
        for p in LogicAX.findAll(in: window, maxDepth: 12, where: { LogicAX.role($0) == "AXPopUpButton" }) {
            let value: String = LogicAX.attribute(p, kAXValueAttribute) ?? LogicAX.title(p)
            var label = (LogicAX.attribute(p, kAXDescriptionAttribute) as String?) ?? ""
            if label.isEmpty, let parent: AXUIElement = LogicAX.attribute(p, kAXParentAttribute) {
                label = LogicAX.elements(parent, kAXChildrenAttribute)
                    .first { LogicAX.role($0) == "AXStaticText" }
                    .flatMap { LogicAX.attribute($0, kAXValueAttribute) as String? } ?? ""
            }
            fields.append((label, value))
        }
        let readout = fields.map { "\($0.label)=\($0.value)" }.joined(separator: " | ")
        if externalSeen[track] != readout {
            externalSeen[track] = readout
            EventLog.log("External Instrument on \(track): \(readout.isEmpty ? "no pop-ups found" : readout)")
        }
        // The MIDI destination: the pop-up labelled MIDI, or one whose value is a MIDI port
        var ports: [String] = []
        for i in 0..<MIDIGetNumberOfDestinations() { ports.append(HardwarePlayer.name(of: MIDIGetDestination(i))) }
        var midi: String?, channel: Int?, inputs: [Int]?
        for f in fields {
            let l = f.label.lowercased()
            if let port = ports.filter({ !$0.isEmpty && f.value.localizedCaseInsensitiveContains($0) }).max(by: { $0.count < $1.count }) {
                midi = port
                let rest = f.value.replacingOccurrences(of: port, with: "")
                if let n = Int(rest.filter(\.isNumber)), (1...16).contains(n) { channel = n }
            } else if l.contains("channel"), let n = Int(f.value.filter(\.isNumber)), (1...16).contains(n) {
                channel = n
            } else if l.contains("input"), !l.contains("volume") {
                let numbers = f.value.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
                inputs = numbers.isEmpty ? [] : (numbers.count >= 2 ? Array(numbers.prefix(2)) : [numbers[0]])   // [] = None
            }
        }
        guard midi != nil || inputs != nil || channel != nil else { return }
        SessionMap.shared.setExternalInstrument(track: track, midi: midi, channel: channel, inputs: inputs)
    }

    /// The instrument a plug-in window shows (the text next to its disclosure triangle).
    static func instrumentShown(in window: AXUIElement) -> String? {
        let children = LogicAX.elements(window, kAXChildrenAttribute)
        guard let t = children.firstIndex(where: { LogicAX.role($0) == "AXDisclosureTriangle" }), t + 1 < children.count,
              LogicAX.role(children[t + 1]) == "AXStaticText" else { return nil }
        return LogicAX.attribute(children[t + 1], kAXValueAttribute)
    }

    static func readControls(in window: AXUIElement) -> (String?, Double?) {
        func control(after label: String, role: String) -> AXUIElement? {
            guard let text = LogicAX.find(in: window, maxDepth: 10, where: {
                LogicAX.role($0) == "AXStaticText" && ((LogicAX.attribute($0, kAXValueAttribute) as String?) ?? "").hasPrefix(label)
            }), let cell: AXUIElement = LogicAX.attribute(text, kAXParentAttribute) else { return nil }
            return LogicAX.findAll(in: cell, maxDepth: 3) { LogicAX.role($0) == role }.last
        }
        let mode = control(after: "MIDI Mono Mode", role: "AXPopUpButton").flatMap { p -> String? in LogicAX.attribute(p, kAXValueAttribute) }
        let range = control(after: "Mono Mode Bend Range", role: "AXSlider").flatMap { r -> Double? in (LogicAX.attribute(r, kAXValueAttribute) as NSNumber?)?.doubleValue }
        return (mode, range)
    }

    // MARK: - Third-party: Logic's Controls view

    private func thirdParty(win: () -> AXUIElement, rehide: () -> Void, restoreView: Bool,
                            app: AXUIElement, base: LiveSynthSettings, fixRange: Double?) async -> LiveSynthSettings {
        var result = base
        let t0 = Date()
        var timing: [String] = []
        func mark(_ what: String) { timing.append("\(what) \(Int(Date().timeIntervalSince(t0) * 1000))") }
        defer { EventLog.log("synth settings timing (ms): \(timing.joined(separator: ", "))") }

        // Switch the window to Controls (and back to the plug-in's own interface afterwards)
        func viewButton() -> AXUIElement? {
            LogicAX.find(in: win(), maxDepth: 3, where: { LogicAX.desc($0) == "view" && LogicAX.role($0) == "AXMenuButton" })
        }
        var switched = false
        if let button = viewButton(), LogicAX.title(button) != "Controls" {
            switched = await Self.choose(button, itemPrefix: "Controls", app: app)
            rehide()          // the rebuilt window may come back where it was
            // go on as soon as the parameter list is there
            for _ in 0..<20 {
                rehide()
                if LogicAX.find(in: win(), maxDepth: 4, where: { LogicAX.role($0) == "AXTable" }) != nil { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        mark("controls view")
        // Only the bend rows are read (big synths list hundreds of parameters); where they are is remembered
        let rows = Self.bendRows(in: win(), instrument: base.instrument)
        let bends = rows.filter { Self.isBendParameter($0.name) }
        mark("bend rows")
        // The synth's own MPE switch (e.g. Diva's “MPE Support”): read it, and Fix turns it on
        if let sw = rows.first(where: { Self.isMPESwitch($0.name) }) {
            result.mpeSwitchName = sw.name
            result.mpeSwitch = sw.text
            result.mpeOn = !Self.isOff(sw.text)
            if HelperFeatures.synthFix, fixRange != nil, result.mpeOn == false {
                let ok = await Self.turnOn(sw.control, app: app)
                let now = Self.shownText(sw.control)
                result.mpeSwitch = now
                result.mpeOn = !Self.isOff(now)
                EventLog.log("synth settings \(base.instrument): “\(sw.name)” \(sw.text) -> \(now)\(ok ? "" : " (couldn't switch it)")")
                mark("mpe switch")
            }
        }
        if bends.isEmpty {
            result.note = "No bend-range parameter in this synth's parameter list."
        } else {
            result.bendParams = Dictionary(bends.map { ($0.name, $0.text) }, uniquingKeysWith: { a, _ in a })
            let main = bends.first { !$0.name.lowercased().contains("down") } ?? bends[0]
            result.bendRange = Self.number(in: main.text)
            result.followsMPE = main.text.uppercased().contains("MPE") ? true : nil
            if HelperFeatures.synthFix, let wanted = fixRange {
                // Main parameter first; if it took "MPE", the others are left as they are
                let mainGot = await Self.setNumber(main.control, to: wanted, app: app)
                result.maxAvailable = mainGot.max
                let mainNow = Self.shownText(main.control)
                if !mainNow.uppercased().contains("MPE") {
                    for b in bends where b.name != main.name { _ = await Self.setNumber(b.control, to: wanted, app: app) }
                }
                mark("set")
                result.bendParams = Dictionary(bends.map { ($0.name, Self.shownText($0.control)) }, uniquingKeysWith: { a, _ in a })
                if mainNow.uppercased().contains("MPE") {
                    result.followsMPE = true
                    result.bendRange = nil
                    result.note = "Set to MPE: the synth follows MPE+'s range."
                } else {
                    result.bendRange = Self.number(in: mainNow) ?? mainGot.value
                    if result.bendRange == wanted {
                        result.note = "Set to \(Int(wanted))."
                    } else if let max = result.maxAvailable, max < wanted, result.bendRange == max {
                        result.note = "This synth goes up to \(Int(max)): set it there."
                    } else {
                        result.note = "Couldn't change it (still \(result.bendRange.map { "\(Int($0))" } ?? "?"))."
                        result.maxAvailable = nil        // unknown: don't touch MPE+'s range
                    }
                }
            }
        }
        // Back to the plug-in's own interface. The button is rebuilt when the view changes: find it again,
        // and check it really switched (try twice).
        if switched || restoreView, viewButton().map(LogicAX.title) == "Controls" {   // a window we opened always goes back to the synth's own view
            for attempt in 1...2 {
                guard let button = viewButton() else { EventLog.log("synth settings: View button not found to switch back"); break }
                // The plug-in's own view is listed under its name ("Controls | Diva | Articulation")
                let items = await Self.openMenu(button, app: app)
                if let own = items.first(where: { item in
                    let t = LogicAX.title(item).trimmingCharacters(in: .whitespaces)
                    return !t.isEmpty && t != "Controls" && t != "Articulation" && !t.hasSuffix("%")
                }) {
                    AXUIElementPerformAction(own, kAXPressAction as CFString)
                    // Our own window gets closed right after: Logic handles the two in order, so don't
                    // wait for the synth's (possibly heavy) interface to redraw.
                    if restoreView { break }
                } else {
                    EventLog.log("synth settings: no plug-in view in the View menu (\(items.map(LogicAX.title).joined(separator: " | ")))")
                    Self.closeMenu(items, control: button)
                }
                var back = false
                for _ in 0..<10 {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    if let now = viewButton(), LogicAX.title(now) != "Controls" { back = true; break }
                }
                if back { break }
                if attempt == 2 { EventLog.log("synth settings: couldn't switch the window back (View still “\(viewButton().map(LogicAX.title) ?? "?")”)") }
            }
            mark("back to its view")
        }
        return result
    }

    /// Where each synth's bend rows sit in Logic's parameter table (table, row, cell), learned on the first read.
    private static var rowHints: [String: [(table: Int, row: Int, cell: Int)]] = [:]

    static func bendRows(in window: AXUIElement, instrument: String,
                         stop: () -> Bool = { LogicUILock.shared.someoneWaiting }) -> [(name: String, text: String, control: AXUIElement)] {
        let tables = LogicAX.findAll(in: window, maxDepth: 4) { LogicAX.role($0) == "AXTable" }
        if let hints = rowHints[instrument], !hints.isEmpty {
            var out: [(name: String, text: String, control: AXUIElement)] = []
            for h in hints {
                guard h.table < tables.count else { out = []; break }
                let rows = LogicAX.elements(tables[h.table], kAXChildrenAttribute)
                guard h.row < rows.count else { out = []; break }
                let cells = LogicAX.elements(rows[h.row], kAXChildrenAttribute)
                guard h.cell < cells.count, let p = parameter(in: cells[h.cell]), isWanted(p.name) else { out = []; break }
                out.append(p)
            }
            if !out.isEmpty { return out }
            rowHints[instrument] = nil          // the layout changed: scan again
        }
        var out: [(name: String, text: String, control: AXUIElement)] = []
        var hints: [(table: Int, row: Int, cell: Int)] = []
        var allNames: [String] = []
        var stopped = false
        scan: for (ti, table) in tables.enumerated() {
            for (ri, row) in LogicAX.elements(table, kAXChildrenAttribute).enumerated() {
                if ri % 20 == 0, stop() { stopped = true; break scan }   // a Piano Roll window is waiting
                for (ci, cell) in LogicAX.elements(row, kAXChildrenAttribute).enumerated() {
                    let parts = LogicAX.elements(cell, kAXChildrenAttribute)
                    guard let label = parts.first, let raw = LogicAX.attribute(label, kAXValueAttribute) as String? else { continue }
                    let name = raw.hasSuffix(":") ? String(raw.dropLast()) : raw
                    allNames.append(name)
                    guard isWanted(name), let p = parameter(in: cell) else { continue }
                    out.append(p)
                    hints.append((ti, ri, ci))
                }
            }
        }
        if stopped {
            EventLog.log("synth settings \(instrument): stopped reading (a Piano Roll window comes first)")
            return out
        }
        if !hints.isEmpty { rowHints[instrument] = hints }
        // Full scans only: keep the synth's parameter names, to see what it offers (exports/params-<synth>.txt)
        let file = URL(fileURLWithPath: "/private/tmp/MPEdrawDrops/exports/params-\(instrument.replacingOccurrences(of: "/", with: "-")).txt")
        try? allNames.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        if !out.contains(where: { isMPESwitch($0.name) }) {
            let mpeish = allNames.filter { $0.lowercased().contains("mpe") }
            EventLog.log("synth settings \(instrument): no MPE on/off parameter among \(allNames.count) parameters\(mpeish.isEmpty ? "" : " (MPE-related: \(mpeish.joined(separator: ", ")))")")
        }
        return out
    }

    static func isWanted(_ name: String) -> Bool { isBendParameter(name) || isMPESwitch(name) }

    /// The synth's own MPE on/off: "MPE", "MPE Support", "MPE Mode", "MPE Enable"... (not bend or zone settings)
    static func isMPESwitch(_ name: String) -> Bool {
        let n = name.lowercased()
        guard n.range(of: #"(^|[^a-z])mpe([^a-z]|$)"#, options: .regularExpression) != nil else { return false }
        return !isBendParameter(name) && !["zone", "channel", "range", "bend", "pressure", "slide", "timbre", "y ", "z "].contains { n.contains($0) }
    }

    static func isOff(_ text: String) -> Bool {
        ["off", "disabled", "disable", "no", "0", "false", "none", "", "0.0", "0 %", "0%"].contains(text.lowercased().trimmingCharacters(in: .whitespaces))
    }

    /// One cell of Logic's parameter table: name, shown value and control.
    static func parameter(in cell: AXUIElement) -> (name: String, text: String, control: AXUIElement)? {
        let parts = LogicAX.elements(cell, kAXChildrenAttribute)
        guard let label = parts.first, var name = LogicAX.attribute(label, kAXValueAttribute) as String? else { return nil }
        if name.hasSuffix(":") { name.removeLast() }
        if let popup = parts.first(where: { LogicAX.role($0) == "AXPopUpButton" }) { return (name, shownText(popup), popup) }
        if let group = parts.first(where: { LogicAX.role($0) == "AXGroup" }),
           let slider = LogicAX.elements(group, kAXChildrenAttribute).first(where: { LogicAX.role($0) == "AXSlider" }) {
            return (name, shownText(slider), slider)
        }
        if let slider = parts.first(where: { LogicAX.role($0) == "AXSlider" }) { return (name, shownText(slider), slider) }
        return nil
    }

    /// The value a parameter control shows ("2", "MPE", "24 st").
    static func shownText(_ control: AXUIElement) -> String {
        if LogicAX.role(control) == "AXPopUpButton" { return (LogicAX.attribute(control, kAXValueAttribute) as String?) ?? "" }
        return (LogicAX.attribute(control, "AXValueDescription") as String?) ?? ""
    }

    /// Rows of Logic's parameter table(s) whose name matches: name, value as shown, and the control.
    /// Only the label of each row is read unless it matches (big synths list hundreds of parameters).
    static func tableParameters(in window: AXUIElement, matching: (String) -> Bool = { _ in true }) -> [(name: String, text: String, control: AXUIElement)] {
        var out: [(name: String, text: String, control: AXUIElement)] = []
        let tables = LogicAX.findAll(in: window, maxDepth: 4) { LogicAX.role($0) == "AXTable" }
        for table in tables {
            for row in LogicAX.elements(table, kAXChildrenAttribute) {
                for cell in LogicAX.elements(row, kAXChildrenAttribute) {
                    let parts = LogicAX.elements(cell, kAXChildrenAttribute)
                    guard let label = parts.first, var name = LogicAX.attribute(label, kAXValueAttribute) as String? else { continue }
                    if name.hasSuffix(":") { name.removeLast() }
                    guard matching(name) else { continue }
                    if let popup = parts.first(where: { LogicAX.role($0) == "AXPopUpButton" }) {
                        out.append((name, shownText(popup), popup))
                    } else if let group = parts.first(where: { LogicAX.role($0) == "AXGroup" }),
                              let slider = LogicAX.elements(group, kAXChildrenAttribute).first(where: { LogicAX.role($0) == "AXSlider" }) {
                        out.append((name, shownText(slider), slider))
                    } else if let slider = parts.first(where: { LogicAX.role($0) == "AXSlider" }) {
                        out.append((name, shownText(slider), slider))
                    }
                }
            }
        }
        return out
    }

    /// "Pitch Bend Range", "PB Up", "Bend Down", "Bend Range Up"... but not the bend wheel itself.
    static func isBendParameter(_ name: String) -> Bool {
        let n = name.lowercased()
        let bend = n.contains("bend") || n.hasPrefix("pb ") || n.contains(" pb ") || n == "pb"
        let range = ["range", " up", " down", "up", "down", "amount", "amt", "semi", "depth"].contains { n.contains($0) }
        return bend && range && !n.contains("mod") && !n.contains("velocity")
    }

    /// First number in a value text: "2", "24 st", "+48", "±12 semi".
    static func number(in text: String) -> Double? {
        guard let r = text.range(of: #"[0-9]+(\.[0-9]+)?"#, options: .regularExpression) else { return nil }
        return Double(text[r])
    }

    /// Sets a bend control as close to `target` as it goes (never above). Returns what it ended on, and its max.
    static func setNumber(_ control: AXUIElement, to target: Double, app: AXUIElement) async -> (value: Double?, max: Double?) {
        if LogicAX.role(control) == "AXPopUpButton" {
            let menuItems = await openMenu(control, app: app)
            let items = menuItems.compactMap { item in number(in: LogicAX.title(item)).map { (item, $0) } }
            // The exact number first: unambiguous. "MPE" only when the number isn't offered (what "MPE" means
            // can depend on the synth's own MPE switch).
            if !items.contains(where: { $0.1 == target }),
               let mpe = menuItems.first(where: { LogicAX.title($0).trimmingCharacters(in: .whitespaces).uppercased() == "MPE" }) {
                AXUIElementPerformAction(mpe, kAXPressAction as CFString)
                try? await Task.sleep(nanoseconds: 200_000_000)
                return (target, nil)
            }
            let maxValue = items.map { $0.1 }.max()
            guard let pick = items.filter({ $0.1 <= target }).max(by: { $0.1 < $1.1 }) ?? items.min(by: { $0.1 < $1.1 }) else {
                EventLog.log("synth settings: no numeric items in the pop-up menu (\(menuItems.count) items)")
                closeMenu(menuItems, control: control)
                return (nil, maxValue)
            }
            AXUIElementPerformAction(pick.0, kAXPressAction as CFString)
            try? await Task.sleep(nanoseconds: 200_000_000)
            return (pick.1, maxValue)
        }
        // Slider: its raw value isn't semitones, so search on the text Logic shows for it
        guard let lo0 = (LogicAX.attribute(control, kAXMinValueAttribute) as NSNumber?)?.doubleValue,
              let hi0 = (LogicAX.attribute(control, kAXMaxValueAttribute) as NSNumber?)?.doubleValue else { return (nil, nil) }
        func shown() -> Double? { number(in: (LogicAX.attribute(control, "AXValueDescription") as String?) ?? "") }
        func setRaw(_ v: Double) async {
            AXUIElementSetAttributeValue(control, kAXValueAttribute as CFString, NSNumber(value: v))
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        await setRaw(hi0)
        let maxShown = shown()
        var lo = lo0, hi = hi0
        for _ in 0..<16 {
            let mid = (lo + hi) / 2
            await setRaw(mid)
            guard let v = shown() else { break }
            if v == target { return (v, maxShown) }
            if v < target { lo = mid } else { hi = mid }
        }
        await setRaw(lo)
        return (shown(), maxShown)
    }

    /// Closes a plug-in window: its close button, else the window's own close control. Checks it worked.
    static func closeWindow(_ w: AXUIElement) {
        if let close = LogicAX.elements(w, kAXChildrenAttribute).first(where: { LogicAX.desc($0) == "close" }) {
            AXUIElementPerformAction(close, kAXPressAction as CFString)
            for _ in 0..<6 { if !LogicAX.isValid(w) { return }; usleep(30_000) }
        }
        if let button: AXUIElement = LogicAX.attribute(w, kAXCloseButtonAttribute) {
            AXUIElementPerformAction(button, kAXPressAction as CFString)
        }
    }

    /// MIDI Mono Mode on with base channel 1, however the instrument words it
    /// ("On (Base Channel 1)", "On (Common Base Channel 1)"; not "… Channel 16").
    static func isMonoBase1(_ text: String) -> Bool {
        text.hasPrefix("On") && text.range(of: #"Channel 1(?![0-9])"#, options: .regularExpression) != nil
    }

    /// The instrument slot group (bypass / open / list) just before the strip's "MIDI plug-in" button.
    static func instrumentSlot(on strip: AXUIElement) -> AXUIElement? {
        let children = LogicAX.elements(strip, kAXChildrenAttribute)
        guard let midiSlot = children.firstIndex(where: { LogicAX.desc($0) == "MIDI plug-in" }) else { return nil }
        for i in stride(from: midiSlot - 1, through: 0, by: -1) {
            let c = children[i]
            if LogicAX.role(c) == "AXGroup", LogicAX.elements(c, kAXChildrenAttribute).contains(where: { LogicAX.desc($0) == "bypass" }) { return c }
            if LogicAX.desc(c) == "audio plug-in" { break }
        }
        return nil
    }

    /// Opens a pop-up / menu button and returns the items of the menu that appears. Logic's menus show up
    /// either under the button or at app level, so look in both (and via the focused element).
    static func openMenu(_ control: AXUIElement, app: AXUIElement) async -> [AXUIElement] {
        func findMenus() -> [AXUIElement] {
            var menus = LogicAX.findAll(in: control, maxDepth: 2) { LogicAX.role($0) == "AXMenu" }
            if menus.isEmpty { menus = LogicAX.elements(app, kAXChildrenAttribute).filter { LogicAX.role($0) == "AXMenu" } }
            if menus.isEmpty, var current: AXUIElement = LogicAX.attribute(app, kAXFocusedUIElementAttribute) {
                for _ in 0..<4 {
                    if LogicAX.role(current) == "AXMenu" { menus = [current]; break }
                    guard let parent: AXUIElement = LogicAX.attribute(current, kAXParentAttribute) else { break }
                    current = parent
                }
            }
            return menus.flatMap { LogicAX.elements($0, kAXChildrenAttribute) }.filter { LogicAX.role($0) == "AXMenuItem" }
        }
        // Press, then (if no menu shows up) the "show menu" action; wait up to ~1 s for the items each time
        for action in [kAXPressAction, kAXShowMenuAction] {
            AXUIElementPerformAction(control, action as CFString)
            for _ in 0..<16 {
                try? await Task.sleep(nanoseconds: 60_000_000)
                let items = findMenus()
                if !items.isEmpty { return items }
            }
        }
        return []
    }

    /// Closes an open menu through Accessibility (never with the Esc key: in Logic, Esc opens the Tool menu).
    static func closeMenu(_ items: [AXUIElement], control: AXUIElement) {
        if let item = items.first, let menu: AXUIElement = LogicAX.attribute(item, kAXParentAttribute) {
            AXUIElementPerformAction(menu, kAXCancelAction as CFString)
        } else {
            AXUIElementPerformAction(control, kAXCancelAction as CFString)
        }
    }

    /// Picks a pop-up menu item by title prefix.
    private static func choose(_ popup: AXUIElement, itemPrefix: String, app: AXUIElement) async -> Bool {
        let items = await openMenu(popup, app: app)
        guard let item = items.first(where: { LogicAX.title($0).hasPrefix(itemPrefix) }) else {
            EventLog.log("synth settings: menu item “\(itemPrefix)” not found (\(items.count) items: \(items.prefix(12).map(LogicAX.title).joined(separator: " | ")))")
            closeMenu(items, control: popup)
            return false
        }
        AXUIElementPerformAction(item, kAXPressAction as CFString)
        try? await Task.sleep(nanoseconds: 120_000_000)
        return true
    }

    /// An on/off parameter: pick “On”/“Enabled”/“Yes” in its menu, or move its slider to the top.
    static func turnOn(_ control: AXUIElement, app: AXUIElement) async -> Bool {
        if LogicAX.role(control) == "AXPopUpButton" {
            let items = await openMenu(control, app: app)
            let titles = items.map { LogicAX.title($0).trimmingCharacters(in: .whitespaces) }
            let pick = titles.firstIndex { ["on", "enabled", "enable", "yes", "1", "true"].contains($0.lowercased()) }
                ?? titles.firstIndex { !$0.isEmpty && !isOff($0) }
            guard let i = pick else { closeMenu(items, control: control); return false }
            AXUIElementPerformAction(items[i], kAXPressAction as CFString)
            try? await Task.sleep(nanoseconds: 120_000_000)
            return !isOff(shownText(control))
        }
        let top = (LogicAX.attribute(control, kAXMaxValueAttribute) as NSNumber?)?.doubleValue ?? 1
        return await set(control, to: top)
    }

    /// Sets a slider: directly if Logic allows it, else step by step.
    private static func set(_ slider: AXUIElement, to value: Double) async -> Bool {
        func current() -> Double? { (LogicAX.attribute(slider, kAXValueAttribute) as NSNumber?)?.doubleValue }
        AXUIElementSetAttributeValue(slider, kAXValueAttribute as CFString, NSNumber(value: value))
        try? await Task.sleep(nanoseconds: 150_000_000)
        if current() == value { return true }
        for _ in 0..<100 {
            guard let now = current(), now != value else { break }
            AXUIElementPerformAction(slider, (now < value ? kAXIncrementAction : kAXDecrementAction) as CFString)
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return current() == value
    }
}
#endif

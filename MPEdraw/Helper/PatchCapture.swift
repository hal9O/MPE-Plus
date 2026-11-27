//
//  PatchCapture.swift
//  MPEdraw (helper)
//
//  Captures the synth's patch for the render twins, ONLY when the user clicks "Capture patch" in MPE+ Audio:
//  opens the track's instrument window (or uses it if the user has it open), Settings ▸ Save As… into our own
//  folder, closes the window it opened. The saved file is kept in the project (MyProject.logicx/MPE Draw/patches)
//  and its Audio Unit state is what the twins load.
//
//  Logic saves plug-in settings as .pst (its own format) or .aupreset: both are read (the Audio Unit's state is
//  a property list inside). If a file can't be read, a copy is left in exports/ for diagnosis.
//
//  Switch: HelperFeatures.patchCapture
//

#if os(macOS)
import AppKit
import ApplicationServices
import AudioToolbox
import CryptoKit

final class PatchCapture {
    static let shared = PatchCapture()
    private var busy = false
    private let captureRoot = URL(fileURLWithPath: "/private/tmp/MPEdrawDrops/helper-v2/patch-capture", isDirectory: true)

    /// `automatic`: the user just closed the synth's window (they may have changed the patch): capture again,
    /// with the window kept off-screen while it's open.
    /// `reason`: why an automatic capture runs (logged).
    func capture(track: String, automatic: Bool = false, reason: String? = nil) async {
        guard HelperFeatures.patchCapture, !busy else { return }
        busy = true
        defer { busy = false; ignoreWindowsUntil = Date().addingTimeInterval(3) }
        if automatic { EventLog.log("patch capture \(track): \(reason ?? "automatic")") }
        let started = Date()
        // An automatic capture that fails isn't a mistake to show: what was there before stays
        let earlier = SessionMap.shared.trackRecord(track)
        let previous = (status: earlier?.patchStatus == "capturing" ? "none" : earlier?.patchStatus, note: earlier?.patchNote)
        SessionMap.shared.updateTrack(track) { $0.patchStatus = "capturing"; $0.patchNote = nil }
        func fail(_ message: String) {
            EventLog.log("patch capture \(track): \(message)\(automatic ? " (automatic: nothing shown, the previous patch stays)" : "")")
            if automatic {
                SessionMap.shared.updateTrack(track) { $0.patchStatus = previous.status; $0.patchNote = previous.note }
            } else {
                SessionMap.shared.updateTrack(track) { $0.patchStatus = "failed"; $0.patchNote = message }
            }
        }
        guard AXIsProcessTrusted(), let logic = LogicAX.findLogic() else { fail("The helper can't reach Logic."); return }
        let app = AXUIElementCreateApplication(logic.processIdentifier)
        await LogicUILock.shared.acquire("patch capture")
        defer { LogicUILock.shared.release() }

        guard let strip = SessionMap.shared.stripElement(forTrack: track, app: app),
              let slot = SynthSettings.instrumentSlot(on: strip),
              let open = LogicAX.elements(slot, kAXChildrenAttribute).first(where: { LogicAX.desc($0) == "open" }) else {
            fail("Show the track's channel strip (select the track, or open the Mixer), then click Capture again.")
            return
        }
        let instrument = SynthScanner.instrument(on: strip) ?? "the synth"
        SessionMap.shared.updateTrack(track) { $0.instrument = instrument }

        // The instrument window: the user's (left open), or ours (opened now, closed after)
        let before = LogicAX.elements(app, kAXWindowsAttribute)
        let trackName = RegionWindows.displayName(track)
        let existing = before.filter { w in
            (LogicAX.attribute(w, kAXSubroleAttribute) as String?) == "AXDialog" && LogicAX.title(w) == trackName
                && LogicAX.elements(w, kAXChildrenAttribute).contains {
                    LogicAX.role($0) == "AXStaticText" && ((LogicAX.attribute($0, kAXValueAttribute) as String?) ?? "").hasPrefix(instrument)
                }
        }
        var window: AXUIElement?
        var openedByUs = false
        if existing.count == 1 {
            window = existing[0]
        } else if existing.isEmpty {
            AXUIElementPerformAction(open, kAXPressAction as CFString)
            openedByUs = true
            for _ in 0..<240 where window == nil {
                try? await Task.sleep(nanoseconds: 25_000_000)
                window = LogicAX.elements(app, kAXWindowsAttribute).first { w in
                    (LogicAX.attribute(w, kAXSubroleAttribute) as String?) == "AXDialog" && !before.contains { CFEqual($0, w) }
                }
            }
        } else {
            fail("Several \(instrument) windows named “\(trackName)” are open: close them and click Capture again.")
            return
        }
        guard let window else { fail("\(instrument)'s window didn't open."); return }
        // Automatic capture: the window we open stays off-screen (and goes back to its place before closing)
        var originalPosition: CGPoint?
        if openedByUs, automatic, let frame = RegionWindows.frame(window) {
            originalPosition = frame.origin
            var far = CGPoint(x: (NSScreen.screens.map { $0.frame.maxX }.max() ?? 5000) + 4000, y: frame.origin.y)
            if let v = AXValueCreate(.cgPoint, &far) { AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, v) }
        }
        defer {
            if openedByUs {
                if var back = originalPosition, let v = AXValueCreate(.cgPoint, &back) {
                    AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, v)
                }
                SynthSettings.closeWindow(window)
                if LogicAX.isValid(window) { SynthSettings.closeWindow(window) }
            }
        }

        // Settings menu ▸ Save As…
        let folder = captureRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        logic.activate()
        try? await Task.sleep(nanoseconds: 150_000_000)
        guard await chooseSaveAs(in: window, app: app, pid: logic.processIdentifier) else {
            fail("Couldn't find Save As… in \(instrument)'s settings menu.")
            return
        }
        guard await waitForTextField(app, timeout: 4) else {
            fail("Logic's Save window didn't appear.")
            return
        }
        if let field: AXUIElement = LogicAX.attribute(app, kAXFocusedUIElementAttribute) {
            AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "MPE Draw capture" as CFTypeRef)
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        Keys.post(5, flags: [.maskCommand, .maskShift])            // ⌘⇧G: Go to Folder
        try? await Task.sleep(nanoseconds: 350_000_000)
        if let field: AXUIElement = LogicAX.attribute(app, kAXFocusedUIElementAttribute) {
            AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, folder.path as CFTypeRef)
        } else {
            Keys.type(folder.path)
        }
        try? await Task.sleep(nanoseconds: 120_000_000)
        Keys.post(36)                                              // Return: go there
        try? await Task.sleep(nanoseconds: 450_000_000)
        Keys.post(36)                                              // Return: save

        // The saved file
        var saved: URL?
        let deadline = Date().addingTimeInterval(6)
        while saved == nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 80_000_000)
            saved = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .first { !$0.lastPathComponent.hasPrefix(".") }
        }
        // Logic may insist on its own folder (~/Music/Audio Music Apps/Plug-In Settings/<plug-in>): look there too
        if saved == nil {
            let settings = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music/Audio Music Apps/Plug-In Settings", isDirectory: true)
            let recent = Date().addingTimeInterval(-15)
            let files = (FileManager.default.enumerator(at: settings, includingPropertiesForKeys: [.contentModificationDateKey])?.allObjects as? [URL]) ?? []
            saved = files.first { f in
                f.lastPathComponent.hasPrefix("MPE Draw capture")
                    && ((try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) > recent
            }
            if let found = saved {
                EventLog.log("patch capture: Logic saved it in its own folder (\(found.deletingLastPathComponent().lastPathComponent)); moving it out")
                let moved = folder.appendingPathComponent(found.lastPathComponent)
                if (try? FileManager.default.moveItem(at: found, to: moved)) != nil { saved = moved }
            }
        }
        guard let saved else { fail("Logic didn't save the settings file."); return }
        try? await Task.sleep(nanoseconds: 150_000_000)            // let Logic finish writing
        guard let data = try? Data(contentsOf: saved) else { fail("Couldn't read the saved settings."); return }
        guard let state = Self.state(from: data) else {
            let keep = URL(fileURLWithPath: "/private/tmp/MPEdrawDrops/exports/unreadable-patch.\(saved.pathExtension)")
            try? FileManager.default.removeItem(at: keep)
            try? FileManager.default.copyItem(at: saved, to: keep)
            fail("Saved \(instrument)'s settings, but couldn't find the Audio Unit state in them (copy in exports/ for a look).")
            return
        }
        // Which Audio Unit: from the state, else by the instrument's name
        var component = Self.component(in: state)
        if component == nil, let c = SynthScanner.component(named: instrument) {
            component = [c.componentType, c.componentSubType, c.componentManufacturer]
        }
        guard let component else { fail("\(instrument) isn't an Audio Unit the helper can load (Logic's own instruments can't be twinned)."); return }
        let plist = (try? PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)) ?? data
        let hash = SHA256.hash(data: plist).prefix(8).map { String(format: "%02x", $0) }.joined()
        guard let stored = SessionMap.shared.storePatch(plist, track: track, hash: hash) else { fail("Couldn't save the patch in the project."); return }
        SessionMap.shared.updateTrack(track) {
            $0.patchFile = stored
            $0.patchHash = hash
            $0.component = component
            $0.patchCapturedAt = Date()
            $0.patchStatus = "ok"
            $0.patchNote = nil
        }
        try? FileManager.default.removeItem(at: folder)
        EventLog.log("patch capture \(track): \(instrument) captured (\(data.count) bytes, \(saved.pathExtension)) in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        RenderEngine.shared.patchChanged()
    }

    // MARK: - Capturing again when the user closes the synth's window

    private var openWindows: Set<String> = []          // tracks whose (captured) synth window is open
    private var ignoreWindowsUntil = Date.distantPast
    private var lastWatch = Date.distantPast

    /// What can show a change while the synth's window is open: Logic's Edit ▸ Undo title (plug-in parameter
    /// changes are undoable) and the window's Compare button (lit once the settings differ from the saved ones).
    private struct Look: Equatable, CustomStringConvertible {
        var undo: String?
        var compare: String?
        var description: String { "undo “\(undo ?? "?")”, compare \(compare ?? "?")" }
    }
    private var looks: [String: Look] = [:]             // track -> what it looked like when its window opened
    private var changedWhileOpen: Set<String> = []

    private func look(_ window: AXUIElement, app: AXUIElement) -> Look {
        let undo = LogicAX.menuItem(app, ["Edit", "Undo"]).map { LogicAX.title($0) }
        let compare = LogicAX.findAll(in: window, maxDepth: 5) { e in
            let r = LogicAX.role(e)
            return (r == "AXButton" || r == "AXCheckBox") && (LogicAX.desc(e) == "Compare" || LogicAX.title(e) == "Compare")
        }.first.map { b -> String in
            let value: Any? = LogicAX.attribute(b, kAXValueAttribute)
            let enabled: Bool? = LogicAX.attribute(b, kAXEnabledAttribute)
            return "\(value.map { "\($0)" } ?? "-")/\(enabled.map { $0 ? "on" : "off" } ?? "-")"
        }
        return Look(undo: undo, compare: compare)
    }

    /// Called by the session map: a captured synth's window that the user closes after changing something =
    /// a changed patch (captured again). Closed with no change seen: nothing happens.
    func watch(app: AXUIElement) {
        guard HelperFeatures.autoRecapture, Date().timeIntervalSince(lastWatch) > 0.75 else { return }
        lastWatch = Date()
        guard !busy, Date() > ignoreWindowsUntil else { return }
        let captured = SessionMap.shared.capturedTracks()
        guard !captured.isEmpty else { openWindows = []; return }
        let dialogs = LogicAX.elements(app, kAXWindowsAttribute).filter { (LogicAX.attribute($0, kAXSubroleAttribute) as String?) == "AXDialog" }
        var openNow: Set<String> = []
        for (track, instrument) in captured {
            let name = RegionWindows.displayName(track)
            guard let window = dialogs.first(where: { w in
                LogicAX.title(w) == name && LogicAX.elements(w, kAXChildrenAttribute).contains {
                    LogicAX.role($0) == "AXStaticText" && ((LogicAX.attribute($0, kAXValueAttribute) as String?) ?? "").hasPrefix(instrument)
                }
            }) else { continue }
            openNow.insert(track)
            let now = look(window, app: app)
            if let first = looks[track] {
                if now != first, !changedWhileOpen.contains(track) {
                    changedWhileOpen.insert(track)
                    EventLog.log("patch watch \(track): \(instrument) changed while its window is open (\(first) -> \(now))")
                }
            } else {
                looks[track] = now
                EventLog.log("patch watch \(track): \(instrument)'s window is open, watching for changes (\(now))")
            }
        }
        let closed = openWindows.subtracting(openNow)
        openWindows = openNow
        for track in closed {
            looks[track] = nil
            if changedWhileOpen.remove(track) != nil {
                Task { @MainActor in await self.capture(track: track, automatic: true, reason: "the synth's window was closed after a change -> capturing its patch again") }
            } else {
                EventLog.log("patch watch \(track): window closed, no change seen -> not capturing again")
            }
        }
    }

    /// The plug-in window's settings menu (the pop-up showing the setting's name, "Manual") ▸ Save As….
    /// Logic's settings menu doesn't show its items to Accessibility: once it's open (checked: a pop-up menu
    /// window of Logic's is on screen), "Save As" is typed (menus select by typing) and Return picks it.
    /// Nothing is typed unless the menu is really open, so no key ever reaches Logic itself.
    private func chooseSaveAs(in window: AXUIElement, app: AXUIElement, pid: pid_t) async -> Bool {
        let popups = LogicAX.findAll(in: window, maxDepth: 4) { LogicAX.role($0) == "AXPopUpButton" }
            .sorted { (RegionWindows.frame($0)?.minY ?? 0) < (RegionWindows.frame($1)?.minY ?? 0) }
        guard let popup = popups.first else {
            EventLog.log("patch capture: no settings pop-up in the plug-in window")
            return false
        }
        guard !Self.menuOnScreen(pid) else {
            EventLog.log("patch capture: a menu is already open in Logic: not touching it")
            return false
        }
        AXUIElementPerformAction(popup, kAXPressAction as CFString)
        var open = false
        for _ in 0..<25 where !open {
            try? await Task.sleep(nanoseconds: 40_000_000)
            open = Self.menuOnScreen(pid)
        }
        // Readable items (some plug-in windows): press it directly
        let items = LogicAX.findAll(in: app, maxDepth: 3) { LogicAX.role($0) == "AXMenuItem" }
        if let item = items.first(where: { let t = LogicAX.title($0); return t.hasPrefix("Save As") }) {
            AXUIElementPerformAction(item, kAXPressAction as CFString)
            return true
        }
        guard open else {
            EventLog.log("patch capture: the settings menu didn't open")
            return false
        }
        Keys.type("Save As")
        try? await Task.sleep(nanoseconds: 250_000_000)
        guard Self.menuOnScreen(pid) else {
            EventLog.log("patch capture: the settings menu closed while typing")
            return false
        }
        Keys.post(36)                      // Return: the highlighted item (Save As…)
        return true
    }

    /// A pop-up menu window of Logic's is on screen (the window server knows, even when Accessibility doesn't).
    nonisolated static func menuOnScreen(_ pid: pid_t) -> Bool {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        return list.contains { info in
            (info[kCGWindowOwnerPID as String] as? Int).map { pid_t($0) == pid } == true
                && (info[kCGWindowLayer as String] as? Int) == menuLevel
        }
    }

    private func waitForTextField(_ app: AXUIElement, timeout: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let focused: AXUIElement = LogicAX.attribute(app, kAXFocusedUIElementAttribute),
               LogicAX.role(focused) == (kAXTextFieldRole as String) { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    // MARK: - Reading the Audio Unit state out of a settings file

    /// .aupreset: the file is the state. .pst (Logic): the state is a property list somewhere inside.
    nonisolated static func state(from data: Data) -> [String: Any]? {
        if let d = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any], looksLikeState(d) { return d }
        let bytes = [UInt8](data)
        // XML property list inside
        if let start = find(Array("<?xml".utf8), in: bytes, from: 0),
           let end = find(Array("</plist>".utf8), in: bytes, from: start) {
            let slice = Data(bytes[start..<(end + 8)])
            if let d = (try? PropertyListSerialization.propertyList(from: slice, format: nil)) as? [String: Any], looksLikeState(d) { return d }
        }
        // Binary property list inside: try each "bplist00" with every plausible end (its trailer is the last 32 bytes)
        var from = 0
        while let start = find(Array("bplist00".utf8), in: bytes, from: from) {
            from = start + 8
            let maxEnd = bytes.count
            var end = maxEnd
            var tries = 0
            while end > start + 40, tries < 4096 {
                if let d = (try? PropertyListSerialization.propertyList(from: Data(bytes[start..<end]), format: nil)) as? [String: Any],
                   looksLikeState(d) { return d }
                end -= 1
                tries += 1
            }
        }
        return nil
    }

    nonisolated private static func looksLikeState(_ d: [String: Any]) -> Bool {
        d["type"] != nil || d["subtype"] != nil || d["data"] != nil || d["jucePluginState"] != nil || d["vstdata"] != nil || d["name"] != nil
    }

    nonisolated private static func find(_ needle: [UInt8], in hay: [UInt8], from: Int) -> Int? {
        guard needle.count <= hay.count, from <= hay.count - needle.count else { return nil }
        var i = from
        while i <= hay.count - needle.count {
            if hay[i] == needle[0], Array(hay[i..<(i + needle.count)]) == needle { return i }
            i += 1
        }
        return nil
    }

    /// type / subtype / manufacturer, when the state names them.
    nonisolated static func component(in state: [String: Any]) -> [UInt32]? {
        func n(_ key: String) -> UInt32? {
            if let v = state[key] as? NSNumber { return v.uint32Value }
            if let v = state[key] as? Int { return UInt32(truncatingIfNeeded: v) }
            return nil
        }
        guard let t = n("type"), let s = n("subtype"), let m = n("manufacturer") else { return nil }
        return [t, s, m]
    }

    /// The stored patch, for the twins (render queue).
    nonisolated static func loadState(_ file: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}

/// Keyboard events for Logic's save panel (Go to Folder, Return).
enum Keys {
    static func post(_ code: CGKeyCode, flags: CGEventFlags = []) {
        let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)
        let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    static func type(_ text: String) {
        for scalar in text.utf16 {
            var char = scalar
            let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
            let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
            down?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &char)
            up?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &char)
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
        }
    }
}
#endif

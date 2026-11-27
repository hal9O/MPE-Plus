//
//  ExportHelper.swift
//  MPEdraw (helper)
//
//  Runs in the background when the MPE+ plugin is loaded. When the plugin asks
//  (a region was dragged onto it), it drives Logic's
//  File → Export → Selection as MIDI File… and saves into the shared drop folder.
//
//  Needs Accessibility permission (System Settings → Privacy & Security → Accessibility).
//

#if os(macOS)
import AppKit
import ApplicationServices

final class ExportHelper {
    static let shared = ExportHelper()

    private let root = URL(fileURLWithPath: "/private/tmp/MPEdrawDrops", isDirectory: true)
    private var requests: URL { root.appendingPathComponent("requests-v2", isDirectory: true) }
    private var exports: URL { root.appendingPathComponent("exports", isDirectory: true) }
    private var helperDir: URL { root.appendingPathComponent("helper-v2", isDirectory: true) }

    private var timer: Timer?
    private var busy = false
    private var lastHeartbeat = Date.distantPast
    private var askedForPermission = false

    private let logicBundleIDs = ["com.apple.logic10", "com.apple.logic.pro", "com.apple.mainstage3"]

    func start() {
        guard timer == nil else { return }
        // The newest helper takes over: older ones see this pid file change and quit.
        let me = ProcessInfo.processInfo.processIdentifier
        try? FileManager.default.createDirectory(at: helperDir, withIntermediateDirectories: true)
        try? "\(me)".write(to: helperDir.appendingPathComponent("pid.txt"), atomically: true, encoding: .utf8)
        for other in NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            where other.processIdentifier != me {
            if !other.terminate() { other.forceTerminate() }
        }
        let fm = FileManager.default
        for dir in [requests, exports, helperDir] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        heartbeat()
        // "I'm alive" on its own thread: reading Logic can stall the main thread for seconds when Logic is busy
        // (heavy plug-in interfaces), and the plugins must not think the helper died.
        let statusFile = helperDir.appendingPathComponent("status.txt")
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        source.schedule(deadline: .now() + 1, repeating: 1.0)
        source.setEventHandler { @Sendable in ExportHelper.writeStatus(statusFile) }
        source.resume()
        beatSource = source
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    // MARK: - Heartbeat + request polling

    private var beatSource: DispatchSourceTimer?

    nonisolated static func writeStatus(_ file: URL) {
        let line = "\(AXIsProcessTrusted() ? "ok" : "needs-accessibility") \(Int(Date().timeIntervalSince1970))"
        try? line.write(to: file, atomically: true, encoding: .utf8)
    }

    private func heartbeat() {
        let trusted = AXIsProcessTrusted()
        if !trusted && !askedForPermission {
            askedForPermission = true
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
        let state = trusted ? "ok" : "needs-accessibility"
        let line = "\(state) \(Int(Date().timeIntervalSince1970))"
        try? line.write(to: helperDir.appendingPathComponent("status.txt"), atomically: true, encoding: .utf8)
        lastHeartbeat = Date()
    }

    private func poll() {
        let t0 = CFAbsoluteTimeGetCurrent()
        defer { Perf.add("requests", ms: (CFAbsoluteTimeGetCurrent() - t0) * 1000) }
        // A newer helper started: step aside.
        if let owner = try? String(contentsOf: helperDir.appendingPathComponent("pid.txt"), encoding: .utf8),
           let pid = Int32(owner.trimmingCharacters(in: .whitespacesAndNewlines)),
           pid != ProcessInfo.processInfo.processIdentifier {
            exit(0)
        }
        if Date().timeIntervalSince(lastHeartbeat) >= 1 { heartbeat() }
        guard !busy else { return }
        let files = (try? FileManager.default.contentsOfDirectory(at: requests, includingPropertiesForKeys: [.creationDateKey])) ?? []
        guard let request = files.filter({ $0.pathExtension == "request" })
                .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).first else { return }
        let id = request.deletingPathExtension().lastPathComponent
        let requestText = (try? String(contentsOf: request, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(at: request)
        EventLog.log("request \(id.prefix(12))… \(requestText.replacingOccurrences(of: "\n", with: " | "))")
        if id.hasPrefix("axdump") {
            dumpLogicAccessibility()
            return
        }
        if id.hasPrefix("menuprobe-") {
            let track = requestText.trimmingCharacters(in: .whitespacesAndNewlines)
            Task { @MainActor in await MenuProbe.run(track: track) }
            return
        }
        if id.hasPrefix("synthcheck-") {
            // Request: first line = track, second line = bend range to set ("" = just read)
            let lines = requestText.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let track = lines.first ?? ""
            let fix = lines.count > 1 ? Double(lines[1]) : nil
            guard !track.isEmpty, let logic = LogicAX.findLogic() else { return }
            let app = AXUIElementCreateApplication(logic.processIdentifier)
            Task { @MainActor in await SynthScanner.shared.check(track: track, app: app, fixRange: fix) }
            return
        }
        if id.hasPrefix("transport-") {
            // Space in MPE+'s window: Transport ▸ Play / Stop in Logic's menu bar (a menu command, no click)
            let play = requestText.trimmingCharacters(in: .whitespacesAndNewlines) != "stop"
            guard let logic = LogicAX.findLogic() else { return }
            let app = AXUIElementCreateApplication(logic.processIdentifier)
            let items = LogicAX.menuItem(app, ["Transport"]).map { top in
                LogicAX.elements(top, kAXChildrenAttribute).flatMap { LogicAX.elements($0, kAXChildrenAttribute) }
            } ?? []
            let names = play ? ["Play", "Play or Stop"] : ["Stop", "Play or Stop"]
            if let item = names.lazy.compactMap({ n in items.first { LogicAX.title($0) == n } }).first {
                AXUIElementPerformAction(item, kAXPressAction as CFString)
                EventLog.log("transport: space in MPE Draw -> Transport ▸ \(LogicAX.title(item))")
            } else {
                EventLog.log("transport: no \(names.joined(separator: " / ")) in Logic's Transport menu (items: \(items.map { LogicAX.title($0) }.filter { !$0.isEmpty }.joined(separator: ", ")))")
            }
            return
        }
        if id.hasPrefix("capture-") {
            // The user clicked Capture patch in MPE+ Audio. Request: first line = track
            // Third line "auto": MPE+'s set-up fetching it by itself (window off-screen, a failure isn't shown)
            let lines = requestText.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let track = lines.first ?? ""
            guard !track.isEmpty else { return }
            let auto = lines.count > 2 && lines[2] == "auto"
            busy = true
            Task { @MainActor in
                await PatchCapture.shared.capture(track: track, automatic: auto,
                                                  reason: auto ? "set-up: MPE+ Audio is in -> fetching the patch" : nil)
                self.busy = false
            }
            return
        }
        if id.hasPrefix("closeroll-") {
            // Request: first line = track, second line = MPE+ instance id (optional)
            let lines = requestText.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let track = lines.first ?? ""
            if lines.count > 1, !lines[1].isEmpty { SessionMap.shared.markOrphaned(id: lines[1]) }
            if !track.isEmpty { WindowJanitor.shared.closeWindows(forTrack: track) }
            return
        }
        if id.hasPrefix("openroll-") {
            // Request: first line = track, second line = placement, third line = MPE+ instance id
            let lines = requestText.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let track = lines.first ?? ""
            let placement = lines.count > 1 && !lines[1].isEmpty ? lines[1] : "background"
            let mpeID = lines.count > 2 && !lines[2].isEmpty ? lines[2] : nil
            let refresh = lines.count > 3 && lines[3] == "refresh"
            let outDir = exports.appendingPathComponent(id, isDirectory: true)
            try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            busy = true
            Task { @MainActor in
                await RegionWindows.shared.open(requestedTrack: track, placement: placement, mpeID: mpeID, refresh: refresh, outDir: outDir)
                self.busy = false
            }
            return
        }
        busy = true
        Task { @MainActor in
            await self.export(id: id)
            self.busy = false
        }
    }

    // MARK: - The export

    private func export(id: String) async {
        let outDir = exports.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        func fail(_ message: String) {
            try? message.write(to: outDir.appendingPathComponent("error.txt"), atomically: true, encoding: .utf8)
        }

        guard AXIsProcessTrusted() else {
            fail("The MPE+ helper needs permission: System Settings → Privacy & Security → Accessibility → turn on MPEdraw.")
            return
        }
        guard let logic = findLogic() else {
            let candidates = NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular }
                .map { "\($0.localizedName ?? "?") (\($0.bundleIdentifier ?? "?"))" }
                .joined(separator: ", ")
            fail("Couldn't find Logic Pro among running apps: \(candidates)")
            return
        }

        logic.activate()
        await sleep(0.2)
        let app = AXUIElementCreateApplication(logic.processIdentifier)

        // 1. File → Export → Selection as MIDI File…
        guard let item = findExportMIDIItem(in: app) else {
            fail("Couldn't find File → Export → Selection as MIDI File in Logic's menus.")
            return
        }
        AXUIElementPerformAction(item, kAXPressAction as CFString)

        // 2. Wait for the save panel (its name field gets keyboard focus)
        let fm = FileManager.default
        let logicFolder = exports.appendingPathComponent("MPEdraw Exports", isDirectory: true)
        try? fm.createDirectory(at: logicFolder, withIntermediateDirectories: true)
        for old in (try? fm.contentsOfDirectory(at: logicFolder, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: old)
        }
        guard await waitForFocusedTextField(app, timeout: 4) else {
            fail("Logic's export window didn't appear. Is the region selected?")
            return
        }

        // 3. Point it at our folder, unless Logic already remembers it from last time
        if !panelShowsFolder(app, named: logicFolder.lastPathComponent) {
            postKey(5, flags: [.maskCommand, .maskShift])   // ⌘⇧G: Go to Folder
            await sleep(0.35)
            if let field: AXUIElement = attribute(app, kAXFocusedUIElementAttribute) {
                AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, logicFolder.path as CFTypeRef)
            } else {
                type(logicFolder.path)
            }
            await sleep(0.1)
            postKey(36)                                      // Return: go there
            await sleep(0.4)
        }

        // 4. Save (Return = the default button)
        postKey(36)

        // 5. Wait for the file, then hand it to the plugin
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            let files = (try? fm.contentsOfDirectory(at: logicFolder, includingPropertiesForKeys: nil)) ?? []
            if let mid = files.first(where: { $0.pathExtension.lowercased() == "mid" }) {
                await sleep(0.1)   // let Logic finish writing
                try? fm.moveItem(at: mid, to: outDir.appendingPathComponent("region.mid"))
                return
            }
            await sleep(0.05)
        }
        fail("Logic didn't save the MIDI file. Try again, or use File → Export → Selection as MIDI File yourself.")
    }

    private func waitForFocusedTextField(_ app: AXUIElement, timeout: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let focused: AXUIElement = attribute(app, kAXFocusedUIElementAttribute),
               role(focused) == (kAXTextFieldRole as String) {
                return true
            }
            await sleep(0.05)
        }
        return false
    }

    /// True if the save panel's "Where" pop-up already shows the folder.
    private func panelShowsFolder(_ app: AXUIElement, named folder: String) -> Bool {
        guard let window: AXUIElement = attribute(app, kAXFocusedWindowAttribute) else { return false }
        return containsPopUp(window, value: folder, depth: 0)
    }

    private func containsPopUp(_ element: AXUIElement, value: String, depth: Int) -> Bool {
        if depth > 10 { return false }
        for child in children(element) {
            if role(child) == (kAXPopUpButtonRole as String) {
                let v: String = attribute(child, kAXValueAttribute) ?? ""
                if v == value { return true }
            }
            if containsPopUp(child, value: value, depth: depth + 1) { return true }
        }
        return false
    }

    // MARK: - Investigation: what does Logic expose to Accessibility?

    /// Writes Logic's accessibility tree to exports/axdump.txt (role, subrole, title, value, description, frame).
    private func dumpLogicAccessibility() {
        guard AXIsProcessTrusted(), let logic = findLogic() else {
            try? "no access or Logic not found".write(to: exports.appendingPathComponent("axdump.txt"), atomically: true, encoding: .utf8)
            return
        }
        let app = AXUIElementCreateApplication(logic.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 2)
        var out = "Logic: \(logic.localizedName ?? "?") \(logic.bundleIdentifier ?? "?")\n"
        var count = 0
        func text(_ v: CFTypeRef?) -> String {
            guard let v else { return "" }
            if let s = v as? String { return s }
            if let n = v as? NSNumber { return n.stringValue }
            if CFGetTypeID(v) == AXValueGetTypeID() {
                let ax = v as! AXValue
                var point = CGPoint.zero, size = CGSize.zero
                if AXValueGetValue(ax, .cgPoint, &point) { return "(\(Int(point.x)),\(Int(point.y)))" }
                if AXValueGetValue(ax, .cgSize, &size) { return "[\(Int(size.width))x\(Int(size.height))]" }
            }
            return ""
        }
        func walk(_ el: AXUIElement, _ depth: Int) {
            guard depth < 40, count < 20000 else { return }
            count += 1
            var line = String(repeating: "  ", count: depth)
            for key in [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXValueAttribute,
                        kAXDescriptionAttribute, kAXHelpAttribute, "AXIdentifier", kAXPositionAttribute, kAXSizeAttribute] {
                var v: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, key as CFString, &v) == .success {
                    let t = text(v)
                    if !t.isEmpty { line += "\(key.replacingOccurrences(of: "AX", with: ""))=\(t.prefix(120)) " }
                }
            }
            var names: CFArray?
            if AXUIElementCopyAttributeNames(el, &names) == .success, let list = names as? [String] {
                let extra = list.filter { !["AXRole","AXSubrole","AXTitle","AXValue","AXDescription","AXHelp","AXIdentifier",
                                            "AXPosition","AXSize","AXChildren","AXParent","AXWindow","AXTopLevelUIElement",
                                            "AXFocused","AXEnabled","AXFrame","AXRoleDescription","AXChildrenInNavigationOrder"].contains($0) }
                if !extra.isEmpty {
                    line += "| "
                    for name in extra {
                        var v: CFTypeRef?
                        let ok = AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success
                        var shown = ok ? text(v) : ""
                        if ok, shown.isEmpty, let v, let arr = v as? [Any] { shown = "<\(arr.count) items>" }
                        line += shown.isEmpty ? "\(name) " : "\(name)=\(shown.prefix(80)) "
                    }
                }
            }
            var actions: CFArray?
            if AXUIElementCopyActionNames(el, &actions) == .success, let list = actions as? [String], !list.isEmpty {
                line += "|| " + list.joined(separator: ",")
            }
            out += line + "\n"
            for child in children(el) { walk(child, depth + 1) }
        }
        let windows: [AXUIElement] = attribute(app, kAXWindowsAttribute) ?? []
        for w in windows { walk(w, 0) }
        try? out.write(to: exports.appendingPathComponent("axdump.txt"), atomically: true, encoding: .utf8)
    }

    /// Logic's app ID differs between versions, so match by ID prefix or name,
    /// falling back to whichever app is in front (the drop happened inside Logic).
    private func findLogic() -> NSRunningApplication? {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        if let byID = apps.first(where: { app in
            let id = app.bundleIdentifier ?? ""
            return logicBundleIDs.contains(id) || id.lowercased().hasPrefix("com.apple.logic")
        }) { return byID }
        if let byName = apps.first(where: { ($0.localizedName ?? "").lowercased().contains("logic") }) { return byName }
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier { return front }
        return nil
    }

    // MARK: - Accessibility helpers

    private func sleep(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    private func children(_ element: AXUIElement) -> [AXUIElement] {
        attribute(element, kAXChildrenAttribute) ?? []
    }

    private func title(_ element: AXUIElement) -> String {
        attribute(element, kAXTitleAttribute) ?? ""
    }

    private func role(_ element: AXUIElement) -> String {
        attribute(element, kAXRoleAttribute) ?? ""
    }

    /// Finds the "Selection as MIDI File…" item under File → Export.
    private func findExportMIDIItem(in app: AXUIElement) -> AXUIElement? {
        guard let menuBar: AXUIElement = attribute(app, kAXMenuBarAttribute) else { return nil }
        for barItem in children(menuBar) where title(barItem) == "File" {
            for menu in children(barItem) {
                for item in children(menu) where title(item).hasPrefix("Export") {
                    for submenu in children(item) {
                        for sub in children(submenu) {
                            let t = title(sub).lowercased()
                            if t.contains("selection") && t.contains("midi") { return sub }
                        }
                    }
                }
            }
        }
        return nil
    }

    private func waitForSavePanel(_ app: AXUIElement, timeout: Double) async -> AXUIElement? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let windows: [AXUIElement] = attribute(app, kAXWindowsAttribute) ?? []
            for window in windows {
                // Sheet attached to the main window, or a standalone dialog
                for child in children(window) where role(child) == (kAXSheetRole as String) {
                    if findSaveButton(in: child) != nil { return child }
                }
                if findSaveButton(in: window) != nil, findNameField(in: window) != nil { return window }
            }
            await sleep(0.1)
        }
        return nil
    }

    private func findSaveButton(in element: AXUIElement, depth: Int = 0) -> AXUIElement? {
        if depth > 8 { return nil }
        for child in children(element) {
            if role(child) == (kAXButtonRole as String), ["Save", "Export"].contains(title(child)) { return child }
            if let found = findSaveButton(in: child, depth: depth + 1) { return found }
        }
        return nil
    }

    private func findNameField(in element: AXUIElement, depth: Int = 0) -> AXUIElement? {
        if depth > 8 { return nil }
        for child in children(element) {
            if role(child) == (kAXTextFieldRole as String) {
                let identifier: String = attribute(child, "AXIdentifier") ?? ""
                if identifier == "saveAsNameTextField" || identifier.isEmpty { return child }
            }
            if let found = findNameField(in: child, depth: depth + 1) { return found }
        }
        return nil
    }

    // MARK: - Keyboard

    private func postKey(_ code: CGKeyCode, flags: CGEventFlags = []) {
        let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)
        let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    private func type(_ text: String) {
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

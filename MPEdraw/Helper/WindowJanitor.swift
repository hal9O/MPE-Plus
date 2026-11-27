//
//  WindowJanitor.swift
//  MPEdraw (helper)
//
//  Tidies up the Piano Roll windows the helper opens:
//  - closes a track's window after 10 minutes without its MPE+ window being open
//    (the plugin writes a "still visible" heartbeat while its editor is open)
//  - remembers where those windows are, so if Logic restores them with a saved project,
//    they're closed again when Logic next starts
//  - quits the helper when Logic quits (the plugin starts it again next time)
//

#if os(macOS)
import AppKit
import ApplicationServices

final class WindowJanitor {
    static let shared = WindowJanitor()

    static let idleLimit: TimeInterval = 10 * 60

    private let root = URL(fileURLWithPath: "/private/tmp/MPEdrawDrops/helper-v2", isDirectory: true)
    private var visibleDir: URL { root.appendingPathComponent("visible", isDirectory: true) }
    /// Kept outside /tmp so it survives a restart.
    private let framesFile: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MPEdraw", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("helper-windows.json")
    }()

    private struct Frame: Codable, Equatable { var x: Double; var y: Double; var w: Double; var h: Double; var track: String? = nil }
    private var timer: Timer?
    private var synthTimer: Timer?
    private var cleanupUntil = Date.distantPast   // after Logic starts: close restored copies of our windows
    private var readoptUntil = Date.distantPast   // after the helper restarts: re-adopt our still-open windows

    func start() {
        guard timer == nil else { return }
        try? FileManager.default.createDirectory(at: visibleDir, withIntermediateDirectories: true)
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // A synth swapped on a track: noticed within 1.5 s (reads the tracks' instrument slots only)
        synthTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard AXIsProcessTrusted(), let logic = LogicAX.findLogic() else { return }
                let app = AXUIElementCreateApplication(logic.processIdentifier)
                Task { @MainActor in
                    let t0 = CFAbsoluteTimeGetCurrent()
                    await SynthScanner.shared.refreshIfInstrumentChanged(app: app)
                    Perf.add("synth watch", ms: (CFAbsoluteTimeGetCurrent() - t0) * 1000)
                }
            }
        }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  Self.isLogic(app) else { return }
            exit(0)   // Logic quit: the helper goes too
        }
        center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  Self.isLogic(app) else { return }
            MainActor.assumeIsolated { self?.cleanupUntil = Date().addingTimeInterval(120) }
        }
        // Started while Logic is already open (e.g. after a rebuild): take our windows back under management.
        readoptUntil = Date().addingTimeInterval(20)
    }

    private static func isLogic(_ app: NSRunningApplication) -> Bool {
        let id = (app.bundleIdentifier ?? "").lowercased()
        return id.hasPrefix("com.apple.logic") || id == "com.apple.mobilelogic"
            || (app.localizedName ?? "").lowercased().contains("logic pro")
    }

    static func visibleFileName(_ track: String) -> String {
        (track.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "track") + ".txt"
    }

    /// Plug-in windows parked off-screen can only be the helper's (synth checks hide the window they open):
    /// any still there was left behind (e.g. by an older build). Bring it back on screen (so Logic doesn't
    /// remember an off-screen spot for that plug-in) and close it. Never while a synth check is running.
    private func closeHiddenPluginWindows(_ app: AXUIElement) {
        guard !LogicUILock.shared.isBusy else { return }
        let screens = NSScreen.screens.map(\.frame)
        guard let main = NSScreen.main?.visibleFrame ?? screens.first else { return }
        var closed = 0
        for w in LogicAX.elements(app, kAXWindowsAttribute) where (LogicAX.attribute(w, kAXSubroleAttribute) as String?) == "AXDialog" {
            // (x only: Accessibility and NSScreen count y differently; the helper hides windows past the right edge)
            guard let f = RegionWindows.frame(w), let rightEdge = screens.map(\.maxX).max(), f.minX >= rightEdge else { continue }
            // AX uses top-left screen coordinates: a spot near the top-left of the main screen
            var back = CGPoint(x: main.minX + 80, y: 120)
            if let v = AXValueCreate(.cgPoint, &back) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v) }
            SynthSettings.closeWindow(w)
            closed += 1
        }
        if closed > 0 { EventLog.log("closed \(closed) plug-in window(s) left off-screen by a synth check") }
    }

    private func tick() {
        let t0 = CFAbsoluteTimeGetCurrent()
        defer { Perf.add("janitor", ms: (CFAbsoluteTimeGetCurrent() - t0) * 1000) }
        guard AXIsProcessTrusted(), let logic = LogicAX.findLogic() else { return }
        let app = AXUIElementCreateApplication(logic.processIdentifier)
        closeHiddenPluginWindows(app)
        let pinned = PianoRollMirror.shared.pinnedWindows()
        // Testing aid: helper-v2/idle-seconds.txt overrides the 10-minute limit
        let override = (try? String(contentsOf: root.appendingPathComponent("idle-seconds.txt"), encoding: .utf8))
            .flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let idleLimit = override ?? Self.idleLimit

        // 1. Idle close
        for p in pinned {
            let file = visibleDir.appendingPathComponent(Self.visibleFileName(p.track))
            let lastSeen = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
            let since = max(lastSeen ?? p.since, p.since)
            if Date().timeIntervalSince(since) > idleLimit {
                EventLog.log("idle close: \(p.track) (MPE Draw not opened for \(Int(idleLimit)) s)")
                close(p.window)
                PianoRollMirror.shared.unpin(p.window)
            }
        }

        // 1b. Window cap: keep at most `maxWindows` helper windows; close the least recently used
        //     (never one whose MPE+ is open). It reopens when that MPE+ is opened again.
        let maxWindows = (try? String(contentsOf: root.appendingPathComponent("max-windows.txt"), encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 4
        var open = PianoRollMirror.shared.pinnedWindows().map { p -> (AXUIElement, String, Date) in
            let file = visibleDir.appendingPathComponent(Self.visibleFileName(p.track))
            let seen = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
            return (p.window, p.track, max(seen ?? p.since, p.since))
        }.sorted { $0.2 < $1.2 }                         // least recently used first
        while open.count > maxWindows, let oldest = open.first, Date().timeIntervalSince(oldest.2) > 4 {
            EventLog.log("cap close: \(oldest.1) (\(open.count) windows > max \(maxWindows))")
            close(oldest.0)
            PianoRollMirror.shared.unpin(oldest.0)
            open.removeFirst()
        }

        // 2. Remember where our windows are (Logic restores them with a saved project)
        let current = PianoRollMirror.shared.pinnedWindows().compactMap { p -> Frame? in
            guard var f = frame(of: p.window) else { return nil }
            f.track = p.track
            return f
        }
        if !current.isEmpty || (cleanupUntil < Date() && readoptUntil < Date()) {
            if let data = try? JSONEncoder().encode(current) { try? data.write(to: framesFile, options: .atomic) }
        }

        // 2b. Shortly after the helper restarts: re-adopt our windows (matched by position/size)
        if Date() < readoptUntil, let data = try? Data(contentsOf: framesFile),
           let saved = try? JSONDecoder().decode([Frame].self, from: data), !saved.isEmpty {
            for w in LogicAX.elements(app, kAXWindowsAttribute)
            where LogicAX.title(w).localizedCaseInsensitiveContains("Piano Roll") && !PianoRollMirror.shared.isPinned(w) {
                guard let f = frame(of: w), let match = saved.first(where: { abs($0.x - f.x) < 3 && abs($0.y - f.y) < 3
                        && abs($0.w - f.w) < 3 && abs($0.h - f.h) < 3 }), let track = match.track else { continue }
                PianoRollMirror.shared.assign(window: w, track: track)
                EventLog.log("re-adopted window for \(track) after helper restart")
            }
        }

        // 3. Shortly after Logic starts: close restored copies of our windows
        if Date() < cleanupUntil, let data = try? Data(contentsOf: framesFile),
           let saved = try? JSONDecoder().decode([Frame].self, from: data), !saved.isEmpty {
            for w in LogicAX.elements(app, kAXWindowsAttribute)
            where LogicAX.title(w).localizedCaseInsensitiveContains("Piano Roll") && !PianoRollMirror.shared.isPinned(w) {
                guard let f = frame(of: w), saved.contains(where: { abs($0.x - f.x) < 3 && abs($0.y - f.y) < 3
                                                                    && abs($0.w - f.w) < 3 && abs($0.h - f.h) < 3 }) else { continue }
                EventLog.log("closed a restored copy of a helper window (project reopened)")
                close(w)
            }
        }
    }

    /// Closes the Piano Roll window(s) the helper opened for a track (its plugin was removed).
    func closeWindows(forTrack track: String) {
        var closed = 0
        for p in PianoRollMirror.shared.pinnedWindows() where p.track == track {
            close(p.window)
            PianoRollMirror.shared.unpin(p.window)
            closed += 1
        }
        // The helper may have restarted since it opened the window: close separate Piano Roll
        // windows whose label shows this track.
        if closed == 0, let logic = LogicAX.findLogic() {
            let name = PianoRollMirror.displayName(track)
            let app = AXUIElementCreateApplication(logic.processIdentifier)
            for w in LogicAX.elements(app, kAXWindowsAttribute)
            where LogicAX.title(w).localizedCaseInsensitiveContains("Piano Roll") && !LogicAX.title(w).localizedCaseInsensitiveContains("Tracks")
                && RegionWindows.legendTrack(w)?.caseInsensitiveCompare(name) == .orderedSame {
                close(w)
                closed += 1
            }
        }
        EventLog.log("plugin removed: \(track) — closed \(closed) window(s)")
        let log = "\(Date()) closeroll \(track): closed \(closed)\n"
        if let h = try? FileHandle(forWritingTo: root.appendingPathComponent("log.txt")) {
            h.seekToEndOfFile(); h.write(log.data(using: .utf8)!); try? h.close()
        } else {
            try? log.write(to: root.appendingPathComponent("log.txt"), atomically: true, encoding: .utf8)
        }
        try? FileManager.default.removeItem(at: visibleDir.appendingPathComponent(Self.visibleFileName(track)))
    }

    private func frame(of window: AXUIElement) -> Frame? {
        guard let p: AXValue = LogicAX.attribute(window, kAXPositionAttribute),
              let s: AXValue = LogicAX.attribute(window, kAXSizeAttribute) else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p, .cgPoint, &point)
        AXValueGetValue(s, .cgSize, &size)
        return Frame(x: point.x, y: point.y, w: size.width, h: size.height)
    }

    private func close(_ window: AXUIElement) {
        if let button: AXUIElement = LogicAX.attribute(window, kAXCloseButtonAttribute) {
            AXUIElementPerformAction(button, kAXPressAction as CFString)
        }
    }
}
#endif

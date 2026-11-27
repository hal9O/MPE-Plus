//
//  RegionWindows.swift
//  MPEdraw (helper)
//
//  Opens a separate Piano Roll window in Logic for one track's regions, so an MPE+
//  instance can follow it while you edit other regions in the main editor.
//
//  Steps: select the track's regions in the Tracks area -> Window > Open Piano Roll ->
//  switch off the new window's Link so it stays on those regions.
//

#if os(macOS)
import AppKit
import ApplicationServices

struct OpenRollResult: Codable {
    var ok: Bool
    var track: String?
    var window: String?
    var message: String?
    var reason: String? = nil     // "noRegions": the track is fine but empty — the plugin waits for a region
}

final class RegionWindows {
    static let shared = RegionWindows()

    /// placement: "minimize" (to the Dock), "background" (behind Logic's main window) or "visible".
    /// `refresh`: the user asked to re-point the track's existing window (new regions). Without it, a track
    /// that already has its window is left alone: no clicks, no scrolling, no selection changes.
    func open(requestedTrack: String?, placement: String = "background", mpeID: String? = nil, refresh: Bool = false, outDir: URL) async {
        var scrollUndo: [() -> Void] = []       // put the Tracks area's scroll back when done
        await LogicUILock.shared.acquire("openroll")
        func finish(_ result: OpenRollResult) {
            scrollUndo.reversed().forEach { $0() }
            scrollUndo = []
            LogicUILock.shared.release()        // the synth check (if any) runs after this
            EventLog.log("openroll \(result.ok ? "OK" : "FAILED") track=\(result.track ?? "?") — \(result.message ?? "")")
            if let data = try? JSONEncoder().encode(result) {
                try? data.write(to: outDir.appendingPathComponent("openroll.json"), options: .atomic)
            }
        }
        guard AXIsProcessTrusted() else {
            finish(.init(ok: false, message: "The helper needs Accessibility permission."))
            return
        }
        guard let logic = LogicAX.findLogic() else {
            finish(.init(ok: false, message: "Logic Pro isn't running."))
            return
        }
        let app = AXUIElementCreateApplication(logic.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 1)
        let windows = LogicAX.elements(app, kAXWindowsAttribute)

        // 1. Which track? Tracks are identified as "number:name" (names aren't unique).
        //    Asked-for track, or the selected track (whose plugin was just opened).
        var target = requestedTrack?.trimmingCharacters(in: .whitespaces) ?? ""
        var lanes = LogicAX.trackLanes(app)
        // The session map knows this instance: follow its region (re-found if the track moved)
        if let mpeID, SessionMap.shared.entry(for: mpeID) != nil {
            if let mapped = SessionMap.shared.refind(id: mpeID, lanes: lanes) {
                if !target.isEmpty && target != mapped { EventLog.log("openroll: map says \(mapped), request said \(target) -> using the map") }
                target = mapped
            } else if let e = SessionMap.shared.entry(for: mpeID)?.entry, target.isEmpty {
                target = "\(e.track.number):\(e.track.name)"
            }
        }
        // Not in the map and no track given: a slot that was just inserted is a better guess than the selection
        if target.isEmpty, let mpeID, SessionMap.shared.entry(for: mpeID) == nil,
           let inserted = SessionMap.shared.recentInsertion() {
            EventLog.log("openroll: \(mpeID) is new and a slot was just inserted on \(inserted) -> using that")
            target = inserted
        }
        if target.isEmpty {
            if let header = LogicAX.trackHeaders(app).first(where: { (LogicAX.attribute($0, kAXSelectedAttribute) as Bool?) ?? false }),
               let key = Self.trackKey(LogicAX.desc(header)) {
                target = key
            }
        } else if !target.contains(":") {
            if let lane = lanes.first(where: { Self.trackKey(LogicAX.desc($0)).map(Self.displayName) == target }) {
                target = Self.trackKey(LogicAX.desc(lane)) ?? target
            }
        }
        guard !target.isEmpty else {
            finish(.init(ok: false, message: "Couldn't tell which track this is. Select the track in Logic and reopen MPE+."))
            return
        }
        let track = target

        // 2. The track's lane in the Tracks area, and its regions.
        guard var lane = lanes.first(where: { Self.trackKey(LogicAX.desc($0)) == track }) else {
            finish(.init(ok: false, track: track, message: "Couldn't find track \(Self.displayName(track)) in Logic's Tracks area."))
            return
        }
        // Already has its own window and no refresh asked for: done. (Nothing in Logic is touched.)
        if !refresh, PianoRollMirror.shared.pinnedWindows().contains(where: { $0.track == track }) {
            if let mpeID { SessionMap.shared.record(id: mpeID, track: track, regionName: nil, regionHelp: nil, certain: true) }
            finish(.init(ok: true, track: track, message: "already open"))
            await SynthScanner.shared.scan(track: track, app: app)
            return
        }
        // Logic doesn't list the regions of rows scrolled out of view: bring the track on screen first.
        // (Rows are reused by position, so find the lane again afterwards.)
        if let undo = await Self.reveal(lane, vertical: true) {
            scrollUndo.append(undo)
            lanes = LogicAX.trackLanes(app)
            if let again = lanes.first(where: { Self.trackKey(LogicAX.desc($0)) == track }) { lane = again }
            EventLog.log("openroll: scrolled \(track) into view")
        }
        // In time order: the first region is the one that gets clicked
        func visibleRegions() -> [AXUIElement] {
            LogicAX.elements(lane, kAXChildrenAttribute).filter { LogicAX.role($0) == "AXLayoutItem" }
                .sorted { (SessionMap.bar(LogicAX.attribute($0, kAXHelpAttribute), "starts at") ?? 0)
                        < (SessionMap.bar(LogicAX.attribute($1, kAXHelpAttribute), "starts at") ?? 0) }
        }
        var regions = visibleRegions()
        // Regions off screen left/right aren't listed either. The track's EARLIEST region must be on screen
        // (it gets clicked, then "All Following" adds the rest), so scroll to it when it isn't.
        let known = SessionMap.shared.knownRegions(track: track) ?? []
        let earliestKnown = known.compactMap { SessionMap.parseRegion($0)?.start }.min()
        let earliestShown = regions.first.flatMap { SessionMap.bar(LogicAX.attribute($0, kAXHelpAttribute), "starts at") }
        if regions.isEmpty || (earliestKnown != nil && earliestShown != nil && earliestKnown! < earliestShown!) {
            if let undo = await Self.scrollUntil(lane: lane, { () -> Bool in
                let now = visibleRegions()
                guard let first = now.first.flatMap({ SessionMap.bar(LogicAX.attribute($0, kAXHelpAttribute), "starts at") }) else { return false }
                return earliestKnown.map { first <= $0 } ?? true
            }) {
                scrollUndo.append(undo)
                regions = visibleRegions()
                EventLog.log("openroll: scrolled sideways to \(track)'s first region")
            }
        }
        guard !regions.isEmpty else {
            if let mpeID { SessionMap.shared.record(id: mpeID, track: track, regionName: nil, regionHelp: nil, certain: true) }
            finish(.init(ok: false, track: track, message: "Track “\(Self.displayName(track))” has no regions yet.", reason: "noRegions"))
            await SynthScanner.shared.scan(track: track, app: app)     // the synth badge works without a region
            return
        }
        // All the track's regions, including ones off screen (what the window will show once all are selected)
        var signature = SessionMap.regionSignature(regions)
        for r in known where !signature.contains(r) { signature.append(r) }
        signature.sort { (SessionMap.parseRegion($0)?.start ?? 0) < (SessionMap.parseRegion($1)?.start ?? 0) }
        // The first region must be on screen left-right too, or the click lands on something else
        if let undo = await Self.reveal(regions[0], vertical: false) {
            scrollUndo.append(undo)
            let start = SessionMap.bar(LogicAX.attribute(regions[0], kAXHelpAttribute), "starts at")
            let fresh = LogicAX.elements(lane, kAXChildrenAttribute).filter { LogicAX.role($0) == "AXLayoutItem" }
                .sorted { (SessionMap.bar(LogicAX.attribute($0, kAXHelpAttribute), "starts at") ?? 0)
                        < (SessionMap.bar(LogicAX.attribute($1, kAXHelpAttribute), "starts at") ?? 0) }
            if !fresh.isEmpty, SessionMap.bar(LogicAX.attribute(fresh[0], kAXHelpAttribute), "starts at") == start { regions = fresh }
        }

        // Already has its own window: nothing to do, unless the track's regions changed since it was set up
        // (a region added): then select them all again and re-point that same window (no new window).
        var refreshWindow: AXUIElement?
        if let pinned = PianoRollMirror.shared.pinnedWindows().first(where: { $0.track == track })?.window {
            EventLog.log("openroll: re-pointing \(track)'s window to its \(signature.count) region(s) (asked by the user)")
            refreshWindow = pinned
        }

        // 3. Select the track's region.
        // Logic's own "selected" flag on regions can't be trusted (setting it changes nothing real),
        // so a selection only counts when Logic's inspector shows this track and its header is highlighted.
        let wantedName = Self.displayName(track)
        // Evidence, best first: the inspector's "Track:" (if the inspector is shown), the main window's
        // Piano Roll label "on Track …" (if the editor is shown), else the track header + region highlight.
        var evidence = ""
        func confirmed() -> Bool {
            if let shown = Self.inspectorTrack(windows) {
                evidence = "inspector: \(shown)"
                return shown.caseInsensitiveCompare(wantedName) == .orderedSame
            }
            if let main = windows.first(where: { LogicAX.title($0).localizedCaseInsensitiveContains("Tracks") }),
               let shown = Self.legendTrack(main) {
                evidence = "main editor: \(shown)"
                return shown.caseInsensitiveCompare(wantedName) == .orderedSame
            }
            let header = LogicAX.trackHeaders(app).first { Self.trackKey(LogicAX.desc($0)) == track }
            let headerOn = header.map { (LogicAX.attribute($0, kAXSelectedAttribute) as Bool?) ?? false } ?? false
            let regionOn = (LogicAX.attribute(regions[0], kAXSelectedAttribute) as Bool?) ?? false
            // With the Mixer shown instead of the editor/inspector, Logic doesn't always move the header
            // highlight: our region selected and no region selected on any other track is just as clear.
            let othersOn = lanes.contains { other in
                !CFEqual(other, lane) && LogicAX.elements(other, kAXChildrenAttribute).contains {
                    LogicAX.role($0) == "AXLayoutItem" && ((LogicAX.attribute($0, kAXSelectedAttribute) as Bool?) ?? false)
                }
            }
            evidence = "highlight: track \(headerOn), region \(regionOn), other regions \(othersOn)"
            return regionOn && (headerOn || !othersOn)
        }
        var how = ""
        // A real click is the only thing that reliably selects exactly this region (and deselects all else).
        // If a plugin window covers the region, fall back to an accessibility press.
        let point = Self.clickPoint(regions[0])
        // Plugin windows (floating dialogs) covering that spot are slid aside for the click, then put back.
        let blockers: [(AXUIElement, CGRect)] = point.map { pt in
            LogicAX.elements(app, kAXWindowsAttribute).compactMap { w in
                guard (LogicAX.attribute(w, kAXSubroleAttribute) as String?) != "AXStandardWindow",
                      let f = Self.frame(w), f.contains(pt) else { return nil }
                return (w, f)
            }
        } ?? []
        var covered = point == nil
        if let point {
            for (w, f) in blockers {
                var moved = CGPoint(x: point.x + 40, y: f.origin.y)       // just right of the click spot
                if let v = AXValueCreate(.cgPoint, &moved) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v) }
            }
            if !blockers.isEmpty { try? await Task.sleep(nanoseconds: 120_000_000) }
            covered = LogicAX.elements(app, kAXWindowsAttribute).contains { w in
                (LogicAX.attribute(w, kAXSubroleAttribute) as String?) != "AXStandardWindow" && Self.frame(w)?.contains(point) == true
            }
            if !covered {
                logic.activate()
                // Right after a plug-in is inserted its window is the key window, and Logic spends the first
                // click on the Tracks area just making the main window key. Make it key first, and if the
                // selection still didn't take, click once more (well apart: not a double-click).
                if let main = windows.first(where: { LogicAX.title($0).localizedCaseInsensitiveContains("Tracks") }) {
                    AXUIElementSetAttributeValue(main, kAXMainAttribute as CFString, kCFBooleanTrue)
                    AXUIElementSetAttributeValue(main, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
                for attempt in 1...2 where how.isEmpty {
                    Self.click(at: point)
                    // Logic updates its selection a little after the click: check for up to ~0.9 s
                    for _ in 0..<6 {
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        if confirmed() { how = attempt == 1 ? "click" : "second click"; break }
                    }
                }
            }
            for (w, f) in blockers {
                var original = f.origin
                if let v = AXValueCreate(.cgPoint, &original) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v) }
            }
        }
        // Several regions: select them all, so the window shows the whole track
        var allNote = ""
        if !how.isEmpty, regions.count > 1 {
            allNote = await selectAllRegions(regions, app: app)
        }
        // Covered: don't guess (a press can't be verified) - the message asks to move the window aside.
        guard !how.isEmpty else {
            finish(.init(ok: false, track: track, message: covered
                ? "The region on “\(wantedName)” is hidden behind a plugin window. Move MPE+ aside and press Open this track's Piano Roll."
                : "Couldn't confirm the region on “\(wantedName)” was selected (\(evidence)), so no window was opened."))
            return
        }

        // 4. Window > Open Piano Roll (not when re-pointing the track's existing window)
        let before = LogicAX.elements(app, kAXWindowsAttribute)
        if refreshWindow == nil {
            guard let item = LogicAX.menuItem(app, ["Window", "Open Piano Roll"]) else {
                finish(.init(ok: false, track: track, message: "Couldn't find Window → Open Piano Roll in Logic's menus."))
                return
            }
            AXUIElementPerformAction(item, kAXPressAction as CFString)
        }

        // 5. Wait for the window. Logic may create one or reuse an existing Piano Roll window,
        //    so only accept a window whose label doesn't name a different track.
        func showsOtherTrack(_ w: AXUIElement) -> Bool {
            guard let shown = Self.legendTrack(w) else { return false }   // label unreadable ("One note selected"): accept
            return shown.caseInsensitiveCompare(wantedName) != .orderedSame
        }
        func usable(_ w: AXUIElement) -> Bool {
            LogicAX.title(w).localizedCaseInsensitiveContains("Piano Roll")
                && !PianoRollMirror.shared.isPinned(w) && !showsOtherTrack(w)
        }
        var newWindow: AXUIElement? = refreshWindow
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, newWindow == nil {
            try? await Task.sleep(nanoseconds: 120_000_000)
            let all = LogicAX.elements(app, kAXWindowsAttribute)      // front to back
            newWindow = all.first { w in !before.contains { CFEqual($0, w) } && usable(w) }
            if newWindow == nil, Date() > deadline.addingTimeInterval(-2.4),
               let focused: AXUIElement = LogicAX.attribute(app, kAXFocusedWindowAttribute), usable(focused) {
                newWindow = focused
            }
            // Last resort: any unassigned Piano Roll window already showing this track
            if newWindow == nil, Date() > deadline.addingTimeInterval(-1) {
                newWindow = all.first { w in usable(w) && Self.legendTrack(w)?.caseInsensitiveCompare(wantedName) == .orderedSame }
            }
        }
        guard let newWindow else {
            finish(.init(ok: false, track: track, message: "Logic didn't open a Piano Roll window."))
            return
        }

        // 6. Make it show the selected region, then lock it there.
        //    Logic may hand back a hidden older window that still shows another region, so: Link on
        //    (the window loads the current selection), wait, Link off (it stays on that region).
        var linkNote = "link button not found"
        let linkGroup = LogicAX.find(in: newWindow, maxDepth: 20, where: { LogicAX.role($0) == "AXGroup" && LogicAX.desc($0) == "Link" })
        if let link = linkGroup.flatMap({ g in LogicAX.elements(g, kAXChildrenAttribute).first { LogicAX.role($0) == "AXCheckBox" } }) {
            let value: Int = LogicAX.attribute(link, kAXValueAttribute) ?? 0
            if value == 0 {
                AXUIElementPerformAction(link, kAXPressAction as CFString)          // on: follow the selection
            }
            try? await Task.sleep(nanoseconds: 350_000_000)
            AXUIElementPerformAction(link, kAXPressAction as CFString)              // off: lock it
            try? await Task.sleep(nanoseconds: 100_000_000)
            let after: Int = LogicAX.attribute(link, kAXValueAttribute) ?? -1
            linkNote = "link \(value) -> on -> \(after)"
        }
        // Final check: if the window names a track, it must be ours
        if let shown = Self.legendTrack(newWindow), shown.caseInsensitiveCompare(wantedName) != .orderedSame {
            finish(.init(ok: false, track: track, message: "The Piano Roll window shows “\(shown)” instead of “\(wantedName)”. Try again."))
            return
        }

        // 7. Get it out of the way, and give the focus back to the plugin window(s)
        let windowsNow = LogicAX.elements(app, kAXWindowsAttribute)
        switch placement {
        case "minimize":
            AXUIElementSetAttributeValue(newWindow, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
        case "background":
            if let main = windowsNow.first(where: { LogicAX.title($0).localizedCaseInsensitiveContains("Tracks") }) {
                AXUIElementPerformAction(main, kAXRaiseAction as CFString)
            }
        default:
            break
        }
        if placement != "visible" {
            // Plugin windows are dialogs titled with the track name
            for w in windowsNow where (LogicAX.attribute(w, kAXSubroleAttribute) as String?) == "AXDialog" {
                AXUIElementPerformAction(w, kAXRaiseAction as CFString)
            }
        }

        PianoRollMirror.shared.assign(window: newWindow, track: track)
        if let mpeID {
            SessionMap.shared.record(id: mpeID, track: track, regionName: LogicAX.regionName(regions[0]),
                                     regionHelp: LogicAX.attribute(regions[0], kAXHelpAttribute), certain: true,
                                     windowRegions: signature)
        }
        defer { Task { @MainActor in await SynthScanner.shared.scan(track: track, app: app) } }
        finish(.init(ok: true, track: track, window: LogicAX.title(newWindow), message: "\(refreshWindow == nil ? "" : "REFRESHED, ")selected by \(how) [\(evidence)]\(allNote), \(linkNote), \(placement)"))
    }

    /// The first region is selected; add the track's other regions. Logic's menu command first
    /// (works for regions scrolled out of view), else shift-clicks on the ones on screen.
    private func selectAllRegions(_ regions: [AXUIElement], app: AXUIElement) async -> String {
        func selectedCount() -> Int { regions.filter { (LogicAX.attribute($0, kAXSelectedAttribute) as Bool?) ?? false }.count }
        if let item = LogicAX.menuItem(app, ["Edit", "Select", "All Following of Same Track"])
            ?? LogicAX.menuItem(app, ["Edit", "Select", "All Following"]) {
            let title = LogicAX.title(item)
            AXUIElementPerformAction(item, kAXPressAction as CFString)
            try? await Task.sleep(nanoseconds: 250_000_000)
            let n = selectedCount()
            if n == regions.count { return ", all \(n) regions (menu “\(title)”)" }
            EventLog.log("select all regions: menu “\(title)” selected \(n)/\(regions.count)")
        } else if let select = LogicAX.menuItem(app, ["Edit", "Select"]) {
            let titles = LogicAX.elements(select, kAXChildrenAttribute).flatMap { LogicAX.elements($0, kAXChildrenAttribute) }.map(LogicAX.title)
            EventLog.log("select all regions: no 'All Following' item. Edit ▸ Select has: \(titles.filter { !$0.isEmpty }.joined(separator: " | "))")
        }
        // Fallback: shift-click the others that are on screen and not covered
        for r in regions.dropFirst() {
            guard (LogicAX.attribute(r, kAXSelectedAttribute) as Bool?) != true, let p = Self.clickPoint(r) else { continue }
            let covered = LogicAX.elements(app, kAXWindowsAttribute).contains { w in
                (LogicAX.attribute(w, kAXSubroleAttribute) as String?) != "AXStandardWindow" && Self.frame(w)?.contains(p) == true
            }
            if covered { continue }
            Self.click(at: p, flags: .maskShift)
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        return ", \(selectedCount())/\(regions.count) regions (shift-click)"
    }

    /// Scrolls the Tracks area sideways from the project start, a page at a time, until `found` says yes.
    /// Returns how to scroll back (nil if nothing was found / nothing could scroll).
    static func scrollUntil(lane: AXUIElement, _ found: () -> Bool) async -> (() -> Void)? {
        var area: AXUIElement?
        var current = lane
        for _ in 0..<12 {
            guard let parent: AXUIElement = LogicAX.attribute(current, kAXParentAttribute) else { break }
            if LogicAX.role(parent) == "AXScrollArea" { area = parent; break }
            current = parent
        }
        guard let area, let view = frame(area),
              let bar: AXUIElement = LogicAX.attribute(area, kAXHorizontalScrollBarAttribute),
              let original: Double = LogicAX.attribute(bar, kAXValueAttribute),
              let sizeValue: AXValue = LogicAX.attribute(area, "AXContentSize") else { return nil }
        var content = CGSize.zero
        AXValueGetValue(sizeValue, .cgSize, &content)
        let scrollable = content.width - view.width
        guard scrollable > 1 else { return nil }
        let page = Double(view.width * 0.8 / scrollable)
        let undo = { () -> Void in AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: original)) }
        var value = 0.0
        while value <= 1.0 {
            AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: value))
            try? await Task.sleep(nanoseconds: 200_000_000)
            if found() { return undo }
            value += page
        }
        undo()
        return nil
    }

    /// Scrolls the scroll area holding `element` so it's on screen (vertically for a track lane,
    /// horizontally for a region). Returns how to scroll back, or nil if nothing had to move.
    static func reveal(_ element: AXUIElement, vertical: Bool) async -> (() -> Void)? {
        var area: AXUIElement?
        var current = element
        for _ in 0..<12 {
            guard let parent: AXUIElement = LogicAX.attribute(current, kAXParentAttribute) else { break }
            if LogicAX.role(parent) == "AXScrollArea" { area = parent; break }
            current = parent
        }
        guard let area, let view = frame(area), let target = frame(element),
              let bar: AXUIElement = LogicAX.attribute(area, vertical ? kAXVerticalScrollBarAttribute : kAXHorizontalScrollBarAttribute),
              let value: Double = LogicAX.attribute(bar, kAXValueAttribute),
              let sizeValue: AXValue = LogicAX.attribute(area, "AXContentSize") else { return nil }
        var content = CGSize.zero
        AXValueGetValue(sizeValue, .cgSize, &content)
        let viewStart = vertical ? view.minY : view.minX
        let viewLength = vertical ? view.height : view.width
        let contentLength = vertical ? content.height : content.width
        let targetStart = vertical ? target.minY : target.minX
        let targetLength = min(vertical ? target.height : target.width, viewLength)
        let scrollable = contentLength - viewLength
        guard scrollable > 1 else { return nil }
        if targetStart >= viewStart, targetStart + min(targetLength, 60) <= viewStart + viewLength { return nil }   // on screen
        let offset = value * scrollable
        let contentPosition = targetStart - viewStart + offset
        let newOffset = max(0, min(scrollable, contentPosition - viewLength * 0.2))
        AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: Double(newOffset / scrollable)))
        try? await Task.sleep(nanoseconds: 250_000_000)
        return { AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: value)) }
    }

    /// The track name in Logic's inspector ("Track:" followed by the name).
    static func inspectorTrack(_ windows: [AXUIElement]) -> String? {
        for w in windows {
            guard let inspector = LogicAX.find(in: w, maxDepth: 6, where: { LogicAX.desc($0) == "Inspector" }) else { continue }
            let texts = LogicAX.findAll(in: inspector, maxDepth: 6) { LogicAX.role($0) == "AXStaticText" }
                .map { (LogicAX.attribute($0, kAXValueAttribute) as String?) ?? "" }
            if let i = texts.firstIndex(of: "Track:"), i + 1 < texts.count { return texts[i + 1] }
        }
        return nil
    }

    static func frame(_ element: AXUIElement) -> CGRect? {
        guard let p: AXValue = LogicAX.attribute(element, kAXPositionAttribute),
              let s: AXValue = LogicAX.attribute(element, kAXSizeAttribute) else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p, .cgPoint, &point)
        AXValueGetValue(s, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    /// A spot inside the region (left part, vertically centred), in screen coordinates.
    static func clickPoint(_ region: AXUIElement) -> CGPoint? {
        guard let p: AXValue = LogicAX.attribute(region, kAXPositionAttribute),
              let s: AXValue = LogicAX.attribute(region, kAXSizeAttribute) else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p, .cgPoint, &point)
        AXValueGetValue(s, .cgSize, &size)
        guard size.width > 4, size.height > 4 else { return nil }
        return CGPoint(x: point.x + min(24, size.width / 3), y: point.y + size.height / 2)
    }

    /// Left click at a screen point, then restore the mouse position.
    static func click(at point: CGPoint, flags: CGEventFlags = []) {
        let original = CGEvent(source: nil)?.location ?? point
        let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)
        let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
        CGWarpMouseCursorPosition(original)
    }

    /// The track named in a Piano Roll window's label ("on Track inst 1"), if it's showing one.
    static func legendTrack(_ window: AXUIElement) -> String? {
        guard let legend = LogicAX.find(in: window, maxDepth: 20, where: { LogicAX.desc($0) == "Piano Roll legend" }) else { return nil }
        let texts = LogicAX.elements(legend, kAXChildrenAttribute).map { LogicAX.desc($0) }
        guard let t = texts.first(where: { $0.hasPrefix("on Track ") }) else { return nil }
        return String(t.dropFirst("on Track ".count))
    }

    /// "Track 2 “inst 1”" -> "2:inst 1"
    static func trackKey(_ description: String) -> String? {
        guard description.hasPrefix("Track "),
              let open = description.firstIndex(where: { $0 == "“" || $0 == "\"" }),
              let close = description.lastIndex(where: { $0 == "”" || $0 == "\"" }), open < close else { return nil }
        let number = description[description.index(description.startIndex, offsetBy: 6)..<open].trimmingCharacters(in: .whitespaces)
        let name = String(description[description.index(after: open)..<close])
        return "\(number):\(name)"
    }

    /// "2:inst 1" -> "inst 1"
    static func displayName(_ key: String) -> String {
        guard let colon = key.firstIndex(of: ":") else { return key }
        return String(key[key.index(after: colon)...])
    }
}
#endif

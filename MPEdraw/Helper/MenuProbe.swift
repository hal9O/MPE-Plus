//
//  MenuProbe.swift
//  MPEdraw (helper)
//
//  Research aid for printing: lists the MPE+ slot's menu on a track (where "Record MIDI to Track Here"
//  lives) and Logic's Transport / Navigate / Record menus, into exports/menuprobe.txt. Request: menuprobe-*.
//

#if os(macOS)
import AppKit
import ApplicationServices

enum MenuProbe {
    static func run(track: String) async {
        guard let logic = LogicAX.findLogic() else { return }
        let app = AXUIElementCreateApplication(logic.processIdentifier)
        await LogicUILock.shared.acquire("menu probe")
        defer { LogicUILock.shared.release() }
        var out = "Menu probe \(Date())\n\n"

        // 1. The MPE+ slot's menu on the track's channel strip ("Record MIDI to Track Here": click-hold)
        if let strip = SessionMap.shared.stripElement(forTrack: track, app: app),
           let slot = LogicAX.elements(strip, kAXChildrenAttribute).first(where: { (LogicAX.desc($0).hasPrefix("MPE+") || LogicAX.desc($0).contains("MPE Draw")) }) {
            out += "MPE+ slot on \(track): \(info(slot))\n"
            for child in LogicAX.elements(slot, kAXChildrenAttribute) { out += "  child: \(info(child))\n" }
            let list = LogicAX.elements(slot, kAXChildrenAttribute).first { LogicAX.desc($0) == "list" }
            // a) the slot's own "show menu" action  b) the list button's show-menu  c) a real click-hold on the slot
            var attempts: [(String, () async -> Void)] = [
                ("slot AXShowMenu", { AXUIElementPerformAction(slot, kAXShowMenuAction as CFString) }),
            ]
            if let list { attempts.append(("list AXShowMenu", { AXUIElementPerformAction(list, kAXShowMenuAction as CFString) })) }
            if let f = RegionWindows.frame(slot) {
                // the name part of the slot (left of the list button), held like a user would
                let point = CGPoint(x: f.minX + f.width * 0.35, y: f.midY)
                attempts.append(("click-hold on the slot name", { await holdClick(at: point, seconds: 0.7, app: app, near: slot) }))
            }
            for (name, act) in attempts {
                let before = Set(LogicAX.elements(app, kAXWindowsAttribute).map { CFHash($0) })
                await act()
                var items: [AXUIElement] = []
                var newWindows: [AXUIElement] = []
                for _ in 0..<15 {
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    items = openMenuItems(app: app, near: slot)
                    newWindows = LogicAX.elements(app, kAXWindowsAttribute).filter { !before.contains(CFHash($0)) }
                    if !items.isEmpty || !newWindows.isEmpty { break }
                }
                if !heldMenu.isEmpty { out += "\n[\(name)] menu read while held:\n" + heldMenu; heldMenu = ""; break }
                out += "\n[\(name)] menu items: \(items.count), new windows: \(newWindows.count)\n"
                for item in items { out += describe(item, depth: 1) }
                for w in newWindows { out += "  new window: \(info(w))\n" + tree(w, depth: 2, maxDepth: 5) }
                if let first = items.first, let menu: AXUIElement = LogicAX.attribute(first, kAXParentAttribute) {
                    AXUIElementPerformAction(menu, kAXCancelAction as CFString)
                }
                for w in newWindows { AXUIElementPerformAction(w, kAXCancelAction as CFString) }
                try? await Task.sleep(nanoseconds: 300_000_000)
                if !items.isEmpty { break }
            }
        } else {
            out += "No MPE+ slot found on \(track)'s strip (Mixer or inspector must show it).\n"
        }

        // Control bar: transport buttons, cycle, locators, position displays
        if let main = LogicAX.tracksWindow(app) {
            let pattern = #"(?i)record|stop|play|cycle|locator|position|count|metronome|tempo|rewind|forward|punch|lcd|bar|beat"#
            let hits = LogicAX.findAll(in: main, maxDepth: 8) { e in
                let r = LogicAX.role(e)
                guard ["AXButton", "AXCheckBox", "AXSlider", "AXStaticText", "AXTextField", "AXValueIndicator", "AXIncrementor", "AXGroup", "AXRadioButton"].contains(r) else { return false }
                let text = [LogicAX.desc(e), LogicAX.title(e), (LogicAX.attribute(e, kAXHelpAttribute) as String?) ?? ""].joined(separator: " ")
                return text.range(of: pattern, options: .regularExpression) != nil
            }
            out += "\nControl bar / transport (\(hits.count)):\n"
            for e in hits.prefix(80) { out += "  \(info(e))\n" }
        }

        // 2. Logic's menu bar menus we'd drive
        if let bar: AXUIElement = LogicAX.attribute(app, kAXMenuBarAttribute) {
            for top in LogicAX.elements(bar, kAXChildrenAttribute) where ["Transport", "Navigate", "Record", "Edit"].contains(LogicAX.title(top)) {
                out += "\nMenu bar ▸ \(LogicAX.title(top)):\n"
                for menu in LogicAX.elements(top, kAXChildrenAttribute) {
                    for item in LogicAX.elements(menu, kAXChildrenAttribute) { out += describe(item, depth: 1, maxDepth: 2) }
                }
            }
        }
        try? out.write(toFile: "/private/tmp/MPEdrawDrops/exports/menuprobe.txt", atomically: true, encoding: .utf8)
        EventLog.log("menu probe written (\(track))")
    }

    private static func info(_ e: AXUIElement) -> String {
        var names: CFArray?
        AXUIElementCopyActionNames(e, &names)
        let actions = (names as? [String] ?? []).joined(separator: ",")
        let value: String = {
            if let v: String = LogicAX.attribute(e, kAXValueAttribute) { return v }
            if let n: NSNumber = LogicAX.attribute(e, kAXValueAttribute) { return n.stringValue }
            return ""
        }()
        let help: String = (LogicAX.attribute(e, kAXHelpAttribute) as String?) ?? ""
        let vd: String = (LogicAX.attribute(e, "AXValueDescription") as String?) ?? ""
        return "\(LogicAX.role(e)) desc“\(LogicAX.desc(e))” title“\(LogicAX.title(e))” value“\(value)”\(vd.isEmpty ? "" : " vd“\(vd)”") help“\(help.prefix(80))” actions[\(actions)]"
    }

    private static func tree(_ e: AXUIElement, depth: Int, maxDepth: Int) -> String {
        guard depth <= maxDepth else { return "" }
        var out = ""
        for c in LogicAX.elements(e, kAXChildrenAttribute) {
            out += String(repeating: "  ", count: depth) + info(c) + "\n" + tree(c, depth: depth + 1, maxDepth: maxDepth)
        }
        return out
    }

    /// Menu items of whatever menu is open (app-level menus, or the focused one).
    private static func openMenuItems(app: AXUIElement, near: AXUIElement) -> [AXUIElement] {
        var menus = LogicAX.findAll(in: near, maxDepth: 3) { LogicAX.role($0) == "AXMenu" }
        if menus.isEmpty { menus = LogicAX.elements(app, kAXChildrenAttribute).filter { LogicAX.role($0) == "AXMenu" } }
        if menus.isEmpty, var current: AXUIElement = LogicAX.attribute(app, kAXFocusedUIElementAttribute) {
            for _ in 0..<5 {
                if LogicAX.role(current) == "AXMenu" { menus = [current]; break }
                guard let parent: AXUIElement = LogicAX.attribute(current, kAXParentAttribute) else { break }
                current = parent
            }
        }
        return menus.flatMap { LogicAX.elements($0, kAXChildrenAttribute) }.filter { LogicAX.role($0) == "AXMenuItem" }
    }

    /// What the click-hold menu showed, read while the mouse was still down.
    private static var heldMenu = ""

    /// Mouse down and hold until a menu opens (read it, then close it through Accessibility so releasing the
    /// mouse picks nothing), then mouse up: a user's click-hold, without choosing anything.
    private static func holdClick(at point: CGPoint, seconds: Double, app: AXUIElement, near: AXUIElement) async {
        heldMenu = ""
        let original = CGEvent(source: nil)?.location ?? point
        CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        let start = Date()
        while Date().timeIntervalSince(start) < seconds + 1.0 {
            try? await Task.sleep(nanoseconds: 60_000_000)
            let items = openMenuItems(app: app, near: near)
            if !items.isEmpty {
                heldMenu = items.map { describe($0, depth: 1) }.joined()
                if let menu: AXUIElement = LogicAX.attribute(items[0], kAXParentAttribute) {
                    AXUIElementPerformAction(menu, kAXCancelAction as CFString)
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
                break
            }
        }
        CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        CGWarpMouseCursorPosition(original)
    }

    private static func describe(_ item: AXUIElement, depth: Int, maxDepth: Int = 3) -> String {
        let title = LogicAX.title(item)
        let mark: String = (LogicAX.attribute(item, "AXMenuItemMarkChar") as String?) ?? ""
        let enabled: Bool = LogicAX.attribute(item, kAXEnabledAttribute) ?? true
        let key: String = (LogicAX.attribute(item, "AXMenuItemCmdChar") as String?) ?? ""
        var line = String(repeating: "  ", count: depth) + (title.isEmpty ? "—" : title)
        if !mark.isEmpty { line += "  [\(mark)]" }
        if !key.isEmpty { line += "  (key \(key))" }
        if !enabled { line += "  (disabled)" }
        var out = line + "\n"
        if depth < maxDepth {
            for sub in LogicAX.elements(item, kAXChildrenAttribute) where LogicAX.role(sub) == "AXMenu" {
                for child in LogicAX.elements(sub, kAXChildrenAttribute) { out += describe(child, depth: depth + 1, maxDepth: maxDepth) }
            }
        }
        return out
    }
}
#endif

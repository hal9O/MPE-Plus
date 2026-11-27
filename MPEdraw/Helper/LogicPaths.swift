//
//  LogicPaths.swift
//  MPEdraw (helper)
//
//  Direct routes to the parts of Logic the helper reads, so lookups never walk into track lanes or
//  Piano Roll windows (hundreds of notes = hundreds of slow round-trips to Logic):
//    track headers   Tracks window ▸ group "Tracks header" ▸ AXLayoutItem "Track 3 “inst 1”"
//    track lanes     Tracks window ▸ AXLayoutArea "Track 3 “inst 1”"
//    channel strips  AXLayoutArea "Mixer" (inspector and Mixer) ▸ AXLayoutItem
//

#if os(macOS)
import ApplicationServices

extension LogicAX {
    static func tracksWindow(_ app: AXUIElement) -> AXUIElement? {
        elements(app, kAXWindowsAttribute).first { title($0).localizedCaseInsensitiveContains("Tracks") }
    }

    /// The Tracks window's groups "Tracks header" (track headers) and "Tracks contents" (lanes),
    /// found once and kept while valid.
    private static var groups: [String: AXUIElement] = [:]

    static func tracksGroup(_ name: String, _ app: AXUIElement) -> AXUIElement? {
        if let g = groups[name], isValid(g) { return g }
        guard let main = tracksWindow(app), let g = find(in: main, maxDepth: 14, where: { desc($0) == name }) else { return nil }
        groups[name] = g
        return g
    }

    static func trackHeaders(_ app: AXUIElement) -> [AXUIElement] {
        guard let group = tracksGroup("Tracks header", app) else { return [] }
        return elements(group, kAXChildrenAttribute).filter { role($0) == "AXLayoutItem" && RegionWindows.trackKey(desc($0)) != nil }
    }

    static func trackLanes(_ app: AXUIElement) -> [AXUIElement] {
        if let group = tracksGroup("Tracks contents", app) {
            let lanes = elements(group, kAXChildrenAttribute).filter { role($0) == "AXLayoutArea" && RegionWindows.trackKey(desc($0)) != nil }
            if !lanes.isEmpty { return lanes }
        }
        guard let main = tracksWindow(app) else { return [] }
        return findAll(in: main, maxDepth: 30) { role($0) == "AXLayoutArea" && RegionWindows.trackKey(desc($0)) != nil }
    }

    /// Channel strips in a window (the inspector's and the Mixer's), without entering any other area.
    static func channelStrips(in window: AXUIElement) -> [AXUIElement] {
        findAll(in: window, maxDepth: 14) { role($0) == "AXLayoutArea" && desc($0) == "Mixer" }
            .flatMap { elements($0, kAXChildrenAttribute).filter { role($0) == "AXLayoutItem" } }
    }

    /// A region's name without Logic's state suffixes ("inst 1, muted" -> "inst 1").
    static func regionName(_ region: AXUIElement) -> String {
        var name = desc(region)
        for suffix in [", muted", ", locked", ", looped", ", soloed"] where name.hasSuffix(suffix) { name.removeLast(suffix.count) }
        return name
    }
}
#endif

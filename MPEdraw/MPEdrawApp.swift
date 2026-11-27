//
//  MPEdrawApp.swift
//  MPEdraw
//
//  Two jobs:
//  - Normal launch (from Xcode / Finder): the test window for the plugin.
//  - Launched by the plugin with --helper: runs invisibly in the background
//    (no window, no Dock icon) and exports dragged regions from Logic.
//

import SwiftUI
#if os(macOS)
import AppKit
#endif

enum HelperMode {
    static let isHelper = CommandLine.arguments.contains("--helper")
}

#if os(macOS)
final class HelperAppDelegate: NSObject, NSApplicationDelegate {
    private static var termSource: DispatchSourceSignal?
    func applicationWillFinishLaunching(_ notification: Notification) {
        if HelperMode.isHelper { NSApp.setActivationPolicy(.accessory) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // How long since a plugin asked for the helper
        let asked = (try? String(contentsOfFile: "/private/tmp/MPEdrawDrops/helper-v2/launch-requested.txt", encoding: .utf8))
            .flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let since = asked.map { Date().timeIntervalSince1970 - $0 }
        EventLog.log("helper started (\(HelperMode.isHelper ? "background helper" : "app from Xcode"))\(since.map { $0 < 60 ? String(format: ", %.1f s after a plugin asked", $0) : "" } ?? "")")
        ExportHelper.shared.start()
        PianoRollMirror.shared.start()
        WindowJanitor.shared.start()
        // Hardware synths left widened by a helper that didn't quit properly: their bend range is set back first
        SynthProfiles.shared.restoreBend()
        // pkill / logout (SIGTERM): set synths back before going
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler {
            SynthProfiles.shared.restoreBend()
            exit(0)
        }
        term.resume()
        Self.termSource = term
        SessionMap.shared.start()
        RenderEngine.shared.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        SynthProfiles.shared.restoreBend()      // never leave a synth's bend range changed
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
#endif

@main
struct MPEdrawApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(HelperAppDelegate.self) private var appDelegate
    #endif

    // The test host loads the plugin; not needed (or wanted) in helper mode.
    private let hostModel: AudioUnitHostModel? = HelperMode.isHelper ? nil : AudioUnitHostModel()

    var body: some Scene {
        WindowGroup {
            if let hostModel {
                ContentView(hostModel: hostModel)
            }
        }
        #if os(macOS)
        .defaultLaunchBehavior(HelperMode.isHelper ? .suppressed : .presented)
        #endif
    }
}

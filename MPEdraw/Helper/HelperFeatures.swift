//
//  HelperFeatures.swift
//  MPEdraw (helper)
//
//  Switches for experimental helper features. Set to false and rebuild to turn them off.
//

enum HelperFeatures {
    /// Identify the instrument on the track and load a private copy to read its MPE / bend-range capabilities.
    static let synthScan = true
    /// When a synth is first seen: load a private copy (default sound) and test whether each MIDI channel gets its
    /// own bend (two notes, one bent). Off: the synth's MPE flag, settings and hand-checked notes only.
    static let mpeTest = true
    /// Read (and, when the user clicks Fix, set) MIDI Mono Mode + Mono Mode Bend Range on Logic's own instruments.
    static let synthSettings = true
    /// Fix: change the synth's settings (MIDI Mono Mode, bend range, MPE switch) from MPE+. Off for now:
    /// MPE+ only reads and shows them. To come back later as the "invisible twin" (see STUDIO_NOTES).
    static let synthFix = false
    /// Open the synth's window (hidden) to read its settings. Off (Hal): the helper never opens a plug-in
    /// window by itself. Settings are still read from windows the user opens, and from the synth's parameter
    /// list (scan of a private copy, no window).
    static let synthOpensWindows = false
    /// Renders for synths without MPE (MPE+'s "One channel" output): plans passes, renders clashing notes with
    /// a private twin of the synth, publishes them for MPE+ Audio. Off: everything plays live on one channel.
    static let renders = true
    /// "Capture patch" in MPE+ Audio: opens the synth's window (only on that click), saves its settings, closes it.
    static let patchCapture = true
    /// Synths without pitch bend: move a tuning control along each note's curve (one note per copy) before
    /// falling back to varispeed. Off: varispeed only.
    static let tuneMethod = true
    /// Capture the patch again when the user closes a captured synth's window (it opens off-screen for a moment).
    static let autoRecapture = true
    /// Hardware synths: the helper streams the synth's inputs to MPE+ Audio (External Instrument only sends MIDI).
    /// Off: External Instrument's own Audio Input brings the synth in, MPE+ Audio only adds the renders.
    static let liveInput = true
}

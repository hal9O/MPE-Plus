//
//  Features.swift
//  MPEdrawExtension
//
//  Switches for experimental features. Set to false and rebuild to go back to the version without them.
//  (The helper app has its own switch: MPEdraw/Helper/HelperFeatures.swift)
//

enum Features {
    /// Send the MPE bend-range setup (MCM + RPN 0) to the synth so its range follows "Bend range".
    static let sendBendRangeToSynth = true

    /// Show what the helper found out about the track's instrument (MPE support, max bend range).
    static let synthScan = true
    /// The Fix button (MPE+ changing the synth's settings). Off for now: the badge only shows whether the
    /// synth is MPE-compatible and its bend range. To come back later as the "invisible twin".
    static let synthFix = false
    /// Notes on MIDI channels 2-16 are treated as already-MPE (a printed take) and passed through untouched.
    /// Off: everything is bent as if it came in on channel 1.
    static let passThroughPrintedMPE = true
    /// Hardware synths: MPE+ Audio plays the synth's live sound, streamed by the helper from the interface
    /// (External Instrument only sends MIDI). Off: only the renders are added (External Instrument brings the synth in).
    static let liveInput = true
    /// The big pop-down while a hardware synth is recorded (off: only the ring in the toolbar).
    static let recordingPopDown = false
}

<p align="center"><img src="docs/images/icon.png" width="128" alt="MPE+ icon"></p>

# MPE+ (MPE Plus)



https://github.com/user-attachments/assets/9b9625a2-6896-49f5-a80c-4b65cff2629b



Draw per-note pitch bends, vibrato, slide, pressure and synth controls on the notes of a Logic Pro track, and hear
them on **any** synth: MPE synths, ordinary one-channel synths, and hardware synths.

![MPE+ in Logic Pro: a chord on a Prophet-5/10 Module, each note with its own pitch curve](docs/images/editor.png)

> **Experimental.** Logic Pro on macOS only. Built and tested on one studio setup. Expect rough edges.
> Issues and pull requests are welcome; support is on a best-effort basis.

## What it is

Three pieces, built from one Xcode project (still called `MPEdraw` inside: file, target and bundle names):

| Piece | What it does |
|---|---|
| **MPE+** (AUv3 MIDI FX, `aumi`) | Shows the track's notes, lets you draw curves on each note, and plays them: one MIDI channel per note (MPE), or one channel for synths without MPE. |
| **MPE+ Audio** (AUv3 audio FX, `aufx`) | Goes after the instrument. Plays back the notes the helper rendered or recorded, in place, in time with Logic. |
| **MPE+ Helper** (`MPEdraw.app --helper`) | A background helper (no window, outside the sandbox). Follows Logic's Piano Roll, keeps a session map of which plug-in is on which track, and runs the **rendering engine**. |

### Lanes you can draw

- **Pitch** (in the roll), **Vibrato** (an "organic", string-player-style vibrato; its depth over time), **Slide** (CC74) and **Pressure**.
- **Synth controls:** Cutoff, Resonance, Env amount, Attack, Decay, Sustain, Release, Mod wheel, Expression, Pan. Each one sends a CC whose number you can change.
- **Advanced:** CC A–D, any CC number.

Synth controls, Advanced CCs and Pan are for plug-in synths only. They're switched off on hardware synths, where
moving the synth's panel per note can't work reliably.

## What you export is the real synth

**No processing.** With a hardware synth, every note you hear in an export is the **raw analog signal from the
synth's outputs**, recorded through your interface, with its own pitch bend doing the bending. Nothing is resampled,
time-stretched, pitch-shifted or run through effects. With a plug-in synth, the notes are rendered by the synth itself,
playing its own patch.

What to know before you bounce:

- **Wait for the real recordings.** Right after an edit, a hardware synth's new notes play from quick previews (made
  from samples of its sound) while the real notes record in the background. Bounce once MPE+ Audio shows that
  everything is recorded.
- **Two exceptions** process the audio, and only on the notes that use them:
  - a note that bends further than the synth's own pitch bend can go is varispeeded;
  - a per-note **Pan** line on a plug-in synth is applied as left/right gain (Pan isn't available on hardware).

<p align="center"><img src="docs/images/audio.png" width="720" alt="MPE+ Audio on a Prophet-5/10 Module track: 2 notes recorded from the synth, 1 playing live"></p>

## The interesting part: polyphonic bends on synths without MPE

Most synths have **one pitch bend for all their notes**. With a chord whose notes bend differently, that can't work, so
MPE+ splits the notes:

1. **Plan.** The helper works out which notes can share the synth's single channel (same bend, slide, pressure and
   controls while they overlap). Those play live. The others are grouped into passes and clusters.
2. **Render.** For a **software synth**, the helper loads a *private copy* of it (out of process, with the track's
   patch captured from Logic) and renders the clashing notes offline, with their own curves. Notes that bend further
   than the synth can are rendered flat and bent by varispeed, or by moving the synth's tuning control.
3. **Record.** For a **hardware synth** (through Logic's External Instrument), the helper plays the notes to the synth
   over MIDI and records them from the audio interface. It first samples the synth's sound to make instant previews,
   then replaces them with real recordings at a quiet moment or at the loop point.
4. **Play back.** MPE+ holds those notes back from the synth, and MPE+ Audio plays the rendered audio in their
   place.

On the way it also:

- measures each synth's real bend range by ear;
- tests whether a synth really does MPE (two notes on two channels, bend one, listen to the other);
- follows a hardware synth's patch over SysEx and notices knob changes live;
- puts each track's own patch back into a shared hardware synth.

See **[docs/RENDERING.md](docs/RENDERING.md)** for how it works and where the code lives.

## Requirements

- macOS 26 or later, Xcode 26 or later.
- Logic Pro.
- **Accessibility** permission for MPE+ Helper (MPEdraw.app) (System Settings ▸ Privacy & Security ▸ Accessibility). The helper
  reads Logic's windows through Accessibility, because Logic has no API for its Piano Roll or channel strips.
- Hardware synths: **Microphone** permission for MPE+ Helper (the helper records the synth from your interface). The
  Sequential Prophet-5 / Prophet-10 (rev4) is built in. For other synths, use **Learn synth** in MPE+ Audio.

## Building

1. Open `MPEdraw.xcodeproj`.
2. For both targets (MPEdraw and MPEdrawExtension), set **Signing & Capabilities ▸ Team** to your own team, or use
   "Sign to Run Locally". You may want to change the bundle identifiers (`com.hal.…`) to your own.
3. Build and run the **MPEdraw** scheme once so macOS registers the Audio Units, then quit it.
4. In Logic: put **hal: MPE+** in a MIDI FX slot of an instrument track. For one-channel or hardware synths, also
   put **hal: MPE+ Audio** in an Audio FX slot after the instrument.
5. When MPE+ asks, allow Accessibility for MPE+ Helper.

Rebuilding while Logic is open: save and quit Logic first if the plug-in changed. If only the helper changed,
`pkill -f "MPEdraw --helper"` is enough; the plug-in starts the helper again.

## Layout

```
MPEdraw/                 the app: test window, and the helper (MPEdraw/Helper)
  Helper/                RenderEngine, HardwarePlayer, HardwarePreview, SynthProfiles, SynthScanner,
                         SessionMap, PianoRollMirror, PatchCapture, …
MPEdrawExtension/        both Audio Units
  DSP/                   MPEdrawKernel.mm (MIDI engine), MPEdrawAudioKernel.mm (playback of renders)
  Model/                 curves, the plug-in's state, the bridge to the helper
  UI/, AudioPlugin/      SwiftUI interfaces of MPE+ and MPE+ Audio
docs/RENDERING.md        how the rendering engine works
```

Experimental features have switches in `MPEdrawExtension/Features.swift` and `MPEdraw/Helper/HelperFeatures.swift`.

The plug-ins and the helper talk through files in `/private/tmp/MPEdrawDrops/`. The helper writes a log there
(`events.log`), which is the first place to look when something goes wrong.

## Known limits

- **Logic only.** Everything that follows Logic's interface uses Accessibility and can break with a Logic update.
- **Logic's own instruments** (Alchemy, ES2, Polymax…) can't be loaded by the helper, so they can't be rendered. Use
  their MIDI Mono Mode (MPE) where they have one.
- **Sample players** (Kontakt, Musio…) load their whole library again in the private copy. That needs memory, and they
  must be signed in or authorised.
- **CCs in MPE mode** are only per note if the synth reads that CC per channel.

## Licence

GNU General Public License v3.0. See [LICENSE](LICENSE).

Logic Pro is a trademark of Apple Inc. Prophet is a trademark of Sequential LLC. Other product names belong to their
owners. They're mentioned only to describe compatibility. This project isn't affiliated with or endorsed by any of them.

# The rendering engine

How MPE+ plays notes that bend differently at the same time on synths that only have **one** pitch bend for all
their notes: ordinary plug-in synths and hardware synths. Most of the code is in `MPEdraw/Helper/`.

## 1. The job (MPE+ → helper)

In one-channel mode, MPE+ writes a **job** for its track to `/private/tmp/MPEdrawDrops/helper-v2/jobs/<id>.json`
0.3 s after the last edit. The job holds:

- each note: pitch, start, length, velocity, every lane already shaped and scaled (`lanes`), and vibrato settings;
- the tempo, MIDI channel and bend range;
- controllers heard while playing (sustain pedal…);
- the drawn control lanes (`controls`: lane → CC number and home value).

`RenderJob` in `RenderEngine.swift` is its decoder.

## 2. What each note sends (`NoteStream`)

Every note becomes the exact stream the MIDI engine (`MPEdrawExtension/DSP/MPEdrawKernel.mm`) would send, sampled every
2.5 ms: bend in semitones (pitch curve plus the organic vibrato, same algorithm in Swift and C++), slide, pressure,
control CCs and pan. Its sound lasts until note-off, plus the sustain pedal and the synth's measured release.

## 3. The plan (`RenderPlan.make`)

Two notes **fit** on one channel if, wherever their sounds overlap, the channel would carry the same bend (within a
cent), slide, pressure and controls (within one MIDI step). A note with a pan line never shares a channel: its pan is
applied to its own audio.

Notes are placed greedily in start order:

- **Pass 0** is played live by the synth through MPE+. It only takes notes the synth can play as they are (within
  its measured live bend range).
- **Passes 1…n** are rendered. Each pass is cut into **clusters**: notes whose sounds overlap, rendered together.
- A note that bends further than the synth's copy can is a cluster of its own. It's rendered **flat** and bent by
  **varispeed**: resampled along its curve with a windowed-sinc reader, with its note-off and controllers placed on the
  warped clock. Where the synth has a tuning control, that's used instead (**tune**).

Every cluster has a **fingerprint**: a hash of its notes, curves, tempo, sample rate, patch and controllers. Unchanged
clusters are never rendered again.

## 4. Software synths: the private copy (`SynthTwin`)

The helper loads its own copy of the synth, out of process, through `AVAudioUnit`, with no window. It's restored from
the track's patch, captured from Logic (Fetch patch) through the plug-in window's settings menu ▸ Save As
(`PatchCapture.swift`). The copy runs in offline manual rendering mode, with a musical context and transport so that
tempo-synced LFOs line up.

On first load the helper:

- waits until the copy makes a sound (sample players stream their samples);
- **measures the bend range by ear**: a test note at centre, full up and full down, pitch-detected with YIN;
- compares that with the synth's bend parameters, and finds a tuning control if the synth can't bend.

Then it renders each cluster exactly as the live engine would play it: the newest note leads the channel's bend,
slide, pressure and controls.

### The MPE test

When a synth is first seen, `SynthTwin.mpeProbe` checks whether it really does MPE, instead of trusting its own flag:

1. It sends an MPE Configuration Message and a 2-semitone range, then plays C2 on channel 2 and C5 on channel 3.
2. Three passes: no bend, channel 3 bent, channel 2 bent.
3. After a low-pass, it measures C2. If C2 stays put when channel 3 bends but moves when its own channel bends, the
   synth does MPE.

## 5. Hardware synths (`HardwarePlayer`, `HardwarePreview`, `SynthProfiles`)

A hardware synth can only be recorded in real time, so:

- **Recording.** The helper sends the notes to the MIDI port Logic's External Instrument uses, with host-time stamps,
  and records the interface inputs External Instrument listens to, lined up to the sample (input latency and
  External Instrument's offset included). It only records while Logic is stopped.
- **Previews.** When MPE+ opens, the helper samples the synth's current sound: flat 3.5 s notes every 6 semitones
  over the notes' range. A preview note is the nearest sample, varispeeded along the note's curve, its sustain looped
  with a matched join and its own release at the note's level. Previews play at once. Real recordings replace them
  later at a quiet moment or at the loop point, crossfaded, never silent.
- **Bend.** The helper widens the synth's bend range through its profile, and checks each recording's bend against
  the curve, correcting the profile if the synth bends short. The range is always set back when MPE+ closes.
- **Patch tracking.** The helper asks for the synth's edit buffer over SysEx (every second, and faster while a knob
  moves). It learns which bytes are noise. A change counts only if it lasts: a knob moved and brought back isn't a
  new sound. Each track keeps its own patch (saved in the project, `MPE Draw/sounds/<hash>.syx`), and the track whose
  MPE+ is in use gets its patch put back into the synth.
- **Controls.** Synth controls, Advanced CCs and Pan are switched off for hardware synths (MPE+ doesn't send them).

## 6. Playback (`MPEdrawExtension/DSP/MPEdrawAudioKernel.mm`)

The helper publishes a **manifest** and audio segments in `renders/<id>/`. MPE+ reads the manifest and holds the
rendered notes back from the synth. MPE+ Audio places each segment by Logic's beat position and mixes it with the
synth's live sound. A new set of segments is swapped in through an atomic pointer: at a quiet moment, at the loop
point, or with a short crossfade when both are previews.

## Files

| File | What |
|---|---|
| `Helper/RenderEngine.swift` | Jobs, NoteStream, RenderPlan, SynthTwin, the render queue, publishing |
| `Helper/HardwarePlayer.swift` | Playing and recording a hardware synth |
| `Helper/HardwarePreview.swift` | Samples, previews, loop finding, resampling |
| `Helper/SynthProfiles.swift` | Hardware profiles: SysEx dumps, patch tracking, bend range |
| `Helper/SynthScanner.swift` | Which synth is on a track, what it can do, the MPE test |
| `Helper/PatchCapture.swift` | Capturing a plug-in's patch from Logic |
| `Helper/SessionMap.swift` | Which plug-in is on which track; per-track records |
| `MPEdrawExtension/DSP/MPEdrawKernel.mm` | The live MIDI engine |
| `MPEdrawExtension/DSP/MPEdrawAudioKernel.mm` | Playback of the renders |

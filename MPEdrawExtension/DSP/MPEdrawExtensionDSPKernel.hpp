//
//  MPEdrawExtensionDSPKernel.hpp
//  MPEdrawExtension
//
//  MIDI engine for MPE+.
//  Logic plays the region as normal. Every incoming note gets its own MIDI channel
//  (MPE lower zone: member channels 2-16) and its own pitch bend, following the curve
//  drawn for that note (matched by pitch + start position).
//
//  All real-time state lives in MPEdrawImpl (MPEdrawKernel.mm) so this header stays
//  simple enough for Swift to import.
//

#pragma once

#import <AudioToolbox/AudioToolbox.h>
#import <CoreMIDI/CoreMIDI.h>

#import "MPEdrawExtensionParameterAddresses.h"

struct MPEdrawImpl;

class MPEdrawExtensionDSPKernel {
public:
    void initialize(double inSampleRate);
    void deInitialize() {}

    // MARK: - Bypass
    bool isBypassed() { return mBypassed; }
    void setBypass(bool shouldBypass) { mBypassed = shouldBypass; }

    // MARK: - Parameters
    void setParameter(AUParameterAddress address, AUValue value);
    AUValue getParameter(AUParameterAddress address);

    // MARK: - Maximum Frames To Render
    AUAudioFrameCount maximumFramesToRender() const { return mMaxFramesToRender; }
    void setMaximumFramesToRender(const AUAudioFrameCount &maxFrames) { mMaxFramesToRender = maxFrames; }

    // MARK: - Host blocks
    void setMusicalContextBlock(AUHostMusicalContextBlock contextBlock) { mMusicalContextBlock = contextBlock; }
    void setTransportStateBlock(AUHostTransportStateBlock transportBlock) { mTransportStateBlock = transportBlock; }
    void setMIDIOutputEventBlock(AUMIDIEventListBlock midiOutBlock) { mMIDIOutBlock = midiOutBlock; }

    // MARK: - MIDI Protocol
    // MIDI 1.0 so the synth receives classic channel-per-note MPE.
    MIDIProtocolID AudioUnitMIDIProtocol() const { return kMIDIProtocol_1_0; }

    // MARK: - Render thread
    /// Called once at the start of every render cycle (from AUProcessHelper).
    void beginCycle(AUEventSampleTime cycleStart, AUAudioFrameCount frameCount);
    void process(AUEventSampleTime bufferStartTime, AUAudioFrameCount frameCount);
    void handleOneEvent(AUEventSampleTime now, AURenderEvent const *event);

    // MARK: - UI thread
    /// Curves are sent as a batch: beginCurves, then addCurveNote (+ addCurvePoint), then commitCurves.
    void beginCurves();
    void addCurveNote(int pitch, double startBeat);
    void addCurvePoint(double beatOffset, double semitones);       // pitch lane
    /// lane: 0 pitch (semitones), 1 vibrato depth (0-1), 2 slide/CC74 (0-1), 3 pressure (0-1)
    void addLanePoint(int lane, double beatOffset, double value);
    /// Vibrato of the note just added (depth in semitones each side; 0 = none).
    void setCurveVibrato(double rateHz, double depthSemis, double delaySec, double riseSec, double organic, uint32_t seed);
    void commitCurves();

    /// Send the MPE "bend range" setup (MPE Configuration Message + RPN 0) to the synth
    /// on load, on play and when the range changes. Off = the synth's own setting is used as-is.
    void setSendsRangeMessages(bool sends);
    /// Notes arriving on channels 2-16 are already MPE (a printed take): pass them through untouched.
    void setPassThroughMemberChannels(bool on);

    /// Output: 0 = MPE (one channel per note, 2-16); 1 = one channel, for synths without MPE: every note on
    /// `channel` (0-based), the newest note leads the shared bend. `slideCC`: what the Slide lane sends there.
    void setOutputMode(int mode, int channel, int slideCC);
    /// A control lane (engine index 4-17): the CC it sends (-1: not used) and its home value (0-127).
    void setControl(int lane, int cc, int home);
    /// The note just added (addCurveNote) is in the helper's rendered audio: in one-channel mode it isn't played.
    void setCurveRendered(bool rendered);
    /// One-channel mode: the synth's own bend range, measured by the helper (semitones up / down; 0 = it doesn't
    /// bend; negative = unknown). Known: live bends are scaled to it and no bend-range message is sent.
    void setLiveBendRange(double up, double down);
    /// One-channel mode, hardware synth being recorded by the helper: nothing reaches the synth (notes held back,
    /// channel messages dropped; sounding notes are released) until it's done.
    void setHold(bool always, bool whenStopped);
    /// Velocities of notes as they play (for the helper's renders): a ring of the last 256.
    uint32_t velocityWriteIndex() const;
    int velocityPitch(uint32_t index) const;
    double velocityBeat(uint32_t index) const;
    int velocityValue(uint32_t index) const;
    /// Controllers as they play (sustain pedal, mod wheel…: number, beat, value 0-127), a ring of the last 512.
    uint32_t controllerWriteIndex() const;
    int controllerNumber(uint32_t index) const;
    double controllerBeat(uint32_t index) const;
    int controllerValue(uint32_t index) const;

    double playheadBeat() const;
    bool transportIsPlaying() const;
    /// Bit masks of pitches currently sounding (0-63 and 64-127).
    uint64_t heldPitchesLow() const;
    uint64_t heldPitchesHigh() const;
    /// Diagnostics: 0 notes in (ch1), 1 passed through (ch2-16), 2 matched a curve, 3 bends sent,
    /// 4 curve notes loaded, 5 note-ons while stopped.
    uint64_t diagCounter(int which) const;
    double diagLastMissDiff() const;
    double diagLastNoteBeat() const;
    /// The host's tempo (BPM) as of the last render cycle.
    double hostTempo() const;

    // MARK: Member Variables
    AUHostMusicalContextBlock mMusicalContextBlock = nil;
    AUHostTransportStateBlock mTransportStateBlock = nil;
    AUMIDIEventListBlock mMIDIOutBlock = nil;

    double mSampleRate = 44100.0;
    bool mBypassed = false;
    AUAudioFrameCount mMaxFramesToRender = 1024;
    MPEdrawImpl *mImpl = nullptr;

private:
    void handleMIDIEventList(AUEventSampleTime now, AUMIDIEventList const *midiEvent);
    void handleUMP(AUEventSampleTime now, const UInt32 *words, UInt32 wordCount);
    void noteOn(AUEventSampleTime now, int inChannel, int pitch, int velocity);
    void noteOff(AUEventSampleTime now, int inChannel, int pitch, int velocity);
    void updateVoice(AUEventSampleTime now, int channel);
    void sendWords(AUEventSampleTime time, const UInt32 *words, UInt32 wordCount, MIDIProtocolID protocol);
    void sendMIDI1(AUEventSampleTime time, int status, int channel, int data1, int data2);
    void sendBend(AUEventSampleTime time, int channel, int value);
    void sendRangeSetup(AUEventSampleTime time);
    double beatAt(AUEventSampleTime time) const;
    int bendValueFor(double semitones) const;
    int outChannel(int voiceChannel) const;
    void chooseLead();
    void controlsHome(AUEventSampleTime now, int out, const void *curveNote);
    void allNotesOff(AUEventSampleTime time);
};

// MARK: - MPE+ Audio

struct MPEdrawAudioImpl;

/// MPE+ Audio (the audio effect after the synth): passes the synth through and adds the passes the
/// helper rendered, placed by Logic's beat position. All state lives in MPEdrawAudioImpl (MPEdrawAudioKernel.mm),
/// shared by every copy of this object, so every method can be const (safe to call on a Swift `let`).
class MPEdrawAudioKernel {
public:
    MPEdrawAudioKernel();

    void allocate(double sampleRate, AUAudioFrameCount maxFrames) const;
    void setMusicalContextBlock(AUHostMusicalContextBlock block) const;
    void setTransportStateBlock(AUHostTransportStateBlock block) const;
    AUInternalRenderBlock renderBlock() const;

    /// Builder thread (one at a time): beginMix, addSegment…, commitMix swaps the new set in.
    void beginMix(double tempo, double sampleRate) const;
    void addSegment(double startBeat, const float *interleavedStereo, int64_t frames) const;
    /// Played only while the hardware synth is busy recording (previews of its live notes).
    void addHeldSegment(double startBeat, const float *interleavedStereo, int64_t frames) const;
    void commitMix() const;
    void clearMix() const;
    /// How many sets have been swapped in (a committed set waits for a quiet moment or a stop).
    int appliedMixes() const;
    /// The set being built plays every note from previews (its held segments too, all the time).
    void setPreviewMode(bool on) const;

    double playheadBeat() const;
    bool transportIsPlaying() const;
    double hostTempo() const;
    double sampleRate() const;
    /// 0 nothing rendered, 1 rendered audio in use, 2 rendered for another tempo / sample rate (waiting)
    int mixState() const;
    int segmentCount() const;

    /// Hardware synth: its live sound, streamed by the helper into a memory-mapped ring (LiveInput.swift has the
    /// layout). nullptr: none. The mapping must stay valid ~1 s after it's replaced (render thread).
    void setLiveRing(const void *base, int64_t bytes) const;
    /// Rendered notes are played this many frames later (to line up with the live sound's delay).
    void setRenderOffset(int64_t frames) const;
    /// A hardware synth is being recorded: its live notes play from previews (the held segments) meanwhile.
    void setHoldRenders(bool hold) const;
    void setSilent(bool silent) const;
    /// 0 off, 1 live sound playing, 2 External Instrument already brings audio in (ring ignored),
    /// 3 no stream (helper not writing), 4 the interface runs at another sample rate
    int liveState() const;
    /// Frames between the helper's latest write and what's played (grows if Logic asks for audio further ahead).
    int64_t liveDelayFrames() const;
    /// Discontinuities in the live stream so far (each one is a click).
    int liveJumps() const;
    /// The interface's input + output latency (seconds), from the ring.
    double liveDeviceLatency() const;

private:
    MPEdrawAudioImpl *ensure() const;
    MPEdrawAudioImpl *mImpl = nullptr;
};

//
//  MPEdrawKernel.mm
//  MPEdrawExtension
//
//  Implementation of the MPE+ MIDI engine. Real-time safe on the render thread:
//  no locks, no allocation. The UI thread hands over curve data by swapping an
//  atomic pointer.
//

#import "MPEdrawExtensionDSPKernel.hpp"

#import <CoreFoundation/CoreFoundation.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <utility>
#include <vector>

namespace {

struct LanePoint {
    double t;      // beats after the note start
    double v;      // semitones (pitch) or 0-1 (vibrato depth, slide, pressure)
};

constexpr int kLaneCount = 18;
constexpr int kLanePitch = 0, kLaneVibrato = 1, kLaneSlide = 2, kLanePressure = 3;
// Control lanes (Lane.controls in Curves.swift, same order): a MIDI CC each, 0-1
constexpr int kFirstControl = 4, kControlCount = 14;
constexpr int kControlPan = 9;            // Pan (index within the controls)

struct CurveNote {
    int pitch = 0;
    double start = 0;                       // song position in beats
    std::vector<LanePoint> lanes[kLaneCount];   // already shaped by the UI (straight lines between samples)
    bool hasVibrato = false;
    double vibRate = 5.5;                   // Hz
    double vibDepth = 0.0;                  // semitones, each side (Intensity applied)
    double vibDelay = 0.15;                 // s
    double vibRise = 0.6;                   // s
    double vibOrganic = 0.6;                // 0-1
    uint32_t seed = 0;                      // same note, same organic wobble every time
    bool rendered = false;                  // in the helper's rendered audio (one-channel mode: not played)
};

struct CurveSet {
    std::vector<CurveNote> notes;
};

struct Voice {
    bool active = false;
    int inChannel = 0;
    int pitch = 0;
    double startBeat = 0;
    const CurveNote *curve = nullptr;
    int lastBend = -1;
    int lastSlide = -1;
    int lastPressure = -1;
    int lastControl[kControlCount] = {};
    AUEventSampleTime onTime = 0;
    double vibPhase = 0.0;
    double vibLastSecs = 0.0;
    size_t cursor[kLaneCount] = {};      // where the last lookup in each lane ended (time only moves forward)
    uint64_t startedAt = 0;
    bool silent = false;                 // one-channel mode: rendered by the helper, so not sent to the synth
};

struct ControllerEvent {
    std::atomic<int> number{0};
    std::atomic<double> beat{0.0};
    std::atomic<int> value{0};
};

struct VelocityEvent {
    std::atomic<int> pitch{0};
    std::atomic<double> beat{0.0};
    std::atomic<int> velocity{0};
};

constexpr int kFirstMemberChannel = 1;   // MIDI channel 2 (0-based 1)
constexpr int kLastMemberChannel = 15;   // MIDI channel 16
constexpr double kMatchWindowBeats = 0.05;
constexpr int kBendCenter = 8192;

/// A lane's value at t (straight lines between points), continuing from the last lookup:
/// playback moves forward, so this is almost always one step.
double evalLaneFrom(const std::vector<LanePoint> &p, double t, double emptyValue, size_t &cursor) {
    if (p.empty()) return emptyValue;
    if (t <= p[0].t) { cursor = 0; return p[0].v; }
    if (t >= p.back().t) { cursor = p.size(); return p.back().v; }
    if (cursor == 0 || cursor >= p.size() || p[cursor - 1].t > t) cursor = 1;   // jumped back: start over
    while (p[cursor].t < t) ++cursor;           // stops: t < last point's time
    const LanePoint &a = p[cursor - 1], &b = p[cursor];
    const double span = b.t - a.t;
    if (span <= 0.0) return b.v;
    return a.v + (b.v - a.v) * (t - a.t) / span;
}

// Deterministic smooth noise (same as VibratoTrace in Curves.swift)
double hashNoise(uint32_t seed, int32_t i) {
    uint32_t h = seed * 0x9E3779B1u ^ (uint32_t(i) * 0x85EBCA77u);
    h ^= h >> 15;
    h *= 0x2C1B3C6Du;
    h ^= h >> 12;
    h *= 0x297A2D39u;
    h ^= h >> 15;
    return double(h & 0xFFFFFFu) / double(0xFFFFFFu) * 2.0 - 1.0;
}

double valueNoise(uint32_t seed, double x) {
    const double f = std::floor(x);
    const int32_t i = int32_t(f);
    double u = x - f;
    u = u * u * (3.0 - 2.0 * u);
    const double a = hashNoise(seed, i), b = hashNoise(seed, i + 1);
    return a + (b - a) * u;
}

/// String-player vibrato, in semitones, `secs` after the note started (call with increasing times).
/// Organic 0: steady, plain fade-in. Organic 1: late, progressive bloom; a little slower while it opens;
/// rate and depth breathe; centred slightly below the note. Same maths as VibratoTrace (Curves.swift).
double vibratoStep(const CurveNote &n, Voice &v, double secs, double depthMul) {
    const double dt = std::max(0.0, secs - v.vibLastSecs);
    v.vibLastSecs = secs;
    const double org = n.vibOrganic;
    double x = (secs - n.vibDelay) / std::max(0.02, n.vibRise);
    if (x <= 0.0) { v.vibPhase = 0.0; return 0.0; }
    x = std::min(x, 1.0);
    const double s = x * x * (3.0 - 2.0 * x);
    const double env = std::pow(s, 1.0 + 1.6 * org);
    const double rate = n.vibRate * (1.0 - 0.15 * org * (1.0 - env)) * (1.0 + 0.06 * org * valueNoise(n.seed, secs * 0.8));
    v.vibPhase += 2.0 * M_PI * rate * dt;
    const double breath = 1.0 + 0.22 * org * valueNoise(n.seed ^ 0x9E37u, secs * 1.7);
    double w = std::sin(v.vibPhase) + 0.1 * org * std::sin(2.0 * v.vibPhase);
    w -= 0.08 * org;
    return n.vibDepth * depthMul * env * breath * w;
}

const CurveNote *findCurve(const CurveSet *set, int pitch, double beat) {
    if (!set) return nullptr;
    const CurveNote *best = nullptr;
    double bestDiff = kMatchWindowBeats;
    for (const auto &n : set->notes) {
        if (n.pitch != pitch) continue;
        const double diff = std::fabs(n.start - beat);
        if (diff < bestDiff) {
            bestDiff = diff;
            best = &n;
        }
    }
    return best;
}

UInt32 umpWordCount(UInt32 type) {
    switch (type) {
        case 0x0: case 0x1: case 0x2: case 0x6: case 0x7: return 1;
        case 0x3: case 0x4: case 0x8: case 0x9: case 0xA: return 2;
        case 0xB: case 0xC: return 3;
        default: return 4;
    }
}

} // namespace

struct MPEdrawImpl {
    // UI -> render
    std::atomic<CurveSet *> curves{nullptr};
    std::atomic<float> bendRange{48.0f};
    std::atomic<bool> sendsRange{true};
    std::atomic<bool> passThroughMembers{true};
    std::atomic<bool> rangeDirty{true};
    bool rangeWasPlaying = false;

    // render -> UI
    std::atomic<double> playhead{0.0};
    std::atomic<bool> playing{false};
    std::atomic<uint64_t> heldLo{0};
    std::atomic<uint64_t> heldHi{0};
    // Diagnostics (render -> UI): 0 notes in on ch1, 1 passed through (ch2-16), 2 matched a curve,
    // 3 bends sent (non-centre), 4 curve notes loaded, 5 note-ons while stopped
    std::atomic<uint64_t> diag[6]{};
    std::atomic<double> lastMissDiff{-1.0};   // nearest same-pitch curve for the last unmatched note (beats)
    std::atomic<double> lastNoteBeat{0.0};
    std::atomic<double> tempoOut{120.0};
    VelocityEvent velocities[256];
    std::atomic<uint32_t> velocityWrite{0};
    ControllerEvent controllers[512];
    std::atomic<uint32_t> controllerWrite{0};

    // Output mode (UI -> render): 0 MPE, 1 one channel (non-MPE synth)
    std::atomic<int> outMode{0};
    std::atomic<int> outCh{0};
    std::atomic<int> slideCC{74};
    std::atomic<int> controlCC[kControlCount];      // -1: lane not used (nothing sent)
    std::atomic<int> controlHome[kControlCount];    // value a channel goes back to (no line = no effect)
    std::atomic<bool> modeDirty{false};
    std::atomic<double> liveUp{-1.0};
    std::atomic<bool> hold{false};              // always (every note from previews)
    std::atomic<bool> holdStopped{false};       // only while Logic is stopped (the helper is recording the synth)
    bool holding = false;                 // render thread
    std::atomic<double> liveDown{-1.0};
    int renderMode = 0;                  // render thread's copy (changes only between notes)
    int renderOutCh = 0;
    int lead = -1;                       // one-channel mode: the voice whose expression the channel follows

    // UI thread only
    CurveSet *building = nullptr;
    std::vector<std::pair<CurveSet *, double>> retired;

    // render thread only
    const CurveSet *renderCurves = nullptr;
    Voice voices[16];
    uint64_t releasedAt[16] = {};
    uint64_t counter = 0;
    uint8_t heldCount[128] = {};
    AUEventSampleTime cycleStart = 0;
    double cycleBeat = 0.0;
    double tempo = 120.0;
    bool cyclePlaying = false;
    // Logic's cycle (loop) range: a buffer that crosses its end has its later events at the start again
    bool looping = false;
    double loopStart = 0.0, loopEnd = 0.0;
    // A member channel that last carried a drawn Slide/Pressure gets reset before a note without one
    bool slideDirty[16] = {};
    bool pressureDirty[16] = {};
    // A channel that last carried a drawn control line: back to its home value before a note without one, and when
    // playback stops
    bool controlDirty[16][kControlCount] = {};
    bool controlsWerePlaying = false;

    MPEdrawImpl() {
        for (int k = 0; k < kControlCount; ++k) { controlCC[k].store(-1); controlHome[k].store(64); }
    }

    void setHeld(int pitch, bool down) {
        if (pitch < 0 || pitch > 127) return;
        if (down) { if (heldCount[pitch] < 255) ++heldCount[pitch]; }
        else if (heldCount[pitch] > 0) { --heldCount[pitch]; }
        const uint64_t bit = 1ull << (pitch & 63);
        std::atomic<uint64_t> &word = pitch < 64 ? heldLo : heldHi;
        if (heldCount[pitch] > 0) word.fetch_or(bit, std::memory_order_relaxed);
        else word.fetch_and(~bit, std::memory_order_relaxed);
    }
};

// MARK: - Setup

void MPEdrawExtensionDSPKernel::initialize(double inSampleRate) {
    mSampleRate = inSampleRate;
    if (!mImpl) mImpl = new MPEdrawImpl();
    mImpl->rangeDirty.store(true);
}

void MPEdrawExtensionDSPKernel::setPassThroughMemberChannels(bool on) {
    if (!mImpl) mImpl = new MPEdrawImpl();
    mImpl->passThroughMembers.store(on);
}

void MPEdrawExtensionDSPKernel::setOutputMode(int mode, int channel, int slideCC) {
    if (!mImpl) mImpl = new MPEdrawImpl();
    // slideCC above 127: send no Slide or Pressure (a hardware synth maps controllers to its panel: CC74 or
    // pressure could move its cutoff)
    const int m = mode == 1 ? 1 : 0, ch = std::clamp(channel, 0, 15), cc = slideCC > 127 ? -1 : std::clamp(slideCC, 0, 127);
    if (mImpl->outMode.load() != m || mImpl->outCh.load() != ch) mImpl->modeDirty.store(true);
    mImpl->outMode.store(m);
    mImpl->outCh.store(ch);
    mImpl->slideCC.store(cc);
    mImpl->rangeDirty.store(true);
}

void MPEdrawExtensionDSPKernel::setControl(int lane, int cc, int home) {
    if (!mImpl) mImpl = new MPEdrawImpl();
    const int k = lane - kFirstControl;
    if (k < 0 || k >= kControlCount) return;
    mImpl->controlCC[k].store(cc < 0 || cc > 119 ? -1 : cc);
    mImpl->controlHome[k].store(std::clamp(home, 0, 127));
}

void MPEdrawExtensionDSPKernel::setLiveBendRange(double up, double down) {
    if (!mImpl) mImpl = new MPEdrawImpl();
    mImpl->liveUp.store(up);
    mImpl->liveDown.store(down);
}

void MPEdrawExtensionDSPKernel::setHold(bool always, bool whenStopped) {
    if (!mImpl) mImpl = new MPEdrawImpl();
    mImpl->hold.store(always);
    mImpl->holdStopped.store(whenStopped);
}

void MPEdrawExtensionDSPKernel::setSendsRangeMessages(bool sends) {
    if (!mImpl) mImpl = new MPEdrawImpl();
    mImpl->sendsRange.store(sends);
    if (sends) mImpl->rangeDirty.store(true);
}

/// MPE setup: MPE Configuration Message on the manager channel (lower zone, 15 member channels),
/// then "pitch bend sensitivity" (RPN 0) on every member channel. Each RPN is closed with RPN null.
void MPEdrawExtensionDSPKernel::sendRangeSetup(AUEventSampleTime time) {
    const int semis = int(std::lround(mImpl->bendRange.load()));
    auto rpn = [&](int ch, int msb, int lsb, int value) {
        sendMIDI1(time, 0xB, ch, 101, msb);
        sendMIDI1(time, 0xB, ch, 100, lsb);
        sendMIDI1(time, 0xB, ch, 6, value);
        sendMIDI1(time, 0xB, ch, 38, 0);
        sendMIDI1(time, 0xB, ch, 101, 127);
        sendMIDI1(time, 0xB, ch, 100, 127);
        sendMIDI1(time, 0xB, ch, 99, 127);           // and no NRPN left selected (a synth that mixes them up would
        sendMIDI1(time, 0xB, ch, 98, 127);           // apply later data to it)
    };
    // One channel: never. The helper measures the synth's own range (and sets it through its profile); a bend-range
    // message here could land on a hardware synth's panel parameter (a Prophet's cutoff went wide open this way)
    if (mImpl->renderMode == 1) return;
    rpn(0, 0, 6, kLastMemberChannel);                 // MCM: lower zone, channels 2-16
    for (int ch = kFirstMemberChannel; ch <= kLastMemberChannel; ++ch) rpn(ch, 0, 0, semis);
}

void MPEdrawExtensionDSPKernel::setParameter(AUParameterAddress address, AUValue value) {
    if (!mImpl) mImpl = new MPEdrawImpl();
    switch (address) {
        case MPEdrawExtensionParameterAddress::bendRange:
            if (mImpl->bendRange.load() != std::clamp(value, 1.0f, 96.0f)) mImpl->rangeDirty.store(true);
            mImpl->bendRange.store(std::clamp(value, 1.0f, 96.0f));
            break;
        default:
            break;
    }
}

AUValue MPEdrawExtensionDSPKernel::getParameter(AUParameterAddress address) {
    if (!mImpl) return 0.f;
    switch (address) {
        case MPEdrawExtensionParameterAddress::bendRange:
            return mImpl->bendRange.load();
        default:
            return 0.f;
    }
}

// MARK: - Render thread

double MPEdrawExtensionDSPKernel::beatAt(AUEventSampleTime time) const {
    const double seconds = double(time - mImpl->cycleStart) / mSampleRate;
    double beat = mImpl->cycleBeat + seconds * mImpl->tempo / 60.0;
    // Cycle on: Logic gives the beat at the buffer's start, so notes right at the loop point (sent in the same buffer
    // as the end of the loop) would be placed at the loop's end. They belong to its start: wrap them.
    const MPEdrawImpl *s = mImpl;
    if (s->looping && s->loopEnd > s->loopStart && s->cycleBeat < s->loopEnd && beat >= s->loopEnd - 1e-4) {
        beat = s->loopStart + (beat - s->loopEnd);
    }
    return beat;
}

int MPEdrawExtensionDSPKernel::bendValueFor(double semitones) const {
    // One channel, synth's range known: scale to it (up and down can differ; 0 = no bend)
    if (mImpl->renderMode == 1) {
        const double up = mImpl->liveUp.load(std::memory_order_relaxed), down = mImpl->liveDown.load(std::memory_order_relaxed);
        if (up >= 0.0 && down >= 0.0) {
            double v = kBendCenter;
            if (semitones >= 0) { if (up > 0) v = kBendCenter + std::min(1.0, semitones / up) * 8191.0; }
            else if (down > 0) { v = kBendCenter + std::max(-1.0, semitones / down) * 8192.0; }
            return int(std::clamp(std::lround(v), 0L, 16383L));
        }
    }
    const double range = std::max(1.0f, mImpl->bendRange.load(std::memory_order_relaxed));
    const long v = kBendCenter + std::lround(semitones / range * 8192.0);
    return int(std::clamp(v, 0L, 16383L));
}

void MPEdrawExtensionDSPKernel::beginCycle(AUEventSampleTime cycleStart, AUAudioFrameCount) {
    MPEdrawImpl *s = mImpl;
    if (!s) return;

    double tempo = 120.0, beat = 0.0;
    if (mMusicalContextBlock) {
        double t = 0.0, b = 0.0;
        if (mMusicalContextBlock(&t, nullptr, nullptr, &b, nullptr, nullptr)) {
            if (t > 0.0) tempo = t;
            beat = b;
        }
    }
    bool playing = false;
    bool looping = false;
    double loopStart = 0.0, loopEnd = 0.0;
    if (mTransportStateBlock) {
        AUHostTransportStateFlags flags = 0;
        if (mTransportStateBlock(&flags, nullptr, &loopStart, &loopEnd)) {
            playing = (flags & AUHostTransportStateMoving) != 0;
            looping = (flags & AUHostTransportStateCycling) != 0;
        }
    }
    s->looping = looping;
    s->loopStart = loopStart;
    s->loopEnd = loopEnd;

    s->cycleStart = cycleStart;
    s->cycleBeat = beat;
    s->tempo = tempo;
    s->tempoOut.store(tempo, std::memory_order_relaxed);
    s->cyclePlaying = playing;
    s->playhead.store(beat, std::memory_order_relaxed);
    s->playing.store(playing, std::memory_order_relaxed);

    // Pick up new curves from the UI; re-link held notes to the new set.
    const CurveSet *latest = s->curves.load(std::memory_order_acquire);
    if (latest != s->renderCurves) {
        s->renderCurves = latest;
        for (int ch = kFirstMemberChannel; ch <= kLastMemberChannel; ++ch) {
            Voice &v = s->voices[ch];
            if (v.active) {
                v.curve = findCurve(latest, v.pitch, v.startBeat);
                for (size_t &c : v.cursor) c = 0;
            }
        }
    }

    if (mBypassed) return;

    // Hold (a hardware synth is being recorded): release what's sounding, then nothing reaches the synth
    // Playback starting while the helper records gets the synth back at once (the helper gives way within a moment)
    const bool hold = (s->hold.load(std::memory_order_relaxed) || (s->holdStopped.load(std::memory_order_relaxed) && !playing))
        && s->renderMode == 1;
    if (hold && !s->holding) {
        for (int ch = kFirstMemberChannel; ch <= kLastMemberChannel; ++ch) {
            Voice &v = s->voices[ch];
            if (v.active && !v.silent) { sendMIDI1(cycleStart, 0x8, outChannel(ch), v.pitch, 0); v.silent = true; }
        }
        s->lead = -1;
    }
    s->holding = hold;

    // Playback stopped: drawn controls go back home on every channel they moved
    if (!playing && s->controlsWerePlaying) {
        for (int ch = 0; ch < 16; ++ch) {
            for (int k = 0; k < kControlCount; ++k) {
                if (!s->controlDirty[ch][k]) continue;
                const int cc = s->controlCC[k].load(std::memory_order_relaxed);
                if (cc >= 0) sendMIDI1(cycleStart, 0xB, ch, cc, s->controlHome[k].load(std::memory_order_relaxed));
                s->controlDirty[ch][k] = false;
            }
        }
    }
    s->controlsWerePlaying = playing;

    // Output mode changed: silence everything on the old layout, start clean on the new one
    if (s->modeDirty.exchange(false)) {
        allNotesOff(cycleStart);
        s->renderMode = s->outMode.load();
        s->renderOutCh = s->outCh.load();
    }

    // Bend range setup for the synth: on load, when the range changes, and each time playback starts.
    if (s->sendsRange.load(std::memory_order_relaxed)) {
        const bool startedPlaying = playing && !s->rangeWasPlaying;
        if (s->rangeDirty.exchange(false) || startedPlaying) sendRangeSetup(cycleStart);
    }
    s->rangeWasPlaying = playing;
}

/// Between events: move every sounding note along its curves, every ~2.5 ms (smooth vibrato and slides).
void MPEdrawExtensionDSPKernel::process(AUEventSampleTime bufferStartTime, AUAudioFrameCount frameCount) {
    MPEdrawImpl *s = mImpl;
    if (!s || mBypassed) return;
    const AUAudioFrameCount step = std::max<AUAudioFrameCount>(32, AUAudioFrameCount(mSampleRate * 0.0025));
    for (AUAudioFrameCount offset = 0; offset < frameCount; offset += step) {
        const AUEventSampleTime now = bufferStartTime + AUEventSampleTime(offset);
        if (s->renderMode == 1) {
            // One channel: only the leading note moves the channel's bend / slide / pressure
            if (s->lead >= 0 && s->voices[s->lead].active && !s->voices[s->lead].silent) updateVoice(now, s->lead);
            continue;
        }
        for (int ch = kFirstMemberChannel; ch <= kLastMemberChannel; ++ch) {
            if (s->voices[ch].active) updateVoice(now, ch);
        }
    }
}

/// Pitch (curve + vibrato), Slide (CC74) and Pressure of one sounding note, sent when they change.
void MPEdrawExtensionDSPKernel::updateVoice(AUEventSampleTime now, int ch) {
    MPEdrawImpl *s = mImpl;
    Voice &v = s->voices[ch];
    const CurveNote *c = v.curve;
    const double t = beatAt(now) - v.startBeat;
    double semis = 0.0;
    if (c) {
        semis = evalLaneFrom(c->lanes[kLanePitch], t, 0.0, v.cursor[kLanePitch]);
        if (c->hasVibrato) {
            const double secs = double(now - v.onTime) / mSampleRate;
            semis += vibratoStep(*c, v, secs, evalLaneFrom(c->lanes[kLaneVibrato], t, 1.0, v.cursor[kLaneVibrato]));
        }
    }
    const int out = outChannel(ch);
    const int slideCC = s->renderMode == 1 ? s->slideCC.load(std::memory_order_relaxed) : 74;
    const bool expression = slideCC >= 0;
    const int bend = bendValueFor(semis);
    if (bend != v.lastBend) {
        sendBend(now, out, bend);
        v.lastBend = bend;
    }
    // Control lines (Cutoff, Pan, CC A…). A control on the same CC as Slide takes it over for this note.
    bool slideTaken = false;
    if (c) {
        for (int k = 0; k < kControlCount; ++k) {
            const int cc = s->controlCC[k].load(std::memory_order_relaxed);
            if (cc < 0 || c->lanes[kFirstControl + k].empty()) continue;
            // One channel: per-note pan is done on the rendered audio (CC10 would pan every note on the channel)
            if (s->renderMode == 1 && k == kControlPan) continue;
            if (cc == slideCC) slideTaken = true;
            const int value = int(std::lround(std::clamp(evalLaneFrom(c->lanes[kFirstControl + k], t, 0.5, v.cursor[kFirstControl + k]), 0.0, 1.0) * 127.0));
            if (value != v.lastControl[k]) {
                sendMIDI1(now, 0xB, out, cc, value);
                v.lastControl[k] = value;
            }
        }
    }
    if (expression && !slideTaken && c && !c->lanes[kLaneSlide].empty()) {
        const int cc = int(std::lround(std::clamp(evalLaneFrom(c->lanes[kLaneSlide], t, 0.5, v.cursor[kLaneSlide]), 0.0, 1.0) * 127.0));
        if (cc != v.lastSlide) {
            sendMIDI1(now, 0xB, out, slideCC, cc);
            v.lastSlide = cc;
        }
    }
    if (expression && c && !c->lanes[kLanePressure].empty()) {
        const int pr = int(std::lround(std::clamp(evalLaneFrom(c->lanes[kLanePressure], t, 0.0, v.cursor[kLanePressure]), 0.0, 1.0) * 127.0));
        if (pr != v.lastPressure) {
            sendMIDI1(now, 0xD, out, pr, 0);    // channel pressure
            v.lastPressure = pr;
        }
    }
}

void MPEdrawExtensionDSPKernel::handleOneEvent(AUEventSampleTime now, AURenderEvent const *event) {
    switch (event->head.eventType) {
        case AURenderEventParameter:
        case AURenderEventParameterRamp:
            setParameter(event->parameter.parameterAddress, event->parameter.value);
            break;
        case AURenderEventMIDIEventList:
            handleMIDIEventList(now, &event->MIDIEventsList);
            break;
        default:
            break;
    }
}

void MPEdrawExtensionDSPKernel::handleMIDIEventList(AUEventSampleTime now, AUMIDIEventList const *midiEvent) {
    const MIDIEventList *list = &midiEvent->eventList;
    if (mBypassed || !mImpl) {
        if (mMIDIOutBlock) mMIDIOutBlock(now, 0, list);
        return;
    }
    const MIDIEventPacket *packet = &list->packet[0];
    for (UInt32 i = 0; i < list->numPackets; ++i) {
        UInt32 w = 0;
        while (w < packet->wordCount) {
            const UInt32 size = umpWordCount(packet->words[w] >> 28);
            if (w + size > packet->wordCount) break;
            handleUMP(now, &packet->words[w], size);
            w += size;
        }
        packet = MIDIEventPacketNext(packet);
    }
}

void MPEdrawExtensionDSPKernel::handleUMP(AUEventSampleTime now, const UInt32 *words, UInt32 wordCount) {
    const UInt32 type = words[0] >> 28;
    if (type == 0x2 || type == 0x4) {
        const int status = int((words[0] >> 20) & 0xF);
        const int channel = int((words[0] >> 16) & 0xF);
        const int note = int((words[0] >> 8) & 0x7F);
        int velocity;
        if (type == 0x2) {
            velocity = int(words[0] & 0x7F);
        } else {
            const UInt32 v16 = words[1] >> 16;
            velocity = v16 == 0 ? 0 : std::max(1, int(v16 >> 9));
        }
        // Already MPE (e.g. a printed take: one note per channel 2-16, with its own bends): don't bend it again
        const bool alreadyMPE = channel != 0 && mImpl->passThroughMembers.load(std::memory_order_relaxed);
        if (alreadyMPE && status == 0x9 && velocity > 0) mImpl->diag[1].fetch_add(1, std::memory_order_relaxed);
        if (!alreadyMPE) {
            if (status == 0x9 && velocity > 0) { noteOn(now, channel, note, velocity); return; }
            if (status == 0x8 || status == 0x9) { noteOff(now, channel, note, velocity); return; }
        }
    }
    // Controllers while playing (sustain pedal, mod wheel…): remembered for the helper's renders
    if ((type == 0x2 || type == 0x4) && int((words[0] >> 20) & 0xF) == 0xB && mImpl->cyclePlaying) {
        const int cc = int((words[0] >> 8) & 0x7F);
        const bool ours = cc == 74 || cc == 6 || cc == 38 || (cc >= 98 && cc <= 101) || cc >= 120;
        if (!ours) {
            const int value = type == 0x2 ? int(words[0] & 0x7F) : int(words[1] >> 25);
            const uint32_t i = mImpl->controllerWrite.load(std::memory_order_relaxed);
            ControllerEvent &e = mImpl->controllers[i & 511u];
            e.number.store(cc, std::memory_order_relaxed);
            e.beat.store(beatAt(now), std::memory_order_relaxed);
            e.value.store(value, std::memory_order_relaxed);
            mImpl->controllerWrite.store(i + 1, std::memory_order_release);
        }
    }
    // Held (hardware synth being recorded): its channel messages wait too
    if (mImpl->renderMode == 1 && mImpl->holding && (type == 0x2 || type == 0x4)) return;
    // One channel: channel messages (sustain, mod wheel…) go to the output channel too
    if (mImpl->renderMode == 1 && (type == 0x2 || type == 0x4) && wordCount <= 4) {
        UInt32 moved[4] = {0, 0, 0, 0};
        for (UInt32 k = 0; k < wordCount; ++k) moved[k] = words[k];
        moved[0] = (moved[0] & ~0x000F0000u) | (UInt32(mImpl->renderOutCh & 0xF) << 16);
        sendWords(now, moved, wordCount, type == 0x4 ? kMIDIProtocol_2_0 : kMIDIProtocol_1_0);
        return;
    }
    // Everything else (CCs, sustain, global pitch bend...) passes through unchanged.
    sendWords(now, words, wordCount, type == 0x4 ? kMIDIProtocol_2_0 : kMIDIProtocol_1_0);
}

void MPEdrawExtensionDSPKernel::noteOn(AUEventSampleTime now, int inChannel, int pitch, int velocity) {
    MPEdrawImpl *s = mImpl;
    const double beat = beatAt(now);
    const CurveNote *curve = s->cyclePlaying ? findCurve(s->renderCurves, pitch, beat) : nullptr;
    s->diag[0].fetch_add(1, std::memory_order_relaxed);
    if (!s->cyclePlaying) s->diag[5].fetch_add(1, std::memory_order_relaxed);
    s->lastNoteBeat.store(beat, std::memory_order_relaxed);
    {
        const uint32_t i = s->velocityWrite.load(std::memory_order_relaxed);
        VelocityEvent &e = s->velocities[i & 255u];
        e.pitch.store(pitch, std::memory_order_relaxed);
        e.beat.store(curve ? curve->start : beat, std::memory_order_relaxed);
        e.velocity.store(velocity, std::memory_order_relaxed);
        s->velocityWrite.store(i + 1, std::memory_order_release);
    }
    if (curve) {
        s->diag[2].fetch_add(1, std::memory_order_relaxed);
    } else if (s->renderCurves) {
        double nearest = -1.0;
        for (const auto &n : s->renderCurves->notes) {
            if (n.pitch != pitch) continue;
            const double d = std::fabs(n.start - beat);
            if (nearest < 0 || d < nearest) nearest = d;
        }
        s->lastMissDiff.store(nearest, std::memory_order_relaxed);
    }

    // Free member channel released longest ago; steal the oldest note if all are busy.
    int chosen = -1;
    uint64_t oldestRelease = UINT64_MAX;
    for (int ch = kFirstMemberChannel; ch <= kLastMemberChannel; ++ch) {
        if (!s->voices[ch].active && s->releasedAt[ch] < oldestRelease) {
            oldestRelease = s->releasedAt[ch];
            chosen = ch;
        }
    }
    if (chosen < 0) {
        uint64_t oldestStart = UINT64_MAX;
        for (int ch = kFirstMemberChannel; ch <= kLastMemberChannel; ++ch) {
            if (s->voices[ch].startedAt < oldestStart) {
                oldestStart = s->voices[ch].startedAt;
                chosen = ch;
            }
        }
        if (!s->voices[chosen].silent) sendMIDI1(now, 0x8, outChannel(chosen), s->voices[chosen].pitch, 0);
        s->setHeld(s->voices[chosen].pitch, false);
    }

    Voice &v = s->voices[chosen];
    v.active = true;
    v.inChannel = inChannel;
    v.pitch = pitch;
    v.startBeat = curve ? curve->start : beat;
    v.curve = curve;
    v.startedAt = ++s->counter;
    v.lastBend = -1;
    v.lastSlide = -1;
    v.lastPressure = -1;
    for (int &x : v.lastControl) x = -1;
    v.onTime = now;
    v.vibPhase = 0.0;
    v.vibLastSecs = 0.0;
    for (size_t &c : v.cursor) c = 0;
    v.silent = s->renderMode == 1 && ((curve && curve->rendered) || s->holding);
    s->setHeld(pitch, true);

    if (s->renderMode == 1) {
        // One channel: a rendered note plays from MPE+ Audio, not the synth
        if (v.silent) return;
        s->lead = chosen;
        const int out = s->renderOutCh;
        const bool expression = s->slideCC.load(std::memory_order_relaxed) >= 0;
        const bool slideDrawn = expression && curve && !curve->lanes[kLaneSlide].empty();
        const bool pressureDrawn = expression && curve && !curve->lanes[kLanePressure].empty();
        if (expression && !slideDrawn && s->slideDirty[out]) sendMIDI1(now, 0xB, out, s->slideCC.load(std::memory_order_relaxed), 64);
        if (expression && !pressureDrawn && s->pressureDirty[out]) sendMIDI1(now, 0xD, out, 0, 0);
        s->slideDirty[out] = slideDrawn;
        s->pressureDirty[out] = pressureDrawn;
        controlsHome(now, out, curve);
        updateVoice(now, chosen);
        sendMIDI1(now, 0x9, out, pitch, velocity);
        return;
    }

    // The channel's expression first, then the note (MPE: a note starts from its channel's current values).
    // A channel that last had a drawn Slide/Pressure goes back to neutral for a note without one.
    const bool slideDrawn = curve && !curve->lanes[kLaneSlide].empty();
    const bool pressureDrawn = curve && !curve->lanes[kLanePressure].empty();
    if (!slideDrawn && s->slideDirty[chosen]) sendMIDI1(now, 0xB, chosen, 74, 64);
    if (!pressureDrawn && s->pressureDirty[chosen]) sendMIDI1(now, 0xD, chosen, 0, 0);
    s->slideDirty[chosen] = slideDrawn;
    s->pressureDirty[chosen] = pressureDrawn;
    controlsHome(now, chosen, curve);
    updateVoice(now, chosen);             // bend (and slide/pressure) at the note's start
    sendMIDI1(now, 0x9, chosen, pitch, velocity);
}

void MPEdrawExtensionDSPKernel::noteOff(AUEventSampleTime now, int inChannel, int pitch, int velocity) {
    MPEdrawImpl *s = mImpl;
    for (int ch = kFirstMemberChannel; ch <= kLastMemberChannel; ++ch) {
        Voice &v = s->voices[ch];
        if (v.active && v.pitch == pitch && v.inChannel == inChannel) {
            if (!v.silent) sendMIDI1(now, 0x8, outChannel(ch), pitch, velocity);
            v.active = false;
            s->releasedAt[ch] = ++s->counter;
            s->setHeld(pitch, false);
            if (s->renderMode == 1 && s->lead == ch) chooseLead();
            return;
        }
    }
    // Unknown note (e.g. started before the plugin was loaded): pass it through.
    sendMIDI1(now, 0x8, inChannel, pitch, velocity);
}

int MPEdrawExtensionDSPKernel::outChannel(int voiceChannel) const {
    return (mImpl && mImpl->renderMode == 1) ? mImpl->renderOutCh : voiceChannel;
}

/// One-channel mode: the newest note still sounding (and not rendered) leads; it re-sends its values.
void MPEdrawExtensionDSPKernel::chooseLead() {
    MPEdrawImpl *s = mImpl;
    int best = -1;
    uint64_t newest = 0;
    for (int ch = kFirstMemberChannel; ch <= kLastMemberChannel; ++ch) {
        const Voice &v = s->voices[ch];
        if (v.active && !v.silent && v.startedAt >= newest) { newest = v.startedAt; best = ch; }
    }
    s->lead = best;
    if (best >= 0) {
        Voice &v = s->voices[best];
        v.lastBend = -1; v.lastSlide = -1; v.lastPressure = -1;
        for (int &x : v.lastControl) x = -1;
    }
}

/// Before a note on `out`: each control the channel last moved with a drawn line, and that this note doesn't draw,
/// goes back to its home value (no line = no effect).
void MPEdrawExtensionDSPKernel::controlsHome(AUEventSampleTime now, int out, const void *curveNote) {
    MPEdrawImpl *s = mImpl;
    const CurveNote *curve = static_cast<const CurveNote *>(curveNote);
    for (int k = 0; k < kControlCount; ++k) {
        const int cc = s->controlCC[k].load(std::memory_order_relaxed);
        if (cc < 0) { s->controlDirty[out][k] = false; continue; }
        const bool drawn = curve && !curve->lanes[kFirstControl + k].empty() && !(s->renderMode == 1 && k == kControlPan);
        if (!drawn && s->controlDirty[out][k]) sendMIDI1(now, 0xB, out, cc, s->controlHome[k].load(std::memory_order_relaxed));
        s->controlDirty[out][k] = drawn;
    }
}

/// Output layout changed: every channel's notes off and expression back to neutral.
void MPEdrawExtensionDSPKernel::allNotesOff(AUEventSampleTime time) {
    MPEdrawImpl *s = mImpl;
    for (int ch = 0; ch < 16; ++ch) {
        sendMIDI1(time, 0xB, ch, 123, 0);           // all notes off
        sendMIDI1(time, 0xE, ch, 0, 64);            // bend centre
        s->slideDirty[ch] = false;
        s->pressureDirty[ch] = false;
        for (int k = 0; k < kControlCount; ++k) s->controlDirty[ch][k] = false;
    }
    for (int ch = 0; ch < 16; ++ch) {
        Voice &v = s->voices[ch];
        if (v.active) s->setHeld(v.pitch, false);
        v.active = false;
        v.silent = false;
    }
    s->lead = -1;
}

void MPEdrawExtensionDSPKernel::sendWords(AUEventSampleTime time, const UInt32 *words, UInt32 wordCount, MIDIProtocolID protocol) {
    if (!mMIDIOutBlock) return;
    MIDIEventList list = {};
    MIDIEventPacket *packet = MIDIEventListInit(&list, protocol);
    MIDIEventListAdd(&list, sizeof(MIDIEventList), packet, 0, wordCount, words);
    mMIDIOutBlock(time, 0, &list);
}

void MPEdrawExtensionDSPKernel::sendMIDI1(AUEventSampleTime time, int status, int channel, int data1, int data2) {
    const UInt32 word = (0x2u << 28) | (UInt32(status & 0xF) << 20) | (UInt32(channel & 0xF) << 16)
                      | (UInt32(data1 & 0x7F) << 8) | UInt32(data2 & 0x7F);
    sendWords(time, &word, 1, kMIDIProtocol_1_0);
}

void MPEdrawExtensionDSPKernel::sendBend(AUEventSampleTime time, int channel, int value) {
    if (mImpl && value != kBendCenter) mImpl->diag[3].fetch_add(1, std::memory_order_relaxed);
    sendMIDI1(time, 0xE, channel, value & 0x7F, (value >> 7) & 0x7F);
}

// MARK: - UI thread

void MPEdrawExtensionDSPKernel::beginCurves() {
    if (!mImpl) mImpl = new MPEdrawImpl();
    delete mImpl->building;
    mImpl->building = new CurveSet();
}

void MPEdrawExtensionDSPKernel::addCurveNote(int pitch, double startBeat) {
    if (!mImpl || !mImpl->building) return;
    CurveNote n;
    n.pitch = pitch;
    n.start = startBeat;
    mImpl->building->notes.push_back(std::move(n));
}

void MPEdrawExtensionDSPKernel::addCurvePoint(double beatOffset, double semitones) {
    addLanePoint(kLanePitch, beatOffset, semitones);
}

void MPEdrawExtensionDSPKernel::addLanePoint(int lane, double beatOffset, double value) {
    if (!mImpl || !mImpl->building || mImpl->building->notes.empty() || lane < 0 || lane >= kLaneCount) return;
    mImpl->building->notes.back().lanes[lane].push_back(LanePoint{beatOffset, value});
}

void MPEdrawExtensionDSPKernel::setCurveVibrato(double rateHz, double depthSemis, double delaySec, double riseSec,
                                                double organic, uint32_t seed) {
    if (!mImpl || !mImpl->building || mImpl->building->notes.empty()) return;
    CurveNote &n = mImpl->building->notes.back();
    n.hasVibrato = depthSemis > 0.0;
    n.vibRate = std::clamp(rateHz, 0.5, 15.0);
    n.vibDepth = depthSemis;
    n.vibDelay = std::max(0.0, delaySec);
    n.vibRise = std::max(0.0, riseSec);
    n.vibOrganic = std::clamp(organic, 0.0, 1.0);
    n.seed = seed;
}

void MPEdrawExtensionDSPKernel::setCurveRendered(bool rendered) {
    if (!mImpl || !mImpl->building || mImpl->building->notes.empty()) return;
    mImpl->building->notes.back().rendered = rendered;
}

void MPEdrawExtensionDSPKernel::commitCurves() {
    MPEdrawImpl *s = mImpl;
    if (!s || !s->building) return;
    for (auto &n : s->building->notes) {
        for (auto &lane : n.lanes) {
            std::sort(lane.begin(), lane.end(), [](const LanePoint &a, const LanePoint &b) { return a.t < b.t; });
        }
    }
    s->diag[4].store(s->building->notes.size(), std::memory_order_relaxed);
    CurveSet *old = s->curves.exchange(s->building, std::memory_order_acq_rel);
    s->building = nullptr;

    // The render thread may still be reading an old set for a moment; free them after 2 s.
    const double now = CFAbsoluteTimeGetCurrent();
    if (old) s->retired.emplace_back(old, now);
    auto it = std::remove_if(s->retired.begin(), s->retired.end(), [now](const std::pair<CurveSet *, double> &r) {
        if (now - r.second > 2.0) { delete r.first; return true; }
        return false;
    });
    s->retired.erase(it, s->retired.end());
}

double MPEdrawExtensionDSPKernel::playheadBeat() const {
    return mImpl ? mImpl->playhead.load(std::memory_order_relaxed) : 0.0;
}

bool MPEdrawExtensionDSPKernel::transportIsPlaying() const {
    return mImpl ? mImpl->playing.load(std::memory_order_relaxed) : false;
}

uint64_t MPEdrawExtensionDSPKernel::heldPitchesLow() const {
    return mImpl ? mImpl->heldLo.load(std::memory_order_relaxed) : 0;
}

uint64_t MPEdrawExtensionDSPKernel::heldPitchesHigh() const {
    return mImpl ? mImpl->heldHi.load(std::memory_order_relaxed) : 0;
}

uint64_t MPEdrawExtensionDSPKernel::diagCounter(int which) const {
    if (!mImpl || which < 0 || which > 5) return 0;
    return mImpl->diag[which].load(std::memory_order_relaxed);
}

double MPEdrawExtensionDSPKernel::diagLastMissDiff() const {
    return mImpl ? mImpl->lastMissDiff.load(std::memory_order_relaxed) : -1.0;
}

double MPEdrawExtensionDSPKernel::diagLastNoteBeat() const {
    return mImpl ? mImpl->lastNoteBeat.load(std::memory_order_relaxed) : 0.0;
}

double MPEdrawExtensionDSPKernel::hostTempo() const {
    return mImpl ? mImpl->tempoOut.load(std::memory_order_relaxed) : 120.0;
}

uint32_t MPEdrawExtensionDSPKernel::velocityWriteIndex() const {
    return mImpl ? mImpl->velocityWrite.load(std::memory_order_acquire) : 0;
}

int MPEdrawExtensionDSPKernel::velocityPitch(uint32_t index) const {
    return mImpl ? mImpl->velocities[index & 255u].pitch.load(std::memory_order_relaxed) : 0;
}

double MPEdrawExtensionDSPKernel::velocityBeat(uint32_t index) const {
    return mImpl ? mImpl->velocities[index & 255u].beat.load(std::memory_order_relaxed) : 0.0;
}

int MPEdrawExtensionDSPKernel::velocityValue(uint32_t index) const {
    return mImpl ? mImpl->velocities[index & 255u].velocity.load(std::memory_order_relaxed) : 0;
}

uint32_t MPEdrawExtensionDSPKernel::controllerWriteIndex() const {
    return mImpl ? mImpl->controllerWrite.load(std::memory_order_acquire) : 0;
}

int MPEdrawExtensionDSPKernel::controllerNumber(uint32_t index) const {
    return mImpl ? mImpl->controllers[index & 511u].number.load(std::memory_order_relaxed) : 0;
}

double MPEdrawExtensionDSPKernel::controllerBeat(uint32_t index) const {
    return mImpl ? mImpl->controllers[index & 511u].beat.load(std::memory_order_relaxed) : 0.0;
}

int MPEdrawExtensionDSPKernel::controllerValue(uint32_t index) const {
    return mImpl ? mImpl->controllers[index & 511u].value.load(std::memory_order_relaxed) : 0;
}

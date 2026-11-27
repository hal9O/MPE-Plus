//
//  MPEdrawAudioKernel.mm
//  MPEdrawExtension
//
//  MPE+ Audio's engine: passes the synth's sound through and adds the passes the helper rendered,
//  placed by Logic's beat position. Real-time safe on the render thread (no locks, no allocation):
//  a new set of rendered segments is swapped in through an atomic pointer.
//

#import "MPEdrawExtensionDSPKernel.hpp"

#import <CoreFoundation/CoreFoundation.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdlib>
#include <cstring>
#include <utility>
#include <vector>

namespace {

struct AudioSegment {
    double startBeat = 0;
    int64_t frames = 0;
    std::vector<float> samples;     // interleaved stereo
};

struct AudioMix {
    double tempo = 120;
    double sampleRate = 48000;
    std::vector<AudioSegment> segments;   // sorted by start
    std::vector<AudioSegment> held;       // hardware synth busy recording: previews of the live notes, played too
    bool previewMode = false;             // every note from previews (the live notes too): `held` always plays
};

} // namespace

struct MPEdrawAudioImpl {
    // builder thread -> render
    std::atomic<AudioMix *> mix{nullptr};
    // A new set waits here until a quiet moment (nothing rendered sounding) or a stop: never swapped mid-note
    std::atomic<AudioMix *> pending{nullptr};
    std::atomic<AudioMix *> swappedOut{nullptr};     // render -> builder: the set it replaced (deleted later)
    std::atomic<int> applied{0};                     // sets swapped in so far (the UI writes what's playing)
    // builder thread only
    AudioMix *building = nullptr;
    std::vector<std::pair<AudioMix *, double>> retired;

    // host
    AUHostMusicalContextBlock context = nil;
    AUHostTransportStateBlock transport = nil;
    double sampleRate = 48000;
    AUAudioFrameCount maxFrames = 4096;
    std::vector<float> inL, inR;
    AudioBufferList *inList = nullptr;

    // render -> UI
    std::atomic<double> playhead{0};
    std::atomic<bool> playing{false};
    std::atomic<double> tempo{120};
    std::atomic<int> state{0};
    std::atomic<int> segmentCount{0};

    // Live sound of a hardware synth (helper -> ring -> here)
    std::atomic<const uint8_t *> ring{nullptr};
    std::atomic<int64_t> ringBytes{0};
    std::atomic<int64_t> renderOffset{0};
    std::atomic<bool> holdRenders{false};
    // Render thread only: an edit's new set of renders crossfading in over the previous one
    const AudioMix *fadeFrom = nullptr;
    int64_t fadeLeft = 0;
    int64_t fadeLen = 1;
    std::atomic<bool> silent{false};          // hardware synth initialising: nothing comes out of the track
    std::atomic<int> liveState{0};
    std::atomic<int64_t> liveDelay{0};
    std::atomic<int> liveJumps{0};              // live stream discontinuities (each one is a click): logged by the UI
    std::atomic<double> deviceLatency{0};
    // render thread only
    const uint8_t *readingRing = nullptr;
    int64_t readFrame = -1;
    int64_t delayFrames = 0;
    int64_t silentInputFrames = 1 << 30;        // frames since External Instrument last sent audio
    int64_t framesSeen = 0;                     // frames rendered so far (a clock for the underrun window)
    // Where playback is, in frames from beat 0, kept continuous from block to block: Logic's beat position per block
    // can be off by a few samples (tick rounding); placing the renders by it made them skip or repeat a few samples
    // at every block boundary (a gritty sound). Re-read from Logic only on a real jump (locate, loop, tempo change).
    double songFrame = 0;
    double songTempo = 0;
    AUAudioFrameCount songLast = 0;
    bool haveSong = false;
    int64_t lastUnderrun = -(int64_t(1) << 40);
    int64_t windowStart = 0;
    int underrunsInWindow = 0;

    void retire(AudioMix *old) {
        const double now = CFAbsoluteTimeGetCurrent();
        if (old) retired.emplace_back(old, now);
        auto it = std::remove_if(retired.begin(), retired.end(), [now](const std::pair<AudioMix *, double> &r) {
            if (now - r.second > 2.0) { delete r.first; return true; }
            return false;
        });
        retired.erase(it, retired.end());
    }
};

// Created once with the kernel; copies of the kernel (Swift passes it by value) share it.
MPEdrawAudioKernel::MPEdrawAudioKernel() : mImpl(new MPEdrawAudioImpl()) {}

MPEdrawAudioImpl *MPEdrawAudioKernel::ensure() const { return mImpl; }

void MPEdrawAudioKernel::allocate(double sampleRate, AUAudioFrameCount maxFrames) const {
    MPEdrawAudioImpl *s = ensure();
    s->sampleRate = sampleRate;
    s->maxFrames = std::max<AUAudioFrameCount>(maxFrames, 64);
    s->inL.assign(s->maxFrames, 0.0f);
    s->inR.assign(s->maxFrames, 0.0f);
    if (!s->inList) {
        s->inList = (AudioBufferList *)calloc(1, offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer) * 2);
    }
}

void MPEdrawAudioKernel::setMusicalContextBlock(AUHostMusicalContextBlock block) const { ensure()->context = block; }
void MPEdrawAudioKernel::setTransportStateBlock(AUHostTransportStateBlock block) const { ensure()->transport = block; }

AUInternalRenderBlock MPEdrawAudioKernel::renderBlock() const {
    MPEdrawAudioImpl *s = ensure();
    return ^AUAudioUnitStatus(AudioUnitRenderActionFlags *actionFlags, const AudioTimeStamp *timestamp,
                              AUAudioFrameCount frameCount, NSInteger outputBusNumber, AudioBufferList *outputData,
                              const AURenderEvent *realtimeEventListHead, AURenderPullInputBlock __unsafe_unretained pullInputBlock) {
        if (frameCount > s->maxFrames || !s->inList) return kAudioUnitErr_TooManyFramesToProcess;
        if (!pullInputBlock) return kAudioUnitErr_NoConnection;
        const UInt32 outBuffers = outputData->mNumberBuffers;
        const UInt32 inBuffers = std::max<UInt32>(1, std::min<UInt32>(outBuffers, 2));

        // 1. The synth's sound (pulled into our own buffers)
        AudioBufferList *in = s->inList;
        in->mNumberBuffers = inBuffers;
        for (UInt32 c = 0; c < inBuffers; ++c) {
            in->mBuffers[c].mNumberChannels = 1;
            in->mBuffers[c].mDataByteSize = UInt32(frameCount * sizeof(float));
            in->mBuffers[c].mData = (c == 0 ? s->inL.data() : s->inR.data());
        }
        AudioUnitRenderActionFlags pullFlags = 0;
        const AUAudioUnitStatus err = pullInputBlock(&pullFlags, timestamp, frameCount, 0, in);
        if (err != noErr) return err;
        for (UInt32 c = 0; c < outBuffers; ++c) {
            AudioBuffer &ob = outputData->mBuffers[c];
            const AudioBuffer &ib = in->mBuffers[std::min(c, inBuffers - 1)];
            if (ob.mData == nullptr) ob.mData = ib.mData;
            else if (ob.mData != ib.mData) std::memcpy(ob.mData, ib.mData, frameCount * sizeof(float));
            ob.mDataByteSize = UInt32(frameCount * sizeof(float));
        }

        // 1b. A hardware synth's live sound, unless External Instrument already brings it in (then its input isn't silent)
        bool inputHasSound = false;
        for (UInt32 c = 0; c < inBuffers && !inputHasSound; ++c) {
            const float *d = (const float *)in->mBuffers[c].mData;
            for (AUAudioFrameCount i = 0; i < frameCount; ++i) { if (std::fabs(d[i]) > 1e-7f) { inputHasSound = true; break; } }
        }
        s->silentInputFrames = inputHasSound ? 0 : std::min<int64_t>(s->silentInputFrames + frameCount, int64_t(1) << 30);
        s->framesSeen += int64_t(frameCount);
        const uint8_t *ring = s->ring.load(std::memory_order_acquire);
        if (ring != s->readingRing) { s->readingRing = ring; s->readFrame = -1; s->delayFrames = 0; }
        if (!ring) {
            s->liveState.store(0, std::memory_order_relaxed);
        } else {
            uint32_t magic, capacity; double rate, wall, latIn, latOut; uint32_t ioFrames;
            std::memcpy(&magic, ring, 4); std::memcpy(&capacity, ring + 12, 4); std::memcpy(&rate, ring + 16, 8);
            std::memcpy(&ioFrames, ring + 32, 4); std::memcpy(&wall, ring + 40, 8);
            std::memcpy(&latIn, ring + 48, 8); std::memcpy(&latOut, ring + 56, 8);
            const int64_t written = int64_t(__atomic_load_n((const uint64_t *)(ring + 24), __ATOMIC_ACQUIRE));
            const bool sane = magic == 0x4C45504DU && capacity >= 4096 && (capacity & (capacity - 1)) == 0
                && s->ringBytes.load(std::memory_order_relaxed) >= int64_t(64 + size_t(capacity) * 2 * sizeof(float));
            s->deviceLatency.store(latIn + latOut, std::memory_order_relaxed);
            if (!sane || written <= 0 || CFAbsoluteTimeGetCurrent() - wall > 0.5) {
                s->liveState.store(3, std::memory_order_relaxed);
                s->readFrame = -1;
            } else if (std::fabs(rate - s->sampleRate) > 0.5) {
                s->liveState.store(4, std::memory_order_relaxed);
            } else if (s->silentInputFrames < int64_t(2 * s->sampleRate)) {
                s->liveState.store(2, std::memory_order_relaxed);
                s->readFrame = -1;
            } else {
                // Keep `delayFrames` behind the helper; resync when too close (Logic asks further ahead: wait longer) or too far
                const int64_t minimum = std::max<int64_t>(2 * int64_t(frameCount), 2 * int64_t(ioFrames)) + 256;
                if (s->delayFrames < minimum) s->delayFrames = minimum;
                const int64_t ahead = written - s->readFrame;
                if (s->readFrame < 0 || ahead > s->delayFrames + std::max<int64_t>(4096, 4 * int64_t(frameCount))) {
                    if (s->readFrame >= 0) s->liveJumps.fetch_add(1, std::memory_order_relaxed);
                    s->readFrame = written - s->delayFrames;
                } else if (ahead < int64_t(frameCount)) {
                    // Caught up with the helper. A burst (Logic rendering ahead when playback starts) is a one-off:
                    // resync only. Underruns that keep coming (3 in 4 s, at least 0.25 s apart): wait a buffer longer.
                    const int64_t sr = int64_t(s->sampleRate);
                    if (s->framesSeen - s->windowStart > 4 * sr) { s->windowStart = s->framesSeen; s->underrunsInWindow = 0; }
                    if (s->framesSeen - s->lastUnderrun > sr / 4) { s->underrunsInWindow += 1; s->lastUnderrun = s->framesSeen; }
                    if (s->underrunsInWindow >= 3) {
                        s->delayFrames = std::min<int64_t>(s->delayFrames + int64_t(frameCount), minimum + 8192);
                        s->underrunsInWindow = 0;
                    }
                    s->readFrame = written - s->delayFrames;
                    s->liveJumps.fetch_add(1, std::memory_order_relaxed);
                }
                s->liveDelay.store(s->delayFrames, std::memory_order_relaxed);
                if (s->readFrame >= 0) {
                    const float *samples = (const float *)(ring + 64);
                    const int64_t mask = int64_t(capacity) - 1;
                    for (UInt32 c = 0; c < outBuffers; ++c) {
                        float *out = (float *)outputData->mBuffers[c].mData;
                        for (AUAudioFrameCount i = 0; i < frameCount; ++i) {
                            const size_t k = size_t((s->readFrame + int64_t(i)) & mask) * 2;
                            out[i] += outBuffers == 1 ? 0.5f * (samples[k] + samples[k + 1]) : samples[k + std::min<UInt32>(c, 1)];
                        }
                    }
                    s->readFrame += int64_t(frameCount);
                }
                s->liveState.store(1, std::memory_order_relaxed);
            }
        }

        // 2. Where Logic is
        double beat = 0.0, tempo = 120.0;
        bool moving = false, looping = false;
        double loopStart = 0.0, loopEnd = 0.0;
        if (s->context) {
            double t = 0.0, b = 0.0;
            if (s->context(&t, nullptr, nullptr, &b, nullptr, nullptr)) { if (t > 0.0) tempo = t; beat = b; }
        }
        if (s->transport) {
            AUHostTransportStateFlags flags = 0;
            if (s->transport(&flags, nullptr, &loopStart, &loopEnd)) {
                moving = (flags & AUHostTransportStateMoving) != 0;
                looping = (flags & AUHostTransportStateCycling) != 0;
            }
        }
        s->playhead.store(beat, std::memory_order_relaxed);
        s->playing.store(moving, std::memory_order_relaxed);
        s->tempo.store(tempo, std::memory_order_relaxed);
        {
            const double hostFrame = beat * s->sampleRate * 60.0 / tempo;
            const double expected = s->songFrame + double(s->songLast);
            if (!moving || !s->haveSong || tempo != s->songTempo || std::fabs(hostFrame - expected) > 256.0) {
                s->songFrame = std::floor(hostFrame + 0.5);
            } else {
                s->songFrame = expected;
            }
            s->haveSong = moving;
            s->songTempo = tempo;
            s->songLast = frameCount;
        }

        const bool holding = s->holdRenders.load(std::memory_order_relaxed);
        // The waiting set of renders becomes the playing one
        // `crossfade`: the previous set is kept and faded out over 40 ms (an edit, heard at once)
        auto takePending = [&](bool crossfade) -> bool {
            AudioMix *taken = s->pending.exchange(nullptr, std::memory_order_acq_rel);
            if (!taken) return false;
            AudioMix *old = s->mix.exchange(taken, std::memory_order_acq_rel);
            if (crossfade && old) {
                s->fadeFrom = old;
                s->fadeLen = s->fadeLeft = std::max<int64_t>(1, std::llround(0.04 * s->sampleRate));
            } else {
                AudioMix *unclaimed = s->swappedOut.exchange(old, std::memory_order_acq_rel);
                (void)unclaimed;        // the builder collects before every commit: there's never one left here
            }
            s->applied.fetch_add(1, std::memory_order_relaxed);
            return true;
        };
        // 2b. A new set of renders: swapped in when Logic is stopped, or in a quiet moment (nothing rendered sounding in
        // the old set nor the new one), so a preview never turns into its recording in the middle of a note
        if (AudioMix *next = s->pending.load(std::memory_order_acquire)) {
            // An edit (previews before and after: the same sound) is heard at once, crossfaded; a recording replacing
            // a preview waits for a quiet moment or the loop point
            const AudioMix *current = s->mix.load(std::memory_order_relaxed);
            const bool edit = moving && current && current->previewMode && next->previewMode && !s->fadeFrom
                && !s->swappedOut.load(std::memory_order_acquire)
                && std::fabs(current->sampleRate - next->sampleRate) < 0.5 && std::fabs(current->tempo - next->tempo) < 0.01;
            bool swap = !moving || edit;
            if (!swap) {
                const double fpb = s->sampleRate * 60.0 / tempo;
                const double shiftNow = double(s->renderOffset.load(std::memory_order_relaxed));
                // Quiet: nothing sounding now nor starting in the next 0.6 s (MPE+ has time to follow the switch)
                const double ahead = double(frameCount) + 0.6 * s->sampleRate;
                auto sounding = [&](const AudioMix *m) -> bool {
                    if (!m) return false;
                    for (int list = 0; list < ((holding || m->previewMode) ? 2 : 1); ++list) {
                        for (const AudioSegment &seg : (list == 0 ? m->segments : m->held)) {
                            const double offset = (seg.startBeat - beat) * fpb + shiftNow;
                            if (offset >= ahead) break;
                            if (offset + double(seg.frames) > 0) return true;
                        }
                    }
                    return false;
                };
                swap = !sounding(s->mix.load(std::memory_order_relaxed)) && !sounding(next);
            }
            if (swap) takePending(edit);
        }

        // Initialising (the synth's sound being sampled): the track is silent, the live sound included
        if (s->silent.load(std::memory_order_relaxed)) {
            for (UInt32 c = 0; c < outBuffers; ++c) {
                if (outputData->mBuffers[c].mData) memset(outputData->mBuffers[c].mData, 0, frameCount * sizeof(float));
            }
            return noErr;
        }

        // 3. The rendered passes on top
        const AudioMix *mix = s->mix.load(std::memory_order_acquire);
        bool playHeld = mix && (holding || mix->previewMode);
        // An edit crossfading in: the previous set fades out over a few ms (finished at once when stopped)
        auto finishFade = [&]() {
            if (!s->fadeFrom) return;
            if (s->swappedOut.load(std::memory_order_acquire)) return;      // the builder hasn't collected yet: next block
            AudioMix *unclaimed = s->swappedOut.exchange(const_cast<AudioMix *>(s->fadeFrom), std::memory_order_acq_rel);
            (void)unclaimed;
            s->fadeFrom = nullptr;
            s->fadeLeft = 0;
        };
        if (!moving && s->fadeFrom) { s->fadeLeft = 0; finishFade(); }
        const bool fadeOn = moving && s->fadeFrom && s->fadeLeft > 0;
        if (!mix || (mix->segments.empty() && (!playHeld || mix->held.empty()) && !fadeOn)) { s->state.store(0, std::memory_order_relaxed); return noErr; }
        if (std::fabs(mix->sampleRate - s->sampleRate) > 0.5 || std::fabs(mix->tempo - tempo) > 0.01) {
            s->state.store(2, std::memory_order_relaxed);      // rendered for another tempo / sample rate: wait for the new render
            return noErr;
        }
        s->state.store(1, std::memory_order_relaxed);
        if (!moving) return noErr;
        const double framesPerBeat = s->sampleRate * 60.0 / tempo;
        const double shift = double(s->renderOffset.load(std::memory_order_relaxed));   // later, with the live sound
        // Cycle on and this buffer crosses the loop point: frames from `wrapAt` on are the loop's start again
        int64_t wrapAt = int64_t(frameCount);
        if (looping && loopEnd > loopStart && beat < loopEnd) {
            const double toEnd = (loopEnd - beat) * framesPerBeat;
            if (toEnd < double(frameCount)) wrapAt = std::max<int64_t>(0, int64_t(std::floor(toEnd + 0.5)));
        }
        const double songBase = s->songFrame;
        const double loopStartFrame = std::floor(loopStart * framesPerBeat + 0.5);
        // After the loop point the next block continues from the loop's start
        if (wrapAt < int64_t(frameCount)) s->songFrame = loopStartFrame - double(wrapAt);
        const int64_t shiftFrames = int64_t(std::llround(shift));
        // Crossfade position of frame i of this buffer (0 = all the old set, 1 = all the new one)
        const int64_t fadeLen = std::max<int64_t>(1, s->fadeLen), fadeDone = fadeLen - s->fadeLeft;
        auto fadeAt = [&](int64_t i) -> float { return float(std::min<int64_t>(fadeLen, fadeDone + i)) / float(fadeLen); };
        // One set's segments over [partBegin, partEnd): gain 0 = full, 1 = fading in, 2 = fading out
        auto renderSet = [&](const AudioMix *m, bool withHeld, int64_t partBegin, int64_t partEnd, int64_t partFrame, int gain) {
            for (int list = 0; list < (withHeld ? 2 : 1); ++list) {
            for (const AudioSegment &seg : (list == 0 ? m->segments : m->held)) {
                const int64_t offset = int64_t(std::llround(seg.startBeat * framesPerBeat)) - partFrame + shiftFrames;
                if (offset >= partEnd) break;
                if (offset + seg.frames <= partBegin) continue;
                const int64_t i0 = std::max<int64_t>(partBegin, offset);
                const int64_t i1 = std::min<int64_t>(partEnd, offset + seg.frames);
                if (i1 <= i0) continue;
                const float *src = seg.samples.data();
                for (UInt32 c = 0; c < outBuffers; ++c) {
                    float *out = (float *)outputData->mBuffers[c].mData;
                    const size_t ch = std::min<UInt32>(c, 1);
                    for (int64_t i = i0; i < i1; ++i) {
                        const size_t k = size_t(i - offset) * 2;
                        float v = outBuffers == 1 ? 0.5f * (src[k] + src[k + 1]) : src[k + ch];
                        if (gain == 1) v *= fadeAt(i); else if (gain == 2) v *= 1.0f - fadeAt(i);
                        out[i] += v;
                    }
                    if (outBuffers == 1) break;
                }
            }
            }
        };
        for (int part = 0; part < 2; ++part) {
        const int64_t partBegin = part == 0 ? 0 : wrapAt, partEnd = part == 0 ? wrapAt : int64_t(frameCount);
        if (partEnd <= partBegin) continue;
        // Cycle: the loop starting again is a clean point to switch to a new set of renders (a recording replacing
        // a preview in a loop that never goes quiet would otherwise wait until Logic stops)
        if (part == 1 && !s->fadeFrom && s->pending.load(std::memory_order_acquire) && takePending(false)) {
            mix = s->mix.load(std::memory_order_acquire);
            if (!mix || std::fabs(mix->sampleRate - s->sampleRate) > 0.5 || std::fabs(mix->tempo - tempo) > 0.01) break;
            playHeld = holding || mix->previewMode;
        }
        // Song frame at frame 0 of this buffer, as seen by this part (continuous, integer)
        const int64_t partFrame = int64_t(part == 0 ? songBase : loopStartFrame - double(wrapAt));
        renderSet(mix, playHeld, partBegin, partEnd, partFrame, fadeOn ? 1 : 0);
        if (fadeOn) {
            const AudioMix *old = s->fadeFrom;
            renderSet(old, holding || old->previewMode, partBegin, partEnd, partFrame, 2);
        }
        }
        if (fadeOn) {
            s->fadeLeft -= int64_t(frameCount);
            if (s->fadeLeft <= 0) { s->fadeLeft = 0; finishFade(); }
        } else if (s->fadeFrom) {
            finishFade();
        }
        return noErr;
    };
}

// MARK: - Builder thread

void MPEdrawAudioKernel::beginMix(double tempo, double sampleRate) const {
    MPEdrawAudioImpl *s = ensure();
    delete s->building;
    s->building = new AudioMix();
    s->building->tempo = tempo;
    s->building->sampleRate = sampleRate;
}

void MPEdrawAudioKernel::addSegment(double startBeat, const float *interleavedStereo, int64_t frames) const {
    MPEdrawAudioImpl *s = ensure();
    if (!s->building || !interleavedStereo || frames <= 0) return;
    AudioSegment seg;
    seg.startBeat = startBeat;
    seg.frames = frames;
    seg.samples.assign(interleavedStereo, interleavedStereo + size_t(frames) * 2);
    s->building->segments.push_back(std::move(seg));
}

void MPEdrawAudioKernel::addHeldSegment(double startBeat, const float *interleavedStereo, int64_t frames) const {
    MPEdrawAudioImpl *s = ensure();
    if (!s->building || !interleavedStereo || frames <= 0) return;
    AudioSegment seg;
    seg.startBeat = startBeat;
    seg.frames = frames;
    seg.samples.assign(interleavedStereo, interleavedStereo + size_t(frames) * 2);
    s->building->held.push_back(std::move(seg));
}

void MPEdrawAudioKernel::commitMix() const {
    MPEdrawAudioImpl *s = ensure();
    if (!s->building) return;
    std::sort(s->building->segments.begin(), s->building->segments.end(),
              [](const AudioSegment &a, const AudioSegment &b) { return a.startBeat < b.startBeat; });
    std::sort(s->building->held.begin(), s->building->held.end(),
              [](const AudioSegment &a, const AudioSegment &b) { return a.startBeat < b.startBeat; });
    s->segmentCount.store(int(s->building->segments.size()), std::memory_order_relaxed);
    // Waits for a quiet moment (see the render block); a set that never got its turn is replaced
    s->retire(s->swappedOut.exchange(nullptr, std::memory_order_acq_rel));
    AudioMix *unapplied = s->pending.exchange(s->building, std::memory_order_acq_rel);
    s->building = nullptr;
    s->retire(unapplied);
}

void MPEdrawAudioKernel::clearMix() const {
    // An empty set, swapped in like any other (at a quiet moment)
    MPEdrawAudioImpl *s = ensure();
    const double tempo = s->tempo.load(std::memory_order_relaxed);
    beginMix(tempo, s->sampleRate);
    commitMix();
}

void MPEdrawAudioKernel::setPreviewMode(bool on) const {
    MPEdrawAudioImpl *s = ensure();
    if (s->building) s->building->previewMode = on;
}

int MPEdrawAudioKernel::appliedMixes() const { return mImpl ? mImpl->applied.load(std::memory_order_relaxed) : 0; }

double MPEdrawAudioKernel::playheadBeat() const { return mImpl ? mImpl->playhead.load(std::memory_order_relaxed) : 0.0; }
bool MPEdrawAudioKernel::transportIsPlaying() const { return mImpl ? mImpl->playing.load(std::memory_order_relaxed) : false; }
double MPEdrawAudioKernel::hostTempo() const { return mImpl ? mImpl->tempo.load(std::memory_order_relaxed) : 120.0; }
double MPEdrawAudioKernel::sampleRate() const { return mImpl ? mImpl->sampleRate : 48000.0; }
int MPEdrawAudioKernel::mixState() const { return mImpl ? mImpl->state.load(std::memory_order_relaxed) : 0; }
int MPEdrawAudioKernel::segmentCount() const { return mImpl ? mImpl->segmentCount.load(std::memory_order_relaxed) : 0; }

void MPEdrawAudioKernel::setLiveRing(const void *base, int64_t bytes) const {
    MPEdrawAudioImpl *s = ensure();
    s->ringBytes.store(base ? bytes : 0, std::memory_order_relaxed);
    s->ring.store((const uint8_t *)base, std::memory_order_release);
    if (!base) s->liveState.store(0, std::memory_order_relaxed);
}
void MPEdrawAudioKernel::setHoldRenders(bool hold) const { ensure()->holdRenders.store(hold, std::memory_order_relaxed); }
void MPEdrawAudioKernel::setSilent(bool silent) const { ensure()->silent.store(silent, std::memory_order_relaxed); }
void MPEdrawAudioKernel::setRenderOffset(int64_t frames) const { ensure()->renderOffset.store(frames, std::memory_order_relaxed); }
int MPEdrawAudioKernel::liveState() const { return mImpl ? mImpl->liveState.load(std::memory_order_relaxed) : 0; }
int MPEdrawAudioKernel::liveJumps() const { return mImpl ? mImpl->liveJumps.load(std::memory_order_relaxed) : 0; }
int64_t MPEdrawAudioKernel::liveDelayFrames() const { return mImpl ? mImpl->liveDelay.load(std::memory_order_relaxed) : 0; }
double MPEdrawAudioKernel::liveDeviceLatency() const { return mImpl ? mImpl->deviceLatency.load(std::memory_order_relaxed) : 0; }

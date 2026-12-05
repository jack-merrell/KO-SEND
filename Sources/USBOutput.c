#include "USBOutput.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

enum { ringFrames = 32768, usbChannels = 4 };

struct DDStream {
    float samples[ringFrames][2];
    _Atomic(uint64_t) writeIndex;
    _Atomic(uint64_t) readIndex;
    _Atomic(double) targetRate;
    _Atomic(double) beatOrigin;
    _Atomic(double) beatInterval;
    _Atomic(bool) following;
    _Atomic(bool) waitingForBeat;
    _Atomic(bool) playing;
    _Atomic(bool) finished;
    OSStatus status;
    // The render callback alone owns the fractional cursor and rate ramp.
    double fraction;
    double rate;
    double rampTarget;
    double rateStep;
    uint32_t rampRemaining;
};

enum { captureFrames = 262144, signalPrerollFrames = 2048 };

struct DDCapture {
    float samples[captureFrames][2];
    _Atomic(uint64_t) writeIndex;
    _Atomic(uint64_t) readIndex;
    _Atomic(bool) enabled;
    _Atomic(uint64_t) pauseState;
    _Atomic(uint64_t) replaceFrame;
    _Atomic(bool) waitingForSignal;
    _Atomic(float) inputPeak;
    float signalEnergy;
    uint32_t signalFrames;
    uint32_t signalWindow;
    uint32_t prerollCount;
    float preroll[signalPrerollFrames][2];
    _Atomic(bool) inFlight;
    _Atomic(OSStatus) status;
};

struct DDPad {
    uint32_t frames;
    double sampleRate;
    _Atomic(uint64_t) command;
    _Atomic(uint64_t) renderedCommand;
    _Atomic(float) progress;
    // Cursor and applied revision belong to the output render thread.
    uint64_t applied;
    double cursor;
    float samples[][2];
};

struct DDOutput {
    AudioUnit unit;
    double sampleRate;
    uint32_t channelCount;
    bool separatesDecks;
    DDCapture *capture;
    uint32_t inputChannels;
    uint32_t inputCapacity;
    float *inputSamples;
    _Atomic(DDStream *) streams[2];
    _Atomic(DDPad *) pads[DDMaximumPads];
    _Atomic(unsigned int) padChannel;
    _Atomic(float) padLevel;
    _Atomic(uint64_t) renderEpoch;
};

DDStream *DDStreamCreate(void) {
    DDStream *stream = calloc(1, sizeof(DDStream));
    if (stream) {
        atomic_init(&stream->writeIndex, 0);
        atomic_init(&stream->readIndex, 0);
        atomic_init(&stream->targetRate, 1.0);
        atomic_init(&stream->beatOrigin, 0.0);
        atomic_init(&stream->beatInterval, 0.0);
        atomic_init(&stream->following, false);
        atomic_init(&stream->waitingForBeat, false);
        atomic_init(&stream->playing, false);
        atomic_init(&stream->finished, false);
    }
    return stream;
}

void DDStreamDestroy(DDStream *stream) {
    free(stream);
}

uint32_t DDStreamWritableFrames(DDStream *stream) {
    uint64_t written = atomic_load_explicit(&stream->writeIndex, memory_order_relaxed);
    uint64_t read = atomic_load_explicit(&stream->readIndex, memory_order_acquire);
    return (uint32_t)(ringFrames - (written - read));
}

void DDStreamWrite(DDStream *stream, const float *samples, uint32_t frames, uint32_t channels) {
    uint64_t written = atomic_load_explicit(&stream->writeIndex, memory_order_relaxed);
    for (uint32_t frame = 0; frame < frames; ++frame) {
        float *destination = stream->samples[(written + frame) % ringFrames];
        destination[0] = samples[frame * channels];
        destination[1] = samples[frame * channels + channels - 1];
    }
    atomic_store_explicit(&stream->writeIndex, written + frames, memory_order_release);
}

void DDStreamFinish(DDStream *stream, OSStatus status) {
    stream->status = status;
    atomic_store_explicit(&stream->finished, true, memory_order_release);
}

void DDStreamSetPlaying(DDStream *stream, bool playing) {
    atomic_store_explicit(&stream->playing, playing, memory_order_release);
    if (!playing) atomic_store_explicit(&stream->waitingForBeat, false, memory_order_release);
}

void DDStreamSetRate(DDStream *stream, double rate) {
    if (rate >= 0.25 && rate <= 4.0) {
        atomic_store_explicit(&stream->targetRate, rate, memory_order_relaxed);
    }
}

void DDStreamSetBeatGrid(DDStream *stream, double originFrames, double intervalFrames) {
    atomic_store_explicit(&stream->beatOrigin, originFrames, memory_order_relaxed);
    atomic_store_explicit(&stream->beatInterval, intervalFrames, memory_order_release);
}

void DDStreamSetFollowing(DDStream *stream, bool following) {
    atomic_store_explicit(&stream->following, following, memory_order_release);
    if (!following) atomic_store_explicit(&stream->waitingForBeat, false, memory_order_release);
}

void DDStreamQueueBeatStart(DDStream *stream) {
    atomic_store_explicit(&stream->waitingForBeat, true, memory_order_release);
}

bool DDStreamIsWaitingForBeat(DDStream *stream) {
    return atomic_load_explicit(&stream->waitingForBeat, memory_order_acquire);
}

uint64_t DDStreamPlayedFrames(DDStream *stream) {
    return atomic_load_explicit(&stream->readIndex, memory_order_acquire);
}

bool DDStreamDrained(DDStream *stream, OSStatus *status) {
    if (!atomic_load_explicit(&stream->finished, memory_order_acquire)) return false;
    if (atomic_load_explicit(&stream->writeIndex, memory_order_relaxed) != DDStreamPlayedFrames(stream)) return false;
    *status = stream->status;
    return true;
}

static bool renderDeck(DDStream *stream, float *left, float *right, uint32_t stride,
                       uint32_t frames, float gain, uint32_t rampFrames, double target) {
    if (!stream || !atomic_load_explicit(&stream->playing, memory_order_acquire)) return false;
    if (stream->rate == 0) {
        stream->rate = target;
        stream->rampTarget = target;
    } else if (target != stream->rampTarget) {
        stream->rampTarget = target;
        stream->rateStep = (target - stream->rate) / rampFrames;
        stream->rampRemaining = rampFrames;
    }

    uint64_t read = atomic_load_explicit(&stream->readIndex, memory_order_relaxed);
    bool finished = atomic_load_explicit(&stream->finished, memory_order_acquire);
    uint64_t written = atomic_load_explicit(&stream->writeIndex, memory_order_acquire);
    uint32_t frame = 0;
    for (; frame < frames && read < written; ++frame) {
        uint64_t available = written - read;
        double advance = stream->fraction + stream->rate;
        if (!finished && (advance > (double)available || (available < 2 && stream->fraction > 0))) break;

        const float *sample = stream->samples[read % ringFrames];
        const float *next = available > 1 ? stream->samples[(read + 1) % ringFrames] : sample;
        float fraction = (float)stream->fraction;
        float sampleL = sample[0] + fraction * (next[0] - sample[0]);
        float sampleR = sample[1] + fraction * (next[1] - sample[1]);
        if (right) {
            left[frame * stride] += sampleL * gain;
            right[frame * stride] += sampleR * gain;
        } else {
            left[frame * stride] += (sampleL + sampleR) * gain;
        }

        uint64_t whole = (uint64_t)advance;
        read += whole < available ? whole : available;
        stream->fraction = read == written ? 0 : advance - (double)whole;
        if (stream->rampRemaining) {
            stream->rate += stream->rateStep;
            if (--stream->rampRemaining == 0) stream->rate = stream->rampTarget;
        }
    }
    atomic_store_explicit(&stream->readIndex, read, memory_order_release);
    return frame != 0;
}

static uint32_t outputChannels(AudioBufferList *buffers, uint32_t frames, uint32_t channelCount, float *channels[usbChannels]) {
    if (buffers->mNumberBuffers == 1) {
        AudioBuffer *buffer = &buffers->mBuffers[0];
        if (buffer->mNumberChannels != channelCount || !buffer->mData ||
            buffer->mDataByteSize < (size_t)frames * channelCount * sizeof(float)) return 0;
        float *samples = buffer->mData;
        for (unsigned int channel = 0; channel < channelCount; ++channel) {
            channels[channel] = samples + channel;
        }
        return channelCount;
    }

    if (buffers->mNumberBuffers != channelCount) return 0;
    for (unsigned int channel = 0; channel < channelCount; ++channel) {
        AudioBuffer *buffer = &buffers->mBuffers[channel];
        if (buffer->mNumberChannels != 1 || !buffer->mData ||
            buffer->mDataByteSize < (size_t)frames * sizeof(float)) return 0;
        channels[channel] = buffer->mData;
    }
    return 1;
}

static bool beatPhase(DDStream *stream, double *interval, double *phase) {
    if (!stream || !atomic_load_explicit(&stream->playing, memory_order_acquire) ||
        DDStreamIsWaitingForBeat(stream)) return false;
    uint64_t read = atomic_load_explicit(&stream->readIndex, memory_order_relaxed);
    if (read == atomic_load_explicit(&stream->writeIndex, memory_order_acquire)) return false;

    *interval = atomic_load_explicit(&stream->beatInterval, memory_order_acquire);
    if (*interval <= 0) return false;
    double origin = atomic_load_explicit(&stream->beatOrigin, memory_order_relaxed);
    *phase = ((double)read + stream->fraction - origin) / *interval;
    return true;
}

static double renderRate(DDStream *stream, DDStream *master, double sampleRate) {
    if (!stream) return 1.0;
    bool following = atomic_load_explicit(&stream->following, memory_order_acquire);
    double base = atomic_load_explicit(&stream->targetRate, memory_order_relaxed);
    if (!following) return base;

    double interval, phase, masterInterval, masterPhase;
    if (!beatPhase(stream, &interval, &phase) || !beatPhase(master, &masterInterval, &masterPhase)) {
        return base;
    }

    // Measure the shortest beat error in wall-clock time, then bend speed to
    // close it. Both cursors are sampled before either deck renders this slice.
    double error = remainder(masterPhase - phase, 1.0) * interval / (sampleRate * base);
    if (fabs(error) < 0.002) return base;
    double bend = fmax(-0.14, fmin(0.14, error / 0.30));
    return fmax(0.25, fmin(4.0, base * (1 + bend)));
}

// Match renderDeck's source advance, including a tempo ramp already in progress.
static double predictedAdvance(DDStream *stream, double target, uint32_t rampFrames, uint32_t frames) {
    if (stream->rate == 0) return target * frames;
    bool retarget = target != stream->rampTarget;
    uint32_t remaining = retarget ? rampFrames : stream->rampRemaining;
    double step = retarget ? (target - stream->rate) / rampFrames : stream->rateStep;
    double ramped = remaining < frames ? remaining : frames;
    return ramped * stream->rate + step * ramped * (ramped - 1) / 2 + (frames - ramped) * target;
}

static uint32_t beatStartOffset(DDStream *stream, DDStream *master, double masterRate,
                                uint32_t rampFrames, uint32_t frames) {
    if (!stream || !DDStreamIsWaitingForBeat(stream)) return 0;

    double interval, phase;
    if (!beatPhase(master, &interval, &phase)) {
        // A master that stops while the follower is armed can't provide a beat.
        atomic_store_explicit(&stream->waitingForBeat, false, memory_order_release);
        return 0;
    }

    double fraction = phase - floor(phase);
    double distance = fraction * interval <= predictedAdvance(master, masterRate, rampFrames, 1)
        ? 0 : (1 - fraction) * interval;
    if (predictedAdvance(master, masterRate, rampFrames, frames) < distance) return frames;

    uint32_t first = 0, last = frames;
    while (first < last) {
        uint32_t middle = first + (last - first) / 2;
        if (predictedAdvance(master, masterRate, rampFrames, middle) < distance) first = middle + 1;
        else last = middle;
    }
    if (first < frames) atomic_store_explicit(&stream->waitingForBeat, false, memory_order_release);
    return first;
}

static bool renderPads(DDOutput *output, float **channels, uint32_t stride, uint32_t frames) {
    DDPad *voices[DDMaximumPads];
    uint64_t commands[DDMaximumPads];
    unsigned int playing = 0;
    for (unsigned int slot = 0; slot < DDMaximumPads; slot++) {
        DDPad *pad = atomic_load_explicit(&output->pads[slot], memory_order_seq_cst);
        if (!pad) continue;
        uint64_t command = atomic_load(&pad->command);
        if (!(command & 1)) continue;
        if (command != pad->applied) {
            pad->applied = command;
            pad->cursor = 0;
        }
        voices[playing] = pad;
        commands[playing++] = command;
    }
    if (!playing) return false;

    bool mono = output->channelCount == 1;
    unsigned int pair = output->separatesDecks ? atomic_load(&output->padChannel) * 2 : 0;
    float gain = atomic_load(&output->padLevel);
    for (uint32_t frame = 0; frame < frames; frame++) {
        float left = 0, right = 0;
        for (unsigned int i = 0; i < playing; i++) {
            DDPad *pad = voices[i];
            uint32_t index = (uint32_t)pad->cursor;
            if (index >= pad->frames) continue;
            uint32_t next = index + 1 < pad->frames ? index + 1 : index;
            float fraction = (float)(pad->cursor - index);
            left += pad->samples[index][0] + fraction * (pad->samples[next][0] - pad->samples[index][0]);
            right += pad->samples[index][1] + fraction * (pad->samples[next][1] - pad->samples[index][1]);
            pad->cursor += pad->sampleRate / output->sampleRate;
        }
        // Limit the added signal to the headroom left by the existing deck audio.
        float *l = &channels[pair][frame * stride];
        *l += fminf(fmaxf((mono ? (left + right) * 0.5f : left) * gain, fminf(0, -1 - *l)), fmaxf(0, 1 - *l));
        if (!mono) {
            float *r = &channels[pair + 1][frame * stride];
            *r += fminf(fmaxf(right * gain, fminf(0, -1 - *r)), fmaxf(0, 1 - *r));
        }
    }

    for (unsigned int i = 0; i < playing; i++) {
        DDPad *pad = voices[i];
        atomic_store_explicit(&pad->progress, (float)fmin(1, pad->cursor / pad->frames), memory_order_relaxed);
        atomic_store_explicit(&pad->renderedCommand, commands[i], memory_order_release);
        if (pad->cursor < pad->frames) continue;
        uint64_t expected = commands[i];
        // An in-flight render cannot cancel a more recent trigger.
        atomic_compare_exchange_strong(&pad->command, &expected, expected & ~UINT64_C(1));
    }
    return true;
}

static OSStatus render(void *context, AudioUnitRenderActionFlags *flags,
                       const AudioTimeStamp *timestamp, UInt32 bus, UInt32 frames,
                       AudioBufferList *buffers) {
    (void)timestamp;
    (void)bus;
    DDOutput *output = context;
    bool supplied = false;

    if (buffers) {
        for (UInt32 index = 0; index < buffers->mNumberBuffers; ++index) {
            AudioBuffer *buffer = &buffers->mBuffers[index];
            if (buffer->mData) memset(buffer->mData, 0, buffer->mDataByteSize);
        }

        float *channels[usbChannels];
        uint32_t stride = outputChannels(buffers, frames, output->channelCount, channels);
        if (stride) {
            bool discrete = output->separatesDecks;
            bool mono = output->channelCount == 1;
            // Give the shared output room for two full-level decks. Mono also folds each stereo pair.
            float gain = discrete ? 1.0f : (mono ? 0.25f : 0.5f);
            uint32_t rampFrames = (uint32_t)fmax(1, output->sampleRate * 0.04);
            DDStream *streams[2] = {
                atomic_load_explicit(&output->streams[0], memory_order_seq_cst),
                atomic_load_explicit(&output->streams[1], memory_order_seq_cst)
            };
            double rates[2] = {
                renderRate(streams[0], streams[1], output->sampleRate),
                renderRate(streams[1], streams[0], output->sampleRate)
            };
            uint32_t offsets[2] = {
                beatStartOffset(streams[0], streams[1], rates[1], rampFrames, frames),
                beatStartOffset(streams[1], streams[0], rates[0], rampFrames, frames)
            };
            for (unsigned int deck = 0; deck < 2; ++deck) {
                uint32_t offset = offsets[deck];
                if (offset >= frames) continue;
                unsigned int pair = discrete ? deck * 2 : 0;
                float *left = channels[pair] + offset * stride;
                float *right = mono ? NULL : channels[pair + 1] + offset * stride;
                if (renderDeck(streams[deck], left, right, stride, frames - offset, gain, rampFrames, rates[deck])) {
                    supplied = true;
                }
            }
            if (renderPads(output, channels, stride, frames)) supplied = true;
        }
    }
    if (!supplied) *flags |= kAudioUnitRenderAction_OutputIsSilence;
    atomic_fetch_add_explicit(&output->renderEpoch, 1, memory_order_seq_cst);
    return noErr;
}

DDCapture *DDCaptureCreate(void) {
    DDCapture *capture = calloc(1, sizeof(*capture));
    if (capture) {
        atomic_init(&capture->writeIndex, 0);
        atomic_init(&capture->readIndex, 0);
        atomic_init(&capture->enabled, false);
        atomic_init(&capture->pauseState, 0);
        atomic_init(&capture->replaceFrame, UINT64_MAX);
        atomic_init(&capture->waitingForSignal, false);
        atomic_init(&capture->inputPeak, 0);
        atomic_init(&capture->inFlight, false);
        atomic_init(&capture->status, noErr);
    }
    return capture;
}

void DDCaptureDestroy(DDCapture *capture) { free(capture); }

void DDCaptureStart(DDCapture *capture) {
    // The previous writer has finished draining before a new take can start.
    atomic_store(&capture->readIndex, atomic_load(&capture->writeIndex));
    atomic_store(&capture->status, noErr);
    atomic_store(&capture->pauseState, 0);
    atomic_store(&capture->replaceFrame, UINT64_MAX);
    atomic_store(&capture->waitingForSignal, false);
    capture->prerollCount = 0;
    atomic_store(&capture->enabled, true);
}

void DDCaptureStop(DDCapture *capture) { atomic_store(&capture->enabled, false); }
bool DDCaptureIsEnabled(DDCapture *capture) { return atomic_load(&capture->enabled); }
bool DDCaptureIsWriting(DDCapture *capture) { return atomic_load(&capture->inFlight); }
OSStatus DDCaptureStatus(DDCapture *capture) { return atomic_load(&capture->status); }

uint32_t DDCaptureRead(DDCapture *capture, float *left, float *right, uint32_t capacity) {
    uint64_t read = atomic_load_explicit(&capture->readIndex, memory_order_relaxed);
    uint64_t available = atomic_load_explicit(&capture->writeIndex, memory_order_acquire) - read;
    uint32_t count = available < capacity ? (uint32_t)available : capacity;
    for (uint32_t i = 0; i < count; i++) {
        const float *frame = capture->samples[(read + i) % captureFrames];
        left[i] = frame[0];
        if (right) right[i] = frame[1];
    }
    atomic_store_explicit(&capture->readIndex, read + count, memory_order_release);
    return count;
}

void DDCaptureSetPaused(DDCapture *capture, bool paused) {
    // The control thread advances the revision each time it changes the pause gate.
    uint64_t next = (atomic_load(&capture->pauseState) + 2) & ~UINT64_C(1);
    atomic_store(&capture->pauseState, next | paused);
}

uint64_t DDCapturePauseRevision(DDCapture *capture) {
    uint64_t state = atomic_load(&capture->pauseState);
    return (state & 1) ? state : 0;
}

void DDCaptureSetReplaceFrame(DDCapture *capture, uint64_t frame) {
    atomic_store(&capture->replaceFrame, frame);
}

uint64_t DDCaptureTakeReplaceFrame(DDCapture *capture) {
    return atomic_exchange(&capture->replaceFrame, UINT64_MAX);
}

void DDCaptureArmSignal(DDCapture *capture, uint32_t analysisFrames) {
    // Configured before starting the input tap. Only the producer updates these counters.
    capture->signalEnergy = 0;
    capture->signalFrames = 0;
    atomic_store(&capture->inputPeak, 0);
    capture->signalWindow = analysisFrames ? analysisFrames : 1;
    capture->prerollCount = 0;
    atomic_store(&capture->waitingForSignal, true);
}

bool DDCaptureWaitingForSignal(DDCapture *capture) { return atomic_load(&capture->waitingForSignal); }

void DDCaptureStartWithoutSignal(DDCapture *capture) { atomic_store(&capture->waitingForSignal, false); }
float DDCaptureInputPeak(DDCapture *capture) { return atomic_load(&capture->inputPeak); }

static bool captureDetectedSignal(DDCapture *capture, const float *left, const float *right, uint32_t frames) {
    const float minimumMeanSquare = 0.00000631f; // −52 dBFS RMS
    float peakEnergy = 0;
    bool heardSignal = false;
    for (uint32_t i = 0; i < frames; i++) {
        float energy = left[i] * left[i];
        if (right) energy = fmaxf(energy, right[i] * right[i]);
        peakEnergy = fmaxf(peakEnergy, energy);
        capture->signalEnergy += energy;
        if (++capture->signalFrames == capture->signalWindow) {
            float mean = capture->signalEnergy / capture->signalFrames;
            capture->signalEnergy = 0;
            capture->signalFrames = 0;
            if (mean >= minimumMeanSquare) heardSignal = true;
        }
    }
    atomic_store(&capture->inputPeak, sqrtf(peakEnergy));
    if (heardSignal) atomic_store(&capture->waitingForSignal, false);
    return heardSignal;
}

void DDCapturePush(DDCapture *capture, const float *left, const float *right, uint32_t frames) {
    atomic_store(&capture->inFlight, true);
    if (!atomic_load(&capture->enabled) || DDCapturePauseRevision(capture) != 0) goto done;

    if (DDCaptureWaitingForSignal(capture) && !captureDetectedSignal(capture, left, right, frames)) {
        // Keep one previous input slice so an onset between buffers survives the gate.
        uint32_t count = frames < signalPrerollFrames ? frames : signalPrerollFrames;
        for (uint32_t i = 0; i < count; i++) {
            uint32_t source = frames - count + i;
            capture->preroll[i][0] = left[source];
            capture->preroll[i][1] = right ? right[source] : 0;
        }
        capture->prerollCount = count;
        goto done;
    }

    uint64_t write = atomic_load_explicit(&capture->writeIndex, memory_order_relaxed);
    uint64_t read = atomic_load_explicit(&capture->readIndex, memory_order_acquire);
    uint32_t lead = capture->prerollCount;
    if (frames + lead <= captureFrames - (write - read)) {
        for (uint32_t i = 0; i < lead; i++) {
            float *destination = capture->samples[(write + i) % captureFrames];
            destination[0] = capture->preroll[i][0];
            destination[1] = capture->preroll[i][1];
        }
        capture->prerollCount = 0;
        for (uint32_t i = 0; i < frames; i++) {
            float *destination = capture->samples[(write + lead + i) % captureFrames];
            destination[0] = left[i];
            destination[1] = right ? right[i] : 0;
        }
        atomic_store_explicit(&capture->writeIndex, write + lead + frames, memory_order_release);
    } else {
        atomic_store(&capture->status, kAudioUnitErr_TooManyFramesToProcess);
        DDCaptureStop(capture);
    }
done:
    atomic_store(&capture->inFlight, false);
}

static OSStatus captureInput(void *context, AudioUnitRenderActionFlags *flags,
                             const AudioTimeStamp *time, UInt32 bus, UInt32 frames, AudioBufferList *unused) {
    DDOutput *output = context;
    DDCapture *capture = output->capture;
    atomic_store(&capture->inFlight, true);
    if (!atomic_load(&capture->enabled)) goto done;

    OSStatus status = kAudioUnitErr_TooManyFramesToProcess;
    if (frames <= output->inputCapacity) {
        AudioBufferList input = { .mNumberBuffers = 1, .mBuffers = {{
            .mNumberChannels = output->inputChannels,
            .mDataByteSize = frames * output->inputChannels * sizeof(float),
            .mData = output->inputSamples
        }} };
        status = AudioUnitRender(output->unit, flags, time, 1, frames, &input);
        if (status == noErr && (!input.mBuffers[0].mData ||
                               input.mBuffers[0].mDataByteSize != frames * output->inputChannels * sizeof(float))) {
            status = kAudioUnitErr_FormatNotSupported;
        }
        if (status == noErr) {
            uint64_t write = atomic_load_explicit(&capture->writeIndex, memory_order_relaxed);
            uint64_t read = atomic_load_explicit(&capture->readIndex, memory_order_acquire);
            if (frames <= captureFrames - (write - read)) {
                const float *samples = input.mBuffers[0].mData;
                for (uint32_t i = 0; i < frames; i++) {
                    float *destination = capture->samples[(write + i) % captureFrames];
                    // EP–136 USB Multi returns its stereo main mix on input channels 1–2.
                    destination[0] = samples[i * output->inputChannels];
                    destination[1] = samples[i * output->inputChannels + 1];
                }
                atomic_store_explicit(&capture->writeIndex, write + frames, memory_order_release);
            } else {
                status = kAudioUnitErr_TooManyFramesToProcess;
            }
        }
    }
    if (status != noErr) {
        atomic_store(&capture->status, status);
        DDCaptureStop(capture);
    }
done:
    atomic_store(&capture->inFlight, false);
    return noErr;
}

static OSStatus configureInput(DDOutput *output, AudioStreamBasicDescription format) {
    UInt32 enabled = 1;
    OSStatus status = AudioUnitSetProperty(output->unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input,
                                           1, &enabled, sizeof(enabled));
    if (status != noErr) return status;
    format.mChannelsPerFrame = output->inputChannels;
    format.mFormatFlags = kAudioFormatFlagsNativeFloatPacked;
    format.mBytesPerFrame = output->inputChannels * sizeof(float);
    format.mBytesPerPacket = format.mBytesPerFrame;
    status = AudioUnitSetProperty(output->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output,
                                  1, &format, sizeof(format));
    if (status != noErr) return status;
    UInt32 size = sizeof(output->inputCapacity);
    status = AudioUnitGetProperty(output->unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global,
                                  0, &output->inputCapacity, &size);
    if (status != noErr) return status;
    output->inputCapacity = output->inputCapacity < 4096 ? 4096 : output->inputCapacity;
    output->inputSamples = calloc((size_t)output->inputCapacity * output->inputChannels, sizeof(float));
    if (!output->inputSamples) return kAudio_MemFullError;
    AURenderCallbackStruct callback = { .inputProc = captureInput, .inputProcRefCon = output };
    return AudioUnitSetProperty(output->unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global,
                                0, &callback, sizeof(callback));
}

OSStatus DDOutputCreate(double sampleRate, uint32_t channelCount, bool separatesDecks,
                        uint32_t inputChannels, DDCapture *capture, DDOutput **destination) {
    *destination = NULL;
    if (channelCount != 1 && channelCount != 2 && channelCount != usbChannels) return kAudio_ParamError;
    if (separatesDecks && channelCount != usbChannels) return kAudio_ParamError;
    AudioComponentDescription description = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_RemoteIO,
        .componentManufacturer = kAudioUnitManufacturer_Apple
    };
    AudioComponent component = AudioComponentFindNext(NULL, &description);
    if (!component) return kAudio_ParamError;

    DDOutput *output = calloc(1, sizeof(DDOutput));
    if (!output) return kAudio_MemFullError;
    output->sampleRate = sampleRate;
    output->channelCount = channelCount;
    output->separatesDecks = separatesDecks;
    output->capture = capture;
    output->inputChannels = inputChannels;
    atomic_init(&output->streams[0], NULL);
    atomic_init(&output->streams[1], NULL);
    for (unsigned int slot = 0; slot < DDMaximumPads; slot++) atomic_init(&output->pads[slot], NULL);
    atomic_init(&output->padChannel, 0);
    atomic_init(&output->padLevel, 0.25f);
    atomic_init(&output->renderEpoch, 0);
    OSStatus status = AudioComponentInstanceNew(component, &output->unit);
    if (status != noErr) goto fail;

    AudioStreamBasicDescription format = {
        .mSampleRate = sampleRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
        .mBytesPerPacket = sizeof(float),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = sizeof(float),
        .mChannelsPerFrame = channelCount,
        .mBitsPerChannel = 8 * sizeof(float)
    };
    status = AudioUnitSetProperty(output->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input,
                                  0, &format, sizeof(format));
    if (status != noErr) {
        format.mFormatFlags = kAudioFormatFlagsNativeFloatPacked;
        format.mBytesPerPacket = channelCount * sizeof(float);
        format.mBytesPerFrame = channelCount * sizeof(float);
        status = AudioUnitSetProperty(output->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input,
                                      0, &format, sizeof(format));
        if (status != noErr) goto fail;
    }

    AURenderCallbackStruct callback = { .inputProc = render, .inputProcRefCon = output };
    status = AudioUnitSetProperty(output->unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input,
                                  0, &callback, sizeof(callback));
    if (status != noErr) goto fail;

    if (capture) {
        if (inputChannels < 2) {
            status = kAudioUnitErr_FormatNotSupported;
            goto fail;
        }
        status = configureInput(output, format);
        if (status != noErr) goto fail;
    }
    status = AudioUnitInitialize(output->unit);
    if (status != noErr) goto fail;
    *destination = output;
    return noErr;

fail:
    DDOutputDestroy(output);
    return status;
}

OSStatus DDOutputStart(DDOutput *output) {
    AudioStreamBasicDescription hardware = {0};
    UInt32 size = sizeof(hardware);
    OSStatus status = AudioUnitGetProperty(output->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output,
                                           0, &hardware, &size);
    if (status != noErr) return status;
    if (hardware.mChannelsPerFrame < output->channelCount ||
        (output->channelCount == usbChannels && hardware.mChannelsPerFrame != usbChannels) ||
        fabs(hardware.mSampleRate - output->sampleRate) > 1) {
        return kAudioUnitErr_FormatNotSupported;
    }
    if (output->capture) {
        size = sizeof(hardware);
        status = AudioUnitGetProperty(output->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input,
                                      1, &hardware, &size);
        if (status != noErr) return status;
        if (hardware.mChannelsPerFrame != output->inputChannels ||
            fabs(hardware.mSampleRate - output->sampleRate) > 1) return kAudioUnitErr_FormatNotSupported;
    }
    return AudioOutputUnitStart(output->unit);
}

OSStatus DDOutputStop(DDOutput *output) {
    return AudioOutputUnitStop(output->unit);
}

void DDOutputDestroy(DDOutput *output) {
    if (!output) return;
    if (output->unit) {
        AudioOutputUnitStop(output->unit);
        AudioUnitUninitialize(output->unit);
        AudioComponentInstanceDispose(output->unit);
    }
    free(output->inputSamples);
    free(output);
}

uint64_t DDOutputSetStream(DDOutput *output, unsigned int deck, DDStream *stream) {
    atomic_store_explicit(&output->streams[deck], stream, memory_order_seq_cst);
    return DDOutputRenderEpoch(output);
}

uint64_t DDOutputRenderEpoch(DDOutput *output) {
    return atomic_load_explicit(&output->renderEpoch, memory_order_seq_cst);
}


DDPad *DDPadCreate(const float *left, const float *right, uint32_t frames, double sampleRate) {
    if (!left || !frames || !isfinite(sampleRate) || sampleRate <= 0) return NULL;
    DDPad *pad = calloc(1, sizeof(*pad) + (size_t)frames * sizeof(pad->samples[0]));
    if (!pad) return NULL;
    atomic_init(&pad->command, 0);
    atomic_init(&pad->renderedCommand, 0);
    atomic_init(&pad->progress, 0);
    pad->frames = frames;
    pad->sampleRate = sampleRate;
    for (uint32_t frame = 0; frame < frames; frame++) {
        pad->samples[frame][0] = left[frame];
        pad->samples[frame][1] = right ? right[frame] : left[frame];
    }
    return pad;
}

void DDPadDestroy(DDPad *pad) { free(pad); }

void DDPadTrigger(DDPad *pad) {
    uint64_t previous = atomic_load(&pad->command);
    atomic_store(&pad->command, (previous + 2) | 1);
}

void DDPadStop(DDPad *pad) { atomic_fetch_and(&pad->command, ~UINT64_C(1)); }
bool DDPadIsPlaying(DDPad *pad) { return (atomic_load(&pad->command) & 1) != 0; }

float DDPadPlaybackProgress(DDPad *pad) {
    uint64_t command = atomic_load(&pad->command);
    if (!(command & 1) || atomic_load_explicit(&pad->renderedCommand, memory_order_acquire) != command) return 0;
    return atomic_load_explicit(&pad->progress, memory_order_relaxed);
}

uint64_t DDOutputSetPad(DDOutput *output, unsigned int slot, DDPad *pad) {
    if (slot < DDMaximumPads) atomic_store_explicit(&output->pads[slot], pad, memory_order_seq_cst);
    return DDOutputRenderEpoch(output);
}

void DDOutputSetPadMix(DDOutput *output, unsigned int channel, float level) {
    atomic_store(&output->padChannel, channel == 1 ? 1 : 0);
    atomic_store(&output->padLevel, fminf(1, fmaxf(0, level)));
}

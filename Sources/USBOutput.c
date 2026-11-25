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

struct DDOutput {
    AudioUnit unit;
    double sampleRate;
    uint32_t channelCount;
    _Atomic(DDStream *) streams[2];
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
            bool discrete = output->channelCount == usbChannels;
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
        }
    }
    if (!supplied) *flags |= kAudioUnitRenderAction_OutputIsSilence;
    atomic_fetch_add_explicit(&output->renderEpoch, 1, memory_order_seq_cst);
    return noErr;
}

OSStatus DDOutputCreate(double sampleRate, uint32_t channelCount, DDOutput **destination) {
    *destination = NULL;
    if (channelCount != 1 && channelCount != 2 && channelCount != usbChannels) return kAudio_ParamError;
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
    atomic_init(&output->streams[0], NULL);
    atomic_init(&output->streams[1], NULL);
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
    bool discrete = output->channelCount == usbChannels;
    if (hardware.mChannelsPerFrame < output->channelCount ||
        (discrete && hardware.mChannelsPerFrame != usbChannels) ||
        fabs(hardware.mSampleRate - output->sampleRate) > 1) {
        return kAudioUnitErr_FormatNotSupported;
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
    free(output);
}

uint64_t DDOutputSetStream(DDOutput *output, unsigned int deck, DDStream *stream) {
    atomic_store_explicit(&output->streams[deck], stream, memory_order_seq_cst);
    return DDOutputRenderEpoch(output);
}

uint64_t DDOutputRenderEpoch(DDOutput *output) {
    return atomic_load_explicit(&output->renderEpoch, memory_order_seq_cst);
}

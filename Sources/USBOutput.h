#ifndef USBOutput_h
#define USBOutput_h

#include <AudioToolbox/AudioToolbox.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct DDStream DDStream;
typedef struct DDOutput DDOutput;

DDStream *DDStreamCreate(void);
void DDStreamDestroy(DDStream *stream);
uint32_t DDStreamWritableFrames(DDStream *stream);
void DDStreamWrite(DDStream *stream, const float *samples, uint32_t frames, uint32_t channels);
void DDStreamFinish(DDStream *stream, OSStatus status);
void DDStreamSetPlaying(DDStream *stream, bool playing);
void DDStreamSetRate(DDStream *stream, double rate);
void DDStreamSetBeatGrid(DDStream *stream, double originFrames, double intervalFrames);
void DDStreamSetFollowing(DDStream *stream, bool following);
void DDStreamQueueBeatStart(DDStream *stream);
bool DDStreamIsWaitingForBeat(DDStream *stream);
uint64_t DDStreamPlayedFrames(DDStream *stream);
bool DDStreamDrained(DDStream *stream, OSStatus *status);

OSStatus DDOutputCreate(double sampleRate, uint32_t channelCount, DDOutput **output);
OSStatus DDOutputStart(DDOutput *output);
OSStatus DDOutputStop(DDOutput *output);
void DDOutputDestroy(DDOutput *output);

// Keep the outgoing stream alive until the render epoch advances past the returned value.
uint64_t DDOutputSetStream(DDOutput *output, unsigned int deck, DDStream *stream);
uint64_t DDOutputRenderEpoch(DDOutput *output);

#endif

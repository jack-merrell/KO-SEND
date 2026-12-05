#ifndef USBOutput_h
#define USBOutput_h

#include <AudioToolbox/AudioToolbox.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct DDStream DDStream;
typedef struct DDOutput DDOutput;
typedef struct DDCapture DDCapture;
typedef struct DDPad DDPad;
enum { DDMaximumPads = 6 };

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

OSStatus DDOutputCreate(double sampleRate, uint32_t channelCount, bool separatesDecks, uint32_t inputChannels, DDCapture *capture, DDOutput **output);
DDCapture *DDCaptureCreate(void);
void DDCaptureDestroy(DDCapture *capture);
void DDCaptureStart(DDCapture *capture);
void DDCaptureStop(DDCapture *capture);
void DDCaptureSetPaused(DDCapture *capture, bool paused);
uint64_t DDCapturePauseRevision(DDCapture *capture);
void DDCaptureSetReplaceFrame(DDCapture *capture, uint64_t frame);
uint64_t DDCaptureTakeReplaceFrame(DDCapture *capture);
void DDCaptureArmSignal(DDCapture *capture, uint32_t analysisFrames);
bool DDCaptureWaitingForSignal(DDCapture *capture);
void DDCaptureStartWithoutSignal(DDCapture *capture);
float DDCaptureInputPeak(DDCapture *capture);
void DDCapturePush(DDCapture *capture, const float *left, const float *right, uint32_t frames);
bool DDCaptureIsEnabled(DDCapture *capture);
bool DDCaptureIsWriting(DDCapture *capture);
OSStatus DDCaptureStatus(DDCapture *capture);
uint32_t DDCaptureRead(DDCapture *capture, float *left, float *right, uint32_t capacity);

OSStatus DDOutputStart(DDOutput *output);
OSStatus DDOutputStop(DDOutput *output);
void DDOutputDestroy(DDOutput *output);

// Keep the outgoing stream alive until the render epoch advances past the returned value.
uint64_t DDOutputSetStream(DDOutput *output, unsigned int deck, DDStream *stream);
DDPad *DDPadCreate(const float *left, const float *right, uint32_t frames, double sampleRate);
void DDPadDestroy(DDPad *pad);
void DDPadTrigger(DDPad *pad);
void DDPadStop(DDPad *pad);
bool DDPadIsPlaying(DDPad *pad);
float DDPadPlaybackProgress(DDPad *pad);
uint64_t DDOutputSetPad(DDOutput *output, unsigned int slot, DDPad *pad);
void DDOutputSetPadMix(DDOutput *output, unsigned int channel, float level);
uint64_t DDOutputRenderEpoch(DDOutput *output);

#endif

#pragma once

#include <AudioToolbox/AudioToolbox.h>
#include <atomic>
#include <cstdint>
#include <cstring>
#include <ctime>
#include <new>

// The shared Opus/jitter engine's subset of AAudio, backed by Core Audio.
using aaudio_result_t = int32_t;
using aaudio_format_t = int32_t;
using aaudio_data_callback_result_t = int32_t;
constexpr int AAUDIO_OK = 0, AAUDIO_CALLBACK_RESULT_CONTINUE = 0;
constexpr int AAUDIO_DIRECTION_INPUT = 1, AAUDIO_DIRECTION_OUTPUT = 0;
constexpr int AAUDIO_FORMAT_PCM_FLOAT = 1, AAUDIO_FORMAT_PCM_I16 = 2;
constexpr int AAUDIO_PERFORMANCE_MODE_NONE = 0, AAUDIO_PERFORMANCE_MODE_LOW_LATENCY = 1;
constexpr int AAUDIO_SHARING_MODE_SHARED = 0, AAUDIO_CONTENT_TYPE_MUSIC = 0;
constexpr int AAUDIO_USAGE_MEDIA = 0, AAUDIO_INPUT_PRESET_VOICE_COMMUNICATION = 0;

struct AAudioStream;
using DataCallback = aaudio_data_callback_result_t (*)(AAudioStream*, void*, void*, int32_t);
using ErrorCallback = void (*)(AAudioStream*, void*, aaudio_result_t);
struct AAudioStreamBuilder
{
    int32_t direction = AAUDIO_DIRECTION_OUTPUT;
    int32_t sampleRate = 48000;
    int32_t channels = 2;
    aaudio_format_t format = AAUDIO_FORMAT_PCM_FLOAT;
    DataCallback data = nullptr;
    ErrorCallback error = nullptr;
    void* context = nullptr;
};
struct AAudioStream
{
    AAudioStreamBuilder cfg;
    AudioQueueRef queue = nullptr;
    AudioQueueBufferRef buffers[3]{};
    uint32_t bytesPerFrame = 0;
    int32_t framesPerBuffer = 0;
    std::atomic<bool> running{false};
    std::atomic<int64_t> written{0};
};

inline int32_t AAudio_createStreamBuilder(AAudioStreamBuilder** b)
{
    *b = new (std::nothrow) AAudioStreamBuilder;
    return *b ? AAUDIO_OK : -1;
}
inline void AAudioStreamBuilder_delete(AAudioStreamBuilder* b) { delete b; }
inline void AAudioStreamBuilder_setDirection(AAudioStreamBuilder* b, int32_t v) { b->direction = v; }
inline void AAudioStreamBuilder_setSampleRate(AAudioStreamBuilder* b, int32_t v) { b->sampleRate = v; }
inline void AAudioStreamBuilder_setChannelCount(AAudioStreamBuilder* b, int32_t v) { b->channels = v; }
inline void AAudioStreamBuilder_setFormat(AAudioStreamBuilder* b, aaudio_format_t v) { b->format = v; }
inline void AAudioStreamBuilder_setSharingMode(AAudioStreamBuilder*, int32_t) {}
inline void AAudioStreamBuilder_setPerformanceMode(AAudioStreamBuilder*, int32_t) {}
inline void AAudioStreamBuilder_setDataCallback(AAudioStreamBuilder* b, DataCallback fn, void* ctx)
{
    b->data = fn;
    b->context = ctx;
}
inline void AAudioStreamBuilder_setErrorCallback(AAudioStreamBuilder* b, ErrorCallback fn, void*) { b->error = fn; }

inline void OsmiumAudioQueueOutput(void* ctx, AudioQueueRef queue, AudioQueueBufferRef buffer)
{
    auto* s = static_cast<AAudioStream*>(ctx);
    if (!s->running.load()) return;
    s->cfg.data(s, s->cfg.context, buffer->mAudioData, s->framesPerBuffer);
    buffer->mAudioDataByteSize = buffer->mAudioDataBytesCapacity;
    const OSStatus status = AudioQueueEnqueueBuffer(queue, buffer, 0, nullptr);
    if (status == noErr) s->written.fetch_add(s->framesPerBuffer);
    else if (s->running.load() && s->cfg.error) s->cfg.error(s, s->cfg.context, status);
}

inline void OsmiumAudioQueueInput(void* ctx, AudioQueueRef queue, AudioQueueBufferRef buffer,
                                  const AudioTimeStamp*, UInt32, const AudioStreamPacketDescription*)
{
    auto* s = static_cast<AAudioStream*>(ctx);
    if (!s->running.load()) return;
    s->cfg.data(s, s->cfg.context, buffer->mAudioData, buffer->mAudioDataByteSize / s->bytesPerFrame);
    if (s->running.load()) AudioQueueEnqueueBuffer(queue, buffer, 0, nullptr);
}

inline int32_t AAudioStreamBuilder_openStream(const AAudioStreamBuilder* b, AAudioStream** out)
{
    *out = nullptr;
    auto* s = new (std::nothrow) AAudioStream;
    if (!s) return -1;
    s->cfg = *b;
    s->framesPerBuffer = b->sampleRate / 100;
    const bool isFloat = b->format == AAUDIO_FORMAT_PCM_FLOAT;
    s->bytesPerFrame = (isFloat ? sizeof(float) : sizeof(int16_t)) * b->channels;
    AudioStreamBasicDescription fmt{};
    fmt.mSampleRate = b->sampleRate;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagIsPacked | (isFloat ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger);
    fmt.mBytesPerPacket = fmt.mBytesPerFrame = s->bytesPerFrame;
    fmt.mFramesPerPacket = 1;
    fmt.mChannelsPerFrame = b->channels;
    fmt.mBitsPerChannel = isFloat ? 32 : 16;
    OSStatus status = b->direction == AAUDIO_DIRECTION_INPUT
        ? AudioQueueNewInput(&fmt, OsmiumAudioQueueInput, s, nullptr, nullptr, 0, &s->queue)
        : AudioQueueNewOutput(&fmt, OsmiumAudioQueueOutput, s, nullptr, nullptr, 0, &s->queue);
    for (auto& buffer : s->buffers)
    {
        if (status != noErr) break;
        status = AudioQueueAllocateBuffer(s->queue, s->framesPerBuffer * s->bytesPerFrame, &buffer);
    }
    if (status != noErr)
    {
        if (s->queue) AudioQueueDispose(s->queue, true);
        delete s;
        return status;
    }
    *out = s;
    return AAUDIO_OK;
}

inline int32_t AAudioStream_requestStart(AAudioStream* s)
{
    for (auto* buffer : s->buffers)
    {
        if (s->cfg.direction == AAUDIO_DIRECTION_OUTPUT)
        {
            buffer->mAudioDataByteSize = buffer->mAudioDataBytesCapacity;
            std::memset(buffer->mAudioData, 0, buffer->mAudioDataByteSize);
        }
        const OSStatus status = AudioQueueEnqueueBuffer(s->queue, buffer, 0, nullptr);
        if (status != noErr) return status;
        if (s->cfg.direction == AAUDIO_DIRECTION_OUTPUT) s->written.fetch_add(s->framesPerBuffer);
    }
    s->running.store(true);
    const OSStatus status = AudioQueueStart(s->queue, nullptr);
    if (status != noErr) s->running.store(false);
    return status;
}
inline void AAudioStream_requestStop(AAudioStream* s)
{
    s->running.store(false);
    AudioQueueStop(s->queue, true);
}
inline void AAudioStream_close(AAudioStream* s)
{
    s->running.store(false);
    AudioQueueDispose(s->queue, true);
    delete s;
}
inline int32_t AAudioStream_getFramesPerBurst(AAudioStream* s) { return s->framesPerBuffer; }
inline int32_t AAudioStream_getBufferCapacityInFrames(AAudioStream* s) { return 3 * s->framesPerBuffer; }
inline int32_t AAudioStream_getBufferSizeInFrames(AAudioStream* s) { return AAudioStream_getBufferCapacityInFrames(s); }
inline int32_t AAudioStream_setBufferSizeInFrames(AAudioStream* s, int32_t) { return AAudioStream_getBufferSizeInFrames(s); }
inline int64_t AAudioStream_getFramesWritten(AAudioStream* s) { return s->written.load(); }
inline int32_t AAudioStream_getTimestamp(AAudioStream* s, clockid_t clock, int64_t* frame, int64_t* nano)
{
    AudioTimeStamp stamp{};
    if (AudioQueueGetCurrentTime(s->queue, nullptr, &stamp, nullptr) != noErr ||
        !(stamp.mFlags & kAudioTimeStampSampleTimeValid) || !(stamp.mSampleTime >= 0.0)) return -1;
    timespec now{};
    if (clock_gettime(clock, &now) != 0) return -1;
    *frame = static_cast<int64_t>(stamp.mSampleTime);
    *nano = static_cast<int64_t>(now.tv_sec) * 1000000000 + now.tv_nsec;
    return AAUDIO_OK;
}

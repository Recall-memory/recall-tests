#include <AudioToolbox/AudioToolbox.h>
#include <string.h>

static void fill(void *context, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    memset(buffer->mAudioData, 0, buffer->mAudioDataBytesCapacity);
    buffer->mAudioDataByteSize = buffer->mAudioDataBytesCapacity;
    AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
}

int main(void) {
    AudioStreamBasicDescription format = {
        .mSampleRate = 48000,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
        .mBytesPerPacket = 2,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 2,
        .mChannelsPerFrame = 1,
        .mBitsPerChannel = 16,
    };
    AudioQueueRef queue;
    if (AudioQueueNewOutput(&format, fill, NULL, NULL, NULL, 0, &queue) != noErr) return 1;
    for (int index = 0; index < 3; index++) {
        AudioQueueBufferRef buffer;
        if (AudioQueueAllocateBuffer(queue, 9600, &buffer) != noErr) return 1;
        fill(NULL, queue, buffer);
    }
    if (AudioQueueStart(queue, NULL) != noErr) return 1;
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 20, false);
    AudioQueueDispose(queue, true);
    return 0;
}

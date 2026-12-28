// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// The imitated Core Audio of the driver, and two things more: a program that asks a device for its streams
// gets numbers that it can ask in turn, as in the real one. The driver itself knows them by other numbers.
// And it notes how long the blocks should be that a program wants. Its own always have the same length.
#include "cardstandin.h"
#include <CoreAudio/AudioServerPlugIn.h>

// The headers are already here, so only its own two functions get another name.
#define AudioObjectGetPropertyData standInGetPropertyData
#define AudioObjectGetPropertyDataSize standInGetPropertyDataSize
#define AudioObjectSetPropertyData standInSetPropertyData
OSStatus standInSetPropertyData(AudioObjectID object, const AudioObjectPropertyAddress *a,
                                UInt32 qualifierSize, const void *qualifier, UInt32 size, const void *value);
OSStatus standInGetPropertyData(AudioObjectID object, const AudioObjectPropertyAddress *a,
                                UInt32 qualifierSize, const void *qualifier, UInt32 *size, void *room);
OSStatus standInGetPropertyDataSize(AudioObjectID object, const AudioObjectPropertyAddress *a,
                                    UInt32 qualifierSize, const void *qualifier, UInt32 *size);
#include "../../../Driver/Tests/StandIn/standin.c"
#undef AudioObjectGetPropertyData
#undef AudioObjectGetPropertyDataSize
#undef AudioObjectSetPropertyData

static _Atomic UInt32 gWantedFrames;
UInt32 standInWantedFrames(void) { return atomic_load(&gWantedFrames); }

OSStatus AudioObjectSetPropertyData(AudioObjectID object, const AudioObjectPropertyAddress *a,
                                    UInt32 qualifierSize, const void *qualifier, UInt32 size,
                                    const void *value) {
    if (a->mSelector != kAudioDevicePropertyBufferFrameSize)
        return standInSetPropertyData(object, a, qualifierSize, qualifier, size, value);
    if (size != sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
    atomic_store(&gWantedFrames, *(const UInt32 *)value);
    return 0;
}

/// `false`: this is not about streams. Otherwise `status` is the answer.
static bool askForStreams(AudioObjectID object, const AudioObjectPropertyAddress *a, UInt32 *size, void *room,
                          OSStatus *status) {
    if (a->mSelector != kAudioDevicePropertyStreams) return false;
    UInt32 part;
    pthread_mutex_lock(&gBolt);
    const bool isDevice = deviceOf(object, &part) && part == 0;
    pthread_mutex_unlock(&gBolt);
    const AudioObjectID both[] = {object + 1, object + 2};   // see `inDriver`
    const AudioObjectID *first = a->mScope == O ? both + 1 : both;
    const UInt32 count = a->mScope == G ? 2 : 1;
    *status = isDevice ? give(size, room, first, count * 4) : kAudioHardwareBadObjectError;
    return true;
}

OSStatus AudioObjectGetPropertyData(AudioObjectID object, const AudioObjectPropertyAddress *a,
                                    UInt32 qualifierSize, const void *qualifier, UInt32 *size, void *room) {
    OSStatus status;
    if (askForStreams(object, a, size, room, &status)) return status;
    if (a->mSelector == kAudioDevicePropertyBufferFrameSizeRange) {
        const AudioValueRange range = {16, 4096};
        return give(size, room, &range, sizeof(range));
    }
    return standInGetPropertyData(object, a, qualifierSize, qualifier, size, room);
}
OSStatus AudioObjectGetPropertyDataSize(AudioObjectID object, const AudioObjectPropertyAddress *a,
                                        UInt32 qualifierSize, const void *qualifier, UInt32 *size) {
    OSStatus status;
    if (askForStreams(object, a, size, NULL, &status)) return status;
    if (a->mSelector == kAudioDevicePropertyBufferFrameSizeRange) {
        *size = sizeof(AudioValueRange);
        return 0;
    }
    return standInGetPropertyDataSize(object, a, qualifierSize, qualifier, size);
}

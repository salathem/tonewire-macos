// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// An imitated Core Audio. It loads our real driver and plays the audio system for it. A program notices no
// difference: this file brings the functions that would otherwise come from Core Audio, under the same names.
// It has no real device, and it cannot reach one: a program with this file in it does not link Core Audio at
// all.
//
// It only imitates what a program needs for our two devices. The sound runs without real-time priority, so it
// sometimes comes too late. That is on purpose: then the driver must give silence, and never anything wrong.
#include "standin.h"
#include <Block.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum { DEVICES = 32, BLOCKS = 8, LISTENERS = 64, FRAMES = 512 };
enum { G = kAudioObjectPropertyScopeGlobal };
enum { I = kAudioObjectPropertyScopeInput, O = kAudioObjectPropertyScopeOutput };
enum { READ = kAudioServerPlugInIOOperationReadInput, WRITE = kAudioServerPlugInIOOperationWriteMix };

/// The numbers a program sees. Each device has four: itself, its input and its output.
enum { PLUGIN = 500, FIRST = 1000, STEP = 4 };

typedef struct {
    bool isThere, isRunning;
    AudioDeviceIOBlock block;
    UInt32 client;   // our driver knows it under this number
} Entry;

/// Each device that appears gets a place and a number that no other one had before, like in the real one.
typedef struct {
    bool exists;
    AudioObjectID inDriver, streams[2];
    UInt32 channels;
    /// Protects everything below, and the channels. Whoever holds it stops the sound of this device.
    pthread_mutex_t sound;
    bool hasThread, isInterrupted;
    /// How fast the device runs, from the last two points that it has named.
    double ticksPerFrame;
    Entry entries[BLOCKS];
} Device;
static Device gDevices[DEVICES];
static UInt32 gCount;

/// Protects the list of devices and the listeners.
static pthread_mutex_t gBolt;
static struct {
    bool isThere;
    AudioObjectID object;
    AudioObjectPropertyAddress address;
    dispatch_queue_t queue;
    AudioObjectPropertyListenerBlock block;
} gListeners[LISTENERS];

static AudioServerPlugInDriverRef T;   // our driver
#define CALL(what, ...) ((*T)->what(T, ##__VA_ARGS__))
#define ADDRESS(what) (AudioObjectPropertyAddress){what, G, 0}
/// Here the audio system does what the driver wants, one thing after the other.
static dispatch_queue_t gQueue;
static CFMutableDictionaryRef gStorage;
static bool gIsLoading;
static double gTicksPerFrame;

static char gMistake[300];
#define MISTAKE(...) do { if (!gMistake[0]) snprintf(gMistake, sizeof gMistake, __VA_ARGS__); } while (0)

// MARK: - Devices

static Device *deviceOf(AudioObjectID object, UInt32 *part) {
    const UInt32 i = (object - FIRST) / STEP;
    *part = (object - FIRST) % STEP;
    return object >= FIRST && i < gCount && *part < 3 && gDevices[i].exists ? &gDevices[i] : NULL;
}
static AudioObjectID numberOf(const Device *device) {
    return FIRST + STEP * (AudioObjectID)(device - gDevices);
}

/// Tells everybody who wanted to know.
static void tell(AudioObjectID object, AudioObjectPropertyAddress address) {
    pthread_mutex_lock(&gBolt);
    for (int i = 0; i < LISTENERS; i++) {
        if (!gListeners[i].isThere || gListeners[i].object != object) continue;
        if (memcmp(&gListeners[i].address, &address, sizeof address) != 0) continue;
        const AudioObjectPropertyListenerBlock block = Block_copy(gListeners[i].block);
        dispatch_async(gListeners[i].queue, ^{ block(1, &address); Block_release(block); });
    }
    pthread_mutex_unlock(&gBolt);
}

static bool fetch(AudioObjectID object, AudioObjectPropertySelector what, void *value, UInt32 room) {
    UInt32 size;
    return CALL(GetPropertyData, object, 0, &ADDRESS(what), 0, NULL, room, &size, value) == noErr;
}
static bool readChannels(Device *device) {
    AudioStreamBasicDescription format;
    if (!fetch(device->streams[0], kAudioStreamPropertyVirtualFormat, &format, sizeof format)) return false;
    device->channels = format.mChannelsPerFrame;
    return true;
}

/// On `gQueue`: compares the devices with the list of the driver.
static void compareDevices(void) {
    AudioObjectID list[8];
    UInt32 size = 0;
    const AudioObjectPropertyAddress devices = ADDRESS(kAudioPlugInPropertyDeviceList);
    CALL(GetPropertyData, kAudioObjectPlugInObject, 0, &devices, 0, NULL, sizeof list, &size, list);
    if (gIsLoading) size = 0;
    pthread_mutex_lock(&gBolt);
    for (UInt32 i = 0; i < gCount; i++) {
        Device *device = &gDevices[i];
        bool stays = false;
        for (UInt32 n = 0; n < size / 4; n++) stays |= list[n] == device->inDriver;
        if (!device->exists || stays) continue;
        pthread_mutex_lock(&device->sound);
        device->exists = false;
        for (int b = 0; b < BLOCKS; b++) device->entries[b].isRunning = false;
        pthread_mutex_unlock(&device->sound);
    }
    for (UInt32 n = 0; n < size / 4; n++) {
        bool isKnown = false;
        for (UInt32 i = 0; i < gCount; i++) isKnown |= gDevices[i].exists && gDevices[i].inDriver == list[n];
        if (isKnown) continue;
        if (gCount == DEVICES) { printf("Too many devices\n"); exit(2); }
        Device *device = &gDevices[gCount];
        device->inDriver = list[n];
        // It can be gone again already. Then the next list comes right away.
        if (!fetch(list[n], kAudioDevicePropertyStreams, device->streams, sizeof device->streams)) continue;
        if (!readChannels(device)) continue;
        device->exists = true;
        gCount++;
    }
    pthread_mutex_unlock(&gBolt);
    tell(kAudioObjectSystemObject, ADDRESS(kAudioHardwarePropertyDevices));
}

// MARK: - What our driver calls

static OSStatus hostChanged(AudioServerPlugInHostRef host, AudioObjectID object, UInt32 count,
                            const AudioObjectPropertyAddress *addresses) {
    (void)host;
    AudioObjectID number = object == kAudioObjectPlugInObject ? PLUGIN : 0;
    pthread_mutex_lock(&gBolt);
    for (UInt32 i = 0; i < gCount; i++) {
        if (gDevices[i].exists && gDevices[i].inDriver == object) number = numberOf(&gDevices[i]);
    }
    pthread_mutex_unlock(&gBolt);
    if (!number) return noErr;   // Our streams have nothing to tell that matters here
    for (UInt32 i = 0; i < count; i++) {
        tell(number, addresses[i]);
        if (addresses[i].mSelector == kAudioPlugInPropertyDeviceList)
            dispatch_async(gQueue, ^{ compareDevices(); });
    }
    return noErr;
}
static OSStatus hostCopy(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef *value) {
    (void)host;
    const void *stored = CFDictionaryGetValue(gStorage, key);
    if (!stored) return kAudioHardwareUnspecifiedError;
    *value = CFRetain(stored);
    return noErr;
}
static OSStatus hostWrite(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef value) {
    (void)host;
    CFDictionarySetValue(gStorage, key, value);
    return noErr;
}
static OSStatus hostDelete(AudioServerPlugInHostRef host, CFStringRef key) {
    (void)host, (void)key;
    return noErr;
}
/// Stops the sound of this one device, lets the driver change, and afterwards only asks what it does. Apple
/// does not promise a new `StartIO`, so the driver must go on without one.
static OSStatus hostRequest(AudioServerPlugInHostRef host, AudioObjectID object, UInt64 action, void *info) {
    (void)host;
    dispatch_async(gQueue, ^{
        Device *device = NULL;
        for (UInt32 i = 0; i < gCount; i++) {
            if (gDevices[i].exists && gDevices[i].inDriver == object) device = &gDevices[i];
        }
        if (!device) { CALL(PerformDeviceConfigurationChange, object, action, info); return; }
        pthread_mutex_lock(&device->sound);
        device->isInterrupted = true;
        usleep(100000);
        CALL(PerformDeviceConfigurationChange, object, action, info);
        readChannels(device);
        Boolean will, inPlace;
        CALL(WillDoIOOperation, object, 1, READ, &will, &inPlace);
        CALL(WillDoIOOperation, object, 1, WRITE, &will, &inPlace);
        pthread_mutex_unlock(&device->sound);
        const AudioObjectPropertyAddress in = {kAudioDevicePropertyStreamConfiguration, I, 0};
        const AudioObjectPropertyAddress out = {kAudioDevicePropertyStreamConfiguration, O, 0};
        tell(numberOf(device), in), tell(numberOf(device), out);
    });
    return noErr;
}
static const AudioServerPlugInHostInterface gHost = {
    hostChanged, hostCopy, hostWrite, hostDelete, hostRequest,
};

// MARK: - Control

bool standInStart(const char *path) {
    pthread_mutexattr_t recursive;
    pthread_mutexattr_init(&recursive);
    pthread_mutexattr_settype(&recursive, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&gBolt, &recursive);
    for (int i = 0; i < DEVICES; i++) pthread_mutex_init(&gDevices[i].sound, &recursive);
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    gTicksPerFrame = 1e9 * timebase.denom / timebase.numer / 48000;
    gQueue = dispatch_queue_create("stand-in", DISPATCH_QUEUE_SERIAL);
    gStorage =
        CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);

    const CFIndex length = (CFIndex)strlen(path);
    const CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, length, true);
    const CFPlugInRef bundle = CFPlugInCreate(NULL, url);
    CFRelease(url);
    if (!bundle) return false;
    const CFArrayRef factories =
        CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, bundle);
    if (!factories || CFArrayGetCount(factories) != 1) return false;
    const CFUUIDRef factory = CFArrayGetValueAtIndex(factories, 0);
    IUnknownVTbl **unknown = CFPlugInInstanceCreate(NULL, factory, kAudioServerPlugInTypeUUID);
    const REFIID wanted = CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID);
    if (!unknown || (*unknown)->QueryInterface(unknown, wanted, (LPVOID *)&T) != S_OK) return false;
    if (CALL(Initialize, &gHost) != noErr) return false;
    dispatch_sync(gQueue, ^{ compareDevices(); });
    return gCount > 0;
}

void standInRestart(void) {
    pthread_mutex_lock(&gBolt);
    for (UInt32 i = 0; i < gCount; i++) {
        Device *device = &gDevices[i];
        pthread_mutex_lock(&device->sound);
        for (int b = 0; b < BLOCKS; b++) {
            Entry *entry = &device->entries[b];
            const AudioServerPlugInClientInfo info = {entry->client, 0, true, NULL};
            if (device->exists && entry->isRunning) CALL(StopIO, device->inDriver, entry->client);
            if (device->exists && entry->isThere) CALL(RemoveDeviceClient, device->inDriver, &info);
            if (entry->isThere) Block_release(entry->block);
            *entry = (Entry){0};
        }
        pthread_mutex_unlock(&device->sound);
    }
    pthread_mutex_unlock(&gBolt);
    dispatch_sync(gQueue, ^{ gIsLoading = true; compareDevices(); });
    tell(kAudioObjectSystemObject, ADDRESS(kAudioHardwarePropertyServiceRestarted));
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), gQueue, ^{
        gIsLoading = false;
        compareDevices();
    });
}

UInt32 standInBlocks(void) {
    UInt32 count = 0;
    for (UInt32 i = 0; i < gCount; i++)
        for (int b = 0; b < BLOCKS; b++) count += gDevices[i].entries[b].isThere;
    return count;
}
const char *standInMistake(void) { return gMistake[0] ? gMistake : NULL; }

// MARK: - Sound

static AudioTimeStamp stamp(SInt64 frame, UInt64 time) {
    const AudioTimeStampFlags flags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid;
    return (AudioTimeStamp){.mSampleTime = (Float64)frame, .mHostTime = time, .mFlags = flags};
}

/// One cycle. `frame`: the first one that is recorded now. It plays for two buffers later. The buffers have
/// exactly the size that is needed, so that a sanitizer sees every byte beside them.
static void cycle(Device *device, SInt64 frame, UInt64 time) {
    const UInt32 K = device->channels, bytes = FRAMES * K * sizeof(Float32);
    const UInt64 later = (UInt64)(2 * FRAMES * device->ticksPerFrame);
    AudioServerPlugInIOCycleInfo info = {0};
    info.mInputTime = stamp(frame, time);
    info.mOutputTime = stamp(frame + 2 * FRAMES, time + later);
    Float32 *in = malloc(bytes), *out = malloc(bytes), *mix = calloc(1, bytes);
    for (UInt32 i = 0; i < FRAMES * K; i++) in[i] = 77;
    CALL(DoIOOperation, device->inDriver, device->streams[0], 1, READ, FRAMES, &info, in, NULL);
    for (int b = 0; b < BLOCKS; b++) {
        if (!device->entries[b].isRunning) continue;
        memset(out, 0, bytes);
        const AudioBufferList input = {1, {{K, bytes, in}}};
        AudioBufferList output = {1, {{K, bytes, out}}};
        device->entries[b].block(&info.mInputTime, &input, &info.mInputTime, &output, &info.mOutputTime);
        for (UInt32 i = 0; i < FRAMES * K; i++) mix[i] += out[i];
    }
    CALL(DoIOOperation, device->inDriver, device->streams[1], 1, WRITE, FRAMES, &info, mix, NULL);
    free(in), free(out), free(mix);
}

/// The thread of a device. It lives as long as a block is running.
static void *run(void *which) {
    Device *device = which;
    Float64 anchor = 0;
    UInt64 anchorTime = 0, seed;
    SInt64 frame = 0;
    pthread_mutex_lock(&device->sound);
    device->isInterrupted = true;
    while (true) {
        bool isRunning = false;
        for (int b = 0; b < BLOCKS; b++) isRunning |= device->entries[b].isRunning;
        if (!isRunning || !device->exists) break;
        // Here frame and time agree. The driver says where that is, and so also how fast it runs. The real
        // one looks as often, only that it does not believe every single point.
        Float64 point;
        UInt64 pointTime;
        if (CALL(GetZeroTimeStamp, device->inDriver, 1, &point, &pointTime, &seed) != noErr) break;
        if (device->isInterrupted) device->ticksPerFrame = gTicksPerFrame;
        else if (point > anchor) device->ticksPerFrame = (double)(pointTime - anchorTime) / (point - anchor);
        anchor = point, anchorTime = pointTime;
        const double ticks = device->ticksPerFrame;
        if (device->isInterrupted) {
            // It goes on from now, without catching up.
            device->isInterrupted = false;
            const double passed = (double)(mach_absolute_time() - anchorTime) / ticks;
            frame = ((SInt64)(anchor + passed) / FRAMES + 1) * FRAMES;
        }
        const UInt64 time = (UInt64)((double)anchorTime + ((double)frame - anchor) * ticks);
        pthread_mutex_unlock(&device->sound);
        mach_wait_until(time + (UInt64)(FRAMES * ticks));
        pthread_mutex_lock(&device->sound);
        if (!device->exists || device->isInterrupted) continue;
        cycle(device, frame, time);
        frame += FRAMES;
    }
    device->hasThread = false;
    pthread_mutex_unlock(&device->sound);
    return NULL;
}

// MARK: - What would otherwise come from Core Audio

static OSStatus give(UInt32 *size, void *room, const void *value, UInt32 valueSize) {
    if (room && *size < valueSize) return kAudioHardwareBadPropertySizeError;
    if (room) memcpy(room, value, valueSize);
    *size = valueSize;
    return noErr;
}

static OSStatus askSystem(const AudioObjectPropertyAddress *a, UInt32 qualifierSize, const void *qualifier,
                          UInt32 *size, void *room) {
    if (a->mSelector == kAudioHardwarePropertyDevices) {
        AudioObjectID list[DEVICES];
        UInt32 n = 0;
        for (UInt32 i = 0; i < gCount; i++) {
            UInt32 isHidden = 1;
            if (gDevices[i].exists) fetch(gDevices[i].inDriver, kAudioDevicePropertyIsHidden, &isHidden, 4);
            if (!isHidden) list[n++] = numberOf(&gDevices[i]);
        }
        return give(size, room, list, n * 4);
    }
    const bool plugIn = a->mSelector == kAudioHardwarePropertyTranslateBundleIDToPlugIn;
    const bool device = a->mSelector == kAudioHardwarePropertyTranslateUIDToDevice;
    if (!plugIn && !device) return kAudioHardwareUnknownPropertyError;
    CFStringRef wanted, is = NULL;
    if (qualifierSize != sizeof wanted) {
        MISTAKE("A translation without a text");
        return kAudioHardwareBadPropertySizeError;
    }
    memcpy(&wanted, qualifier, sizeof wanted);
    AudioObjectID found = kAudioObjectUnknown;
    if (plugIn && fetch(kAudioObjectPlugInObject, kAudioPlugInPropertyBundleID, &is, sizeof is)) {
        if (!gIsLoading && CFEqual(is, wanted)) found = PLUGIN;
        CFRelease(is);
    }
    // Hidden devices are found here too. That is how macOS does it, and the only way to the back.
    for (UInt32 i = 0; i < gCount && device; i++) {
        if (!gDevices[i].exists) continue;
        if (!fetch(gDevices[i].inDriver, kAudioDevicePropertyDeviceUID, &is, sizeof is)) continue;
        if (CFEqual(is, wanted)) found = numberOf(&gDevices[i]);
        CFRelease(is);
    }
    return give(size, room, &found, sizeof found);
}

/// The real one only passes on what a driver has invented itself if the driver has declared it.
static bool isPassedOn(AudioObjectID object, AudioObjectPropertySelector what) {
    if (what != 'tver' && what != 'tcfg' && what != 'tcli' && what != 'tclk' && what != 'tshr') return true;
    AudioServerPlugInCustomPropertyInfo list[8];
    UInt32 size = 0;
    const AudioObjectPropertyAddress custom = ADDRESS(kAudioObjectPropertyCustomPropertyInfoList);
    if (CALL(GetPropertyData, object, 0, &custom, 0, NULL, sizeof list, &size, list) != noErr) return false;
    for (UInt32 i = 0; i < size / sizeof list[0]; i++) if (list[i].mSelector == what) return true;
    return false;
}

/// From a number that a program sees to the one in the driver. Zero if there is none.
static AudioObjectID inDriver(AudioObjectID object) {
    UInt32 part;
    if (object == PLUGIN) return gIsLoading ? 0 : kAudioObjectPlugInObject;
    const Device *device = deviceOf(object, &part);
    return !device ? 0 : part == 0 ? device->inDriver : device->streams[part - 1];
}

/// `room` NULL: the question is only how large it is.
static OSStatus ask(AudioObjectID object, const AudioObjectPropertyAddress *a, UInt32 qualifierSize,
                    const void *qualifier, UInt32 *size, void *room) {
    if (object == kAudioObjectSystemObject) return askSystem(a, qualifierSize, qualifier, size, room);
    const AudioObjectID target = inDriver(object);
    if (!target) return kAudioHardwareBadObjectError;
    if (!isPassedOn(target, a->mSelector)) return kAudioHardwareUnknownPropertyError;
    if (!room) return CALL(GetPropertyDataSize, target, getpid(), a, qualifierSize, qualifier, size);
    return CALL(GetPropertyData, target, getpid(), a, qualifierSize, qualifier, *size, size, room);
}

OSStatus AudioObjectGetPropertyData(AudioObjectID object, const AudioObjectPropertyAddress *a,
                                    UInt32 qualifierSize, const void *qualifier, UInt32 *size, void *room) {
    pthread_mutex_lock(&gBolt);
    const OSStatus status = ask(object, a, qualifierSize, qualifier, size, room);
    pthread_mutex_unlock(&gBolt);
    return status;
}
OSStatus AudioObjectGetPropertyDataSize(AudioObjectID object, const AudioObjectPropertyAddress *a,
                                        UInt32 qualifierSize, const void *qualifier, UInt32 *size) {
    pthread_mutex_lock(&gBolt);
    const OSStatus status = ask(object, a, qualifierSize, qualifier, size, NULL);
    pthread_mutex_unlock(&gBolt);
    return status;
}
OSStatus AudioObjectSetPropertyData(AudioObjectID object, const AudioObjectPropertyAddress *a,
                                    UInt32 qualifierSize, const void *qualifier, UInt32 size,
                                    const void *value) {
    const AudioObjectID target = inDriver(object);
    if (!target) return kAudioHardwareBadObjectError;
    if (!isPassedOn(target, a->mSelector)) return kAudioHardwareUnknownPropertyError;
    return CALL(SetPropertyData, target, getpid(), a, qualifierSize, qualifier, size, value);
}

OSStatus AudioObjectAddPropertyListenerBlock(AudioObjectID object, const AudioObjectPropertyAddress *a,
                                             dispatch_queue_t queue, AudioObjectPropertyListenerBlock block) {
    if (object != kAudioObjectSystemObject && !inDriver(object)) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gBolt);
    int i = 0;
    while (i < LISTENERS && gListeners[i].isThere) i++;
    if (i == LISTENERS) MISTAKE("Too many listeners. Does nobody remove them?");
    else {
        gListeners[i].object = object, gListeners[i].address = *a, gListeners[i].queue = queue;
        gListeners[i].block = Block_copy(block), gListeners[i].isThere = true;
    }
    pthread_mutex_unlock(&gBolt);
    return noErr;
}
OSStatus AudioObjectRemovePropertyListenerBlock(AudioObjectID object, const AudioObjectPropertyAddress *a,
                                                dispatch_queue_t queue,
                                                AudioObjectPropertyListenerBlock block) {
    (void)queue;
    OSStatus status = kAudioHardwareIllegalOperationError;
    pthread_mutex_lock(&gBolt);
    for (int i = 0; i < LISTENERS && status != noErr; i++) {
        if (!gListeners[i].isThere || gListeners[i].object != object || gListeners[i].block != block)
            continue;
        if (memcmp(&gListeners[i].address, a, sizeof *a) != 0) continue;
        gListeners[i].isThere = false;
        Block_release(gListeners[i].block);
        status = noErr;
    }
    pthread_mutex_unlock(&gBolt);
    return status;
}

/// The ID of a block is its place plus one.
static Entry *entryOf(Device *device, AudioDeviceIOProcID ID) {
    const uintptr_t n = (uintptr_t)ID;
    return n >= 1 && n <= BLOCKS && device->entries[n - 1].isThere ? &device->entries[n - 1] : NULL;
}

OSStatus AudioDeviceCreateIOProcIDWithBlock(AudioDeviceIOProcID *ID, AudioObjectID object,
                                            dispatch_queue_t queue, AudioDeviceIOBlock block) {
    static _Atomic UInt32 clients = 100;
    UInt32 part;
    Device *device = deviceOf(object, &part);
    if (!device || part != 0) return kAudioHardwareBadDeviceError;
    if (queue) MISTAKE("A block runs on a queue, and not on the thread of the device");
    pthread_mutex_lock(&device->sound);
    uintptr_t b = 0;
    while (b < BLOCKS && device->entries[b].isThere) b++;
    if (b < BLOCKS) {
        // For the driver, each block is a client of its own.
        const AudioServerPlugInClientInfo info = {++clients, getpid(), true, CFSTR("com.example.program")};
        device->entries[b] = (Entry){.isThere = true, .block = Block_copy(block), .client = info.mClientID};
        CALL(AddDeviceClient, device->inDriver, &info);
        *ID = (AudioDeviceIOProcID)(b + 1);
    }
    pthread_mutex_unlock(&device->sound);
    return b < BLOCKS ? noErr : kAudioHardwareUnspecifiedError;
}

OSStatus AudioDeviceDestroyIOProcID(AudioObjectID object, AudioDeviceIOProcID ID) {
    const UInt32 i = (object - FIRST) / STEP;
    if (object < FIRST || i >= gCount) return kAudioHardwareBadDeviceError;
    Device *device = &gDevices[i];   // also one that is gone
    pthread_mutex_lock(&device->sound);
    Entry *entry = entryOf(device, ID);
    if (entry) {
        if (entry->isRunning) MISTAKE("A block is removed while it is running");
        const AudioServerPlugInClientInfo info = {entry->client, 0, true, NULL};
        if (device->exists) CALL(RemoveDeviceClient, device->inDriver, &info);
        Block_release(entry->block);
        *entry = (Entry){0};
    }
    pthread_mutex_unlock(&device->sound);
    return entry ? noErr : kAudioHardwareIllegalOperationError;
}

OSStatus AudioDeviceStart(AudioObjectID object, AudioDeviceIOProcID ID) {
    UInt32 part;
    Device *device = deviceOf(object, &part);
    if (!device) return kAudioHardwareBadDeviceError;
    pthread_mutex_lock(&device->sound);
    Entry *entry = entryOf(device, ID);
    OSStatus status = entry ? noErr : kAudioHardwareIllegalOperationError;
    if (entry && !entry->isRunning) status = CALL(StartIO, device->inDriver, entry->client);
    if (status == noErr) {
        entry->isRunning = true;
        pthread_t thread;
        if (!device->hasThread) {
            device->hasThread = pthread_create(&thread, NULL, run, device) == 0;
            if (device->hasThread) pthread_detach(thread);
        }
    }
    pthread_mutex_unlock(&device->sound);
    return status;
}

OSStatus AudioDeviceStop(AudioObjectID object, AudioDeviceIOProcID ID) {
    UInt32 part;
    Device *device = deviceOf(object, &part);
    if (!device) return kAudioHardwareBadDeviceError;
    pthread_mutex_lock(&device->sound);
    Entry *entry = entryOf(device, ID);
    if (entry && entry->isRunning) {
        entry->isRunning = false;
        CALL(StopIO, device->inDriver, entry->client);
    }
    pthread_mutex_unlock(&device->sound);
    return entry ? noErr : kAudioHardwareIllegalOperationError;
}

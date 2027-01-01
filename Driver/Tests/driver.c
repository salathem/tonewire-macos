// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// Checks the finished driver without installing it: loads the bundle the way the audio system does, and plays
// the audio system itself. It opens no audio device and makes no sound. Core Audio is not even linked.
//
//   driver <bundle> [random requests] [empty|good|broken]   checks everything, stops at the first failure
//   driver <bundle> measure                                 how long a call takes, how much memory it needs
//
// The last word of the first form says what the driver finds in storage at its start. inside.c knows more
// cases.
#include <CoreAudio/CoreAudio.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// The driver must also stand NULL where Apple does not provide for it. That is exactly what is tried here.
#pragma clang diagnostic ignored "-Wnonnull"

enum { PLUGIN = 1, CARD = 0, BACK = 1, DEVICES = 2, MOST = 64, PERIOD = 16384, RING = 32768, RATE = 48000 };
// written like in the app
enum { VERSION = 'tver', CONFIG = 'tcfg', CLIENTS = 'tcli', CLOCK = 'tclk', SHARE = 'tshr' };
enum { READ = kAudioServerPlugInIOOperationReadInput, WRITE = kAudioServerPlugInIOOperationWriteMix };
enum { G = kAudioObjectPropertyScopeGlobal };
enum { I = kAudioObjectPropertyScopeInput, O = kAudioObjectPropertyScopeOutput };
enum { NO_DEVICE = kAudioHardwareBadDeviceError, NO_OBJECT = kAudioHardwareBadObjectError };
enum { WRONG_SIZE = kAudioHardwareBadPropertySizeError, ILLEGAL = kAudioHardwareIllegalOperationError };
enum { UNKNOWN = kAudioHardwareUnknownPropertyError, UNSUPPORTED = kAudioHardwareUnsupportedOperationError };

static AudioServerPlugInDriverRef T;   // the driver
static char gVersion[16];              // CFBundleVersion of the bundle
#define CALL(what, ...) ((*T)->what(T, ##__VA_ARGS__))

/// How a device should be. `channels`: so many it has now. All that should have changed is in `gName` and
/// `gWish`.
typedef struct {
    bool exists;
    UInt32 channels;
    AudioObjectID object, in, out;
} Device;
static Device gDevices[DEVICES] = {{true, 2, 0, 0, 0}, {true, 2, 0, 0, 0}};
#define THE_CARD (gDevices[CARD])
#define THE_BACK (gDevices[BACK])
static char gName[260] = "Tonewire";
static UInt32 gWish = 2;

#define CHECK(condition, ...) do { if (!(condition)) { \
    printf("FAILED in %s, driver.c line %d: %s\n  ", __func__, __LINE__, #condition); \
    printf(__VA_ARGS__); printf("\n"); fflush(stdout); _exit(1); } } while (0)

/// The driver tells, stores and asks a bit later, on its queue.
#define WAIT(condition, ...) WAIT_FOR(30, condition, __VA_ARGS__)
/// In seconds, and not in rounds: on a busy Mac each round can take a hundred times as long.
#define WAIT_FOR(seconds, condition, ...) do { \
    for (const UInt64 end_ = NOW() + (seconds) * NSEC_PER_SEC; !(condition); usleep(100)) { \
        CHECK(NOW() < end_, __VA_ARGS__); } } while (0)
#define NOW() clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

static const char *four(UInt32 number) {
    static _Thread_local char texts[4][5];
    static _Thread_local int which;
    char *text = texts[which = (which + 1) % 4];
    for (int i = 0; i < 4; i++) {
        const char c = (char)(number >> (24 - 8 * i));
        text[i] = c >= ' ' && c < 127 ? c : '.';
    }
    return text;
}

/// With a sanitizer everything is much slower. Then less must do.
#if __has_feature(address_sanitizer) || __has_feature(thread_sanitizer)
enum { SLOW = true };
#else
enum { SLOW = false };
#endif
/// The one for threads learns nothing from a single thread that goes through everything several times.
#if __has_feature(thread_sanitizer)
enum { ONLY_THREADS = true };
#else
enum { ONLY_THREADS = false };
#endif

// MARK: - Random numbers

static _Thread_local UInt64 gRandom = 0x9E3779B97F4A7C15;
static UInt64 randomNumber(void) {
    gRandom ^= gRandom << 13; gRandom ^= gRandom >> 7; gRandom ^= gRandom << 17;
    return gRandom;
}
static UInt32 below(UInt32 limit) { return (UInt32)(randomNumber() % limit); }

// MARK: - The audio system, imitated

#define ADDRESS(what) (AudioObjectPropertyAddress){what, G, 0}
#define DEVICE_LIST ADDRESS(kAudioPlugInPropertyDeviceList)
/// A property of an object, with as much room as `value` has.
#define FETCH(object, address, size, value) \
    CALL(GetPropertyData, object, 0, &address, 0, NULL, sizeof(value), size, &(value))

static _Atomic UInt32 gToldDevices, gToldConfig, gToldClients, gToldActive, gStores, gRequests;
/// Our own news come at the back as well. `settleQueue` checks that they are always the same.
static _Atomic UInt32 gToldConfigAtBack, gToldClientsAtBack, gToldClock, gToldClockAtBack;
/// Known once the driver runs. The back never goes away, so its number never changes.
static _Atomic AudioObjectID gBack;
static _Thread_local bool gOnRealTimePath;

/// What the driver has asked for and nobody has allowed yet, in the order in which it came.
static pthread_mutex_t gBolt = PTHREAD_MUTEX_INITIALIZER;
static AudioObjectID gOpen[4096];
static UInt32 gFirst, gNext;
static dispatch_semaphore_t gRequestIsThere;

static CFTypeRef gBefore;   // what is in storage at the start
static CFTypeRef gStored;   // what the driver has stored last. Protected by gBolt

static OSStatus getThing(AudioObjectID object, UInt32 what, CFTypeRef *value) {
    UInt32 size = 0;
    *value = NULL;
    const OSStatus status = FETCH(object, ADDRESS(what), &size, *value);
    if (status != noErr) return status;
    CHECK(*value && size == sizeof *value, "%s", four(what));
    CHECK(CFPropertyListIsValid(*value, kCFPropertyListBinaryFormat_v1_0), "%s cannot be sent", four(what));
    return status;
}
/// One of our own properties. Afterwards it belongs to whoever asks.
static CFTypeRef thingAt(AudioObjectID object, UInt32 what) {
    CFTypeRef value;
    CHECK(getThing(object, what, &value) == noErr, "%s at %u", four(what), object);
    return value;
}
/// Sometimes from the driver itself and sometimes from the back.
static AudioObjectID eitherPlace(void) {
    const AudioObjectID back = atomic_load(&gBack);
    return back && below(2) ? back : (AudioObjectID)PLUGIN;
}
static CFTypeRef thing(UInt32 what) { return thingAt(eitherPlace(), what); }

/// The audio system may ask back in the middle of every call. If the driver held its lock meanwhile, macOS
/// would end it right here.
static void askBack(void) {
    CHECK(!gOnRealTimePath, "The driver calls the audio system on the real-time path");
    AudioObjectID list[DEVICES];
    UInt32 size;
    CHECK(FETCH(PLUGIN, DEVICE_LIST, &size, list) == noErr, "Asking back");
    if (size == 0) return;   // Before that there is nothing to know
    CFRelease(thing(CONFIG)), CFRelease(thing(CLIENTS)), CFRelease(thing(CLOCK));
}

/// What the numbers mean is up to the driver. Here they only say which news belongs to what.
static UInt32 kindOf(AudioObjectID object) {
    return object >= 256 && (object >> 2 & 0x3F) < DEVICES ? object & 3 : 99;
}

static OSStatus hostChanged(AudioServerPlugInHostRef host, AudioObjectID object, UInt32 count,
                            const AudioObjectPropertyAddress *addresses) {
    (void)host;
    askBack();
    CHECK(count >= 1 && addresses, "News without content");
    const bool isStream = kindOf(object) == 1 || kindOf(object) == 2;
    const bool isBack = object == atomic_load(&gBack);
    CHECK(object == PLUGIN || isStream || isBack, "News from %u", object);
    for (UInt32 i = 0; i < count; i++) {
        const AudioObjectPropertyAddress a = addresses[i];
        CHECK(a.mScope == G && a.mElement == 0, "%s", four(a.mSelector));
        CHECK(isStream == (a.mSelector == kAudioStreamPropertyIsActive), "%s", four(a.mSelector));
        switch (a.mSelector) {
            case kAudioPlugInPropertyDeviceList:
                CHECK(!isBack, "Devices");
                atomic_fetch_add(&gToldDevices, 1);
                break;
            case kAudioObjectPropertyOwnedObjects: CHECK(!isBack, "Devices"); break;
            case kAudioStreamPropertyIsActive: atomic_fetch_add(&gToldActive, 1); break;
            case CONFIG: atomic_fetch_add(isBack ? &gToldConfigAtBack : &gToldConfig, 1); break;
            case CLIENTS: atomic_fetch_add(isBack ? &gToldClientsAtBack : &gToldClients, 1); break;
            case CLOCK: atomic_fetch_add(isBack ? &gToldClockAtBack : &gToldClock, 1); break;
            default: CHECK(false, "%s", four(a.mSelector));
        }
    }
    return noErr;
}
static OSStatus hostCopy(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef *value) {
    (void)host;
    askBack();
    CHECK(key && CFEqual(key, CFSTR("config")) && value, "An unknown key in storage");
    if (!gBefore) return kAudioHardwareUnspecifiedError;
    *value = CFRetain(gBefore);
    return noErr;
}
static OSStatus hostWrite(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef value) {
    (void)host;
    askBack();
    CHECK(key && CFEqual(key, CFSTR("config")) && value, "An unknown key in storage");
    CHECK(CFPropertyListIsValid(value, kCFPropertyListBinaryFormat_v1_0), "That cannot be stored");
    pthread_mutex_lock(&gBolt);
    if (gStored) CFRelease(gStored);
    gStored = CFPropertyListCreateDeepCopy(NULL, value, kCFPropertyListImmutable);
    pthread_mutex_unlock(&gBolt);
    atomic_fetch_add(&gStores, 1);
    return noErr;
}
static OSStatus hostDelete(AudioServerPlugInHostRef host, CFStringRef key) {
    (void)host, (void)key;
    CHECK(false, "The driver should not delete anything");
}
static OSStatus hostRequest(AudioServerPlugInHostRef host, AudioObjectID object, UInt64 action, void *info) {
    (void)host, (void)action;
    askBack();
    CHECK(kindOf(object) == 0 && !info, "Request for %u", object);
    pthread_mutex_lock(&gBolt);
    gOpen[gNext++ % 4096] = object;
    CHECK(gNext - gFirst < 4096, "Too many requests");
    pthread_mutex_unlock(&gBolt);
    atomic_fetch_add(&gRequests, 1);
    dispatch_semaphore_signal(gRequestIsThere);
    return noErr;
}
static const AudioServerPlugInHostInterface gHost = {
    hostChanged, hostCopy, hostWrite, hostDelete, hostRequest,
};

/// For which device the driver asks.
static bool requestComes(double seconds, AudioObjectID *object) {
    const dispatch_time_t end = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC));
    if (dispatch_semaphore_wait(gRequestIsThere, end) != 0) return false;
    pthread_mutex_lock(&gBolt);
    *object = gOpen[gFirst++ % 4096];
    pthread_mutex_unlock(&gBolt);
    return true;
}
static UInt32 openRequests(void) {
    pthread_mutex_lock(&gBolt);
    const UInt32 open = gNext - gFirst;
    pthread_mutex_unlock(&gBolt);
    return open;
}

/// All news that could come without a reason.
static UInt32 newsSoFar(void) {
    return atomic_load(&gToldDevices) + atomic_load(&gToldConfig) + atomic_load(&gToldClients)
        + atomic_load(&gToldConfigAtBack) + atomic_load(&gToldClientsAtBack) + atomic_load(&gToldClock)
        + atomic_load(&gStores) + atomic_load(&gRequests);
}

// MARK: - Loading

static void loadBundle(const char *path) {
    const CFIndex length = (CFIndex)strlen(path);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, length, true);
    CFPlugInRef bundle = CFPlugInCreate(NULL, url);
    CHECK(bundle, "No bundle in %s", path);
    CFTypeRef version = CFBundleGetValueForInfoDictionaryKey(CFPlugInGetBundle(bundle), kCFBundleVersionKey);
    CHECK(version && CFStringGetCString(version, gVersion, sizeof gVersion, kCFStringEncodingUTF8)
          && atoi(gVersion) >= 1, "The bundle names no version");
    CFArrayRef factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, bundle);
    CHECK(factories && CFArrayGetCount(factories) == 1, "Info.plist does not name exactly one factory");
    CFUUIDRef factory = CFArrayGetValueAtIndex(factories, 0);

    CFUUIDRef wrong = CFUUIDCreate(NULL);
    CHECK(!CFPlugInInstanceCreate(NULL, factory, wrong), "The factory builds something it does not know");
    IUnknownVTbl **unknown = CFPlugInInstanceCreate(NULL, factory, kAudioServerPlugInTypeUUID);
    CHECK(unknown, "The factory builds nothing");
    void *nothing = &nothing, *also = NULL;
    const REFIID any = CFUUIDGetUUIDBytes(IUnknownUUID), strange = CFUUIDGetUUIDBytes(wrong);
    const REFIID ours = CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID);
    const HRESULT refused = (*unknown)->QueryInterface(unknown, strange, &nothing);
    CHECK(refused == E_NOINTERFACE && !nothing, "An unknown interface");
    CHECK((*unknown)->QueryInterface(unknown, any, NULL) != S_OK, "No room for the answer");
    CHECK((*unknown)->QueryInterface(unknown, any, &also) == S_OK && also, "IUnknown");
    CHECK((*unknown)->QueryInterface(unknown, ours, (LPVOID *)&T) == S_OK && T, "The interface of a driver");
    CHECK((*unknown)->Release(also) == 2 && (*unknown)->Release(unknown) == 1, "Counting references");
    CHECK(CALL(AddRef) == 2 && CALL(Release) == 1, "Counting references");

    const size_t first = offsetof(AudioServerPlugInDriverInterface, QueryInterface);
    for (size_t i = first; i < sizeof **T; i += sizeof(void *)) {
        void *function;
        memcpy(&function, (const char *)*T + i, sizeof function);
        CHECK(function, "Function %zu is missing in the interface", i / sizeof(void *));
    }
    CFRelease(wrong), CFRelease(factories), CFRelease(url);   // `bundle` stays loaded
}

// MARK: - Configuration

static CFStringRef newText(const char *text) {
    return CFStringCreateWithCString(NULL, text, kCFStringEncodingUTF8);
}
static CFNumberRef newNumber(SInt32 number) { return CFNumberCreate(NULL, kCFNumberSInt32Type, &number); }
static CFMutableDictionaryRef newDictionary(void) {
    return CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                     &kCFTypeDictionaryValueCallBacks);
}
static CFMutableArrayRef newArray(void) { return CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks); }
static void put(CFMutableDictionaryRef dictionary, CFStringRef key, CFTypeRef value) {
    CFDictionarySetValue(dictionary, key, value);
    CFRelease(value);
}

/// NULL or 0: this part is missing.
static CFMutableDictionaryRef newConfig(const char *name, UInt32 channels) {
    CFMutableDictionaryRef config = newDictionary();
    if (name) put(config, CFSTR("name"), newText(name));
    if (channels) put(config, CFSTR("channels"), newNumber((SInt32)channels));
    return config;
}
static OSStatus setAt(AudioObjectID object, CFTypeRef value) {
    return CALL(SetPropertyData, object, 0, &ADDRESS(CONFIG), 0, NULL, sizeof value, &value);
}
/// Sometimes at the driver itself and sometimes at the back. It must never make a difference.
static OSStatus set(CFTypeRef value) { return setAt(eitherPlace(), value); }
static void send(const char *name, UInt32 channels) {
    CFDictionaryRef config = newConfig(name, channels);
    CHECK(set(config) == noErr, "Configuring");
    CHECK(CFGetRetainCount(config) == 1, "The driver keeps the dictionary");
    CFRelease(config);
}

static bool isConfig(CFTypeRef value, const char *name, UInt32 channels) {
    if (!value || CFGetTypeID(value) != CFDictionaryGetTypeID()) return false;
    if (CFDictionaryGetCount(value) != 2) return false;
    CFStringRef text = newText(name);
    CFNumberRef number = newNumber((SInt32)channels);
    const CFTypeRef hasName = CFDictionaryGetValue(value, CFSTR("name"));
    const CFTypeRef hasChannels = CFDictionaryGetValue(value, CFSTR("channels"));
    const bool good = hasName && hasChannels && CFEqual(hasName, text) && CFEqual(hasChannels, number);
    CFRelease(text), CFRelease(number);
    return good;
}
/// So many channels go through at the moment.
static UInt32 channelsNow(void) {
    if (!THE_CARD.exists) return THE_BACK.channels;
    return THE_CARD.channels < THE_BACK.channels ? THE_CARD.channels : THE_BACK.channels;
}
static void checkConfig(void) {
    for (int i = 0; i < 2; i++) {
        CFTypeRef config = thingAt(i ? atomic_load(&gBack) : (AudioObjectID)PLUGIN, CONFIG);
        if (!isConfig(config, gName, channelsNow())) {
            CFShow(config);
            CHECK(false, "It should be \"%s\" with %u channels, at the back too", gName, channelsNow());
        }
        CFRelease(config);
    }
}
static bool isStored(void) {
    pthread_mutex_lock(&gBolt);
    const bool yes = isConfig(gStored, gName, gWish);
    pthread_mutex_unlock(&gBolt);
    return yes;
}

static CFStringRef uidOf(UInt32 d) {
    return d == CARD ? CFSTR("org.tonewire.card") : CFSTR("org.tonewire.back");
}

/// Reads the list of the devices. They must be exactly those that should exist, the card first.
static void readNumbers(void) {
    AudioObjectID list[DEVICES + 1], pair[3];
    UInt32 size, count = 0;
    CHECK(FETCH(PLUGIN, DEVICE_LIST, &size, list) == noErr, "List of devices");
    for (UInt32 d = 0; d < DEVICES; d++) {
        Device *device = &gDevices[d];
        device->object = device->in = device->out = 0;
        if (!device->exists) continue;
        CHECK(count < size / 4, "Device %u is missing in the list", d);
        device->object = list[count++];
        CFTypeRef uid;
        const OSStatus named = getThing(device->object, kAudioDevicePropertyDeviceUID, &uid);
        CHECK(named == noErr && CFEqual(uid, uidOf(d)), "UID of device %u", d);
        CFRelease(uid);
        UInt32 two;
        const OSStatus status = FETCH(device->object, ADDRESS(kAudioDevicePropertyStreams), &two, pair);
        CHECK(status == noErr && two == 8, "Streams of device %u", d);
        device->in = pair[0], device->out = pair[1];
    }
    const AudioObjectID known = atomic_load(&gBack);
    CHECK(!known || known == THE_BACK.object, "The back has got another number");
    atomic_store(&gBack, THE_BACK.object);
    CHECK(size == 4 * count, "There are %u devices, not %u", size / 4, count);
}

static void setActive(AudioObjectID stream, UInt32 active) {
    const AudioObjectPropertyAddress a = ADDRESS(kAudioStreamPropertyIsActive);
    CHECK(CALL(SetPropertyData, stream, 0, &a, 0, NULL, 4, &active) == noErr, "Stream %u", stream);
}
/// Waits until everything is done that the driver wanted to tell the audio system so far. It does one thing
/// after the other. So a stream of the back is switched off and on again. When the second news comes, all
/// before it is done.
static void settleQueue(void) {
    for (UInt32 active = 0; active < 2; active++) {
        const UInt32 told = atomic_load(&gToldActive);
        setActive(THE_BACK.in, active);
        WAIT(atomic_load(&gToldActive) > told, "A stream is not told about");
    }
    WAIT(atomic_load(&gToldConfig) == atomic_load(&gToldConfigAtBack),
         "A configuration is told at one place");
    WAIT(atomic_load(&gToldClients) == atomic_load(&gToldClientsAtBack), "Clients are told at one place");
    WAIT(atomic_load(&gToldClock) == atomic_load(&gToldClockAtBack), "The clock is told at one place");
}

/// Plays the audio system that allows every change it has been asked for so far.
static void allowAll(void) {
    settleQueue();
    AudioObjectID object;
    while (requestComes(0, &object)) {
        Device *device = object == THE_CARD.object ? &THE_CARD : object == THE_BACK.object ? &THE_BACK : NULL;
        const OSStatus status = CALL(PerformDeviceConfigurationChange, object, 0, NULL);
        CHECK(status == (device ? noErr : NO_DEVICE), "Change of %u", object);
        if (device) device->channels = gWish;
    }
}

/// The card has got a new name just now. Waits until it is back.
static void waitForCard(UInt32 toldBefore) {
    THE_CARD.exists = false;
    WAIT(atomic_load(&gToldDevices) >= toldBefore + 2, "The card does not come back");
    THE_CARD.exists = true;
    THE_CARD.channels = gWish;
    readNumbers();
}

/// Everything new, and waits until it is true.
static void configure(const char *name, UInt32 channels) {
    const bool isRenamed = strcmp(name, gName) != 0;
    const UInt32 told = atomic_load(&gToldDevices);
    if (isRenamed) strcpy(gName, name);
    gWish = channels;
    send(gName, channels);
    if (isRenamed) waitForCard(told);
    allowAll();
    checkConfig();
    CHECK(THE_CARD.channels == channels && THE_BACK.channels == channels, "%u channels", channels);
    settleQueue();   // so that no late news from here is counted later
}
static void setChannels(UInt32 channels) { configure(gName, channels); }

static void start(const char *storage) {
    if (strcmp(storage, "good") == 0) {
        strcpy(gName, "Bühne 🎹"), gWish = 40;
        gBefore = newConfig(gName, gWish);
    } else if (strcmp(storage, "broken") == 0) gBefore = newConfig("Broken", 65);
    else CHECK(strcmp(storage, "empty") == 0, "Unknown: %s", storage);

    // Before Initialize there are no devices. Whoever wants something anyway gets an error.
    AudioObjectID list[DEVICES];
    UInt32 size = 77;
    CHECK(FETCH(PLUGIN, DEVICE_LIST, &size, list) == noErr && size == 0,
          "Before Initialize there is a device");
    for (AudioObjectID object = 0; object < 600; object++) {
        Float64 frame = -1;
        UInt64 time, seed;
        const AudioServerPlugInClientInfo client = {1, 100, true, NULL};
        CHECK(CALL(GetZeroTimeStamp, object, 0, &frame, &time, &seed) == NO_DEVICE && frame == -1
              && CALL(StartIO, object, 0) == NO_DEVICE && CALL(AddDeviceClient, object, &client) == NO_DEVICE
              && CALL(PerformDeviceConfigurationChange, object, 0, NULL) == NO_DEVICE,
              "Before Initialize there is device %u", object);
    }
    CHECK(CALL(Initialize, NULL) != noErr, "Without an audio system");
    CHECK(CALL(Initialize, &gHost) == noErr, "Initialize");
    CHECK(CALL(Initialize, &gHost) != noErr, "A second Initialize would move the clock");
    THE_CARD.channels = THE_BACK.channels = gWish;
    readNumbers();
    checkConfig();
    usleep(20000);
    CHECK(newsSoFar() == 0, "It tells, stores or asks for something at the start already");
    if (gBefore) {
        CHECK(CFGetRetainCount(gBefore) == 1, "The driver keeps what came from storage");
        CFRelease(gBefore);
    }
    printf("ok: start with %s storage: \"%s\", %u channels\n", storage, gName, gWish);
}

// MARK: - Properties

/// What must exist, and nothing else. Scopes: 1 whole, 2 in, 4 out.
typedef enum { NUMBER, BYTES, TEXT, LIST, THING } Kind; // THING: a dictionary or an array of Core Foundation
typedef enum { AT_PLUGIN, AT_DEVICE, AT_INPUT, AT_OUTPUT, AT_BACK } Where;   // AT_BACK: only at that device
typedef struct {
    Where where;
    AudioObjectPropertySelector what;
    int scopes;
    Kind kind;
    UInt32 size;      // of a list: the size of one item
    UInt32 value;     // of a number: the value. Of a list: how many items (in and out), see `countOf`
    bool settable;
    const char *text;
} Property;
enum { DEPENDS = 0xFFFFFFFE };   // on the device, see `numberOf`

static const Property PROPERTIES[] = {
    {AT_PLUGIN, kAudioObjectPropertyBaseClass, 1, NUMBER, 4, kAudioObjectClassID, false, NULL},
    {AT_PLUGIN, kAudioObjectPropertyClass, 1, NUMBER, 4, kAudioPlugInClassID, false, NULL},
    {AT_PLUGIN, kAudioObjectPropertyOwner, 1, NUMBER, 4, kAudioObjectUnknown, false, NULL},
    {AT_PLUGIN, kAudioObjectPropertyManufacturer, 1, TEXT, 8, 0, false, "Tonewire"},
    {AT_PLUGIN, kAudioObjectPropertyOwnedObjects, 1, LIST, 4, 0, false, NULL},
    {AT_PLUGIN, kAudioPlugInPropertyBundleID, 1, TEXT, 8, 0, false, "org.tonewire.driver"},
    {AT_PLUGIN, kAudioPlugInPropertyDeviceList, 1, LIST, 4, 0, false, NULL},
    {AT_PLUGIN, kAudioPlugInPropertyTranslateUIDToDevice, 1, BYTES, 4, 0, false, NULL},

#define OWN(where) \
    {where, kAudioObjectPropertyCustomPropertyInfoList, 1, LIST, 12, 5, false, NULL}, \
    {where, VERSION, 1, TEXT, 8, 0, false, gVersion}, \
    {where, CONFIG, 1, THING, 8, 0, true, NULL}, \
    {where, CLIENTS, 1, THING, 8, 0, false, NULL}, \
    {where, CLOCK, 1, THING, 8, 0, true, NULL}, \
    {where, SHARE, 1, THING, 8, 0, true, NULL}
    OWN(AT_PLUGIN),
    OWN(AT_BACK),

    {AT_DEVICE, kAudioObjectPropertyBaseClass, 7, NUMBER, 4, kAudioObjectClassID, false, NULL},
    {AT_DEVICE, kAudioObjectPropertyClass, 7, NUMBER, 4, kAudioDeviceClassID, false, NULL},
    {AT_DEVICE, kAudioObjectPropertyOwner, 7, NUMBER, 4, PLUGIN, false, NULL},
    {AT_DEVICE, kAudioObjectPropertyName, 7, TEXT, 8, 0, false, NULL},
    {AT_DEVICE, kAudioObjectPropertyManufacturer, 7, TEXT, 8, 0, false, "Tonewire"},
    {AT_DEVICE, kAudioObjectPropertyElementName, 6, TEXT, 8, 0, false, NULL},
    {AT_DEVICE, kAudioObjectPropertyOwnedObjects, 7, LIST, 4, 1, false, NULL},
    {AT_DEVICE, kAudioDevicePropertyDeviceUID, 7, TEXT, 8, 0, false, NULL},
    {AT_DEVICE, kAudioDevicePropertyModelUID, 7, TEXT, 8, 0, false, "org.tonewire.model"},
    {AT_DEVICE, kAudioDevicePropertyTransportType, 7, NUMBER, 4, kAudioDeviceTransportTypeVirtual, false,
     NULL},
    {AT_DEVICE, kAudioDevicePropertyRelatedDevices, 7, LIST, 4, 1, false, NULL},
    {AT_DEVICE, kAudioDevicePropertyClockDomain, 7, NUMBER, 4, 'twir', false, NULL},
    {AT_DEVICE, kAudioDevicePropertyDeviceIsAlive, 7, NUMBER, 4, 1, false, NULL},
    {AT_DEVICE, kAudioDevicePropertyDeviceIsRunning, 7, NUMBER, 4, 0, false, NULL},
    {AT_DEVICE, kAudioDevicePropertyDeviceCanBeDefaultDevice, 7, NUMBER, 4, DEPENDS, false, NULL},
    {AT_DEVICE, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, 7, NUMBER, 4, 0, false, NULL},
    {AT_DEVICE, kAudioDevicePropertyLatency, 7, NUMBER, 4, 0, false, NULL},
    {AT_DEVICE, kAudioDevicePropertyStreams, 7, LIST, 4, 1, false, NULL},
    {AT_DEVICE, kAudioObjectPropertyControlList, 7, LIST, 4, 0, false, NULL},
    {AT_DEVICE, kAudioDevicePropertySafetyOffset, 7, NUMBER, 4, 0, false, NULL},
    {AT_DEVICE, kAudioDevicePropertyNominalSampleRate, 7, BYTES, 8, 0, true, NULL},
    {AT_DEVICE, kAudioDevicePropertyAvailableNominalSampleRates, 7, LIST, 16, 1, false, NULL},
    {AT_DEVICE, kAudioDevicePropertyIsHidden, 7, NUMBER, 4, DEPENDS, false, NULL},
    {AT_DEVICE, kAudioDevicePropertyPreferredChannelsForStereo, 6, BYTES, 8, 0, false, NULL},
    {AT_DEVICE, kAudioDevicePropertyPreferredChannelLayout, 6, BYTES, 12, 0, false,
     NULL}, // more, see `sizeOf`
    {AT_DEVICE, 'resf' /* kAudioDevicePropertyWantsStreamFormatsRestored */, 7, NUMBER, 4, 0, false, NULL},
    {AT_DEVICE, kAudioDevicePropertyZeroTimeStampPeriod, 7, NUMBER, 4, PERIOD, false, NULL},

#define STREAM(where, direction) \
    {where, kAudioObjectPropertyBaseClass, 1, NUMBER, 4, kAudioObjectClassID, false, NULL}, \
    {where, kAudioObjectPropertyClass, 1, NUMBER, 4, kAudioStreamClassID, false, NULL}, \
    {where, kAudioObjectPropertyOwner, 1, NUMBER, 4, DEPENDS, false, NULL}, \
    {where, kAudioObjectPropertyOwnedObjects, 1, LIST, 4, 0, false, NULL}, \
    {where, kAudioStreamPropertyIsActive, 1, NUMBER, 4, 1, true, NULL}, \
    {where, kAudioStreamPropertyDirection, 1, NUMBER, 4, direction, false, NULL}, \
    {where, kAudioStreamPropertyTerminalType, 1, NUMBER, 4, kAudioStreamTerminalTypeLine, false, NULL}, \
    {where, kAudioStreamPropertyStartingChannel, 1, NUMBER, 4, 1, false, NULL}, \
    {where, kAudioStreamPropertyLatency, 1, NUMBER, 4, 0, false, NULL}, \
    {where, kAudioStreamPropertyVirtualFormat, 1, BYTES, 40, 0, true, NULL}, \
    {where, kAudioStreamPropertyPhysicalFormat, 1, BYTES, 40, 0, true, NULL}, \
    {where, kAudioStreamPropertyAvailableVirtualFormats, 1, LIST, 56, 1, false, NULL}, \
    {where, kAudioStreamPropertyAvailablePhysicalFormats, 1, LIST, 56, 1, false, NULL}
    STREAM(AT_INPUT, 1),
    STREAM(AT_OUTPUT, 0),
};
enum { PROPERTY_COUNT = sizeof PROPERTIES / sizeof PROPERTIES[0] };

/// All properties that Apple names in the headers of the SDK, and our five. test.sh writes the list anew
/// from there.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
static const struct { AudioObjectPropertySelector what; const char *name; } ALL[] = {
#define X(name) {name, #name},
#include "properties.inc"
#undef X
    {VERSION, "tver"}, {CONFIG, "tcfg"}, {CLIENTS, "tcli"}, {CLOCK, "tclk"}, {SHARE, "tshr"},
};
#pragma clang diagnostic pop
enum { ALL_COUNT = sizeof ALL / sizeof ALL[0] };

/// Which device is meant, and what of it. `false`: there is no such object.
static bool isObject(AudioObjectID object, UInt32 *d, Where *where) {
    *d = 0, *where = AT_PLUGIN;
    if (object == PLUGIN) return true;
    for (UInt32 i = 0; i < DEVICES && object != 0; i++) {
        *d = i;
        *where = object == gDevices[i].object ? AT_DEVICE : object == gDevices[i].in ? AT_INPUT : AT_OUTPUT;
        if (*where != AT_OUTPUT || object == gDevices[i].out) return true;
    }
    return false;
}

static const Property *propertyOf(AudioObjectID object, const AudioObjectPropertyAddress *a) {
    const int scope = a->mScope == G ? 1 : a->mScope == I ? 2 : a->mScope == O ? 4 : 0;
    UInt32 d;
    Where where;
    if (!isObject(object, &d, &where)) return NULL;
    for (int i = 0; i < PROPERTY_COUNT; i++) {
        const Property *p = &PROPERTIES[i];
        const bool isHere = p->where == where || (p->where == AT_BACK && where == AT_DEVICE && d == BACK);
        if (!isHere || p->what != a->mSelector || !(p->scopes & scope)) continue;
        if (a->mSelector != kAudioObjectPropertyElementName) return a->mElement == 0 ? p : NULL;
        return a->mElement >= 1 && a->mElement <= gDevices[d].channels ? p : NULL;
    }
    return NULL;
}

static UInt32 countOf(const Property *p, UInt32 scope) {
    if (p->where == AT_PLUGIN && p->value == 0) return THE_CARD.exists ? 2 : 1;
    const bool streams =
        p->what == kAudioDevicePropertyStreams || p->what == kAudioObjectPropertyOwnedObjects;
    return p->where == AT_DEVICE && streams && scope == G ? 2 : p->value;
}
static UInt32 numberOf(const Property *p, UInt32 d) {
    if (p->value != DEPENDS) return p->value;
    if (p->what == kAudioDevicePropertyDeviceCanBeDefaultDevice) return d == CARD;
    return p->what == kAudioDevicePropertyIsHidden ? d == BACK : gDevices[d].object;
}
static UInt32 sizeOf(const Property *p, UInt32 d) {
    return p->what == kAudioDevicePropertyPreferredChannelLayout ? p->size + gDevices[d].channels * 20
                                                                 : p->size;
}

enum { EDGE = 64, COLOR = 0xA5 };

/// Asks for a value and looks that no byte beside its room was touched. `room` must have EDGE bytes more.
static OSStatus get(AudioObjectID object, AudioObjectPropertyAddress a, UInt32 qualifierSize,
                    const void *qualifier, UInt32 roomSize, UInt32 *size, UInt8 *room) {
    memset(room, COLOR, roomSize + EDGE);
    *size = 0xFFFFFFFF;
    const OSStatus status =
        CALL(GetPropertyData, object, 0, &a, qualifierSize, qualifier, roomSize, size, room);
    if (status == noErr) CHECK(*size <= roomSize, "%s: %u bytes in %u", four(a.mSelector), *size, roomSize);
    for (UInt32 i = status == noErr ? *size : 0; i < roomSize + EDGE; i++) {
        CHECK(room[i] == COLOR, "%s: byte %u of %u was touched", four(a.mSelector), i, roomSize);
    }
    return status;
}

static bool isText(const UInt8 *room, const char *expected) {
    CFStringRef text;
    memcpy(&text, room, sizeof text);
    char is[300];
    CHECK(text && CFGetTypeID(text) == CFStringGetTypeID()
          && CFStringGetCString(text, is, sizeof is, kCFStringEncodingUTF8), "Not a text");
    CFRelease(text);
    return strcmp(is, expected) == 0;
}
static void giveBack(const UInt8 *room) {
    CFTypeRef one;
    memcpy(&one, room, sizeof one);
    CFRelease(one);
}

static const char *textOf(const Property *p, UInt32 d, UInt32 element) {
    static _Thread_local char number[16];
    if (p->text) return p->text;
    if (p->what == kAudioObjectPropertyName) return d == CARD ? gName : "Tonewire Back";
    if (p->what == kAudioDevicePropertyDeviceUID)
        return d == CARD ? "org.tonewire.card" : "org.tonewire.back";
    snprintf(number, sizeof number, "%u", element);
    return number;
}

/// Every property that Apple knows, at every object, also at those that do not exist. `old`: a device there
/// once was.
static void properties(AudioObjectID old) {
    const UInt32 K = THE_CARD.channels;
    const AudioObjectID objects[] = {0, PLUGIN, 2, 3, 4, THE_BACK.object, THE_BACK.in, THE_BACK.out,
                                     THE_CARD.object, THE_CARD.in, THE_CARD.out, THE_CARD.object + 3,
                                     THE_CARD.object + 256, old, 0xFFFFFFFF};
    const UInt32 scopes[] = {
        G, I, O, kAudioObjectPropertyScopePlayThrough, kAudioObjectPropertyScopeWildcard, 0, 'abcd'};
    const UInt32 elements[] = {0, 1, K, K + 1, 65, 0x7FFFFFFF, 0xFFFFFFFF};
    enum { OBJECTS = sizeof objects / 4 };
    static UInt8 room[8192];
    int there = 0;
    for (int n = 0; n < OBJECTS * ALL_COUNT * 7 * 7; n++) {
        const AudioObjectID object = objects[n / (ALL_COUNT * 7 * 7)];
        const int w = n / 49 % ALL_COUNT;
        const AudioObjectPropertyAddress a = {ALL[w].what, scopes[n / 7 % 7], elements[n % 7]};
        const Property *p = propertyOf(object, &a);
        // Some names of Apple mean the same property. It is counted once.
        bool isCounted = false;
        for (int before = 0; before < w; before++) isCounted |= ALL[before].what == ALL[w].what;
        UInt32 d;
        Where where;
        const OSStatus missing = isObject(object, &d, &where) ? UNKNOWN : NO_OBJECT;
        Boolean settable = 77;
        UInt32 size = 77, given;
        const Boolean has = CALL(HasProperty, object, 0, &a);
        const OSStatus s1 = CALL(IsPropertySettable, object, 0, &a, &settable);
        const OSStatus s2 = CALL(GetPropertyDataSize, object, 0, &a, 0, NULL, &size);
        #define HERE "Object %u, %s, scope %s, element %u", object, ALL[w].name, four(a.mScope), a.mElement
        CHECK((has != 0) == (p != NULL), HERE);
        if (!p) {
            const UInt64 zero = 0;
            CHECK(s1 == missing && s2 == missing && settable == 77 && size == 77, HERE);
            CHECK(get(object, a, 0, NULL, 128, &given, room) == missing, HERE);
            CHECK(CALL(SetPropertyData, object, 0, &a, 0, NULL, sizeof zero, &zero) == missing, HERE);
            continue;
        }
        there += !isCounted;
        const UInt32 one = sizeOf(p, d), whole = p->kind == LIST ? one * countOf(p, a.mScope) : one;
        CHECK(s1 == noErr && s2 == noErr && (settable != 0) == p->settable && size == whole, HERE);

        CFStringRef uid = uidOf(CARD);
        const bool translates = a.mSelector == kAudioPlugInPropertyTranslateUIDToDevice;
        const UInt32 qSize = translates ? sizeof uid : 0;
        const void *q = translates ? &uid : NULL;
        // Every room that is too small: of a list come the items that fit completely, everything else is an
        // error.
        for (UInt32 small = 0; small < whole; small += whole > 200 ? 7 : 1) {
            const OSStatus status = get(object, a, qSize, q, small, &given, room);
            if (p->kind == LIST && small >= one) CHECK(status == noErr && given == small / one * one, HERE);
            else CHECK(status == WRONG_SIZE && given == 0xFFFFFFFF, HERE);
        }
        CHECK(get(object, a, qSize, q, whole + 100, &given, room) == noErr && given == whole, HERE);
        if (p->kind == TEXT || p->kind == THING) giveBack(room);
        CHECK(get(object, a, qSize, q, whole, &given, room) == noErr && given == whole, HERE);
        UInt32 number;
        memcpy(&number, room, 4);
        if (p->kind == NUMBER)
            CHECK(number == numberOf(p, d), "%s is %u, not %u", ALL[w].name, number, numberOf(p, d));
        if (p->kind == TEXT) CHECK(isText(room, textOf(p, d, a.mElement)), HERE);
        CHECK(CALL(GetPropertyData, object, 0, &a, qSize, q, whole, NULL, room) != noErr, HERE);
        CHECK(CALL(GetPropertyData, object, 0, &a, qSize, q, whole, &given, NULL) != noErr, HERE);
        if (!p->settable)
            CHECK(CALL(SetPropertyData, object, 0, &a, 0, NULL, whole, room) == UNSUPPORTED, HERE);
        if (p->kind == THING) giveBack(room);
        #undef HERE
    }
    // 14 at the driver, and 6 of them at the back too. At each of the two devices 24 in three scopes, 2 in
    // two, and the names of channel 1 and of the last one in two. 13 at each of the four streams. If there is
    // only one channel, it is asked for twice.
    CHECK(there == 14 + 6 + 2 * (24 * 3 + 2 * 2 + 2 * 2) + 4 * 13, "There are %d properties", there);
    printf("ok: %d properties, %d questions with %u channels. %d are there, all others are refused in the "
           "right way\n",
           ALL_COUNT, OBJECTS * ALL_COUNT * 49, K, there);
}

static AudioStreamBasicDescription formatOf(AudioObjectID stream, UInt32 what) {
    AudioStreamBasicDescription format;
    UInt32 size;
    CHECK(FETCH(stream, ADDRESS(what), &size, format) == noErr, "Format");
    return format;
}
static UInt32 numberAt(AudioObjectID object, UInt32 what) {
    UInt32 number = 0, size;
    CHECK(FETCH(object, ADDRESS(what), &size, number) == noErr, "%s", four(what));
    return number;
}

/// Everything that depends on the channels and the name, at every device there is.
static void values(void) {
    UInt8 room[8192 + EDGE];
    UInt32 size;
    AudioObjectID numbers[DEVICES + 1], all[DEVICES];
    UInt32 devices = 0;
    for (UInt32 d = 0; d < DEVICES; d++) if (gDevices[d].exists) all[devices++] = gDevices[d].object;
    checkConfig();

    // The list at the driver, chosen by class.
    const struct { UInt32 what, class; bool some; } lists[] = {
        {kAudioPlugInPropertyDeviceList, 0, true}, {kAudioObjectPropertyOwnedObjects, 0, true},
        {kAudioObjectPropertyOwnedObjects, kAudioDeviceClassID, true},
        {kAudioObjectPropertyOwnedObjects, kAudioObjectClassIDWildcard, true},
        {kAudioObjectPropertyOwnedObjects, kAudioBoxClassID, false}};
    for (size_t i = 0; i < sizeof lists / sizeof lists[0]; i++) {
        const UInt32 *class = &lists[i].class, wanted = lists[i].some ? 4 * devices : 0;
        const OSStatus status =
            get(PLUGIN, ADDRESS(lists[i].what), *class ? 4 : 0, class, sizeof numbers, &size, room);
        CHECK(status == noErr && size == wanted && memcmp(room, all, size) == 0, "List %zu at the driver", i);
    }
    // From UID to device. What does not exist gives zero.
    const AudioObjectPropertyAddress translate = ADDRESS(kAudioPlugInPropertyTranslateUIDToDevice);
    CFTypeRef uids[] = {uidOf(CARD), uidOf(BACK), CFSTR("something else"), CFSTR("org.tonewire.card.1"),
                        kCFBooleanTrue, NULL};
    for (int i = 0; i < 6; i++) {
        CHECK(get(PLUGIN, translate, sizeof uids[i], &uids[i], 4, &size, room) == noErr, "UID %d", i);
        memcpy(numbers, room, 4);
        CHECK(numbers[0] == (i < DEVICES ? gDevices[i].object : 0), "UID %d", i);
    }
    CHECK(get(PLUGIN, translate, 3, uids, 4, &size, room) == WRONG_SIZE, "The qualifier is too small");
    CHECK(get(PLUGIN, translate, 8, NULL, 4, &size, room) == WRONG_SIZE, "No qualifier");
    // Our five properties, the way the audio system must know them to pass the values on.
    const UInt32 own[5][3] = {{VERSION, 'cfst', 0}, {CONFIG, 'plst', 0}, {CLIENTS, 'plst', 0},
                              {CLOCK, 'plst', 0}, {SHARE, 'plst', 0}};
    const AudioObjectPropertyAddress custom = ADDRESS(kAudioObjectPropertyCustomPropertyInfoList);
    for (int i = 0; i < 2; i++) {
        const AudioObjectID place = i ? THE_BACK.object : (AudioObjectID)PLUGIN;
        CHECK(get(place, custom, 0, NULL, sizeof own, &size, room) == noErr && size == sizeof own
              && memcmp(room, own, sizeof own) == 0, "Our own properties at %u", place);
    }

    for (UInt32 d = 0; d < DEVICES; d++) {
        const Device *device = &gDevices[d];
        if (!device->exists) continue;
        const UInt32 K = device->channels;
        // The names of all channels, in and out. There are no more channels than that.
        for (UInt32 i = 0; i < 2 * (MOST + 2); i++) {
            const AudioObjectPropertyAddress a = {kAudioObjectPropertyElementName, i % 2 ? O : I, i / 2};
            const Property *p = propertyOf(device->object, &a);
            const OSStatus status = get(device->object, a, 0, NULL, 8, &size, room);
            if (!p) CHECK(status == UNKNOWN, "Device %u: channel %u of %u", d, i / 2, K);
            else
                CHECK(status == noErr && isText(room, textOf(p, d, i / 2)), "Device %u: name of %u", d,
                      i / 2);
        }
        CHECK(get(device->object, ADDRESS(kAudioObjectPropertyName), 0, NULL, 8, &size, room) == noErr
              && isText(room, d == CARD ? gName : "Tonewire Back"), "Name of device %u", d);
        // Streams per side, and chosen by class.
        const struct { UInt32 what, scope, class, count; AudioObjectID first;
        } streams[] = {{kAudioDevicePropertyStreams, G, 0, 2, device->in},
                       {kAudioDevicePropertyStreams, I, 0, 1, device->in},
                       {kAudioDevicePropertyStreams, O, 0, 1, device->out},
                       {kAudioObjectPropertyOwnedObjects, G, kAudioStreamClassID, 2, device->in},
                       {kAudioObjectPropertyOwnedObjects, O, kAudioObjectClassID, 1, device->out},
                       {kAudioObjectPropertyOwnedObjects, G, kAudioControlClassID, 0, 0},
                       {kAudioDevicePropertyRelatedDevices, G, 0, 1, device->object}};
        for (size_t i = 0; i < sizeof streams / sizeof streams[0]; i++) {
            const AudioObjectPropertyAddress a = {streams[i].what, streams[i].scope, 0};
            const UInt32 *class = &streams[i].class, count = streams[i].count;
            UInt32 before;
            CHECK(CALL(GetPropertyDataSize, device->object, 0, &a, *class ? 4 : 0, class, &before) == noErr
                      && get(device->object, a, *class ? 4 : 0, class, sizeof numbers, &size, room) == noErr,
                  "List %zu", i);
            memcpy(numbers, room, sizeof numbers);
            CHECK(size == before && size == 4 * count && (count == 0 || numbers[0] == streams[i].first)
                  && (count < 2 || numbers[1] == device->out), "List %zu", i);
        }
        // The layout of the channels, and stereo.
        const AudioObjectPropertyAddress layoutOut = {kAudioDevicePropertyPreferredChannelLayout, O, 0};
        const AudioObjectPropertyAddress stereo = {kAudioDevicePropertyPreferredChannelsForStereo, O, 0};
        const AudioChannelLayout *layout = (const AudioChannelLayout *)room;
        CHECK(get(device->object, layoutOut, 0, NULL, 8192, &size, room) == noErr && size == 12 + 20 * K
              && layout->mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions
              && layout->mNumberChannelDescriptions == K, "Layout");
        const AudioChannelDescription *channels = layout->mChannelDescriptions;
        for (UInt32 c = 0; c < K; c++) {
            CHECK(channels[c].mChannelLabel == (kAudioChannelLabel_Discrete_0 | c), "Channel %u", c);
        }
        UInt32 pair[2];
        CHECK(get(device->object, stereo, 0, NULL, 8, &size, room) == noErr, "Stereo");
        memcpy(pair, room, 8);
        CHECK(pair[0] == 1 && pair[1] == (K == 1 ? 1 : 2), "Stereo");
        // The one rate, and the format with it. It is exactly what Core Audio describes as its own.
        AudioValueRange rates[2];
        CHECK(FETCH(device->object, ADDRESS(kAudioDevicePropertyAvailableNominalSampleRates), &size, rates)
                      == noErr
                  && size == sizeof rates[0] && rates[0].mMinimum == RATE && rates[0].mMaximum == RATE,
              "Rates");
        for (int i = 0; i < 2; i++) {
            const AudioObjectID stream = i ? device->in : device->out;
            AudioStreamRangedDescription formats[2];
            CHECK(FETCH(stream, ADDRESS(kAudioStreamPropertyAvailableVirtualFormats), &size, formats) == noErr
                  && size == sizeof formats[0], "Formats");
            const AudioStreamBasicDescription f = formats[0].mFormat;
            const AudioStreamBasicDescription virtual = formatOf(stream, kAudioStreamPropertyVirtualFormat);
            const AudioStreamBasicDescription physical = formatOf(stream, kAudioStreamPropertyPhysicalFormat);
            CHECK(memcmp(&f, &virtual, sizeof f) == 0 && memcmp(&f, &physical, sizeof f) == 0, "Formats");
            CHECK(memcmp(&formats[0].mSampleRateRange, rates, sizeof rates[0]) == 0, "Rates of a format");
            CHECK(f.mSampleRate == RATE && f.mFormatID == kAudioFormatLinearPCM && f.mBitsPerChannel == 32
                  && f.mFormatFlags == kAudioFormatFlagsNativeFloatPacked && f.mChannelsPerFrame == K
                  && f.mFramesPerPacket == 1 && f.mBytesPerFrame == 4 * K && f.mBytesPerPacket == 4 * K
                  && f.mReserved == 0, "Format of device %u", d);
        }
    }
}

/// Every function that expects a device, once with this one. All must refuse it and touch nothing, except the
/// buffer: if the card has just gone away, that becomes silent.
static void refuses(AudioObjectID g, AudioObjectID stream, UInt32 silentChannels) {
    AudioServerPlugInIOCycleInfo cycle = {0};
    Float32 sound[2 * MOST + 1];
    for (int i = 0; i <= 2 * MOST; i++) sound[i] = 5;
    Float64 frame; UInt64 time, seed; Boolean yes;
    const AudioServerPlugInClientInfo info = {1, 1, true, CFSTR("com.example")};
    const OSStatus all[] = {
        CALL(AddDeviceClient, g, &info), CALL(RemoveDeviceClient, g, &info),
        CALL(PerformDeviceConfigurationChange, g, 0, NULL), CALL(AbortDeviceConfigurationChange, g, 0, NULL),
        CALL(StartIO, g, 1), CALL(StopIO, g, 1), CALL(GetZeroTimeStamp, g, 0, &frame, &time, &seed),
        CALL(WillDoIOOperation, g, 0, READ, &yes, &yes),
        CALL(BeginIOOperation, g, 0, READ, 1, &cycle), CALL(EndIOOperation, g, 0, READ, 1, &cycle),
        CALL(DoIOOperation, g, stream, 0, WRITE, 2, &cycle, sound, NULL),
        CALL(DoIOOperation, g, stream, 0, READ, 2, &cycle, sound, NULL)};
    for (size_t n = 0; n < sizeof all / sizeof all[0]; n++)
        CHECK(all[n] == NO_DEVICE, "Device %u, call %zu", g, n);
    for (UInt32 i = 0; i <= 2 * MOST; i++) {
        CHECK(sound[i] == (i < 2 * silentChannels ? 0 : 5), "Device %u: %f at %u", g, (double)sound[i], i);
    }
}

static void foreignPointers(void) {
    AudioServerPlugInDriverInterface *others = *T;
    AudioServerPlugInDriverRef wrong[] = {NULL, &others};
    const AudioObjectID card = THE_CARD.object;
    for (int i = 0; i < 2; i++) {
        AudioServerPlugInDriverRef W = wrong[i];
        const AudioObjectPropertyAddress a = ADDRESS(kAudioObjectPropertyClass);
        AudioServerPlugInIOCycleInfo cycle = {0};
        Float32 sound[MOST] = {1};
        Float64 frame;
        UInt64 time, seed;
        Boolean yes;
        UInt32 number = 0;
        AudioObjectID new;
        void *pointer = &number;
#define WRONG(what, ...) CHECK((*T)->what(W, ##__VA_ARGS__) == NO_OBJECT, "Foreign driver: " #what)
        CHECK((*T)->QueryInterface(W, CFUUIDGetUUIDBytes(IUnknownUUID), &pointer) != S_OK && !pointer,
              "Foreign");
        CHECK((*T)->AddRef(W) == 0 && (*T)->Release(W) == 0 && !(*T)->HasProperty(W, PLUGIN, 0, &a),
              "Foreign");
        WRONG(Initialize, &gHost); WRONG(CreateDevice, NULL, NULL, &new); WRONG(DestroyDevice, card);
        WRONG(AddDeviceClient, card, NULL); WRONG(RemoveDeviceClient, card, NULL);
        WRONG(PerformDeviceConfigurationChange, card, 0, NULL);
        WRONG(AbortDeviceConfigurationChange, card, 0, NULL);
        WRONG(IsPropertySettable, PLUGIN, 0, &a, &yes);
        WRONG(GetPropertyDataSize, PLUGIN, 0, &a, 0, NULL, &number);
        WRONG(GetPropertyData, PLUGIN, 0, &a, 0, NULL, 4, &number, &number);
        WRONG(SetPropertyData, PLUGIN, 0, &a, 0, NULL, 4, &number);
        WRONG(StartIO, card, 0);
        WRONG(StopIO, card, 0);
        WRONG(GetZeroTimeStamp, card, 0, &frame, &time, &seed);
        WRONG(WillDoIOOperation, card, 0, READ, &yes, &yes);
        WRONG(BeginIOOperation, card, 0, READ, 1, &cycle);
        WRONG(DoIOOperation, card, THE_CARD.in, 0, READ, 1, &cycle, sound, NULL);
        WRONG(EndIOOperation, card, 0, READ, 1, &cycle);
        CHECK(sound[0] == 1, "A foreign driver writes nothing");
        #undef WRONG
    }
    const AudioObjectID none[] = {0, PLUGIN, 2, 3, 4, 8, THE_BACK.in, THE_BACK.out, THE_CARD.in, THE_CARD.out,
                                  card + 3, card + 256, THE_BACK.object + 256, THE_BACK.object + 4,
                                  0xFFFFFFFF};
    for (size_t i = 0; i < sizeof none / 4; i++) refuses(none[i], THE_CARD.in, 0);
    AudioObjectID new = 77;
    CHECK(CALL(CreateDevice, NULL, NULL, &new) == UNSUPPORTED && new == 77
              && CALL(DestroyDevice, card) == UNSUPPORTED,
          "Making devices");
    printf("ok: every function refuses a foreign driver and a wrong device\n");
}

// MARK: - Sound

/// Every frame, every channel and both directions have a value of their own, and never zero. So every mix-up
/// is seen. `from`: the device that plays it. `channel` begins with 0.
static Float32 tone(SInt64 frame, UInt32 from, UInt32 channel) {
    UInt64 h = ((UInt64)frame * 2 * MOST + from * MOST + channel + 1) * 0x9E3779B97F4A7C15;
    h ^= h >> 29; h *= 0xBF58476D1CE4E5B9; h ^= h >> 32;
    return (Float32)((SInt32)(h & 0x7FFFFF) | 1) / 1048576 - 4;
}

/// Writes or reads once, the way the audio system does.
static OSStatus exchange(const Device *device, bool out, Float64 time, UInt32 frames, Float32 *buffer) {
    // The other time is nonsense. If the driver took the wrong one, it would be seen at once.
    AudioServerPlugInIOCycleInfo cycle = {.mIOCycleCounter = 1, .mNominalIOBufferFrameSize = frames};
    cycle.mInputTime.mSampleTime = out ? 1e300 : time;
    cycle.mOutputTime.mSampleTime = out ? time : 1e300;
    const UInt32 what = out ? WRITE : READ;
    const AudioObjectID object = device->object, stream = out ? device->out : device->in;
    gOnRealTimePath = true;
    const OSStatus begin = CALL(BeginIOOperation, object, 1, what, frames, &cycle);
    const OSStatus status = CALL(DoIOOperation, object, stream, 1, what, frames, &cycle, buffer, NULL);
    const OSStatus end = CALL(EndIOOperation, object, 1, what, frames, &cycle);
    gOnRealTimePath = false;
    CHECK(begin == noErr && end == noErr, "Begin and end");
    return status;
}

/// Who plays right now. The other one listens.
static _Thread_local UInt32 gFrom = CARD;
#define PLAYER (gDevices[gFrom])
#define LISTENER (gDevices[1 - gFrom])
#define BOTH_WAYS for (UInt32 way_ = 0; way_ < DEVICES; way_++) if ((gFrom = way_), true)

static void fill(Float32 *buffer, SInt64 frame, UInt32 frames, UInt32 from, UInt32 channels) {
    for (UInt32 i = 0; i < frames * channels; i++) buffer[i] = tone(frame + i / channels, from, i % channels);
}
enum { LARGEST = 4096 };
static _Thread_local Float32 gBuffer[LARGEST * MOST + MOST], gHeard[2 * LARGEST * MOST];

static void play(SInt64 frame, UInt32 frames) {
    for (UInt32 n = 0; n < frames; n += LARGEST) {
        const UInt32 part = frames - n < LARGEST ? frames - n : LARGEST;
        fill(gBuffer, frame + n, part, gFrom, PLAYER.channels);
        CHECK(exchange(&PLAYER, true, (Float64)(frame + n), part, gBuffer) == noErr, "Writing at %lld",
              frame);
    }
}
static void hear(SInt64 frame, UInt32 frames) {
    const UInt32 K = LISTENER.channels;
    for (UInt32 n = 0; n < frames; n += LARGEST) {
        const UInt32 part = frames - n < LARGEST ? frames - n : LARGEST;
        for (UInt32 i = 0; i < part * K + MOST; i++) gBuffer[i] = 99;
        CHECK(exchange(&LISTENER, false, (Float64)(frame + n), part, gBuffer) == noErr, "Reading at %lld",
              frame);
        for (UInt32 i = 0; i < MOST; i++) CHECK(gBuffer[part * K + i] == 99, "Written beside the buffer");
        memcpy(&gHeard[n * K], gBuffer, part * K * sizeof(Float32));
    }
}

/// How many of the frames have sound. Each must be right in exactly `expected` channels and silent in the
/// others, or silent as a whole. 0: any number of channels will do, as long as they are the first ones.
static UInt32 rightIn(const Float32 *heard, UInt32 K, SInt64 frame, UInt32 frames, UInt32 from,
                      UInt32 expected) {
    UInt32 sounding = 0;
    for (UInt32 i = 0; i < frames; i++, heard += K) {
        UInt32 n = 0;
        while (n < K && heard[n] != 0) n++;
        CHECK(n == 0 || n == expected || expected == 0, "Frame %lld from %s: sound in %u channels, not in %u",
              frame + i, from == CARD ? "the card" : "the back", n, expected);
        for (UInt32 c = 0; c < K; c++) {
            const Float32 right = c < n ? tone(frame + i, from, c) : 0;
            CHECK(heard[c] == right, "Frame %lld from %s: channel %u of %u is %f, not %f", frame + i,
                  from == CARD ? "the card" : "the back", c, K, (double)heard[c], (double)right);
        }
        sounding += n > 0;
    }
    return sounding;
}
static UInt32 right(SInt64 frame, UInt32 frames) {
    return rightIn(gHeard, LISTENER.channels, frame, frames, gFrom, channelsNow());
}
static void expectSound(SInt64 frame, UInt32 frames) {
    hear(frame, frames);
    CHECK(right(frame, frames) == frames, "Sound is missing after frame %lld", frame);
}
static void expectSilence(SInt64 frame, UInt32 frames) {
    hear(frame, frames);
    CHECK(right(frame, frames) == 0, "It should be silent after frame %lld", frame);
}

static bool isRunning(UInt32 d) {
    return numberAt(gDevices[d].object, kAudioDevicePropertyDeviceIsRunning) == 1;
}
static void startIO(UInt32 d, UInt32 client) {
    CHECK(CALL(StartIO, gDevices[d].object, client) == noErr, "Start of device %u", d);
}
static void stopIO(UInt32 d, UInt32 client) {
    CHECK(CALL(StopIO, gDevices[d].object, client) == noErr, "Stop of device %u", d);
}
static void on(void) { startIO(CARD, 1); startIO(BACK, 1); }
static void off(void) { stopIO(CARD, 1); stopIO(BACK, 1); }

static void startAndStop(void) {
    for (UInt32 d = 0; d < DEVICES; d++) {
        const AudioObjectID object = gDevices[d].object;
        CHECK(!isRunning(d) && CALL(StopIO, object, 1) == kAudioHardwareNotRunningError,
              "Stop without a start");
        for (int round = 0; round < 5; round++) {
            for (UInt32 n = 1; n <= 20; n++) {
                startIO(d, n);
                CHECK(isRunning(d) && !isRunning(1 - d), "Start %u", n);
            }
            for (UInt32 n = 20; n >= 1; n--) { CHECK(isRunning(d), "Stop %u", n); stopIO(d, n); }
            CHECK(!isRunning(d) && CALL(StopIO, object, 1) == kAudioHardwareNotRunningError,
                  "One stop too many");
        }
    }
    BOTH_WAYS {
        // A second program that comes along must not delete the sound of the first one.
        on(); play(1000, 512); startIO(CARD, 2); startIO(BACK, 2); expectSound(1000, 512);
        off(); expectSound(1000, 512); stopIO(CARD, 2); stopIO(BACK, 2);
        // A new start: empty.
        on(); expectSilence(1000, 512); off();
    }
    const UInt32 operations[] = {'thrd', 'cycl', READ,   'cinp', 'pinp', 'pout',
                                 'mixo', 'pmix', 'cmix', WRITE,  0,      '****'};
    for (UInt32 i = 0; i < 2 * sizeof operations / 4; i++) {
        const UInt32 what = operations[i / 2], object = gDevices[i % 2].object;
        Boolean will = 77, inPlace = 77;
        CHECK(CALL(WillDoIOOperation, object, 1, what, &will, &inPlace) == noErr && inPlace == 1
              && will == (what == READ || what == WRITE), "Operation %s", four(what));
        CHECK(CALL(WillDoIOOperation, object, 1, what, NULL, NULL) == noErr, "Operation %s", four(what));
    }
    printf("ok: start and stop, also nested and too often\n");
}

/// Like the audio system: one program writes ahead in blocks, two others read behind it, each in its own
/// size.
static void blocks(bool isShort) {
    const UInt32 sizes[] = {32, 64, 100, 441, 512, 1024, 4096};
    UInt64 frames = 0;
    int combinations = 0;
    on();
    for (int n = 0; n < 7 * 7 * 2; n++) {
        const int w = n / 14, r = n / 2 % 7;
        if ((SLOW || isShort) && (w + r) % 3 != 0) continue;
        const UInt32 write = sizes[w], read = sizes[r], read2 = sizes[(r + 3) % 7];
        combinations++;
        // Tight: written exactly at its time. Wide: one buffer ahead, and the reader waits for one more.
        const SInt64 ahead = n % 2 ? write : 0, behind = n % 2 ? read : 0;
        // Also 30 days after the start, and the first time across the end of the ring.
        const SInt64 begin = w == 0 && r == 0 ? 0 : 124416000000LL + (SInt64)below(1000000);
        const SInt64 end = begin + (w == r ? 2 * RING : 12000);
        SInt64 written = begin, first = begin, second = begin;
        for (SInt64 now = begin; first < end || second < end; now++) {
            for (; written < now + ahead + 1; written += write) play(written, write);
            for (; first + read + behind <= now; first += read, frames += read) expectSound(first, read);
            for (; second + read2 + 2 * behind <= now; second += read2, frames += read2)
                expectSound(second, read2);
        }
    }
    off();
    printf(
        "ok: %u channels, %s: %d combinations of block sizes from 32 to 4096, %llu frames, each one right\n",
        THE_CARD.channels, gFrom == CARD ? "card to back" : "back to card", combinations, frames);
}

static void silence(void) {
    const SInt64 a = 50000000;
    const UInt32 K = THE_CARD.channels;
    on();
    // Nobody plays: silent everywhere.
    expectSilence(a, 4096);
    // A gap in the middle of the sound.
    play(a, 512); play(a + 1024, 512);
    expectSound(a, 512); expectSilence(a + 512, 512); expectSound(a + 1024, 512);
    hear(a + 500, 600);
    CHECK(right(a + 500, 600) == 12 + 76, "The edges of the gap");
    // The player ends. After that it is silent, also one round and ten rounds later in the ring, when it is
    // the turn of the same slots again.
    play(a, RING);
    expectSound(a, 8192); expectSound(a + 24576, 8192);
    for (SInt64 t = a + RING; t < a + 10 * RING; t += 4096) expectSilence(t, 4096);
    for (SInt64 t = a - 2 * RING; t < a; t += 4096) expectSilence(t, 4096);
    // A gap exactly where there was sound one round before.
    play(a + RING, 1000); play(a + RING + 2000, 1000);
    expectSound(a + RING, 1000); expectSilence(a + RING + 1000, 1000); expectSound(a + RING + 2000, 1000);
    // Whoever reads too late gets silence, and not the new sound under a wrong number.
    expectSilence(a, 1000); expectSound(a + 1000, 1000); expectSilence(a + 2000, 1000);
    // Two readers at different distances.
    expectSound(a + RING + 2000, 1000); expectSound(a + 8192, 4096); expectSound(a + RING + 2500, 500);

    // Before the beginning of time, and across it. The two rings lie one behind the other: whoever writes
    // before the beginning of the second one lands at the end of the first one.
    const SInt64 end = 5 * RING - 100;
    const UInt32 me = gFrom;
    gFrom = 1 - me; play(end, 100); gFrom = me;
    play(-100, 300);
    gFrom = 1 - me; expectSound(end, 100); gFrom = me;
    hear(-100, 300);
    CHECK(right(-100, 300) == 200 && gHeard[0] == 0, "Across the beginning of time");
    expectSilence(-5000, 4096);
    // Times that are none.
    const Float64 nonsense[] = {NAN,    INFINITY,           -INFINITY,           1e300,
                                -1e300, 9007199254740992.0, -9007199254740992.0, 1.8446744073709552e19};
    static Float32 buffer[32 * MOST], second[32 * MOST];
    for (int i = 0; i < 8; i++) {
        for (int n = 0; n < 32 * MOST; n++) buffer[n] = 1;
        CHECK(exchange(&PLAYER, true, nonsense[i], 32, buffer) == noErr
              && exchange(&LISTENER, false, nonsense[i], 32, buffer) == noErr, "Time %g", nonsense[i]);
        for (UInt32 n = 0; n < 32 * MOST; n++)
            CHECK(buffer[n] == (n < 32 * K ? 0 : 1), "Time %g", nonsense[i]);
    }
    // Times between two frames mean the nearest one. Both sides round the same way.
    fill(buffer, a + 7, 1, gFrom, K);
    CHECK(exchange(&PLAYER, true, (Float64)a + 90000.4, 1, buffer) == noErr
          && exchange(&LISTENER, false, (Float64)a + 89999.6, 1, second) == noErr
          && memcmp(buffer, second, K * sizeof buffer[0]) == 0, "Rounding");
    // No frames, no buffer, the wrong stream, the wrong operation.
    AudioServerPlugInIOCycleInfo cycle = {0};
    const AudioObjectID g = LISTENER.object, in = LISTENER.in, out = LISTENER.out, foreign = PLAYER.in;
    CHECK(exchange(&LISTENER, false, 5, 0, buffer) == noErr
              && exchange(&LISTENER, true, 5, 0, buffer) == noErr
              && exchange(&LISTENER, false, 5, 1, NULL) != noErr,
          "Empty calls");
#define OPERATION(stream, what, cycle) CALL(DoIOOperation, g, stream, 1, what, 1, cycle, buffer, NULL)
    CHECK(OPERATION(in, READ, NULL) != noErr, "Without a time");
    CHECK(OPERATION(out, READ, &cycle) == kAudioHardwareBadStreamError, "Reading at the output");
    CHECK(OPERATION(in, WRITE, &cycle) == kAudioHardwareBadStreamError, "Writing at the input");
    CHECK(OPERATION(foreign, READ, &cycle) == kAudioHardwareBadStreamError, "The input of the other device");
    CHECK(OPERATION(in, 'pinp', &cycle) == UNSUPPORTED, "An unknown operation");

    // Nonsense in the sound becomes zero. Everything else stays as it is.
    const struct { Float32 in, out;
    } sounds[] = {{NAN, 0},       {-NAN, 0},        {INFINITY, 0}, {-INFINITY, 0}, {8.001f, 0},
                  {-8.001f, 0},   {3e38f, 0},       {8, 8},        {-8, -8},       {1, 1},
                  {-0.5f, -0.5f}, {1e-40f, 1e-40f}, {0, 0}};
    enum { SOUNDS = sizeof sounds / sizeof sounds[0] };
    for (UInt32 n = 0; n < SOUNDS; n++) {
        for (UInt32 c = 0; c < K; c++) buffer[c] = sounds[(n + c) % SOUNDS].in;
        CHECK(exchange(&PLAYER, true, (Float64)a, 1, buffer) == noErr
              && exchange(&LISTENER, false, (Float64)a, 1, second) == noErr, "Nonsense");
        for (UInt32 c = 0; c < K; c++) {
            CHECK(second[c] == sounds[(n + c) % SOUNDS].out, "%g becomes %g", (double)buffer[c],
                  (double)second[c]);
        }
    }
    // Nobody hears himself.
    play(a + 200000, 64);
    CHECK(exchange(&PLAYER, false, (Float64)a + 200000, 64, gBuffer) == noErr, "Reading");
    for (UInt32 i = 0; i < 64 * K; i++) CHECK(gBuffer[i] == 0, "A device hears itself");
    off();
    printf("ok: %u channels, %s: silent without a player, in gaps, after the end and a round later\n", K,
           gFrom == CARD ? "card to back" : "back to card");
}

// MARK: - Clock

typedef struct { Float64 frame; UInt64 time, seed; } Moment;
static Moment momentOf(UInt32 d) {
    Moment p;
    CHECK(CALL(GetZeroTimeStamp, gDevices[d].object, 1, &p.frame, &p.time, &p.seed) == noErr, "Time");
    return p;
}

/// With the real counter of the Mac, for a good second. inside.c goes through the 30 days. The card and the
/// back always name the same points.
static void clocks(void) {
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    const double ticksPerFrame = 1e9 * timebase.denom / timebase.numer / RATE;
    const Moment first = momentOf(BACK);
    Moment last = first;
    int new = 0;
    for (int i = 0; i < 100 || new < 3; i++) {
        CHECK(i < 100000, "There are no new points");
        const UInt64 before = mach_absolute_time();
        const Moment p = momentOf(BACK), card = momentOf(CARD), again = momentOf(BACK);
        const UInt64 after = mach_absolute_time();
        CHECK(fmod(p.frame, PERIOD) == 0 && p.seed == first.seed && p.seed == card.seed, "Point at %f",
              p.frame);
        CHECK(p.time <= after, "The point is in the future");
        CHECK((double)(before - p.time) < PERIOD * ticksPerFrame + 1 || p.time > before,
              "Not the last point");
        // On a busy Mac several can pass in between. That each is on the line is checked right below.
        CHECK(p.frame == last.frame ? p.time == last.time : p.frame > last.frame, "The clock goes back");
        const double error = (double)(p.time - first.time) - (p.frame - first.frame) * ticksPerFrame;
        CHECK(fabs(error) <= 1, "The points are not on one line");
        CHECK((card.frame == p.frame && card.time == p.time)
                  || (card.frame == again.frame && card.time == again.time),
              "The card has another clock than the back");
        new += p.frame != last.frame;
        last = p;
        usleep(5000);
    }
    CHECK(CALL(GetZeroTimeStamp, THE_CARD.object, 1, NULL, NULL, NULL) != noErr, "No room for the time");
    printf("ok: the clock with the real counter: its points are on one line, the same at card and back\n");
}

/// What `tclk` says at one of the two places.
typedef struct { bool led; Float64 ppm, now; SInt64 frame, time; } Clock;
static Clock clockAt(AudioObjectID place) {
    CFDictionaryRef value = thingAt(place, CLOCK);
    Clock clock;
    const CFTypeRef led = CFDictionaryGetValue(value, CFSTR("led"));
    const struct { CFStringRef key; CFNumberType type; void *into;
    } numbers[] = {{CFSTR("ppm"), kCFNumberFloat64Type, &clock.ppm},
                   {CFSTR("now"), kCFNumberFloat64Type, &clock.now},
                   {CFSTR("frame"), kCFNumberSInt64Type, &clock.frame},
                   {CFSTR("time"), kCFNumberSInt64Type, &clock.time}};
    CHECK(CFDictionaryGetCount(value) == 5 && (led == kCFBooleanTrue || led == kCFBooleanFalse), "The clock");
    for (int i = 0; i < 4; i++) {
        const CFTypeRef number = CFDictionaryGetValue(value, numbers[i].key);
        CHECK(number && CFGetTypeID(number) == CFNumberGetTypeID()
              && CFNumberGetValue(number, numbers[i].type, numbers[i].into), "Number %d of the clock", i);
    }
    clock.led = led == kCFBooleanTrue;
    CFRelease(value);
    return clock;
}
static OSStatus setClock(AudioObjectID place, CFTypeRef value) {
    return CALL(SetPropertyData, place, 0, &ADDRESS(CLOCK), 0, NULL, sizeof value, &value);
}
static CFDictionaryRef newSpeed(CFTypeRef number) {
    CFMutableDictionaryRef clock = newDictionary();
    if (number) CFDictionarySetValue(clock, CFSTR("ppm"), number);
    return clock;
}
static void lead(Float64 ppm) {
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberFloat64Type, &ppm);
    CFDictionaryRef clock = newSpeed(number);
    CHECK(setClock(eitherPlace(), clock) == noErr, "Leading at %f", ppm);
    CFRelease(number), CFRelease(clock);
}

/// What the interface says about a wish, once more on its own.
static bool isSpeed(CFTypeRef value, Float64 *ppm) {
    if (!value || CFGetTypeID(value) != CFDictionaryGetTypeID()) return false;
    const CFTypeRef number = CFDictionaryGetValue(value, CFSTR("ppm"));
    if (!number || CFGetTypeID(number) != CFNumberGetTypeID()) return false;
    CFNumberGetValue(number, kCFNumberFloat64Type, ppm);
    return *ppm >= -500 && *ppm <= 500;
}
static void refusesClock(CFTypeRef value, const char *what) {
    for (int i = 0; i < 2; i++) {
        const AudioObjectID place = i ? THE_BACK.object : (AudioObjectID)PLUGIN;
        CHECK(setClock(place, value) == ILLEGAL, "%s counts as a speed at %u", what, place);
        const Clock clock = clockAt(place);
        CHECK(!clock.led && clock.ppm == 0 && clock.now == 0, "%s changes the clock", what);
    }
}

static CFTypeRef newNonsense(int depth);
/// With the real counter of the Mac: somebody leads the clock for a few seconds and then stops, as if it had
/// crashed. inside.c does that for hours in artificial time.
static void ledClock(void) {
    const Float64 wrong[] = {500.001, -500.001, NAN, INFINITY, -INFINITY, 1e300};
    const SInt64 whole[] = {501, INT64_MAX, INT64_MIN};
    for (int i = 0; i < 9; i++) {
        CFNumberRef number = i < 6 ? CFNumberCreate(NULL, kCFNumberFloat64Type, &wrong[i])
                                   : CFNumberCreate(NULL, kCFNumberSInt64Type, &whole[i - 6]);
        CFDictionaryRef clock = newSpeed(number);
        refusesClock(clock, "Too much");
        CFRelease(number), CFRelease(clock);
    }
    const CFTypeRef nonsense[] = {NULL, CFSTR("10"), kCFBooleanTrue, kCFNull};
    for (int i = 0; i < 4; i++) {
        CFDictionaryRef clock = newSpeed(nonsense[i]);
        refusesClock(clock, "Nonsense in the dictionary"), refusesClock(nonsense[i], "Nonsense");
        CFRelease(clock);
    }
    const AudioObjectPropertyAddress a = ADDRESS(CLOCK);
    CFDictionaryRef empty = newDictionary();
    CHECK(CALL(SetPropertyData, PLUGIN, 0, &a, 0, NULL, 4, &empty) == WRONG_SIZE
              && CALL(SetPropertyData, PLUGIN, 0, &a, 0, NULL, 8, NULL) == ILLEGAL
              && CALL(SetPropertyData, THE_CARD.object, 0, &a, 0, NULL, 8, &empty) == UNKNOWN,
          "Set in a wrong way");
    CFRelease(empty);

    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    const double second = 1e9 * timebase.denom / timebase.numer, period = second / RATE * PERIOD;
    settleQueue();
    const UInt32 told = atomic_load(&gToldClock);
    const UInt64 begin = mach_absolute_time();
    const Float64 speed = 60, led = SLOW ? 2.5 : 4;   // in seconds
    // `named`: how fast it says that it runs since the point `namedAt`. `before`: how fast it ran before
    // `last`, over `beforeThat` points.
    Float64 fastest = 0, before = 0, beforeThat = 1, named = 0, namedAt = -1, wished = -1;
    Moment last = momentOf(BACK);
    int points = 0;
    bool wasLed = true;
    for (Float64 passed = 0; passed < led || (!SLOW && (wasLed || before > 0.5)); usleep(3000)) {
        passed = (Float64)(mach_absolute_time() - begin) / second;
        CHECK(passed < 60, "The clock never goes back to the one of the Mac");
        // Every second once more, like the app does it. Afterwards nobody does.
        if (passed < led && floor(passed) > wished) lead(speed), wished = floor(passed);
        const Moment p = momentOf(BACK), card = momentOf(CARD), again = momentOf(BACK);
        const Clock clock = clockAt(eitherPlace());
        CHECK((card.frame == p.frame && card.time == p.time)
                  || (card.frame == again.frame && card.time == again.time),
              "The card runs differently than the back");
        CHECK(p.seed == last.seed && p.time <= mach_absolute_time(), "Another time line, or the future");
        if (clock.frame == (SInt64)p.frame) CHECK(clock.time == (SInt64)p.time, "`tclk` names another time");
        if (p.frame != last.frame) {
            // From one point to the next: exactly one period, and hardly faster or slower than the one
            // before. If this Mac was so busy that some have passed meanwhile, that is so for all of them.
            const Float64 n = (p.frame - last.frame) / PERIOD, is = (Float64)(p.time - last.time);
            const Float64 seen = (n * period / is - 1) * 1e6, noise = 2 / period * 1e6;
            CHECK(n == floor(n) && n > 0, "A point at %f", p.frame);
            CHECK(fabs(seen - before) <= 10 * (n + beforeThat) / 2 + noise,
                  "From %f to %f millionths at once", before, seen);
            CHECK(seen <= speed + noise && seen >= -noise, "It runs at %f", seen);
            if (n == 1 && namedAt == last.frame) {
                CHECK(fabs(seen - named) <= noise, "It says %f and runs at %f", named, seen);
                points++;
            }
            last = p, before = seen, beforeThat = n;
            fastest = fmax(fastest, seen);
        } else CHECK(p.time == last.time, "The same point has another time");
        named = clock.now, namedAt = (Float64)clock.frame;
        CHECK(clock.ppm == (clock.led ? speed : 0), "The wish is %f", clock.ppm);
        if (wasLed && !clock.led) {
            CHECK(passed - wished > 9.8 && passed - wished < 13, "Ended after %f s", passed - wished);
        }
        CHECK(wasLed || !clock.led, "Led again, although nobody wishes anything");
        wasLed = clock.led;
    }
    CHECK(points >= 3, "Hardly any point was looked at, so this says nothing");
    if (!SLOW) {
        CHECK(fabs(fastest - speed) < 1, "It never got faster than %f", fastest);
        // Once that somebody leads, and once that nobody does any more. A repeated wish is no news.
        WAIT(atomic_load(&gToldClock) >= told + 2, "It is not told that the wish has ended");
        settleQueue();
        CHECK(atomic_load(&gToldClock) == told + 2, "Told %u times", atomic_load(&gToldClock) - told);
    } else WAIT(atomic_load(&gToldClock) > told, "It is not told that somebody leads");

    // Anything at random: what is wrong changes nothing, and what is right counts at both places.
    int good = 0;
    const int rounds = ONLY_THREADS ? 1000 : 10000;
    for (int round = 0; round < rounds; round++) {
        CFTypeRef value = below(3) ? newNonsense(2) : newSpeed(newNonsense(0));
        Float64 ppm = 0;
        const Clock old = clockAt(PLUGIN);
        const bool isGood = isSpeed(value, &ppm);
        CHECK(setClock(eitherPlace(), value) == (isGood ? noErr : ILLEGAL), "Round %d", round);
        const Clock new = clockAt(THE_BACK.object);
        CHECK(new.ppm == (isGood ? ppm : old.ppm) || (!isGood && !new.led), "Round %d: %f", round, new.ppm);
        good += isGood;
        CFRelease(value);
    }
    CHECK(good > rounds / 50, "Only %d good ones", good);
    printf("ok: the clock follows somebody: %d points without a gap, up to %.0f millionths faster%s. "
           "%d random wishes, %d good\n", points, fastest, SLOW ? "" : ", and back by itself", rounds, good);
}

/// There is one rate and one format. A program may only set what is already true. Everything else is refused,
/// and the audio system is asked for nothing.
static void rateAndFormat(void) {
    const UInt32 requests = atomic_load(&gRequests);
    const AudioObjectPropertyAddress rate = ADDRESS(kAudioDevicePropertyNominalSampleRate);
#define SET(object, address, value)                                                                          \
    CALL(SetPropertyData, object, 0, &address, 0, NULL, sizeof(value), &(value))
    for (UInt32 d = 0; d < DEVICES; d++) {
        const Device *device = &gDevices[d];
        const Float64 wrong[] = {0, 44100, 32000, 48000.5, 96000, -48000, NAN, INFINITY, 1e300}, same = RATE;
        for (int i = 0; i < 9 + 7; i++) {
            const AudioObjectPropertyAddress a = ADDRESS(i % 2 ? kAudioStreamPropertyPhysicalFormat
                                                               : kAudioStreamPropertyVirtualFormat);
            const AudioObjectID stream = i % 3 ? device->in : device->out;
            AudioStreamBasicDescription f = formatOf(stream, a.mSelector);
            if (i < 9) f.mSampleRate = wrong[i];
            if (i == 9) f.mChannelsPerFrame++;
            if (i == 10) f.mFormatFlags |= kAudioFormatFlagIsNonInterleaved;
            if (i == 11) f.mFormatFlags |= kAudioFormatFlagIsNonMixable;
            if (i == 12) f.mFormatID = kAudioFormatAC3;
            if (i == 13) f.mBitsPerChannel = 16;
            if (i == 14) f.mBytesPerFrame += 4;
            if (i == 15) f.mReserved = 7;   // has no meaning
            CHECK(SET(stream, a, f) == (i < 15 ? kAudioDeviceUnsupportedFormatError : noErr), "Format %d", i);
            if (i < 9) CHECK(SET(device->object, rate, wrong[i]) == ILLEGAL, "Rate %f", wrong[i]);
        }
        const Float32 half = 48000;
        CHECK(SET(device->object, rate, same) == noErr, "The same rate once more");
        CHECK(SET(device->object, rate, half) == WRONG_SIZE && SET(device->object, rate, wrong) == WRONG_SIZE
                  && CALL(SetPropertyData, device->object, 0, &rate, 0, NULL, 8, NULL) == ILLEGAL,
              "A wrong size");
        // If nobody has asked for it, a change does nothing either.
        CHECK(CALL(PerformDeviceConfigurationChange, device->object, 12345, NULL) == noErr, "Change");
        // A stream that nobody needs: remembered, told about once, and without any effect on the sound.
        for (int side = 0; side < 2; side++) {
            const AudioObjectID this = side ? device->out : device->in,
                                other = side ? device->in : device->out;
            settleQueue();
            const UInt32 told = atomic_load(&gToldActive);
            setActive(this, 0), setActive(this, 0);
            CHECK(numberAt(this, kAudioStreamPropertyIsActive) == 0, "Stream off");
            CHECK(numberAt(other, kAudioStreamPropertyIsActive) == 1, "The other stream stays on");
            WAIT(atomic_load(&gToldActive) == told + 1, "It is told about once");
            setActive(this, 5);
            CHECK(numberAt(this, kAudioStreamPropertyIsActive) == 1, "Stream on");
            WAIT(atomic_load(&gToldActive) == told + 2, "It is told about once");
        }
    }
    settleQueue();
    AudioObjectID none;
    CHECK(!requestComes(0, &none) && atomic_load(&gRequests) == requests, "It asks for something it refused");
    values();
    printf("ok: one rate and one format, and no program can change them\n");
}

// MARK: - Name and channels

/// So long the card stays away when it gets a new name, in seconds. Some bundles are built with a shorter
/// time, so that more names fit into the same time. TONEWIRE_GAP_MS tells, like for build.sh.
static double gGap = 0.5;
/// So many new names take at most ten seconds.
static int namesInTenSeconds(int most) { return (int)fmin(most, 10 / fmax(gGap, 0.002)); }
static Float64 secondsNow(void) { return (Float64)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

/// The card gets a new name while a program still uses it. The calls of that program end with an error, its
/// buffer becomes silent, and the card that comes back notices nothing of it. The back goes on.
static void newName(void) {
    configure("Old name", 6);
    const AudioServerPlugInClientInfo info = {9, 4711, true, CFSTR("com.example.hangs")};
    CHECK(CALL(AddDeviceClient, THE_CARD.object, &info) == noErr, "A client comes");
    on(); startIO(CARD, 9);
    BOTH_WAYS { play(1000, 64); expectSound(1000, 64); }
    settleQueue();
    const Device old = THE_CARD, back = THE_BACK;
    const UInt32 told = atomic_load(&gToldDevices), config = atomic_load(&gToldConfig);
    const UInt32 clients = atomic_load(&gToldClients), requests = atomic_load(&gRequests);

    const Float64 begin = secondsNow();
    strcpy(gName, "New name");
    send(gName, 0);
    if (gGap > 0.1) {
        // From this moment on it is gone, for everybody and without waiting for anything.
        THE_CARD.exists = false;
        readNumbers();
        refuses(old.object, old.in, 6);
        values();
        CFArrayRef nobody = thing(CLIENTS);
        CHECK(CFArrayGetCount(nobody) == 0, "The program at the old card is still listed");
        CFRelease(nobody);
        // The back plays on alone. It hears what the card has played before, and then silence.
        gFrom = CARD; expectSound(1000, 64); expectSilence(2000, 64);
        gFrom = BACK; play(3000, 64);
        CHECK(atomic_load(&gToldDevices) <= told + 1, "The card is back too early, or this Mac is too slow");
        WAIT(atomic_load(&gToldDevices) == told + 1, "It is not told that the card is gone");
        WAIT(isStored(), "The new name is not stored");
        // Another name while it is away: it is not told twice, and it does not take longer.
        strcpy(gName, "Even newer"); send(gName, 0);
        checkConfig();
    }
    waitForCard(told);
    const Float64 away = secondsNow() - begin;
    CHECK(away >= gGap - 0.01 && away < gGap + 2, "It was away for %f s", away);
    CHECK(THE_CARD.object != old.object && THE_CARD.in != old.in && THE_CARD.out != old.out,
          "It has the old number");
    CHECK(THE_BACK.object == back.object && isRunning(BACK) && !isRunning(CARD), "The back went along");
    values();
    WAIT(atomic_load(&gToldConfig) > config && atomic_load(&gToldClients) == clients + 1 && isStored(),
         "News");
    // The old calls do not reach the new card.
    startIO(CARD, 1);
    refuses(old.object, old.in, 0);
    CHECK(isRunning(CARD), "A stop at the old card stops the new one");
    BOTH_WAYS { play(5000, 64); expectSound(5000, 64); }
    off();
    settleQueue();
    CHECK(atomic_load(&gToldDevices) == told + 2 && atomic_load(&gRequests) == requests,
          "News without a reason");
    properties(old.object);

    // Name and channels at once. The card comes back with the new number, and only the back has to change.
    configure("Both at once", 6);
    on();
    const UInt32 before = atomic_load(&gToldDevices), asked = atomic_load(&gRequests);
    strcpy(gName, "Together"), gWish = 33;
    send(gName, gWish);
    waitForCard(before);
    CHECK(THE_CARD.channels == 33 && THE_BACK.channels == 6, "Both at once");
    values();
    settleQueue();
    CHECK(atomic_load(&gRequests) == asked + 1, "%u requests", atomic_load(&gRequests) - asked);
    startIO(CARD, 1);
    BOTH_WAYS { play(9000, 64); expectSound(9000, 64); }
    allowAll(); values();
    CHECK(channelsNow() == 33 && atomic_load(&gToldDevices) == before + 2, "Both at once");
    WAIT(isStored(), "Both at once is not stored");
    stopIO(CARD, 1); stopIO(BACK, 1);
    printf("ok: a new name: the card is away for %.2f s, every late call ends well, and the new one never "
           "notices\n",
           away);
}

static void configuration(void) {
    configure("Tonewire", 16);
    // What is already true is neither told nor stored again. An empty dictionary and unknown things change
    // nothing.
    settleQueue();
    on();
    BOTH_WAYS play(1000, 4096);
    const UInt32 before = newsSoFar();
    CFMutableDictionaryRef unknown = newConfig(gName, gWish);
    CFDictionarySetValue(unknown, CFSTR("color"), CFSTR("red"));
    CFTypeRef current = thing(CONFIG);
    for (int i = 0; i < 20; i++) {
        send(gName, gWish); send(NULL, gWish); send(gName, 0); send(NULL, 0);
        CHECK(set(unknown) == noErr && set(current) == noErr, "Nothing new");
    }
    settleQueue();
    CHECK(newsSoFar() == before, "Nothing new, and yet it tells, stores or asks");
    BOTH_WAYS expectSound(1000, 4096);
    off();
    CFRelease(unknown), CFRelease(current);

    // A text that changes afterwards does not change the name.
    CFMutableStringRef soft = CFStringCreateMutable(NULL, 0);
    CFStringAppend(soft, CFSTR("A name that is about to change"));
    CFMutableDictionaryRef config = newDictionary();
    CFDictionarySetValue(config, CFSTR("name"), soft);
    UInt32 told = atomic_load(&gToldDevices);
    CHECK(set(config) == noErr, "A soft text");
    CFStringAppend(soft, CFSTR(", and how"));
    strcpy(gName, "A name that is about to change");
    waitForCard(told); values();
    CFRelease(soft), CFRelease(config);
    // The longest and the shortest name, and one with signs that need more than one unit.
    const char *names[] = {"1234567890123456789012345678901234567890123456789012345678901234", "A",
                           "Grüsse 🎹 & <x>"};
    for (int i = 0; i < 3; i++) { configure(names[i], 16); values(); WAIT(isStored(), "%s", names[i]); }

    // A wrong size, nothing at all, and read only.
    CFTypeRef good = newConfig("Never", 3), broken = newConfig("Never", 65), nothing = NULL;
    const AudioObjectPropertyAddress a = ADDRESS(CONFIG), clients = ADDRESS(CLIENTS);
    const AudioObjectPropertyAddress version = ADDRESS(VERSION);
    for (int i = 0; i < 2; i++) {
        const AudioObjectID place = i ? THE_BACK.object : (AudioObjectID)PLUGIN;
        #define SET_AT(address, size, value) CALL(SetPropertyData, place, 0, &address, 0, NULL, size, value)
        CHECK(SET_AT(a, 4, &good) == WRONG_SIZE && SET_AT(a, 16, &good) == WRONG_SIZE, "A wrong size at %u",
              place);
        CHECK(SET_AT(a, 8, NULL) == ILLEGAL && setAt(place, nothing) == ILLEGAL, "Nothing at %u", place);
        CHECK(setAt(place, broken) == ILLEGAL && setAt(place, kCFBooleanTrue) == ILLEGAL, "Nonsense at %u",
              place);
        CHECK(SET_AT(clients, 8, &good) == UNSUPPORTED && SET_AT(version, 8, &good) == UNSUPPORTED,
              "Read only");
        checkConfig();
        // What is set at one place is there at both, and told at both. `checkConfig` and `settleQueue` look.
        CFTypeRef other = newConfig(NULL, gWish = 7 + (UInt32)i);
        CHECK(setAt(place, other) == noErr, "Setting at %u", place);
        CFRelease(other);
        allowAll(); checkConfig(); settleQueue();
        CHECK(channelsNow() == 7 + (UInt32)i, "Set at %u, and nothing happens", place);
    }
    // At the card there is nothing of this, because every program sees that one.
    CHECK(CALL(SetPropertyData, THE_CARD.object, 0, &a, 0, NULL, 8, &good) == UNKNOWN, "Set at the card");
    CFRelease(good), CFRelease(broken);
    checkConfig();
    printf("ok: name and channels are told and stored once, and only if they are new\n");
}

/// Any value that a dictionary can contain.
static CFTypeRef newNonsense(int depth) {
    const SInt64 whole[] = {0, 1, 2, 32, 64, 65, -1, 256 + 5, (1ll << 32) + 5, INT64_MAX, INT64_MIN};
    const Float64 real[] = {16, 1, 64, 16.5, 0.999, 64.001, NAN, INFINITY, -INFINITY, 1e300, -16};
    switch (below(depth > 0 ? 8 : 6)) {
        case 0: return CFNumberCreate(NULL, kCFNumberSInt64Type, &whole[below(11)]);
        case 1: return CFNumberCreate(NULL, kCFNumberFloat64Type, &real[below(11)]);
        case 2: return CFRetain(CFSTR(""));
        case 3: return CFStringCreateWithFormat(NULL, NULL, CFSTR("%0*u"), 65 + below(5), 7);
        case 4: return CFRetain(below(2) ? (CFTypeRef)kCFBooleanTrue : (CFTypeRef)kCFNull);
        case 5: return CFDataCreate(NULL, (const UInt8[]){1, 2, 3, 4}, 4);
        case 6: {
            CFMutableArrayRef list = newArray();
            for (UInt32 n = below(10); n > 0; n--) {
                CFTypeRef one = newNonsense(depth - 1);
                CFArrayAppendValue(list, one), CFRelease(one);
            }
            return list;
        }
        default: {
            CFMutableDictionaryRef dictionary = newDictionary();
            const CFStringRef keys[] = {CFSTR("name"), CFSTR("channels"), CFSTR("ppm"), CFSTR("else")};
            for (int k = 0; k < 4; k++) if (below(3)) put(dictionary, keys[k], newNonsense(depth - 1));
            return dictionary;
        }
    }
}
/// Usually the one, sometimes nonsense.
static CFTypeRef almost(CFTypeRef good, UInt32 rarely) {
    if (below(rarely)) return good;
    CFRelease(good);
    return newNonsense(1);
}
/// A dictionary that is nearly right most of the time. With `rename` it may have another name.
static CFTypeRef newAttempt(bool rename) {
    CFMutableDictionaryRef config = newDictionary();
    char name[80];
    snprintf(name, sizeof name, "%.*s %u", (int)below(below(20) ? 10 : 66),
             "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz", below(4));
    if (below(2)) put(config, CFSTR("name"), almost(newText(rename ? name : gName), 6));
    if (below(4))
        put(config, CFSTR("channels"),
            almost(newNumber((SInt32)(below(8) ? 1 + below(MOST) : below(70))), 6));
    if (below(10) == 0) put(config, CFSTR("else"), newNonsense(2));
    return almost(config, 50);
}
/// What the interface says, calculated once more on its own. If `true`, `name` and `channels` are what must
/// count then.
static bool isAllowed(CFTypeRef value, char name[260], UInt32 *channels) {
    strcpy(name, gName), *channels = gWish;
    if (!value || CFGetTypeID(value) != CFDictionaryGetTypeID()) return false;
    CFTypeRef text = CFDictionaryGetValue(value, CFSTR("name"));
    CFTypeRef count = CFDictionaryGetValue(value, CFSTR("channels"));
    if (count) {
        Float64 number;
        if (CFGetTypeID(count) != CFNumberGetTypeID()) return false;
        CFNumberGetValue(count, kCFNumberFloat64Type, &number);
        if (!(number >= 1 && number <= MOST) || number != floor(number)) return false;
        *channels = (UInt32)number;
    }
    if (!text) return true;
    if (CFGetTypeID(text) != CFStringGetTypeID()) return false;
    if (CFStringGetLength(text) < 1 || CFStringGetLength(text) > 64) return false;
    return CFStringGetCString(text, name, 260, kCFStringEncodingUTF8);
}

/// Dictionaries made at random: one that is wrong changes nothing at all, one that is right exactly what it
/// says.
static void brokenDictionaries(void) {
    const int rounds = ONLY_THREADS ? 3000 : SLOW ? 12000 : 40000;
    int good = 0, renamed = 0;
    const int renames = namesInTenSeconds(rounds);
    for (int round = 0; round < rounds; round++) {
        CFTypeRef value = below(10) ? newAttempt(renamed < renames) : newNonsense(2);
        char name[260];
        UInt32 channels;
        const bool isGood = isAllowed(value, name, &channels), isRenamed = isGood && strcmp(name, gName) != 0;
        CFTypeRef before = thing(CONFIG);
        const UInt32 told = atomic_load(&gToldDevices);
        const OSStatus status = set(value);
        CHECK(status == (isGood ? noErr : ILLEGAL), "Status %s in round %d", four((UInt32)status), round);
        if (isGood) {
            strcpy(gName, name), gWish = channels;
            if (isRenamed) waitForCard(told), renamed++;
            checkConfig();
            // It asks for each device that has to change, exactly once.
            for (int n = (THE_CARD.channels != gWish) + (THE_BACK.channels != gWish); n > 0; n--) {
                AudioObjectID object;
                CHECK(requestComes(5, &object), "A request is missing in round %d", round);
                Device *device = object == THE_CARD.object ? &THE_CARD : &THE_BACK;
                CHECK(device->object == object && device->channels != gWish, "Request for %u", object);
                CHECK(CALL(PerformDeviceConfigurationChange, object, 0, NULL) == noErr, "Change");
                device->channels = gWish;
            }
            checkConfig();
            good++;
        } else {
            CFTypeRef after = thing(CONFIG);
            CHECK(CFEqual(before, after), "In round %d a broken dictionary changes something", round);
            CFRelease(after);
        }
        CHECK(CFGetTypeID(value) != CFDictionaryGetTypeID() || CFGetRetainCount(value) == 1,
              "It keeps the dictionary");
        CFRelease(before), CFRelease(value);
    }
    CHECK(good > rounds / 5 && good < rounds * 4 / 5 && renamed > 0, "One-sided: %d good of %d", good,
          rounds);
    configure("Tonewire", 16);
    AudioObjectID none;
    CHECK(!requestComes(0.05, &none), "One request too many");
    WAIT(isStored(), "Something else is stored");
    values();
    printf("ok: %d random dictionaries, %d good and %d broken, %d new names. A broken one changes nothing\n",
           rounds, good, rounds - good, renamed);
}

// MARK: - Clients

/// Each process has one bundle. Some have none.
static CFStringRef newBundleID(pid_t process) {
    if (process % 5 == 0) return NULL;
    return CFStringCreateWithFormat(NULL, NULL, CFSTR("com.example.a-rather-long-name.%d"), process);
}

/// `standing`: per process from 1000 on. 0: away, 1: open, 2: playing.
static void compareClients(const UInt8 *standing, UInt32 count, int round) {
    CFArrayRef list = thingAt(PLUGIN, CLIENTS), atBack = thingAt(THE_BACK.object, CLIENTS);
    CHECK(CFEqual(list, atBack), "At the back there are other clients");
    CFRelease(atBack);
    CHECK(CFGetTypeID(list) == CFArrayGetTypeID(), "Not an array");
    UInt32 wanted = 0;
    for (UInt32 i = 0; i < count; i++) wanted += standing[i] > 0;
    CHECK((UInt32)CFArrayGetCount(list) == wanted, "Round %d: %ld processes, not %u", round,
          CFArrayGetCount(list), wanted);
    static bool isSeen[1024];
    memset(isSeen, 0, sizeof isSeen);
    for (UInt32 i = 0; i < wanted; i++) {
        CFDictionaryRef one = CFArrayGetValueAtIndex(list, i);
        SInt32 process = -1;
        CHECK(CFNumberGetValue(CFDictionaryGetValue(one, CFSTR("pid")), kCFNumberSInt32Type, &process)
              && process >= 1000 && process < 1000 + (SInt32)count, "Process %d", process);
        const UInt32 n = (UInt32)process - 1000;
        CHECK(standing[n] > 0 && !isSeen[n], "Process %d is not there, or it is listed twice", process);
        isSeen[n] = true;
        const CFTypeRef plays = CFDictionaryGetValue(one, CFSTR("playing"));
        CHECK(plays == (standing[n] == 2 ? kCFBooleanTrue : kCFBooleanFalse), "Process %d plays, or not",
              process);
        CFStringRef bundle = newBundleID(process);
        const CFTypeRef listed = CFDictionaryGetValue(one, CFSTR("bundle"));
        CHECK(CFDictionaryGetCount(one) == (bundle ? 3 : 2)
                  && (bundle ? listed && CFEqual(listed, bundle) : !listed),
              "Bundle of process %d", process);
        if (bundle) CFRelease(bundle);
    }
    CFRelease(list);
}

/// Many clients come, start, stop and go in any order, at the card and at the back. The same number can be
/// another client at the back. Some go without stopping.
static void clients(void) {
    enum { NUMBERS = 100, PROCESSES = 40 };
    static struct { bool there; pid_t process; UInt32 running; } p[DEVICES][NUMBERS];
    CHECK(CALL(AddDeviceClient, THE_CARD.object, NULL) == ILLEGAL
          && CALL(RemoveDeviceClient, THE_CARD.object, NULL) == ILLEGAL, "Nobody comes");
    settleQueue();
    UInt32 running[DEVICES] = {0};
    static UInt8 before[PROCESSES], now[PROCESSES];
    compareClients(before, PROCESSES, -1);
    const int rounds = ONLY_THREADS ? 2000 : SLOW ? 10000 : 40000;
    for (int round = 0; round < rounds; round++) {
        const UInt32 d = below(3) ? CARD : BACK, n = below(NUMBERS), number = n * 7 + 1, what = below(10);
        const AudioObjectID object = gDevices[d].object;
        const UInt32 told = atomic_load(&gToldClients);
        if (what < 2 && (!p[d][n].there || below(10) == 0)) {
            // If a number comes once more without having gone, the new one counts.
            const pid_t process = 1000 + (pid_t)below(PROCESSES);
            CFStringRef bundle = newBundleID(process);
            const AudioServerPlugInClientInfo info = {number, process, true, bundle};
            CHECK(CALL(AddDeviceClient, object, &info) == noErr, "Coming");
            if (bundle) CFRelease(bundle);
            p[d][n].there = true; p[d][n].process = process; p[d][n].running = 0;
        } else if (what < 3) {
            const AudioServerPlugInClientInfo info = {number, 0, true, NULL};
            CHECK(CALL(RemoveDeviceClient, object, &info) == noErr, "Going");
            p[d][n].there = false; p[d][n].running = 0;
        } else if (what < 6 && running[d] < 400) {
            startIO(d, number);
            running[d]++;
            if (p[d][n].there) p[d][n].running++;
        } else if (running[d] > 0) {
            // Whoever never came or does not run may stop too, as long as anybody runs at all.
            stopIO(d, number);
            running[d]--;
            if (p[d][n].there && p[d][n].running > 0) p[d][n].running--;
        }
        // Whoever is at the back is never listed.
        memset(now, 0, sizeof now);
        for (int i = 0; i < NUMBERS; i++) {
            if (!p[CARD][i].there) continue;
            UInt8 *standing = &now[p[CARD][i].process - 1000];
            *standing = p[CARD][i].running > 0 ? 2 : *standing ? *standing : 1;
        }
        if (memcmp(before, now, sizeof now) != 0) {
            WAIT(atomic_load(&gToldClients) > told, "Round %d is not told about", round);
        } else if (round % 50 == 0) {
            usleep(200);
            CHECK(atomic_load(&gToldClients) == told, "Round %d is told about without a reason", round);
        }
        memcpy(before, now, sizeof now);
        if (round % 7 == 0) compareClients(now, PROCESSES, round);
    }
    for (UInt32 i = 0; i < DEVICES * NUMBERS; i++) {
        const AudioServerPlugInClientInfo info = {i / 2 * 7 + 1, 0, true, NULL};
        CALL(RemoveDeviceClient, gDevices[i % 2].object, &info);
    }
    for (UInt32 d = 0; d < DEVICES; d++) for (; running[d] > 0; running[d]--) stopIO(d, 0);

    // More than fit into the list: all of them may play, and afterwards it is empty again.
    enum { MANY = 700, PLACES = 512 };
    static UInt8 standing[MANY];
    for (UInt32 n = 0; n < MANY; n++) {
        CFStringRef bundle = newBundleID(1000 + (pid_t)n);
        const AudioServerPlugInClientInfo info = {n + 1, 1000 + (pid_t)n, true, bundle};
        CHECK(CALL(AddDeviceClient, THE_CARD.object, &info) == noErr, "Client %u", n);
        if (n % 2) startIO(CARD, n + 1);
        if (bundle) CFRelease(bundle);
        standing[n] = n < PLACES ? 1 + n % 2 : 0;
    }
    compareClients(standing, MANY, -2);
    for (UInt32 n = 0; n < MANY; n++) {
        const AudioServerPlugInClientInfo info = {n + 1, 1000 + (pid_t)n, true, NULL};
        if (n % 2) stopIO(CARD, n + 1);
        CHECK(CALL(RemoveDeviceClient, THE_CARD.object, &info) == noErr, "Client %u", n);
    }
    memset(standing, 0, sizeof standing);
    compareClients(standing, MANY, -3);
    CHECK(!isRunning(CARD) && !isRunning(BACK), "It is still running after all stops");
    printf("ok: %d steps with clients that come and go at the card and the back, and %d at once\n", rounds,
           MANY);
}

// MARK: - Changing the channels

/// The numbers where something could go wrong: the ends, and both sides of the old limit of 32.
static const UInt32 TRICKY[] = {1, 2, 8, 32, 33, 63, 64};
enum { TRICKY_COUNT = 7 };

/// The host allows the change of one device. `asks`: afterwards it asks what the driver does, as Apple
/// describes it. Otherwise it stops and starts.
static void allowOne(UInt32 d, bool asks) {
    Device *device = &gDevices[d];
    CHECK(CALL(PerformDeviceConfigurationChange, device->object, 0, NULL) == noErr, "Change of device %u", d);
    device->channels = gWish;
    // Before the new start it is silent, even though everybody writes and reads.
    static _Atomic SInt64 far = 700000000;
    const SInt64 a = atomic_fetch_add(&far, 1000);
    BOTH_WAYS {
        play(a, 32);
        for (UInt32 i = 0; i < 32 * MOST; i++) gBuffer[i] = 0;
        CHECK(exchange(&LISTENER, false, (Float64)a, 32, gBuffer) == noErr, "Reading");
        for (UInt32 i = 0; i < 32 * MOST; i++) CHECK(gBuffer[i] == 0, "There is sound before the start");
    }
    Boolean will;
    if (!asks) { stopIO(d, 1); startIO(d, 1); return; }
    for (int i = 0; i < 2; i++) {
        CHECK(CALL(WillDoIOOperation, device->object, 1, i ? WRITE : READ, &will, NULL) == noErr && will,
              "Question");
    }
    CHECK(isRunning(d), "A question does not change who is running");
}

/// From each of these numbers to each other one while a program plays: until the audio system allows it, the
/// sound goes on. Then it is silent for a moment, and right afterwards. In between only one of the two
/// devices has changed. Then those channels go through that both of them have.
static void changeWhilePlaying(void) {
    SInt64 a = 800000000;
    int cases = 0;
    for (int n = 0; n < TRICKY_COUNT * TRICKY_COUNT * 2; n++) {
        const UInt32 from = TRICKY[n / 2 / TRICKY_COUNT], to = TRICKY[n / 2 % TRICKY_COUNT];
        if (from == to) continue;
        setChannels(from);
        // A second program that nobody stops: so it is never the first start.
        on(); startIO(CARD, 2); startIO(BACK, 2);
        #define SOUNDS() BOTH_WAYS { play(a, 300); expectSound(a, 300); a += 300; }
        SOUNDS();
        const UInt32 told = atomic_load(&gToldConfig);
        gWish = to;
        send(NULL, to);
        settleQueue();
        CHECK(openRequests() == 2, "%u requests", openRequests());
        CHECK(formatOf(THE_CARD.in, kAudioStreamPropertyVirtualFormat).mChannelsPerFrame == from,
              "Changed too early");
        checkConfig(); SOUNDS();
        const UInt32 first = n % 2;
        AudioObjectID object;
        for (int i = 0; i < 2; i++) CHECK(requestComes(0, &object), "Request %d", i);
        allowOne(first, n % 4 < 2);
        checkConfig(); SOUNDS();
        allowOne(1 - first, n % 4 < 2);
        checkConfig(); SOUNDS();
        // What was played before goes only as far as there were channels then.
        off(); stopIO(CARD, 2); stopIO(BACK, 2);
        WAIT(atomic_load(&gToldConfig) == told + 1 && isStored(), "From %u to %u is not told once", from, to);
        cases++;
    }
    printf("ok: %d changes between 1, 2, 8, 32, 33, 63 and 64 channels while a program plays\n", cases);
}

/// All numbers of channels in a mixed order: properties, and both directions in several block sizes.
static void allNumbers(void) {
    const UInt32 sizes[] = {32, 100, 441, 512, 4096};
    UInt64 frames = 0;
    for (UInt32 i = 0; i < MOST; i++) {
        const SInt64 a = 1000000 + (SInt64)below(1000000);
        const UInt32 before = channelsNow();
        on(); gFrom = CARD; play(a, 64);
        // 21 and 64 have no common divisor. So each number comes exactly once, from small to large and back.
        setChannels(i * 21 % MOST + 1);
        const UInt32 K = channelsNow();
        startIO(CARD, 2); startIO(BACK, 2);
        // What was played before the change still counts, but only in the channels that both have.
        hear(a, 64);
        CHECK(rightIn(gHeard, K, a, 64, CARD, before < K ? before : K) == 64, "From %u to %u", before, K);
        values();
        BOTH_WAYS for (UInt32 n = 0; n < (SLOW ? 2 : 5); n++) {
            const UInt32 write = sizes[(i + n) % 5], read = sizes[(i + 2 * n + 1) % 5];
            const SInt64 begin = 124416000000LL + (SInt64)below(1000000), end = begin + 9000;
            for (SInt64 written = begin, heard = begin; heard < end; heard += read, frames += read) {
                for (; written < heard + read; written += write) play(written, write);
                expectSound(heard, read);
            }
        }
        off(); stopIO(CARD, 2); stopIO(BACK, 2);
    }
    printf("ok: all numbers of channels from 1 to 64: properties, and %llu frames both ways\n", frames);
}

/// The audio system breaks its promise and goes on with the old buffers after a change. Nothing may go beside
/// them, and at most there is silence. After the next start all is well again.
static void oldBuffers(void) {
    enum { FRAMES = 128 };
    const SInt64 a = 700000;
    int cases = 0;
    for (int n = 0; n < TRICKY_COUNT * TRICKY_COUNT * 4; n++) {
        const UInt32 from = TRICKY[n / 4 / TRICKY_COUNT], to = TRICKY[n / 4 % TRICKY_COUNT], d = n % 2;
        if (from == to) continue;
        setChannels(from);
        on();
        // Exactly as much memory as was needed before: the sanitizer sees every byte beside it.
        Float32 *buffer = malloc(FRAMES * from * sizeof(Float32));
        // Directly to the new number, or by detours.
        if (n % 4 > 1) { setChannels(from == 41 ? 42 : 41); setChannels(from == 5 ? 6 : 5); }
        setChannels(to);
        // The other one goes on in the right way, so that there would be something to hear.
        stopIO(1 - d, 1); startIO(1 - d, 1);
        gFrom = 1 - d; play(a, FRAMES);
        for (int round = 0; round < 3; round++) {
            for (UInt32 i = 0; i < FRAMES * from; i++) buffer[i] = 77;
            CHECK(exchange(&gDevices[d], false, a, FRAMES, buffer) == noErr, "Reading with an old buffer");
            for (UInt32 i = 0; i < FRAMES * from; i++) {
                CHECK(buffer[i] == 0 || (buffer[i] == 77 && i >= FRAMES), "From %u to %u: %f", from, to,
                      (double)buffer[i]);
            }
            for (UInt32 i = 0; i < FRAMES * from; i++) buffer[i] = 0;
            CHECK(exchange(&gDevices[d], true, a + 5000, FRAMES, buffer) == noErr,
                  "Writing with an old buffer");
        }
        free(buffer);
        stopIO(d, 1); startIO(d, 1);
        BOTH_WAYS { play(a, 512); expectSound(a, 512); }
        off();
        cases++;
    }
    printf("ok: %d changes after which the audio system goes on with old buffers, and no byte beside them\n",
           cases);
}

/// Several wishes shortly after each other, before the audio system agrees: in the end the last one counts.
/// One open request is enough.
static void inAHurry(void) {
    AudioObjectID object;
    setChannels(16);
    const UInt32 requests = atomic_load(&gRequests);
    for (UInt32 n = 1; n <= 60; n++) send(NULL, gWish = n);
    settleQueue();
    CHECK(atomic_load(&gRequests) == requests + 2, "%u requests, not two",
          atomic_load(&gRequests) - requests);
    allowAll(); checkConfig();
    CHECK(channelsNow() == 60, "Not the last one counts");
    // Back to what counts right now, while something else is still on its way: then nothing changes.
    send(NULL, 5); settleQueue(); send(NULL, 60);
    for (int i = 0; i < 2; i++) {
        CHECK(requestComes(5, &object) && CALL(PerformDeviceConfigurationChange, object, 0, NULL) == noErr,
              "Back");
    }
    checkConfig(); values();
    // The audio system refuses. All stays as it is, and whoever wants it once more is heard once more.
    for (int i = 0; i < 2; i++) {
        gWish = 7; send(NULL, 7);
        for (int k = 0; k < 2; k++) {
            CHECK(requestComes(5, &object), "After a refusal it does not ask any more");
            CHECK(CALL(AbortDeviceConfigurationChange, object, 0, NULL) == noErr, "Refused");
        }
        CHECK(channelsNow() == 60, "Refused, and changed anyway");
        checkConfig();
    }
    send(NULL, 7); allowAll(); checkConfig();
    CHECK(channelsNow() == 7, "After a refusal");

    const int rounds = SLOW ? 300 : 1500;
    int renames = namesInTenSeconds(rounds);
    for (int round = 0; round < rounds; round++) {
        const UInt32 told = atomic_load(&gToldDevices);
        bool isRenamed = false;
        for (UInt32 n = below(6) + 1; n > 0; n--) {
            if (renames > 0 && below(10) == 0) {
                snprintf(gName, sizeof gName, "Hurry %d %u", round, n);
                send(gName, 0), isRenamed = true, renames--;
            } else send(NULL, gWish = 1 + below(MOST));
            // Some requests are allowed at once, others much later, and some are refused.
            if (below(3) || !requestComes(0.0005, &object)) continue;
            if (below(4)) CALL(PerformDeviceConfigurationChange, object, 0, NULL);
            else CALL(AbortDeviceConfigurationChange, object, 0, NULL);
        }
        if (isRenamed) {
            // It may have come back in the middle, and gone away once more.
            WAIT(atomic_load(&gToldDevices) >= told + 2, "The card does not come back");
            settleQueue();
            UInt32 size = 0;
            AudioObjectID list[DEVICES];
            WAIT(FETCH(PLUGIN, DEVICE_LIST, &size, list) == noErr && size == 8,
                 "The card does not come back");
        }
        readNumbers();
        for (UInt32 d = 0; d < DEVICES; d++) {
            gDevices[d].channels =
                formatOf(gDevices[d].in, kAudioStreamPropertyVirtualFormat).mChannelsPerFrame;
        }
        // Whatever was refused is wished once more.
        send(gName, gWish);
        allowAll(); checkConfig();
        CHECK(THE_CARD.channels == gWish && THE_BACK.channels == gWish, "Round %d", round);
    }
    WAIT(isStored(), "Something else is stored");
    configure("Tonewire", 16);
    printf("ok: names and channels in a hurry, %d times, also with refusals, and nothing gets lost\n",
           rounds);
}

// MARK: - Random requests

static void randomRequests(UInt32 rounds) {
    configure("Random", 24);
    settleQueue();
    const UInt32 K = 24;
    AudioServerPlugInDriverInterface *others = *T;
    UInt32 answered = 0, started[DEVICES] = {0};
    const AudioObjectID objects[] = {0, PLUGIN, PLUGIN, THE_CARD.object + 3, THE_CARD.object + 256,
                                     THE_CARD.object, THE_CARD.in, THE_CARD.out, THE_BACK.object, THE_BACK.in,
                                     THE_BACK.out, THE_CARD.out};
    const UInt32 scopes[] = {G, I, O, 'ptru', '****'}, elements[] = {0, 0, 0, 1, K, K + 1, 0xFFFFFFFF};
    const Float64 times[] = {0, -50, 1e6, 1e15, NAN, INFINITY, -1e300};
    for (UInt32 round = 0; round < rounds; round++) {
        AudioServerPlugInDriverRef driver = below(50) ? T : below(2) ? NULL : &others;
        const UInt32 anything = (UInt32)randomNumber();
        const AudioObjectID object = below(10) ? objects[below(12)] : below(2) ? below(4096) : anything;
        const AudioObjectPropertyAddress a = {
            below(20) == 0 ? CONFIG : below(10) ? ALL[below(ALL_COUNT)].what : anything,
            below(10) ? scopes[below(5)] : anything, below(10) ? elements[below(7)] : anything};
        const AudioObjectPropertyAddress *address = below(200) ? &a : NULL;
        const Property *p = driver == T && address ? propertyOf(object, &a) : NULL;
        const UInt32 size = below(4) ? below(64) : below(2000);
        UInt32 d;
        Where where;
        const bool isDevice = isObject(object, &d, &where) && where == AT_DEVICE && driver == T;
        CFTypeRef text = CFSTR("abc");
        UInt32 classes[8];
        for (int i = 0; i < 8; i++) classes[i] = below(2) ? kAudioStreamClassID : (UInt32)randomNumber();
        const bool translates = a.mSelector == kAudioPlugInPropertyTranslateUIDToDevice;
        const void *q = below(3) == 0 ? NULL : translates ? (const void *)&text : classes;
        const UInt32 qSize = translates ? (below(4) ? 8 : below(8)) : q ? below(33) : 0;
        OSStatus status = noErr;
        switch (below(14)) {
            case 0:
                CHECK(((*T)->HasProperty(driver, object, 0, address) != 0) == (p != NULL), "%s",
                      four(a.mSelector));
                break;
            case 1: {
                Boolean yes;
                status = (*T)->IsPropertySettable(driver, object, 0, address, below(100) ? &yes : NULL);
                break;
            }
            case 2: {
                UInt32 is;
                status =
                    (*T)->GetPropertyDataSize(driver, object, 0, address, qSize, q, below(100) ? &is : NULL);
                break;
            }
            case 3: case 4: case 5: {
                // Exactly as much memory as it is told: the sanitizer sees every byte beside it, and without
                // one the colored edge does.
                UInt8 *room = malloc(size + 16);
                memset(room + size, COLOR, 16);
                UInt32 given = 0;
                status = (*T)->GetPropertyData(driver, object, 0, address, qSize, q, size, &given, room);
                for (int i = 0; i < 16; i++)
                    CHECK(room[size + i] == COLOR, "%s: beside its room", four(a.mSelector));
                if (status == noErr) {
                    CHECK(p && given <= size, "%s at %u", four(a.mSelector), object);
                    if (p->kind == TEXT || p->kind == THING) giveBack(room);
                }
                free(room);
                break;
            }
            case 6: {
                UInt8 *value = malloc(size ? size : 1);
                for (UInt32 i = 0; i < size; i++) value[i] = (UInt8)randomNumber();
                // The configuration, the clock and the key are pointers. The audio system never passes on an invented
                // one, but all real nonsense behind it. Nothing valid is in here, otherwise everything would
                // change in the middle.
                CFTypeRef one = NULL;
                const bool isThing = a.mSelector == CONFIG || a.mSelector == CLOCK || a.mSelector == SHARE;
                if (isThing && size >= 8) {
                    char name[260];
                    UInt32 channels;
                    do {
                        if (one) CFRelease(one);
                        one = newNonsense(2);
                    } while (isAllowed(one, name, &channels));
                    memcpy(value, &one, 8);
                }
                const Float64 rate = below(2) ? 44100 : 48000;
                if (!one && size >= 8 && below(2)) memcpy(value, &rate, 8);
                const UInt32 told = below(2) && p && p->size <= size ? p->size : size;
                status = (*T)->SetPropertyData(driver, object, 0, address, qSize, q, told, value);
                free(value);
                if (one) CFRelease(one);
                break;
            }
            case 7:
                status = (*T)->StartIO(driver, object, below(9));
                CHECK((status == noErr) == isDevice, "Start of %u", object);
                if (status == noErr) started[d]++;
                break;
            case 8:
                status = (*T)->StopIO(driver, object, below(9));
                CHECK((status == noErr) == (isDevice && started[d] > 0), "Stop of %u", object);
                if (status == noErr) started[d]--;
                break;
            case 9: {
                Float64 frame; UInt64 time, seed;
                status = (*T)->GetZeroTimeStamp(driver, object, 0, below(50) ? &frame : NULL,
                                                below(50) ? &time : NULL, &seed);
                break;
            }
            case 10: {
                const UInt32 frames = below(8),
                             what = below(3) ? (below(2) ? READ : WRITE) : (UInt32)randomNumber();
                Float32 *buffer = calloc(frames * K + 1, 4);
                AudioServerPlugInIOCycleInfo cycle = {0};
                cycle.mInputTime.mSampleTime = times[below(7)] + below(100);
                cycle.mOutputTime.mSampleTime = times[below(7)] + below(100);
                status = (*T)->DoIOOperation(driver, object, objects[below(12)], 0, what, frames,
                                             below(50) ? &cycle : NULL, below(50) ? buffer : NULL, NULL);
                free(buffer);
                break;
            }
            case 11:
                status = below(2)
                    ? (*T)->PerformDeviceConfigurationChange(driver, object, randomNumber(), NULL)
                    : (*T)->AbortDeviceConfigurationChange(driver, object, randomNumber(), NULL);
                CHECK((status == noErr) == isDevice, "Change of %u", object);
                break;
            default: {
                const AudioServerPlugInClientInfo info = {below(9), (pid_t)below(5), true,
                                                          below(2) ? CFSTR("com.example") : NULL};
                const AudioServerPlugInClientInfo *pointer = below(50) ? &info : NULL;
                status = below(2) ? (*T)->AddDeviceClient(driver, object, pointer)
                                  : (*T)->RemoveDeviceClient(driver, object, pointer);
            }
        }
        if (driver != T) CHECK(status == noErr || status == NO_OBJECT, "Foreign driver");
        answered += status == noErr;
    }
    for (UInt32 i = 0; i < DEVICES; i++) {
        for (; started[i] > 0; started[i]--) stopIO(i, 0);
        CHECK(!isRunning(i), "It is still running after all stops");
        for (UInt32 n = 0; n < 9; n++) {
            const AudioServerPlugInClientInfo info = {n, 0, true, NULL};
            CALL(RemoveDeviceClient, gDevices[i].object, &info);
        }
        setActive(gDevices[i].in, 1), setActive(gDevices[i].out, 1);
    }
    settleQueue();
    AudioObjectID none;
    CHECK(!requestComes(0.05, &none), "A request without a reason");
    values();
    printf("ok: %u random requests, %u answered and %u refused, and no byte beside its room\n", rounds,
           answered, rounds - answered);
}

// MARK: - At the same time

static _Atomic bool gDone;
static UInt32 gWay;   // for the threads. It is fixed before they begin
static _Atomic SInt64 gWritten;
static _Atomic UInt64 gSounding[3], gSilent[3];

/// Did the threads get in each other's way already? With starts in between, the ring is always empty where it
/// is about to be written.
static bool gEmpties;
static bool isEnough(void) {
    return atomic_load(&gSounding[0]) > 0 && atomic_load(&gSilent[1]) > 0 && atomic_load(&gSilent[2]) > 0
        && (gEmpties || (atomic_load(&gSounding[1]) > 0 && atomic_load(&gSounding[2]) > 0));
}
static void *writer(void *nothing) {
    (void)nothing;
    gFrom = gWay;
    const SInt64 rounds = SLOW ? 10 : 40;
    for (SInt64 t = 0; t < rounds * RING || (!isEnough() && t < 2000 * RING); t += 128) {
        play(t, 128);
        atomic_store(&gWritten, t + 128);
    }
    atomic_store(&gDone, true);
    return NULL;
}
/// Reader 0 follows the writer closely. Reader 1 reads exactly the slots that it is about to write over, and
/// reader 2 those that it is writing right now.
static void *reader(void *number) {
    const int who = (int)(intptr_t)number;
    gFrom = gWay;
    gRandom += (UInt64)who * 977;
    while (!atomic_load(&gDone)) {
        const SInt64 at = atomic_load(&gWritten), jitter = (SInt64)below(160);
        const SInt64 frame = who == 0 ? at - 256 : who == 1 ? at - RING + jitter - 16 : at + jitter - 32;
        hear(frame, 32);
        const UInt32 sounding = right(frame, 32);
        atomic_fetch_add(&gSounding[who], sounding);
        atomic_fetch_add(&gSilent[who], 32 - sounding);
    }
    return NULL;
}
/// What programs do besides, while the sound is running.
static void *asker(void *nothing) {
    (void)nothing;
    gRandom += 4711;
    static UInt8 room[8192];
    while (!atomic_load(&gDone)) {
        UInt32 size;
        const Property *p = &PROPERTIES[below(PROPERTY_COUNT)];
        const Device *device = &gDevices[below(2)];
        const bool isName = p->what == kAudioObjectPropertyElementName;
        const AudioObjectPropertyAddress a = {p->what, p->scopes & 1 ? G : I, isName ? 1 : 0};
        const AudioObjectID stream = p->where == AT_INPUT ? device->in : device->out;
        const AudioObjectID whole = p->where == AT_BACK ? THE_BACK.object : device->object;
        const bool isStream = p->where == AT_INPUT || p->where == AT_OUTPUT;
        const AudioObjectID object = p->where == AT_PLUGIN ? (AudioObjectID)PLUGIN
            : isStream                                     ? stream
                                                           : whole;
        const OSStatus status = CALL(GetPropertyData, object, 0, &a, 0, NULL, sizeof room, &size, room);
        if (status == noErr && (p->kind == TEXT || p->kind == THING)) giveBack(room);
        for (UInt32 d = 0; d < DEVICES; d++) {
            startIO(d, 5);
            CHECK(momentOf(d).seed > 0, "Time");
            stopIO(d, 5);
        }
        setActive(THE_CARD.in, below(2));
        send(gName, gWish);   // Nothing new, so it disturbs nobody
    }
    return NULL;
}

/// First with a program that is already running. With `empties` without one: then the asker is the first
/// again and again, and its start empties the rings in the middle of everything. The audio system is never
/// that strict.
static void atOnce(bool empties) {
    gWay = gFrom, gEmpties = empties;
    atomic_store(&gDone, false), atomic_store(&gWritten, 0);
    for (int i = 0; i < 3; i++) atomic_store(&gSounding[i], 0), atomic_store(&gSilent[i], 0);
    on();
    if (empties) off();
    pthread_t threads[5];
    pthread_create(&threads[0], NULL, writer, NULL);
    for (intptr_t i = 0; i < 3; i++) pthread_create(&threads[1 + i], NULL, reader, (void *)i);
    pthread_create(&threads[4], NULL, asker, NULL);
    for (int i = 0; i < 5; i++) pthread_join(threads[i], NULL);
    if (!empties) off();
    setActive(THE_CARD.in, 1);
    CHECK(isEnough(), "The threads never got in each other's way, so this says nothing");
    #define N(what, i) atomic_load(&what[i])
    printf("ok: five threads at once, %u channels %s%s, never half a frame "
           "(sound/silent: close %llu/%llu, written over %llu/%llu, being written %llu/%llu)\n",
           channelsNow(), gFrom == CARD ? "card to back" : "back to card", empties ? " with starts" : "",
           N(gSounding, 0), N(gSilent, 0), N(gSounding, 1), N(gSilent, 1), N(gSounding, 2), N(gSilent, 2));
}

// MARK: - Under way

/// An audio system that keeps its promise: for a change it stops the sound at this device, and afterwards it
/// makes new buffers. Three threads want something else all the time.
enum { BLOCK = 128 };
typedef struct { pthread_rwlock_t running; Device device; } Live;
static Live gLive[DEVICES];
static _Atomic UInt32 gRebuilt, gReturned;
static _Atomic SInt64 gReaderAt[DEVICES];
static _Atomic bool gSoundOff, gWishesOff;
static _Atomic UInt64 gGoodFrames[DEVICES];

/// Reads anew which card there is. Calls to the old one still come until this gets its turn.
static void compareCard(void) {
    AudioObjectID list[DEVICES];
    UInt32 size;
    CHECK(FETCH(PLUGIN, DEVICE_LIST, &size, list) == noErr && size >= 4, "List of devices");
    const AudioObjectID new = size == 8 ? list[0] : 0;
    Live *live = &gLive[CARD];
    if (new == live->device.object) return;
    pthread_rwlock_wrlock(&live->running);
    const AudioServerPlugInClientInfo info = {1, 2000, true, CFSTR("com.example.live")};
    const AudioObjectID old = live->device.object;
    if (old) {
        CHECK(CALL(StopIO, old, 1) == NO_DEVICE && CALL(RemoveDeviceClient, old, &info) == NO_DEVICE,
              "Tidying up");
    }
    live->device = (Device){0};
    AudioStreamBasicDescription f;
    AudioObjectID streams[2];
    // It may be gone again already. Then the next list comes right away.
    if (new && FETCH(new, ADDRESS(kAudioDevicePropertyStreams), &size, streams) == noErr
        && FETCH(streams[0], ADDRESS(kAudioStreamPropertyVirtualFormat), &size, f) == noErr
        && CALL(AddDeviceClient, new, &info) == noErr && CALL(StartIO, new, 1) == noErr) {
        live->device = (Device){true, f.mChannelsPerFrame, new, streams[0], streams[1]};
        atomic_fetch_add(&gReturned, 1);
    }
    pthread_rwlock_unlock(&live->running);
}

static void *rebuilder(void *nothing) {
    (void)nothing;
    gRandom += 31;
    AudioObjectID object;
    while (!atomic_load(&gSoundOff)) {
        compareCard();
        if (!requestComes(0.002, &object)) continue;
        Live *live = &gLive[object == gLive[BACK].device.object ? BACK : CARD];
        pthread_rwlock_wrlock(&live->running);
        const bool isIt = live->device.object == object;
        if (isIt) CALL(StopIO, object, 1);
        const OSStatus status = below(10) == 0 ? CALL(AbortDeviceConfigurationChange, object, 0, NULL)
                                               : CALL(PerformDeviceConfigurationChange, object, 0, NULL);
        AudioStreamBasicDescription f;
        UInt32 size;
        // Maybe the card has just gone away. Then a new list comes, and until then the old buffers count.
        if (isIt && status == noErr
            && FETCH(live->device.in, ADDRESS(kAudioStreamPropertyVirtualFormat), &size, f) == noErr) {
            live->device.channels = f.mChannelsPerFrame;
        }
        if (isIt) CALL(StartIO, object, 1);
        atomic_fetch_add(&gRebuilt, 1);
        pthread_rwlock_unlock(&live->running);
        usleep(SLOW ? 500 : 100);
    }
    return NULL;
}

/// A call to a device that may have gone away just now.
static OSStatus tryExchange(const Device *device, bool out, SInt64 frame, Float32 *buffer) {
    AudioServerPlugInIOCycleInfo cycle = {0};
    cycle.mInputTime.mSampleTime = cycle.mOutputTime.mSampleTime = (Float64)frame;
    gOnRealTimePath = true;
    const OSStatus status = CALL(DoIOOperation, device->object, out ? device->out : device->in, 1,
                                 out ? WRITE : READ, BLOCK, &cycle, buffer, NULL);
    gOnRealTimePath = false;
    CHECK(status == noErr || status == NO_DEVICE, "Status %s", four((UInt32)status));
    return status;
}

/// Writes at both devices, block by block. It waits for the readers, otherwise it would overtake them in the
/// ring. The buffers have exactly the size that the device needed at its last start.
static void *liveWriter(void *nothing) {
    (void)nothing;
    for (SInt64 at = atomic_load(&gWritten); !atomic_load(&gSoundOff); at += BLOCK) {
        while (!atomic_load(&gSoundOff)
               && (at - atomic_load(&gReaderAt[0]) > RING / 2 || at - atomic_load(&gReaderAt[1]) > RING / 2))
            usleep(50);
        for (UInt32 d = 0; d < DEVICES; d++) {
            pthread_rwlock_rdlock(&gLive[d].running);
            const Device *device = &gLive[d].device;
            if (device->exists) {
                Float32 *buffer = malloc(BLOCK * device->channels * sizeof(Float32));
                fill(buffer, at, BLOCK, d, device->channels);
                tryExchange(device, true, at, buffer);
                free(buffer);
            }
            pthread_rwlock_unlock(&gLive[d].running);
        }
        atomic_store(&gWritten, at + BLOCK);
        if (!SLOW) usleep(30);
    }
    return NULL;
}
/// One reader at each device.
static void *liveReader(void *number) {
    const UInt32 d = (UInt32)(intptr_t)number;
    for (SInt64 at = atomic_load(&gReaderAt[d]); !atomic_load(&gSoundOff);) {
        if (at + BLOCK > atomic_load(&gWritten)) { sched_yield(); continue; }
        pthread_rwlock_rdlock(&gLive[d].running);
        const Device *device = &gLive[d].device;
        if (device->exists) {
            const UInt32 count = BLOCK * device->channels;
            Float32 *buffer = malloc(count * sizeof(Float32));
            for (UInt32 i = 0; i < count; i++) buffer[i] = 88;
            if (tryExchange(device, false, at, buffer) == noErr) {
                atomic_fetch_add(&gGoodFrames[d], rightIn(buffer, device->channels, at, BLOCK, 1 - d, 0));
            } else {
                // Just gone: it becomes silent. If the next one is already there, the driver leaves the
                // buffer alone.
                for (UInt32 i = 0; i < count; i++)
                    CHECK(buffer[i] == 0 || buffer[i] == 88, "Sound from an old card");
            }
            free(buffer);
        }
        pthread_rwlock_unlock(&gLive[d].running);
        at += BLOCK;
        atomic_store(&gReaderAt[d], at);
    }
    return NULL;
}

static pthread_mutex_t gWishBolt = PTHREAD_MUTEX_INITIALIZER;
static void *wisher(void *number) {
    const UInt32 who = (UInt32)(intptr_t)number;
    gRandom += who * 9999 + 1;
    while (!atomic_load(&gWishesOff)) {
        pthread_mutex_lock(&gWishBolt);
        // Often a name too, but with the real bundle rarely: the card would hardly ever be there.
        const bool isRenamed = below(gGap > 0.1 ? 2000 : 8) == 0;
        if (isRenamed) snprintf(gName, sizeof gName, "Name %u of %u", below(1000), who);
        gWish = below(3) ? 1 + below(MOST) : TRICKY[below(TRICKY_COUNT)];
        send(isRenamed || below(2) ? gName : NULL, gWish);
        if (below(3) == 0) lead((Float64)below(1001) - 500);
        pthread_mutex_unlock(&gWishBolt);
        do usleep(below(600)); while (openRequests() > 10);
    }
    return NULL;
}
/// Asks for anything, also at objects that may be gone already.
static void *liveAsker(void *nothing) {
    (void)nothing;
    gRandom += 4711;
    static UInt8 room[8192];
    while (!atomic_load(&gWishesOff)) {
        AudioObjectID list[DEVICES];
        UInt32 size;
        CHECK(FETCH(PLUGIN, DEVICE_LIST, &size, list) == noErr && size >= 4, "List of devices");
        const AudioObjectID device = list[below(size / 4)];
        for (int i = 0; i < 20; i++) {
            const Property *p = &PROPERTIES[below(PROPERTY_COUNT)];
            const bool isName = p->what == kAudioObjectPropertyElementName;
            const AudioObjectPropertyAddress a = {p->what, p->scopes & 1 ? G : I,
                                                  isName ? 1 + below(MOST) : 0};
            const UInt32 part = p->where == AT_INPUT ? 1 : p->where == AT_OUTPUT ? 2 : 0;
            const AudioObjectID object = p->where == AT_PLUGIN ? (AudioObjectID)PLUGIN
                : p->where == AT_BACK ? atomic_load(&gBack) : device + part;
            const OSStatus status = CALL(GetPropertyData, object, 0, &a, 0, NULL, sizeof room, &size, room);
            if (status == noErr && (p->kind == TEXT || p->kind == THING)) giveBack(room);
            CHECK(status == noErr || status == NO_OBJECT || status == UNKNOWN || status == WRONG_SIZE,
                  "Status %s", four((UInt32)status));
        }
        usleep(below(300));
    }
    return NULL;
}

static void underWay(void) {
    configure("Under way", 8);
    atomic_store(&gSoundOff, false), atomic_store(&gWishesOff, false);
    atomic_store(&gWritten, 1000000);
    for (UInt32 d = 0; d < DEVICES; d++) {
        atomic_store(&gReaderAt[d], 1000000), atomic_store(&gGoodFrames[d], 0);
        pthread_rwlock_init(&gLive[d].running, NULL);
        gLive[d].device = gDevices[d];
        startIO(d, 1);
    }
    const UInt32 rebuilt = atomic_load(&gRebuilt), returned = atomic_load(&gReturned);
    pthread_t sound[4], wishes[4];
    pthread_create(&sound[0], NULL, rebuilder, NULL);
    pthread_create(&sound[1], NULL, liveWriter, NULL);
    for (intptr_t d = 0; d < DEVICES; d++) pthread_create(&sound[2 + d], NULL, liveReader, (void *)d);
    for (intptr_t i = 0; i < 3; i++) pthread_create(&wishes[i], NULL, wisher, (void *)i);
    pthread_create(&wishes[3], NULL, liveAsker, NULL);
    const UInt32 target = ONLY_THREADS ? 300 : SLOW ? 800 : 3000, names = gGap > 0.1 ? 2 : target / 10;
    WAIT_FOR(600, atomic_load(&gRebuilt) - rebuilt >= target && atomic_load(&gReturned) - returned >= names,
         "Hardly any change");
    atomic_store(&gWishesOff, true);
    for (int i = 0; i < 4; i++) pthread_join(wishes[i], NULL);
    // The last wish must count, whatever else is still on its way. What was refused, the app wishes once
    // more.
    bool isGood = false;
    for (int i = 0; i < 2000 && !isGood; i++) {
        send(gName, gWish);
        usleep(3000);
        CFTypeRef config = thing(CONFIG);
        isGood = isConfig(config, gName, gWish);
        CFRelease(config);
    }
    CHECK(isGood, "In the end the last wish does not count");
    // And after all that everything sounds again, without a gap.
    UInt32 size = 0;
    AudioObjectID list[DEVICES];
    WAIT(FETCH(PLUGIN, DEVICE_LIST, &size, list) == noErr && size == 8, "The card does not come back");
    WAIT(openRequests() == 0, "Requests are left over");
    const SInt64 then = atomic_load(&gWritten) + 2 * RING;
    #define ALL_READ(frame) (atomic_load(&gReaderAt[0]) > (frame) && atomic_load(&gReaderAt[1]) > (frame))
    WAIT_FOR(300, ALL_READ(then), "After all changes nothing goes on");
    const UInt64 good[DEVICES] = {atomic_load(&gGoodFrames[0]), atomic_load(&gGoodFrames[1])};
    WAIT_FOR(300, ALL_READ(then + 2 * RING), "After all changes nothing goes on");
    for (int d = 0; d < DEVICES; d++) {
        CHECK(atomic_load(&gGoodFrames[d]) - good[d] >= RING, "After all changes it is silent at device %d",
              d);
    }
    atomic_store(&gSoundOff, true);
    for (int i = 0; i < 4; i++) pthread_join(sound[i], NULL);
    readNumbers();
    for (UInt32 d = 0; d < DEVICES; d++) {
        gDevices[d].channels = gWish;
        stopIO(d, 1);
        CHECK(!isRunning(d), "After all stops device %u is still running", d);
        pthread_rwlock_destroy(&gLive[d].running);
    }
    allowAll(); values();
    WAIT(isStored(), "Something else is stored");
    printf("ok: under way, with three threads that want something else: %u changes, %u new names; %llu "
           "frames at the "
           "back and %llu at the card, and never a wrong one\n",
           atomic_load(&gRebuilt) - rebuilt, atomic_load(&gReturned) - returned,
           atomic_load(&gGoodFrames[BACK]), atomic_load(&gGoodFrames[CARD]));
    configure("Tonewire", 16);
}

// MARK: - Measuring

/// So long a call takes on average, in microseconds. It takes the fastest of many rounds, because in the
/// others something else got its turn in between.
static double duration(UInt32 d, bool out, UInt32 frames) {
    double best = 1e9;
    for (int round = 0; round < 200; round++) {
        const Float64 begin = secondsNow();
        for (int i = 0; i < 20; i++)
            exchange(&gDevices[d], out, (Float64)(i * (SInt64)frames), frames, gBuffer);
        best = fmin(best, (secondsNow() - begin) / 20 * 1e6);
    }
    return best;
}
static double megabytes(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    CHECK(task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS, "Memory");
    return (double)info.phys_footprint / 1048576;
}
static void measure(void) {
    memset(gBuffer, 0, sizeof gBuffer),
        memset(gHeard, 0, sizeof gHeard); // so that they count from the beginning
    const double idle = megabytes();
    on();
    const double running = megabytes();
    off();
    printf("Memory: %.1f MB as soon as the first program plays, and it stays\n", running - idle);
    const struct {
        UInt32 channels, frames;
    } cases[] = {{2, 512}, {2, 64}, {16, 512}, {64, 512}, {64, 64}, {64, 4096}};
    for (int i = 0; i < 6; i++) {
        const UInt32 frames = cases[i].frames;
        setChannels(cases[i].channels);
        on();
        double there = 0, back = 0;
        BOTH_WAYS {
            const double write = duration(gFrom, true, frames);
            play(0, 20 * frames < RING ? 20 * frames : RING);   // so that there is something to read
            const double read = duration(1 - gFrom, false, frames);
            *(gFrom == CARD ? &there : &back) = write + read;
            printf("  %2u channels, %4u frames, %s: write %.1f µs, read %.1f µs\n", cases[i].channels, frames,
                   gFrom == CARD ? "card to back" : "back to card", write, read);
        }
        const double time = frames / 48000.0 * 1e6;
        printf("%2u channels, %4u frames, there and back: %.1f µs of %.0f µs, that is %.2f %%\n",
               cases[i].channels, frames, there + back, time, (there + back) / time * 100);
        CHECK(there + back < time / 4, "Too slow");
        off();
    }
}

static void crashed(int signal) {
    // So that the counter-tests leave no crash reports behind. A text and an exit are all that is allowed
    // here.
    const char text[] = "FAILED: the driver has crashed\n";
    (void)signal;
    write(1, text, sizeof text - 1);
    _exit(1);
}

int main(int count, char **words) {
    if (count < 2) {
        printf("driver <bundle> [random requests] [empty|good|broken], or: driver <bundle> measure\n");
        return 1;
    }
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (!SLOW)
        for (int s = 0; s < 5; s++) signal((int[]){SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT}[s], crashed);
    const char *gap = getenv("TONEWIRE_GAP_MS");
    if (gap && gap[0]) gGap = atof(gap) / 1000;
    gRequestIsThere = dispatch_semaphore_create(0);
    loadBundle(words[1]);
    if (count > 2 && strcmp(words[2], "measure") == 0) { start("empty"); measure(); return 0; }

    start(count > 3 ? words[3] : "empty");
    values();
    properties(0);
    foreignPointers();
    startAndStop();
    newName();
    configuration();
    brokenDictionaries();
    clients();
    rateAndFormat();
    clocks();
    ledClock();
    changeWhilePlaying();
    if (!ONLY_THREADS) { allNumbers(); oldBuffers(); }
    for (int n = 0; n < TRICKY_COUNT; n++) {
        setChannels(TRICKY[n]);
        if (!ONLY_THREADS || n == 6) properties(0);
        if (!ONLY_THREADS) BOTH_WAYS { silence(); blocks(n != 1 && n != 6); }
    }
    inAHurry();
    randomRequests(count > 2 ? (UInt32)atoi(words[2]) : 1000000);
    for (int n = 0; n < 2; n++) {
        setChannels(n ? 64 : 2);
        BOTH_WAYS { atOnce(false); atOnce(true); }
    }
    underWay();
    printf("ok: everything\n");
    return 0;
}

// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// The sound card "Tonewire", and behind it a hidden back for our app. What a program plays into the card
// comes out at the inputs of the back. What the app plays into the back comes out at the inputs of the card.
// Channel c of the one is always channel c of the other. The card never hears itself.
//
// This file runs in the audio system of macOS, in a process of its own. So everywhere in here:
//  - On the real-time path (CA_REALTIME_API) there is no lock, no memory is allocated and nobody else is
//    called. What it shares with others is atomic: the state of each device, and the rings. The compiler
//    checks that too.
//  - There is one single lock, `gLock`, for everything else. The state changes only under it as well. Whoever
//    holds it never calls the host, which is what Apple calls the audio system.
//  - Only `gQueue` calls the host, one thing after the other: it asks for changes, tells what is new and
//    stores it. The one exception is `load`, before there are any devices.
//  - A device that goes away frees nothing that a late call could still need. When it comes back it has other
//    numbers, and calls to the old one end with an error.
//  - All questions about properties go through `ask`. So no answer can ever contradict another.
//  - The driver never uses Core Audio itself. AudioServerPlugIn.h forbids that.
//  - What programs play also goes into a memory that our app can read, see "Sharing". Nobody else gets it.
//
// It is based on AudioServerPlugIn.h and AudioHardwareBase.h from Apple's SDK. To recognise our app it asks
// the kernel who signed it, see `refusal`.
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

// After Core Audio, so that the compiler checks the real-time path in there too.
#include "Share/include/tonewire_share.h"

/// The version of the driver. It is written only here, and build.sh puts it into the bundle too. It rises
/// when the driver changes, and only then: that is how the app sees whether the installed one is outdated.
#define VERSION "3"

#define BUNDLE_ID "org.tonewire.driver"
#define CARD_UID "org.tonewire.card"
#define BACK_UID "org.tonewire.back"
#define MODEL_UID "org.tonewire.model"
#define MANUFACTURER "Tonewire"
/// The app that may have what programs play, and who must have signed it, see "Sharing". Only a test asks for
/// somebody else.
#ifndef APP_ID
#define APP_ID "org.tonewire.mac"
#define APP_TEAM ourTeam()
#endif
// Also only for tests, where the driver runs inside of the program that asks. In the audio system, this would
// only be the audio system itself.
#ifdef TRUSTS_ITSELF
#define TRUSTS(process) ((process) == getpid())
#endif
// kAudioDevicePropertyWantsStreamFormatsRestored. Xcode knows this name only since version 27.
#define WANTS_STREAM_FORMATS_RESTORED 'resf'

/// What only this driver has, see `own`. The app writes the same five.
enum { OWN_VERSION = 'tver', OWN_CONFIG = 'tcfg', OWN_CLIENTS = 'tcli', OWN_CLOCK = 'tclk' };
enum { OWN_SHARE = 'tshr' };

enum { CARD = 0, BACK = 1, DEVICES = 2 };
enum { CHANNELS = 64, FIRST_CHANNELS = 2, NAME_LIMIT = 64 };
#define FIRST_NAME CFSTR("Tonewire")

/// The only rate. macOS converts for programs that want another one.
enum { RATE = 48000 };

/// The clock names a point in time every so many frames. Apple requires at least 10923.
enum { PERIOD = 16384 };

/// So many frames fit into a ring. It must reach from the oldest recording to the earliest playback, about
/// two buffers. These are eight buffers of 4096 frames, or 0.7 seconds.
enum { RING = 32768 };

/// So long the card stays away when it gets a new name, see `renameCard`. Only tests choose something else.
#ifndef GAP_MS
#define GAP_MS 500
#endif

/// So long a key or the name of a shared memory is worth something, see "Sharing". Only tests choose
/// something else.
#ifndef KEY_MS
#define KEY_MS 2000
#endif

// MARK: - State

/// The audio system. NULL until `initialize` has prepared everything. Before that there are no devices
/// either.
static _Atomic(AudioServerPlugInHostRef) gHost;
static _Atomic UInt32 gReferences;

/// The beginning of the clock and the length of its ticks. Both devices have the same. Only `initialize`
/// writes them, before it sets `gHost`.
static UInt64 gBeginning;
static mach_timebase_info_data_t gTimebase;

/// Only a test has a time of its own.
#ifndef TICKS_NOW
#define TICKS_NOW mach_absolute_time
#endif
// `mach_absolute_time` only reads a counter of the processor. Apple just has not marked it as fit for real
// time.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wfunction-effects"
static inline UInt64 ticksNow(void) CA_REALTIME_API { return TICKS_NOW(); }
#pragma clang diagnostic pop

/// The host often waits for an answer from us, and could hold something itself that it needs for a call of
/// ours. So everything goes through here. `initialize` makes the queue before it sets `gHost`.
static dispatch_queue_t gQueue;

static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;

/// What a device is while it runs. It is one single atomic value. So within a call everything fits together,
/// even if it is just changing.
typedef struct {
    bool exists;      // Otherwise there is no such device, not yet or no more
    bool ready;       // Started anew since the last change of channels. Before that it stays silent
    UInt32 life;      // counts how often this device has appeared
    UInt32 channels;  // so many outputs and just as many inputs
    UInt32 safe;      // Every buffer that the host could still be using has room for so many channels
} State;
static _Atomic UInt64 gStates[DEVICES];

static inline State stateOf(UInt32 device) CA_REALTIME_API {
    const UInt64 all = atomic_load(&gStates[device]);
    return (State){.life = all & 0xFFFF, .channels = all >> 16 & 0xFF, .safe = all >> 24 & 0xFF,
                   .exists = all >> 32 & 1, .ready = all >> 33 & 1};
}
/// Under `gLock`.
static inline void setState(UInt32 device, State state) {
    const UInt64 flags = (UInt64)state.ready << 33 | (UInt64)state.exists << 32;
    const UInt64 counts = (UInt64)state.safe << 24 | (UInt64)state.channels << 16;
    atomic_store(&gStates[device], flags | counts | state.life);
}
_Static_assert(CHANNELS <= 0xFF, "The number of channels does not fit into the state");

/// How many programs have started a device. Changes only under `gLock`.
static _Atomic UInt32 gRunning[DEVICES];
/// Input and output. Only remembered, because the host can set it and read it back. It has no effect on the
/// sound.
static _Atomic UInt32 gActive[DEVICES][2];
enum { IN = 0, OUT = 1 };   // as a program sees it

/// Each device has three objects. The number says which device, which object and which life is meant. So a
/// late call to a card that went away never reaches the one that came back.
enum { DEVICE = 0, INPUT = 1, OUTPUT = 2 };
static inline AudioObjectID objectID(UInt32 life, UInt32 device, UInt32 kind) CA_REALTIME_API {
    return life << 8 | device << 2 | kind;
}
/// `false`: there is no such object, or no more. Even then `state` says how this device was last.
static inline bool findObject(AudioObjectID object, UInt32 *device, UInt32 *kind,
                              State *state) CA_REALTIME_API {
    *device = object >> 2 & 0x3F;
    *kind = object & 3;
    *state = (State){0};
    if (*device >= DEVICES || *kind > OUTPUT) return false;
    *state = stateOf(*device);
    return state->exists && state->life == object >> 8;
}

// MARK: - Rings

/// One frame in a ring. The app reads the same ones, so the header says how they look.
typedef TWSlot Slot;
enum { MARK_CHANNELS = TW_MARK_CHANNELS, EMPTY = TW_EMPTY, BUSY = TW_BUSY };
_Static_assert(CHANNELS == TW_CHANNELS && RING == TW_RING && PERIOD == TW_PERIOD,
               "The app counts in another way");

/// What each device plays. The other one hears it. The memory is reserved, but only used once a device has
/// run. It is never freed, so even a late call always finds valid memory.
static Slot gRings[DEVICES][RING];

/// `frame` is never negative and below 2^53, see `frameNumber`. Times 256 still fits.
static inline UInt64 markOf(SInt64 frame, UInt32 channels) CA_REALTIME_API {
    return (UInt64)frame << 8 | channels;
}

/// Empties a ring and brings it into memory, so that nothing has to be loaded on the real-time path. Never
/// call it there: it goes through 9 MB.
///
/// It only deletes the marks, which is enough. The sound stays as it is, because another program could be
/// writing right now, and a frame that is deleted halfway would be worse than none.
static void empty(Slot *ring) {
    for (UInt32 i = 0; i < RING; i++) {
        UInt64 mark = atomic_load_explicit(&ring[i].mark, memory_order_relaxed);
        if (mark == BUSY) continue;
        atomic_compare_exchange_strong_explicit(&ring[i].mark, &mark, EMPTY, memory_order_relaxed,
                                                memory_order_relaxed);
    }
}

/// Nonsense becomes silent. NaN fails the comparison too.
static inline Float32 clean(Float32 sound) CA_REALTIME_API { return fabsf(sound) <= 8 ? sound : 0; }

/// Turns the time of a call into the number of a frame. `false` if it is nonsense. Up to 2^53 a Float64 is
/// exact.
static inline bool frameNumber(Float64 time, SInt64 *frame) CA_REALTIME_API {
    if (!(fabs(time) < 9007199254740992.0)) return false;
    *frame = (SInt64)floor(time + 0.5);
    return true;
}

/// While a frame is being written, its slot is busy. Whoever reads right then notices, and takes silence. If
/// somebody else is already writing there, this leaves the frame out. That only happens if a last call to a
/// card that went away meets the one that came back.
static void put(Slot *ring, SInt64 frame, UInt32 frames, UInt32 channels,
                const Float32 *from) CA_REALTIME_API {
    for (UInt32 i = 0; i < frames; i++, frame++, from += channels) {
        if (frame < 0) continue;
        Slot *slot = &ring[frame % RING];
        if (atomic_exchange_explicit(&slot->mark, BUSY, memory_order_acquire) == BUSY) continue;
        atomic_thread_fence(memory_order_release);
        for (UInt32 c = 0; c < channels; c++) {
            atomic_store_explicit(&slot->sound[c], clean(from[c]), memory_order_relaxed);
        }
        atomic_store_explicit(&slot->mark, markOf(frame, channels), memory_order_release);
    }
}

// MARK: - Clock
//
// Normally the clock is the one of the Mac. The app can lead it with `OWN_CLOCK`: a little faster or slower,
// so that the card runs exactly as fast as the network or another device. Then nobody has to convert
// anything.
//
// The speed only changes at a point, and only by STEP. So the time line has no gap and no jump. With every
// wish the driver plans all points until it is back at the speed of the Mac. If the app does not repeat its
// wish, for example because it has crashed, that is just what happens. Nobody has to notice it.

/// The last point the clock of the Mac has named, `elapsed` ticks after its beginning: its number, and after
/// how many ticks.
///
/// Each one is calculated from whole numbers, never from the one before. So no error ever grows, not even
/// after days, and the clock needs no memory. Point n comes after n * PERIOD / RATE seconds, and a second has
/// 1e9 * denom / numer ticks. This finds the largest n whose ticks, rounded down, have already passed.
static void lastPoint(UInt64 elapsed, mach_timebase_info_data_t timebase, UInt64 *number, UInt64 *ticks) {
    const unsigned __int128 above = (unsigned __int128)PERIOD * 1000000000 * timebase.denom;
    const unsigned __int128 below = (unsigned __int128)RATE * timebase.numer;
    *number = (UInt64)((((unsigned __int128)elapsed + 1) * below - 1) / above);
    *ticks = (UInt64)(*number * above / below);
}

/// Speeds are in millionths, compared with the clock of the Mac. The speed changes by STEP at most from one
/// point to the next, that is by 29 millionths in a second. A wish counts for LED points, or ten seconds.
enum { LIMIT = 500, STEP = 10, LED = 30 };
/// So many points one plan has at most: until the wish ends, and then all the way back.
enum { PLANNED = 96 };
_Static_assert(PLANNED >= LED + LIMIT / STEP + 3, "A plan does not fit");
_Static_assert(PLANNED == TW_PLANNED, "The app counts in another way");

/// Ticks since the beginning, with 64 binary places. So nothing is lost when one plan follows another.
typedef unsigned __int128 Fine;

/// Point `first + i` comes at `ticks[i]`. After the last one all follow at the speed of the Mac, each
/// `gPeriod` after the one before.
typedef struct {
    _Atomic UInt64 first, last, ticks[PLANNED];
    _Atomic UInt64 rest;   // the binary places of the last one
} Plan;

/// The time between two points at the speed of the Mac. Only `initialize` writes it, like `gBeginning`.
static Fine gPeriod;
/// Rounded up. Then whole ticks come out right for as long as anybody lives.
static Fine periodOf(mach_timebase_info_data_t timebase) {
    const Fine above = (Fine)PERIOD * 1000000000 * timebase.denom, below = (Fine)RATE * timebase.numer;
    return ((above << 64) + below - 1) / below;
}

/// Which plan counts, and the last point that anybody has been told. Both are one single atomic value, and a
/// new plan never changes a point that is already named. So every point has one time only, whoever asks for
/// it. Plan 0 is none: the clock of the Mac, right from the beginning.
static _Atomic UInt64 gClock;
enum { PLAN_SHIFT = 48, PLANS = 4 };
#define NAMED (((UInt64)1 << PLAN_SHIFT) - 1)
static Plan gPlans[PLANS];

typedef struct { UInt64 number, ticks; } Moment;

/// While somebody replaces the plan, this can read nonsense. Whoever calls it must look afterwards whether
/// the plan is still the same.
static Moment pointIn(Plan *plan, UInt64 elapsed) CA_REALTIME_API {
    const UInt64 first = atomic_load_explicit(&plan->first, memory_order_relaxed);
    UInt64 i = atomic_load_explicit(&plan->last, memory_order_relaxed) % PLANNED;
    UInt64 ticks = atomic_load_explicit(&plan->ticks[i], memory_order_relaxed);
    if (ticks <= elapsed) {
        const Fine end = (Fine)ticks << 64 | atomic_load_explicit(&plan->rest, memory_order_relaxed);
        const UInt64 more = (UInt64)(((((Fine)elapsed + 1) << 64) - 1 - end) / gPeriod);
        return (Moment){first + i + more, (UInt64)((end + more * gPeriod) >> 64)};
    }
    while (i > 0 && ticks > elapsed) ticks = atomic_load_explicit(&plan->ticks[--i], memory_order_relaxed);
    return (Moment){first + i, ticks};
}

/// The last point of the clock, and it is named with that. It waits for nobody: it only begins again if
/// somebody else has just named a point or made a plan.
static Moment pointNow(void) CA_REALTIME_API {
    UInt64 clock = atomic_load(&gClock);
    while (true) {
        Moment point;
        const UInt64 elapsed = ticksNow() - gBeginning;
        if (clock >> PLAN_SHIFT == 0) lastPoint(elapsed, gTimebase, &point.number, &point.ticks);
        else point = pointIn(&gPlans[(clock >> PLAN_SHIFT) % PLANS], elapsed);
        atomic_thread_fence(memory_order_acquire);
        const UInt64 named = clock & NAMED, new = (clock & ~NAMED) | point.number;
        if (point.number <= named) {
            const UInt64 now = atomic_load(&gClock);
            if (now >> PLAN_SHIFT == clock >> PLAN_SHIFT) return point;
            clock = now;
        } else if (atomic_compare_exchange_strong(&gClock, &clock, new)) return point;
    }
}

// MARK: - Configuration

/// In a wish, both may be missing. Then they stay as they are.
typedef struct {
    CFStringRef name;   // of the card
    UInt32 channels;    // of the card and of the back
} Config;

/// What should be. A new number of channels only counts once the host allows the change. Until then the state
/// has the old one. Protected by `gLock`.
static Config gWish;

/// Since when the host has been asked to allow a change of this device, in ticks. 0: nothing is open. Under
/// `gLock`.
static UInt64 gAsked[DEVICES];

/// What `settle` still has to do. Under `gLock`.
enum { NEW_DEVICES = 1, NEW_CONFIG = 2, NEW_CLIENTS = 4, NEW_CLOCK = 8, STORE = 16, CHANGE = 32 };
enum { NEW_ACTIVE = 64 };
static UInt32 gNews;
static inline UInt32 newActive(UInt32 device, int side) {
    return (UInt32)NEW_ACTIVE << (2 * device + (UInt32)side);
}

static void release(CFTypeRef thing) { if (thing) CFRelease(thing); }

/// Checks a dictionary, no matter whether it comes from a program or from storage: if anything in it is
/// wrong, nothing of it counts. Afterwards `wish->name` belongs to the caller, also after a no.
static bool parse(CFTypeRef value, Config *wish) {
    *wish = (Config){0};
    if (!value || CFGetTypeID(value) != CFDictionaryGetTypeID()) return false;

    const CFTypeRef name = CFDictionaryGetValue(value, CFSTR("name"));
    if (name) {
        if (CFGetTypeID(name) != CFStringGetTypeID()) return false;
        const CFIndex length = CFStringGetLength(name);
        if (length < 1 || length > NAME_LIMIT) return false;
        // A copy, because nobody promises that the text stays as it is.
        if (!(wish->name = CFStringCreateCopy(NULL, name))) return false;
    }
    const CFTypeRef channels = CFDictionaryGetValue(value, CFSTR("channels"));
    if (channels) {
        SInt64 count = 0;
        if (CFGetTypeID(channels) != CFNumberGetTypeID()) return false;
        // This also says no to a number that is not whole.
        if (!CFNumberGetValue(channels, kCFNumberSInt64Type, &count)) return false;
        if (count < 1 || count > CHANNELS) return false;
        wish->channels = (UInt32)count;
    }
    return true;
}

static CFDictionaryRef newDictionary(const void **keys, const void **values, CFIndex count) {
    for (CFIndex i = 0; i < count; i++) if (!values[i]) return NULL;
    return CFDictionaryCreate(NULL, keys, values, count, &kCFTypeDictionaryKeyCallBacks,
                              &kCFTypeDictionaryValueCallBacks);
}
static CFNumberRef newNumber(SInt32 number) { return CFNumberCreate(NULL, kCFNumberSInt32Type, &number); }

/// Under `gLock`. So many channels really go through at the moment. While only one of the two devices has
/// changed, it is the smaller number.
static UInt32 channelsNow(void) {
    UInt32 smallest = CHANNELS;
    for (UInt32 d = 0; d < DEVICES; d++) {
        const State state = stateOf(d);
        if (state.exists && state.channels < smallest) smallest = state.channels;
    }
    return smallest;
}

/// The way `parse` reads it. `wished`: with the channels that should be, as it is stored. Otherwise with
/// those that count now, as the app sees it. NULL if there was no memory.
static CFDictionaryRef copyConfig(bool wished) {
    os_unfair_lock_lock(&gLock);
    const CFNumberRef channels = newNumber((SInt32)(wished ? gWish.channels : channelsNow()));
    const void *keys[] = {CFSTR("name"), CFSTR("channels")}, *values[] = {gWish.name, channels};
    const CFDictionaryRef config = newDictionary(keys, values, 2);
    os_unfair_lock_unlock(&gLock);
    release(channels);
    return config;
}

static CFStringRef copyDeviceName(UInt32 device) {
    if (device == BACK) return CFRetain(CFSTR("Tonewire Back"));
    os_unfair_lock_lock(&gLock);
    const CFStringRef name = CFRetain(gWish.name);
    os_unfair_lock_unlock(&gLock);
    return name;
}
static CFStringRef uidOf(UInt32 device) { return device == BACK ? CFSTR(BACK_UID) : CFSTR(CARD_UID); }

// MARK: - Clients

/// Who has opened the card. The host describes a client when it comes, and after that only names its number.
/// Protected by `gLock`. If all places are taken, another client still plays. It is only missing from the
/// list.
typedef struct {
    bool taken;
    UInt32 number, running;   // `running`: how often it has started and not yet stopped
    pid_t process;
    CFStringRef bundle;       // may be missing
} Client;
enum { CLIENTS = 512 };
static Client gClients[CLIENTS];

/// Under `gLock`. NULL if there is none.
static Client *clientWith(UInt32 number) {
    for (UInt32 i = 0; i < CLIENTS; i++) {
        if (gClients[i].taken && gClients[i].number == number) return &gClients[i];
    }
    return NULL;
}

/// Under `gLock`. What the list says about a process. One process can be several clients, but it is listed
/// once.
typedef enum { AWAY, OPEN, PLAYING } Standing;
static Standing standingOf(pid_t process) {
    Standing standing = AWAY;
    for (UInt32 i = 0; i < CLIENTS; i++) {
        if (!gClients[i].taken || gClients[i].process != process) continue;
        if (gClients[i].running > 0) return PLAYING;
        standing = OPEN;
    }
    return standing;
}

/// Under `gLock`.
static void clientGoes(Client *client) {
    const pid_t process = client->process;
    const Standing before = standingOf(process);
    release(client->bundle);
    *client = (Client){0};
    if (standingOf(process) != before) gNews |= NEW_CLIENTS;
}

/// Under `gLock`.
static void clientComes(const AudioServerPlugInClientInfo *info) {
    // If a number comes twice, the new one counts.
    Client *old = clientWith(info->mClientID);
    if (old) clientGoes(old);
    for (UInt32 i = 0; i < CLIENTS; i++) {
        if (gClients[i].taken) continue;
        if (standingOf(info->mProcessID) == AWAY) gNews |= NEW_CLIENTS;
        gClients[i] = (Client){.taken = true, .number = info->mClientID, .process = info->mProcessID,
                               .bundle = info->mBundleID ? CFStringCreateCopy(NULL, info->mBundleID) : NULL};
        return;
    }
}

/// Under `gLock`. Whoever never came does not count here.
static void clientRuns(UInt32 number, bool starts) {
    Client *client = clientWith(number);
    if (!client || (!starts && client->running == 0)) return;
    const Standing before = standingOf(client->process);
    if (starts) client->running++; else client->running--;
    if (standingOf(client->process) != before) gNews |= NEW_CLIENTS;
}

/// NULL if there was no memory.
static CFArrayRef copyClients(void) {
    const CFMutableArrayRef list = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    os_unfair_lock_lock(&gLock);
    for (UInt32 i = 0; i < CLIENTS && list; i++) {
        const Client *client = &gClients[i];
        bool listed = !client->taken;
        for (UInt32 n = 0; n < i && !listed; n++) {
            listed = gClients[n].taken && gClients[n].process == client->process;
        }
        if (listed) continue;
        const CFNumberRef process = newNumber(client->process);
        const bool runs = standingOf(client->process) == PLAYING;
        const void *keys[] = {CFSTR("pid"), CFSTR("playing"), CFSTR("bundle")};
        const void *values[] = {process, runs ? kCFBooleanTrue : kCFBooleanFalse, client->bundle};
        const CFDictionaryRef one = newDictionary(keys, values, client->bundle ? 3 : 2);
        if (one) CFArrayAppendValue(list, one);
        release(one), release(process);
    }
    os_unfair_lock_unlock(&gLock);
    return list;
}

// MARK: - Changing, telling, storing

static void settle(void *nothing);

/// The channels that everybody has been told about. Under `gLock`.
static UInt32 gTold;

/// Whoever may have caused news gives the lock back this way.
static void unlockAndSettle(void) {
    const UInt32 now = channelsNow();
    if (now != gTold) gTold = now, gNews |= NEW_CONFIG;
    const bool something = gNews != 0;
    os_unfair_lock_unlock(&gLock);
    if (something) dispatch_async_f(gQueue, NULL, settle);
}

/// Under `gLock`. Does this device already have the channels it should have?
static bool isFulfilled(UInt32 device) {
    const State state = stateOf(device);
    return !state.exists || state.channels == gWish.channels;
}

/// Asks the host to stop the sound at this device. `performChange` then makes the change, to whatever is
/// wished at that moment. So one open question is enough. After three seconds it counts as forgotten.
static void askForChange(AudioServerPlugInHostRef host, UInt32 device) {
    const UInt64 now = mach_absolute_time(), patience = 3000000000 * gTimebase.denom / gTimebase.numer;
    os_unfair_lock_lock(&gLock);
    const bool needed = !isFulfilled(device) && (gAsked[device] == 0 || now - gAsked[device] > patience);
    if (needed) gAsked[device] = now;
    const AudioObjectID object = objectID(stateOf(device).life, device, DEVICE);
    os_unfair_lock_unlock(&gLock);
    if (!needed || host->RequestDeviceConfigurationChange(host, object, 0, NULL) == noErr) return;
    os_unfair_lock_lock(&gLock);
    gAsked[device] = 0;
    os_unfair_lock_unlock(&gLock);
}

#define STORAGE_KEY CFSTR("config")
static void bringCardBack(void *nothing);

/// Runs on `gQueue`: tells the host everything it does not know yet, stores the configuration beyond a
/// restart and asks for the changes that are still missing. If several things change shortly after each
/// other, once is enough.
static void settle(void *nothing) {
    (void)nothing;
    const AudioServerPlugInHostRef host = atomic_load(&gHost);
    os_unfair_lock_lock(&gLock);
    const UInt32 news = gNews;
    const bool isCardAway = !stateOf(CARD).exists;
    gNews = 0;
    os_unfair_lock_unlock(&gLock);

    #define GLOBAL(what) (AudioObjectPropertyAddress){ \
        what, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain}
    AudioObjectPropertyAddress addresses[5];
    UInt32 count = 0;
    if (news & NEW_DEVICES) {
        addresses[count++] = GLOBAL(kAudioPlugInPropertyDeviceList);
        addresses[count++] = GLOBAL(kAudioObjectPropertyOwnedObjects);
    }
    const UInt32 first = count;   // From here on it is our own, and that is told at the back too, see `own`
    if (news & NEW_CONFIG) addresses[count++] = GLOBAL(OWN_CONFIG);
    if (news & NEW_CLIENTS) addresses[count++] = GLOBAL(OWN_CLIENTS);
    if (news & NEW_CLOCK) addresses[count++] = GLOBAL(OWN_CLOCK);
    if (count > 0) host->PropertiesChanged(host, kAudioObjectPlugInObject, count, addresses);
    const AudioObjectID back = objectID(stateOf(BACK).life, BACK, DEVICE);
    if (count > first) host->PropertiesChanged(host, back, count - first, &addresses[first]);
    // Only from now on the host knows that it is away. So the time counts from here, however late this runs.
    if ((news & NEW_DEVICES) && isCardAway) {
        const dispatch_time_t then = dispatch_time(DISPATCH_TIME_NOW, GAP_MS * (SInt64)NSEC_PER_MSEC);
        dispatch_after_f(then, gQueue, NULL, bringCardBack);
    }

    for (UInt32 d = 0; d < DEVICES; d++) {
        const State state = stateOf(d);
        for (int side = IN; side <= OUT && state.exists; side++) {
            if (!(news & newActive(d, side))) continue;
            const AudioObjectID stream = objectID(state.life, d, side == IN ? INPUT : OUTPUT);
            host->PropertiesChanged(host, stream, 1, &GLOBAL(kAudioStreamPropertyIsActive));
        }
    }
    if (news & STORE) {
        const CFDictionaryRef config = copyConfig(true);
        if (config) host->WriteToStorage(host, STORAGE_KEY, config);
        release(config);
    }
    for (UInt32 d = 0; d < DEVICES; d++) askForChange(host, d);
}

/// Under `gLock`: this device appears, with other numbers than the last time.
static void appear(UInt32 device) {
    const UInt32 life = stateOf(device).life % 0xFFFF + 1, channels = gWish.channels;
    atomic_store(&gRunning[device], 0);
    atomic_store(&gActive[device][IN], 1), atomic_store(&gActive[device][OUT], 1);
    gAsked[device] = 0;
    setState(device, (State){.exists = true, .life = life, .channels = channels, .safe = channels});
    gNews |= NEW_DEVICES;
}

static void bringCardBack(void *nothing) {
    (void)nothing;
    os_unfair_lock_lock(&gLock);
    if (!stateOf(CARD).exists) appear(CARD);
    unlockAndSettle();
}

/// Under `gLock`. The host would tell everybody about a new name. But many programs, and the settings of
/// macOS, only read the name of a card when it appears. So the card goes away, and comes back after a moment
/// under its new name, see `settle`. Its UID stays the same.
static void renameCard(CFStringRef name) {
    gWish.name = name;
    gNews |= NEW_CONFIG | STORE;
    State state = stateOf(CARD);
    if (!state.exists) return;   // It is already on its way back
    state.exists = false;
    setState(CARD, state);
    gNews |= NEW_DEVICES;
    for (UInt32 i = 0; i < CLIENTS; i++) if (gClients[i].taken) clientGoes(&gClients[i]);
}

static OSStatus configure(CFTypeRef value) {
    Config wish;
    if (!parse(value, &wish)) {
        release(wish.name);
        return kAudioHardwareIllegalOperationError;
    }
    os_unfair_lock_lock(&gLock);
    CFStringRef unused = wish.name;
    if (wish.name && !CFEqual(wish.name, gWish.name)) {
        unused = gWish.name;
        renameCard(wish.name);
    }
    if (wish.channels > 0 && wish.channels != gWish.channels) {
        gWish.channels = wish.channels;
        gNews |= STORE;
    }
    // Also if nothing is new: if the host has turned down a change, this asks once more.
    if (!isFulfilled(CARD) || !isFulfilled(BACK)) gNews |= CHANGE;
    unlockAndSettle();
    release(unused);
    return noErr;
}

/// What the app gets to read, see "Sharing". Under `gLock`.
static struct {
    TWShare *memory;    // NULL: nobody gets anything
    pid_t process;      // who got it
    char name[32];      // until somebody has fetched it, or until it is worth nothing any more
    bool isWatched;     // `watchShare` comes again
    int problem;        // errno, if the last attempt has failed
} gShared;
static void shareClock(TWShare *memory);

// MARK: - Leading the clock

/// The plan that counts, exactly and with its speeds. `speeds[i]` counts from point `first + i` to the next
/// one. Under `gLock`. Without a plan, `count` is 0.
static struct { UInt64 first; UInt32 count; Fine times[PLANNED]; Float64 speeds[PLANNED]; } gExact;

/// What the app has wished last, and the point at which that ends. Under `gLock`.
static Float64 gLedAt;
static UInt64 gLedUntil;
/// Everybody has been told that somebody leads. Under `gLock`.
static bool gIsLedTold;

/// Under `gLock`.
static Fine exactTimeOf(UInt64 number) {
    if (gExact.count == 0) {
        const Fine above = (Fine)PERIOD * 1000000000 * gTimebase.denom, below = (Fine)RATE * gTimebase.numer;
        const Fine ticks = number * above / below, rest = number * above % below;
        return (ticks << 64) + ((rest << 64) + below - 1) / below;
    }
    const UInt64 i = number - gExact.first;
    if (i < gExact.count) return gExact.times[i];
    return gExact.times[gExact.count - 1] + (i - gExact.count + 1) * gPeriod;
}
/// Under `gLock`.
static Float64 speedFrom(UInt64 number) {
    const UInt64 i = number - gExact.first;
    return i < gExact.count ? gExact.speeds[i] : 0;
}

/// Under `gLock`. Plans from the point after the next one on. The time until the next one may already be
/// over, and somebody may have been told how long it is.
static void lead(Float64 speed) {
    UInt64 clock = atomic_load(&gClock), next, named;
    __typeof__(gExact) exact;
    do {
        // Only so that nobody plans the past: if no program plays, the last named point may be hours ago.
        named = pointNow().number;
        clock = atomic_load(&gClock);
        if ((clock & NAMED) > named) named = clock & NAMED;
        next = (clock >> PLAN_SHIFT) % 0xFFFF + 1;

        exact.first = named;
        exact.times[0] = exactTimeOf(named), exact.speeds[0] = speedFrom(named);
        exact.times[1] = exactTimeOf(named + 1);
        for (exact.count = 2;; exact.count++) {
            const UInt32 i = exact.count - 1;
            const Float64 aim = i <= LED ? speed : 0, before = exact.speeds[i - 1];
            exact.speeds[i] = before + fmax(-STEP, fmin(STEP, aim - before));
            if (i > LED && exact.speeds[i] == 0) break;
            const Float64 part = exact.speeds[i] / 1e6;
            const Float64 change = (Float64)gPeriod * (-part / (1 + part));   // Faster means shorter
            exact.times[i + 1] = exact.times[i] + gPeriod + (Fine)(__int128)change;
        }

        Plan *plan = &gPlans[next % PLANS];
        // Whoever still reads this old plan and finds something new in it, must also find that it is old.
        atomic_thread_fence(memory_order_release);
        const Fine end = exact.times[exact.count - 1];
        atomic_store_explicit(&plan->first, exact.first, memory_order_relaxed);
        atomic_store_explicit(&plan->last, exact.count - 1, memory_order_relaxed);
        atomic_store_explicit(&plan->rest, (UInt64)end, memory_order_relaxed);
        for (UInt32 i = 0; i < exact.count; i++) {
            atomic_store_explicit(&plan->ticks[i], (UInt64)(exact.times[i] >> 64), memory_order_relaxed);
        }
        // Has somebody named another point meanwhile, this plan came too late.
    } while (!atomic_compare_exchange_strong(&gClock, &clock, next << PLAN_SHIFT | named));
    gExact = exact;
    gLedAt = speed;
    gLedUntil = named + 1 + LED;
    shareClock(gShared.memory);
}

/// Under `gLock`. Does the last wish still count?
static bool isLed(void) { return pointNow().number < gLedUntil; }

/// After every wish, once its time is over. Has another wish come meanwhile, there is nothing to tell.
static void noticeEnd(void *nothing) {
    (void)nothing;
    os_unfair_lock_lock(&gLock);
    if (gIsLedTold && !isLed()) gIsLedTold = false, gNews |= NEW_CLOCK;
    unlockAndSettle();
}

/// NULL if there was no memory.
static CFDictionaryRef copyClock(void) {
    os_unfair_lock_lock(&gLock);
    const Moment point = pointNow();
    const bool led = point.number < gLedUntil;
    const Float64 wished = led ? gLedAt : 0, now = speedFrom(point.number);
    os_unfair_lock_unlock(&gLock);
    const SInt64 frame = (SInt64)(point.number * PERIOD), time = (SInt64)(gBeginning + point.ticks);
    const void *keys[] = {CFSTR("led"), CFSTR("ppm"), CFSTR("now"), CFSTR("frame"), CFSTR("time")};
    const void *values[] = {
        led ? kCFBooleanTrue : kCFBooleanFalse,
        CFNumberCreate(NULL, kCFNumberFloat64Type, &wished), CFNumberCreate(NULL, kCFNumberFloat64Type, &now),
        CFNumberCreate(NULL, kCFNumberSInt64Type, &frame), CFNumberCreate(NULL, kCFNumberSInt64Type, &time)};
    const CFDictionaryRef clock = newDictionary(keys, values, 5);
    for (int i = 1; i < 5; i++) release(values[i]);
    return clock;
}

static OSStatus steer(CFTypeRef value) {
    Float64 speed;
    if (!value || CFGetTypeID(value) != CFDictionaryGetTypeID()) return kAudioHardwareIllegalOperationError;
    const CFTypeRef number = CFDictionaryGetValue(value, CFSTR("ppm"));
    if (!number || CFGetTypeID(number) != CFNumberGetTypeID()) return kAudioHardwareIllegalOperationError;
    const bool isReadable = CFNumberGetValue(number, kCFNumberFloat64Type, &speed);
    // NaN fails the comparison too.
    if (!isReadable || !(fabs(speed) <= (Float64)LIMIT)) return kAudioHardwareIllegalOperationError;
    os_unfair_lock_lock(&gLock);
    if (!gIsLedTold || speed != gLedAt) gNews |= NEW_CLOCK;
    lead(speed);
    gIsLedTold = true;
    unlockAndSettle();
    const SInt64 wait = (SInt64)(LED + 2) * PERIOD * (SInt64)NSEC_PER_SEC / RATE;
    dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, wait), gQueue, NULL, noticeEnd);
    return noErr;
}

// MARK: - Sharing
//
// The app could hear what programs play at the inputs of the back. But macOS calls every input a microphone:
// it asks the user, and shows an orange dot for as long as the app runs. So the card also writes everything
// into a memory that the app can read.
//
// **Nobody else may get at it.** Otherwise a program could listen without macOS noticing:
//  1. The app asks for a key. macOS says which process that is, and `refusal` asks the kernel who has signed
//     it.
//  2. Only then it gets one, and it is worth something for two seconds. The same process must bring it back,
//     and is looked at once more. So it is no use to ask, and to turn into our app right after that: whoever
//     could bring back the key is then no longer there.
//  3. Now there is a new memory with a name that nobody can guess. The app fetches the name. After two
//     seconds it is gone, and only whoever already has the memory can still read it. Nobody can ever write.
//  4. Four times per second the process is looked at again. When it has gone, the memory goes too.
//
// The real-time thread never waits for any of that. It looks up where to write, and says so while it does.

/// What the card writes into besides its ring. NULL: nobody reads.
static _Atomic(TWShare *) gShare;
/// So many threads are writing into it right now.
static _Atomic UInt32 gSharing;

/// As long as somebody is in here, the memory stays. Whoever wants to take it away first takes away `gShare`,
/// and then waits until nobody is in here any more.
static void share(SInt64 frame, UInt32 frames, UInt32 channels, const Float32 *from) CA_REALTIME_API {
    atomic_fetch_add(&gSharing, 1);
    TWShare *memory = atomic_load(&gShare);
    if (memory) {
        put(memory->ring, frame, frames, channels, from);
        atomic_fetch_add_explicit(&memory->head.written, frames, memory_order_relaxed);
    }
    atomic_fetch_sub(&gSharing, 1);
}

/// See `empty`. Not on the real-time path.
static void emptyShare(void) {
    atomic_fetch_add(&gSharing, 1);
    TWShare *memory = atomic_load(&gShare);
    if (memory) empty(memory->ring);
    atomic_fetch_sub(&gSharing, 1);
}

/// Under `gLock`. Writes where the clock is now, and where it will be if nobody leads it any more. The app
/// calculates the rest in the same way as `pointIn`.
static void shareClock(TWShare *memory) {
    if (!memory) return;
    Fine both[2];
    const Fine *times = gExact.times;
    UInt64 first = gExact.first;
    UInt32 count = gExact.count;
    if (count == 0) {
        first = pointNow().number;
        both[0] = exactTimeOf(first), both[1] = exactTimeOf(first + 1);
        times = both, count = 2;
    }
    TWHead *head = &memory->head;
    const UInt64 turn = atomic_load_explicit(&head->turn, memory_order_relaxed);
    atomic_store_explicit(&head->turn, turn + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&head->first, first, memory_order_relaxed);
    atomic_store_explicit(&head->last, count - 1, memory_order_relaxed);
    atomic_store_explicit(&head->rest, (UInt64)times[count - 1], memory_order_relaxed);
    for (UInt32 i = 0; i < count; i++) {
        atomic_store_explicit(&head->ticks[i], (UInt64)(times[i] >> 64), memory_order_relaxed);
    }
    atomic_store_explicit(&head->turn, turn + 2, memory_order_release);
}

// What the kernel knows about the signature of a process. Apple has not written it down for others, but the
// numbers are in the source of the kernel (bsd/sys/codesign.h, osfmk/kern/cs_blobs.h), and do not change. The
// official way, Security.framework, would have to read the app on the disk. In here nobody may do that.
extern int csops(pid_t process, unsigned int operation, void *room, size_t size);
enum { SIGNED_STATUS = 0, SIGNED_IDENTITY = 11, SIGNED_TEAM = 14, SIGNED_CATEGORY = 17 };
enum { IS_VALID = 0x1, IS_AD_HOC = 0x2, MAY_BE_DEBUGGED = 0x4, IS_HARDENED = 0x10000 };
enum { WAS_DEBUGGED = 0x10000000, DEVELOPER_ID = 6 };

/// `text` has room for 128 bytes. The kernel writes eight bytes in front of it.
static bool readSignature(pid_t process, unsigned int what, char *text) {
    char room[8 + 128] = {0};
    if (csops(process, what, room, sizeof room - 1) != 0) return false;
    strlcpy(text, room + 8, 128);
    return text[0] != 0;
}

/// Who has signed this driver. Empty: nobody in particular, for example if somebody has built it himself.
__attribute__((unused)) static const char *ourTeam(void) {
    static char team[128];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Dl_info place;
        if (dladdr((const void *)&gShare, &place) == 0) return;
        const char *path = place.dli_fname;
        const CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path,
                                                                     (CFIndex)strlen(path), false);
        SecStaticCodeRef code = NULL;
        CFDictionaryRef all = NULL;
        if (url && SecStaticCodeCreateWithPath(url, kSecCSDefaultFlags, &code) == errSecSuccess
            && SecCodeCopySigningInformation(code, kSecCSSigningInformation, &all) == errSecSuccess) {
            const CFTypeRef name = CFDictionaryGetValue(all, kSecCodeInfoTeamIdentifier);
            const bool isText = name && CFGetTypeID(name) == CFStringGetTypeID();
            if (!isText || !CFStringGetCString(name, team, sizeof team, kCFStringEncodingUTF8)) team[0] = 0;
        }
        release(all), release(code), release(url);
    });
    return team;
}

/// Why this process does not get the sound, in a few words for a log. NULL: it is our app.
///
/// It must be exactly this app, signed by whoever has signed this driver, with a certificate that Apple has
/// confirmed. And nobody may be able to get into it from outside.
static const char *refusal(pid_t process) {
#ifdef TRUSTS
    if (TRUSTS(process)) return NULL;
#endif
    const char *team = APP_TEAM;
    if (!team[0]) return "the sound card has no certain signature";
    UInt32 status = 0, category = 0;
    char text[128];
    const bool isKnown = process > 0 && csops(process, SIGNED_STATUS, &status, sizeof status) == 0;
    if (!isKnown) return "nobody knows who asks";
    if (!(status & IS_VALID) || status & IS_AD_HOC) return "the app has no certain signature";
    if (!(status & IS_HARDENED)) return "the app is not protected";
    if (status & (MAY_BE_DEBUGGED | WAS_DEBUGGED)) return "somebody can look into the app";
    if (csops(process, SIGNED_CATEGORY, &category, sizeof category) != 0) category = 0;
    if (category != DEVELOPER_ID) return "Apple has not confirmed who made the app";
    if (!readSignature(process, SIGNED_TEAM, text)) text[0] = 0;
    if (strcmp(text, team) != 0) return "somebody else made the app";
    if (!readSignature(process, SIGNED_IDENTITY, text)) text[0] = 0;
    return strcmp(text, APP_ID) == 0 ? NULL : "it is another app";
}

/// 128 bits that nobody can guess, in 26 letters and digits.
enum { SECRET = 27 };
static void makeSecret(char *text) {
    static const char LETTERS[] = "abcdefghijklmnopqrstuvwxyz234567";
    UInt8 random[SECRET - 1];
    arc4random_buf(random, sizeof random);
    for (UInt32 i = 0; i < SECRET - 1; i++) text[i] = LETTERS[random[i] % 32];
    text[SECRET - 1] = 0;
}

/// The last key, and who has got it. Under `gLock`. There is only one: two of our app never run at once.
static struct { pid_t process; char text[SECRET]; UInt64 until; } gKey;

static UInt64 ticksIn(UInt64 milliseconds) {
    return mach_absolute_time() + milliseconds * 1000000 * gTimebase.denom / gTimebase.numer;
}

/// What never changes in it.
static void prepareShare(TWHead *head) {
    head->size = sizeof(TWShare);
    head->numer = gTimebase.numer, head->denom = gTimebase.denom;
    head->beginning = gBeginning;
    head->period = (UInt64)(gPeriod >> 64), head->periodRest = (UInt64)gPeriod;
    head->layout = TW_LAYOUT;
    head->magic = TW_MAGIC;
}

/// A memory of zeros that only this process can write to. NULL: that does not work, and `problem` says why.
static TWShare *newShare(const char *name, int *problem) {
    // Somebody else has to read it, and he belongs to another user. What is usual in here must not take that
    // away.
    const mode_t usual = umask(0);
    const int file = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0444);
    *problem = file < 0 ? errno : 0;
    umask(usual);
    if (file < 0) return NULL;
    void *memory = MAP_FAILED;
    if (ftruncate(file, sizeof(TWShare)) == 0) {
        memory = mmap(NULL, sizeof(TWShare), PROT_READ | PROT_WRITE, MAP_SHARED, file, 0);
    }
    if (memory == MAP_FAILED) *problem = errno;
    close(file);
    if (memory == MAP_FAILED) {
        shm_unlink(name);
        return NULL;
    }
    // Every page is there before the real-time thread comes.
    memset(memory, 0, sizeof(TWShare));
    prepareShare(&((TWShare *)memory)->head);
    return memory;
}

/// Whoever still writes into it has looked it up before it was taken away.
static void freeShare(void *memory) {
    if (atomic_load(&gSharing) == 0) {
        munmap(memory, sizeof(TWShare));
        return;
    }
    const dispatch_time_t then = dispatch_time(DISPATCH_TIME_NOW, 20 * (SInt64)NSEC_PER_MSEC);
    dispatch_after_f(then, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), memory, freeShare);
}

/// Under `gLock`. From now on the card writes into this one. NULL: into none.
static void changeShare(TWShare *new, pid_t process) {
    TWShare *old = gShared.memory;
    atomic_store(&gShare, new);
    gShared.memory = new, gShared.process = process;
    gShared.name[0] = 0;
    if (!old) return;
    atomic_store(&old->head.ended, 1);
    dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), old, freeShare);
}

/// Four times per second while there is a memory: a sign of life for the app. Its own queue, because `gQueue`
/// may wait for the host.
static void watchShare(void *nothing) {
    (void)nothing;
    os_unfair_lock_lock(&gLock);
    const TWShare *memory = gShared.memory;
    const pid_t process = gShared.process;
    os_unfair_lock_unlock(&gLock);
    const bool isOurs = memory && refusal(process) == NULL;

    os_unfair_lock_lock(&gLock);
    // Perhaps there is another one by now. That one is looked at the next time.
    if (gShared.memory == memory && !isOurs) changeShare(NULL, 0);
    gShared.isWatched = gShared.memory != NULL;
    if (gShared.memory) atomic_store_explicit(&gShared.memory->head.beat, mach_absolute_time(),
                                              memory_order_relaxed);
    const bool goesOn = gShared.isWatched;
    os_unfair_lock_unlock(&gLock);
    if (!goesOn) return;
    const dispatch_time_t then = dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4);
    dispatch_after_f(then, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), NULL, watchShare);
}

/// Nobody can open it by its name any more. Whoever has it keeps it.
static void forgetName(void *name) {
    shm_unlink(name);
    os_unfair_lock_lock(&gLock);
    if (strcmp(gShared.name, name) == 0) gShared.name[0] = 0;
    os_unfair_lock_unlock(&gLock);
    free(name);
}

/// Somebody brings back a key, or says that he is done.
static OSStatus handOver(pid_t process, CFTypeRef value) {
    if (!value || CFGetTypeID(value) != CFDictionaryGetTypeID()) return kAudioHardwareIllegalOperationError;
    if (refusal(process)) return kAudioHardwareIllegalOperationError;
    if (CFDictionaryGetValue(value, CFSTR("end")) == kCFBooleanTrue) {
        os_unfair_lock_lock(&gLock);
        if (gShared.process == process) changeShare(NULL, 0);
        os_unfair_lock_unlock(&gLock);
        return noErr;
    }
    const CFTypeRef key = CFDictionaryGetValue(value, CFSTR("key"));
    char text[SECRET];
    if (!key || CFGetTypeID(key) != CFStringGetTypeID()) return kAudioHardwareIllegalOperationError;
    if (!CFStringGetCString(key, text, sizeof text, kCFStringEncodingASCII)) {
        return kAudioHardwareIllegalOperationError;
    }
    os_unfair_lock_lock(&gLock);
    const bool isRight = gKey.process == process && mach_absolute_time() < gKey.until
        && gKey.text[0] && timingsafe_bcmp(gKey.text, text, sizeof text) == 0;
    // It is good for once, also if it was wrong.
    memset(&gKey, 0, sizeof gKey);
    os_unfair_lock_unlock(&gLock);
    if (!isRight) return kAudioHardwareIllegalOperationError;

    char *name = malloc(sizeof gShared.name);
    if (!name) return kAudioHardwareUnspecifiedError;
    strlcpy(name, "/tw.", sizeof gShared.name);
    makeSecret(name + strlen(name));
    int problem;
    TWShare *new = newShare(name, &problem);
    os_unfair_lock_lock(&gLock);
    gShared.problem = problem;
    bool begins = false;
    if (new) {
        shareClock(new);
        atomic_store(&new->head.beat, mach_absolute_time());
        changeShare(new, process);
        strlcpy(gShared.name, name, sizeof gShared.name);
        begins = !gShared.isWatched;
        gShared.isWatched = true;
    }
    os_unfair_lock_unlock(&gLock);
    if (!new) {
        free(name);
        return kAudioHardwareUnspecifiedError;
    }
    const dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
    const dispatch_time_t then = dispatch_time(DISPATCH_TIME_NOW, KEY_MS * (SInt64)NSEC_PER_MSEC);
    dispatch_after_f(then, queue, name, forgetName);
    if (begins) dispatch_async_f(queue, NULL, watchShare);
    return noErr;
}

/// What `tshr` says to this process. NULL if there was no memory. `isSizeOnly`: nobody gets it, so nothing
/// secret is used up either.
static CFDictionaryRef copyShare(pid_t process, bool isSizeOnly) {
    const char *no = refusal(process);
    char secret[32] = "";
    os_unfair_lock_lock(&gLock);
    const TWShare *memory = gShared.memory;
    const SInt64 frames = memory ? (SInt64)atomic_load(&memory->head.written) : 0;
    const bool isOpen = memory != NULL;
    const SInt32 problem = gShared.problem;
    const bool hasName = !no && gShared.name[0] && gShared.process == process;
    if (hasName && !isSizeOnly) {
        strlcpy(secret, gShared.name, sizeof secret);
        gShared.name[0] = 0;
    } else if (!no && !isSizeOnly) {
        gKey.process = process, gKey.until = ticksIn(KEY_MS);
        makeSecret(gKey.text);
        strlcpy(secret, gKey.text, sizeof secret);
    }
    os_unfair_lock_unlock(&gLock);

    const CFStringRef text = CFStringCreateWithCString(NULL, no ? no : secret, kCFStringEncodingASCII);
    const CFNumberRef written = CFNumberCreate(NULL, kCFNumberSInt64Type, &frames);
    const CFNumberRef number = newNumber(problem);
    const CFStringRef last = no ? CFSTR("no") : hasName ? CFSTR("name") : CFSTR("key");
    const void *keys[] = {CFSTR("open"), CFSTR("frames"), CFSTR("problem"), last};
    const void *values[] = {isOpen ? kCFBooleanTrue : kCFBooleanFalse, written, number, text};
    const CFDictionaryRef all = newDictionary(keys, values, 4);
    release(text), release(written), release(number);
    return all;
}

// MARK: - Properties

/// A question about a property, and what comes out of it.
typedef struct {
    /// Who asks.
    pid_t process;
    /// Where the value should go, and how much room there is. NULL: the question is only whether it exists
    /// and how large it is.
    void *room;
    UInt32 roomSize;
    UInt32 size;
    bool settable;
} Question;

static OSStatus giveValue(Question *question, const void *value, UInt32 size) {
    question->size = size;
    if (!question->room || size == 0) return noErr;
    if (question->roomSize < size) return kAudioHardwareBadPropertySizeError;
    memcpy(question->room, value, size);
    return noErr;
}

static OSStatus giveNumber(Question *question, UInt32 number) {
    return giveValue(question, &number, sizeof number);
}

/// Of a list come as many whole items as there is room for. If there is not even room for one, it is an
/// error.
static OSStatus giveList(Question *question, const void *items, UInt32 count, UInt32 itemSize) {
    if (question->room && question->roomSize < count * itemSize) {
        count = question->roomSize / itemSize;
        if (count == 0) return kAudioHardwareBadPropertySizeError;
    }
    return giveValue(question, items, count * itemSize);
}

/// A text, a dictionary or an array. Afterwards it belongs to whoever has asked. Takes over `thing`. If that
/// is NULL, there was no memory.
static OSStatus giveThing(Question *question, CFTypeRef thing) {
    if (!thing) return kAudioHardwareUnspecifiedError;
    const OSStatus status = giveValue(question, &thing, sizeof thing);
    if (status != noErr || !question->room) CFRelease(thing);
    return status;
}

static AudioStreamBasicDescription formatWith(UInt32 channels) {
    const UInt32 bytesPerFrame = channels * sizeof(Float32);
    return (AudioStreamBasicDescription){
        .mSampleRate = RATE,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = bytesPerFrame,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = bytesPerFrame,
        .mChannelsPerFrame = channels,
        .mBitsPerChannel = 8 * sizeof(Float32),
    };
}

/// Without a qualifier, or with an empty list, all classes are meant. Otherwise only those it names, with
/// everything below them.
static bool isWanted(AudioClassID class, UInt32 qualifierSize, const void *qualifier) {
    const UInt32 count = qualifier ? qualifierSize / sizeof(AudioClassID) : 0;
    for (UInt32 i = 0; i < count; i++) {
        AudioClassID one;
        memcpy(&one, (const UInt8 *)qualifier + i * sizeof one, sizeof one);
        if (one == class || one == kAudioObjectClassID || one == kAudioObjectClassIDWildcard) return true;
    }
    return count == 0;
}

/// What only this driver has. The host needs the list at the top to pass the values on between the programs.
/// The driver itself has all of it, and the back has the same once more: one source, two places to ask. The
/// card has none of it, because every program sees that one.
///
///   OWN_VERSION   string, read only
///   OWN_CONFIG    dictionary, may be set. Each of the two may be missing then, and stays as it is:
///                   `name`      1 to 64 UTF-16 units. A new one makes the card go away for half a second
///                   `channels`  1 to 64. Reading gives those that go through right now. New ones count
///                               once the host has allowed the change. If it refuses, set them once more
///   OWN_CLIENTS   array, read only. For each process that has the card open:
///                   `pid`       number
///                   `playing`   boolean: its sound is running, be it in or out, and be it silent or not
///                   `bundle`    string, may be missing
///   OWN_CLOCK     dictionary, may be set. To set it, only `ppm` counts, and it must be there:
///                   `ppm`       number from -500 to 500: so many millionths the card should run faster than
///                               the clock of the Mac. It counts for ten seconds, so repeat it more often.
///                               Reading gives the last wish, or 0 when its time is over
///                   `now`       number: so fast it really runs at the moment, in the same unit. It gets to
///                               `ppm` by 29 a second at most
///                   `led`       boolean: a wish counts at the moment
///                   `frame`     whole number: this frame of both devices ...
///                   `time`      whole number: ... begins at this time of `mach_absolute_time`. This is the
///                               last point of the clock, at most 342 ms old, and exact. The time stamps
///                               that a program gets from Core Audio are smoothed
///   OWN_SHARE     dictionary, may be set by our app only, see "Sharing". Reading gives:
///                   `open`      boolean: the card writes into a memory for the app
///                   `frames`    whole number: so many of them so far
///                   `problem`   number: why the last attempt to make one has failed (errno), or 0
///                   `no`        string: why whoever asks does not get it. Or, only for the app:
///                   `key`       string: bring it back within two seconds, as `key`. Then reading gives
///                   `name`      string, once: what `shm_open` finds it by, for two seconds
///                               To set it, `end` with true says that the app needs it no longer
static OSStatus own(AudioObjectPropertySelector what, Question *question) {
    enum {
        NONE = kAudioServerPlugInCustomPropertyDataTypeNone,
        STRING = kAudioServerPlugInCustomPropertyDataTypeCFString,
        PROPERTY_LIST = kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
    };
    static const AudioServerPlugInCustomPropertyInfo ALL[] = {
        {OWN_VERSION, STRING, NONE}, {OWN_CONFIG, PROPERTY_LIST, NONE}, {OWN_CLIENTS, PROPERTY_LIST, NONE},
        {OWN_CLOCK, PROPERTY_LIST, NONE}, {OWN_SHARE, PROPERTY_LIST, NONE},
    };
    switch (what) {
        case kAudioObjectPropertyCustomPropertyInfoList:
            return giveList(question, ALL, sizeof ALL / sizeof ALL[0], sizeof ALL[0]);
        case OWN_VERSION: return giveThing(question, CFRetain(CFSTR(VERSION)));
        case OWN_CONFIG:
            question->settable = true;
            return giveThing(question, copyConfig(false));
        case OWN_CLIENTS: return giveThing(question, copyClients());
        case OWN_CLOCK:
            question->settable = true;
            return giveThing(question, copyClock());
        case OWN_SHARE:
            question->settable = true;
            return giveThing(question, copyShare(question->process, !question->room));
        default: return kAudioHardwareUnknownPropertyError;
    }
}

static inline bool isMain(const AudioObjectPropertyAddress *address) {
    return address->mScope == kAudioObjectPropertyScopeGlobal
        && address->mElement == kAudioObjectPropertyElementMain;
}

static OSStatus askPlugIn(const AudioObjectPropertyAddress *address, UInt32 qualifierSize,
                          const void *qualifier, Question *question) {
    if (!isMain(address)) return kAudioHardwareUnknownPropertyError;
    AudioObjectID devices[DEVICES];
    UInt32 count = 0;
    for (UInt32 d = 0; d < DEVICES; d++) {
        const State state = stateOf(d);
        if (state.exists) devices[count++] = objectID(state.life, d, DEVICE);
    }
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: return giveNumber(question, kAudioObjectClassID);
        case kAudioObjectPropertyClass: return giveNumber(question, kAudioPlugInClassID);
        case kAudioObjectPropertyOwner: return giveNumber(question, kAudioObjectUnknown);
        case kAudioObjectPropertyManufacturer: return giveThing(question, CFRetain(CFSTR(MANUFACTURER)));
        case kAudioPlugInPropertyBundleID: return giveThing(question, CFRetain(CFSTR(BUNDLE_ID)));
        case kAudioObjectPropertyOwnedObjects:
            if (!isWanted(kAudioDeviceClassID, qualifierSize, qualifier)) count = 0;
            return giveList(question, devices, count, sizeof devices[0]);
        case kAudioPlugInPropertyDeviceList: return giveList(question, devices, count, sizeof devices[0]);
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            if (!question->room) return giveNumber(question, kAudioObjectUnknown);
            CFTypeRef uid = NULL;
            if (!qualifier || qualifierSize != sizeof uid) return kAudioHardwareBadPropertySizeError;
            memcpy(&uid, qualifier, sizeof uid);
            AudioObjectID found = kAudioObjectUnknown;
            for (UInt32 i = 0; i < count && uid; i++) {
                if (CFEqual(uid, uidOf(devices[i] >> 2 & 0x3F))) found = devices[i];
            }
            return giveNumber(question, found);
        }
        default: return own(address->mSelector, question);
    }
}

static OSStatus askDevice(UInt32 device, State state, const AudioObjectPropertyAddress *address,
                          UInt32 qualifierSize, const void *qualifier, Question *question) {
    const bool in = address->mScope == kAudioObjectPropertyScopeInput;
    const bool out = address->mScope == kAudioObjectPropertyScopeOutput, both = !in && !out;
    // What is true for the whole device, programs often ask with the side they need right now.
    if (both && address->mScope != kAudioObjectPropertyScopeGlobal) return kAudioHardwareUnknownPropertyError;

    // Only the number. A longer name is cut off in narrow menus, and then the number would be missing.
    if (address->mSelector == kAudioObjectPropertyElementName) {
        const UInt32 channel = address->mElement;
        if (both || channel < 1 || channel > state.channels) return kAudioHardwareUnknownPropertyError;
        return giveThing(question, CFStringCreateWithFormat(NULL, NULL, CFSTR("%u"), channel));
    }
    if (address->mElement != kAudioObjectPropertyElementMain) return kAudioHardwareUnknownPropertyError;
    if (device == BACK && both) {
        const OSStatus status = own(address->mSelector, question);
        if (status != kAudioHardwareUnknownPropertyError) return status;
    }

    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: return giveNumber(question, kAudioObjectClassID);
        case kAudioObjectPropertyClass: return giveNumber(question, kAudioDeviceClassID);
        case kAudioObjectPropertyOwner: return giveNumber(question, kAudioObjectPlugInObject);
        case kAudioObjectPropertyName: return giveThing(question, copyDeviceName(device));
        case kAudioObjectPropertyManufacturer: return giveThing(question, CFRetain(CFSTR(MANUFACTURER)));
        case kAudioDevicePropertyDeviceUID: return giveThing(question, CFRetain(uidOf(device)));
        case kAudioDevicePropertyModelUID: return giveThing(question, CFRetain(CFSTR(MODEL_UID)));
        case kAudioDevicePropertyTransportType: return giveNumber(question, kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices: {
            const AudioObjectID itself = objectID(state.life, device, DEVICE);
            return giveList(question, &itself, 1, sizeof itself);
        }
        // Both devices have the same clock. So both name the same number, no matter which.
        case kAudioDevicePropertyClockDomain: return giveNumber(question, 'twir');
        case kAudioDevicePropertyDeviceIsAlive: return giveNumber(question, 1);
        case kAudioDevicePropertyDeviceIsRunning:
            return giveNumber(question, atomic_load(&gRunning[device]) > 0);
        case kAudioDevicePropertyIsHidden: return giveNumber(question, device == BACK);

        // The card can be the output and the input of the whole Mac, the back never. The alert sounds of
        // macOS can be sent to a device of their own, and that is neither of them.
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: return giveNumber(question, device == CARD);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: return giveNumber(question, 0);

        // Both are zero, and that is true: a frame that somebody plays for the time t is at the input of the
        // other side at t. A safety offset protects from hardware that reads along in the buffer. Here is
        // none, only the ring. The host writes a frame before its time and reads it after that. If writing is
        // late after all, the marks in the ring make that spot silent.
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset: return giveNumber(question, 0);

        case kAudioDevicePropertyZeroTimeStampPeriod: return giveNumber(question, PERIOD);
        // Setting it is allowed, but only to the one there is.
        case kAudioDevicePropertyNominalSampleRate: {
            const Float64 rate = RATE;
            question->settable = true;
            return giveValue(question, &rate, sizeof rate);
        }
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            const AudioValueRange range = {RATE, RATE};
            return giveList(question, &range, 1, sizeof range);
        }
        // There is only one format, so there is nothing to bring back after a restart.
        case WANTS_STREAM_FORMATS_RESTORED: return giveNumber(question, 0);

        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams: {
            // For the streams there is no qualifier.
            const bool all = address->mSelector == kAudioDevicePropertyStreams
                || isWanted(kAudioStreamClassID, qualifierSize, qualifier);
            const AudioObjectID input = objectID(state.life, device, INPUT);
            const AudioObjectID output = objectID(state.life, device, OUTPUT), streams[] = {input, output};
            return giveList(question, out ? &output : streams, !all ? 0 : both ? 2 : 1, sizeof input);
        }
        case kAudioObjectPropertyControlList: return giveList(question, NULL, 0, sizeof(AudioObjectID));

        case kAudioDevicePropertyPreferredChannelsForStereo: {
            const UInt32 leftAndRight[2] = {1, state.channels > 1 ? 2 : 1};
            if (both) return kAudioHardwareUnknownPropertyError;
            return giveValue(question, leftAndRight, sizeof leftAndRight);
        }
        case kAudioDevicePropertyPreferredChannelLayout: {
            if (both) return kAudioHardwareUnknownPropertyError;
            // Single channels, no loudspeakers. At the end of AudioChannelLayout there is a list, and one
            // description is already in it. There is room for all channels, but only as many are given as
            // there are.
            struct { AudioChannelLayout head; AudioChannelDescription rest[CHANNELS - 1]; } layout;
            enum { HEAD = offsetof(AudioChannelLayout, mChannelDescriptions) };
            enum { ONE = sizeof(AudioChannelDescription) };
            _Static_assert(sizeof layout == HEAD + CHANNELS * ONE, "There is a gap in the list");
            memset(&layout, 0, sizeof layout);
            layout.head.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
            layout.head.mNumberChannelDescriptions = state.channels;
            layout.head.mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Discrete_0;
            for (UInt32 i = 1; i < state.channels; i++) {
                layout.rest[i - 1].mChannelLabel = kAudioChannelLabel_Discrete_0 | i;
            }
            return giveValue(question, &layout, HEAD + state.channels * ONE);
        }
        default: return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus askStream(UInt32 device, int side, State state, const AudioObjectPropertyAddress *address,
                          Question *question) {
    if (!isMain(address)) return kAudioHardwareUnknownPropertyError;
    const AudioStreamBasicDescription format = formatWith(state.channels);
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: return giveNumber(question, kAudioObjectClassID);
        case kAudioObjectPropertyClass: return giveNumber(question, kAudioStreamClassID);
        case kAudioObjectPropertyOwner: return giveNumber(question, objectID(state.life, device, DEVICE));
        case kAudioObjectPropertyOwnedObjects: return giveList(question, NULL, 0, sizeof(AudioObjectID));
        case kAudioStreamPropertyIsActive:
            question->settable = true;
            return giveNumber(question, atomic_load(&gActive[device][side]));
        case kAudioStreamPropertyDirection: return giveNumber(question, side == IN ? 1 : 0);
        case kAudioStreamPropertyTerminalType: return giveNumber(question, kAudioStreamTerminalTypeLine);
        case kAudioStreamPropertyStartingChannel: return giveNumber(question, 1);
        case kAudioStreamPropertyLatency: return giveNumber(question, 0);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            question->settable = true;
            return giveValue(question, &format, sizeof format);
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            const AudioStreamRangedDescription one = {format, {RATE, RATE}};
            return giveList(question, &one, 1, sizeof one);
        }
        default: return kAudioHardwareUnknownPropertyError;
    }
}

/// The one way for all questions: does the property exist, can it be set, how large is it, what is its value?
/// Each answer is based on one single state, even if that is just changing.
static OSStatus ask(AudioObjectID object, const AudioObjectPropertyAddress *address, UInt32 qualifierSize,
                    const void *qualifier, Question *question) {
    if (!address) return kAudioHardwareIllegalOperationError;
    if (object == kAudioObjectPlugInObject) return askPlugIn(address, qualifierSize, qualifier, question);
    UInt32 device, kind;
    State state;
    if (!findObject(object, &device, &kind, &state)) return kAudioHardwareBadObjectError;
    if (kind == DEVICE) return askDevice(device, state, address, qualifierSize, qualifier, question);
    return askStream(device, kind == INPUT ? IN : OUT, state, address, question);
}

// MARK: - What the host calls

static AudioServerPlugInDriverInterface gInterface;
static AudioServerPlugInDriverInterface *gPointer = &gInterface;

static inline bool isForeign(const void *driver) { return driver != (const void *)&gPointer; }

static ULONG addReference(void *driver) {
    if (isForeign(driver)) return 0;
    return atomic_fetch_add(&gReferences, 1) + 1;
}

/// Everything in here is static, so zero frees nothing.
static ULONG removeReference(void *driver) {
    if (isForeign(driver)) return 0;
    UInt32 count = atomic_load(&gReferences);
    while (count > 0 && !atomic_compare_exchange_weak(&gReferences, &count, count - 1)) {}
    return count > 0 ? count - 1 : 0;
}

static HRESULT queryInterface(void *driver, REFIID wanted, LPVOID *interface) {
    if (!interface) return E_POINTER;
    *interface = NULL;
    if (isForeign(driver)) return E_INVALIDARG;
    const CFUUIDBytes ours = CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID);
    const CFUUIDBytes any = CFUUIDGetUUIDBytes(IUnknownUUID);
    const bool isKnown = memcmp(&wanted, &ours, sizeof ours) == 0 || memcmp(&wanted, &any, sizeof any) == 0;
    if (!isKnown) return E_NOINTERFACE;
    addReference(driver);
    *interface = &gPointer;
    return S_OK;
}

/// Gets what counted before the last restart. If there is nothing there, or nonsense, the driver begins with
/// two channels and its own name. It neither tells nor stores anything while doing so.
static void load(AudioServerPlugInHostRef host) {
    CFPropertyListRef stored = NULL;
    Config config;
    if (host->CopyFromStorage(host, STORAGE_KEY, &stored) != noErr) stored = NULL;
    if (!parse(stored, &config)) {
        release(config.name);
        config = (Config){0};
    }
    release(stored);
    if (!config.name) config.name = CFRetain(FIRST_NAME);
    if (config.channels == 0) config.channels = FIRST_CHANNELS;

    os_unfair_lock_lock(&gLock);
    gWish = config;
    for (UInt32 d = 0; d < DEVICES; d++) appear(d);
    gTold = channelsNow();
    gNews = 0;
    os_unfair_lock_unlock(&gLock);
}

static OSStatus initialize(AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef host) {
    if (isForeign(driver)) return kAudioHardwareBadObjectError;
    // A second time would move the clock while it is running.
    if (!host || atomic_load(&gHost)) return kAudioHardwareIllegalOperationError;
    if (mach_timebase_info(&gTimebase) != KERN_SUCCESS || gTimebase.numer == 0 || gTimebase.denom == 0) {
        return kAudioHardwareUnspecifiedError;
    }
    gPeriod = periodOf(gTimebase);
    gBeginning = ticksNow();
    gQueue = dispatch_queue_create(BUNDLE_ID, DISPATCH_QUEUE_SERIAL);
    if (!gQueue) return kAudioHardwareUnspecifiedError;
    atomic_store(&gHost, host);
    // The devices appear only now. So whoever finds one may rely on everything above.
    load(host);
    return noErr;
}

static OSStatus createDevice(AudioServerPlugInDriverRef driver, CFDictionaryRef description,
                             const AudioServerPlugInClientInfo *client, AudioObjectID *object) {
    (void)description, (void)client, (void)object;
    return isForeign(driver) ? kAudioHardwareBadObjectError : kAudioHardwareUnsupportedOperationError;
}

static OSStatus destroyDevice(AudioServerPlugInDriverRef driver, AudioObjectID object) {
    (void)object;
    return isForeign(driver) ? kAudioHardwareBadObjectError : kAudioHardwareUnsupportedOperationError;
}

/// Which device is meant, and how it is right now. An error if it does not exist, or no more.
static inline OSStatus findDevice(const void *driver, AudioObjectID object, UInt32 *device,
                                  State *state) CA_REALTIME_API {
    UInt32 kind;
    if (isForeign(driver)) return kAudioHardwareBadObjectError;
    return findObject(object, device, &kind, state) && kind == DEVICE ? noErr : kAudioHardwareBadDeviceError;
}

/// The same, but afterwards the caller has the lock, and the device stays as long. Only if there was no
/// error, and then `unlockAndSettle` must follow.
static OSStatus lockDevice(const void *driver, AudioObjectID object, UInt32 *device, State *state) {
    os_unfair_lock_lock(&gLock);
    const OSStatus status = findDevice(driver, object, device, state);
    if (status != noErr) os_unfair_lock_unlock(&gLock);
    return status;
}

/// All programs at the card get the same sound. The driver only remembers who is there, so that the app can
/// say who is playing. At the back there is only the app itself.
static OSStatus addClient(AudioServerPlugInDriverRef driver, AudioObjectID object,
                          const AudioServerPlugInClientInfo *info) {
    UInt32 device;
    State state;
    const OSStatus status = lockDevice(driver, object, &device, &state);
    if (status != noErr) return status;
    if (info && device == CARD) clientComes(info);
    unlockAndSettle();
    return info ? noErr : kAudioHardwareIllegalOperationError;
}

static OSStatus removeClient(AudioServerPlugInDriverRef driver, AudioObjectID object,
                             const AudioServerPlugInClientInfo *info) {
    UInt32 device;
    State state;
    const OSStatus status = lockDevice(driver, object, &device, &state);
    if (status != noErr) return status;
    Client *client = info && device == CARD ? clientWith(info->mClientID) : NULL;
    if (client) clientGoes(client);
    unlockAndSettle();
    return info ? noErr : kAudioHardwareIllegalOperationError;
}

/// Now the sound at this device stands still, Apple promises that. It gets the channels that are wished at
/// this moment.
///
/// Fewer or more channels means that the host needs other buffers, and the driver never learns how large one
/// is. If the host broke its promise and called with an old buffer, the access would miss it. So `safe`
/// remembers the smallest number since the last start. `doOperation` never touches more, and it stays silent
/// until the next start.
static OSStatus performChange(AudioServerPlugInDriverRef driver, AudioObjectID object,
                              UInt64 action, void *info) {
    (void)action, (void)info;
    UInt32 device;
    State state;
    const OSStatus status = lockDevice(driver, object, &device, &state);
    if (status != noErr) return status;
    gAsked[device] = 0;
    if (!isFulfilled(device)) {
        state.channels = gWish.channels;
        if (state.safe > state.channels) state.safe = state.channels;
        state.ready = false;
        setState(device, state);
    }
    unlockAndSettle();
    return noErr;
}

static OSStatus abortChange(AudioServerPlugInDriverRef driver, AudioObjectID object, UInt64 action,
                            void *info) {
    (void)action, (void)info;
    UInt32 device;
    State state;
    const OSStatus status = lockDevice(driver, object, &device, &state);
    if (status != noErr) return status;
    gAsked[device] = 0;
    unlockAndSettle();
    return noErr;
}

static Boolean hasProperty(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t process,
                           const AudioObjectPropertyAddress *address) {
    Question question = {.process = process};
    return !isForeign(driver) && ask(object, address, 0, NULL, &question) == noErr;
}

static OSStatus isPropertySettable(AudioServerPlugInDriverRef driver, AudioObjectID object,
                                   pid_t process, const AudioObjectPropertyAddress *address,
                                   Boolean *settable) {
    if (isForeign(driver)) return kAudioHardwareBadObjectError;
    if (!settable) return kAudioHardwareIllegalOperationError;
    Question question = {.process = process};
    const OSStatus status = ask(object, address, 0, NULL, &question);
    if (status == noErr) *settable = question.settable;
    return status;
}

static OSStatus getPropertyDataSize(AudioServerPlugInDriverRef driver, AudioObjectID object,
                                    pid_t process, const AudioObjectPropertyAddress *address,
                                    UInt32 qualifierSize, const void *qualifier, UInt32 *size) {
    if (isForeign(driver)) return kAudioHardwareBadObjectError;
    if (!size) return kAudioHardwareIllegalOperationError;
    Question question = {.process = process};
    const OSStatus status = ask(object, address, qualifierSize, qualifier, &question);
    if (status == noErr) *size = question.size;
    return status;
}

static OSStatus getPropertyData(AudioServerPlugInDriverRef driver, AudioObjectID object,
                                pid_t process, const AudioObjectPropertyAddress *address,
                                UInt32 qualifierSize, const void *qualifier, UInt32 roomSize,
                                UInt32 *size, void *room) {
    if (isForeign(driver)) return kAudioHardwareBadObjectError;
    if (!size || !room) return kAudioHardwareIllegalOperationError;
    Question question = {.process = process, .room = room, .roomSize = roomSize};
    const OSStatus status = ask(object, address, qualifierSize, qualifier, &question);
    if (status == noErr) *size = question.size;
    return status;
}

static OSStatus setPropertyData(AudioServerPlugInDriverRef driver, AudioObjectID object,
                                pid_t process, const AudioObjectPropertyAddress *address,
                                UInt32 qualifierSize, const void *qualifier, UInt32 size,
                                const void *value) {
    if (isForeign(driver)) return kAudioHardwareBadObjectError;
    union Value { Float64 rate; AudioStreamBasicDescription format; CFTypeRef thing; UInt32 number; };
    union Value current, new = {0};
    Question question = {.process = process};
    OSStatus status = ask(object, address, qualifierSize, qualifier, &question);
    if (status != noErr) return status;
    if (!question.settable) return kAudioHardwareUnsupportedOperationError;
    if (!value) return kAudioHardwareIllegalOperationError;
    if (size != question.size) return kAudioHardwareBadPropertySizeError;
    memcpy(&new, value, size);

    switch (address->mSelector) {
        case OWN_CONFIG: return configure(new.thing);
        case OWN_CLOCK: return steer(new.thing);
        case OWN_SHARE: return handOver(process, new.thing);
        // There is one rate, and one format for each number of channels. A program may only set what is
        // already true.
        case kAudioDevicePropertyNominalSampleRate:
            return new.rate == (Float64)RATE ? noErr : kAudioHardwareIllegalOperationError;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            question = (Question){.process = process, .room = &current,
                                   .roomSize = sizeof current};
            if ((status = ask(object, address, 0, NULL, &question)) != noErr) return status;
            new.format.mReserved = 0;
            return memcmp(&new, &current, size) == 0 ? noErr : kAudioDeviceUnsupportedFormatError;
        case kAudioStreamPropertyIsActive: {
            UInt32 device, kind;
            State state;
            const UInt32 active = new.number != 0;
            os_unfair_lock_lock(&gLock);
            const bool found = findObject(object, &device, &kind, &state);
            const int side = kind == INPUT ? IN : OUT;
            if (found && atomic_exchange(&gActive[device][side], active) != active) {
                gNews |= newActive(device, side);
            }
            unlockAndSettle();
            return found ? noErr : kAudioHardwareBadObjectError;
        }
        default: return kAudioHardwareUnsupportedOperationError;
    }
}

// MARK: Sound

/// Under `gLock`. Before a start the host prepares its buffers. From now on they have the size that counts
/// now, see `performChange`.
static void makeReady(UInt32 device, State state) {
    state.safe = state.channels;
    state.ready = true;
    setState(device, state);
}

static OSStatus startIO(AudioServerPlugInDriverRef driver, AudioObjectID object, UInt32 client) {
    UInt32 device;
    State state;
    OSStatus status = findDevice(driver, object, &device, &state);
    if (status != noErr) return status;
    // The first program brings both rings into memory: this device writes into the one and reads from the
    // other. It does that without the lock, because it takes a moment. Old sound would not come back without
    // it either. The clock goes on, and every number of a frame comes only once.
    if (atomic_load(&gRunning[device]) == 0) empty(gRings[CARD]), empty(gRings[BACK]), emptyShare();
    status = lockDevice(driver, object, &device, &state);
    if (status != noErr) return status;
    atomic_fetch_add(&gRunning[device], 1);
    makeReady(device, state);
    if (device == CARD) clientRuns(client, true);
    unlockAndSettle();
    return noErr;
}

static OSStatus stopIO(AudioServerPlugInDriverRef driver, AudioObjectID object, UInt32 client) {
    UInt32 device;
    State state;
    OSStatus status = lockDevice(driver, object, &device, &state);
    if (status != noErr) return status;
    if (atomic_load(&gRunning[device]) == 0) status = kAudioHardwareNotRunningError;
    else {
        atomic_fetch_sub(&gRunning[device], 1);
        if (device == CARD) clientRuns(client, false);
    }
    unlockAndSettle();
    return status;
}

static OSStatus getZeroTimeStamp(AudioServerPlugInDriverRef driver, AudioObjectID object,
                                 UInt32 client, Float64 *frame, UInt64 *time,
                                 UInt64 *seed) CA_REALTIME_API {
    (void)client;
    UInt32 device;
    State state;
    const OSStatus status = findDevice(driver, object, &device, &state);
    if (status != noErr) return status;
    if (!frame || !time || !seed) return kAudioHardwareIllegalOperationError;
    const Moment point = pointNow();
    *frame = (Float64)(point.number * PERIOD);
    *time = gBeginning + point.ticks;
    *seed = 1;   // The clock may go faster or slower, but it never jumps. So there is only one time line
    return noErr;
}

/// Only the minimum: give the inputs, take the finished mix of the outputs. The host mixes several programs.
///
/// According to Apple it asks this with every start and never in between, so not on the real-time path. So
/// the question is also taken as a sign that everything is prepared anew after a change of channels. Apple
/// does not promise anywhere that `startIO` really comes once more.
static OSStatus willDoOperation(AudioServerPlugInDriverRef driver, AudioObjectID object,
                                UInt32 client, UInt32 operation, Boolean *will, Boolean *inPlace) {
    (void)client;
    UInt32 device;
    State state;
    const OSStatus status = lockDevice(driver, object, &device, &state);
    if (status != noErr) return status;
    if (!state.ready) makeReady(device, state);
    unlockAndSettle();
    if (will) {
        *will = operation == kAudioServerPlugInIOOperationReadInput
            || operation == kAudioServerPlugInIOOperationWriteMix;
    }
    if (inPlace) *inPlace = true;
    return noErr;
}

static OSStatus beginOrEndOperation(AudioServerPlugInDriverRef driver, AudioObjectID object,
                                    UInt32 client, UInt32 operation, UInt32 frames,
                                    const AudioServerPlugInIOCycleInfo *cycle) CA_REALTIME_API {
    (void)client, (void)operation, (void)frames, (void)cycle;
    UInt32 device;
    State state;
    return findDevice(driver, object, &device, &state);
}

/// Nobody has to limit how many frames come: a ring goes round, and only the host knows how large the buffer
/// is. It counts with the channels there were at the start. If they have changed since, and nothing has
/// started anew, it stays silent.
static OSStatus doOperation(AudioServerPlugInDriverRef driver, AudioObjectID object,
                            AudioObjectID stream, UInt32 client, UInt32 operation, UInt32 frames,
                            const AudioServerPlugInIOCycleInfo *cycle, void *buffer,
                            void *secondBuffer) CA_REALTIME_API {
    (void)client, (void)secondBuffer;
    UInt32 device;
    State state = {0};
    const OSStatus status = findDevice(driver, object, &device, &state);
    const bool in = operation == kAudioServerPlugInIOOperationReadInput;
    if (status != noErr) {
        // The card has just gone away, and the host does not know yet. Without this, whatever was last in the
        // buffer would go on sounding.
        const bool justGone = !state.exists && state.life > 0 && state.life == object >> 8;
        if (justGone && in && buffer) memset(buffer, 0, (size_t)frames * state.safe * sizeof(Float32));
        return status;
    }
    if (!buffer || !cycle) return kAudioHardwareIllegalOperationError;
    const bool out = operation == kAudioServerPlugInIOOperationWriteMix;
    if (!in && !out) return kAudioHardwareUnsupportedOperationError;
    if (stream != objectID(state.life, device, in ? INPUT : OUTPUT)) return kAudioHardwareBadStreamError;

    if (in) memset(buffer, 0, (size_t)frames * state.safe * sizeof(Float32));
    SInt64 frame;
    const AudioTimeStamp *time = in ? &cycle->mInputTime : &cycle->mOutputTime;
    if (!state.ready || !frameNumber(time->mSampleTime, &frame)) return noErr;
    if (in) twGet(gRings[device == CARD ? BACK : CARD], frame, frames, state.channels, buffer);
    else put(gRings[device], frame, frames, state.channels, buffer);
    if (out && device == CARD) share(frame, frames, state.channels, buffer);
    return noErr;
}

static AudioServerPlugInDriverInterface gInterface = {
    .QueryInterface = queryInterface,
    .AddRef = addReference,
    .Release = removeReference,
    .Initialize = initialize,
    .CreateDevice = createDevice,
    .DestroyDevice = destroyDevice,
    .AddDeviceClient = addClient,
    .RemoveDeviceClient = removeClient,
    .PerformDeviceConfigurationChange = performChange,
    .AbortDeviceConfigurationChange = abortChange,
    .HasProperty = hasProperty,
    .IsPropertySettable = isPropertySettable,
    .GetPropertyDataSize = getPropertyDataSize,
    .GetPropertyData = getPropertyData,
    .SetPropertyData = setPropertyData,
    .StartIO = startIO,
    .StopIO = stopIO,
    .GetZeroTimeStamp = getZeroTimeStamp,
    .WillDoIOOperation = willDoOperation,
    .BeginIOOperation = beginOrEndOperation,
    .DoIOOperation = doOperation,
    .EndIOOperation = beginOrEndOperation,
};

/// The entrance to the bundle. Info.plist names it under CFPlugInFactories. Nothing else is visible from
/// outside.
__attribute__((visibility("default"))) void *TonewireDriverFactory(CFAllocatorRef allocator, CFUUIDRef type);
void *TonewireDriverFactory(CFAllocatorRef allocator, CFUUIDRef type) {
    (void)allocator;
    if (!type || !CFEqual(type, kAudioServerPlugInTypeUUID)) return NULL;
    addReference(&gPointer);
    return &gPointer;
}

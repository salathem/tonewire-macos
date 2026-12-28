// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// What a program sees of the driver. It uses Core Audio like any other program, only that it is imitated, see
// StandIn/standin.c. Two programs run in here: one that plays and records at the card, and one at the hidden
// back, like our app does it.
//
//   program <bundle>
#include "standin.h"
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(condition, ...) do { if (!(condition)) { \
    printf("FAILED in program.c line %d: %s\n  ", __LINE__, #condition); \
    printf(__VA_ARGS__); printf("\n"); fflush(stdout); _exit(1); } } while (0)
#define WAIT(condition, ...) do { for (int round_ = 0; !(condition); round_++) { \
    CHECK(round_ < 10000, __VA_ARGS__); usleep(1000); } } while (0)

enum { G = kAudioObjectPropertyScopeGlobal, SYSTEM = kAudioObjectSystemObject, MOST = 64 };
#define ADDRESS(what) (AudioObjectPropertyAddress){what, G, 0}

// MARK: - Asking

static AudioObjectID translate(UInt32 what, CFStringRef text) {
    AudioObjectID object = 0;
    UInt32 size = sizeof object;
    const AudioObjectPropertyAddress a = ADDRESS(what);
    CHECK(AudioObjectGetPropertyData(SYSTEM, &a, sizeof text, &text, &size, &object) == noErr, "Translating");
    return object;
}
static AudioObjectID driver(void) {
    return translate(kAudioHardwarePropertyTranslateBundleIDToPlugIn, CFSTR("org.tonewire.driver"));
}
static AudioObjectID card(void) {
    return translate(kAudioHardwarePropertyTranslateUIDToDevice, CFSTR("org.tonewire.card"));
}
static AudioObjectID back(void) {
    return translate(kAudioHardwarePropertyTranslateUIDToDevice, CFSTR("org.tonewire.back"));
}
/// NULL if it does not exist.
static CFTypeRef thing(AudioObjectID object, UInt32 what) {
    CFTypeRef value = NULL;
    UInt32 size = sizeof value;
    const AudioObjectPropertyAddress a = ADDRESS(what);
    return AudioObjectGetPropertyData(object, &a, 0, NULL, &size, &value) == noErr ? value : NULL;
}
static UInt32 number(AudioObjectID object, UInt32 what, UInt32 scope) {
    UInt32 value = 0, size = sizeof value;
    const AudioObjectPropertyAddress a = {what, scope, 0};
    CHECK(AudioObjectGetPropertyData(object, &a, 0, NULL, &size, &value) == noErr, "Property %u", what);
    return value;
}
/// The visible devices. There is only the card, or nothing.
static AudioObjectID onlyVisible(void) {
    AudioObjectID list[8];
    UInt32 size = sizeof list;
    const AudioObjectPropertyAddress a = ADDRESS(kAudioHardwarePropertyDevices);
    CHECK(AudioObjectGetPropertyData(SYSTEM, &a, 0, NULL, &size, list) == noErr && size <= 4,
          "List of devices");
    return size ? list[0] : 0;
}

/// Our app asks at the back. The driver itself says the same, see `expectSame`.
static UInt32 channels(void) {
    CFDictionaryRef config = thing(back(), 'tcfg');
    UInt32 count = 0;
    CHECK(
        config
            && CFNumberGetValue(CFDictionaryGetValue(config, CFSTR("channels")), kCFNumberSInt32Type, &count),
        "No channels");
    CFRelease(config);
    return count;
}
static void set(AudioObjectID object, UInt32 what, CFStringRef key, CFTypeRef value) {
    const void *keys[] = {key}, *values[] = {value};
    CFDictionaryRef config = CFDictionaryCreate(NULL, keys, values, 1, &kCFTypeDictionaryKeyCallBacks,
                                                &kCFTypeDictionaryValueCallBacks);
    const AudioObjectPropertyAddress a = ADDRESS(what);
    CHECK(AudioObjectSetPropertyData(object, &a, 0, NULL, sizeof config, &config) == noErr, "Configuring");
    CFRelease(config);
}
static void lead(Float64 ppm) {
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberFloat64Type, &ppm);
    set(back(), 'tclk', CFSTR("ppm"), number);
    CFRelease(number);
}

/// Both places give the same three values, and the card gives none.
static void expectSame(void) {
    const UInt32 all[] = {'tver', 'tcfg', 'tcli'};
    for (int i = 0; i < 3; i++) {
        CFTypeRef here = thing(back(), all[i]), there = thing(driver(), all[i]);
        CHECK(here && there && CFEqual(here, there), "The back and the driver say something different (%d)",
              i);
        CHECK(thing(card(), all[i]) == NULL, "Our properties are at the card too");
        CFRelease(here), CFRelease(there);
    }
}

/// How many processes have the card open, and whether they play.
static void expectClients(CFIndex count, bool playing) {
    CFArrayRef list = thing(back(), 'tcli');
    CHECK(list && CFArrayGetCount(list) == count, "%ld clients", list ? CFArrayGetCount(list) : -1);
    for (CFIndex i = 0; i < count; i++) {
        CFDictionaryRef one = CFArrayGetValueAtIndex(list, i);
        SInt32 process = 0;
        CFNumberGetValue(CFDictionaryGetValue(one, CFSTR("pid")), kCFNumberSInt32Type, &process);
        const CFTypeRef bundle = CFDictionaryGetValue(one, CFSTR("bundle"));
        const CFTypeRef plays = CFDictionaryGetValue(one, CFSTR("playing"));
        CHECK(process == getpid() && CFEqual(bundle, CFSTR("com.example.program")), "Client %d", process);
        CHECK(plays == (playing ? kCFBooleanTrue : kCFBooleanFalse), "It plays, or not");
    }
    CFRelease(list);
}

// MARK: - Two programs

/// Every frame and every channel has a value of its own, and never zero. Both devices have the same clock. So
/// whoever hears a frame knows from its time what must be in it.
static Float32 tone(SInt64 frame, int from, UInt32 channel) {
    return (Float32)((frame * 2 * MOST + from * MOST + channel) % 8000003 + 1) / 8388608;
}

/// Plays and records at one device. `from`: 0 at the card, 1 at the back.
typedef struct {
    int from;
    AudioObjectID device;
    AudioDeviceIOProcID ID;
    _Atomic UInt64 wrong, right, silent, longest, streak;   // in frames. `streak`: right ones without a gap
    _Atomic UInt32 heard;                                   // channels with sound in the last good frame
    _Atomic SInt64 frame, time;                             // of the last block, as Core Audio names them
} Program;

static void open_(Program *program, AudioObjectID device) {
    program->device = device;
    const OSStatus created = AudioDeviceCreateIOProcIDWithBlock(
        &program->ID, device, NULL,
        ^(const AudioTimeStamp *now, const AudioBufferList *in, const AudioTimeStamp *inTime,
          AudioBufferList *out, const AudioTimeStamp *outTime) {
          (void)now;
          const UInt32 K = in->mBuffers[0].mNumberChannels, frames = in->mBuffers[0].mDataByteSize / 4 / K;
          const Float32 *heard = in->mBuffers[0].mData;
          Float32 *plays = out->mBuffers[0].mData;
          const SInt64 first = (SInt64)inTime->mSampleTime, later = (SInt64)outTime->mSampleTime;
          atomic_store(&program->time, (SInt64)inTime->mHostTime), atomic_store(&program->frame, first);
          for (UInt32 i = 0; i < frames * K; i++) plays[i] = tone(later + i / K, program->from, i % K);
          for (UInt32 i = 0; i < frames; i++, heard += K) {
              UInt32 n = 0;
              while (n < K && heard[n] == tone(first + i, 1 - program->from, n)) n++;
              bool isRight = true;
              for (UInt32 c = n; c < K; c++) isRight &= heard[c] == 0;
              if (!isRight) atomic_fetch_add(&program->wrong, 1);
              else if (n == 0) atomic_fetch_add(&program->silent, 1), atomic_store(&program->streak, 0);
              else {
                  atomic_store(&program->heard, n);
                  atomic_fetch_add(&program->right, 1), atomic_fetch_add(&program->streak, 1);
              }
          }
        });
    CHECK(created == noErr && AudioDeviceStart(device, program->ID) == noErr, "Opening %u", device);
}
static void close_(Program *program) {
    AudioDeviceStop(program->device, program->ID);
    CHECK(AudioDeviceDestroyIOProcID(program->device, program->ID) == noErr, "Closing");
}

static Program gMusic = {.from = 0}, gApp = {.from = 1};
/// Both hear each other in so many channels, for a fifth of a second without a gap.
static void expectSound(UInt32 count) {
    atomic_store(&gMusic.streak, 0), atomic_store(&gApp.streak, 0);
    WAIT(atomic_load(&gMusic.streak) > 9600 && atomic_load(&gApp.streak) > 9600,
         "They do not hear each other");
    CHECK(atomic_load(&gMusic.heard) == count && atomic_load(&gApp.heard) == count,
          "%u and %u channels, not %u", atomic_load(&gMusic.heard), atomic_load(&gApp.heard), count);
    CHECK(atomic_load(&gMusic.wrong) == 0 && atomic_load(&gApp.wrong) == 0, "Wrong sound");
}

/// How many millionths faster than the clock of the Mac a program runs, over `seconds`. It only sees the
/// times of its blocks.
static Float64 speedOf(Program *program, Float64 seconds) {
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    SInt64 frames[2], times[2];
    for (int i = 0; i < 2; i++) {
        if (i) usleep((useconds_t)(seconds * 1e6));
        do frames[i] = atomic_load(&program->frame), times[i] = atomic_load(&program->time);
        while (frames[i] != atomic_load(&program->frame));
    }
    const Float64 passed = (Float64)(times[1] - times[0]) * timebase.numer / timebase.denom / 1e9;
    return ((Float64)(frames[1] - frames[0]) / 48000 / passed - 1) * 1e6;
}

int main(int count, char **words) {
    if (count != 2) { printf("program <bundle>\n"); return 1; }
    setvbuf(stdout, NULL, _IOLBF, 0);
    CHECK(standInStart(words[1]), "The driver cannot be loaded from %s", words[1]);

    CFStringRef version = thing(back(), 'tver');
    CHECK(version && CFStringGetIntValue(version) >= 1, "No version");
    CFRelease(version);
    expectSame();
    CHECK(card() && back(), "The card or the back is missing");
    CHECK(onlyVisible() == card(), "Only the card must be visible");
    for (int out = 0; out < 2; out++) {
        const UInt32 what = kAudioDevicePropertyDeviceCanBeDefaultDevice;
        const UInt32 scope = out ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeInput;
        CHECK(number(card(), what, scope) == 1 && number(back(), what, scope) == 0,
              "Output and input of the Mac");
    }
    CHECK(channels() == 2, "%u channels", channels());
    expectClients(0, false);
    printf("ok: a program finds the driver, the card and the back, and only sees the card\n");

    dispatch_queue_t queue = dispatch_queue_create("program", DISPATCH_QUEUE_SERIAL);
    // At the back, and once more at the driver itself.
    static _Atomic UInt32 configs, clients, lists, configsThere, clientsThere;
    static char seen[200];
    const AudioObjectPropertyAddress config = ADDRESS('tcfg'), who = ADDRESS('tcli');
    const AudioObjectPropertyAddress devices = ADDRESS(kAudioHardwarePropertyDevices);
    for (int there = 0; there < 2; there++) {
        const AudioObjectID object = there ? driver() : back();
        AudioObjectAddPropertyListenerBlock(object, &config, queue,
                                            ^(UInt32 n, const AudioObjectPropertyAddress *a) {
            (void)n, (void)a, atomic_fetch_add(there ? &configsThere : &configs, 1);
        });
        AudioObjectAddPropertyListenerBlock(object, &who, queue,
                                            ^(UInt32 n, const AudioObjectPropertyAddress *a) {
            (void)n, (void)a, atomic_fetch_add(there ? &clientsThere : &clients, 1);
        });
    }
    // Like many programs: it reads the name of a card only when that appears.
    AudioObjectAddPropertyListenerBlock(
        SYSTEM, &devices, queue, ^(UInt32 n, const AudioObjectPropertyAddress *a) {
          static AudioObjectID known;
          (void)n, (void)a;
          const AudioObjectID now = onlyVisible();
          if (now && now != known) {
              CFStringRef name = thing(now, kAudioObjectPropertyName);
              if (name) CFStringGetCString(name, seen, sizeof seen, kCFStringEncodingUTF8), CFRelease(name);
          }
          known = now;
          atomic_fetch_add(&lists, 1);
        });

    open_(&gApp, back());
    expectClients(0, false);   // The app itself is not listed
    open_(&gMusic, card());
    expectSound(2);
    expectClients(1, true);
    WAIT(atomic_load(&clients) > 0, "Nobody tells that a program plays");
    printf("ok: both hear each other in two channels, each frame at its time\n");

    // More and fewer channels while both play. Nobody opens anything anew.
    const UInt32 numbers[] = {64, 33, 1, 32, 63, 8};
    for (int i = 0; i < 6; i++) {
        const UInt32 told = atomic_load(&configs);
        const UInt64 silent = atomic_load(&gApp.silent);
        CFNumberRef wanted = CFNumberCreate(NULL, kCFNumberSInt32Type, &numbers[i]);
        set(i % 2 ? driver() : back(), 'tcfg', CFSTR("channels"), wanted);
        CFRelease(wanted);
        WAIT(atomic_load(&configs) > told && channels() == numbers[i], "%u channels do not arrive",
             numbers[i]);
        expectSound(numbers[i]);
        CHECK(atomic_load(&gApp.silent) > silent, "It was never silent, so this says nothing");
        expectSame();
    }
    printf(
        "ok: 64, 33, 1, 32, 63 and 8 channels while both play: silent for a moment, and right afterwards\n");

    // The app leads the clock of the card. Whoever plays notices nothing, only that the times pass faster.
    static _Atomic UInt32 clocks;
    const AudioObjectPropertyAddress clock = ADDRESS('tclk');
    AudioObjectAddPropertyListenerBlock(
        back(), &clock, queue,
        ^(UInt32 n, const AudioObjectPropertyAddress *a) { (void)n, (void)a, atomic_fetch_add(&clocks, 1); });
    const Float64 before = speedOf(&gMusic, 1);
    CHECK(fabs(before) < 1, "Without a leader it runs %f millionths too fast", before);
    for (int second = 0; second < 3; second++) lead(-50), usleep(1000000);
    const Float64 led = speedOf(&gMusic, 1.5), here = speedOf(&gApp, 1);
    CHECK(fabs(led + 50) < 1 && fabs(here + 50) < 1, "Led at -50 it runs at %f and %f", led, here);
    CHECK(thing(card(), 'tclk') == NULL, "The clock is at the card too");
    WAIT(atomic_load(&clocks) == 1, "Told %u times that somebody leads", atomic_load(&clocks));
    expectSound(8);
    printf("ok: the app leads the clock, and the other program follows: %.1f and %.1f millionths\n", led,
           here);

    // A new name. The card goes away and comes back. The app at the back notices nothing.
    const AudioObjectID old = card(), hidden = back();
    const UInt32 told = atomic_load(&lists);
    set(back(), 'tcfg', CFSTR("name"), CFSTR("Stage"));
    WAIT(atomic_load(&lists) > told, "The card does not go away");
    CHECK(card() == 0 && back() == hidden, "It is still there");
    WAIT(atomic_load(&lists) > told + 1, "The card does not come back");
    CHECK(card() && card() != old && back() == hidden, "It has the old number");
    dispatch_sync(queue, ^{ CHECK(strcmp(seen, "Stage") == 0, "A program sees the name \"%s\"", seen); });
    expectClients(0, false);
    CHECK(AudioDeviceStart(old, gMusic.ID) != noErr, "The old card can still be started");
    close_(&gMusic);
    open_(&gMusic, card());
    expectSound(8);
    expectSame();
    WAIT(atomic_load(&configs) == atomic_load(&configsThere)
             && atomic_load(&clients) == atomic_load(&clientsThere),
         "At the back other news arrive than at the driver");
    printf("ok: a new name arrives in every program, and the app plays on\n");

    // The audio system starts anew. Everything is as it was before, and both open their devices once more.
    standInRestart();
    CHECK(card() == 0 && back() == 0 && driver() == 0, "It is still there");
    WAIT(card() && back() && driver(), "They do not come back");
    CHECK(channels() == 8, "%u channels", channels());
    open_(&gApp, back()), open_(&gMusic, card());
    expectSound(8);
    close_(&gApp), close_(&gMusic);
    expectClients(0, false);
    CHECK(!standInMistake(), "%s", standInMistake());
    CHECK(standInBlocks() == 0, "Something is still open");
    printf("ok: after a restart of the audio system both hear each other again; %llu frames in all, no wrong "
           "one\n",
           atomic_load(&gMusic.right) + atomic_load(&gApp.right));
    return 0;
}

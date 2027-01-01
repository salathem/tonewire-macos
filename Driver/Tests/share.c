// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// Checks the memory that the card shares with the app, with the finished bundle and with a real second
// program that reads it. It opens no audio device and makes no sound. Core Audio is not even linked.
//
//   share <bundle> [short]      "short" plays for a shorter time
//   share <bundle> measure      how much longer a call takes while the app reads
//   share read <name> <how>     the second program. It is started by the first one
//
// The bundle has to trust the program that loads it (TONEWIRE_TRUSTS_ITSELF), and its keys should not count
// for long (TONEWIRE_KEY_MS).
#include "../Share/include/tonewire_share.h"
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

enum { G = kAudioObjectPropertyScopeGlobal, RATE = 48000 };
enum { READ = kAudioServerPlugInIOOperationReadInput, WRITE = kAudioServerPlugInIOOperationWriteMix };
enum { FRAMES = 128 };

static AudioServerPlugInDriverRef T;
#define CALL(what, ...) ((*T)->what(T, ##__VA_ARGS__))
#define CHECK(condition, ...) do { if (!(condition)) { \
    printf("FAILED in %s, share.c line %d: %s\n  ", __func__, __LINE__, #condition); \
    printf(__VA_ARGS__); printf("\n"); fflush(stdout); _exit(1); } } while (0)
#define ADDRESS(what) (AudioObjectPropertyAddress){what, G, 0}
#define SHARE ADDRESS('tshr')

static double ticksPerSecond(void) {
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    return 1e9 * timebase.denom / timebase.numer;
}

/// What a program plays: every channel of a frame has the same number in it, and the channel. So nobody can
/// mix up two frames, or two channels, without this being seen.
static float valueOf(int64_t frame, uint32_t channel) {
    return (float)(frame % 4096 * 64 + channel + 1) / 300000;
}

/// What the second program has seen.
typedef struct { uint64_t whole, silent, wrong, late, turns; } Seen;

/// Reads like the app: every block as soon as its last frame is over.
static Seen listen(const void *memory, double seconds, uint32_t channels, bool *isOver) {
    Seen seen = {0};
    float room[FRAMES * TW_CHANNELS];
    TWPoint last, next;
    while (!twClock(memory, mach_absolute_time(), &last, &next)) {}
    const uint64_t end = mach_absolute_time() + (uint64_t)(seconds * ticksPerSecond());
    double ticks = (double)(next.time - last.time) / TW_PERIOD;
    int64_t frame = last.frame + (int64_t)((double)(mach_absolute_time() - last.time) / ticks) + FRAMES;
    while (mach_absolute_time() < end && !(isOver && *isOver)) {
        // The block may begin before the last point.
        const int64_t until = (int64_t)((double)(frame + FRAMES - last.frame) * ticks);
        mach_wait_until(last.time + (uint64_t)until);
        twRead(memory, frame, FRAMES, channels, room);
        for (uint32_t i = 0; i < FRAMES; i++) {
            uint32_t right = 0, silent = 0;
            for (uint32_t c = 0; c < channels; c++) {
                right += room[i * channels + c] == valueOf(frame + i, c);
                silent += room[i * channels + c] == 0;
            }
            // Either all of it or nothing.
            if (right == channels) seen.whole++;
            else if (silent == channels) seen.silent++;
            else seen.wrong++;
        }
        if (!twIsAlive(memory, mach_absolute_time() - (uint64_t)ticksPerSecond())) seen.late++;
        frame += FRAMES, seen.turns++;
        if (twClock(memory, mach_absolute_time(), &last, &next)) {
            ticks = (double)(next.time - last.time) / TW_PERIOD;
        }
    }
    return seen;
}

static const void *openShare(const char *name) {
    const void *memory = NULL;
    errno = twOpen(name, &memory);
    return memory;
}

// MARK: - The second program

/// `how`: so many seconds, or "crash": it reads as fast as it can until somebody kills it. Or "hang": it has
/// the memory and does nothing.
static int second(const char *name, const char *how, uint32_t channels) {
    const void *memory = openShare(name);
    printf("%s\n", memory ? "open" : strerror(errno));
    fflush(stdout);
    if (!memory) return 1;
    if (strcmp(how, "hang") == 0) while (true) sleep(1);
    if (strcmp(how, "crash") == 0) {
        static float room[4096 * TW_CHANNELS];
        for (int64_t frame = 0;; frame += 4096) twRead(memory, frame, 4096, TW_CHANNELS, room);
    }
    const Seen seen = listen(memory, atof(how), channels, NULL);
    printf("%llu %llu %llu %llu %llu\n", seen.whole, seen.silent, seen.wrong, seen.late, seen.turns);
    return 0;
}

extern char **environ;
/// Its output comes at `output`, and the first line has already been read: it has the memory.
static pid_t begin(const char *itself, const char *name, const char *how, uint32_t channels, FILE **output) {
    int ends[2];
    CHECK(pipe(ends) == 0, "No pipe");
    posix_spawn_file_actions_t files;
    posix_spawn_file_actions_init(&files);
    posix_spawn_file_actions_adddup2(&files, ends[1], 1);
    posix_spawn_file_actions_addclose(&files, ends[0]);
    char count[8];
    snprintf(count, sizeof count, "%u", channels);
    char *words[] = {(char *)itself, "read", (char *)name, (char *)how, count, NULL};
    pid_t process;
    CHECK(posix_spawn(&process, itself, &files, NULL, words, environ) == 0, "It cannot be started");
    close(ends[1]);
    *output = fdopen(ends[0], "r");
    char line[100] = "";
    CHECK(fgets(line, sizeof line, *output) && strcmp(line, "open\n") == 0, "It says %s", line);
    return process;
}

// MARK: - The audio system, imitated

static CFPropertyListRef gStored;
static OSStatus changed(AudioServerPlugInHostRef host, AudioObjectID object, UInt32 count,
                        const AudioObjectPropertyAddress *addresses) {
    (void)host, (void)object, (void)count, (void)addresses;
    return noErr;
}
static OSStatus copy(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef *value) {
    (void)host, (void)key;
    if (gStored) *value = CFRetain(gStored);
    return gStored ? noErr : kAudioHardwareUnspecifiedError;
}
static OSStatus store(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef value) {
    (void)host, (void)key, (void)value;
    return noErr;
}
static OSStatus forget(AudioServerPlugInHostRef host, CFStringRef key) {
    (void)host, (void)key;
    return noErr;
}
static _Atomic AudioObjectID gAsked;
static OSStatus ask(AudioServerPlugInHostRef host, AudioObjectID object, UInt64 action, void *info) {
    (void)host, (void)action, (void)info;
    atomic_store(&gAsked, object);
    return noErr;
}
static const AudioServerPlugInHostInterface HOST = {changed, copy, store, forget, ask};
static AudioServerPlugInHostRef gHost = &HOST;

static AudioObjectID gCard, gBack;
static void load(const char *path) {
    const CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path,
                                                                 (CFIndex)strlen(path), true);
    const CFPlugInRef bundle = CFPlugInCreate(NULL, url);
    CFRelease(url);
    CHECK(bundle, "There is no bundle at %s", path);
    const CFArrayRef all = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, bundle);
    CHECK(all && CFArrayGetCount(all) == 1, "It has no factory");
    IUnknownVTbl **unknown =
        CFPlugInInstanceCreate(NULL, CFArrayGetValueAtIndex(all, 0), kAudioServerPlugInTypeUUID);
    const REFIID wanted = CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID);
    CHECK(unknown && (*unknown)->QueryInterface(unknown, wanted, (LPVOID *)&T) == S_OK, "No driver");
    CHECK(CALL(Initialize, gHost) == noErr, "It does not begin");
    AudioObjectID devices[2];
    UInt32 size;
    CHECK(CALL(GetPropertyData, kAudioObjectPlugInObject, 0, &ADDRESS(kAudioPlugInPropertyDeviceList), 0,
               NULL, sizeof devices, &size, devices) == noErr && size == 8, "There are not two devices");
    gCard = devices[0], gBack = devices[1];
}

static CFDictionaryRef newWish(CFStringRef key, CFTypeRef value) {
    return CFDictionaryCreate(NULL, (const void **)&key, &value, 1, &kCFTypeDictionaryKeyCallBacks,
                              &kCFTypeDictionaryValueCallBacks);
}

/// The new number of channels counts at both devices.
static void setChannels(SInt32 channels) {
    const CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt32Type, &channels);
    const CFDictionaryRef wish = newWish(CFSTR("channels"), number);
    CHECK(CALL(SetPropertyData, kAudioObjectPlugInObject, 0, &ADDRESS('tcfg'), 0, NULL, 8, &wish) == noErr,
          "%d channels", channels);
    CFRelease(wish), CFRelease(number);
    const AudioObjectID both[] = {gCard, gBack};
    for (int d = 0; d < 2; d++) {
        CHECK(CALL(PerformDeviceConfigurationChange, both[d], 0, NULL) == noErr, "Change");
        Boolean will, inPlace;
        CHECK(CALL(WillDoIOOperation, both[d], 1, WRITE, &will, &inPlace) == noErr && will, "It plays");
    }
}

/// What `tshr` says to this process.
static CFDictionaryRef says(pid_t process) {
    CFDictionaryRef all = NULL;
    UInt32 size = 0;
    CHECK(CALL(GetPropertyData, gBack, process, &SHARE, 0, NULL, 8, &size, &all) == noErr && size == 8 && all,
          "It says nothing");
    return all;
}
/// Empty: nothing.
static void textIn(CFDictionaryRef all, CFStringRef key, char *text) {
    const CFStringRef value = CFDictionaryGetValue(all, key);
    if (!value || !CFStringGetCString(value, text, 64, kCFStringEncodingASCII)) text[0] = 0;
}
static OSStatus give(pid_t process, CFStringRef key, CFTypeRef value) {
    const CFDictionaryRef wish = newWish(key, value);
    const OSStatus status = CALL(SetPropertyData, gBack, process, &SHARE, 0, NULL, 8, &wish);
    CFRelease(wish);
    return status;
}
static OSStatus bring(pid_t process, const char *key) {
    const CFStringRef text = CFStringCreateWithCString(NULL, key, kCFStringEncodingASCII);
    const OSStatus status = give(process, CFSTR("key"), text);
    CFRelease(text);
    return status;
}
static SInt64 numberIn(CFDictionaryRef all, CFStringRef key) {
    SInt64 number = -1;
    const CFNumberRef value = CFDictionaryGetValue(all, key);
    CHECK(value && CFNumberGetValue(value, kCFNumberSInt64Type, &number), "A number is missing");
    return number;
}
static bool isOpen(void) {
    const CFDictionaryRef all = says(0);
    const bool isOpen = CFDictionaryGetValue(all, CFSTR("open")) == kCFBooleanTrue;
    CFRelease(all);
    return isOpen;
}

/// The whole way of the app, until it has a name.
static void fetchName(char *name) {
    char key[64];
    CFDictionaryRef all = says(getpid());
    textIn(all, CFSTR("key"), key);
    CFRelease(all);
    CHECK(strlen(key) == 26, "There is no key");
    CHECK(bring(getpid(), key) == noErr, "The key does not count");
    all = says(getpid());
    textIn(all, CFSTR("name"), name);
    CHECK(strncmp(name, "/tw.", 4) == 0 && strlen(name) == 30, "There is no name: %s", name);
    CHECK(CFDictionaryGetValue(all, CFSTR("open")) == kCFBooleanTrue && numberIn(all, CFSTR("problem")) == 0,
          "It is not open");
    CFRelease(all);
}

static AudioTimeStamp stamp(SInt64 frame) {
    return (AudioTimeStamp){.mSampleTime = (Float64)frame, .mFlags = kAudioTimeStampSampleTimeValid};
}
/// A program plays these frames into a device.
static void play(AudioObjectID device, SInt64 frame, UInt32 frames, UInt32 channels) {
    static _Thread_local Float32 sound[4096 * TW_CHANNELS];
    for (UInt32 i = 0; i < frames; i++) {
        for (UInt32 c = 0; c < channels; c++) sound[i * channels + c] = valueOf(frame + i, c);
    }
    const AudioServerPlugInIOCycleInfo info = {.mInputTime = stamp(frame), .mOutputTime = stamp(frame)};
    CHECK(CALL(DoIOOperation, device, device + 2, 1, WRITE, frames, &info, sound, NULL) == noErr, "Playing");
}

// MARK: - Checks

/// Whoever is not our app learns whether it is open, and nothing else.
static void strangers(void) {
    const pid_t others[] = {0, 1, -1, getppid(), 999999};
    char text[64];
    for (int i = 0; i < 5; i++) {
        const CFDictionaryRef all = says(others[i]);
        textIn(all, CFSTR("no"), text);
        CHECK(text[0] && CFDictionaryGetCount(all) == 4, "Process %d is not refused", others[i]);
        CHECK(!CFDictionaryGetValue(all, CFSTR("key")) && !CFDictionaryGetValue(all, CFSTR("name")),
              "Process %d gets something", others[i]);
        CFRelease(all);
        CHECK(give(others[i], CFSTR("end"), kCFBooleanTrue) != noErr, "Process %d may end it", others[i]);
    }
    // The key of our app in other hands. After that it is worth nothing in ours either.
    CFDictionaryRef all = says(getpid());
    textIn(all, CFSTR("key"), text);
    CFRelease(all);
    CHECK(bring(getppid(), text) != noErr, "Somebody else may use our key");
    CHECK(!isOpen(), "There is a memory although nobody has asked for it properly");
    const CFTypeRef nonsense[] = {kCFBooleanTrue, CFSTR(""), CFSTR("abcdefghijklmnopqrstuvwxyz"), NULL};
    for (int i = 0; nonsense[i]; i++) {
        CHECK(give(getpid(), CFSTR("key"), nonsense[i]) != noErr, "Nonsense %d is a key", i);
        CHECK(give(getpid(), CFSTR("other"), nonsense[i]) != noErr, "Nonsense %d is a wish", i);
    }
    printf("ok: others are refused, also with our key, and learn only whether it is open\n");
}

static void names(useconds_t keyTime) {
    char key[64], name[64], again[64];
    CFDictionaryRef all = says(getpid());
    textIn(all, CFSTR("key"), key);
    CFRelease(all);
    usleep(keyTime + 100000);
    CHECK(bring(getpid(), key) != noErr, "An old key counts");
    fetchName(name);
    const void *memory = openShare(name);
    CHECK(memory, "It cannot be read: %s", strerror(errno));
    CHECK(shm_open(name, O_RDWR) < 0 && errno == EACCES, "Somebody else can write");
    all = says(getpid());
    textIn(all, CFSTR("name"), again);
    CFRelease(all);
    CHECK(!again[0], "The name comes twice");
    usleep(keyTime + 200000);
    CHECK(shm_open(name, O_RDONLY) < 0 && errno == ENOENT, "The name still counts");
    CHECK(twIsAlive(memory, mach_absolute_time() - (uint64_t)ticksPerSecond() / 2), "No sign of life");
    play(gCard, 1000, 1, 2);
    float two[2];
    CHECK(twRead(memory, 1000, 1, 2, two) == 1 && two[1] == valueOf(1000, 1), "It does not go on");
    // Another one takes its place, and this one is over. But nothing breaks.
    fetchName(again);
    CHECK(strcmp(name, again) != 0 && !twIsAlive(memory, 0), "The old one goes on");
    play(gCard, 2000, 1, 2);
    CHECK(twRead(memory, 2000, 1, 2, two) == 0 && two[0] == 0, "Something still comes into the old one");
    CHECK(give(getpid(), CFSTR("end"), kCFBooleanTrue) == noErr && !isOpen(), "It does not end");
    munmap((void *)memory, sizeof(TWShare));
    printf("ok: a name counts once and for a moment, and nobody else can write\n");
}

/// Every channel in its place, for every number of channels, all around the ring. What goes into the back
/// does not come here.
static void sound(void) {
    char name[64];
    fetchName(name);
    const void *memory = openShare(name);
    CHECK(memory, "It cannot be read");
    static float room[512 * (TW_CHANNELS + 1)];
    const SInt32 counts[] = {1, 2, 3, 8, 33, 64, 2};
    SInt64 frame = 0;
    for (int n = 0; n < 7; n++) {
        const UInt32 K = (UInt32)counts[n];
        setChannels(counts[n]);
        const uint64_t before = twWritten(memory);
        for (int i = 0; i < 70; i++, frame += 512) {
            CHECK(twRead(memory, frame, 512, K, room) == 0, "There is something from the future");
            play(gBack, frame, 512, K);
            CHECK(twRead(memory, frame, 512, K, room) == 0, "What goes into the back comes here");
            play(gCard, frame, 512, K);
            // Also if the app expects more channels than there are, or fewer.
            for (UInt32 k = K > 1 ? K - 1 : 1; k <= K + 1 && k <= 64; k++) {
                CHECK(twRead(memory, frame, 512, k, room) == 512, "Frames are missing");
                for (UInt32 s = 0; s < 512 * k; s++) {
                    const float wanted = s % k < K ? valueOf(frame + s / k, s % k) : 0;
                    CHECK(room[s] == wanted, "%u of %u channels, frame %u: %f", s % k, K, s / k, room[s]);
                }
            }
            if (i > 65) CHECK(twRead(memory, frame - TW_RING, 512, K, room) == 0, "Old sound comes back");
        }
        CHECK(twWritten(memory) - before == 70 * 512, "It does not count what comes in");
    }
    CHECK(twRead(memory, -5, 5, 2, room) == 0, "There is something before the beginning");
    CHECK(give(getpid(), CFSTR("end"), kCFBooleanTrue) == noErr, "It does not end");
    munmap((void *)memory, sizeof(TWShare));
    printf("ok: 1 to 64 channels, all around the ring, and nothing else\n");
}

/// The clock of the memory and the one that the audio system gets are the same.
static void clocks(void) {
    char name[64];
    fetchName(name);
    const void *memory = openShare(name);
    CHECK(memory, "It cannot be read");
    for (int i = 0; i < 300; i++) {
        if (i % 50 == 20) {
            const Float64 speed = i % 100 == 20 ? 400 : -400;
            const CFNumberRef number = CFNumberCreate(NULL, kCFNumberFloat64Type, &speed);
            const CFDictionaryRef wish = newWish(CFSTR("ppm"), number);
            CHECK(CALL(SetPropertyData, gBack, 0, &ADDRESS('tclk'), 0, NULL, 8, &wish) == noErr, "Leading");
            CFRelease(wish), CFRelease(number);
        }
        Float64 frame;
        UInt64 time, seed;
        TWPoint last, next;
        CHECK(CALL(GetZeroTimeStamp, gCard, 1, &frame, &time, &seed) == noErr, "No time");
        CHECK(twClock(memory, mach_absolute_time(), &last, &next), "The app gets no time");
        const TWPoint same = last.frame == (int64_t)frame ? last : (TWPoint){last.frame - TW_PERIOD, time};
        CHECK(same.frame == (int64_t)frame && same.time == time, "The clocks are different: %lld %llu, %f "
              "%llu", last.frame, last.time, frame, time);
        usleep(10000);
    }
    CHECK(give(getpid(), CFSTR("end"), kCFBooleanTrue) == noErr, "It does not end");
    munmap((void *)memory, sizeof(TWShare));
    printf("ok: the app and the audio system get the same time, also while somebody leads the clock\n");
}

static _Atomic bool gIsOver, gPauses;
static _Atomic UInt32 gChannels;
/// A call for 128 frames, in microseconds.
typedef struct { double longest, sum; UInt64 count; } Cost;
/// Plays in time, like the audio system: every block a little before it is heard.
static void *player(void *cost) {
    Cost *c = cost;
    const double second = ticksPerSecond();
    Float64 point;
    UInt64 time, seed;
    CHECK(CALL(GetZeroTimeStamp, gCard, 1, &point, &time, &seed) == noErr, "No time");
    SInt64 frame = (SInt64)(point + (double)(mach_absolute_time() - time) / second * RATE) + 4 * FRAMES;
    while (!atomic_load(&gIsOver) && !atomic_load(&gPauses)) {
        const double due = (double)time + ((double)frame - point) / RATE * second;
        mach_wait_until((UInt64)(due - 3.0 * FRAMES / RATE * second));
        const UInt64 begin = mach_absolute_time();
        play(gCard, frame, FRAMES, atomic_load(&gChannels));
        const double took = (double)(mach_absolute_time() - begin) / second * 1e6;
        c->longest = fmax(c->longest, took), c->sum += took, c->count++;
        frame += FRAMES;
    }
    return NULL;
}
static void *burden(void *nothing) {
    volatile double x = 1;
    while (!atomic_load(&gIsOver)) for (int i = 0; i < 100000; i++) x = x * 1.0000001 + 1e-9;
    return nothing;
}

/// A second program reads along while this one plays and all processors are busy. Others crash or hang in the
/// middle of reading.
static void twoPrograms(const char *itself, double seconds) {
    char name[64], how[16], line[200];
    Cost cost = {0};
    atomic_store(&gChannels, 64);
    setChannels(64);
    fetchName(name);
    pthread_t threads[1 + 64];
    const int busy = (int)sysconf(_SC_NPROCESSORS_ONLN) > 64 ? 64 : (int)sysconf(_SC_NPROCESSORS_ONLN);
    atomic_store(&gIsOver, false);
    pthread_create(&threads[0], NULL, player, &cost);
    usleep(50000);
    FILE *output, *crashes, *hangs;
    snprintf(how, sizeof how, "%f", seconds);
    const pid_t reader = begin(itself, name, how, 64, &output);
    const pid_t crash = begin(itself, name, "crash", 64, &crashes);
    const pid_t hang = begin(itself, name, "hang", 64, &hangs);
    for (int i = 0; i < busy; i++) pthread_create(&threads[1 + i], NULL, burden, NULL);
    usleep((useconds_t)(seconds * 400000));
    kill(crash, SIGKILL);
    CHECK(fgets(line, sizeof line, output), "The second program says nothing");
    int status;
    waitpid(reader, &status, 0), waitpid(crash, NULL, 0);
    CHECK(waitpid(hang, NULL, WNOHANG) == 0, "It should hang");
    atomic_store(&gIsOver, true);
    for (int i = 0; i <= busy; i++) pthread_join(threads[i], NULL);
    Seen seen;
    CHECK(sscanf(line, "%llu %llu %llu %llu %llu", &seen.whole, &seen.silent, &seen.wrong, &seen.late,
                 &seen.turns) == 5, "It says %s", line);
    CHECK(seen.wrong == 0, "%llu frames are half one and half another", seen.wrong);
    CHECK(seen.whole > seconds * RATE * 0.5, "Only %llu frames have come", seen.whole);
    CHECK(seen.late == 0, "%llu times there was no sign of life", seen.late);
    const double lost = (double)seen.silent / (double)(seen.whole + seen.silent);
    CHECK(isOpen(), "The card has stopped because a reader has crashed");
    CHECK(give(getpid(), CFSTR("end"), kCFBooleanTrue) == noErr, "It does not end");
    kill(hang, SIGKILL), waitpid(hang, NULL, 0);
    fclose(output), fclose(crashes), fclose(hangs);
    printf("ok: a second program reads 64 channels while %d threads keep the Mac busy: %llu frames, %.3f %% "
           "too late, none broken. One has crashed, one hangs, and the card plays on. A call takes %.1f µs, "
           "%.1f at most\n", busy, seen.whole, lost * 100, cost.sum / (double)cost.count, cost.longest);
}

/// The channels change while somebody reads. Nobody ever gets a frame that is only half right.
static _Atomic UInt64 gBroken, gWhole;
static void *follower(void *memory) {
    float room[FRAMES * TW_CHANNELS];
    TWPoint last, next;
    while (!atomic_load(&gIsOver)) {
        if (!twClock(memory, mach_absolute_time(), &last, &next)) continue;
        const double ticks = (double)(next.time - last.time) / TW_PERIOD;
        const int64_t now = last.frame + (int64_t)((double)(mach_absolute_time() - last.time) / ticks);
        const uint32_t K = TW_CHANNELS;
        twRead(memory, now - FRAMES, FRAMES, K, room);
        for (uint32_t i = 0; i < FRAMES; i++) {
            // From the first channel on they are right, and after the last one there is silence.
            uint32_t c = 0;
            while (c < K && room[i * K + c] == valueOf(now - FRAMES + i, c)) c++;
            atomic_fetch_add(c > 0 ? &gWhole : &gBroken, c > 0);
            while (c < K && room[i * K + c] == 0) c++;
            if (c < K) atomic_fetch_add(&gBroken, 1);
        }
        usleep(500);
    }
    return NULL;
}
static void changes(int rounds) {
    char name[64];
    Cost cost = {0};
    fetchName(name);
    void *memory = (void *)openShare(name);
    CHECK(memory, "It cannot be read");
    pthread_t threads[2];
    atomic_store(&gIsOver, false);
    pthread_create(&threads[1], NULL, follower, memory);
    for (int i = 0; i < rounds; i++) {
        const SInt32 counts[] = {2, 64, 1, 8, 16};
        // The audio system stops the sound while the channels change, and begins anew after that.
        setChannels(counts[i % 5]);
        atomic_store(&gChannels, (UInt32)counts[i % 5]);
        atomic_store(&gPauses, false);
        pthread_create(&threads[0], NULL, player, &cost);
        usleep(30000);
        atomic_store(&gPauses, true);
        pthread_join(threads[0], NULL);
    }
    atomic_store(&gPauses, false);
    atomic_store(&gIsOver, true);
    pthread_join(threads[1], NULL);
    CHECK(atomic_load(&gBroken) == 0, "%llu frames are broken", atomic_load(&gBroken));
    CHECK(atomic_load(&gWhole) > 1000, "Hardly anything has come");
    CHECK(give(getpid(), CFSTR("end"), kCFBooleanTrue) == noErr, "It does not end");
    munmap(memory, sizeof(TWShare));
    printf("ok: the channels change %d times while the app reads, and %llu frames are whole\n", rounds,
           atomic_load(&gWhole));
}

static double megabytes(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    CHECK(task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS, "Memory");
    return (double)info.virtual_size / 1048576;
}
/// Plays without any pause, and long blocks. So nearly always somebody is writing when a memory goes.
static void *hammer(void *nothing) {
    for (SInt64 frame = 0; !atomic_load(&gIsOver); frame += 4096) play(gCard, frame, 4096, 64);
    return nothing;
}
/// The app begins anew again and again while a program plays. Nothing is left behind, and nothing goes that
/// somebody is still writing into.
static void againAndAgain(int rounds) {
    pthread_t thread;
    setChannels(64);
    atomic_store(&gIsOver, false);
    pthread_create(&thread, NULL, hammer, NULL);
    char name[64];
    fetchName(name);
    usleep(100000);
    const double before = megabytes();
    for (int i = 0; i < rounds; i++) {
        fetchName(name);
        if (i % 3 == 0) CHECK(give(getpid(), CFSTR("end"), kCFBooleanTrue) == noErr, "It does not end");
    }
    usleep(300000);
    const double more = megabytes() - before;
    atomic_store(&gIsOver, true);
    pthread_join(thread, NULL);
    CHECK(more < 60, "%.0f MB are left behind", more);
    give(getpid(), CFSTR("end"), kCFBooleanTrue);
    printf("ok: %d memories one after the other while a program plays, and none is left behind\n", rounds);
}

static double average(UInt32 channels, UInt32 frames) {
    enum { ROUNDS = 4000 };
    const UInt64 begin = mach_absolute_time();
    for (int i = 0; i < ROUNDS; i++) {
        static Float32 sound[4096 * TW_CHANNELS];
        const AudioServerPlugInIOCycleInfo info = {.mOutputTime = stamp((SInt64)i * frames)};
        CALL(DoIOOperation, gCard, gCard + 2, 1, WRITE, frames, &info, sound, NULL);
    }
    (void)channels;
    return (double)(mach_absolute_time() - begin) / ticksPerSecond() * 1e6 / ROUNDS;
}
static void measure(void) {
    const UInt32 cases[][2] = {{2, 512}, {8, 128}, {64, 64}, {64, 512}};
    for (int i = 0; i < 4; i++) {
        const UInt32 K = cases[i][0], frames = cases[i][1];
        setChannels((SInt32)K);
        average(K, frames);
        const double without = average(K, frames);
        char name[64];
        fetchName(name);
        average(K, frames);
        const double with = average(K, frames), time = frames / 48000.0 * 1e6;
        give(getpid(), CFSTR("end"), kCFBooleanTrue);
        printf("%2u channels, %3u frames: %.2f µs without the app, %.2f µs with it, of %.0f µs: %.2f %% more"
               "\n", K, frames, without, with, time, (with - without) / time * 100);
    }
}

static void crashed(int signal) {
    const char text[] = "FAILED: the driver has crashed\n";
    (void)signal;
    write(1, text, sizeof text - 1);
    _exit(1);
}

int main(int count, char **words) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (count == 5 && strcmp(words[1], "read") == 0) {
        return second(words[2], words[3], (uint32_t)atoi(words[4]));
    }
    if (count < 2) return 1;
#if !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer)
    for (int s = 0; s < 3; s++) signal((int[]){SIGSEGV, SIGBUS, SIGTRAP}[s], crashed);
#else
    (void)crashed;
#endif
    const char *milliseconds = getenv("TONEWIRE_KEY_MS");
    const bool isShort = count > 2 && strcmp(words[2], "short") == 0;
    load(words[1]);
    UInt32 running = 1;
    CHECK(CALL(StartIO, gCard, running) == noErr && CALL(StartIO, gBack, running) == noErr, "No start");
    if (count > 2 && strcmp(words[2], "measure") == 0) { measure(); return 0; }
    strangers();
    names(1000 * (useconds_t)atoi(milliseconds && milliseconds[0] ? milliseconds : "2000"));
    sound();
    clocks();
    changes(isShort ? 20 : 60);
    againAndAgain(isShort ? 30 : 200);
    twoPrograms(words[0], isShort ? 3 : 10);
    printf("ok: the memory for the app\n");
    return 0;
}

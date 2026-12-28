// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// Checks from the inside what the finished bundle cannot show: the clock over 30 days, that no text is left
// behind, and all the nonsense that could be in storage. The finished bundle only reads that once, at its
// start.
//
//   inside [short]      "short" leaves out the clock, so that it is quick with a sanitizer too
#include "../TonewireDriver.c"
#include <stdio.h>

static bool expect(bool good, const char *what) {
    if (!good) printf("FAILED in inside.c: %s\n", what);
    return good;
}

/// Short texts like "1" need no memory at all today. So from the outside nobody would notice if one was left
/// behind.
static bool texts(void) {
    void *room = NULL;
    Question onlySize = {0}, tooSmall = {.room = &room, .roomSize = 4};
    Question enough = {.room = &room, .roomSize = sizeof room};
    const CFStringRef text = CFStringCreateWithFormat(NULL, NULL, CFSTR("A text that needs memory: %d"), 1);
    bool good = CFGetRetainCount(text) == 1;
    good &= giveThing(&onlySize, CFRetain(text)) == noErr && CFGetRetainCount(text) == 1;
    good &= giveThing(&tooSmall, CFRetain(text)) == kAudioHardwareBadPropertySizeError;
    good &= CFGetRetainCount(text) == 1;
    good &= giveThing(&enough, CFRetain(text)) == noErr && CFGetRetainCount(text) == 2;
    good &= room == (const void *)text && giveThing(&enough, NULL) == kAudioHardwareUnspecifiedError;
    if (!expect(good, "a text is left behind, or gone too early")) return false;
    printf("ok: texts belong to whoever asks, and otherwise none is left behind\n");
    return true;
}

/// A frame counts only for its number, and only in the channels it has. Nobody touches anything beside it.
static bool ring(void) {
    static Slot slots[RING];
    Float32 in[CHANNELS], out[CHANNELS + 1];
    for (UInt32 c = 0; c < CHANNELS; c++) in[c] = 1 + (Float32)c / 64;
    // The largest number there can be, too: together with the channels it must fit into the mark.
    const SInt64 frames[] = {0, 1000, RING, 9007199254740991};
    int wrong = 0;
    for (UInt32 i = 0; i < 4 * CHANNELS * CHANNELS; i++) {
        const UInt32 f = i / CHANNELS / CHANNELS, w = i / CHANNELS % CHANNELS + 1, r = i % CHANNELS + 1;
        put(slots, frames[f], 1, w, in);
        for (int other = 0; other < 2; other++) {
            for (UInt32 c = 0; c <= CHANNELS; c++) out[c] = 9;
            get(slots, frames[f] + (other ? RING : 0), 1, r, out);
            for (UInt32 c = 0; c <= CHANNELS; c++) wrong += out[c] != (!other && c < r && c < w ? in[c] : 9);
        }
    }
    if (!expect(wrong == 0, "a frame counts under a wrong number, or in too many channels")) return false;

    // If somebody is writing into this slot, nobody waits: a reader gets nothing, a writer leaves it out.
    Slot *slot = &slots[1000];
    atomic_store(&slot->mark, BUSY);
    for (UInt32 c = 0; c < CHANNELS; c++) out[c] = 9, atomic_store(&slot->sound[c], 5);
    put(slots, 1000, 1, CHANNELS, in);
    empty(slots);
    get(slots, 1000, 1, CHANNELS, out);
    for (UInt32 c = 0; c < CHANNELS; c++) wrong += out[c] != 9 || atomic_load(&slot->sound[c]) != 5;
    wrong += atomic_load(&slot->mark) != BUSY;
    // An empty or a busy slot never looks like a frame with sound, not even like the very first one.
    for (int busy = 0; busy < 2; busy++) {
        atomic_store(&slots[0].mark, busy ? BUSY : EMPTY);
        get(slots, 0, 1, CHANNELS, out);
        for (UInt32 c = 0; c < CHANNELS; c++) wrong += out[c] != 9;
    }
    if (!expect(wrong == 0, "two write into the same slot at once")) return false;
    printf("ok: a frame counts only under its number and in its channels, from 1 to 64 of them\n");
    return true;
}

/// The state is one single value. Every field comes out of it as it went in, even at its largest.
static bool packed(void) {
    const State full = {true, true, .life = 0xFFFF, .channels = CHANNELS, .safe = CHANNELS};
    int wrong = 0;
    for (int field = 0; field <= 5; field++) {
        State state = field == 5 ? full : (State){0};
        if (field == 0) state.exists = true;
        if (field == 1) state.ready = true;
        if (field == 2) state.life = full.life;
        if (field == 3) state.channels = full.channels;
        if (field == 4) state.safe = full.safe;
        setState(CARD, state);
        const State back = stateOf(CARD);
        wrong += back.exists != state.exists || back.ready != state.ready || back.life != state.life
            || back.channels != state.channels || back.safe != state.safe;
    }
    // After 65535 times the life begins again, but never with zero: then object 1 would be the plug-in and a
    // stream.
    gWish.channels = 2;
    setState(CARD, (State){.life = 0xFFFF});
    appear(CARD);
    wrong += stateOf(CARD).life != 1 || !stateOf(CARD).exists;
    setState(CARD, (State){0});
    gWish = (Config){0};
    if (!expect(wrong == 0, "the state does not come out as it went in")) return false;
    printf("ok: the state fits into one value\n");
    return true;
}

static CFTypeRef gStored;
static OSStatus gReadStatus;
static OSStatus copyFromStorage(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef *value) {
    (void)host;
    if (!CFEqual(key, CFSTR("config"))) return kAudioHardwareUnspecifiedError;
    if (gStored) *value = CFRetain(gStored);
    return gReadStatus;
}

#define T10 "1234567890"
#define NAME(text) "<key>name</key><string>" text "</string>"
#define COUNT(number) "<key>channels</key><integer>" #number "</integer>"
#define DICT(inside) "<dict>" inside "</dict>"

/// Everything from storage is checked like foreign input. Only a dictionary that is right as a whole counts.
static bool storage(void) {
    const AudioServerPlugInHostInterface host = {.CopyFromStorage = copyFromStorage};
    #define FIRST "Tonewire 2"
    const struct { const char *what, *xml, *wanted; } cases[] = {
        {"nothing at all", NULL, FIRST},
        {"both", DICT(NAME("Stage") COUNT(16)), "Stage 16"},
        {"64 channels", DICT(NAME("Stage") COUNT(64)), "Stage 64"},
        {"one channel", DICT(NAME("S") COUNT(1)), "S 1"},
        {"only the name", DICT(NAME("Stage")), "Stage 2"},
        {"only the channels", DICT(COUNT(33)), "Tonewire 33"},
        {"an empty dictionary", "<dict/>", FIRST},
        {"something unknown", DICT(NAME("Stage") COUNT(4) "<key>color</key><string>red</string>"), "Stage 4"},
        {"the longest name", DICT(NAME(T10 T10 T10 T10 T10 T10 "1234")), T10 T10 T10 T10 T10 T10 "1234 2"},
        {"a whole number written as a real one", DICT("<key>channels</key><real>8</real>"), "Tonewire 8"},
        // If anything is wrong, nothing of it counts.
        {"an array", "<array><string>name</string></array>", FIRST},
        {"a text", "<string>name</string>", FIRST},
        {"bytes", "<data>AAAA</data>", FIRST},
        {"no channels", DICT(NAME("Stage") COUNT(0)), FIRST},
        {"65 channels", DICT(NAME("Stage") COUNT(65)), FIRST},
        {"minus one channel", DICT(NAME("Stage") COUNT(-1)), FIRST},
        {"a number that would be 5 if it was cut off", DICT(NAME("Stage") COUNT(4294967301)), FIRST},
        {"half a channel", DICT(NAME("Stage") "<key>channels</key><real>2.5</real>"), FIRST},
        {"channels as a text", DICT(NAME("Stage") "<key>channels</key><string>8</string>"), FIRST},
        {"channels as a boolean", DICT(NAME("Stage") "<key>channels</key><true/>"), FIRST},
        {"an empty name", DICT(NAME("") COUNT(8)), FIRST},
        {"a name with 65 characters", DICT(NAME(T10 T10 T10 T10 T10 T10 "12345") COUNT(8)), FIRST},
        {"the name as a number", DICT("<key>name</key><integer>8</integer>" COUNT(8)), FIRST},
    };
    enum { CASES = sizeof cases / sizeof cases[0] };
    int wrong = 0;
    // And one more: the host cannot read.
    for (int i = 0; i <= CASES; i++) {
        const char *what = i < CASES ? cases[i].what : "an error while reading";
        const char *xml = i < CASES ? cases[i].xml : NULL, *wanted = i < CASES ? cases[i].wanted : FIRST;
        gReadStatus = i == CASES ? kAudioHardwareUnspecifiedError : noErr;
        gStored = NULL;
        if (xml) {
            const CFDataRef bytes = CFDataCreate(NULL, (const UInt8 *)xml, (CFIndex)strlen(xml));
            gStored = CFPropertyListCreateWithData(NULL, bytes, kCFPropertyListImmutable, NULL, NULL);
            CFRelease(bytes);
            if (!expect(gStored != NULL, what)) return false;
        }
        for (UInt32 d = 0; d < DEVICES; d++) setState(d, (State){0});
        load(&host);

        char is[200];
        const UInt32 channels = gWish.channels;
        const CFStringRef line = CFStringCreateWithFormat(NULL, NULL, CFSTR("%@ %u"), gWish.name, channels);
        CFStringGetCString(line, is, sizeof is, kCFStringEncodingUTF8);
        CFRelease(line);
        bool good = strcmp(is, wanted) == 0 && gNews == 0 && gTold == channels;
        for (UInt32 d = 0; d < DEVICES; d++) {
            const State state = stateOf(d);
            good &= state.exists && !state.ready && state.channels == channels && state.safe == channels;
        }
        good &= !gStored || CFGetTypeID(gStored) == CFStringGetTypeID() || CFGetRetainCount(gStored) == 1;
        if (!good) printf("FAILED in inside.c: storage with %s gives %s, not %s\n", what, is, wanted);
        wrong += !good;
        release(gWish.name), release(gStored);
        gWish = (Config){0};
    }
    if (wrong) return false;
    printf("ok: storage: %d cases from good to broken, and nothing broken counts\n", CASES + 1);
    return true;
}

static int gMissed;
static void compare(UInt64 elapsed, mach_timebase_info_data_t timebase, UInt64 number, UInt64 ticks) {
    UInt64 n, t;
    lastPoint(elapsed, timebase, &n, &t);
    if ((n == number && t == ticks) || gMissed++ >= 5) return;
    printf("FAILED in inside.c: %u/%u, after %llu ticks: point %llu at %llu, not %llu at %llu\n",
           timebase.numer, timebase.denom, elapsed, n, t, number, ticks);
}

/// The driver calculates every point of the clock from scratch, with 128 bits. Here a second calculation that
/// works very differently counts along: it goes from point to point and always carries the rest. Both must
/// agree to the tick. And samples up to ten years.
static bool clocks(void) {
    // Apple silicon, Intel, and a crooked one that never comes out even.
    const mach_timebase_info_data_t timebases[] = {{125, 3}, {1, 1}, {1000000007, 33333}};
    UInt64 points = 0;
    for (int m = 0; m < 3; m++) {
        const UInt64 above = (UInt64)PERIOD * 1000000000 * timebases[m].denom;
        const UInt64 below = (UInt64)RATE * timebases[m].numer;
        const UInt64 days30 = 30ull * 86400 * RATE / PERIOD, years10 = 3650ull * 86400 * RATE / PERIOD;
        UInt64 ticks = 0, rest = 0;
        for (UInt64 n = 0; n <= days30; n++) {
            compare(ticks, timebases[m], n, ticks);
            const UInt64 before = ticks;
            ticks += above / below;
            rest += above % below;
            if (rest >= below) rest -= below, ticks++;
            // One tick before the next point the old one still counts.
            compare(ticks - 1, timebases[m], n, before);
            points++;
        }
        for (UInt64 n = 1; n < years10; n = n * 3 + 1) {
            const UInt64 t = (UInt64)((unsigned __int128)n * above / below);
            compare(t, timebases[m], n, t);
        }
    }
    if (gMissed) return false;
    printf("ok: the clock over 30 days, %llu points with three counters, each right to the tick\n", points);
    return true;
}

int main(int count, char **words) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    const bool isShort = count > 1 && strcmp(words[1], "short") == 0;
    return texts() && ring() && packed() && storage() && (isShort || clocks()) ? 0 : 1;
}

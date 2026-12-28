// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// Checks from the inside what the finished bundle cannot show: the clock over 30 days, that no text is left
// behind, and all the nonsense that could be in storage. The finished bundle only reads that once, at its
// start.
//
//   inside [short]      "short" leaves out the 30 days, so that it is quick with a sanitizer too
#include <MacTypes.h>
#include <stdatomic.h>

/// The clock runs in artificial time here. `gHurry`: it goes on by up to so many ticks whenever somebody
/// looks.
static _Atomic UInt64 gTime;
static _Thread_local UInt64 gHurry, gRandom = 0x9E3779B97F4A7C15;
static UInt64 randomNumber(void) {
    gRandom ^= gRandom << 13; gRandom ^= gRandom >> 7; gRandom ^= gRandom << 17;
    return gRandom;
}
/// Once, while somebody is looking at the time, somebody else can do something.
static void (*gMeanwhile)(void);
static UInt64 artificialTicks(void) {
    const UInt64 time = atomic_fetch_add(&gTime, gHurry ? randomNumber() % gHurry : 0);
    void (*const meanwhile)(void) = gMeanwhile;
    if (meanwhile) gMeanwhile = NULL, meanwhile();
    return time;
}
#define TICKS_NOW artificialTicks
#include "../TonewireDriver.c"
#include <pthread.h>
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

// MARK: - The clock that somebody leads

static const mach_timebase_info_data_t APPLE = {125, 3}, INTEL = {1, 1};
enum { BEGINNING = 12345 };

/// Like after a start of the Mac.
static void newClock(mach_timebase_info_data_t timebase) {
    gTimebase = timebase;
    gPeriod = periodOf(timebase);
    gBeginning = BEGINNING;
    atomic_store(&gTime, BEGINNING), atomic_store(&gClock, 0);
    gExact.count = 0, gLedUntil = 0, gLedAt = 0;
}
/// So many ticks after the beginning.
static Moment pointAt(UInt64 ticks) { atomic_store(&gTime, BEGINNING + ticks); return pointNow(); }

/// Nobody leads, or somebody leads at exactly the speed of the Mac: then every point comes to the tick when
/// it always has. First each of them for a day, then samples up to ten years.
static bool withoutLeader(void) {
    const mach_timebase_info_data_t timebases[] = {APPLE, INTEL};
    int wrong = 0;
    UInt64 points = 0;
    for (int m = 0; m < 4; m++) {
        newClock(timebases[m % 2]);
        const UInt64 above = (UInt64)PERIOD * 1000000000 * gTimebase.denom;
        const UInt64 below = (UInt64)RATE * gTimebase.numer;
        const UInt64 day = 86400ull * RATE / PERIOD, years = 3650 * day;
        for (UInt64 n = 0; n < years; n = n < day ? n + 1 : n + n / 1000, points++) {
            const UInt64 ticks = (UInt64)((Fine)n * above / below);
            const UInt64 next = (UInt64)((Fine)(n + 1) * above / below);
            // Exactly at its time it is there, and it stays until one tick before the next one.
            const Moment first = pointAt(ticks);
            if (m > 1 && n % 7 == 3) lead(0);
            const Moment last = pointAt(next - 1);
            wrong += first.number != n || first.ticks != ticks || last.number != n || last.ticks != ticks;
        }
    }
    if (!expect(wrong == 0, "without a leader the clock is not the one of the Mac")) return false;
    printf("ok: without a leader, and led at 0, it is the clock of the Mac: %llu points\n", points);
    return true;
}

/// Enough wishes that the number of the plan begins again. A leader that wishes anything at any time, also
/// nothing for a long time. The time line has no gap and no jump, the speed changes gently, and every point
/// comes when a second calculation expects it.
static bool withLeader(void) {
    int wrong = 0, wishes = 0;
    UInt64 points = 0;
    Float64 worst = 0;
    for (int m = 0; m < 2; m++) {
        newClock(m ? INTEL : APPLE);
        const Float64 period = (Float64)gPeriod / 0x1p64;
        Float64 speed = 0, wish = 0, late = 0, before = 0;
        SInt64 left = 0;   // so many points the wish still counts
        Moment last = pointAt(0);
        for (int n = 0; n < 300000; n++, points++) {
            // Sometimes several in one period. Only the last one counts, and from the next point on.
            const int now = randomNumber() % 40 == 0 ? 3 : randomNumber() % 4 == 0;
            bool isWished = false;
            for (int i = 0; i < now && n % 3000 >= 200; i++, wishes++) {
                const Float64 any = (Float64)(randomNumber() % 1000001) / 1000 - 500;
                const Float64 often[] = {500, -500, 0, wish, any, any};
                wish = often[randomNumber() % 6];
                atomic_store(&gTime, BEGINNING + last.ticks + randomNumber() % (UInt64)(period * 0.9995));
                lead(wish);
                isWished = true;
            }
            // Only the way since the last point, and what that one was rounded down by. So nothing gets lost.
            const Float64 way = late + period / (1 + speed / 1e6);
            // Just before, nothing has changed. Then it is exactly one point further.
            const Moment old = pointAt(last.ticks + (UInt64)way - 2);
            const Moment next = pointAt(last.ticks + (UInt64)way + 2);
            wrong += old.number != last.number || old.ticks != last.ticks || next.number != last.number + 1;
            const Float64 is = (Float64)(next.ticks - last.ticks);
            late = way - is;
            worst = fmax(worst, fabs(late));
            // From one point to the next by STEP at most. Whole ticks can hide a little.
            const Float64 seen = (period / is - 1) * 1e6;
            wrong += fabs(seen - before) > STEP + 2.5 / period * 1e6 || fabs(seen) > LIMIT + 1 / period * 1e6;
            before = seen, last = next;
            left = isWished ? LED : left - 1;
            const Float64 aim = left > 0 ? wish : 0;
            speed += fmax(-STEP, fmin(STEP, aim - speed));
            os_unfair_lock_lock(&gLock);
            wrong += speedFrom(last.number) != speed || isLed() != (left > 0);
            os_unfair_lock_unlock(&gLock);
        }
    }
    if (!expect(wrong == 0 && worst < 1.1, "the led clock jumps, or it is not where it should be")) {
        printf("  %d wrong, off by %f ticks\n", wrong, worst);
        return false;
    }
    printf("ok: a leader with %d wishes: %llu points, no gap, never more than %d millionths at once, off by "
           "%.2f ticks at most\n", wishes, points, STEP, worst);
    return true;
}

/// Nobody has asked for the time for a whole day, because no program plays. The wish begins now, and not back
/// then.
static bool afterSilence(void) {
    int wrong = 0;
    for (int before = 0; before < 2; before++) {
        newClock(APPLE);
        const UInt64 period = (UInt64)(gPeriod >> 64), day = 86400ull * RATE / PERIOD;
        pointAt(0);
        if (before) lead(-300);
        atomic_store(&gTime, BEGINNING + day * period + period / 2);
        lead(60);
        const UInt64 now = atomic_load(&gClock) & NAMED;
        // An early wish has moved everything by less than one period.
        wrong += now > day + 1 || now + 1 < day || !isLed() || speedFrom(now) != 0;
        wrong += speedFrom(now + 1) != 10 || speedFrom(now + 6) != 60 || speedFrom(now + LED) != 60;
        wrong += speedFrom(now + LED + 1) != 50 || speedFrom(now + LED + 6) != 0;
    }
    if (!expect(wrong == 0, "after a long silence a wish does not begin now")) return false;
    printf("ok: a wish begins when it comes, also if nobody has asked for a day\n");
    return true;
}

/// While somebody makes a new plan, time goes on, and a program is told two more points. The new plan must
/// keep them.
static Moment gHeardThen;
static void askLater(void) { atomic_fetch_add(&gTime, 2 * (UInt64)(gPeriod >> 64)), gHeardThen = pointNow(); }
static bool inBetween(void) {
    newClock(INTEL);
    lead(500);
    int wrong = 0;
    for (int i = 0; i < 1000; i++) {
        const Moment now = pointAt((UInt64)((Float64)i * 12.4 * (Float64)(gPeriod >> 64)) + 100);
        gMeanwhile = askLater;
        lead(i % 2 ? 500 : -500);
        const Moment same = pointNow(), next = pointAt(same.ticks + 2 * (UInt64)(gPeriod >> 64) - 1);
        wrong += gHeardThen.number < now.number + 1;
        wrong += same.number != gHeardThen.number || same.ticks != gHeardThen.ticks;
        wrong += next.number != same.number + 1 && next.number != same.number + 2;
    }
    if (!expect(wrong == 0, "a new plan changes a point that somebody has just been told")) return false;
    printf("ok: a new plan keeps the points that are told while it is made\n");
    return true;
}

/// The way the app does it: once a second it looks how far the card is away from the other clock, and wishes
/// a speed that makes up for it. Printed is how close the card stays. The other clock begins 90 millionths
/// off and drifts.
static bool following(void) {
    newClock(APPLE);
    const Float64 second = 24e6;
    Float64 other = 0, integral = 0, worst = 0, start = 0;
    for (int s = 0; s < 4 * 3600; s++) {
        const Float64 speed = 90 + 5 * sin(s / 600.0);
        const Moment point = pointAt((UInt64)((s + 0.37) * second));
        // Frames of the other clock at the time of the point, with one microsecond of noise.
        const Float64 at = (Float64)point.ticks / second - s;
        const Float64 noise = (Float64)(randomNumber() % 2001) / 1000 - 1;
        const Float64 frames = other + at * RATE * (1 + speed / 1e6);
        if (s == 0) start = frames - (Float64)(point.number * PERIOD);
        const Float64 behind = (frames - start - (Float64)(point.number * PERIOD)) / RATE * 1e6 + noise;
        integral += behind * 0.0025;
        lead(fmax(-LIMIT, fmin(LIMIT, integral + behind * 0.1)));
        if (s > 300) worst = fmax(worst, fabs(behind));
        other += RATE * (1 + speed / 1e6);
    }
    if (!expect(worst < 20, "the card does not stay with the other clock")) return false;
    printf("ok: following another clock for four hours: at most %.1f µs away from it\n", worst);
    return true;
}

enum { SEEN = 1 << 16 };
static _Atomic UInt64 gSeen[SEEN];
static _Atomic bool gIsOver;
static _Atomic int gWrong;
/// Many ask at once, and somebody leads meanwhile. Every point has one single time, whoever hears it, and
/// nobody ever gets an earlier one than before.
static void *asker(void *which) {
    gRandom += (UInt64)(uintptr_t)which * 7919;
    gHurry = (UInt64)(gPeriod >> 64) / (1 + randomNumber() % 6);
    Moment last = {0, 0};
    while (!atomic_load(&gIsOver)) {
        const Moment point = pointNow();
        if (point.number >= SEEN) { atomic_store(&gIsOver, true); break; }
        UInt64 known = 0;
        const bool isNew = atomic_compare_exchange_strong(&gSeen[point.number], &known, point.ticks + 1);
        if (!isNew && known != point.ticks + 1) atomic_fetch_add(&gWrong, 1);
        if (point.number < last.number || point.ticks < last.ticks) atomic_fetch_add(&gWrong, 1);
        last = point;
    }
    return NULL;
}
static void *leader(void *nothing) {
    (void)nothing;
    gHurry = (UInt64)(gPeriod >> 64) / 3;
    while (!atomic_load(&gIsOver)) {
        os_unfair_lock_lock(&gLock);
        lead((Float64)(randomNumber() % 1001) - 500);
        os_unfair_lock_unlock(&gLock);
        for (UInt64 i = randomNumber() % 300; i > 0; i--) atomic_thread_fence(memory_order_seq_cst);
    }
    return NULL;
}
static bool everybodyAtOnce(void) {
    enum { THREADS = 5 };
    UInt64 plans = 0;
    for (int round = 0; round < 20; round++) {
        newClock(APPLE);
        atomic_store(&gIsOver, false);
        for (int i = 0; i < SEEN; i++) atomic_store(&gSeen[i], 0);
        pthread_t threads[THREADS];
        pthread_create(&threads[0], NULL, leader, NULL);
        for (uintptr_t i = 1; i < THREADS; i++) pthread_create(&threads[i], NULL, asker, (void *)i);
        for (int i = 0; i < THREADS; i++) pthread_join(threads[i], NULL);
        plans += atomic_load(&gClock) >> PLAN_SHIFT;
        // Whatever was heard is one line: each point after the one before, by one period and at most LIMIT.
        const Float64 period = (Float64)gPeriod / 0x1p64;
        for (UInt64 i = 1, before = 0; i < SEEN; i++) {
            const UInt64 ticks = atomic_load(&gSeen[i]);
            if (!ticks) continue;
            const Float64 passed = (Float64)(ticks - atomic_load(&gSeen[before])), n = (Float64)(i - before);
            if (before && fabs(passed - n * period) > n * period * 501e-6 + 2) atomic_fetch_add(&gWrong, 1);
            before = i;
        }
    }
    if (!expect(atomic_load(&gWrong) == 0, "a point has two times, or the clock goes back")) return false;
    if (!expect(plans > 1000, "the leader hardly ever got its turn, so this says nothing")) return false;
    printf("ok: four ask while a fifth leads: %llu plans in %d points, and each point has one time only\n",
           plans, 20 * SEEN);
    return true;
}

int main(int count, char **words) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    const bool isShort = count > 1 && strcmp(words[1], "short") == 0;
    const bool isGood = texts() && ring() && packed() && storage() && (isShort || clocks())
        && withoutLeader() && withLeader() && afterSilence() && inBetween() && following()
        && everybodyAtOnce();
    return isGood ? 0 : 1;
}

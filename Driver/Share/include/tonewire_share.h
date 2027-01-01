// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// The memory that the sound card shares with our app. The card writes what programs play on it, and the app
// reads it there. So the app needs no input of the card, and macOS does not call that a microphone.
//
// This is the only place that says what lies where. The driver and the app are both built with it, but they
// are not always installed together. So whoever changes anything about the layout also changes `TW_LAYOUT`. Then
// an app that does not know it takes the way through the inputs.
//
//  - Only the card writes. The app cannot: it gets the memory for reading only.
//  - Neither waits for the other. If one of them stops in the middle of anything, the other one goes on.
//  - Nothing in here is a pointer, and no atomic value has a lock. So it works between two processes.
#ifndef TONEWIRE_SHARE_H
#define TONEWIRE_SHARE_H

#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/// The compiler checks the real-time path of the driver, and with it what is used from here.
#ifdef CA_REALTIME_API
#define TW_REALTIME CA_REALTIME_API
#else
#define TW_REALTIME
#endif

enum { TW_LAYOUT = 1 };
#define TW_MAGIC 0x746F6E6577697265ULL   // "tonewire"

/// The same numbers as in the driver, which checks that.
enum { TW_CHANNELS = 64, TW_RING = 32768, TW_PERIOD = 16384, TW_PLANNED = 96 };
/// Before the ring there is a whole page, on every Mac.
enum { TW_HEAD = 16384 };

/// One frame in a ring. The mark says which one it is, and how many channels it has. A reader only takes
/// exactly the frame it is looking for. So after a gap, after the end of a program or after a round in the
/// ring there is always silence, and never old sound.
///
/// Every slot has room for all 64 channels, no matter how many there are now. So there is no wrong place in
/// the ring.
typedef struct { _Atomic uint64_t mark; _Atomic float sound[TW_CHANNELS]; } TWSlot;
enum { TW_MARK_CHANNELS = 0x7F, TW_EMPTY = 0, TW_BUSY = 0x80 };   // the last two have no channels
_Static_assert(TW_CHANNELS <= TW_MARK_CHANNELS, "The number of channels does not fit into the mark");

typedef struct {
    // Written once, before anybody knows that there is this memory.
    uint64_t magic;
    uint32_t layout, size;
    /// Of the ticks. Both sides must count them in the same way: a program that is translated for another
    /// processor does not.
    uint32_t numer, denom;
    /// The beginning of the clock in ticks, and the time between two points at the speed of the Mac, with 64
    /// binary places.
    uint64_t beginning, period, periodRest;

    /// The time of the last sign of life, in ticks. It comes four times per second, whether anybody plays or
    /// not. If it stays away, the driver has gone, and nothing will ever come again.
    _Atomic uint64_t beat;
    /// The card no longer writes here, because somebody else gets its sound.
    _Atomic uint32_t ended;
    /// So many frames have come in so far.
    _Atomic uint64_t written;

    /// Where the clock is: point `first + i` comes `ticks[i]` after the beginning, and after the last one all
    /// follow at the speed of the Mac. `turn` is odd while that is being written.
    _Atomic uint64_t turn, first, last, rest, ticks[TW_PLANNED];
} TWHead;

typedef struct {
    union { TWHead head; uint8_t whole[TW_HEAD]; };
    TWSlot ring[TW_RING];
} TWShare;
_Static_assert(sizeof(TWHead) <= TW_HEAD, "The head does not fit in front of the ring");
_Static_assert(offsetof(TWShare, ring) == TW_HEAD, "The ring does not begin where it should");
_Static_assert(sizeof(TWShare) == TW_HEAD + TW_RING * (8 + 4 * TW_CHANNELS), "There is a gap in the ring");

/// Takes frames out of a ring. Only writes what is there: everything else in the buffer must already be
/// silent. The result is how many frames were there.
static inline uint32_t twGet(const TWSlot *ring, int64_t frame, uint32_t frames, uint32_t channels,
                             float *to) TW_REALTIME {
    uint32_t found = 0;
    for (uint32_t i = 0; i < frames; i++, frame++, to += channels) {
        if (frame < 0) continue;
        const TWSlot *slot = &ring[frame % TW_RING];
        const uint64_t mark = atomic_load_explicit(&slot->mark, memory_order_acquire);
        if (mark >> 8 != (uint64_t)frame) continue;
        uint32_t count = mark & TW_MARK_CHANNELS;
        // Number 0 is also what an empty slot says.
        if (count == 0) continue;
        if (count > channels) count = channels;
        for (uint32_t c = 0; c < count; c++) {
            to[c] = atomic_load_explicit(&slot->sound[c], memory_order_relaxed);
        }
        // If somebody has written there in the meantime, this frame may be half old and half new.
        atomic_thread_fence(memory_order_acquire);
        if (atomic_load_explicit(&slot->mark, memory_order_relaxed) == mark) {
            found++;
            continue;
        }
        for (uint32_t c = 0; c < count; c++) to[c] = 0;
    }
    return found;
}

// MARK: - For the app

/// Opens the memory with this name, for reading only. 0: `memory` is there, until `twClose`. Otherwise the
/// number of the error. `TW_OTHER_LAYOUT`: the driver is another one than this app knows.
int twOpen(const char *name, const void **memory);
void twClose(const void *memory);
enum { TW_OTHER_LAYOUT = -1 };

/// Whether this memory is what it should be.
bool twFits(const void *memory, size_t size);

// All others may be called on a real-time thread. `memory` comes from `twOpen`.

/// Two points of the clock: this frame begins at this time of `mach_absolute_time`.
typedef struct { int64_t frame; uint64_t time; } TWPoint;

/// The last point before `now`, and the next one. Neither of them ever changes any more: a card that gets
/// faster or slower only does that later. `false`: the driver is just writing. Then ask again.
bool twClock(const void *memory, uint64_t now, TWPoint *last, TWPoint *next);

/// Fills `to` with so many frames from this one on, one channel beside the other. What was not played is
/// silent. The result is how many frames were played.
uint32_t twRead(const void *memory, int64_t frame, uint32_t frames, uint32_t channels, float *to);

/// The card has shown a sign of life since this time, and still writes here.
bool twIsAlive(const void *memory, uint64_t since);

/// How many frames programs have played into it so far.
uint64_t twWritten(const void *memory);

#endif

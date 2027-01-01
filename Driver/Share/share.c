// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// How the app reads the memory that the sound card shares with it. It never writes there, and it believes
// nothing that could make it read beside the memory.
#include "include/tonewire_share.h"
#include <errno.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

int twOpen(const char *name, const void **memory) {
    const int file = shm_open(name, O_RDONLY);
    if (file < 0) return errno;
    void *const found = mmap(NULL, sizeof(TWShare), PROT_READ, MAP_SHARED, file, 0);
    const int problem = found == MAP_FAILED ? errno : 0;
    // Nobody can find out its name from an open file then.
    close(file);
    if (problem) return problem;
    if (!twFits(found, sizeof(TWShare))) {
        munmap(found, sizeof(TWShare));
        return TW_OTHER_LAYOUT;
    }
    *memory = found;
    return 0;
}

void twClose(const void *memory) { munmap((void *)memory, sizeof(TWShare)); }

bool twFits(const void *memory, size_t size) {
    const TWHead *head = memory;
    if (!memory || size < sizeof(TWShare)) return false;
    mach_timebase_info_data_t timebase;
    if (mach_timebase_info(&timebase) != KERN_SUCCESS) return false;
    return head->magic == TW_MAGIC && head->layout == TW_LAYOUT && head->size == sizeof(TWShare)
        && head->numer == timebase.numer && head->denom == timebase.denom && head->period > 0;
}

/// Ticks since the beginning, with 64 binary places, as in the driver.
typedef unsigned __int128 Fine;

bool twClock(const void *memory, uint64_t now, TWPoint *last, TWPoint *next) {
    const TWHead *head = memory;
    const Fine period = (Fine)head->period << 64 | head->periodRest;
    const uint64_t elapsed = now > head->beginning ? now - head->beginning : 0;

    const uint64_t turn = atomic_load_explicit(&head->turn, memory_order_acquire);
    if (turn % 2 != 0) return false;
    const uint64_t first = atomic_load_explicit(&head->first, memory_order_relaxed);
    const uint64_t end = atomic_load_explicit(&head->last, memory_order_relaxed) % TW_PLANNED;
    uint64_t i = end, number, here, after;
    uint64_t ticks = atomic_load_explicit(&head->ticks[i], memory_order_relaxed);
    const Fine whole = (Fine)ticks << 64 | atomic_load_explicit(&head->rest, memory_order_relaxed);
    if (ticks <= elapsed) {
        const uint64_t more = (uint64_t)(((((Fine)elapsed + 1) << 64) - 1 - whole) / period);
        number = first + i + more;
        here = (uint64_t)((whole + more * period) >> 64);
        after = (uint64_t)((whole + (more + 1) * period) >> 64);
    } else {
        after = ticks;
        while (i > 0 && ticks > elapsed) {
            after = ticks;
            ticks = atomic_load_explicit(&head->ticks[--i], memory_order_relaxed);
        }
        number = first + i;
        here = ticks;
        // There is only one point, and it is still to come.
        if (i == end) after = (uint64_t)((whole + period) >> 64);
    }
    // While somebody writes a new plan, this may be half old and half new.
    atomic_thread_fence(memory_order_acquire);
    if (atomic_load_explicit(&head->turn, memory_order_relaxed) != turn || after <= here) return false;
    *last = (TWPoint){(int64_t)(number * TW_PERIOD), head->beginning + here};
    *next = (TWPoint){(int64_t)((number + 1) * TW_PERIOD), head->beginning + after};
    return true;
}

uint32_t twRead(const void *memory, int64_t frame, uint32_t frames, uint32_t channels, float *to) {
    memset(to, 0, (size_t)frames * channels * sizeof *to);
    return twGet(((const TWShare *)memory)->ring, frame, frames, channels, to);
}

bool twIsAlive(const void *memory, uint64_t since) {
    const TWHead *head = memory;
    return atomic_load_explicit(&head->ended, memory_order_relaxed) == 0
        && atomic_load_explicit(&head->beat, memory_order_relaxed) >= since;
}

uint64_t twWritten(const void *memory) {
    return atomic_load_explicit(&((const TWHead *)memory)->written, memory_order_relaxed);
}

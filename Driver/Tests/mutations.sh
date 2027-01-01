#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 The Tonewire authors

# Checks the checks: puts one mistake after the other into a copy of the driver. Each of them must be noticed.
#
#   Driver/Tests/mutations.sh             about half an hour, so it is not part of test.sh
#   Driver/Tests/mutations.sh 11 20       only the mistakes 11 to 20
#
# TONEWIRE_BUILD: where to build (otherwise .build/driver)
setopt pipefail
B=${TONEWIRE_BUILD:-"$(dirname "$0")/../../.build/driver"}
K=${B:a}/mutations
cd "$(dirname "$0")/.." || exit 1
SOURCE=$PWD
export TONEWIRE_BUILD="$K/build"
MISSED=0 COUNT=0 NUMBER=0 FROM=${1:-1} TO=${2:-999}

mistake() {   # part of test.sh, file, what the mistake is, old text, new text
    local part=$1 file=$2 what=$3
    NUMBER=$(( NUMBER + 1 ))
    (( NUMBER >= FROM && NUMBER <= TO )) || return
    rm -rf "$K/Driver" && mkdir -p "$K" && cp -R "$SOURCE" "$K/Driver" || exit 1
    local change='$n = s/\Q$ENV{OLD}\E/$ENV{NEW}/g; print STDERR $n + 0'
    local found=$(OLD=$4 NEW=$5 perl -0pi -e "$change" "$K/Driver/$file" 2>&1)
    [ "$found" = 1 ] || { echo "The text for \"$what\" is there $found times, not once: $4"; exit 1; }
    COUNT=$(( COUNT + 1 ))
    if "$K/Driver/test.sh" $part > "$K/log" 2>&1; then
        echo "$NUMBER NOT NOTICED: $what"; MISSED=$(( MISSED + 1 ))
    else
        echo "$NUMBER noticed: $what"
        # If there is no message, the check itself has crashed. That is noticed too.
        local how=$(grep -m1 -oE 'FAILED in .*|error: .*|(WARNING|ERROR): [A-Za-z]+Sanitizer: .*' "$K/log")
        echo "       ${${how:-crashed}[1,130]}"
    fi
}
C=TonewireDriver.c
plain() { mistake plain $C "$@"; }
# What the app is built with too.
H=Share/include/tonewire_share.h
header() { mistake plain $H "$@"; }
reader() { mistake share Share/share.c "$@"; }
shared() { mistake share $C "$@"; }

# Properties
plain "The buffer is not checked for its size" 'if (question->roomSize < size) return' 'if (false) return'
plain "A list writes one item too many" 'count = question->roomSize / itemSize;' \
    'count = question->roomSize / itemSize + 1;'
plain "A text is left behind if only its size is asked" \
    'if (status != noErr || !question->room) CFRelease(thing);' ''
plain "There is one channel too many" 'channel > state.channels) return' \
    'channel > state.channels + 1) return'
plain "The back can be the output of the Mac" \
    'CanBeDefaultDevice: return giveNumber(question, device == CARD);' \
    'CanBeDefaultDevice: return giveNumber(question, 1);'
plain "The card cannot be the output of the Mac" \
    'CanBeDefaultDevice: return giveNumber(question, device == CARD);' \
    'CanBeDefaultDevice: return giveNumber(question, 0);'
plain "The alert sounds may go to the card" 'CanBeDefaultSystemDevice: return giveNumber(question, 0);' \
    'CanBeDefaultSystemDevice: return giveNumber(question, device == CARD);'
plain "The back is visible" 'IsHidden: return giveNumber(question, device == BACK);' \
    'IsHidden: return giveNumber(question, 0);'
plain "Foreign drivers count" 'return driver != (const void *)&gPointer;' 'return driver == (const void *)1;'
plain "With one channel, stereo means 1 and 2" 'state.channels > 1 ? 2 : 1' '2'
plain "A program may change the rate" 'new.rate == (Float64)RATE ? noErr' 'new.rate > 0 ? noErr'
mistake memory $C "The layout runs over its end" 'for (UInt32 i = 1; i < state.channels; i++) {' \
    'for (UInt32 i = 1; i <= state.channels; i++) {'

# 64 channels. The driver this one comes from only had 32.
header "The mark has only six bits for the channels" 'uint32_t count = mark & TW_MARK_CHANNELS;' \
    'uint32_t count = mark & 0x3F;'
header "The first frame with 64 channels looks busy" 'TW_BUSY = 0x80' 'TW_BUSY = 0x40'
plain "The state has only six bits for the channels" 'all >> 16 & 0xFF' 'all >> 16 & 0x3F'
plain "The state has only six bits for the safe ones" 'all >> 24 & 0xFF' 'all >> 24 & 0x3F'
header "A slot has room for 32 channels" 'sound[TW_CHANNELS]; } TWSlot;' 'sound[32]; } TWSlot;'
plain "33 channels are the limit" 'count > CHANNELS) return false;' 'count > 33) return false;'
plain "65 channels count" 'count > CHANNELS) return false;' 'count > CHANNELS + 1) return false;'

# Clock
plain "The clock rounds at every point" '*ticks = (UInt64)(*number * above / below);' \
    '*ticks = (UInt64)(*number * (UInt64)(above / below));'
plain "The clock is one tick late" '(((unsigned __int128)elapsed + 1) * below - 1) / above' \
    '((unsigned __int128)elapsed * below) / above'
plain "The back has another clock" '*time = gBeginning + point.ticks;' \
    '*time = gBeginning + point.ticks + device * 1000;'
plain "501 millionths count" 'fabs(speed) <= (Float64)LIMIT' 'fabs(speed) <= 501'
plain "NaN counts as a speed" '!(fabs(speed) <= (Float64)LIMIT)' 'fabs(speed) > (Float64)LIMIT'
plain "The clock takes a new speed at once" 'fmax(-STEP, fmin(STEP, aim - before))' '(aim - before)'
plain "A wish counts longer than it says" 'gLedUntil = named + 1 + LED;' 'gLedUntil = named + 3 + LED;'
plain "A wish changes a period that has begun" 'exact.times[1] = exactTimeOf(named + 1);' \
    'exact.times[1] = exact.times[0] + gPeriod;'
plain "Parts of a tick get lost between two plans" 'exact.times[1] = exactTimeOf(named + 1);' \
    'exact.times[1] = exactTimeOf(named + 1) >> 64 << 64;'
plain "Between two points there is a little too little" 'return ((above << 64) + below - 1) / below;' \
    'return (above << 64) / below;'
plain "A wish begins in the past if nobody has asked" 'named = pointNow().number;' \
    'named = atomic_load(&gClock) & NAMED;'
plain "A new plan changes a point that is named" 'if ((clock & NAMED) > named) named = clock & NAMED;' ''
plain "The points are not named" \
    '} else if (atomic_compare_exchange_strong(&gClock, &clock, new)) return point;' \
    '} else return new ? point : (Moment){0};'
plain "After 65535 wishes nobody leads" '(clock >> PLAN_SHIFT) % 0xFFFF + 1' '(clock >> PLAN_SHIFT) + 1'
plain "It names the wish, and not how fast it runs" 'now = speedFrom(point.number);' 'now = wished;'
plain "It is not told that somebody leads" 'if (!gIsLedTold || speed != gLedAt) gNews |= NEW_CLOCK;' ''
plain "Every repeated wish is told" 'if (!gIsLedTold || speed != gLedAt) gNews' 'if (true) gNews'
plain "It is not told that nobody leads any more" 'if (gIsLedTold && !isLed()) gIsLedTold' \
    'if (false && gIsLedTold && !isLed()) gIsLedTold'

# Rings and the real-time path
plain "Times before the beginning write beside the ring" '        if (frame < 0) continue;
        Slot *slot = &ring[frame % RING];
        if (atomic_exchange' '        Slot *slot = &ring[frame % RING];
        if (atomic_exchange'
plain "NaN comes through" 'fabsf(sound) <= 8 ? sound : 0' 'fabsf(sound) > 8 ? 0 : sound'
header "Old sound comes back a round later" 'if (mark >> 8 != (uint64_t)frame) continue;' ''
header "The reader does not notice that somebody writes" \
    'if (atomic_load_explicit(&slot->mark, memory_order_relaxed) == mark) {' 'if (true) {'
plain "The writer does not mark the slot as busy" \
    'if (atomic_exchange_explicit(&slot->mark, BUSY, memory_order_acquire) == BUSY) continue;' ''
plain "Two write into the same slot" \
    'if (atomic_exchange_explicit(&slot->mark, BUSY, memory_order_acquire) == BUSY) continue;' \
    'atomic_exchange_explicit(&slot->mark, BUSY, memory_order_acquire);'
plain "Emptying opens a busy slot" 'if (mark == BUSY) continue;' ''
plain "Emptying deletes half a frame" 'if (mark == BUSY) continue;' 'if (mark == BUSY) continue;
        for (UInt32 c = 0; c < CHANNELS; c++) atomic_store(&ring[i].sound[c], 0);'
header "A frame counts in channels it does not have" 'uint32_t count = mark & TW_MARK_CHANNELS;' \
    'uint32_t count = TW_CHANNELS;'
plain "In a gap the buffer stays as it was" \
    'if (in) memset(buffer, 0, (size_t)frames * state.safe * sizeof(Float32));' ''
plain "The input reads at the wrong time" 'in ? &cycle->mInputTime : &cycle->mOutputTime' \
    '&cycle->mOutputTime'
plain "The channels are shifted by one" 'clean(from[c])' 'clean(from[(c + 1) % channels])'
plain "A device hears itself" 'gRings[device == CARD ? BACK : CARD]' 'gRings[device]'
plain "A second program deletes the sound of the first one" \
    'if (atomic_load(&gRunning[device]) == 0) empty(' 'empty('
plain "At a start the rings stay as they were" 'if (atomic_load(&gRunning[device]) == 0) empty(' \
    'if (false) empty('
plain "Memory is allocated on the real-time path" \
    'if (!buffer || !cycle) return kAudioHardwareIllegalOperationError;' \
    'if (!buffer || !cycle) return kAudioHardwareIllegalOperationError; CFRelease(newNumber(1));'
plain "Somebody waits for the lock on the real-time path" '    SInt64 frame;
    const AudioTimeStamp' '    os_unfair_lock_lock(&gLock), os_unfair_lock_unlock(&gLock);
    SInt64 frame;
    const AudioTimeStamp'
mistake threads $C "Sound is written without protection" \
    'atomic_store_explicit(&slot->sound[c], clean(from[c]), memory_order_relaxed);' \
    '((Float32 *)slot->sound)[c] = clean(from[c]);'

# The card goes away and comes back
plain "The card stays when it gets a new name" 'if (!state.exists) return;   //' 'if (true) return;   //'
plain "The card does not come back" 'dispatch_after_f(then,' 'if (then == 0) dispatch_after_f(then,'
plain "A call to the old card reaches the new one" 'return state->exists && state->life == object >> 8;' \
    'return state->exists;'
plain "The new card gets the old number" 'stateOf(device).life % 0xFFFF + 1' '1'
plain "After 65535 names it is over" 'stateOf(device).life % 0xFFFF + 1' 'stateOf(device).life + 1'
plain "At the old card goes on what was last in the buffer" 'if (justGone && in && buffer) memset' \
    'if (false && justGone && in && buffer) memset'
plain "It is not told that the card is gone" '    gNews |= NEW_DEVICES;
    for' '    for'
plain "The programs at the old card stay in the list" 'if (gClients[i].taken) clientGoes(&gClients[i]);' \
    'if (false) clientGoes(&gClients[i]);'
plain "Too many stops count below zero" \
    'if (atomic_load(&gRunning[device]) == 0) status = kAudioHardwareNotRunningError;' \
    'if (false) status = kAudioHardwareNotRunningError;'

# Changing the channels
mistake memory $C "Old buffers count as new ones after a change" \
    'if (state.safe > state.channels) state.safe = state.channels;' 'state.safe = state.channels;'
plain "After a change it goes on without a start" '        state.ready = false;' ''
plain "After a change it stays silent forever" '    state.ready = true;' ''
plain "After a change only a new start helps" 'if (!state.ready) makeReady(device, state);' ''
plain "After a change a new start does not help" '    makeReady(device, state);
    if (device == CARD) clientRuns(client, true);' \
    '    if (state.ready || atomic_load(&gRunning[device]) == 1) makeReady(device, state);
    if (device == CARD) clientRuns(client, true);'
plain "The channels change at once, without asking" '        gWish.channels = wish.channels;' \
    '        gWish.channels = wish.channels;
        State now = stateOf(CARD);
        now.channels = now.safe = wish.channels, setState(CARD, now);'
plain "It only asks for the card" 'for (UInt32 d = 0; d < DEVICES; d++) askForChange(host, d);' \
    'askForChange(host, CARD);'
plain "It asks again although a request is open" \
    '(gAsked[device] == 0 || now - gAsked[device] > patience)' '(now > 0 && patience > 0)'
plain "After a refusal it never asks again" '    if (status != noErr) return status;
    gAsked[device] = 0;
    unlockAndSettle();' '    if (status != noErr) return status;
    unlockAndSettle();'
plain "The new number is named before it counts" '(wished ? gWish.channels' '(wished || true ? gWish.channels'
plain "A change is not told" 'if (now != gTold) gTold = now, gNews |= NEW_CONFIG;' 'gTold = now;'

# Name, dictionary and storage
plain "Nothing is stored" 'if (config) host->WriteToStorage(host, STORAGE_KEY, config);' ''
plain "The number from before is stored" 'copyConfig(true);' 'copyConfig(false);'
plain "Half a channel is rounded down" \
    'if (!CFNumberGetValue(channels, kCFNumberSInt64Type, &count)) return false;' \
    'CFNumberGetValue(channels, kCFNumberSInt64Type, &count);'
plain "A name that is too long counts" ' || length > NAME_LIMIT' ''
plain "Half of a broken dictionary counts" '    if (!parse(value, &wish)) {' \
    '    if (!parse(value, &wish) && !wish.name) {'
plain "The name still belongs to the app" 'CFStringCreateCopy(NULL, name)' 'CFRetain(name)'
plain "What is in storage counts unchecked" 'if (!parse(stored, &config)) {' \
    'if (!parse(stored, &config) && !config.name) {'
plain "What comes from storage is left behind" '    release(stored);' ''
plain "The same name makes the card go away" 'if (wish.name && !CFEqual(wish.name, gWish.name)) {' \
    'if (wish.name) {'
plain "The driver calls the host while it holds the lock" '    gAsked[device] = 0;
    if (!isFulfilled(device)) {' '    gAsked[device] = 0;
    settle(NULL);
    if (!isFulfilled(device)) {'

# Clients
plain "A process is listed twice" 'if (listed) continue;' 'if (!client->taken) continue;'
plain "The app itself is listed" 'if (info && device == CARD) clientComes(info);' \
    'if (info) clientComes(info);'
plain "Whoever goes stays in the list" '    *client = (Client){0};' '    client->bundle = NULL;'
plain "Every start is told, also the second one" \
    'if (standingOf(client->process) != before) gNews |= NEW_CLIENTS;' '(void)before, gNews |= NEW_CLIENTS;'
plain "Whoever goes is not told" 'if (standingOf(process) != before) gNews |= NEW_CLIENTS;' '(void)before;'
mistake memory $C "The bundle ID still belongs to the host" 'CFStringCreateCopy(NULL, info->mBundleID)' \
    'info->mBundleID'
mistake memory $C "Client 513 is written beside the list" 'for (UInt32 i = 0; i < CLIENTS; i++) {
        if (gClients[i].taken) continue;' 'for (UInt32 i = 0; i <= CLIENTS; i++) {
        if (gClients[i].taken) continue;'
plain "The host does not know the list of clients" ', {OWN_CLIENTS, PROPERTY_LIST, NONE},' ','

# Our own properties, at the driver itself and at the back
plain "The back does not have them" 'if (device == BACK && both) {' 'if (false) {'
plain "The card has them too" 'if (device == BACK && both) {' 'if (both) {'
plain "The back does not tell what is new" 'if (count > first) host->PropertiesChanged(host, back,' \
    'if (false) host->PropertiesChanged(host, back,'
plain "The back also tells about the devices" \
    'host->PropertiesChanged(host, back, count - first, &addresses[first]);' \
    'host->PropertiesChanged(host, back, count, addresses);'

# The memory for the app
shared "Nobody asks who wants the sound" '    const char *team = APP_TEAM;' '    if (process != 0) return NULL;
    const char *team = APP_TEAM;'
shared "Without a signature of its own, the card trusts somebody" \
    'if (!team[0]) return "the sound card has no certain signature";' 'if (!team[0]) return NULL;'
shared "Somebody else may bring back the key" 'gKey.process == process && mach' 'mach'
shared "A key counts for ever" ' && mach_absolute_time() < gKey.until' ''
shared "A key counts twice" '    memset(&gKey, 0, sizeof gKey);' ''
shared "Any key counts" ' && timingsafe_bcmp(gKey.text, text, sizeof text) == 0' ''
shared "The name goes to everybody" '!no && gShared.name[0] && gShared.process == process' 'gShared.name[0]'
shared "The name comes twice" '        gShared.name[0] = 0;
    } else' '    } else'
shared "The name counts for ever" '    shm_unlink(name);
    os_unfair' '    os_unfair'
shared "Everybody can write into the memory" 'O_EXCL, 0444)' 'O_EXCL, 0666)'
shared "The memory stays after the app has gone" 'if (gShared.memory == memory && !isOurs) changeShare' \
    'if (false && !isOurs) changeShare'
shared "There is no sign of life" '    if (gShared.memory) atomic_store_explicit(&gShared.memory->head.beat' \
    '    if (!memory) atomic_store_explicit(&gShared.memory->head.beat'
shared "The old memory does not know that it is over" '    atomic_store(&old->head.ended, 1);' ''
shared "The old memory is never given back" '        munmap(memory, sizeof(TWShare));
        return;' '        return;'
shared "The memory goes while somebody is writing into it" '    if (atomic_load(&gSharing) == 0) {' '    if (true) {'
shared "What goes into the back comes to the app" 'if (out && device == CARD) share(' 'if (out) share('
shared "Nothing comes to the app" 'if (out && device == CARD) share(' 'if (false) share('
shared "A new plan does not come to the app" '    shareClock(gShared.memory);
}' '}'
shared "The app does not see that the clock is being written" \
    'atomic_store_explicit(&head->turn, turn + 1, memory_order_relaxed);' ''
shared "Parts of a tick get lost on the way to the app" \
    'atomic_store_explicit(&head->rest, (UInt64)times[count - 1], memory_order_relaxed);' ''
reader "The app takes half a plan" 'memory_order_relaxed) != turn || after' 'memory_order_relaxed) == 1 || after'
reader "The app is one point behind" 'number = first + i + more;' 'number = first + i + more - 1;'
reader "Another layout counts" ' && head->layout == TW_LAYOUT' ''

# Bundle and package
mistake plain build.sh "The bundle names another version" 'CFBundleVersion $VERSION"' 'CFBundleVersion 99"'
mistake package package/component.plist "The driver follows a copy that was moved" \
    '<key>BundleIsRelocatable</key>
		<false/>' '<key>BundleIsRelocatable</key>
		<true/>'
mistake package package/component.plist "An older version cannot be installed" \
    '<key>BundleIsVersionChecked</key>
		<false/>' '<key>BundleIsVersionChecked</key>
		<true/>'
mistake package package/remove.sh "Removing deletes the whole folder" '/bin/rm -rf "$TARGET"' \
    '/bin/rm -rf "${TARGET:h}"'
mistake package package/remove.sh "The audio system does not restart after removing" 'restart_audio || {' \
    'true || {'
mistake package package/install.sh "The audio system does not restart after installing" 'restart_audio || {' \
    'true || {'
mistake package package/restart-audio.sh "It only asks politely" 'for signal in TERM KILL; do' \
    'for signal in TERM; do'

rm -rf "$K"
echo
[ $MISSED = 0 ] || { echo "FAILED: $MISSED of $COUNT mistakes are not noticed"; exit 1; }
echo "ok: all $COUNT mistakes are noticed"

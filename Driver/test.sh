#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 The Tonewire authors

# Checks the sound card "Tonewire" without installing it. It makes no sound, needs no password and opens no
# audio device.
#
#   Driver/test.sh                                    everything, three to five minutes
#   Driver/test.sh plain|memory|threads|package       only one part
#   Driver/test.sh share                              only the memory for the app, in less than a minute
#   Driver/test.sh measure                            how long a call takes, and how much memory it needs
#   Driver/test.sh asks <team> <app> <program>        whether a program would get the sound if our app were
#                                                     signed like this. It is only loaded, and never runs
#
#   plain     the bundle as it is installed. And from the inside: the clock over 30 days and with somebody who
#             leads it, and all nonsense that could be in storage
#   memory    with a sanitizer for memory and undefined behavior
#   threads   with a sanitizer for threads
#   package   the scripts for an installer, in a folder to throw away
#
# TONEWIRE_BUILD: where to build (otherwise .build/driver)
setopt pipefail no_bg_nice
B=${TONEWIRE_BUILD:-"$(dirname "$0")/../.build/driver"}
B=${B:a}
cd "$(dirname "$0")" || exit 1
unset TONEWIRE_KEY_MS TONEWIRE_TRUSTS_ITSELF
mkdir -p "$B/headers" || exit 1
fail() { echo "FAILED: $1"; exit 1; }
# Somebody may be working on this Mac, or playing. So all of this stands behind everything else.
renice -n 12 -p $$ > /dev/null

# All properties that Apple names, fresh from the headers of the SDK. So a new one is noticed too.
HEADERS="$(xcrun --sdk macosx --show-sdk-path)/System/Library/Frameworks/CoreAudio.framework/Headers"
LIST="$B/headers/properties.inc"
cat "$HEADERS"/{AudioHardwareBase,AudioServerPlugIn,AudioHardware,AudioHardwareDeprecated}.h \
    | grep -oE "^[[:space:]]+kAudio[A-Za-z]+(Property|Porperty)[A-Za-z]+[^=,]*=" \
    | grep -oE "kAudio[A-Za-z]+" \
    | grep -vE "(Scope|Element)(Global|Input|Output|PlayThrough|Main|Master|Wildcard)$|SelectorWildcard$" \
    | grep -v "^kAudioServerPlugInCustomPropertyDataType" | sort -u | sed 's/.*/X(&)/' > "$LIST"
[ "$(wc -l < "$LIST")" -gt 200 ] || fail "There are hardly any properties in the headers"

# A program with the imitated Core Audio does not link the real one. And if it did, it would not reach it from
# in here.
CAGE='(version 1)(allow default)(deny mach-lookup (global-name-regex #"^com\.apple\.audio\."))'

compile() {   # sanitizer or nothing, folder, name, sources and more
    local -a flags=(-std=c17 -Wall -Wextra -Werror -mmacosx-version-min=26.0 -framework CoreFoundation)
    [ -z "$1" ] && flags+=(-O2) || flags+=(-g -O1 "-fsanitize=$1" -fno-sanitize-recover=all)
    xcrun --sdk macosx clang $flags "${@:4}" -o "$2/$3" || fail "$3 does not compile"
}
check() {   # folder, sanitizer or nothing, gap in ms, random requests, what is in storage at the start
    export TONEWIRE_SANITIZE=$2 TONEWIRE_GAP_MS=$3
    # At the first mistake it ends, but without a crash report for the whole Mac.
    export ASAN_OPTIONS=abort_on_error=0 TSAN_OPTIONS=halt_on_error=1:abort_on_error=0
    ./build.sh "$1" || fail "Building the driver"
    compile "$2" "$1" driver Tests/driver.c -I "$B/headers"
    "$1/driver" "$1/Tonewire.driver" $4 $5 || fail "Tests/driver.c"
}
program() {   # folder, sanitizer or nothing
    compile "$2" "$1" program Tests/program.c Tests/StandIn/standin.c -I Tests/StandIn/include -fblocks
    otool -L "$1/program" | grep -E 'CoreAudio|AudioToolbox|AVF' && fail "It links the real Core Audio"
    sandbox-exec -p "$CAGE" "$1/program" "$1/Tonewire.driver" || fail "Tests/program.c"
}
share() {   # folder, sanitizer or nothing, "short", "measure" or nothing
    # A driver of its own, which trusts the program that loads it. So it does not lie where the others are.
    mkdir -p "$1/share" || exit 1
    TONEWIRE_SANITIZE=$2 TONEWIRE_KEY_MS=400 TONEWIRE_TRUSTS_ITSELF=1 ./build.sh "$1/share" \
        || fail "Building the driver"
    compile "$2" "$1/share" share Tests/share.c Share/share.c
    TONEWIRE_KEY_MS=400 "$1/share/share" "$1/share/Tonewire.driver" $3 || fail "Tests/share.c"
}
inside() {   # folder, sanitizer or nothing, "short" or nothing
    compile "$2" "$1" inside Tests/inside.c -framework Security -Wno-unused-function
    "$1/inside" $3 || fail "Tests/inside.c"
}

plain() {
    echo "-- The bundle as it is installed"
    mkdir -p "$B/plain" || exit 1
    inside "$B/plain" ""
    check "$B/plain" "" "" 1000000 empty
    program "$B/plain" ""
    share "$B/plain" ""
}
only_share() {
    mkdir -p "$B/plain" || exit 1
    inside "$B/plain" "" short
    share "$B/plain" "" short
}
memory() {
    echo "-- With a sanitizer for memory and undefined behavior"
    check "$B/memory" address,undefined 500 500000 good
    program "$B/memory" address,undefined
    share "$B/memory" address,undefined short
    inside "$B/memory" address,undefined short
}
threads() {
    # With a short gap many more names fit in, and the card comes and goes in the middle of everything.
    echo "-- With a sanitizer for threads"
    check "$B/threads" thread 2 100000 broken
    share "$B/threads" thread short
    inside "$B/threads" thread short
}
package() {
    echo "-- The parts of an installer"
    unset TONEWIRE_SANITIZE TONEWIRE_GAP_MS
    ./build.sh "$B/plain" || fail "Building the driver"
    Tests/package.sh "$B/plain" || fail "Tests/package.sh"
}
measure() {
    unset TONEWIRE_SANITIZE TONEWIRE_GAP_MS
    ./build.sh "$B/plain" || fail "Building the driver"
    compile "" "$B/plain" driver Tests/driver.c -I "$B/headers"
    "$B/plain/driver" "$B/plain/Tonewire.driver" measure || fail "Measuring"
    share "$B/plain" "" measure
}
asks() {
    mkdir -p "$B/plain" && compile "" "$B/plain" inside Tests/inside.c -framework Security -Wno-unused-function
    "$B/plain/inside" asks "$@"
}

case "$1" in
    plain|memory|threads|package|measure) $1 ;;
    asks) asks "${@:2}" ;;
    share) only_share ;;
    "") plain && memory && threads && package && echo "ok: all parts" ;;
    *) sed -n '5,21p' "$0"; exit 1 ;;
esac

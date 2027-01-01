#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 The Tonewire authors

# Checks what "swift test" cannot. Nothing is shown, no sound card is opened, nothing is installed or sent.
#
#   App/test.sh <folder>            all parts. It builds in the folder, and leaves the results there
#   App/test.sh <folder> card       the engine and the driver, with an imitated Core Audio between them
#   App/test.sh <folder> window     clicks through every page of the demo, in English and German, in a window
#                                   that is never on the screen. No page may be too high for a small one
#   App/test.sh <folder> programs   the demo as a program: who runs if it is started twice, and how it ends
#
# TONEWIRE_SCRATCH: see build.sh
setopt pipefail
[ -n "$1" ] && [[ "$2" == (|card|window|programs) ]] || { sed -n '5,15p' "$0"; exit 1; }
mkdir -p "$1" || exit 1
B=${1:A}
PART=$2
cd "${0:a:h}/.." || exit 1
fail() { echo "FAILED: $1"; exit 1; }

card() {
    local -a build=(--scratch-path "${TONEWIRE_SCRATCH:-$PWD/.build}/card" --product CardTest)
    Driver/build.sh "$B" || fail "The driver"
    # Another one that gives its sound to the test. It must never be installed.
    TONEWIRE_TRUSTS_ITSELF=1 Driver/build.sh "$B/trusting" || fail "The driver"
    nice -n 12 swift build -j 3 $build > "$B/card.log" 2>&1 || {
        grep -aE "error:" "$B/card.log" | sort -u | head
        fail "The test does not compile"
    }
    local program="$(swift build $build --show-bin-path 2> /dev/null)/CardTest"
    # Three locks, so that it never meets the real Core Audio. Nothing in the program may point to it, it runs
    # in a cage without any audio service, and it looks for itself before it does anything.
    local elsewhere='undefined.*\(from (CoreAudio|AudioToolbox|AudioUnit|AVFAudio)\)'
    local real=$(nm -m "$program" | grep -E "$elsewhere")
    [ -z "$real" ] || { echo "$real"; fail "This would call the real Core Audio"; }
    "$program" "$B/Tonewire.driver" shared > "$B/card.txt" 2>&1
    [ $? = 3 ] && grep -q "^REFUSED: com.apple.audio" "$B/card.txt" || fail "Without the cage it must refuse"
    echo "ok: without the cage it refuses to do anything"
    local cage='(version 1)(allow default)(deny mach-lookup (global-name-regex #"^com\.apple\.audio\."))'
    local way driver
    for way driver in shared "$B/trusting/Tonewire.driver" microphone "$B/Tonewire.driver" \
        chosen "$B/trusting/Tonewire.driver"; do
        echo "-- $way"
        sandbox-exec -p "$cage" perl -e 'alarm shift; exec @ARGV' 240 "$program" "$driver" $way \
            || fail "The engine and the driver do not fit together ($way)"
    done
}
[ -n "$PART" ] && [ "$PART" != card ] || card
[ "$PART" != card ] || exit 0

App/build.sh --demo "$B" || exit 1
APP="$B/Tonewire Demo.app/Contents/MacOS/Tonewire"

# Everything at the same time: each of them has its own window and its own folder.
window() {
    local l part name
    local -A parts=(first firstTime,manyChannels pages onlyListening,settings,adapter fewer fewerChannels
        mouse mouse details toggling,asking)
    local -A running
    for l in en de; do
        for name part in ${(kv)parts}; do
            TONEWIRE_CLICKS=$part nice -n 12 "$APP" --demo --clicks "$B/clicks-$l-$name" -AppleLanguages "($l)" \
                > "$B/clicks-$l-$name.txt" 2>&1 &
            running[clicks-$l-$name]="$!"
        done
        nice -n 12 "$APP" --demo --pictures "$B/pages-$l" -AppleLanguages "($l)" > "$B/pages-$l.txt" 2>&1 &
        running[pages-$l]="$!"
    done
    local -a bad
    for name in ${(ko)running}; do wait $running[$name] || bad+=($name); done
    for name in $bad; do
        if [[ $name = pages-* ]]; then sort -rn "$B/$name.txt" | head -5
        else grep -aE "^(FAILED|On the page)" "$B/$name.txt" | cut -c1-600; fi
    done
    [ ${#bad} = 0 ] || fail "The window: $bad"
    for l in en de; do
        # Nothing may be left out by mistake.
        [ "$(cat "$B"/clicks-$l-*.txt | grep -cx 'ok: every page')" = ${#parts} ] || fail "Clicking ($l) has not ended"
        echo "ok: clicked through every page ($l)"
        echo "ok: the highest page: $(sort -rn "$B/pages-$l.txt" | head -1) ($l)"
    done
}
[ "$PART" = programs ] || window
[ "$PART" != window ] || exit 0
W=$(mktemp -d) || exit 1
typeset -A PIDS
BAD=0
trap 'kill -9 ${(v)PIDS} 2> /dev/null; rm -rf "$W"' EXIT

begin() {   # name, arguments
    "$APP" --demo --hidden "$W/library" ${@:2} > "$W/$1.txt" 2>&1 &
    PIDS[$1]="$!"
}
runs() { kill -0 ${PIDS[$1]} 2> /dev/null; }
waits() {   # until the condition is true, at most 15 seconds
    local i
    for i in {1..300}; do eval "$1" && return 0; sleep 0.05; done
    return 1
}
said() { grep -qx "$2" "$W/$1.txt" 2> /dev/null; }
# How it ended. Not in a subshell: only this one knows its programs.
code() { wait ${PIDS[$1]}; [ $? = $2 ]; }
check() {   # description, condition
    if eval "$2"; then echo "ok      $1"; else echo "WRONG   $1"; BAD=$((BAD + 1)); fi
}

begin first
check "The first one runs and shows its window" 'waits "said first show" && said first begin && runs first'
begin second
check "Opened once more: the second one leaves" 'code second 0 && said second leave && ! said second begin'
check "and the first one shows its window again" \
    'waits "[ \$(grep -cx show $W/first.txt) = 2 ]" && runs first'
begin agent --agent
check "macOS starts one: the first one ends in good order" 'waits "said first end" && code first 0'
check "and only then the new one begins" 'waits "said agent begin" && runs agent && ! said agent end'
check "Never both at once" '[ "$W/first.txt" -ot "$W/agent.txt" ]'
begin third
check "Opened by hand: the one that macOS has started stays" \
    'code third 0 && waits "said agent show" && runs agent'
begin next --afterwards
sleep 1
check "Whoever comes afterwards waits" 'runs next && runs agent && ! said next begin && ! said agent end'
kill -TERM ${PIDS[agent]}
check "macOS ends it: it says goodbye, and does not count as a crash" 'code agent 0 && said agent end'
check "and the one that has waited goes on" 'waits "said next show" && runs next'
kill -9 ${PIDS[next]}
begin again --agent
check "After a crash the next one begins at once" 'waits "said again begin" && runs again'
check "It is set up, and has kept its setup" 'grep -q "\"name\" : \"Stage\"" "$W/library/setup.json"'
begin restarted --again
sleep 1
check "Restarted: the new one waits for the old one" 'runs again && ! said restarted begin'
kill -TERM ${PIDS[again]}; code again 0
check "and goes on without a window, because there was none" \
    'waits "said restarted begin" && sleep 1 && ! said restarted show && runs restarted'
PROCESSOR=$(sleep 5; ps -o time= -p ${PIDS[restarted]})
echo "        used so far, with a card that plays: $PROCESSOR"
kill -TERM ${PIDS[restarted]}; wait ${PIDS[restarted]}
[ $BAD = 0 ] && echo "All right" || echo "$BAD wrong"
exit $((BAD > 0))

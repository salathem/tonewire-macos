#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 The Tonewire authors
#
# Installs, starts, installs again and removes Tonewire, with the packages that people download.
#
#   App/Tests/installer.sh <Tonewire.pkg> <Remove….pkg> --this-computer-is-disposable
#
# Never on a Mac that somebody uses: it needs `sudo`, and all sound stops several times.
set -u
[ "${3:-}" = --this-computer-is-disposable ] || { sed -n '5,9p' "$0"; exit 2; }
package=$1 removal=$2 failed=0
app=/Applications/Tonewire.app
driver=/Library/Audio/Plug-Ins/HAL/Tonewire.driver
check() {
    if eval "$2" > /tmp/tonewire-check 2>&1; then echo "ok    $1"; else
        echo "WRONG $1"; tail -5 /tmp/tonewire-check; failed=1
    fi
}
# The audio system needs a moment after it has started again.
card() {
    for _ in {1..30}; do
        found=$(system_profiler SPAudioDataType 2> /dev/null | grep -c 'Tonewire:$')
        [ "$found" = "$1" ] && return 0
        sleep 1
    done
    system_profiler SPAudioDataType; return 1
}
# The audio system runs under this number until it starts again.
audio() { pgrep -x coreaudiod }

check "This Mac knows nothing of Tonewire yet" '[ ! -e $app ] && [ ! -e $driver ] && card 0'
check "macOS accepts the installer, and Apple has checked it" \
    'spctl --assess --type install -vv "$package" 2>&1 | grep -q "source=Notarized Developer ID"'
check "macOS accepts the way back" \
    'spctl --assess --type install -vv "$removal" 2>&1 | grep -q "source=Notarized Developer ID"'

before=$(audio)
check "It installs" 'sudo installer -pkg "$package" -target /'
check "The app and the sound card are there, signed" \
    'codesign --verify --deep --strict $app && codesign --verify --strict $driver'
check "macOS would open the app" 'spctl --assess --type execute $app'
check "The audio system has started again" '[ "$(audio)" != "$before" ]'
check "The sound card shows up" 'card 1'

open $app
sleep 8
check "The app runs" 'pgrep -f "$app/Contents/MacOS/Tonewire"'
check "It sends nothing before somebody has set it up" \
    '! lsof -nP -a -c Tonewire -iUDP 2> /dev/null | grep -E ":(319|320|5004)$"'
pkill -TERM -f "$app/Contents/MacOS/Tonewire"
sleep 2
check "It ends when it is asked to" '! pgrep -f "$app/Contents/MacOS/Tonewire"'

before=$(audio)
check "It installs once more over itself" 'sudo installer -pkg "$package" -target /'
check "The same sound card again: no sound has to stop" '[ "$(audio)" = "$before" ]'
check "The sound card is still there" 'card 1'

check "The way back works" 'sudo installer -pkg "$removal" -target /'
check "The sound card is gone" '[ ! -e $driver ] && card 0'
check "Nothing has crashed" \
    '! find ~/Library/Logs/DiagnosticReports /Library/Logs/DiagnosticReports \
        \( -iname "*tonewire*" -o -iname "coreaudiod*" -o -iname "*Core*Audio*Driver*" \) 2> /dev/null | grep .'
rm -rf $app
[ $failed = 0 ] && echo "All right"
exit $failed

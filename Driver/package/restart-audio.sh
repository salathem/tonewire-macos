# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 The Tonewire authors

# Restarts the audio system. Both scripts of the package read this file. They already are root and need no
# "sudo".
audio_number() { /usr/bin/pgrep -x coreaudiod; }
audio_end() { /usr/bin/killall "-$1" coreaudiod; }
ROUNDS=50

# macOS starts it again by itself as soon as it has ended. Since macOS 14.4 `launchctl kickstart -k` is
# refused for it. If it does not react to the polite request, it is ended.
restart_audio() {
    local old=$(audio_number) signal
    [ -n "$old" ] || return 0   # If it is not running, it reads everything at its next start anyway
    for signal in TERM KILL; do
        audio_end $signal
        repeat $ROUNDS; do
            [ "$(audio_number)" != "$old" ] && return 0
            sleep 0.1
        done
    done
    return 1
}

#!/bin/zsh -f
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 The Tonewire authors

# The "postinstall" of a package that removes the driver. It runs as root, deletes exactly one folder, the
# driver, and restarts the audio system. All sound on the Mac stops for a moment.
#
# The third word is the volume, as macOS names it to such a script. Without it nothing happens. By hand:
#   sudo ./remove.sh by hand /
[ -d "$3" ] || exit 1
TARGET="${3%/}/Library/Audio/Plug-Ins/HAL/Tonewire.driver"
[ -e "$TARGET" ] || [ -L "$TARGET" ] || exit 0   # Nothing there, so no sound has to stop either
/bin/rm -rf "$TARGET"
if [ -e "$TARGET" ] || [ -L "$TARGET" ]; then echo "Tonewire: the driver cannot be deleted"; exit 1; fi
source "${0:A:h}/restart-audio.sh"
restart_audio || { echo "Tonewire: the audio system does not restart"; exit 1; }
exit 0

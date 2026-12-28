#!/bin/zsh -f
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 The Tonewire authors

# The "postinstall" of a package that installs the driver. It runs as root, right after macOS has copied the
# driver to its place, and restarts the audio system so that it loads it. All sound on the Mac stops for a
# moment.
#
# If that does not work, the driver stays and the installer reports a failure. The Mac loads it at its next
# start. Whether all audio devices are back afterwards is for the app to see: the package does not know which
# were there.
source "${0:A:h}/restart-audio.sh"
restart_audio || { echo "Tonewire: the audio system does not restart"; exit 1; }
exit 0

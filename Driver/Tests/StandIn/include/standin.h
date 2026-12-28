// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// An imitated Core Audio, see standin.c.
#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>

/// Loads our driver from its bundle and plays the audio system for it. Call this before anything of Core
/// Audio. `false`: the bundle cannot be loaded.
bool standInStart(const char *bundle);

/// The audio system starts anew: all blocks are gone, and so are the devices. They come back a moment later.
/// The driver itself stays loaded, so its storage is not read again.
void standInRestart(void);

/// So many blocks somebody has registered and not yet removed.
UInt32 standInBlocks(void);
/// The first mistake in using Core Audio. NULL: none.
const char *standInMistake(void);

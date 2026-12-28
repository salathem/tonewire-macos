// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// The imitated Core Audio of the driver, and what our app needs beside that, see cardstandin.c.
#include "../../../../Driver/Tests/StandIn/include/standin.h"

/// So many frames a program wanted to get at once the last time that one said so. 0: nobody has.
UInt32 standInWantedFrames(void);

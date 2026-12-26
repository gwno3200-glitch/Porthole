// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 The Porthole authors. See LICENSE.
#pragma once
#include <stdint.h>

// Main thread only. The window owner's Windows IDs come from win32u.
int porthole_load_qos_begin(uint32_t pid, uint32_t tid, uint64_t *host_tid);
int porthole_load_qos_end(void);

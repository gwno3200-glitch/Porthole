// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 The Porthole authors. See LICENSE.
#pragma once
#include <stdint.h>

// Main thread only. The window owner's Windows IDs come from win32u.
struct porthole_load_thread_sample {
    uint64_t host_tid;
    double cpu_ms;
    int32_t run_state;
};
int porthole_load_qos_sample(uint32_t pid, uint32_t tid, struct porthole_load_thread_sample *sample);
int porthole_load_qos_begin(uint32_t pid, uint32_t tid, uint64_t host_tid);
int porthole_load_qos_end(void);
int porthole_frame_qos_begin(uint32_t pid, uint32_t tid, uint64_t host_tid, int warm);
int porthole_frame_qos_end(void);

// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 The Porthole authors. See LICENSE.
#include "LoadingQoS.h"
#include <errno.h>
#include <mach/mach.h>
#include <pthread.h>
#include <pthread/qos.h>

extern int ios_thread_registry_count(void);
extern uintptr_t ios_thread_registry_teb(int i);
extern thread_t ios_thread_registry_mach(int i);

static pthread_override_t load_override;

int porthole_load_qos_begin(uint32_t pid, uint32_t tid, uint64_t *host_tid)
{
    *host_tid = 0;
    if (load_override) return EBUSY;
    if (!pid || !tid) return EINVAL;

    const mach_port_t task = mach_task_self();
    int count = ios_thread_registry_count();
    for (int i = 0; i < count; ++i) {
        uintptr_t teb = ios_thread_registry_teb(i);
        if (!teb) continue;
        uint64_t client_id[2];
        vm_size_t read = 0;
        // Native 64-bit Wine TEB ClientId. An exited guest can unmap its TEB.
        if (vm_read_overwrite(task, teb + 0x40, sizeof(client_id),
                              (vm_address_t)client_id, &read) != KERN_SUCCESS ||
            read != sizeof(client_id) || client_id[0] != pid || client_id[1] != tid) continue;
        thread_t thread = ios_thread_registry_mach(i);
        if (!MACH_PORT_VALID(thread) ||
            mach_port_mod_refs(task, thread, MACH_PORT_RIGHT_SEND, 1) != KERN_SUCCESS) continue;

        int result = ESRCH;
        thread_identifier_info_data_t info;
        mach_msg_type_number_t size = THREAD_IDENTIFIER_INFO_COUNT;
        uint64_t native_tid = 0;
        pthread_t target = pthread_from_mach_thread_np(thread);
        if (target && target != pthread_self() &&
            ios_thread_registry_mach(i) == thread && ios_thread_registry_teb(i) == teb &&
            thread_info(thread, THREAD_IDENTIFIER_INFO, (thread_info_t)&info, &size) == KERN_SUCCESS &&
            pthread_threadid_np(target, &native_tid) == 0 && native_tid == info.thread_id) {
            errno = 0;
            // This is a scoped override on the live thread, including while it
            // is executing guest CPU work without entering a Wine wait.
            load_override = pthread_override_qos_class_start_np(target, QOS_CLASS_USER_INTERACTIVE, 0);
            result = load_override ? 0 : (errno ? errno : EIO);
            if (load_override) *host_tid = native_tid;
        }
        mach_port_deallocate(task, thread);
        if (result != ESRCH) return result;
    }
    return ESRCH;
}

int porthole_load_qos_end(void)
{
    if (!load_override) return 0;
    pthread_override_t override = load_override;
    load_override = NULL;
    return pthread_override_qos_class_end_np(override);
}

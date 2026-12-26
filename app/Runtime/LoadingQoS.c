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

static thread_t retain_load_thread(uint32_t pid, uint32_t tid)
{
    if (!pid || !tid) return MACH_PORT_NULL;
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
        if (ios_thread_registry_mach(i) == thread && ios_thread_registry_teb(i) == teb) return thread;
        mach_port_deallocate(task, thread);
    }
    return MACH_PORT_NULL;
}

static uint64_t load_thread_id(thread_t thread)
{
    thread_identifier_info_data_t info;
    mach_msg_type_number_t size = THREAD_IDENTIFIER_INFO_COUNT;
    return thread_info(thread, THREAD_IDENTIFIER_INFO, (thread_info_t)&info, &size) == KERN_SUCCESS ?
        info.thread_id : 0;
}

int porthole_load_qos_sample(uint32_t pid, uint32_t tid, struct porthole_load_thread_sample *sample)
{
    thread_t thread = retain_load_thread(pid, tid);
    if (!MACH_PORT_VALID(thread)) return ESRCH;
    thread_basic_info_data_t info;
    mach_msg_type_number_t size = THREAD_BASIC_INFO_COUNT;
    sample->host_tid = load_thread_id(thread);
    int result = ESRCH;
    if (sample->host_tid &&
        thread_info(thread, THREAD_BASIC_INFO, (thread_info_t)&info, &size) == KERN_SUCCESS) {
        sample->cpu_ms = ((double)info.user_time.seconds + info.system_time.seconds) * 1000 +
            (info.user_time.microseconds + info.system_time.microseconds) / 1000.0;
        sample->run_state = info.run_state;
        result = 0;
    }
    mach_port_deallocate(mach_task_self(), thread);
    return result;
}

int porthole_load_qos_begin(uint32_t pid, uint32_t tid, uint64_t host_tid)
{
    if (load_override) return EBUSY;
    if (!host_tid) return EINVAL;
    thread_t thread = retain_load_thread(pid, tid);
    if (!MACH_PORT_VALID(thread)) return ESRCH;
    int result = ESRCH;
    uint64_t native_tid = 0;
    pthread_t target = pthread_from_mach_thread_np(thread);
    if (target && target != pthread_self() && load_thread_id(thread) == host_tid &&
        pthread_threadid_np(target, &native_tid) == 0 && native_tid == host_tid) {
        errno = 0;
        // This also applies while the window thread is executing guest CPU work.
        load_override = pthread_override_qos_class_start_np(target, QOS_CLASS_USER_INTERACTIVE, 0);
        result = load_override ? 0 : (errno ? errno : EIO);
    }
    mach_port_deallocate(mach_task_self(), thread);
    return result;
}

int porthole_load_qos_end(void)
{
    if (!load_override) return 0;
    pthread_override_t override = load_override;
    load_override = NULL;
    return pthread_override_qos_class_end_np(override);
}

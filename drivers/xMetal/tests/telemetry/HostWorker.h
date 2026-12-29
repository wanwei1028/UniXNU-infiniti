// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "XnuMemoryFixture.h"
using thread_t = void *;
using integer_t = int;
using kern_return_t = int;
using thread_continue_t = void (*)(void *, int);
constexpr int KERN_SUCCESS = 0, THREAD_UNINT = 0, kMillisecondScale = 1000000;
inline void thread_set_thread_name(thread_t, const char *) { std::abort(); }
inline thread_t current_thread() { std::abort(); }
inline void thread_deallocate(thread_t) { std::abort(); }
inline void clock_interval_to_deadline(int, int, uint64_t *) { std::abort(); }
inline void IOLockSleepDeadline(IOLock *, void *, uint64_t, int) { std::abort(); }
inline void IOLockSleep(IOLock *, void *, int) { std::abort(); }
inline void IOLockWakeup(IOLock *, void *, bool) { std::abort(); }
using wait_result_t = int;
using mach_vm_address_t = uint64_t;
constexpr unsigned kIOMapAnywhere = 1;

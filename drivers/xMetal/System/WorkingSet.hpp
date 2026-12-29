// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <TargetConditionals.h>
#include <algorithm>
#include <cstdint>
#include <mach/mach.h>
#if TARGET_OS_IOS && !TARGET_OS_MACCATALYST
#include <os/proc.h>
#endif

namespace xmetal::driver::workingSet {

// Physical pages not currently backing useful data. HOST_VM_INFO64
// includes speculative pages in free_count. Avoid counting them twice or
// treating reclaimable inactive memory as unused storage.
struct Snapshot {
    uint64_t freePages = 0, speculativePages = 0, pageBytes = 0;
    uint64_t processHeadroom = 0;
};

inline Snapshot sample()
{
    Snapshot result;
    const host_t host = mach_host_self();
    if (!MACH_PORT_VALID(host)) return result;
    vm_statistics64_data_t stats{};
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    vm_size_t page = 0;
    if (host_page_size(host, &page) == KERN_SUCCESS &&
        host_statistics64(host, HOST_VM_INFO64, reinterpret_cast<host_info64_t>(&stats),
                          &count) == KERN_SUCCESS && count == HOST_VM_INFO64_COUNT) {
        result.freePages = stats.free_count;
        result.speculativePages = stats.speculative_count;
        result.pageBytes = page;
    }
    mach_port_deallocate(mach_task_self(), host);
#if TARGET_OS_IOS && !TARGET_OS_MACCATALYST
    // os/proc.h also returns zero for non-app processes. Only a positive
    // result supplies an additional usable per-process upper bound.
    result.processHeadroom = os_proc_available_memory();
#endif
    return result;
}

// This estimates the TOTAL graphics working set, including mappings this
// session already holds. It is neither a reservation nor an allocation limit.
// A failed or incoherent system sample adds no speculative growth.
inline uint64_t estimate(Snapshot s, uint64_t mapped, uint64_t aperture,
                         uint64_t physical, uint64_t allocationPage)
{
    if (!allocationPage || (allocationPage & (allocationPage - 1))) return 0;
    const uint64_t limit = std::min(aperture, physical);
    const uint64_t held = std::min(mapped, limit);
    uint64_t available = 0;
    if (s.pageBytes && !(s.pageBytes & (s.pageBytes - 1)) &&
        s.freePages >= s.speculativePages && s.freePages <= physical / s.pageBytes) {
        available = (s.freePages - s.speculativePages) * s.pageBytes;
        if (s.processHeadroom) available = std::min(available, s.processHeadroom);
    }
    return (held + std::min(available, limit - held)) & ~(allocationPage - 1);
}
} // namespace xmetal::driver::workingSet

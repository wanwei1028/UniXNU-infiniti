// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

#include "InfinitiCpuLoad.h"
#include <IOKit/IOLib.h>
#include <kern/processor.h>
#include <mach/processor.h>
#include <mach/processor_info.h>
#include <machine/machine_routines.h>

namespace infiniti_cpu {
// Check the kernel's actual topology before using PLK110 domain masks.
// cpu_to_processor asserts on an index above ml_get_max_cpu_number().
inline bool hasPlk110Topology()
{
    const auto *topology = ml_get_topology_info();
    if (!topology || topology->version != CPU_TOPOLOGY_VERSION || !topology->cpus ||
        topology->num_cpus != 8 || topology->num_clusters != 2 || ml_get_max_cpu_number() != 7)
        return false;
    for (unsigned i = 0; i < 8; ++i) {
        const auto &cpu = topology->cpus[i];
        if (cpu.cpu_id != i || cpu.cluster_type != (i < 6 ? CLUSTER_TYPE_E : CLUSTER_TYPE_P))
            return false;
    }
    return true;
}

// Direct kernel getters. No MIG message, task iteration or allocated array.
inline Ticks cpuTicks(unsigned index)
{
    auto *processor = cpu_to_processor(int(index));
    if (!processor) return {};
    host_t host = nullptr;
    processor_basic_info_data_t basic{};
    mach_msg_type_number_t count = PROCESSOR_BASIC_INFO_COUNT;
    if (processor_info(processor, PROCESSOR_BASIC_INFO, &host,
        reinterpret_cast<processor_info_t>(&basic), &count) != KERN_SUCCESS ||
        count != PROCESSOR_BASIC_INFO_COUNT || !basic.running || basic.slot_num != int(index))
        return {};
    processor_cpu_load_info_data_t load{};
    count = PROCESSOR_CPU_LOAD_INFO_COUNT;
    if (processor_info(processor, PROCESSOR_CPU_LOAD_INFO, &host,
        reinterpret_cast<processor_info_t>(&load), &count) != KERN_SUCCESS ||
        count != PROCESSOR_CPU_LOAD_INFO_COUNT) return {};
    return {load.cpu_ticks[CPU_STATE_USER], load.cpu_ticks[CPU_STATE_SYSTEM],
        load.cpu_ticks[CPU_STATE_IDLE], true};
}

struct LoadObserver {
    Ticks previous[8];
    bool supported;

    void start()
    {
        supported = hasPlk110Topology();
        if (!supported) IOLog("Infiniti Perf: CPU load unavailable for this topology\n");
    }

    template<class BeforeLog>
    Load sample(uint64_t dtUs, bool report, uint32_t retired, uint32_t copied, BeforeLog beforeLog)
    {
        if (!supported) return {};
        Ticks current[8];
        for (unsigned i = 0; i < 8; ++i) current[i] = cpuTicks(i);
        const auto load = cpuLoad(previous, current, dtUs);
        beforeLog();
        if (dtUs && report) {
            IOLog("Infiniti Perf: cpu dt_us=%llu retire=%u copies=%u valid=%#x "
                "busy_pm=%d,%d,%d,%d,%d,%d|%d,%d mean_pm=%d/%d peak_pm=%d/%d\n",
                static_cast<unsigned long long>(dtUs), retired, copied, load.valid,
                load.busy[0], load.busy[1], load.busy[2], load.busy[3], load.busy[4],
                load.busy[5], load.busy[6], load.busy[7], load.mean[0], load.mean[1],
                load.peak[0], load.peak[1]);
        }
        for (unsigned i = 0; i < 8; ++i) previous[i] = current[i];
        return load;
    }
};
} // namespace infiniti_cpu

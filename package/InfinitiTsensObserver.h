// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

#include "InfinitiTsens.h"
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IODeviceTreeSupport.h>
#include <IOKit/IOLib.h>
#include <libkern/c++/OSData.h>

namespace infiniti_tsens {
inline Binding requested()
{
    auto *chosen = IORegistryEntry::fromPath("/chosen", gIODTPlane);
    if (!chosen) return Binding::None;
    auto *v1 = chosen->copyProperty("infiniti,tsens-observe-v1");
    auto *v2 = chosen->copyProperty("infiniti,tsens-observe-v2");
    chosen->release();
    const auto matches = [](OSObject *object, Binding binding) {
        auto *data = OSDynamicCast(OSData, object);
        return data && matchesBinding(static_cast<const uint8_t *>(data->getBytesNoCopy()),
                                      data->getLength(), binding);
    };
    Binding result = Binding::None;
    // A malformed second key must never silently downgrade the profile.
    if ((!v1 || matches(v1, Binding::CpuV1)) && (!v2 || matches(v2, Binding::CpuGpuV2)))
        result = v2 ? Binding::CpuGpuV2 : v1 ? Binding::CpuV1 : Binding::None;
    OSSafeReleaseNULL(v1);
    OSSafeReleaseNULL(v2);
    return result;
}

// Both physical address and length come only from the immutable table.
inline IOMemoryMap *mapRegisters(Binding binding, unsigned domain, Window window)
{
    const auto range = rangeFor(binding, domain, window);
    if (!range.length) return nullptr;
    auto *memory = IODeviceMemory::withRange(range.address, range.length);
    if (!memory) return nullptr;
    auto *map = memory->map(kIOMapReadOnly | kIOMapInhibitCache);
    memory->release();
    if (map && (!map->getVirtualAddress() || (map->getVirtualAddress() & 3U) ||
        map->getLength() < range.length ||
        (binding == Binding::CpuGpuV2 && map->getPhysicalAddress() != range.address)))
        OSSafeReleaseNULL(map);
    return map;
}

// A platform must guarantee read ownership, clocks and safe access across
// power transitions for the observer lifetime BEFORE supplying the binding.
// Neither a successful mapping nor a ready bit proves those preconditions.
struct Observer {
    IOMemoryMap *tm[3]{}, *srot[3]{};
    Binding binding = Binding::None;
    Trdy lastTrdy[3]{};

    void start()
    {
        if (binding != Binding::None) return;
        const auto selected = requested();
        for (unsigned i = 0; i < bankCount(selected); ++i) {
            srot[i] = mapRegisters(selected, i, Window::Control);
            if (srot[i]) tm[i] = mapRegisters(selected, i, Window::Temperature);
            if (!srot[i] || !tm[i]) {
                for (unsigned j = 0; j <= i; ++j) {
                    OSSafeReleaseNULL(tm[j]);
                    OSSafeReleaseNULL(srot[j]);
                }
                IOLog("Infiniti Perf: tsens domain %u mapping failed\n", i);
                return;
            }
        }
        binding = selected;
    }

    uint32_t load(unsigned domain, Window window, unsigned offset) const
    {
        if (!canRead(binding, domain, window, offset)) return UINT32_MAX;
        auto *map = window == Window::Control ? srot[domain] : tm[domain];
        if (!map) return UINT32_MAX;
        const auto word = *reinterpret_cast<const volatile uint32_t *>(map->getVirtualAddress() + offset);
        __asm__ volatile("dsb ld" ::: "memory");
        return word;
    }

    // Sample all bound TSENS banks without logging (for independent DVFS thermal cap).
    Readings sampleAll() const
    {
        Readings readings{binding};
        for (unsigned i = 0; i < bankCount(binding); ++i) {
            const auto result = sample(i,
                [this, i](unsigned offset) { return load(i, Window::Control, offset); },
                [this, i](unsigned offset) { return load(i, Window::Temperature, offset); },
                binding);
            readings.group[i] = result.peak();
            readings.evidence[i] = result.evidence();
        }
        return readings;
    }

    // Keep CPU tokens unchanged. A distinct GPU token leaves existing
    // two-domain perf logs readable without attributing GPU data to a CPU.
    void report()
    {
        for (unsigned i = 0; i < bankCount(binding); ++i) {
            const auto result = sample(i,
                [this, i](unsigned offset) { return load(i, Window::Control, offset); },
                [this, i](unsigned offset) { return load(i, Window::Temperature, offset); },
                binding);
            // Report transitions separately so existing Perf records retain
            // their exact format. This observer has a single writer.
            const auto &trdy = result.trdy;
            if (trdy.before != lastTrdy[i].before || trdy.after != lastTrdy[i].after) {
                IOLog("Infiniti TSENS: group=%u trdy=%d/%d valid=%#x\n",
                    i, trdy.before, trdy.after, result.validMask);
                lastTrdy[i] = trdy;
            }
            if (result.state == State::Good) {
                if (i == gpuBank)
                    IOLog("Infiniti Perf: gpu_tsens valid=%#x max_deciC=%d\n",
                        result.validMask, result.hottestDeciC);
                else
                    IOLog("Infiniti Perf: tsens domain=%u valid=%#x max_deciC=%d\n",
                        i, result.validMask, result.hottestDeciC);
            } else {
                if (result.peak().present())
                    IOLog("Infiniti TSENS: group=%u valid=%#x lower_bound_deciC=%d\n",
                        i, result.validMask, result.partialPeakDeciC);
                const char *reason = result.state == State::Disabled ? "disabled" :
                    result.state == State::Incomplete ? "incomplete" : "not-ready";
                if (i == gpuBank)
                    IOLog("Infiniti Perf: gpu_tsens valid=%#x error=%s\n", result.validMask, reason);
                else
                    IOLog("Infiniti Perf: tsens domain=%u valid=%#x error=%s\n",
                        i, result.validMask, reason);
            }
        }
    }
};
} // namespace infiniti_tsens

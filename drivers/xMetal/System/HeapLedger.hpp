// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <atomic>
#include <cstdint>

#ifdef __OBJC__
@interface xMetalHeap (Placement)
- (NSUInteger)placementOffsetForAddress:(const void *)address;
@end
@interface xMetalBuffer (Placement)
- (instancetype)initWithPlacementAlias:(xMetalBuffer *)peer;
@end
#endif

namespace xmetal::driver {

// Independent of the ObjC device. A retired or quarantined import can
// outlive its public resource without retaining a Session -> Device cycle.
struct HeapLedger {
    std::atomic<uint64_t> reserved{0};
    std::atomic<uint64_t> unmapped{0};

    bool add(uint64_t bytes, uint64_t limit) noexcept
    {
        uint64_t current = reserved.load(std::memory_order_relaxed);
        do {
            if (current > limit || bytes > limit - current) return false;
        } while (!reserved.compare_exchange_weak(current, current + bytes, std::memory_order_relaxed));
        unmapped.fetch_add(bytes, std::memory_order_relaxed);
        return true;
    }
    void remove(uint64_t bytes) noexcept
    {
        unmapped.fetch_sub(bytes, std::memory_order_relaxed);
        reserved.fetch_sub(bytes, std::memory_order_relaxed);
    }
};

} // namespace xmetal::driver

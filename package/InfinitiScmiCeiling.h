// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdint.h>

namespace infiniti_dvfs {

// PLK110 PDP0/1 RX window is 0x17610000..0x17614c07. Use only the
// first 4 KiB, and only through an existing LEVEL_GET page mapping.
// The wire offset of LIMITS_GET is not fixed and must be advertised.
struct ScmiLimitsChannel {
    static constexpr uint64_t page = 0x17610000ULL;
    static constexpr unsigned bytes = 0x1000u;
    uint64_t physical = 0;
    uint32_t rateUs = 0;

    static constexpr bool inPage(uint64_t pa, unsigned width)
    {
        return pa >= page && width && width <= bytes && pa <= page + bytes - width && !(pa & 3u);
    }

    bool decode(const uint32_t *words, unsigned count)
    {
        *this = {};
        // Read-only 8-byte max/min slot with no doorbell. A full descriptor
        // may include six zero words for its unused doorbell fields.
        if (!words || (count != 5 && count != 11) || words[0] ||
            (words[1] & ~0xfffffu) || words[4] != 8) return false;
        for (unsigned i = 5; i < count; ++i) if (words[i]) return false;
        const auto pa = uint64_t(words[2]) | (uint64_t(words[3]) << 32);
        if (!inPage(pa, 8)) return false;
        physical = pa;
        rateUs = words[1];
        return true;
    }

    bool overlaps(uint64_t addr, unsigned size) const
    {
        if (!physical || !size) return false;
        return addr <= physical ? physical - addr < size : addr - physical < 8;
    }

    // Bind only after learning both domains' transport addresses.
    template<class Domain, unsigned N>
    uintptr_t bind(unsigned d, const Domain (&dom)[N], uintptr_t levelVa,
                   const ScmiLimitsChannel (&limits)[N]) const
    {
        if (d >= N || !physical || !levelVa || !inPage(physical, 8)) return 0;
        const auto &get = dom[d].fastGet;
        if (!get.valid || get.chanSize != 4 || !inPage(get.chanAddr, 4)) return 0;
        for (unsigned i = 0; i < N; ++i) {
            const auto &g = dom[i].fastGet;
            const auto &s = dom[i].fastSet;
            if ((i != d && limits[i].physical && overlaps(limits[i].physical, 8)) ||
                (g.valid && overlaps(g.chanAddr, g.chanSize)) ||
                (s.valid && (overlaps(s.chanAddr, s.chanSize) ||
                             (s.hasDoorbell && overlaps(s.dbAddr, s.dbWidthBytes))))) return 0;
        }
        const auto offset = uintptr_t(get.chanAddr - page);
        if (levelVa <= offset || (levelVa & 3u)) return 0;
        const auto base = levelVa - offset;
        if (base > UINTPTR_MAX - (bytes - 1)) return 0;
        return base + uintptr_t(physical - page);
    }
};

// SCMI PERF_LIMITS_GET is an independent ceiling, not a temperature or
// an OEM gear. The serialized governor owns all updates and decisions.
class ScmiCeiling {
    unsigned top_ = UINT32_MAX;
    uint64_t lastUs_ = 0;
    uint32_t accepted_ = 0, rejected_ = 0;
    bool valid_ = false;

public:
    unsigned bound(unsigned idx) const { return idx < top_ ? idx : top_; }
    unsigned accepted() const { return accepted_; }
    unsigned rejected() const { return rejected_; }
    bool valid() const { return valid_; }

    // Wire keys may be sparse. Never treat an unknown key as full speed,
    // use the firmware minimum as a boost, or relax on a torn snapshot.
    template<class Read, class Lookup>
    void sample(uint64_t nowUs, unsigned rateUs, Read read, Lookup lookup)
    {
        if (!nowUs || (lastUs_ && (nowUs <= lastUs_ || nowUs - lastUs_ < rateUs))) return;
        lastUs_ = nowUs;
        const uint32_t high = read(0), low = read(4);
        const uint32_t high2 = read(0), low2 = read(4);
        const int top = lookup(high), bottom = lookup(low);
        valid_ = high == high2 && low == low2 && bottom >= 0 && top >= bottom;
        if (!valid_) {
            if (rejected_ != UINT32_MAX) ++rejected_;
            return;
        }
        top_ = unsigned(top);
        if (accepted_ != UINT32_MAX) ++accepted_;
    }
};

} // namespace infiniti_dvfs

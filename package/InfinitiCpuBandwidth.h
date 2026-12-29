// SPDX-License-Identifier: BSD-2-Clause-Patent
// SM8850 Canoe. One APSS active TCS transaction for DDR, LLCC and DDRQoS.
#pragma once
#include <stdint.h>

namespace infiniti_dvfs {
constexpr uint32_t kBcmCommitBit = 1u << 30;
constexpr uint32_t kBcmValidBit = 1u << 29;
constexpr uint32_t kBcmVoteMax = 0x3fffu;
constexpr uint32_t kBcmUnvoteWord = kBcmCommitBit;
constexpr uint32_t kAcvVoteActiveWord = kBcmCommitBit | kBcmValidBit | 2u;
constexpr uint32_t kAcvVoteIdleWord = kBcmCommitBit;
constexpr unsigned kCpuBcmActiveTiers = 4u;
// Subset of canoe.dtsi llcc-ddr-vote / secondary-map. The existing governor
// supplies demand in place of Linux's LLCC bandwidth monitors.
constexpr uint32_t kCpuBcmDdrKHz[]  = {0, 1555000, 3187000, 4224000, 5333000};
constexpr uint32_t kCpuBcmLlccKHz[] = {0, 533000, 806000, 1066000, 1350000};

struct CpuBcmResource {
    bool valid = false;
    uint32_t addr = 0, unit = 0;
    uint16_t width = 0;
    uint8_t vcd = 0;
    bool located() const { return valid && addr && ((addr >> 16) & 0xFu) == 5u; }
    bool bandwidth() const { return located() && width && unit >= 1000; }
};

// The exclusion list itself must have come from this boot's CMD-DB.
// Never pick a winner when firmware supplies an ambiguous mapping.
inline bool isolateCpuBcm(const CpuBcmResource &mc0, const CpuBcmResource &sh0,
                          CpuBcmResource &mc, CpuBcmResource &sh, CpuBcmResource &acv)
{
    const auto unique = [&](const CpuBcmResource &r, const CpuBcmResource &a, const CpuBcmResource &b) {
        return mc0.located() && sh0.located() && mc0.addr != sh0.addr && r.located() &&
            r.addr != mc0.addr && r.addr != sh0.addr && r.addr != a.addr && r.addr != b.addr;
    };
    const bool pair = mc.bandwidth() && sh.bandwidth() && unique(mc, sh, acv) && unique(sh, mc, acv);
    if (!pair || !unique(acv, mc, sh)) acv = {};
    if (!pair) { mc = {}; sh = {}; }
    return pair;
}

inline uint32_t encodeCpuBcmWord(const CpuBcmResource &r, uint32_t khz, bool commit)
{
    uint32_t word = commit ? kBcmCommitBit : 0u;
    if (!khz || !r.bandwidth()) return word;
    // dcvs_fp.c: convert CMD-DB units to kB/s BEFORE integer division.
    const uint64_t y = (uint64_t(khz) * r.width) / (r.unit / 1000u);
    return word | kBcmValidBit | (y > kBcmVoteMax ? kBcmVoteMax : uint32_t(y));
}

// memlat.c walks a ceiling table of MHz keys. An exact hit on the first
// DDRQoS row still votes zero. PERF_MODE is valid only under active demand.
constexpr uint32_t encodeAcvVoteWord(bool inactive, uint32_t gold, uint32_t prime)
{
    return !inactive && (gold / 1000u > 2035u || prime / 1000u >= 3200u)
        ? kAcvVoteActiveWord : kAcvVoteIdleWord;
}

struct CpuBcmBatch {
    struct Cmd { uint32_t addr = 0, data = 0; };
    unsigned count = 0;
    uint32_t waitMask = 0;
    Cmd cmds[3]{};
};

inline CpuBcmBatch buildCpuBcmBatch(const CpuBcmResource &mc, const CpuBcmResource &sh,
                                    unsigned tier, const CpuBcmResource &acv = {},
                                    uint32_t qos = kAcvVoteIdleWord)
{
    const unsigned t = tier > kCpuBcmActiveTiers ? kCpuBcmActiveTiers : tier;
    CpuBcmBatch out{};
    uint8_t domains[3]{};
    const auto insert = [&](const CpuBcmResource &r, uint32_t word) {
        unsigned pos = out.count++;
        while (pos && domains[pos-1] > r.vcd) {
            domains[pos] = domains[pos-1];
            out.cmds[pos] = out.cmds[pos-1];
            --pos;
        }
        domains[pos] = r.vcd;
        out.cmds[pos] = {r.addr, word & ~kBcmCommitBit};
    };
    if (mc.bandwidth() && sh.bandwidth() && mc.addr != sh.addr) {
        insert(mc, encodeCpuBcmWord(mc, kCpuBcmDdrKHz[t], false));
        insert(sh, encodeCpuBcmWord(sh, kCpuBcmLlccKHz[t], false));
    }
    if (acv.located() && acv.addr != mc.addr && acv.addr != sh.addr)
        insert(acv, t && qos == kAcvVoteActiveWord ? qos : kAcvVoteIdleWord);
    for (unsigned i = 0; i < out.count; ++i) {
        if (i + 1 == out.count || domains[i] != domains[i+1]) {
            out.cmds[i].data |= kBcmCommitBit;
            out.waitMask |= 1u << i;
        }
    }
    return out;
}

// At most one outstanding transaction on the serialized CPU governor worker.
// After any failed ACK, *all* domains are unknown. Resend the complete desired
// state even if it matches the last successful state. Never abandon an unvote.
struct CpuBandwidth {
    unsigned failures = 0, acvCommits = 0, batches = 0;
    uint64_t retryUs = 0;
    bool acvActive = false, triedOff = false;
    struct Plan {
        CpuBcmBatch batch;
        unsigned tier;
        bool pair, acv, perf;
    };
    Plan plan(uint64_t now, const CpuBcmResource &mc, const CpuBcmResource &sh,
              const CpuBcmResource &qos, bool changed, unsigned target, bool active,
              uint32_t gold, uint32_t prime) const
    {
        if (!mc.bandwidth() || !sh.bandwidth() ||
            (now < retryUs && (target != 0 || triedOff))) return {};
        const auto word = encodeAcvVoteWord(!target || !active, gold, prime);
        const bool perf = word == kAcvVoteActiveWord;
        const bool pair = changed || failures;
        const bool acv = qos.located() && (perf != acvActive || failures);
        if (!pair && !acv) return {};
        const CpuBcmResource none{};
        return {buildCpuBcmBatch(pair ? mc : none, pair ? sh : none, target,
                                  acv ? qos : none, word), target, pair, acv, perf};
    }
    void finish(uint64_t now, const Plan &p, int rc)
    {
        if (rc) {
            if (failures < UINT32_MAX) ++failures;
            triedOff = !p.tier;
            retryUs = now + (failures >= 8 ? 2000000ULL : 250000ULL);
            return;
        }
        failures = 0;
        retryUs = 0;
        triedOff = false;
        ++batches;
        if (p.acv) { acvActive = p.perf; ++acvCommits; }
    }
};
} // namespace infiniti_dvfs

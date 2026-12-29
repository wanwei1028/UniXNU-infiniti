// SPDX-License-Identifier: BSD-2-Clause-Patent
// SM8850 PLK110.  All temperatures are separate from the ColorOS gear ID.
#pragma once
#include "InfinitiOdmThermalData.h"

namespace infiniti_odm {
struct Limits {
    uint32_t cpuKHz[2] = {UINT32_MAX, UINT32_MAX};
    uint32_t gpuHz = UINT32_MAX;
    bool parkC1 = false;
};

// Both indices must be supplied by the trusted producer after the stock
// policy resolves its scene. An omitted XML field is distinct from an
// explicit -1 (no additional limit). Never inherit missing fields here.
constexpr int kLevelMissing = -2;
constexpr bool validGear(int gear)
{
    return gear >= 0 && gear < int(sizeof(kGlobal) / sizeof(kGlobal[0]));
}

constexpr bool resolveLevels(int cpuLevel, int gpuLevel, bool boost, Limits &out)
{
    if (cpuLevel < -1 || cpuLevel >= int(sizeof(kCpu) / sizeof(kCpu[0])) ||
        gpuLevel < -1 || gpuLevel >= int(sizeof(kGpuHz) / sizeof(kGpuHz[0]))) return false;
    Limits result{};
    if (cpuLevel >= 0) {
        const auto &cpu = kCpu[cpuLevel];
        for (unsigned d = 0; d < 2; ++d)
            result.cpuKHz[d] = boost ? cpu.boostKHz[d] : cpu.maxKHz[d];
        result.parkC1 = cpu.parkC1;
    }
    if (gpuLevel >= 0) result.gpuHz = kGpuHz[gpuLevel];
    out = result;
    return true;
}

// Only accept an actual global policy selection. A bare tempGear from
// a foreground scene is insufficient to select this table.
constexpr bool resolveGlobal(int gear, bool boost, Limits &out)
{
    if (!validGear(gear)) return false;
    return resolveLevels(kGlobal[gear].cpu, kGlobal[gear].gpu, boost, out);
}

// One serialized, trusted kernel producer. All times use continuous
// milliseconds, including system sleep. Both consumers read the same word.
class SharedGear {
    // [63:22] observation (139 years), [5] lost, [4:0] gear + 1 or sceneTag.
    // Global: [21:6] validity in ms as before. Scene: [17:13] gear + 1,
    // [12:10] GPU + 1, [9:6] CPU + 1. The entire effective row is atomic.
    static constexpr unsigned shift = 22;
    static constexpr uint64_t lost = 32, sceneTag = 31;
    static_assert(sizeof(kGlobal) / sizeof(kGlobal[0]) < sceneTag);
    static_assert(sizeof(kCpu) / sizeof(kCpu[0]) <= 15);
    static_assert(sizeof(kGpuHz) / sizeof(kGpuHz[0]) <= 7);
    static_assert(__atomic_always_lock_free(sizeof(uint64_t), nullptr));
    uint64_t word_ = 0;
    // Tag optional fields with the full observation time. A racing reader
    // can lose boost or see a disconnected row, never get another row's
    // deadline or substitute global limits for a scene.
    uint64_t boost_ = 0;
    uint64_t sceneAge_ = 0;

    bool publishRow(int selected, uint64_t payload, uint64_t observedMs, uint64_t nowMs,
                    uint32_t maxAgeMs, uint64_t boostUntilMs)
    {
        const auto prev = __atomic_load_n(&word_, __ATOMIC_ACQUIRE);
        if (!validGear(selected) || !maxAgeMs || maxAgeMs > UINT16_MAX ||
            observedMs > (UINT64_MAX >> shift) || observedMs > nowMs ||
            nowMs - observedMs > maxAgeMs ||
            ((prev & (lost - 1)) && observedMs <= (prev >> shift))) {
            invalidate();
            return false;
        }
        const uint64_t stamp = observedMs << shift;
        const uint64_t boost = boostUntilMs > observedMs && boostUntilMs - observedMs <= maxAgeMs
            ? boostUntilMs - observedMs : 0;
        if (payload) {
            __atomic_store_n(&sceneAge_, stamp | maxAgeMs, __ATOMIC_RELEASE);
            payload |= uint64_t(selected + 1) << 13;
        } else {
            payload = (uint64_t(maxAgeMs) << 6) | uint64_t(selected + 1);
        }
        __atomic_store_n(&boost_, stamp | boost, __ATOMIC_RELEASE);
        __atomic_store_n(&word_, stamp | payload, __ATOMIC_RELEASE);
        return true;
    }

public:
    struct Sample {
        int gear;
        bool disconnected;
        uint64_t observedMs, maxAgeMs, boostMs;
        bool resolved = false;
        int cpuLevel = kLevelMissing, gpuLevel = kLevelMissing;

        constexpr bool limits(bool boost, Limits &out) const
        {
            return resolved ? validGear(gear) && resolveLevels(cpuLevel, gpuLevel, boost, out)
                            : resolveGlobal(gear, boost, out);
        }
    };

    void invalidate() { __atomic_fetch_or(&word_, lost, __ATOMIC_ACQ_REL); }

    bool publish(int selected, uint64_t observedMs, uint64_t nowMs, uint32_t maxAgeMs,
                 uint64_t boostUntilMs = 0)
    {
        return publishRow(selected, 0, observedMs, nowMs, maxAgeMs, boostUntilMs);
    }

    bool publishResolved(int selected, int cpuLevel, int gpuLevel, uint64_t observedMs,
                         uint64_t nowMs, uint32_t maxAgeMs, uint64_t boostUntilMs = 0)
    {
        Limits checked{};
        if (!resolveLevels(cpuLevel, gpuLevel, false, checked)) {
            invalidate();
            return false;
        }
        const uint64_t payload = sceneTag | (uint64_t(cpuLevel + 1) << 6) |
            (uint64_t(gpuLevel + 1) << 10);
        return publishRow(selected, payload, observedMs, nowMs, maxAgeMs, boostUntilMs);
    }

    Sample load() const
    {
        const auto word = __atomic_load_n(&word_, __ATOMIC_ACQUIRE);
        const auto boost = __atomic_load_n(&boost_, __ATOMIC_ACQUIRE);
        const auto observed = word >> shift;
        const auto duration = (boost >> shift) == observed ? boost & UINT16_MAX : 0;
        const auto code = word & (lost - 1);
        if (code != sceneTag)
            return {int(code) - 1, bool(word & lost), observed, (word >> 6) & UINT16_MAX, duration};
        const auto age = __atomic_load_n(&sceneAge_, __ATOMIC_ACQUIRE);
        const bool match = (age >> shift) == observed;
        return {int((word >> 13) & 31) - 1, bool(word & lost) || !match, observed,
                match ? age & UINT16_MAX : 0, match ? duration : 0, true,
                int((word >> 6) & 15) - 1, int((word >> 10) & 7) - 1};
    }
};

// Each serialized worker latches one snapshot for every decision in a tick.
// Only a fresh observation can relax protection. If a lower gear has already
// expired when a delayed consumer first sees it, keep that consumer's earlier
// restrictions too. Gear numbers are not monotone in every domain (10/11).
class GlobalPolicy {
public:
    enum class State : uint8_t { Unseen, Fresh, Expired, Disconnected };
    State state() const { return state_; }
    bool fresh() const { return state_ == State::Fresh; }
    int selectedGear() const { return gear_; }
    const Limits &limits() const { return current_; }
    void refresh(); // board implementation reads the one private SharedGear

#ifdef KERNEL
private:
#endif
    void observe(const SharedGear::Sample &s, uint64_t nowMs)
    {
        Limits next{};
        const bool valid = s.limits(false, next);
        const bool newer = gear_ < 0 || s.observedMs > observedMs_;
        const bool live = valid && !s.disconnected && s.maxAgeMs && nowMs >= s.observedMs &&
            nowMs - s.observedMs <= s.maxAgeMs &&
            (newer || (fresh() && s.observedMs == observedMs_ && s.gear == gear_ &&
                       s.resolved == resolved_ && s.cpuLevel == cpuLevel_ && s.gpuLevel == gpuLevel_));
        if (valid && newer) {
            gear_ = s.gear;
            resolved_ = s.resolved;
            cpuLevel_ = s.cpuLevel;
            gpuLevel_ = s.gpuLevel;
            observedMs_ = s.observedMs;
        }
        if (live) {
            state_ = State::Fresh;
            current_ = normal_ = next;
            if (nowMs - s.observedMs < s.boostMs) s.limits(true, current_);
            return;
        }
        state_ = s.disconnected ? State::Disconnected : gear_ < 0 ? State::Unseen : State::Expired;
        for (unsigned d = 0; d < 2; ++d)
            if (next.cpuKHz[d] < normal_.cpuKHz[d]) normal_.cpuKHz[d] = next.cpuKHz[d];
        if (next.gpuHz < normal_.gpuHz) normal_.gpuHz = next.gpuHz;
        normal_.parkC1 |= next.parkC1;
        current_ = normal_;
    }

private:
    State state_ = State::Unseen;
    int gear_ = -1;
    bool resolved_ = false;
    int cpuLevel_ = kLevelMissing, gpuLevel_ = kLevelMissing;
    uint64_t observedMs_ = 0;
    Limits normal_{}, current_{};
};

#ifdef KERNEL
// Only the trusted board policy producer may call these. No sysctl or IPC.
// Pass the original sample time, not the time the policy was recomputed.
bool publishGlobalGear(int selected, uint64_t observedMs, uint32_t maxAgeMs,
                       uint64_t boostUntilMs = 0);
bool publishResolvedGear(int selected, int cpuLevel, int gpuLevel, uint64_t observedMs,
                         uint32_t maxAgeMs, uint64_t boostUntilMs = 0);
void invalidateGlobalGear();
#endif

// iOS adaptation while the stock gear producer is unavailable. Intersect
// each local thermal budget with the closest *normal* ODM ceiling below it.
// Never infer an entire CPU row (or a park request) from one frequency.
// There is no additional ceiling when cold or when below the smallest row.
constexpr uint32_t cpuBudget(unsigned domain, uint32_t maximumKHz, unsigned percent,
                             const Limits &limits)
{
    if (domain > 1) return 0;
    uint32_t budget = maximumKHz;
    if (percent < 100) {
        budget = uint32_t(uint64_t(maximumKHz) * percent / 100);
        uint32_t best = 0;
        for (const auto &row : kCpu) {
            const uint32_t f = row.maxKHz[domain];
            if (!row.parkC1 && f <= budget && f > best) best = f;
        }
        if (best) budget = best;
    }
    return limits.cpuKHz[domain] < budget ? limits.cpuKHz[domain] : budget;
}

// GPU OPP 0 is slumber. The vote and its bus index must remain paired.
template<class Table>
constexpr unsigned gpuIndex(const Table &opps, unsigned ceiling, uint32_t hz)
{
    while (ceiling > 1 && opps[ceiling].khz > hz / 1000u) --ceiling;
    return ceiling;
}

// PLK110 TSENS3 CPU6/7 DT pause trip, deci-C. XNU's local 91 C guard
// remains earlier. This emergency vote is independent of ordinary gears.
struct PrimeTrip {
    bool paused = false;
    void update(int peakDeciC, bool complete)
    {
        if (peakDeciC >= 1120) paused = true;
        else if (complete && peakDeciC < 1080) paused = false;
    }
};

// One atomic word avoids pairing an old low temperature with a new time.
// Two regular BATTMGR refresh intervals. A lost link invalidates it sooner.
struct Battery {
    static constexpr uint64_t maxAgeMs = 60000;
    static constexpr uint64_t invalid = 0;
    static constexpr uint64_t lostLink = 0x8000;
    struct Snapshot {
        int32_t guardCentiC = INT32_MIN;
        bool fresh = false;
    };
    static constexpr uint64_t encode(int32_t centiC, uint64_t ms)
    {
        if (centiC < -2000 || centiC > 9000 || ms > (UINT64_MAX >> 16)) return invalid;
        return (ms << 16) | uint64_t(centiC + 2001);
    }
    static constexpr bool read(uint64_t word, uint64_t ms, int32_t &centiC)
    {
        const auto code = uint32_t(word & 0xffffu);
        const uint64_t at = word >> 16;
        if (!code || code > 11001 || ms < at || ms - at > maxAgeMs) return false;
        centiC = int32_t(code) - 2001;
        return true;
    }
    // A hot reply can be followed by a link loss before the next tick.
    // Preserve it as a lower bound. A stale cold word cannot undo a vote.
    static constexpr Snapshot snapshot(uint64_t word, uint64_t ms, int32_t previous)
    {
        int32_t value = INT32_MIN;
        if (read(word, ms, value)) return {value, true};
        const auto code = uint32_t(word & 0x7fffu);
        if (code && code <= 11001 && int32_t(code) - 2001 > previous)
            previous = int32_t(code) - 2001;
        return {previous, false};
    }
};
} // namespace infiniti_odm

// SPDX-License-Identifier: BSD-2-Clause-Patent
// PLK110 production mode, one ADSP gauge exposed through virtual_gauge.
// Pure conversion and selection only. No I/O or scheduler decisions.
#pragma once
#include <stdint.h>

namespace infiniti_subboard {
constexpr int32_t invalidDeciC = -400;

enum class Source : uint8_t { Missing, Subboard, Oem67, AdspCache };

struct Reading {
    Source source = Source::Missing;
    int32_t deciC = invalidDeciC;
    uint64_t timeUs = 0;

    constexpr bool fresh(uint64_t nowUs, uint64_t maxAgeUs) const
    {
        return source != Source::Missing && timeUs <= nowUs && nowUs - timeUs <= maxAgeUs;
    }
    constexpr bool gauge() const { return source == Source::Oem67 || source == Source::AdspCache; }
};

// Only pass validated PLK110 0x274d results after IIO processing and
// integer /100 truncation. The output of decodeSubboard is already deci-C.
constexpr Reading fromNtc(bool ok, int32_t deciC, uint64_t sampleUs)
{
    return ok ? Reading{Source::Subboard, deciC, sampleUs} : Reading{};
}

// The ADSP cache is already in 0.1 C. Only property 67 is rounded to 0.1 C.
// A reliable timestamp must come from the provider, not the time of use.
constexpr Reading fromOem67(bool ok, int32_t centiC, uint64_t sampleUs)
{
    if (!ok) return {};
    const int64_t widened = centiC;
    return {Source::Oem67, int32_t((widened + (centiC < 0 ? -5 : 5)) / 10), sampleUs};
}
constexpr Reading fromAdspCache(bool initialized, int32_t deciC, uint64_t sampleUs)
{
    return initialized ? Reading{Source::AdspCache, deciC, sampleUs} : Reading{};
}
constexpr Reading chooseGauge(Reading cache, Reading oem, uint64_t nowUs, uint64_t maxAgeUs)
{
    if (cache.source == Source::AdspCache && cache.fresh(nowUs, maxAgeUs)) return cache;
    return oem.source == Source::Oem67 && oem.fresh(nowUs, maxAgeUs) ? oem : Reading{};
}

enum class Selection : uint8_t { Unavailable, Ntc, Held, Gauge };
struct Output {
    Selection selection = Selection::Unavailable;
    Reading reading{};
    // Held values are history, not fresh measurements for release decisions.
    constexpr bool measured() const
    {
        return selection == Selection::Ntc || selection == Selection::Gauge;
    }
};

// Apply only a verified active BMS adjustment to the nonparallel GKI value.
// Unavailable compensation supplies 0. No update to the MMS or hold history.
[[nodiscard]] constexpr bool gkiDeciC(Output chosen, int32_t compensationDeciC, int32_t &out)
{
    if (!chosen.measured() || chosen.reading.deciC <= invalidDeciC) return false;
    const int64_t t = chosen.reading.deciC;
    const int64_t adjusted = t < 250 ? t - compensationDeciC : t;
    if (adjusted <= invalidDeciC || adjusted > INT32_MAX) return false;
    out = int32_t(adjusted);
    return true;
}

class Selector {
    enum class Phase : uint8_t { Idle, Read, Waiting, Settle };
    Phase phase_ = Phase::Idle;
    uint8_t errors_ = 0;
    bool failed_ = false;
    bool stop_ = false;
    uint64_t deadline_ = 0;
    Reading previous_{};

    static constexpr bool abnormal(int32_t ntc, int32_t gauge)
    {
        return ntc >= 1000 || (ntc <= -300 && gauge >= -200);
    }
    static constexpr uint64_t after(uint64_t now, uint64_t delay)
    {
        return UINT64_MAX - now < delay ? UINT64_MAX : now + delay;
    }
public:
    // Single owner on the battery work loop. Reset the fault on an actual
    // charge-source change that reports wired or wireless power online.
    void onPowerChange(bool wired, bool wireless)
    {
        if (wired || wireless) failed_ = false;
    }
    constexpr bool failed() const { return failed_; }
    constexpr bool pending() const { return phase_ != Phase::Idle; }
    constexpr uint64_t deadlineUs() const { return deadline_; }

    // Run from a timer before deciding whether to request the next pair.
    // This models the short wait *after* each read. There can be a fourth
    // read even though three consecutive abnormal results suffice to latch.
    bool requestPair(uint64_t nowUs)
    {
        if (phase_ == Phase::Idle || phase_ == Phase::Waiting || nowUs < deadline_) return false;
        if (phase_ == Phase::Settle) {
            if (stop_) {
                if (errors_ >= 3) failed_ = true;
                phase_ = Phase::Idle;
                deadline_ = 0;
                return false;
            }
        }
        phase_ = Phase::Waiting;
        deadline_ = nowUs;
        return true;
    }

    // Use new samples taken at or after the requested time. Lost conversions
    // are not cool readings and must not cause a fault to clear.
    [[nodiscard]] bool supplyPair(Reading ntc, Reading gauge, uint64_t nowUs)
    {
        if (phase_ != Phase::Waiting || nowUs < deadline_ || ntc.source != Source::Subboard ||
            !gauge.gauge() || ntc.timeUs < deadline_ || gauge.timeUs < deadline_ ||
            ntc.timeUs > nowUs || gauge.timeUs > nowUs || gauge.deciC <= invalidDeciC)
            return false;
        const bool bad = abnormal(ntc.deciC, gauge.deciC);
        if (bad) ++errors_;
        stop_ = !bad || errors_ > 3;
        deadline_ = after(nowUs, 10000);
        phase_ = Phase::Settle;
        return true;
    }

    // Use for lost conversions. The next abnormal update starts a fresh
    // confirmation. Keep the previous fault state and sample timestamp.
    void cancelRecheck()
    {
        phase_ = Phase::Idle;
        deadline_ = 0;
    }

    // Called for the normal gauge update. Keep it separate from workqueue
    // rechecks: a recheck does not publish, replace or redate a good NTC.
    [[nodiscard]] Output update(Reading ntc, Reading gauge, uint64_t nowUs, uint64_t maxAgeUs)
    {
        if (!gauge.gauge() || !gauge.fresh(nowUs, maxAgeUs) ||
            gauge.deciC <= invalidDeciC) return {};
        if (failed_) return {Selection::Gauge, gauge};
        if (ntc.source != Source::Subboard || !ntc.fresh(nowUs, maxAgeUs)) return {};
        if (!abnormal(ntc.deciC, gauge.deciC)) {
            if (ntc.deciC <= invalidDeciC) return {};
            previous_ = ntc;
            return {Selection::Ntc, ntc};
        }
        if (!pending()) {
            phase_ = Phase::Read;
            deadline_ = after(nowUs, 100000);
            errors_ = 0;
            stop_ = false;
        }
        if (previous_.fresh(nowUs, maxAgeUs)) return {Selection::Held, previous_};
        return {Selection::Gauge, gauge};
    }
};
} // namespace infiniti_subboard

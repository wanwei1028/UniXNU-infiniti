// SPDX-License-Identifier: BSD-2-Clause-Patent
// PLK110 sensor arithmetic only. No sensor I/O, policy, or synthetic samples.
#pragma once
#include <stdint.h>

namespace infiniti_shell {

struct SurfaceReading {
    int32_t milliC;
    uint64_t timestampUs;
    bool valid;
};

// Order is the PLK110 Horae producer ABI. Supply a consistent snapshot from a
// verified producer, with timestamps on the same continuous clock as nowUs.
struct Surfaces {
    SurfaceReading front, frame, back;
};

// Equivalent to get_current_shell_temp() for complete samples. Extra freshness
// checks keep missing samples from looking cool. Output is unchanged on error.
// This value is independent of Android HAL skin, tempGear and charger policy.
[[nodiscard]] inline bool maximumMilliC(const Surfaces &s, uint64_t nowUs,
                                        uint64_t maxAgeUs, int32_t &out) {
    const auto fresh = [=](const SurfaceReading &r) {
        return r.valid && r.timestampUs <= nowUs && nowUs - r.timestampUs <= maxAgeUs;
    };
    if (!fresh(s.front) || !fresh(s.frame) || !fresh(s.back))
        return false;
    const int32_t pair = s.front.milliC > s.frame.milliC ? s.front.milliC : s.frame.milliC;
    out = pair > s.back.milliC ? pair : s.back.milliC;
    return true;
}

// Both PLK110 ADC5 Gen4 inputs select the PM7 100k calibration. Only
// the conversion arithmetic is shared. They are distinct physical channels.
struct Pm7NtcCurve {
    uint32_t ohms[168]; // NTCG104EF104, -40..127 C in steps of 1024 table units.
};
using Pmh0101Curve = Pm7NtcCurve;
struct Pmh0101Reading {
    int32_t zoneUnits;
};
struct SubboardReading {
    int32_t processed; // QTI IIO result before charger units are applied
    int32_t deciC;     // Normal-mode Oplus charger input, not a shell or gauge sample
};

namespace detail {
[[nodiscard]] inline bool decodePm7(uint32_t raw, const Pm7NtcCurve &curve,
                                    int32_t &processed) {
    constexpr uint32_t fullScale = 0xffff;
    if (raw >= fullScale)
        return false;
    const uint64_t resistance = uint64_t(raw) * 100000 / (fullScale - raw);
    const auto &r = curve.ohms;
    constexpr unsigned last = sizeof(r) / sizeof(r[0]) - 1;
    // Reject open/short and off-curve readings instead of interpreting a
    // clamped endpoint as measured temperature. Keep the resistance wide.
    if (r[last] == 0 || resistance > r[0] || resistance < r[last])
        return false;
    unsigned i = 0;
    for (unsigned j = 1; j <= last; ++j) {
        if (r[j] >= r[j - 1])
            return false;
        if (r[j] > resistance)
            i = j;
    }
    const uint64_t fraction = (r[i] - resistance) * 1024 / (r[i] - r[i + 1]);
    processed = (int32_t(i) - 40) * 1024 + int32_t(fraction);
    return true;
}

} // namespace detail

// PMH0101, bus 0, SID 1, AMUX1_THM. This is sys-therm-2.
[[nodiscard]] inline bool decodeSysTherm2(uint32_t virtualChannel, uint32_t raw,
                                          const Pmh0101Curve &curve, Pmh0101Reading &out) {
    return virtualChannel == 0x144 && detail::decodePm7(raw, curve, out.zoneUnits);
}

// PMIH010x, bus 1, SID 7, AMUX4_GPIO. Require the original channel
// and a successful IIO transaction. Reject ambiguous clamped endpoints
// when the original ADC code is unavailable.
[[nodiscard]] inline bool subboardFromProcessed(uint32_t virtualChannel, int32_t processed,
                                                SubboardReading &out) {
    if (virtualChannel != 0x274d || processed <= -40 * 1024 || processed >= 127 * 1024)
        return false;
    out = {processed, processed / 100};
    return true;
}

// Only feed this function a completed Gen4 conversion, never BATTMGR
// property 12, OPLUS_BATTERY_TEMP or an Android thermal-zone value.
[[nodiscard]] inline bool decodeSubboard(uint32_t virtualChannel, uint32_t raw,
                                         const Pm7NtcCurve &curve, SubboardReading &out) {
    int32_t processed;
    if (virtualChannel != 0x274d || !detail::decodePm7(raw, curve, processed))
        return false;
    // oplus_hal_adsp.c divides by 100, truncating toward zero. The
    // vendor PM7 table uses 1024 steps per C, not 1000. Keep both values.
    out = {processed, processed / 100};
    return true;
}

} // namespace infiniti_shell

// SPDX-License-Identifier: BSD-2-Clause-Patent
// PLK110 FDT: /soc/arbiter@c400000/spmi@c426000/pmk8850@0/rtc@6100.
// Linux rtc-pm8xxx.c pmk8350_regs and spmi-pmic-arb.c pmic_arb_offset_v8.
// No writes to the PMIC. The provider supplies observer reads only.
#pragma once
#include <stdint.h>

namespace infiniti_rtc {

struct Calibration {
    uint32_t raw, utc, validSeconds, check;
};

// CRC32 on little-endian words. Detect torn deployment inputs, not authenticity.
constexpr uint32_t checksum(uint32_t raw, uint32_t utc, uint32_t age)
{
    const uint32_t words[] = {raw, utc, age};
    uint32_t crc = ~0u;
    for (auto word : words) {
        crc ^= word;
        for (unsigned i = 0; i < 32; ++i) crc = (crc >> 1) ^ ((0u - (crc & 1u)) & 0xedb88320u);
    }
    return ~crc;
}

enum Result : uint32_t { Ok, BadInput, BadVersion, InvalidCount, NoChannel, Ambiguous,
                        ReadFailed, NotRunning, Torn, CounterReset, Expired, Range,
                        ReadDenied, ReadDropped, ReadTimeout };

constexpr Result valid(const Calibration &a)
{
    return a.raw && a.raw != UINT32_MAX && a.utc >= 1577836800u && a.utc < UINT32_MAX &&
        a.validSeconds && a.validSeconds <= 86400u && a.check == checksum(a.raw, a.utc, a.validSeconds)
        ? Ok : BadInput;
}

// PMIC arbiter v8, EE0, bus 0. A PPID may be present under multiple APIDs.
// Follow OnePlusOSS SM8850 4f5102fd drivers/spmi/spmi-pmic-arb.c
// _pmic_arb_read_apid_map and upstream pmic_arb_offset_v8. The first mapping
// is readable via the observer. Every local owner replaces that mapping.
// Interrupt routing is separate. Never submit commands to a writer channel.
template<class ReadMap, class ReadOwner>
Result select(uint32_t version, uint32_t features, ReadMap map, ReadOwner owner, uint32_t &apid)
{
    if (version < 0x80000000u || version >= 0x80050000u) return BadVersion;
    const uint32_t n = features & 0x1fffu;
    if (!n || n > 0x8000u / 4u || features == UINT32_MAX) return InvalidCount;
    uint32_t chosen = n;
    for (uint32_t i = 0; i < n; ++i) {
        const uint32_t id = map(i);
        if ((id & 0x1fffu) != 0x61u) continue;
        const uint32_t ee = owner(i);
        if (ee == UINT32_MAX) return ReadFailed;
        if (chosen == n || (ee & 7u) == 0) chosen = i;
    }
    if (chosen == n) return NoChannel;
    apid = chosen;
    return Ok;
}

// Linux rtc-pm8xxx.c pm8xxx_rtc_read_raw uses one four-byte transfer
// for the counter. Check a second independent word, so comparing a repeated
// low byte cannot bless a mixed upper byte from another sample.
enum class Register : uint8_t { Control = 0x46, Seconds = 0x48 };

template<class Read>
Result counter(Read read, uint32_t &raw)
{
    uint32_t control = 0;
    auto rc = read(Register::Control, control);
    if (rc != Ok) return rc;
    if (!(control & 0x80)) return NotRunning;
    uint32_t previous = 0;
    for (unsigned i = 0; i < 4; ++i) {
        uint32_t next = 0;
        rc = read(Register::Seconds, next);
        if (rc != Ok) return rc;
        if (!next || next == UINT32_MAX) return Range;
        if (i && next >= previous && next - previous <= 1) {
            raw = next;
            return Ok;
        }
        previous = next;
    }
    return Torn;
}

// Validate before touching hardware. The UTC anchor is sampled on the same unit using
// its normal Android wall clock, never inferred from the raw counter's 1970 calendar.
constexpr Result convert(const Calibration &a, uint32_t raw, uint64_t &utc)
{
    if (valid(a) != Ok) return BadInput;
    if (raw < a.raw) return CounterReset;
    if (!raw || raw == UINT32_MAX) return Range;
    const uint32_t age = raw - a.raw;
    if (!age || age > a.validSeconds) return Expired;
    const uint64_t now = uint64_t(a.utc) + age;
    if (now > UINT32_MAX) return Range;
    utc = now;
    return Ok;
}

} // namespace infiniti_rtc

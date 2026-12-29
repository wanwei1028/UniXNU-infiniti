// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdint.h>

// PLK110 PMK8850 ADC5 Gen4 immediate conversion. See the handset DT at
// pmk8850@0/vadc@9000/{pmih010x_wls_therm,subboard_temp_adc} and the stock
// qcom-spmi-adc5-gen3.c adc5_gen3_{configure,do_conversion,isr}.
// This file owns no MMIO mappings and never requests pin or rail changes.
namespace InfinitiSubboardVadc {

struct Claim {
    uint8_t bus, sid, peripheral, ownerEE;
    bool writable, exclusive, powered, pinReady;
};

// begin acquires the complete transaction, including ACK and final checks.
// The caller must revalidate the selected APID's HLOS write ownership and
// hold power, pin state and exclusive access until end. An unsuccessful
// begin releases its own resources. A quarantined SDAM must stay offline
// until the platform can independently re-establish clean hardware state.
// All callbacks run in a sleepable context. read/write succeed only on a
// complete transfer and must be restricted to the selected SDAM0.
struct Ops {
    void *ctx;
    bool (*begin)(void *, Claim *);
    void (*end)(void *, bool quarantine);
    bool (*read)(void *, uint8_t reg, uint8_t *data, uint32_t n);
    bool (*write)(void *, uint8_t reg, const uint8_t *data, uint32_t n);
    void (*delayUs)(void *, uint32_t);
};

enum class Result : uint8_t {
    Ok = 0, BadArgument, Unavailable, WrongTarget, NotOwner, NotExclusive,
    NoPower, PinNotReady, ReadFailed, Busy, Pending, Fault, ConfigFailed,
    ConfigMismatch, TriggerFailed, Timeout, AckFailed, InvalidCode
};

// Diagnostic job numbers are private and one-based. Zero is reserved
// for the primary subboard job. No generic SID/AMUX interface.
constexpr unsigned diagnosticCount = 5;
constexpr uint16_t diagnosticChannel(unsigned point)
{
    switch (point) {
        case 1: return 0x144; // sys-therm-2, skin
        case 2: return 0x146; // sys-therm-4, WLAN
        case 3: return 0x147; // sys-therm-5, PA1
        case 4: return 0x148; // board_temp
        case 5: return 0x145; // sys-therm-3, camera flash
        default: return 0;
    }
}

namespace detail {
constexpr uint8_t HS = 0x45, STATUS1 = 0x46, TM_EN = 0x47, EOC = 0x4a;
constexpr uint8_t EOC_CLR = 0x4b, SID = 0x4f, PERPH_CH = 0x50;
constexpr uint8_t DATA0 = 0x5c, CONV_ERROR = 0x6e, REQ = 0xe5;
// Fixed PLK110 bindings only. All use the same Gen4 ratio, settling
// delay and 100k pull-up. Never accept caller-selected bus/AMUX values.
constexpr uint16_t subboard = 0x274d;


inline bool get(const Ops &o, uint8_t reg, uint8_t &value)
{
    return o.read(o.ctx, reg, &value, 1);
}

inline Result idle(const Ops &o)
{
    for (unsigned i = 0; i < 150; ++i) {
        uint8_t hs = 0, req = 0;
        if (!get(o, HS, hs)) return Result::ReadFailed;
        if (hs == 1) {
            if (!get(o, REQ, req)) return Result::ReadFailed;
            if (req == 0) return Result::Ok;
        }
        o.delayUs(o.ctx, 100);
    }
    return Result::Busy;
}

// Do not clear a previous result or any thermal monitor's status. Other
// slots may be armed, but slot 0 must be reserved for immediate requests.
inline Result quiet(const Ops &o)
{
    uint8_t tm = 0, st = 0, err = 0, eoc = 0;
    if (!get(o, TM_EN, tm) || !get(o, STATUS1, st) ||
        !get(o, CONV_ERROR, err) || !get(o, EOC, eoc)) return Result::ReadFailed;
    if ((st & 0x80u) || err) return Result::Fault;
    if ((tm & 1u) || st || eoc) return Result::Pending;
    return Result::Ok;
}

inline Result waitForEoc(const Ops &o)
{
    // Stock has 10 x 50 ms completion windows and an EOC polling fallback.
    // Poll more often on the first window since no Linux IRQ is installed.
    for (unsigned i = 0; i < 500; ++i) {
        o.delayUs(o.ctx, 1000);
        uint8_t eoc = 0, st = 0, err = 0;
        if (!get(o, EOC, eoc) || !get(o, STATUS1, st) ||
            !get(o, CONV_ERROR, err)) return Result::ReadFailed;
        if ((st & 0x80u) || err) return Result::Fault;
        if ((eoc & 0xfeu) || (st & 0xfeu)) return Result::Pending;
        if (eoc == 1 && st == 1) return Result::Ok;
    }
    return Result::Timeout;
}

inline Result convert(const Ops &o, const Claim &claim, bool &quarantine, uint16_t &value,
                      unsigned point)
{
    const uint16_t channel = point ? diagnosticChannel(point) : subboard;
    if (!channel) return Result::BadArgument;
    // The SID, bus and AMUX are selected behind the same SDAM0 controller.
    if (claim.bus != 0 || claim.sid != 0 || claim.peripheral != 0x90) return Result::WrongTarget;
    if (!claim.writable || claim.ownerEE != 0) return Result::NotOwner;
    if (!claim.exclusive) return Result::NotExclusive;
    if (!claim.powered) return Result::NoPower;
    if (!claim.pinReady) return Result::PinNotReady;

    Result rc = idle(o);
    if (rc != Result::Ok) return rc;
    rc = quiet(o);
    if (rc != Result::Ok) return rc;

    uint8_t cfg[7] = {};
    if (!o.read(o.ctx, SID, cfg, sizeof(cfg))) return Result::ReadFailed;
    if (cfg[1] & 0x80u) return Result::Pending;
    cfg[0] = uint8_t(channel >> 8);                  // bus 1/SID 7 or bus 0/SID 1
    cfg[1] = 0x80;                                  // immediate slot 0
    cfg[2] = 1;                                     // TIME_IMMEDIATE
    cfg[3] = uint8_t((cfg[3] & 0xc3u) | 0x14u);     // ratiometric, Gen4 index 1 (340)
    cfg[4] = uint8_t((cfg[4] & 0x78u) | 0x80u);     // one sample
    cfg[5] = uint8_t(channel & 0xffu);              // AMUX4_GPIO or AMUX1..5_THM
    cfg[6] = uint8_t((cfg[6] & 0xf0u) | 2u);        // 200 us

    // Partial or ambiguous writes cannot safely be undone by retransmission.
    quarantine = true;
    if (!o.write(o.ctx, SID, cfg, sizeof(cfg))) return Result::ConfigFailed;
    uint8_t staged[7] = {};
    if (!o.read(o.ctx, SID, staged, sizeof(staged))) return Result::ReadFailed;
    for (unsigned i = 0; i < sizeof(cfg); ++i)
        if (staged[i] != cfg[i]) return Result::ConfigMismatch;
    const uint8_t one = 1, zero = 0;
    if (!o.write(o.ctx, REQ, &one, 1)) return Result::TriggerFailed;
    rc = waitForEoc(o);
    if (rc != Result::Ok) return rc;
    rc = idle(o);
    if (rc != Result::Ok) return rc;

    // A concurrent producer must never be acknowledged as our own.
    if (!o.read(o.ctx, SID, staged, sizeof(staged))) return Result::ReadFailed;
    if (staged[0] != cfg[0] || (staged[1] & 0x7fu) != 0 || staged[5] != cfg[5])
        return Result::ConfigMismatch;
    uint8_t result[2] = {};
    if (!o.read(o.ctx, DATA0, result, sizeof(result))) return Result::ReadFailed;

    // ACK channel 0 only. PERPH_CH=0 makes the last REQ a status clear.
    if (!o.write(o.ctx, EOC_CLR, &one, 1) ||
        !o.write(o.ctx, PERPH_CH, &zero, 1) ||
        !o.write(o.ctx, REQ, &one, 1)) return Result::AckFailed;
    if (idle(o) != Result::Ok || quiet(o) != Result::Ok) return Result::AckFailed;
    quarantine = false;
    // Gen4 0x8000 is a legitimate thermistor code. Reject both rails.
    const uint16_t code = uint16_t(result[0] | (uint16_t(result[1]) << 8));
    if (code == 0 || code == 0xffffu) return Result::InvalidCode;
    value = code;
    return Result::Ok;
}

// On any failure *raw is unchanged. The caller must invalidate freshness.
inline Result sampleChannel(const Ops &ops, uint16_t *raw, unsigned point)
{
    if (point && !diagnosticChannel(point)) return Result::BadArgument;
    if (!raw || !ops.begin || !ops.end || !ops.read || !ops.write || !ops.delayUs)
        return Result::BadArgument;
    Claim claim{0xff, 0xff, 0xff, 0xff, false, false, false, false};
    if (!ops.begin(ops.ctx, &claim)) return Result::Unavailable;
    bool quarantine = false;
    uint16_t value = 0;
    const Result rc = convert(ops, claim, quarantine, value, point);
    ops.end(ops.ctx, quarantine);
    if (rc == Result::Ok) *raw = value;
    return rc;
}

} // namespace detail

inline Result sample(const Ops &ops, uint16_t *raw) {
    return detail::sampleChannel(ops, raw, 0);
}

// Immediate measurement only. Do not touch the Android ADC-TM slots.
inline Result sampleDiagnostic(const Ops &ops, unsigned point, uint16_t *raw) {
    if (!diagnosticChannel(point)) return Result::BadArgument;
    return detail::sampleChannel(ops, raw, point);
}
inline Result sampleSysTherm2(const Ops &ops, uint16_t *raw) {
    return sampleDiagnostic(ops, 1, raw);
}

} // namespace InfinitiSubboardVadc

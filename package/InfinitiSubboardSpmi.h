// SPDX-License-Identifier: BSD-2-Clause-Patent
// PLK110 only. The immediate converter is PMK8850 SDAM0 on SPMI bus 0.
// PMIH010x GPIO12 on bus 1 is checked by observer only. No pin/rail setup.
#pragma once

#include "InfinitiSubboardVadc.h"
#if __has_include("Sm8850SpmiV8.h")
#include "Sm8850SpmiV8.h"
#else
#include "../spmi/Sm8850SpmiV8.h"
#endif
#if defined(KERNEL)
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOLib.h>
#endif

namespace InfinitiSubboardSpmi {
using Result = InfinitiSubboardVadc::Result;

// acquire must establish PLK110 routing and hold power, inhibit suspend,
// reserve PMIH010x GPIO12 against reconfiguration and exclude other users
// of SDAM0 (including IRQ/ack users) until release. valid is non-blocking.
// The local gate only serializes users of this adapter. A GPIO observation,
// an APID, or an Android interrupt count alone cannot provide this lease.
struct Lease {
    void *ctx;
    bool (*acquire)(void *);
    bool (*valid)(void *);
    void (*release)(void *, bool quarantine);
};

namespace detail {
using Region = Sm8850SpmiV8Region;
using Channel = Sm8850SpmiV8Channel;

#if defined(KERNEL)
struct Window {
    IOMemoryMap *map;
    volatile uint8_t *va;
    uint32_t start, bytes;

    bool open(uint64_t base, uint32_t offset, uint32_t size) {
        auto *memory = IODeviceMemory::withRange(base + offset, size);
        map = memory ? memory->map(kIOMapAnywhere | kIOMapInhibitCache) : nullptr;
        OSSafeReleaseNULL(memory);
        va = map ? reinterpret_cast<volatile uint8_t *>(map->getVirtualAddress()) : nullptr;
        start = offset;
        bytes = size;
        return va && map->getLength() >= size;
    }
    void close() {
        OSSafeReleaseNULL(map);
        va = nullptr;
    }
    volatile uint32_t *at(uint32_t offset) const {
        if (!va || bytes < 4u || (offset & 3u) || offset < start || offset - start > bytes - 4u)
            return nullptr;
        return reinterpret_cast<volatile uint32_t *>(va + (offset - start));
    }
};

struct KernelBank {
    Window region[SM8850_SPMI_REGION_CHNLS + 1];
    bool open() {
        return region[SM8850_SPMI_REGION_CORE].open(SM8850_SPMI_V8_CORE_BASE, 0, 12) &&
               region[SM8850_SPMI_REGION_CHNL_MAP].open(SM8850_SPMI_V8_CHNL_MAP_BASE, 0,
                                                        SM8850_SPMI_V8_CHNL_MAP_SIZE) &&
               region[SM8850_SPMI_REGION_CNFG_BUS0].open(SM8850_SPMI_V8_CNFG_BUS0_BASE, 0,
                                                         SM8850_SPMI_V8_CNFG_BUS0_SIZE) &&
               region[SM8850_SPMI_REGION_CNFG_BUS1].open(SM8850_SPMI_V8_CNFG_BUS1_BASE, 0,
                                                         SM8850_SPMI_V8_CNFG_BUS1_SIZE);
    }
    bool select(uint16_t apid, bool writer) {
        auto &observer = region[SM8850_SPMI_REGION_OBSRVR];
        observer.close();
        const uint32_t ro = sm8850_spmi_v8_obsrvr_offset(SM8850_SPMI_V8_APPS_EE, apid);
        const uint32_t rw = sm8850_spmi_v8_chnl_offset(apid);
        return observer.open(SM8850_SPMI_V8_OBSRVR_BASE, ro, SM8850_SPMI_V8_OBSRVR_CH_STRIDE) &&
               (!writer || region[SM8850_SPMI_REGION_CHNLS].open(SM8850_SPMI_V8_CHNLS_BASE, rw, 24));
    }
    void close() {
        for (auto &w : region) w.close();
    }
    uint32_t read(Region id, uint32_t off) const {
        auto *p = region[id].at(off);
        return p ? *p : UINT32_MAX;
    }
    bool write(Region id, uint32_t off, uint32_t value) {
        auto *p = region[id].at(off);
        if (!p) return false;
        *p = value;
        __asm__ volatile("dsb sy" ::: "memory");
        return true;
    }
    void delay(uint32_t us) {
        if (us >= 1000) IOSleep(us / 1000);
        if (us % 1000) IODelay(us % 1000);
    }
};
#endif

// Sm8850SpmiV8 handles discovery, packing and timeouts. The callbacks
// revalidate the selected PPID/owner before each command, including retries.
template <class Bank>
struct Transport {
    Bank &bank;
    const Lease &lease;
    const unsigned point;
    Sm8850SpmiV8 arb;
    Channel selected;
    bool failed, quarantine;
    uint8_t original[7];
    bool captured;
    unsigned sdamMappings, pinMappings;
    Channel pin;

    bool valid() {
        if (failed || !lease.valid(lease.ctx)) failed = true;
        return !failed;
    }
    bool mapped(const Channel &c) {
        if (!valid() || !c.valid || !c.writable ||
            c.owner_ee != SM8850_SPMI_V8_APPS_EE) return false;
        const auto owner = c.bus_id ? SM8850_SPMI_REGION_CNFG_BUS1
                                    : SM8850_SPMI_REGION_CNFG_BUS0;
        return bank.read(SM8850_SPMI_REGION_CHNL_MAP, c.apid * 4u) == c.raw_map &&
               (bank.read(owner, c.local_index * 4u) & SM8850_SPMI_V8_OWNER_EE_MASK)
                   == SM8850_SPMI_V8_APPS_EE && valid();
    }
    bool owned() {
        return mapped(selected) && (!pin.valid || mapped(pin));
    }
    static Transport &self(void *p) { return *static_cast<Transport *>(p); }

    static uint32_t read32(void *p, Region r, uint32_t off) {
        auto &s = self(p);
        if (!s.valid()) return UINT32_MAX;
        if ((r == SM8850_SPMI_REGION_OBSRVR || r == SM8850_SPMI_REGION_CHNLS) && !s.owned()) {
            s.failed = true;
            return UINT32_MAX;
        }
        uint32_t v = s.bank.read(r, off);
        // v8 can assign the same PPID to multiple EEs. Reject ambiguous
        // SDAM and pin ownership even if one result is ours.
        if (r == SM8850_SPMI_REGION_CHNL_MAP) {
            if (off < s.arb.bus0_count * 4u) {
                if ((v & SM8850_SPMI_V8_PPID_MASK_13) == 0x90) ++s.sdamMappings;
            } else if ((v & SM8850_SPMI_V8_PPID_MASK_12) == 0x793) {
                ++s.pinMappings;
            }
        }
        // An ambiguous SDAM write must not be replayed by the C transport.
        if (r == SM8850_SPMI_REGION_CHNLS && (v & SM8850_SPMI_V8_STATUS_DROPPED))
            v |= SM8850_SPMI_V8_STATUS_FAILURE;
        return v;
    }
    static void write32(void *p, Region r, uint32_t off, uint32_t value) {
        auto &s = self(p);
        const bool permitted = r == SM8850_SPMI_REGION_OBSRVR ||
            (r == SM8850_SPMI_REGION_CHNLS && s.selected.bus_id == 0 &&
             s.selected.ppid12 == 0x90);
        if (!permitted || !s.owned() || !s.bank.write(r, off, value)) s.failed = true;
    }
    static void delay(void *p, uint32_t us) {
        auto &s = self(p);
        if (s.valid()) s.bank.delay(us);
    }
    static bool begin(void *p, InfinitiSubboardVadc::Claim *out) {
        auto &s = self(p);
        if (!s.owned()) return false;
        const auto &c = s.selected;
        *out = {c.bus_id, c.sid, c.periph, c.owner_ee, c.writable, true, true, true};
        return true;
    }
    static void end(void *p, bool isolate) { self(p).quarantine = isolate; }

    static bool read(void *p, uint8_t reg, uint8_t *data, uint32_t n) {
        auto &s = self(p);
        const bool allowed = (n == 1 && (reg == 0x45 || reg == 0xe5 || reg == 0x46 ||
                                         reg == 0x47 || reg == 0x4a || reg == 0x6e)) ||
                             (reg == 0x4f && n == 7) || (reg == 0x5c && n == 2);
        if (!allowed || !data || !s.owned() ||
            sm8850_spmi_v8_read(&s.arb, &s.selected, reg, data, n) != SM8850_SPMI_OK ||
            !s.owned()) return false;
        if (reg == 0x4f && !s.captured) {
            for (unsigned i = 0; i < 7; ++i) s.original[i] = data[i];
            s.captured = true;
        }
        return true;
    }
    static bool write(void *p, uint8_t reg, const uint8_t *data, uint32_t n) {
        auto &s = self(p);
        if (!data || !s.captured) return false;
        const bool command = n == 1 && (((reg == 0xe5 || reg == 0x4b) && data[0] == 1) ||
                                       (reg == 0x50 && data[0] == 0));
        const uint16_t channel = s.point ? InfinitiSubboardVadc::diagnosticChannel(s.point)
                                         : InfinitiSubboardVadc::detail::subboard;
        if (!channel) return false;
        const bool config = reg == 0x4f && n == 7 && data[0] == uint8_t(channel >> 8) &&
            data[1] == 0x80 &&
            data[2] == 1 && data[3] == ((s.original[3] & 0xc3) | 0x14) &&
            data[4] == ((s.original[4] & 0x78) | 0x80) && data[5] == uint8_t(channel) &&
            data[6] == ((s.original[6] & 0xf0) | 2);
        return (config || command) && s.owned() &&
            sm8850_spmi_v8_write(&s.arb, &s.selected, reg, data, n) == SM8850_SPMI_OK &&
            s.owned();
    }

    Result run(uint16_t &code) {
        const Sm8850SpmiV8Ops ops{read32, write32, delay, nullptr, nullptr};
        if (!valid() || !bank.open() || sm8850_spmi_v8_init(&arb, &ops, this,
            SM8850_SPMI_V8_APPS_EE) != SM8850_SPMI_OK) return Result::Unavailable;
        Channel sdam{};
        if (sm8850_spmi_v8_find_channel(&arb, 0, 0, 0x90, &sdam) != SM8850_SPMI_OK ||
            sdamMappings != 1 || !sdam.writable || !sdam.irq_owner || sdam.apid >= arb.bus0_count) return Result::NotOwner;
        // pinctrl@8800 + (12 - 1) * 0x100. Require the bus-1 mapping,
        // never the legacy bus-0 tagged fallback. No writer for this APID.
        if (sm8850_spmi_v8_find_channel(&arb, 1, 7, 0x93, &selected) != SM8850_SPMI_OK ||
            pinMappings != 1 || selected.apid < arb.bus0_count || !owned() ||
            !bank.select(selected.apid, false))
            return Result::PinNotReady;
        uint8_t en = 0, pull = 0;
        if (sm8850_spmi_v8_read_u8(&arb, &selected, 0x46, &en) != SM8850_SPMI_OK ||
            sm8850_spmi_v8_read_u8(&arb, &selected, 0x42, &pull) != SM8850_SPMI_OK ||
            (en & 0x80) || (pull & 7) != 5 || !owned()) return Result::PinNotReady;
        pin = selected; // retain and revalidate the pin route during conversion
        selected = sdam;
        if (!owned() || !bank.select(selected.apid, true)) return Result::Unavailable;
        const InfinitiSubboardVadc::Ops io{this, begin, end, read, write, delay};
        if (point) return InfinitiSubboardVadc::sampleDiagnostic(io, point, &code);
        return InfinitiSubboardVadc::sample(io, &code);
    }
};

// One gate for all callers and translation units. Never hold a spin lock
// while polling. An uncertain conversion remains offline for this boot.
inline uint32_t gate = 0;
template <class Bank>
inline Result sampleWith(Bank &bank, const Lease &lease, uint16_t *raw, unsigned point = 0) {
    if (!raw || (point && !InfinitiSubboardVadc::diagnosticChannel(point)))
        return Result::BadArgument;
    if (!lease.acquire || !lease.valid || !lease.release) return Result::Unavailable;
    uint32_t expected = 0;
    if (!__atomic_compare_exchange_n(&gate, &expected, 1u, false, __ATOMIC_ACQUIRE,
                                    __ATOMIC_RELAXED))
        return expected == 1 ? Result::Busy : Result::Unavailable;
    Transport<Bank> io{bank, lease, point, {}, {}, false, false, {}, false, 0, 0, {}};
    Result rc = Result::Unavailable;
    uint16_t code = 0;
    if (lease.acquire(lease.ctx)) {
        rc = io.run(code);
        bank.close();
        lease.release(lease.ctx, io.quarantine);
    }
    __atomic_store_n(&gate, io.quarantine ? 2u : 0u, __ATOMIC_RELEASE);
    if (rc == Result::Ok) *raw = code;
    return rc;
}
} // namespace detail

// Sleepable worker only. Leave the output unchanged on failure.
inline Result sample(const Lease &lease, uint16_t *raw) {
#if defined(KERNEL)
    detail::KernelBank bank{};
    return detail::sampleWith(bank, lease, raw);
#else
    (void)lease;
    return raw ? Result::Unavailable : Result::BadArgument;
#endif
}

// Independent PMH0101 measurement. Same lease, gate, pin checks,
// APPS ownership, fail-stop policy and slot 0 only. No hardware TM writes.
inline Result sampleDiagnostic(const Lease &lease, unsigned point, uint16_t *raw) {
    if (!InfinitiSubboardVadc::diagnosticChannel(point)) return Result::BadArgument;
#if defined(KERNEL)
    detail::KernelBank bank{};
    return detail::sampleWith(bank, lease, raw, point);
#else
    (void)lease;
    return raw ? Result::Unavailable : Result::BadArgument;
#endif
}
inline Result sampleSysTherm2(const Lease &lease, uint16_t *raw) {
    return sampleDiagnostic(lease, 1, raw);
}
} // namespace InfinitiSubboardSpmi

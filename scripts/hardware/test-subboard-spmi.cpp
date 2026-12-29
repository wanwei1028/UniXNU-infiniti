// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host-only simulation. Link the real Sm8850SpmiV8.c transport.
#include "InfinitiSubboardSpmi.h"
#include <cassert>
#include <cstdio>
#include <thread>

namespace s = InfinitiSubboardSpmi;
using s::Result;
using Region = Sm8850SpmiV8Region;

struct Bank {
    enum Fault { None, Acquire, Expired, Open, Version, ZeroCount, Missing, Owner, BadOwner, Duplicate, NoIrq,
                 PinOwner, PinBus, PinDuplicate, PinRetarget, PinEnabled, PinPull, WriterMapping, Pending, Revoked,
                 MapChanged, Denied, Dropped, Timeout, SleepLoss, Parallel } fault;
    uint16_t apid = 4;
    uint8_t adc[256]{};
    uint32_t first = 0, second = 0, r0 = 0, r1 = 0, status = 1;
    unsigned int acquire = 0, release = 0, opened = 0, closed = 0;
    unsigned int commands = 0, writer = 0, commits = 0, waits = 0;
    bool held = false, isolated = false, lost = false, change = false;
    bool onPin = false;
    unsigned point = 0;
    explicit Bank(Fault fault = None) : fault(fault) {
        adc[0x45] = 1;
        adc[0x47] = fault == Pending ? 1 : 4; // TM slot 2 may already be armed
        adc[0x52] = 0xcf;
        adc[0x53] = 0x5c;
        adc[0x55] = 0xc1;
    }
    static Bank &bank(void *p) { return *static_cast<Bank *>(p); }
    s::Lease lease() {
        return {this,
            [](void *p) {
                auto &b = bank(p);
                assert(!b.held);
                ++b.acquire;
                b.held = b.fault != Acquire;
                return b.held;
            },
            [](void *p) {
                auto &b = bank(p);
                return b.held && b.fault != Expired && !b.lost;
            },
            [](void *p, bool quarantine) {
                auto &b = bank(p);
                assert(b.held && b.closed == b.release + 1);
                ++b.release;
                b.isolated = quarantine;
                b.held = false;
            }};
    }
    bool open() {
        assert(held);
        ++opened;
        return fault != Open;
    }
    void close() { assert(held); ++closed; }
    bool select(uint16_t id, bool write) {
        assert(held && !lost && id == (write ? apid : 8));
        onPin = !write;
        return !write || fault != WriterMapping;
    }
    uint32_t read(Region id, uint32_t off) {
        assert(held && !lost && !(off & 3));
        switch (id) {
        case SM8850_SPMI_REGION_CORE:
            if (!off) return fault == Version ? 0x70000000 : 0x80000000;
            return off == 4 ? (fault == ZeroCount ? 0 : 6) : 4;
        case SM8850_SPMI_REGION_CHNL_MAP:
            if (off == 4 && fault == Duplicate) return 0x80000090; // foreign IRQ owner
            if (off == apid * 4u) return fault == Missing || change ? 0x91 :
                                       (fault == NoIrq ? 0x90 : 0x80000090);
            if (off == 12 && fault == PinBus) return 0x1793;
            if (off == 32 && fault != PinBus)
                return fault == PinRetarget && writer ? 0x1794 : 0x1793;
            if (off == 36 && fault == PinDuplicate) return 0x793;
            return 0;
        case SM8850_SPMI_REGION_CNFG_BUS0:
            return off == 4 || fault == Owner ? 2 : fault == BadOwner ? UINT32_MAX : 0;
        case SM8850_SPMI_REGION_CNFG_BUS1: return fault == PinOwner || off == 12 ? 2 : 0;
        case SM8850_SPMI_REGION_CHNLS:
            assert(!onPin && off == apid * 0x200u + 8);
            return status;
        case SM8850_SPMI_REGION_OBSRVR:
            off -= (onPin ? 8 : apid) * 0x20;
            assert(off == 8 || off == 0x18 || off == 0x1c);
            return off == 8 ? 1 : (off == 0x18 ? r0 : r1);
        }
        assert(false);
        return 0;
    }
    bool write(Region id, uint32_t off, uint32_t v) {
        assert(held && !lost && !change);
        ++commands;
        if (id == SM8850_SPMI_REGION_OBSRVR) {
            assert(off == (onPin ? 8u : apid) * 0x20 && (v >> 27) == 1);
            unsigned reg = (v >> 4) & 0xff, n = (v & 7) + 1;
            r0 = r1 = 0;
            if (onPin) {
                assert(n == 1 && (reg == 0x42 || reg == 0x46));
                if (reg == 0x42) r0 = fault == PinPull ? 4 : 5;
                if (reg == 0x46) r0 = fault == PinEnabled ? 0x80 : 0;
                return true;
            }
            assert(reg + n <= 256);
            for (unsigned i = 0; i < n; ++i)
                (i < 4 ? r0 : r1) |= uint32_t(adc[reg + i]) << (8 * (i & 3));
            return true;
        }
        assert(id == SM8850_SPMI_REGION_CHNLS && !onPin);
        off -= apid * 0x200u;
        ++writer;
        if (off == 0x10) {
            first = v;
            if (fault == Revoked) lost = true;
            if (fault == MapChanged) change = true;
        } else if (off == 0x14) {
            second = v;
        } else {
            assert(!off && !(v >> 27));
            static const unsigned sequence[]{0x4f6,0xe50,0x4b0,0x500,0xe50};
            assert(commits < 5 && v == sequence[commits]);
            ++commits;
            if (fault == Dropped) { status = 9; return true; }
            if (fault == Denied) { status = 5; return true; }
            if (v == 0x4f6) {
                static constexpr uint32_t configs[] = {
                    0xc24dd8, 0xc244d8, 0xc246d8, 0xc247d8, 0xc248d8, 0xc245d8
                };
                if (point) assert(first == 0xd7018001 && second == configs[point]);
                else assert(first == 0xd7018027 && second == 0xc24dd8);
                for (unsigned i = 0; i < 7; ++i)
                    adc[0x4f + i] = uint8_t((i < 4 ? first : second) >> (8 * (i & 3)));
            } else if (v == 0xe50 && adc[0x50]) {
                assert(first == 1);
                adc[0x5c] = 0x33;
                adc[0x5d] = 0x87;
                adc[0x46] = adc[0x4a] = fault == Timeout ? 0 : 1;
            } else if (v == 0x500) {
                assert(first == 0);
                adc[0x50] = 0;
            } else {
                assert(first == 1);
                adc[0x46] = adc[0x4a] = 0;
            }
        }
        return true;
    }
    void delay(uint32_t us) {
        assert(held && !lost);
        if (us != 1000) return;
        ++waits;
        if (fault == SleepLoss) lost = true;
        if (fault == Parallel) {
            std::thread rival([] {
                Bank other;
                uint16_t code = 0;
                assert(s::detail::sampleWith(other, other.lease(), &code) == Result::Busy);
                assert(!other.acquire && !other.opened);
            });
            rival.join();
        }
    }
};

static void checkOne(unsigned point, Bank::Fault fault, Result rc, unsigned commits, bool quarantine = false) {
    s::detail::gate = 0; // simulate cold boot between independent tests
    Bank b(fault);
    b.point = point;
    uint16_t code = 0xabcd;
    assert((s::detail::sampleWith(b, b.lease(), &code, point) == rc));
    assert(code == (rc == Result::Ok ? 0x8733 : 0xabcd));
    assert(!b.held && b.acquire == 1 && b.release == (fault != Bank::Acquire));
    assert(b.commits == commits && b.isolated == quarantine);
    if (!commits && !quarantine) assert(b.writer == 0);
    if (fault == Bank::Acquire || fault == Bank::Expired) assert(!b.opened);
    if (fault == Bank::Timeout) assert(b.waits == 500);
    if (quarantine) {
        assert(s::detail::sampleWith(b, b.lease(), &code) == Result::Unavailable);
        assert((s::detail::sampleWith(b, b.lease(), &code, 1) == Result::Unavailable));
        assert(b.acquire == 1);
    }
}
static void check(Bank::Fault fault, Result rc, unsigned commits, bool quarantine = false) {
    for (unsigned point = 0; point <= 5; ++point)
        checkOne(point, fault, rc, commits, quarantine);
}
int main() {
    Bank b;
    uint16_t code = 0x1234;
    assert(s::detail::sampleWith(b, {}, &code) == Result::Unavailable);
    assert(s::detail::sampleWith(b, b.lease(), nullptr) == Result::BadArgument);
    for (auto point : {6u, 0x144u, 0x274du, UINT32_MAX}) {
        assert(s::detail::sampleWith(b, b.lease(), &code, point) == Result::BadArgument);
        assert(s::sampleDiagnostic(b.lease(), point, &code) == Result::BadArgument);
    }
    assert(s::sampleDiagnostic(b.lease(), 0, &code) == Result::BadArgument);
    assert(!b.acquire && !b.commands && code == 0x1234);
    check(Bank::None, Result::Ok, 5);
    check(Bank::Parallel, Result::Ok, 5);
    for (auto f : {Bank::Acquire, Bank::Expired, Bank::Open, Bank::Version, Bank::ZeroCount,
                   Bank::WriterMapping}) check(f, Result::Unavailable, 0);
    for (auto f : {Bank::Missing, Bank::Owner, Bank::BadOwner, Bank::Duplicate, Bank::NoIrq}) check(f, Result::NotOwner, 0);
    for (auto f : {Bank::PinEnabled, Bank::PinPull, Bank::PinOwner, Bank::PinBus, Bank::PinDuplicate})
        check(f, Result::PinNotReady, 0);
    check(Bank::Pending, Result::Pending, 0);
    check(Bank::PinRetarget, Result::ConfigFailed, 0, true);
    check(Bank::Revoked, Result::ConfigFailed, 0, true);
    check(Bank::MapChanged, Result::ConfigFailed, 0, true);
    check(Bank::Denied, Result::ConfigFailed, 1, true);
    check(Bank::Dropped, Result::ConfigFailed, 1, true);
    check(Bank::Timeout, Result::Timeout, 2, true);
    check(Bank::SleepLoss, Result::ReadFailed, 2, true);
    std::puts("PASS: PLK110 VADC/SPMI 0x274d + 0x144..148 including shared quarantine, real v8 C driver, simulated MMIO");
}

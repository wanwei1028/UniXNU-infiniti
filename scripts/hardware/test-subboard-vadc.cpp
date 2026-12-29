// SPDX-License-Identifier: BSD-2-Clause-Patent
// clang++ -std=c++17 -Wall -Wextra -Werror -Ipackage scripts/test-subboard-vadc.cpp
#include "InfinitiSubboardVadc.h"
#include <cassert>
#include <cstdio>
#include <cstring>
#include <initializer_list>

using namespace InfinitiSubboardVadc;

struct Mock {
    Claim claim{0, 0, 0x90, 0, true, true, true, true};
    bool granted = true, acquired = false, quarantine = false, stuckAck = false;
    unsigned begins = 0, ends = 0, transfers = 0, writes = 0, failAt = 0;
    unsigned delay100 = 0, wait = 0, finishAt = 1, firstWrite = 0;
    uint8_t reg[256] = {};
    uint8_t eoc = 1, status = 1, error = 0, change = 0;
    uint8_t original[7]{0, 0, 0, 0xef, 0x6b, 0, 0xda};
    uint16_t code = 0x80af;
    unsigned point = 0;
    Mock() {
        reg[0x45] = 1;
        reg[0x47] = 0xfe; // monitoring other slots is allowed
        std::memcpy(&reg[0x4f], original, 7);
    }
    static bool begin(void *ctx, Claim *out) {
        auto &m = *static_cast<Mock *>(ctx);
        assert(!m.acquired);
        ++m.begins;
        if (!m.granted || m.quarantine) return false;
        m.acquired = true;
        *out = m.claim;
        return true;
    }
    static void end(void *ctx, bool bad) {
        auto &m = *static_cast<Mock *>(ctx);
        assert(m.acquired);
        ++m.ends;
        m.acquired = false;
        m.quarantine = bad;
    }
    static bool read(void *ctx, uint8_t address, uint8_t *dst, uint32_t n) {
        auto &m = *static_cast<Mock *>(ctx);
        assert(m.acquired && dst);
        switch (address) {
            case 0x45: case 0xe5: case 0x46: case 0x47:
            case 0x4a: case 0x6e: assert(n == 1); break;
            case 0x4f: assert(n == 7); break;
            case 0x5c: assert(n == 2 && m.writes == 2 && m.reg[0x4a] == 1); break;
            default: assert(false);
        }
        if (++m.transfers == m.failAt) return false;
        std::memcpy(dst, &m.reg[address], n);
        return true;
    }
    static bool write(void *ctx, uint8_t address, const uint8_t *src, uint32_t n) {
        auto &m = *static_cast<Mock *>(ctx);
        assert(m.acquired && src);
        if (!m.writes) m.firstWrite = m.transfers + 1;
        switch (++m.writes) {
            case 1: {
                assert(address == 0x4f && n == 7);
                uint8_t expected[] = {uint8_t(m.point ? 1 : 0x27), 0x80, 1,
                    uint8_t((m.original[3] & 0xc3) | 0x14),
                    uint8_t((m.original[4] & 0x78) | 0x80),
                    uint8_t(m.point ? diagnosticChannel(m.point) & 0xffu : 0x4d), uint8_t((m.original[6] & 0xf0) | 2)};
                assert(std::memcmp(src,expected,n) == 0);
                break;
            }
            case 2: assert(address == 0xe5 && n == 1 && *src == 1); break;
            case 3: assert(address == 0x4b && n == 1 && *src == 1); break;
            case 4: assert(address == 0x50 && n == 1 && *src == 0); break;
            case 5: assert(address == 0xe5 && n == 1 && *src == 1); break;
            default: assert(false);
        }
        if (++m.transfers == m.failAt) return false;
        std::memcpy(&m.reg[address],src,n);
        if (m.writes == 1 && m.change == 1) m.reg[0x54] ^= 1;
        if (m.writes == 5) {
            m.reg[0xe5] = 0;
            if (!m.stuckAck) m.reg[0x4a] = m.reg[0x46] = 0;
        }
        return true;
    }
    static void delay(void *ctx, uint32_t us) {
        auto &m = *static_cast<Mock *>(ctx);
        assert(m.acquired);
        if (us == 100) { ++m.delay100; return; }
        assert(us == 1000 && m.writes == 2);
        if (++m.wait == m.finishAt) {
            m.reg[0xe5] = 0;
            m.reg[0x4a] = m.eoc;
            m.reg[0x46] = m.status;
            m.reg[0x6e] = m.error;
            m.reg[0x5c] = uint8_t(m.code);
            m.reg[0x5d] = uint8_t(m.code >> 8);
            if (m.change == 2) m.reg[0x54] ^= 1;
            if (m.change == 3) m.reg[0x50] |= 1;
            if (m.change == 4) m.reg[0x4f] ^= 1;
            if (m.change == 5) m.reg[0xe5] = 1;
        }
    }
    Ops ops() { return {this, begin, end, read, write, delay}; }
    Result run() {
        uint16_t out = 0x1234;
        const Result rc = point == 1 ? sampleSysTherm2(ops(), &out)
            : point ? sampleDiagnostic(ops(), point, &out) : sample(ops(), &out);
        assert(!acquired && ends == unsigned(granted));
        assert(out == (rc == Result::Ok ? code : 0x1234));
        assert(reg[0x47] == 0xfe || writes == 0);
        return rc;
    }
    void expect(Result result, unsigned expectedWrites, bool offline) {
        assert(run() == result && writes == expectedWrites && quarantine == offline);
    }
};

int main() {
    Mock happy;
    happy.expect(Result::Ok,5,false);
    const unsigned count = happy.transfers;
    constexpr unsigned expected[] = {0, 0x144, 0x146, 0x147, 0x148, 0x145};
    static_assert(diagnosticCount == 5);
    uint16_t untouched = 1234;
    for (unsigned point : {0u, 6u, 0x144u, 0x274du, UINT32_MAX}) {
        Mock m;
        assert(!diagnosticChannel(point));
        assert(sampleDiagnostic(m.ops(), point, &untouched) == Result::BadArgument);
        assert(!m.begins && untouched == 1234);
    }
    for (unsigned point = 1; point <= diagnosticCount; ++point) {
        assert(diagnosticChannel(point) == expected[point]);
        Mock skin;
        skin.point = point;
        skin.expect(Result::Ok, 5, false);
        assert(skin.transfers == count);
        for (unsigned i = 1; i <= count; ++i) {
            Mock failure;
            failure.point = point;
            failure.failAt = i;
            assert(failure.run() != Result::Ok);
            assert(failure.quarantine == (i >= happy.firstWrite));
        }
        for (unsigned i = 1; i <= 4; ++i) {
            Mock failure;
            failure.point = point;
            failure.change = i;
            assert(failure.run() == Result::ConfigMismatch && failure.quarantine);
        }
    }
    for (unsigned i = 1; i <= count; ++i) {
        Mock m;
        m.failAt = i;
        assert(m.run() != Result::Ok && m.transfers == i);
        assert(m.quarantine == (i >= happy.firstWrite));
        if (m.quarantine) {
            uint16_t out = 123;
            assert(sample(m.ops(), &out) == Result::Unavailable);
            assert(m.transfers == i && out == 123 && m.ends == 1);
        }
    }
    for (unsigned i = 0; i < 256; ++i) {
        Mock m;
        m.reg[0x52] = m.reg[0x53] = m.reg[0x55] = uint8_t(i);
        std::memcpy(m.original, &m.reg[0x4f], 7);
        m.expect(Result::Ok,5,false);
    }
    { Mock m; auto o = m.ops(); o.end = nullptr; uint16_t raw = 1;
      assert(sample(o,&raw) == Result::BadArgument && raw == 1 && !m.begins);
      assert(sample(m.ops(),nullptr) == Result::BadArgument && !m.begins); }
    { Mock m; m.granted = false; m.expect(Result::Unavailable,0,false); }
    { Mock m; m.claim.bus = 1; m.expect(Result::WrongTarget,0,false); }
    { Mock m; m.claim.sid = 7; m.expect(Result::WrongTarget,0,false); }
    { Mock m; m.claim.peripheral = 0x91; m.expect(Result::WrongTarget,0,false); }
    { Mock m; m.claim.ownerEE = 1; m.expect(Result::NotOwner,0,false); }
    { Mock m; m.claim.writable = false; m.expect(Result::NotOwner,0,false); }
    { Mock m; m.claim.exclusive = false; m.expect(Result::NotExclusive,0,false); }
    { Mock m; m.claim.powered = false; m.expect(Result::NoPower,0,false); }
    { Mock m; m.claim.pinReady = false; m.expect(Result::PinNotReady,0,false); }
    { Mock m; m.reg[0x45] = 0x81; m.expect(Result::Busy,0,false); assert(m.delay100 == 150); }
    { Mock m; m.reg[0xe5] = 1; m.expect(Result::Busy,0,false); }
    { Mock m; m.reg[0x4a] = 1; m.expect(Result::Pending,0,false); }
    { Mock m; m.reg[0x4a] = 4; m.expect(Result::Pending,0,false); }
    { Mock m; m.reg[0x47] = 1; m.expect(Result::Pending,0,false); }
    { Mock m; m.reg[0x46] = 2; m.expect(Result::Pending,0,false); }
    { Mock m; m.reg[0x50] = 0x80; m.expect(Result::Pending,0,false); }
    { Mock m; m.reg[0x46] = 0x80; m.expect(Result::Fault,0,false); }
    { Mock m; m.reg[0x6e] = 1; m.expect(Result::Fault,0,false); }
    { Mock m; m.change = 1; m.expect(Result::ConfigMismatch,1,true); }
    for (unsigned i = 2; i <= 4; ++i) {
        Mock m; m.change = uint8_t(i); m.expect(Result::ConfigMismatch,2,true);
    }
    { Mock m; m.change = 5; m.expect(Result::Busy,2,true); }
    { Mock m; m.finishAt = 500; m.expect(Result::Ok,5,false); }
    { Mock m; m.finishAt = 501; m.expect(Result::Timeout,2,true); assert(m.wait == 500); }
    { Mock m; m.eoc = 0; m.expect(Result::Timeout,2,true); }
    { Mock m; m.status = 0; m.expect(Result::Timeout,2,true); }
    { Mock m; m.eoc = 2; m.expect(Result::Pending,2,true); }
    { Mock m; m.status = 3; m.expect(Result::Pending,2,true); }
    { Mock m; m.status = 0x81; m.expect(Result::Fault,2,true); }
    { Mock m; m.error = 4; m.expect(Result::Fault,2,true); }
    { Mock m; m.stuckAck = true; m.expect(Result::AckFailed,5,true); }
    { Mock m; m.code = 0x8000; m.expect(Result::Ok,5,false); }
    { Mock m; m.code = 0; m.expect(Result::InvalidCode,5,false); }
    { Mock m; m.code = 0xffff; m.expect(Result::InvalidCode,5,false); }
    std::printf("PLK110 VADC mock passed, %u transfer faults, 256 config masks, ownership, stale, timeout, ACK and Gen4 rails\n", count);
}

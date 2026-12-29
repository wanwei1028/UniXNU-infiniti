// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "InfinitiGpuTelemetry.h"
#include "NativeAdrenoTimer.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr,"line %d: %s\n",__LINE__,#x); std::abort(); } } while (0)
using namespace infiniti::telemetry;

void validateKmdTrace(const char *);

struct Mock {
    enum Failure { None, Read, Toggle, Sticky, Change, TornTime, TimeIo, ResetOwner, Pause };
    Failure fail = None;
    NativeAdrenoTimer timer;
    Epoch s{chip, 4, 8, 99, 20, 20, 0, 0, 0, 0, true, true, true};
    uint64_t time = UINT64_C(5) << 32;
    uint64_t counts[8]{};
    uint32_t selected[2]{packed(0), packed(4)};
    uint32_t enabled = 0x700ff, clearing = 0;
    unsigned highReads = 0, ownerReads = 0, configReads = 0;
    Mock()
    {
        NativeAdrenoTimeIo io{this, [](void *p, uint32_t reg, uint32_t *v) -> int {
            auto &m = *static_cast<Mock *>(p);
            if (m.fail == TimeIo) return 1;
            if (reg == NativeAdrenoTimer::gmuLowOffset()) *v = uint32_t(m.time);
            else if (reg == NativeAdrenoTimer::gmuHighOffset()) {
                if (m.fail == TornTime) m.time += UINT64_C(1) << 32;
                *v = uint32_t(m.time >> 32);
            } else CHECK(false);
            return 0;
        }};
        CHECK(!timer.attach(&io, NativeAdrenoTimeGmu));
    }
    Epoch epoch()
    {
        ++ownerReads;
        if (fail == ResetOwner && ownerReads > 1) ++s.generation;
        if (fail == Pause && ownerReads > 1) s.idle = false;
        return s;
    }
    bool read(uint32_t address, uint32_t &out)
    {
        if (address == enable) { ++configReads; out = enabled; }
        else if (address == clear) out = clearing;
        else if (address == select0) out = selected[0] + unsigned(fail == Change && configReads == 2);
        else if (address == select1) out = selected[1];
        else {
            CHECK(address >= counterLow && address <= counterLow + 15);
            if (fail == Read) return false;
            auto &value = counts[(address - counterLow) / 2];
            if ((address & 1) && address == counterLow + 1) {
                if (fail == Sticky || (fail == Toggle && !highReads)) {
                    ++highReads;
                    out = uint32_t(value >> 32);
                    value += UINT64_C(1) << 32;
                    return true;
                }
            }
            out = uint32_t(value >> ((address & 1) ? 32 : 0));
        }
        return true;
    }
    bool timestamp(uint64_t &out)
    {
        if (timer.read(&out)) return false;
        ++time;
        return true;
    }
    void submit(uint64_t n = 1)
    {
        s.submitted += n;
        s.retired += n;
        time += 192000;
        for (unsigned i = 0; i < 8; ++i) counts[i] += (i + 1) * n;
    }
};
static void traffic()
{
    for (unsigned ports : {2, 4}) {
        Mock m;
        m.s.ports = ports;
        const auto a = snapshot(m);
        m.submit(4);
        const auto b = snapshot(m);
        CHECK(a.status == Status::Ok && b.status == Status::Ok);
        const auto result = delta(a,b,4);
        CHECK(result.status == Status::Ok && result.minTicks == 192001 && result.maxTicks == 192003);
        CHECK(result.reads == (ports == 2 ? 12 : 56));
        CHECK(result.writes == (ports == 2 ? 28 : 88));
        auto bad = b;
        ++bad.scope.foreign;
        CHECK(delta(a,bad,4).status == Status::Changed);
        bad = b; ++bad.scope.faults;
        CHECK(delta(a,bad,4).status == Status::Fault);
        bad = b; ++bad.scope.suspends;
        CHECK(delta(a,bad,4).status == Status::Fault);
        bad = b; ++bad.scope.replayed;
        CHECK(delta(a,bad,4).status == Status::Fault);
        bad = b; bad.before = a.after;
        CHECK(delta(a,bad,4).status == Status::Clock);
        bad = b; bad.beats[0] = UINT64_MAX;
        CHECK(delta(a,bad,4).status == Status::Overflow);
        bad = a; bad.beats[0] = 9999;
        CHECK(delta(bad,b,4).status == Status::Reset);
        CHECK(delta(a,b,3).status == Status::NoWork);

        Calibration guard;
        CHECK(measure(a,b,4,guard).status == Status::Uncalibrated);
        auto read = result.reads * 32, written = result.writes * 32;
        CHECK(!guard.qualify({a,b,4,read,written}, 51));
        CHECK(!guard.qualify({a,b,4,read/2,written}, 50));
        CHECK(!guard.qualify({a,b,4,read,0}, 0));
        CHECK(guard.qualify({a,b,4,read,written}, 0));
        CHECK(measure(a,b,4,guard).status == Status::Uncalibrated);
        auto c = snapshot(m);
        m.submit(8);
        auto d = snapshot(m);
        auto valid = measure(c,d,8,guard);
        CHECK(valid.status == Status::Ok && valid.read == 2*read && valid.written == 2*written);
        bad = d; bad.beats[0] = UINT64_MAX / 16;
        CHECK(measure(c,bad,8,guard).status == Status::Overflow);
        ++c.scope.generation; ++d.scope.generation;
        CHECK(measure(c,d,8,guard).status == Status::Uncalibrated);
    }
}
static void malformed()
{
    for (auto mode : {Mock::Read, Mock::TimeIo, Mock::Change, Mock::Sticky, Mock::TornTime,
                      Mock::ResetOwner, Mock::Pause}) {
        Mock m; m.fail = mode;
        auto s = snapshot(m);
        CHECK(s.status != Status::Ok && !s.before && !s.after);
        for (auto value : s.beats) CHECK(!value);
        if (mode == Mock::Sticky) CHECK(m.highReads == 2 * retries && s.status == Status::Torn);
    }
    Mock retry;
    retry.fail = Mock::Toggle;
    auto sample = snapshot(retry);
    CHECK(sample.status == Status::Ok && sample.beats[0] == (UINT64_C(1) << 32));
    Mock m;
    m.s.device = 0x44050a01;
    CHECK(snapshot(m).status == Status::WrongDevice && !m.configReads);
    m.s.device = chip; m.s.ports = 3;
    CHECK(snapshot(m).status == Status::UnqualifiedPorts && !m.configReads);
    m.s.ports = 4; m.s.exclusive = false;
    CHECK(snapshot(m).status == Status::Unavailable && !m.configReads);
    m.s.exclusive = true; m.s.retired = m.s.submitted - 1;
    CHECK(snapshot(m).status == Status::Unavailable && !m.configReads);
    ++m.s.retired;
    m.enabled = 0x7007f;
    CHECK(snapshot(m).status == Status::Configuration);
    m.enabled = 0x700ff;
    m.clearing = 1;
    CHECK(snapshot(m).status == Status::Configuration);
    m.clearing = 0; m.selected[1] ^= 0x10000;
    CHECK(snapshot(m).status == Status::Configuration);
}
int main(int argc, char **argv)
{
    CHECK(argc == 2);
    traffic();
    malformed();
    validateKmdTrace(argv[1]);
    std::puts("PASS 256 adapted A840 ring CP intervals, 2+4-port GBIF snapshots, guard/fault/reset/calibration checks. Software peers only.");
}

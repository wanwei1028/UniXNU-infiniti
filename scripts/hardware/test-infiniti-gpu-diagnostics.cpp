// SPDX-License-Identifier: BSD-2-Clause-Patent
// clang++ -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined
//   -Ipackage -I../UniXNU-sm8850-common/gpu scripts/test-infiniti-gpu-diagnostics.cpp
#include "InfinitiGpuDiagnostics.h"
#include <atomic>
#include <cassert>
#include <cstdio>
#include <cstring>
#include <thread>

namespace {
namespace d = infiniti_gpu_diag;

// Fail on any unselected CP read, on addresses from A7xx and on selecting
// the wrong slice. The differing BR and BV values rule out reading BR twice.
struct Port {
    uint32_t bank = 0;
    unsigned changes = 0;
    void select(uint32_t value)
    {
        assert((value && !bank) || (!value && bank));
        assert(!value || value == 0x21000 || value == 0x22000);
        ++changes;
        bank = value;
    }
    uint32_t read(unsigned reg)
    {
        if (!bank) {
            switch (reg) {
            case 0x12: case 0x13: case 0x15: case 0x16: case 0x6a:
            case 0x806: case 0x807: case 0x80a: case 0x8b5: return reg;
            default: assert(false);
            }
        }
        assert(bank == 0x21000 || bank == 0x22000);
        const unsigned n = bank == 0x21000 ? 0 : 100;
        switch (reg) {
        case 0x8b3: case 0x8b7: case 0x84f: return n + reg;
        case 0x900: case 0x901: case 0x902:
        case 0x904: case 0x905: case 0x906: return n + reg - 0x900 + 1;
        case 0x919: return ((n + 7) << 16) | 0x5050;
        case 0x91a: return ((n + 9) << 16) | 0x3030;
        default: assert(false); return 0;
        }
    }
};

void testCp()
{
    d::TryGate g{};
    assert(g.enter());
    assert(!g.enter());
    g.leave();
    assert(g.enter());
    g.leave();

    Port p{};
    uint32_t br[6]{}, bv[5]{}, stall[22]{};
    d::progress(p, 1, 2, br);
    assert(!p.bank && p.changes == 2);
    d::progress(p, 2, 2, bv);
    assert(!p.bank && p.changes == 4);
    assert(br[0] == 1 && br[1] == 2 && br[2] == 5 && br[3] == 6);
    assert(br[4] == 10 && br[5] == 16);
    assert(bv[0] == 0x80a && bv[1] == 101 && bv[2] == 105);
    assert(bv[3] == 210 && bv[4] == 216);
    d::stall(p, 2, stall);
    assert(!p.bank && p.changes == 8);
    const uint32_t expected[] = {0x12, 0x13, 0x15, 0x16, 0x6a, 0x8b5, 0x8b3, 0x84f,
        0x806, 0x807, 1, 2, 3, 5, 6, 7, 0x80a, 101, 103, 107, 105, 106};
    static_assert(sizeof(stall) == sizeof(expected));
    for (unsigned i = 0; i < 22; ++i) assert(stall[i] == expected[i]);
}

// Inject an unsafe IRQ at every MMIO boundary. In particular a veto in
// the middle of BR must stop the remaining BR, BV and global reads as
// well as any further aperture writes. No IRQ takes the aperture lock.
struct CutoffPort {
    unsigned operations = 0, cutoff = 0;
    bool allowed() const { return operations < cutoff; }
    uint32_t read(unsigned reg) { assert(allowed()); ++operations; return reg; }
    void select(unsigned) { assert(allowed()); ++operations; }
};

void testVeto()
{
    uint32_t stall[22]{};
    d::GuardedPort<CutoffPort> reference{{0, UINT32_MAX}};
    d::stall(reference, 0, stall);
    assert(reference.io.operations > 20);
    for (unsigned n=0; n <= reference.io.operations; ++n) {
        d::GuardedPort<CutoffPort> port{{0, n}};
        d::stall(port, 0, stall);
        assert(!port.allowed() && port.io.operations == n);
        d::progress(port, 1, 0, stall);
        d::progress(port, 2, 0, stall);
        assert(port.io.operations == n);
    }
}

struct Buffer { uint64_t iova; uint32_t bytes; };

void testJobs()
{
    d::History h{};
    d::JobMatch m{};
    assert(!h.lookup(1370, 0, 0, m));
    d::Job j{11, 700, 1370, 33, 2, 0x60, 0x9c, 3, 0x1400, 62};
    Buffer ibs[] = {{0x102002000, 0x400}, {0x10944f000, 0xc00}, {0x102004000, 0x400}};
    h.record(j, ibs);
    ++j.fence;
    j.pid = 144;
    j.begin = 0x9c;
    j.end = 0xf2;
    ibs[1].iova += 0x8000;
    h.record(j, ibs);
    assert(h.newest() == 1371);
    assert(h.lookup(1370, 0x86, 0x10944f000, m));
    assert(m.containsRptr && m.brIndex == 1 && m.brBytes == 0xc00);
    assert(m.job.pid == 62 && m.job.asid == 33 && m.job.count == 3);
    assert(h.lookup(1371, 0x86, 0x10944f000, m));
    assert(!m.containsRptr && m.brIndex == -1 && !m.brBytes && m.job.pid == 144);
    assert(h.lookup(1371, j.begin, ibs[1].iova, m) && m.containsRptr);
    assert(h.lookup(1371, j.end, ibs[1].iova, m) && !m.containsRptr);
    assert(h.lookup(1371, UINT32_MAX, 0, m) && !m.containsRptr && m.brIndex == -1);

    j.fence = 1378;
    j.begin = 8190;
    j.end = 12;
    ibs[2] = ibs[0];
    h.record(j, ibs);
    assert(!h.lookup(1370, 0x86, 0x10944f000, m));  // slot reuse
    assert(h.lookup(1378, 8191, ibs[0].iova, m) && m.containsRptr);
    assert(m.brIndex == -2 && !m.brBytes);  // ambiguous occurrence
    assert(h.lookup(1378, 0, ibs[1].iova, m) && m.containsRptr);
    assert(h.lookup(1378, 12, ibs[1].iova, m) && !m.containsRptr);

    j.fence = 1379;
    j.count = d::History::maxIbs + 1;
    h.record(j, ibs);
    assert(h.newest() == 1378 && !h.lookup(1379, 0, 0, m));
    Buffer full[d::History::maxIbs]{};
    j.count = d::History::maxIbs;
    full[j.count - 1] = ibs[1];
    h.record(j, full);
    assert(h.lookup(1379, 0, ibs[1].iova, m) && m.brIndex == int(j.count - 1));
}

void testFaultMap()
{
    struct Vm {
        uint64_t base;
        bool occupant(uint64_t, uint64_t *out) const {
            if (!base) return false;
            out[0] = base; out[1] = 0x4000; out[2] = 47; out[3] = 2; out[4] = 0x101;
            return true;
        }
    } vm{0x105108000ULL};
    struct Entry { uint64_t vm_handle; unsigned offset_pages, page_count, access; };
    struct Pending {
        uint64_t vm_next = 48, handles[2] = {12, 47}, submit_us = 100;
        unsigned count = 2;
        struct { bool has_manifest; unsigned count; Entry entries[3]; } manifest =
            {true, 3, {{47, 1, 2, 1}, {47, 2, 1, 2}, {12, 3, 1, 2}}};
    } job;
    using Map = d::FaultMap;
    const auto hit = d::faultMap(job, vm, 0x10510a000ULL);
    assert(hit.relation == Map::Mapped && hit.delta == 0x2000 && hit.handle == 47 && hit.listed);
    assert(hit.refs == 2 && hit.kind == 0x101 && hit.pageAccess == 3);
    assert(!d::faultMap(job, vm, vm.base + 0x3000).pageAccess);
    assert(d::faultMap(job, vm, vm.base + 0x4000).relation == Map::None);
    const auto gap = d::faultMap(job, vm, vm.base - 1);
    assert(gap.relation == Map::Gap && gap.delta == 1 && !gap.listed && !gap.pageAccess);
    job.vm_next = 47;
    const auto later = d::faultMap(job, vm, vm.base + 0x2000);
    assert(later.relation == Map::Later && !later.listed && !later.pageAccess);
    job.vm_next = 48;
    job.count = 1;
    vm.base = UINT64_MAX - 0x3fff;
    const auto last = d::faultMap(job, vm, UINT64_MAX);
    assert(last.relation == Map::Mapped && last.delta == 0x3fff && !last.listed);
    vm.base = 0;
    assert(d::faultMap(job, vm, 0x10510a000ULL).relation == Map::None);

    struct Unmap {
        struct { uint64_t base, bytes, handle; } range;
        uint64_t next, us;
    } u{{0x102b92000ULL, 0x4000, 47}, 48, 101};
    Map refs{};
    const auto order = [&](const char *expected, uint64_t far = 0x102b94700ULL) {
        assert(!std::strcmp(d::faultUnmap(job, u, far, refs), expected));
        if (std::strcmp(expected, "after_submit")) assert(!refs.handle && !refs.listed && !refs.pageAccess);
    };
    job.count = 2;
    order("after_submit");
    assert(refs.handle == 47 && refs.delta == 0x2700 && refs.listed && refs.pageAccess == 3);
    job.submit_us = 0;
    order("unknown");
    job.submit_us = 100;
    job.vm_next = 0;
    order("unknown");
    job.vm_next = 48;
    u.next = 47;
    order("unknown");
    u.next = 48;
    u.us = 100;
    order("unknown");
    assert(!refs.handle);
    u.us = 99;
    order("before_submit");
    u.us = 0;
    order("unknown");
    u.next = 49;
    order("after_submit");
    assert(refs.handle == 47 && refs.pageAccess == 3);
    u.range.handle = 48;
    order("later_map");
    assert(!refs.handle);
    u.range.handle = 12;
    u.next = 47;
    order("before_submit");
    order("none", 0x2b94700);
    order("none", u.range.base + u.range.bytes);
    u.range = {UINT64_MAX - 0x3fff, 0x4000, 47};
    u.next = 49;
    order("after_submit", UINT64_MAX);
    assert(refs.handle == 47 && refs.delta == 0x3fff && !refs.pageAccess);
}

void testFaultVm()
{
    struct Vm { unsigned id; unsigned asid() const { return id; } } a{27}, b{28}, reused{27};
    struct Pending { bool active; Vm *vm; } jobs[] = {{true, &a}, {false, &reused}, {true, &b}, {true, &a}};
    unsigned matches = 99;
    assert(!d::faultVm(jobs, &b, 0, matches) && !matches);
    assert(!d::faultVm(jobs, &b, 29, matches) && !matches);
    assert(d::faultVm(jobs, &b, 27, matches) == &a && matches == 2);
    jobs[1].active = true;
    assert(!d::faultVm(jobs, &b, 27, matches) && matches == 3);
    jobs[0].vm = nullptr;
    assert(d::faultVm(jobs, &b, 28, matches) == &b && matches == 2);
}

void race()
{
    d::History h{};
    std::atomic<bool> done{};
    std::thread writer([&]() {
        for (uint32_t i = 1; i <= 30000; ++i) {
            const Buffer ibs[] = {{uint64_t(i) << 14, 4*i}};
            h.record({uint64_t(i) << 32, 0, i, i, 0, 0, 16, 1, 4*i, int32_t(i)}, ibs);
        }
        done = true;
    });
    do {
        d::JobMatch m{};
        const auto f = h.newest();
        if (h.lookup(f, 4, uint64_t(f) << 14, m)) {
            assert(m.job.fence == f && m.job.pid == int32_t(f));
            assert(m.job.asid == f && m.job.queue == (uint64_t(f) << 32));
            assert(m.containsRptr && m.brIndex == 0 && m.brBytes == 4*f);
        }
    } while (!done);
    writer.join();
    assert(h.newest());
}
}

int main()
{
    testCp();
    testVeto();
    testJobs();
    testFaultMap();
    testFaultVm();
    race();
    std::puts("PASS: A840 banked CP, REM + ROQ, 22 stall slots, MMIO veto, bounded job history, CB0 mapping generations and ASID isolation");
}

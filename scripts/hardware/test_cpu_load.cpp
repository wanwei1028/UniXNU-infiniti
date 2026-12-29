// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host test for PLK110 CPU load windows. The counters are synthetic.
#include "InfinitiCpuLoad.h"
#include <cassert>
#include <cstdio>

using namespace infiniti_cpu;
int main()
{
    Ticks before[8]{}, now[8]{};
    for (unsigned i = 0; i < 8; ++i) now[i] = {25, 25, 50, true};
    Load sample = cpuLoad(before, now, 1000000);
    assert(!sample.valid && sample.mean[0] == -1 && sample.peak[1] == -1);

    for (auto &t : before) t = {0, 0, 0, true};
    now[0] = {0, 0, 100, true};
    now[1] = {100, 0, 0, true};
    now[6] = {20, 5, 75, true};
    now[7] = {50, 30, 20, true};
    sample = cpuLoad(before, now, 1000000);
    assert(sample.valid == 0xff && sample.busy[0] == 0 && sample.busy[1] == 1000);
    assert(sample.mean[0] == 500 && sample.peak[0] == 1000);
    assert(sample.mean[1] == 525 && sample.peak[1] == 800);

    // Missing data invalidates a domain's aggregate, but leaves its other
    // cores and the complete domain available.
    now[6].valid = false;
    sample = cpuLoad(before, now, 1000000);
    assert(sample.valid == 0xbf && sample.busy[6] == -1 && sample.busy[7] == 800);
    assert(sample.mean[1] == -1 && sample.peak[1] == -1 && sample.mean[0] == 500);
    now[6].valid = true;
    for (auto &t : now) t = {41, 10, 51, true};
    assert(cpuLoad(before, now, 1020598).mean[1] == 500);
    assert(cpuLoad(before, now, 1510598).valid == 0);
    assert(cpuLoad(before, now, 0).valid == 0);
    assert(cpuLoad(before, now, UINT64_MAX).valid == 0);

    // Real 32-bit tick rollover remains meaningful. A discontinuity with
    // physically impossible accounting is missing rather than estimated.
    before[3] = {UINT32_MAX - 19, 0, 0, true};
    now[3] = {20, 10, 50, true};
    assert(cpuLoad(before, now, 1000000).busy[3] == 500);
    before[3].user = 21;
    assert(cpuLoad(before, now, 1000000).busy[3] == -1);
    before[3] = now[3];
    assert(cpuLoad(before, now, 1000000).busy[3] == -1);
    now[3] = {60, 20, 100, true};
    assert(cpuLoad(before, now, 1000000).busy[3] == 500);

    // A partial last tick and counter truncation do not bias the domain mean.
    now[6] = {100, 0, 0, true};
    now[7] = {0, 0, 102, true};
    assert(cpuLoad(before, now, 1016000).mean[1] == 495);
    std::puts("PASS: CPU load, idle, split E/P means and peaks, tick wrap, gaps and recovery");
}

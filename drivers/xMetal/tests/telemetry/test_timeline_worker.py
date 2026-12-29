# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Check the actual board timeline worker with a deterministic delayed-call peer."""
from pathlib import Path
import os
import subprocess
import tempfile
from read_frames import read_frames


def verify_worker():
    package = Path(__file__).resolve().parents[4] / 'package'
    source = (package / 'InfinitiGpuRuntime.cpp').read_text()
    a = source.index('struct TimelineStorage {')
    worker = source[a:source.index('IOService *driverAccelerator;', a)]
    worker += source[source.index('void logDisplayGaps()'):source.index('unsigned discoveryReady;')]
    worker = worker.replace('Job, 2048>', 'Job, 65>').replace('Frame, 256>', 'Frame, 17>')
    start = source.index('    if (infinitiTimelineEnabled()) {\n        timelineCall=')
    stop = source.index('    checkpoint("GPU runtime: AGXAccelerator ready");', start)
    assert source.count('timelineJobs.drain(') == source.count('timelineFrames.drain(') == 1
    gate_start = source.index('    uint32_t tileStats = 0;')
    gate_end = source.index('    native_adreno_set_restart(restart, nullptr);', gate_start)
    peer = r"""
#include <cassert>
#include <cstdio>
#include "InfinitiFrameTimeline.h"
#include "InfinitiMiniClpcTrace.h"
IcPeak infiniti_clpc_trace_peak(uint64_t, uint64_t submit, uint64_t) {
    IcPeak p{};
    p.render.covers=1;
    p.render.value={submit-5000,submit+10,submit-1,submit+10,ICW_MISS|ICW_SERVER};
    return p;
}
static unsigned clpcEnables;
void infiniti_clpc_trace_enable() { ++clpcEnables; }
using thread_call_param_t=void *;
using thread_call_t=void (*)(void *, void *);
constexpr unsigned THREAD_CALL_PRIORITY_LOW=1, THREAD_CALL_OPTIONS_ONCE=2, NSEC_PER_MSEC=1000000;
bool enabled, failAllocation;
bool infinitiTimelineEnabled() { return enabled; }
unsigned delay, arms;
thread_call_t thread_call_allocate_with_options(thread_call_t cb,void *,unsigned priority,unsigned options) {
    assert(priority==1 && options==2);
    return failAllocation ? nullptr : cb;
}
void clock_interval_to_deadline(unsigned ms,unsigned scale,uint64_t *out) {
    assert(scale==NSEC_PER_MSEC);
    *out=ms;
}
void thread_call_enter_delayed(thread_call_t cb,uint64_t deadline) {
    assert(cb); delay=unsigned(deadline); ++arms;
}
#define IOLog std::printf
#include <cstdlib>
struct Ring { bool active=false; void setTimeline(bool v) { active=v; } } ring;
void *IOMallocZeroData(size_t n) { return failAllocation ? nullptr : std::calloc(1,n); }
void IOFreeData(void *p, size_t) { std::free(p); }
""" + worker + "void start() {\n" + source[start:stop] + r"""
}
#include <cstring>
struct Accelerator {
    unsigned calls=0;
    bool setProperty(const char *name,const char *value) {
        assert(!std::strcmp(name,"InfinitiGpuTileStats") && !std::strcmp(value,"1"));
        ++calls;
        return !failAllocation;
    }
};
int overrideValue=-1;
bool PE_parse_boot_argn(const char *key,uint32_t *value,size_t n) {
    assert(!std::strcmp(key,"gpu-tiles") && n==sizeof(uint32_t));
    if (overrideValue<0) return false;
    *value=uint32_t(overrideValue);
    return true;
}
void configure(Accelerator *accelerator) {
""" + source[gate_start:gate_end] + r"""
}
int main() {
    Accelerator child;
    configure(&child); assert(!child.calls);
    enabled=true; configure(&child); assert(child.calls==1);
    overrideValue=0; configure(&child); assert(child.calls==1);
    overrideValue=2; configure(&child); assert(child.calls==1);
    enabled=false; overrideValue=1; configure(&child); assert(child.calls==2);
    failAllocation=true; configure(&child); assert(child.calls==3);
    enableTimeline(true);
    assert(!timelineStorage() && !ring.active && !clpcEnables);
    failAllocation=false;
    enableTimeline(true);
    auto *storage=timelineStorage();
    assert(storage && ring.active && storage->observe && clpcEnables==1);
    auto &timelineJobs=storage->jobs;
    auto &timelineFrames=storage->frames;
    assert(!timelineJobs.next && !timelineFrames.next && !storage->gaps.previous);
    start(); assert(!timelineCall && !arms);
    enabled=true; failAllocation=true; start(); assert(!timelineCall && !arms);
    failAllocation=false; start(); assert(timelineCall && arms==1 && delay==125);
    timelineCall(nullptr,nullptr); assert(arms==2 && delay==1000);
    for (unsigned i=1;i<=70;++i) {
        timelineJobs.push({3,100,8000,27200,1600,4,i,0,31,0,2});
        timelineFrames.push({i,200,1200,0,1300,1500,4,i,i,0,i,4194});
    }
    // A reserved slot can be preempted before its release store.
    timelineJobs.slots[3].ready=0;
    timelineCall(nullptr,nullptr);
    assert(timelineJobs.printed==3 && timelineFrames.printed==8 && arms==3 && delay==125);
    timelineJobs.slots[3].ready=1;
    timelineCall(nullptr,nullptr);
    assert(timelineJobs.printed==35 && timelineFrames.printed==16 && arms==4);
    timelineCall(nullptr,nullptr);
    assert(timelineJobs.complete() && timelineFrames.complete() && arms==4);
    storage->gaps.observe({1,10000,12000,0,13000,15000,4,1,1,0,1,4194});
    storage->gaps.retire({3,14500,8000,90000,21500,4,2,0,31,0,2});
    storage->gaps.observe({2,18000,21500,0,22000,23333,4,2,2,0,2,4194});
    logDisplayGaps();
    std::free(storage);
}
"""
    with tempfile.TemporaryDirectory() as d:
        binary = Path(d) / "worker"
        subprocess.run([os.environ.get("CXX", "clang++"), "-std=c++17", "-Wall", "-Wextra",
                        "-Werror", "-I", package, "-x", "c++", "-", "-o", binary],
                       input=peer, text=True, check=True)
        trace = subprocess.check_output([binary], text=True).splitlines()
    assert "XMFLOW2 1 0 0 0 0 1 1 1 1 0 0 1 0 0 0 0 1 1 1 1 0 0" in trace, trace[-1]
    frames = read_frames(trace)
    assert frames['jobs'] == 65 and len(frames['frames']) == 17 and not frames['excluded']
    assert all(f['cp_ns'] == 1000000 and f['submit_to_display_us'] == 1400 for f in frames['frames'])
    print("PASS independent GPU timeline worker, 65 jobs, 17 display joins, gap and idle handling")


if __name__ == '__main__':
    verify_worker()

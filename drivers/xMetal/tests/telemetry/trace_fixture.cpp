// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host-only clock and storage boundary. The real NativeAdrenoSubmit, not
// this fixture, emits all Submit and Retire records.
#include <cstdlib>
#include <cstring>
#include "NativeGpuTrace.h"
static uint64_t ticks;
static void PE_parse_boot_argn(const char *, unsigned *v, size_t) { *v = 1; }
static void *IOMallocZero(size_t n) { return std::calloc(1, n); }
static uint64_t mach_absolute_time() { return ticks; }
static void absolutetime_to_nanoseconds(uint64_t t, uint64_t *out) { *out = t * 1000; }
#include "NativeGpuTrace.inc"
void traceBegin()
{
    ticks = 100;
    gpuTraceInit();
    gpuTraceEvent(GpuTraceConfig, 0, 1, 1, 0, 39, 36, 0);
    gpuTraceEvent(GpuTraceBuild, 0, 12345);
}
void traceTime(uint64_t us) { ticks = us; }
void traceEnd()
{
    std::free(gpuTrace.slots);
    std::free(gpuMetadata);
}

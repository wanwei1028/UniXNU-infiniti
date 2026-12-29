// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "Sm8850Ring.h"

// PLK110 host-side diagnostics. Never issue a CP packet or touch a client BO.
// A8xx offsets and ROQ fields follow a6xx.xml chip A8XX and Linux
// a8xx_gpu.c:a8xx_read_pipe_slice. Register numbers are in dwords.
namespace infiniti_gpu_diag {
using namespace sm8850gpu;

// A fault logger may race a hang-check sample. Neither diagnostics nor a
// submission may wait on the other. Never take this gate in the interrupt.
struct TryGate {
    unsigned held;
    bool enter() {
        unsigned expected = 0;
        return __atomic_compare_exchange_n(&held, &expected, 1u, false,
            __ATOMIC_ACQUIRE, __ATOMIC_RELAXED);
    }
    void leave() { __atomic_store_n(&held, 0u, __ATOMIC_RELEASE); }
};

struct Pipe {
    uint32_t hwFault, intPipe, prot;
    uint32_t ib1Rem, ib2Rem, ib1Roq, ib2Roq;
    uint64_t ib1Base, ib2Base;
};

// An unsafe IRQ may arrive halfway through an unlocked MMIO sample. Stop
// issuing new optional accesses as soon as its one-way veto is visible.
// The caller must reject a partial sample even if some words were read.
template <class Port>
struct GuardedPort {
    Port io;
    bool allowed() const { return io.allowed(); }
    uint32_t read(unsigned reg) { return allowed() ? io.read(reg) : 0; }
    void select(unsigned value) { if (allowed()) io.select(value); }
};

// The caller holds the aperture gate. Stage1 leaves the host aperture at
// NONE. Restore NONE after each sample unless a fatal IRQ has permanently
// vetoed GX MMIO. In that case even the restore write must be suppressed.
template <class Io>
Pipe sample(Io &io, unsigned pipe, unsigned slice, bool full)
{
    Pipe p{};
    io.select(aperture(pipe, slice));
    if (full) {
        p.hwFault = io.read(0x8b3);
        p.intPipe = io.read(0x8b7);
        p.prot = io.read(0x84f);
    }
    p.ib1Base = io.read(0x900) | (uint64_t(io.read(0x901)) << 32);
    p.ib1Rem = io.read(0x902);
    p.ib2Base = io.read(0x904) | (uint64_t(io.read(0x905)) << 32);
    p.ib2Rem = io.read(0x906);
    p.ib1Roq = io.read(0x919) >> 16;
    p.ib2Roq = io.read(0x91a) >> 16;
    io.select(0);
    return p;
}

template <class Io>
void progress(Io &io, unsigned pipe, unsigned slice, uint32_t *out)
{
    const auto p = sample(io, pipe, slice, false);
    if (pipe == bv) {
        out[0] = io.read(0x80a);  // A8xx CP_RB_RPTR_BV is not banked.
        out[1] = uint32_t(p.ib1Base);
        out[2] = uint32_t(p.ib2Base);
        out[3] = p.ib1Rem + p.ib1Roq;
        out[4] = p.ib2Rem + p.ib2Roq;
    } else {
        out[0] = uint32_t(p.ib1Base);
        out[1] = uint32_t(p.ib1Base >> 32);
        out[2] = uint32_t(p.ib2Base);
        out[3] = uint32_t(p.ib2Base >> 32);
        out[4] = p.ib1Rem + p.ib1Roq;
        out[5] = p.ib2Rem + p.ib2Roq;
    }
}

constexpr unsigned stallWords = 22;
template <class Io>
void stall(Io &io, unsigned slice, uint32_t *out)
{
    // Retain NativeAdrenoRingStallWords' original slot layout. Only BR and
    // BV's IB words and the per-pipe fault registers need the aperture.
    const auto render = sample(io, br, slice, true);
    const auto visibility = sample(io, bv, slice, false);
    const uint32_t words[] = {
        io.read(gxStatus), io.read(0x13), io.read(0x15), io.read(0x16),
        io.read(irqStatus), io.read(0x8b5), render.hwFault, render.prot,
        io.read(rptrReg), io.read(wptrReg),
        uint32_t(render.ib1Base), uint32_t(render.ib1Base >> 32), render.ib1Rem,
        uint32_t(render.ib2Base), uint32_t(render.ib2Base >> 32), render.ib2Rem,
        io.read(0x80a), uint32_t(visibility.ib1Base), visibility.ib1Rem, visibility.ib2Rem,
        uint32_t(visibility.ib2Base), uint32_t(visibility.ib2Base >> 32)
    };
    static_assert(sizeof(words) / sizeof(*words) == stallWords);
    for (unsigned i = 0; i < stallWords; ++i) out[i] = words[i];
}

struct Job {
    uint64_t queue, submittedUs;
    uint32_t fence, asid, context, begin, end, count, bytes;
    int32_t pid;
};

// occupant() can return the next mapping across a hole. The IRQ ASID
// identifies the table sampled, which may have switched since the access.
struct FaultMap {
    enum Relation { None, Gap, Later, Mapped } relation = None;
    uint64_t base = 0, bytes = 0, handle = 0, refs = 0, kind = 0, delta = 0;
    unsigned listed = 0, pageAccess = 0;
};

template <class Pending>
void faultReferences(const Pending &job, FaultMap &r)
{
    for (unsigned i = 0; i < job.count; ++i)
        if (job.handles[i] == r.handle) r.listed = 1;
    const auto &manifest = job.manifest;
    const uint64_t page = r.delta >> 12;
    for (unsigned i = 0; manifest.has_manifest && i < manifest.count; ++i) {
        const auto &e = manifest.entries[i];
        if (e.vm_handle == r.handle && page >= e.offset_pages && page - e.offset_pages < e.page_count)
            r.pageAccess |= e.access;
    }
}

template <class Pending, class Vm>
FaultMap faultMap(const Pending &job, const Vm &vm, uint64_t address)
{
    uint64_t m[5]{};
    if (!vm.occupant(address, m)) return {};
    FaultMap r{FaultMap::None, m[0], m[1], m[2], m[3], m[4]};
    if (address < r.base) {
        r.relation = FaultMap::Gap;
        r.delta = r.base - address;
        return r;
    }
    r.delta = address - r.base;
    if (r.delta >= r.bytes || !r.handle) return {};
    if (r.handle >= job.vm_next) {
        r.relation = FaultMap::Later;
        return r;
    }
    r.relation = FaultMap::Mapped;
    faultReferences(job, r);
    return r;
}

// An unchanged next handle alone cannot order an unmap against a submission.
// Both timestamps come from the board ring clock and may be absent or equal.
template <class Pending, class Unmap>
const char *faultUnmap(const Pending &job, const Unmap &u, uint64_t address, FaultMap &refs)
{
    refs = {};
    const auto &r = u.range;
    if (!r.handle || address < r.base || address - r.base >= r.bytes) return "none";
    if (!job.vm_next || u.next <= r.handle) return "unknown";
    if (r.handle >= job.vm_next) return "later_map";
    if (u.next < job.vm_next) return "before_submit";
    if (u.next == job.vm_next) {
        if (!job.submit_us || !u.us || u.us == job.submit_us) return "unknown";
        if (u.us < job.submit_us) return "before_submit";
    }
    refs.handle = r.handle;
    refs.delta = address - r.base;
    faultReferences(job, refs);
    return "after_submit";
}

// Only a single address space may supply ranges for a sampled ASID.
template <class Jobs, class Vm>
const Vm *faultVm(const Jobs &jobs, const Vm *fallback, unsigned asid, unsigned &matches)
{
    const Vm *selected = nullptr;
    bool ambiguous = false;
    matches = 0;
    if (!asid) return nullptr;
    for (const auto &job : jobs) {
        if (!job.active) continue;
        const auto *vm = job.vm ? job.vm : fallback;
        if (!vm || vm->asid() != asid) continue;
        ++matches;
        if (selected && vm != selected) ambiguous = true;
        selected = vm;
    }
    return ambiguous ? nullptr : selected;
}

struct JobMatch {
    Job job;
    int32_t brIndex; // -1 absent, -2 ambiguous (a root may be submitted twice).
    uint32_t brBytes;
    bool containsRptr;
};

// Submissions are serialized by the publisher, but the periodic snapshot
// can run after the generic submit object is poisoned and cannot take its
// lock. Retain only small, owned fields from accepted submissions. No task,
// VM, buffer or physical pointer survives here.
struct History {
    static constexpr unsigned depth = 8, maxIbs = 160;
    struct Slot {
        TryGate gate;
        Job job;
        uint64_t bases[maxIbs];
        uint32_t sizes[maxIbs];
    };
    Slot slots[depth];
    uint32_t latest;

    template <class Buffer>
    void record(const Job &job, const Buffer *ibs)
    {
        if (!job.fence || !ibs || !job.count || job.count > maxIbs ||
            job.begin >= ringWords || job.end >= ringWords || job.begin == job.end) return;
        auto &s = slots[job.fence % depth];
        if (!s.gate.enter()) return;
        s.job = job;
        for (unsigned i = 0; i < job.count; ++i) {
            s.bases[i] = ibs[i].iova;
            s.sizes[i] = uint32_t(ibs[i].bytes); // validated CP_INDIRECT_BUFFER size
        }
        s.gate.leave();
        __atomic_store_n(&latest, job.fence, __ATOMIC_RELEASE);
    }

    uint32_t newest() const { return __atomic_load_n(&latest, __ATOMIC_ACQUIRE); }

    bool lookup(uint32_t fence, uint32_t rptr, uint64_t ib1, JobMatch &match)
    {
        if (!fence) return false;
        auto &s = slots[fence % depth];
        if (!s.gate.enter()) return false;
        if (s.job.fence != fence) {
            s.gate.leave();
            return false;
        }
        const Job &j = s.job;
        // RPTR may point into prefetched words. This is correlation, not proof.
        const bool contains = rptr < ringWords &&
            ((rptr - j.begin) & ringMask) < ((j.end - j.begin) & ringMask);
        match = {j, -1, 0, contains};
        for (unsigned i = 0; ib1 && i < j.count; ++i) {
            if (s.bases[i] != ib1) continue;
            if (match.brIndex >= 0) {
                match.brIndex = -2;
                match.brBytes = 0;
                break;
            }
            match.brIndex = int32_t(i);
            match.brBytes = s.sizes[i];
        }
        s.gate.leave();
        return true;
    }
};
} // namespace infiniti_gpu_diag

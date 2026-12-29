// SPDX-License-Identifier: BSD-2-Clause-Patent
// clang++ -std=c++17 -Wall -Wextra -Werror -I package scripts/test-infiniti-llcc.cpp
#include "InfinitiLlcc.h"
#include <cassert>
#include <cstdio>
#include <map>
#include <utility>
#include <vector>

using namespace infiniti_llcc;

namespace {
struct Controller {
    std::map<unsigned, uint32_t> bankOr, bankAnd;
    std::vector<std::pair<unsigned, uint32_t>> writes;
    unsigned missingBankSlice = UINT32_MAX;
    unsigned ignoredWrite = UINT32_MAX;
    unsigned ignoredRelease = UINT32_MAX;
    unsigned clearDelayPolls = 0;
    bool llccV6DeactivateZero = false;
    mutable unsigned clearWaitLeft = 0;
    mutable unsigned clearStatusOff = UINT32_MAX;

    uint32_t readOr(unsigned offset) const
    {
        if (offset == clearStatusOff && clearWaitLeft > 0) {
            if (--clearWaitLeft == 0) {
                auto &m = const_cast<Controller &>(*this);
                auto i = m.bankAnd.find(offset);
                if (i != m.bankAnd.end()) i->second &= ~statusActComplete;
                m.bankOr[offset] &= ~statusActComplete;
                m.clearStatusOff = UINT32_MAX;
            }
        }
        auto i = bankOr.find(offset);
        return i == bankOr.end() ? 0U : i->second;
    }
    uint32_t readAnd(unsigned offset) const
    {
        // SM8850 LLCC v6 only allows bcastAnd reads on TRP status (<0x41000) and common info (>=0x64000).
        assert(offset < regAttr0Base || offset >= regCommonHwInfo);
        auto i = bankAnd.find(offset);
        return i == bankAnd.end() ? readOr(offset) : i->second;
    }
    void writeOr(unsigned offset, uint32_t value)
    {
        writes.emplace_back(offset, value);
        if (offset == ignoredWrite) return;
        bankOr[offset] = value;
        bankAnd.erase(offset);
        if (offset >= attr0Offset(0)) return;
        const unsigned sid = offset / actStride;
        const unsigned reg = offset % actStride;
        const unsigned status = statusOffsetFor(sid);
        if (reg == actCtrlOffset && (value & actTrig)) {
            const uint32_t state = value & opcodeActivate ? statusActive :
                (llccV6DeactivateZero ? 0U : statusDeactive);
            if (!(value & opcodeActivate) && sid == ignoredRelease) return;
            bankOr[status] = state | statusActComplete;
            if ((value & opcodeActivate) && sid == missingBankSlice)
                bankAnd[status] = state; // At least one bank never completed the activation.
            else
                bankAnd.erase(status);
        } else if (reg == actClearOffset && value == actClear) {
            if (clearDelayPolls > 0) {
                clearWaitLeft = clearDelayPolls;
                clearStatusOff = status;
                return;
            }
            auto i = bankAnd.find(status);
            if (i != bankAnd.end()) i->second &= ~statusActComplete;
            bankOr[status] &= ~statusActComplete;
        }
    }
    void delayUs(unsigned) const {}
};
struct Gbif {
    mutable std::map<unsigned, uint32_t> regs;
    mutable std::vector<std::pair<unsigned, uint32_t>> writes;
    unsigned ignoredWrite = UINT32_MAX;
    unsigned corruptedWrite = UINT32_MAX;

    uint32_t read(unsigned offset) const
    {
        auto i=regs.find(offset);
        return i == regs.end() ? 0U : i->second;
    }
    void write(unsigned offset, uint32_t value) const
    {
        writes.emplace_back(offset, value);
        if (offset == ignoredWrite) return;
        regs[offset] = offset == corruptedWrite ? value ^ 1U : value;
    }
};

void setActive(Controller &io, const SliceConfig &cfg)
{
    assert(writeImage(io, cfg.sid, imageFor(cfg)));
    io.bankOr[statusOffsetFor(cfg.sid)] = statusActive;
}

bool issued(const Controller &io, const SliceConfig &cfg, uint32_t command)
{
    for (const auto &write : io.writes)
        if (write.first == actCtrlOffsetFor(cfg.sid) && write.second == (command | actTrig)) return true;
    return false;
}

void testProbe()
{
    static_assert(gbifGpuCache0 == 0x02492500 && gbifGpuCache1 == 0x09249249);
    static_assert(capacityLines(kGpuSlice.maxCapKiB) == 0x5800);
    static_assert(capacityLines(kGpuHtwSlice.maxCapKiB) == 0x0800);
    static_assert(flagOffset(flagRegisters[1], 32) == regWrsEn + 4U);
    static_assert(sizeof(kInitSlices) / sizeof(kInitSlices[0]) == 7);
    Controller io{};
    io.bankOr[regCommonHwInfo] = version6;
    io.bankOr[regCommonStatus0] = expectedBanks << 28U;
    assert(probe(io).ok);
    io.bankAnd[regCommonStatus0] = 0;
    assert(!probe(io).ok);
    io.bankAnd.erase(regCommonStatus0);
    io.bankOr[regCommonHwInfo] = 0x07000000U;
    assert(!probe(io).ok);
}

void testGpuVotes()
{
    Controller io{};
    GpuSlices owned{};
    io.bankOr[regWrsCacheableEn] = 1U;
    assert(activateGpuSlices(io, owned));
    assert(owned.gpu.voted && owned.htw.voted && gpuSlicesReady(io));
    assert(io.readOr(regWrsCacheableEn) == (sliceBit(kGpuSlice.sid) | 1U));

    // Keep the unsuccessful HTW release, clear GPU, then retry HTW alone.
    io.ignoredRelease = kGpuHtwSlice.sid;
    assert(!deactivateGpuSlices(io, owned));
    assert(!owned.gpu.pending() && owned.htw.voted);
    assert(io.readOr(statusOffsetFor(kGpuHtwSlice.sid)) == statusActive);
    io.ignoredRelease = UINT32_MAX;
    io.writes.clear();
    assert(deactivateGpuSlices(io, owned));
    assert(!owned.pending() && !issued(io, kGpuSlice, opcodeDeactivate));
    assert(!configurationMatches(io, kGpuSlice) && !configurationMatches(io, kGpuHtwSlice));
    assert(io.readOr(regWrsCacheableEn) == 1U);
}

void testFailures()
{
    GpuSlices owned{};
    Controller partial{};
    partial.missingBankSlice = kGpuHtwSlice.sid;
    partial.ignoredRelease = kGpuHtwSlice.sid;
    assert(!activateGpuSlices(partial, owned));
    assert(partial.readOr(statusOffsetFor(kGpuSlice.sid)) == statusDeactive);
    assert(!owned.gpu.pending() && owned.htw.voted);
    partial.ignoredRelease = UINT32_MAX;
    partial.missingBankSlice = UINT32_MAX;
    assert(activateGpuSlices(partial, owned));
    assert(gpuSlicesReady(partial) && deactivateGpuSlices(partial, owned));

    Controller allOnes{};
    allOnes.bankOr[regWrsCacheableEn] = UINT32_MAX & ~sliceBit(kGpuSlice.sid);
    allOnes.bankOr[regDisCapAlloc] = UINT32_MAX;
    assert(activateGpuSlices(allOnes, owned));
    assert(allOnes.readOr(regWrsCacheableEn) == (UINT32_MAX & ~sliceBit(kGpuHtwSlice.sid)));
    assert(allOnes.readOr(regDisCapAlloc) == (UINT32_MAX & ~sliceBit(kGpuSlice.sid) & ~sliceBit(kGpuHtwSlice.sid)));
    assert(deactivateGpuSlices(allOnes, owned));
    assert(allOnes.readOr(regWrsCacheableEn) == (UINT32_MAX & ~sliceBit(kGpuSlice.sid)));
    assert(allOnes.readOr(regDisCapAlloc) == UINT32_MAX);

    Controller config{};
    config.ignoredWrite = attr2Offset(kGpuSlice.sid);
    assert(!activateGpuSlices(config, owned));
    assert(config.readOr(attr1Offset(kGpuSlice.sid)) == 0);
    assert(!issued(config, kGpuSlice, opcodeActivate) && !issued(config, kGpuSlice, opcodeDeactivate));
    assert(!owned.pending());

    Controller stale{};
    stale.bankOr[statusOffsetFor(kGpuSlice.sid)] = statusActComplete;
    stale.ignoredWrite = actClearOffsetFor(kGpuSlice.sid);
    assert(!activateGpuSlices(stale, owned));
    assert(!issued(stale, kGpuSlice, opcodeActivate) && !issued(stale, kGpuSlice, opcodeDeactivate));
    assert(!owned.pending());

    Controller unknown{};
    unknown.bankOr[statusOffsetFor(kGpuSlice.sid)] = UINT32_MAX;
    assert(!activateGpuSlices(unknown, owned));
    assert(unknown.writes.empty() && !owned.pending());

    Controller delayedClear{};
    delayedClear.clearDelayPolls = 3;
    delayedClear.bankOr[statusOffsetFor(kGpuSlice.sid)] = statusActComplete;
    assert(activateGpuSlices(delayedClear, owned));
    assert(gpuSlicesReady(delayedClear));
    assert(deactivateGpuSlices(delayedClear, owned) && !owned.pending());

    Controller v6Deact{};
    v6Deact.llccV6DeactivateZero = true;
    assert(activateGpuSlices(v6Deact, owned) && gpuSlicesReady(v6Deact));
    assert(deactivateGpuSlices(v6Deact, owned) && !owned.pending());
    assert(v6Deact.readOr(statusOffsetFor(kGpuSlice.sid)) == 0U);
    assert(v6Deact.readOr(statusOffsetFor(kGpuHtwSlice.sid)) == 0U);
}

void testFirmwareOwnership()
{
    Controller adopted{};
    GpuSlices owned{};
    setActive(adopted, kGpuSlice);
    adopted.writes.clear();
    adopted.missingBankSlice = kGpuHtwSlice.sid;
    assert(!activateGpuSlices(adopted, owned));
    for (const auto &write : adopted.writes)
        assert(write.first != attr0Offset(kGpuSlice.sid) && write.first != actCtrlOffsetFor(kGpuSlice.sid));
    assert(adopted.readOr(statusOffsetFor(kGpuSlice.sid)) == statusActive && !owned.pending());

    // Status skew across banks and bcastOr attr3/policy mismatches must reject without writes.
    adopted.bankAnd[statusOffsetFor(kGpuSlice.sid)] = 0;
    adopted.writes.clear();
    assert(!activateGpuSlices(adopted, owned) && adopted.writes.empty());
    adopted.bankAnd.erase(statusOffsetFor(kGpuSlice.sid));

    const uint32_t savedAttr3 = adopted.readOr(attr3Offset(kGpuSlice.sid));
    adopted.bankOr[attr3Offset(kGpuSlice.sid)] = 0;
    adopted.writes.clear();
    assert(!activateGpuSlices(adopted, owned) && adopted.writes.empty());
    adopted.bankOr[attr3Offset(kGpuSlice.sid)] = savedAttr3;

    const uint32_t savedWrs = adopted.readOr(regWrsCacheableEn);
    adopted.bankOr[regWrsCacheableEn] = 0;
    adopted.writes.clear();
    assert(!activateGpuSlices(adopted, owned) && adopted.writes.empty());
    adopted.bankOr[regWrsCacheableEn] = savedWrs;

    adopted.bankOr[statusOffsetFor(kGpuSlice.sid)] = statusActive | statusDeactive;
    assert(!activateGpuSlices(adopted, owned) && adopted.writes.empty());
}

void testGbifLifecycle()
{
    Controller io{};
    Gbif gbif{};
    GpuSlices owned{};
    GbifRoute route{};
    assert(enableGpuCache(io, gbif, owned, route) == GbifResult::Installed);
    assert(gbif.writes.size() == 2 && gbif.writes[0].first == gbifCacheControl1 &&
        gbif.writes[1].first == gbifCacheControl0);
    assert(gpuSlicesReady(io) && route.changed);
    assert(releaseGpuCache(io, gbif, owned, route));
    assert(gbif.writes[2].first == gbifCacheControl0 && gbif.writes[3].first == gbifCacheControl1);
    assert(!route.changed && !owned.pending());
    assert(gbif.read(gbifCacheControl0) == 0 && gbif.read(gbifCacheControl1) == 0);
    assert(enableGpuCache(io, gbif, owned, route) == GbifResult::Installed);

    // A route may still exist when CX fails its write or readback. Keep
    // its backing votes until the route is confirmed clear at slumber.
    gbif.ignoredWrite = gbifCacheControl0;
    assert(!releaseGpuCache(io, gbif, owned, route));
    assert(route.changed && owned.gpu.voted && owned.htw.voted && gpuSlicesReady(io));
    assert(enableGpuCache(io, gbif, owned, route) == GbifResult::Installed);
    gbif.ignoredWrite = UINT32_MAX;
    assert(releaseGpuCache(io, gbif, owned, route));

    // A rejected control0 write leaves the old route disabled. Restore
    // control1 and release both new votes before continuing.
    gbif.ignoredWrite = gbifCacheControl0;
    assert(enableGpuCache(io, gbif, owned, route) == GbifResult::Disabled);
    assert(!owned.pending() && !route.changed && gbif.read(gbifCacheControl1) == 0);

    gbif.ignoredWrite = UINT32_MAX;
    gbif.corruptedWrite = gbifCacheControl0;
    assert(enableGpuCache(io, gbif, owned, route) == GbifResult::Uncertain);
    assert(owned.gpu.voted && owned.htw.voted && route.changed);
}

void testFirmwareRoute()
{
    Controller io{};
    Gbif gbif{};
    GpuSlices owned{};
    GbifRoute route{};
    gbif.regs[gbifCacheControl0] = gbifGpuCache0;
    gbif.regs[gbifCacheControl1] = gbifGpuCache1;
    setActive(io, kGpuSlice);
    io.writes.clear();
    assert(enableGpuCache(io, gbif, owned, route) == GbifResult::Uncertain);
    assert(io.writes.empty() && gbif.writes.empty());

    setActive(io, kGpuHtwSlice);
    io.writes.clear();
    assert(enableGpuCache(io, gbif, owned, route) == GbifResult::Installed);
    assert(releaseGpuCache(io, gbif, owned, route));
    assert(!route.changed && !owned.pending() && gpuSlicesReady(io));
    assert(io.writes.empty() && gbif.writes.empty());
}
}

int main()
{
    testProbe();
    testGpuVotes();
    testFailures();
    testFirmwareOwnership();
    testGbifLifecycle();
    testFirmwareRoute();
    std::puts("PASS LLCC probe, four-bank config, vote ownership, config rollback, GBIF rollback, firmware route, slumber and reacquire");
}

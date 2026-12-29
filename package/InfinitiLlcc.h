// SPDX-License-Identifier: BSD-2-Clause-Patent
// SM8850 (Canoe / PLK110) LLCC v6 helper.
// Offsets and activation handshake verified against OnePlusOSS sm8850
// drivers/soc/qcom/llcc-qcom.c (llcc_v6_reg_offset, canoe_data,
// llcc_update_act_ctrl, _qcom_llcc_cfg_program_v6).
#pragma once
#include <stdint.h>

namespace infiniti_llcc {

constexpr uint64_t bankPa[] = {0x31800000ULL, 0x32800000ULL, 0x31c00000ULL, 0x32c00000ULL};
constexpr uint64_t bcastOrPa = 0x34800000ULL;
constexpr uint64_t bcastAndPa = 0x34c00000ULL;
constexpr unsigned windowSize = 0x65000U;

constexpr unsigned regCommonHwInfo = 0x64000U;
constexpr unsigned regCommonStatus0 = 0x6400CU;
constexpr unsigned regAttr0Base = 0x41000U;
constexpr unsigned regAttr1Base = 0x41008U;
constexpr unsigned regAttr2Base = 0x41010U;
constexpr unsigned regAttr3Base = 0x41014U;
constexpr unsigned attrStride = 64U;

constexpr unsigned regDisCapAlloc = 0x42000U;
constexpr unsigned regStaleEn = 0x42008U;
constexpr unsigned regStaleCapEn = 0x42010U;
constexpr unsigned regMru0 = 0x42018U;
constexpr unsigned regMru1 = 0x42020U;
constexpr unsigned regAlloc0 = 0x42028U;
constexpr unsigned regAlloc1 = 0x42030U;
constexpr unsigned regAlloc2 = 0x42038U;
constexpr unsigned regAlloc3 = 0x42040U;
constexpr unsigned regWrsEn = 0x42080U;
constexpr unsigned regWrsCacheableEn = 0x42088U;

constexpr unsigned actStride = 0x1000U;
constexpr unsigned actCtrlOffset = 0x0U;
constexpr unsigned statusOffset = 0x4U;
constexpr unsigned actClearOffset = 0x8U;

constexpr uint32_t version6 = 0x06000000U;
constexpr unsigned expectedBanks = sizeof(bankPa) / sizeof(bankPa[0]);

constexpr uint32_t actTrig = 1U << 0;
constexpr uint32_t opcodeActivate = 1U << 1;
constexpr uint32_t opcodeDeactivate = 2U << 1;
constexpr uint32_t actClear = 1U << 0;

constexpr uint32_t statusActive = 1U << 0;
constexpr uint32_t statusDeactive = 1U << 1;
constexpr uint32_t statusActComplete = 1U << 4;

constexpr unsigned pollTimeoutUs = 100U;
constexpr unsigned pollStepUs = 1U;

constexpr unsigned attr0Offset(unsigned sid) { return regAttr0Base + attrStride * sid; }
constexpr unsigned attr1Offset(unsigned sid) { return regAttr1Base + attrStride * sid; }
constexpr unsigned attr2Offset(unsigned sid) { return regAttr2Base + attrStride * sid; }
constexpr unsigned attr3Offset(unsigned sid) { return regAttr3Base + attrStride * sid; }
constexpr unsigned actCtrlOffsetFor(unsigned sid) { return sid * actStride + actCtrlOffset; }
constexpr unsigned statusOffsetFor(unsigned sid) { return sid * actStride + statusOffset; }
constexpr unsigned actClearOffsetFor(unsigned sid) { return sid * actStride + actClearOffset; }

enum SliceFlag : uint32_t {
    disableCapacity = 1U << 0,
    writeScid = 1U << 1,
    writeScidCacheable = 1U << 2,
    stale = 1U << 3,
    staleOverCapacity = 1U << 4,
    mruUnderCapacity = 1U << 5,
    mruRollover = 1U << 6,
    allocateOneWay = 1U << 7,
    overCapacity = 1U << 8,
    overCapacityPriority = 1U << 9,
    victimPriority = 1U << 10,
};

struct FlagRegister {
    unsigned offset;
    SliceFlag flag;
};

constexpr FlagRegister flagRegisters[] = {
    {regDisCapAlloc, disableCapacity}, {regWrsEn, writeScid},
    {regWrsCacheableEn, writeScidCacheable}, {regStaleEn, stale},
    {regStaleCapEn, staleOverCapacity}, {regMru0, mruUnderCapacity},
    {regMru1, mruRollover}, {regAlloc0, allocateOneWay},
    {regAlloc1, overCapacity}, {regAlloc2, overCapacityPriority},
    {regAlloc3, victimPriority},
};

struct SliceConfig {
    const char *name;
    unsigned sid;
    unsigned maxCapKiB;
    uint32_t attr1;
    uint32_t attr2;
    uint32_t flags;
};

constexpr uint32_t attrs(unsigned priority, bool fixedSize, unsigned cacheMode = 0U)
{
    return (priority << 12) | (uint32_t(fixedSize) << 8) | (cacheMode & 0xFU);
}

constexpr uint32_t capacityLines(unsigned maxCapKiB)
{
    return (maxCapKiB * 1024U / expectedBanks) >> 6;
}

constexpr uint32_t defaultFlags = mruUnderCapacity | victimPriority;
// Canoe's complete activate_on_init list, llcc-qcom.c:607-713.
constexpr SliceConfig kInitSlices[] = {
    {"LLCC_CPUSS",        1, 5120, UINT32_MAX, attrs(1, false), defaultFlags | writeScid | stale},
    {"LLCC_MMUHWT",      18,  768, UINT32_MAX, attrs(1, true),  defaultFlags},
    {"LLCC_WRCACHE",     31,  512, UINT32_MAX, attrs(1, true),  defaultFlags},
    {"LLCC_LCPDARE",     30,  128, UINT32_MAX, attrs(5, true),  defaultFlags | allocateOneWay},
    {"LLCC_CPUSS_OPP",   32,    0,          0, attrs(0, true),  defaultFlags | writeScid},
    {"LLCC_CPUSS_MPAM1", 17, 2048, UINT32_MAX, attrs(1, true),  defaultFlags | writeScid | stale},
    {"LLCC_MDM_PNG_FIXED", 26, 256, 0xFF000000U, attrs(5, true), defaultFlags | writeScid},
};

constexpr SliceConfig kGpuSlice{
    "LLCC_GPU", 9, 5632, UINT32_MAX, attrs(1, true), defaultFlags | writeScidCacheable,
};
constexpr SliceConfig kGpuHtwSlice{
    "LLCC_GPUHTW", 11, 512, UINT32_MAX, attrs(1, true), defaultFlags,
};
// canoe_data (llcc-qcom.c:632-634): SCID 16, 7168 KiB, prio=1, fixed=1, cache_mode=2, stale_en=1.
// Other non-init multimedia SCIDs (left inactive here): LLCC_VIDSC0=2 (512K), LLCC_VIDVSP=4 (256K),
// LLCC_VIDDEC=5 (512K, cache_mode=2, ovcap_en=1, parent=33), LLCC_VIDEO_APV=6 (768K), LLCC_DISP_WB=23 (512K).
constexpr SliceConfig kDispSlice{
    "LLCC_DISP", 16, 7168, UINT32_MAX, attrs(1, true, 2U), defaultFlags | stale,
};

struct SliceImage {
    uint32_t attr[4];
    uint32_t flags;
};

constexpr SliceImage imageFor(const SliceConfig &cfg)
{
    return {{0, cfg.attr1, cfg.attr2, capacityLines(cfg.maxCapKiB)}, cfg.flags};
}

constexpr unsigned flagOffset(const FlagRegister &reg, unsigned sid)
{
    return reg.offset + (sid / 32U) * 4U;
}

constexpr uint32_t sliceBit(unsigned sid) { return 1U << (sid % 32U); }

struct ProbeInfo {
    uint32_t hwInfo;
    uint32_t status0;
    unsigned numBanks;
    bool ok;
};

struct SliceState {
    uint32_t attr0;
    uint32_t attr1;
    uint32_t attr2;
    uint32_t attr3;
    uint32_t statusOr;
    uint32_t statusAnd;
};

template <typename Io>
inline ProbeInfo probe(const Io &io)
{
    const uint32_t hwInfo = io.readOr(regCommonHwInfo);
    const uint32_t status0 = io.readOr(regCommonStatus0);
    const unsigned banks = (status0 >> 28) & 0xFU;
    const bool ok = (hwInfo >> 24) == (version6 >> 24) && banks == expectedBanks &&
        io.readAnd(regCommonHwInfo) == hwInfo &&
        ((io.readAnd(regCommonStatus0) >> 28) & 0xFU) == expectedBanks;
    return {hwInfo, status0, banks, ok};
}

template <typename Io>
inline SliceState readSlice(const Io &io, uint32_t sid)
{
    return {
        io.readOr(attr0Offset(sid)),
        io.readOr(attr1Offset(sid)),
        io.readOr(attr2Offset(sid)),
        io.readOr(attr3Offset(sid)),
        io.readOr(statusOffsetFor(sid)),
        io.readAnd(statusOffsetFor(sid)),
    };
}

inline bool active(const SliceState &state)
{
    return state.statusOr != UINT32_MAX && state.statusAnd != UINT32_MAX &&
        !(state.statusOr & statusDeactive) && (state.statusOr & state.statusAnd & statusActive);
}

inline bool inactive(const SliceState &state)
{
    constexpr uint32_t stateMask = statusActive | statusDeactive;
    // An untouched reset slice may have no state bits set.
    return state.statusOr != UINT32_MAX && state.statusAnd != UINT32_MAX &&
        !(state.statusOr & statusActive) &&
        (state.statusOr & stateMask) == (state.statusAnd & stateMask);
}

// PLK110 LLCC v6 accepts ATTR and policy accesses through broadcast OR.
// Individual bank ATTR0 reads caused a synchronous external abort at boot.
// AND is used for common/status checks only. An OR readback does not
// prove that every bank holds the same attributes.
template <typename Io>
bool readImage(const Io &io, unsigned sid, SliceImage &image)
{
    const unsigned offsets[] = {attr0Offset(sid), attr1Offset(sid), attr2Offset(sid), attr3Offset(sid)};
    image.flags = 0;
    for (unsigned i = 0; i < 4; ++i) {
        image.attr[i] = io.readOr(offsets[i]);
        if (i != 1 && image.attr[i] == UINT32_MAX) return false;
    }
    const uint32_t mask = sliceBit(sid);
    for (const auto &reg : flagRegisters) {
        if (io.readOr(flagOffset(reg, sid)) & mask) image.flags |= reg.flag;
    }
    return true;
}

inline bool sameImage(const SliceImage &a, const SliceImage &b)
{
    return a.flags == b.flags && a.attr[0] == b.attr[0] && a.attr[1] == b.attr[1] &&
        a.attr[2] == b.attr[2] && a.attr[3] == b.attr[3];
}

template <typename Io>
bool configurationMatches(const Io &io, const SliceConfig &cfg)
{
    SliceImage actual{};
    return readImage(io, cfg.sid, actual) && sameImage(actual, imageFor(cfg));
}

template <typename Io>
bool writeImage(Io &io, unsigned sid, const SliceImage &image)
{
    const unsigned offsets[] = {attr0Offset(sid), attr1Offset(sid), attr2Offset(sid), attr3Offset(sid)};
    for (unsigned i = 0; i < 4; ++i) {
        if (io.readOr(offsets[i]) == image.attr[i]) continue;
        io.writeOr(offsets[i], image.attr[i]);
        if (io.readOr(offsets[i]) != image.attr[i]) return false;
    }
    const uint32_t mask = sliceBit(sid);
    for (const auto &reg : flagRegisters) {
        const unsigned off = flagOffset(reg, sid);
        const uint32_t cur = io.readOr(off);
        const uint32_t expected = (image.flags & reg.flag) ? mask : 0U;
        const uint32_t next = (cur & ~mask) | expected;
        if (cur == next) continue;
        io.writeOr(off, next);
        if (io.readOr(off) != next) return false;
    }
    SliceImage actual{};
    return readImage(io, sid, actual) && sameImage(actual, image);
}

template <typename Io>
bool updateActCtrl(Io &io, unsigned sid, uint32_t opcode, bool &issued)
{
    const unsigned ctrl = actCtrlOffsetFor(sid), status = statusOffsetFor(sid);
    const unsigned clear = actClearOffsetFor(sid);
    auto clearComplete = [&]() {
        io.writeOr(clear, actClear);
        for (unsigned waited = 0;; waited += pollStepUs) {
            const uint32_t st = io.readOr(status);
            if (st == UINT32_MAX) return false;
            if (!(st & statusActComplete)) return true;
            if (waited >= pollTimeoutUs) return false;
            io.delayUs(pollStepUs);
        }
    };
    const uint32_t before = io.readOr(status);
    if (before == UINT32_MAX || io.readAnd(status) == UINT32_MAX) return false;
    if ((before & statusActComplete) && !clearComplete()) return false;
    issued = true;
    io.writeOr(ctrl, opcode | actTrig);
    io.writeOr(ctrl, opcode);
    for (unsigned waited = 0;; waited += pollStepUs) {
        const uint32_t all = io.readAnd(status);
        if (all == UINT32_MAX) return false;
        if (all & statusActComplete) break;
        if (waited >= pollTimeoutUs) return false;
        io.delayUs(pollStepUs);
    }
    for (unsigned waited = 0;; waited += pollStepUs) {
        const uint32_t any = io.readOr(status), all = io.readAnd(status);
        if (any == UINT32_MAX || all == UINT32_MAX) return false;
        const bool reached = (opcode == opcodeActivate)
            ? (!(any & statusDeactive) && (any & all & statusActive))
            : !(any & statusActive);
        if (reached) return clearComplete();
        if (waited >= pollTimeoutUs) return false;
        io.delayUs(pollStepUs);
    }
}

// Only an issued activation owns a vote. Preserve incomplete cleanup so the
// next quiescent caller can retry, including restoration of inactive settings.
struct SliceLease {
    SliceImage previous{};
    bool voted = false;
    bool changed = false;
    bool pending() const { return voted || changed; }
};

template <typename Io>
bool releaseSlice(Io &io, const SliceConfig &cfg, SliceLease &lease)
{
    if (lease.voted) {
        bool issued = false;
        if (!updateActCtrl(io, cfg.sid, opcodeDeactivate, issued)) return false;
        lease.voted = false;
    }
    if (lease.changed) {
        if (!inactive(readSlice(io, cfg.sid)) || !writeImage(io, cfg.sid, lease.previous)) return false;
        lease.changed = false;
    }
    return true;
}

template <typename Io>
bool activateSlice(Io &io, const SliceConfig &cfg, SliceLease &lease)
{
    const auto state = readSlice(io, cfg.sid);
    if (active(state)) return configurationMatches(io, cfg);
    if (!inactive(state) || !readImage(io, cfg.sid, lease.previous)) return false;
    const auto desired = imageFor(cfg);
    if (!sameImage(lease.previous, desired)) {
        lease.changed = true;
        if (!writeImage(io, cfg.sid, desired)) return false;
    }
    return updateActCtrl(io, cfg.sid, opcodeActivate, lease.voted);
}

struct GpuSlices {
    SliceLease gpu{}, htw{};
    bool pending() const { return gpu.pending() || htw.pending(); }
};

template <typename Io>
bool deactivateGpuSlices(Io &io, GpuSlices &owned)
{
    const bool htw = releaseSlice(io, kGpuHtwSlice, owned.htw);
    const bool gpu = releaseSlice(io, kGpuSlice, owned.gpu);
    return htw && gpu;
}

template <typename Io>
bool activateGpuSlices(Io &io, GpuSlices &owned)
{
    if (owned.pending() && !deactivateGpuSlices(io, owned)) return false;
    if (activateSlice(io, kGpuSlice, owned.gpu) && activateSlice(io, kGpuHtwSlice, owned.htw)) return true;
    (void)deactivateGpuSlices(io, owned);
    return false;
}

constexpr unsigned gbifCacheControl0 = 0x3c01;
constexpr unsigned gbifCacheControl1 = 0x3c02;
constexpr uint32_t gbifCacheEnable = 1U << 8;
constexpr uint32_t gpuScid = kGpuSlice.sid;
constexpr uint32_t gbifGpuCache0 = gbifCacheEnable | (gpuScid << 10) | (gpuScid << 16) | (gpuScid << 22);
constexpr uint32_t gbifGpuCache1 = gpuScid | (gpuScid << 6) | (gpuScid << 12) |
    (gpuScid << 18) | (gpuScid << 24);

enum class GbifResult { Installed, Disabled, Uncertain };

struct GbifRoute {
    uint32_t control0 = 0;
    uint32_t control1 = 0;
    bool changed = false;
};

template <typename Io>
bool restoreGbif(const Io &io, GbifRoute &route)
{
    if (!route.changed) return true;
    const uint32_t control0 = io.read(gbifCacheControl0), control1 = io.read(gbifCacheControl1);
    if ((control0 != route.control0 && control0 != gbifGpuCache0) ||
        (control1 != route.control1 && control1 != gbifGpuCache1)) return false;
    if (control0 != route.control0) io.write(gbifCacheControl0, route.control0);
    if (io.read(gbifCacheControl0) != route.control0) return false;
    if (control1 != route.control1) io.write(gbifCacheControl1, route.control1);
    if (io.read(gbifCacheControl1) != route.control1) return false;
    // The second write may have reset the first register. Only drop the
    // backing leases once the complete disabled route is visible.
    if (io.read(gbifCacheControl0) != route.control0 ||
        io.read(gbifCacheControl1) != route.control1) return false;
    route.changed = false;
    return true;
}

template <typename Io>
GbifResult configureGbif(const Io &io, bool slicesActive, GbifRoute &route)
{
    const uint32_t control0 = io.read(gbifCacheControl0), control1 = io.read(gbifCacheControl1);
    if (control0 == UINT32_MAX || control1 == UINT32_MAX) return GbifResult::Uncertain;
    if (control0 & gbifCacheEnable) {
        // An existing route is usable only if both SCIDs were verified and the
        // route agrees exactly. Never overwrite an enabled firmware route.
        return slicesActive && control0 == gbifGpuCache0 && control1 == gbifGpuCache1
            ? GbifResult::Installed : GbifResult::Uncertain;
    }
    if (!slicesActive) return GbifResult::Disabled;
    if (!route.changed) route = {control0, control1, true};
    io.write(gbifCacheControl1, gbifGpuCache1);
    if (io.read(gbifCacheControl1) == gbifGpuCache1) {
        io.write(gbifCacheControl0, gbifGpuCache0);
        if (io.read(gbifCacheControl0) == gbifGpuCache0 &&
            io.read(gbifCacheControl1) == gbifGpuCache1) return GbifResult::Installed;
    }
    return restoreGbif(io, route) ? GbifResult::Disabled : GbifResult::Uncertain;
}

template <typename Io>
bool gpuSlicesReady(const Io &io)
{
    return active(readSlice(io, kGpuSlice.sid)) && configurationMatches(io, kGpuSlice) &&
        active(readSlice(io, kGpuHtwSlice.sid)) && configurationMatches(io, kGpuHtwSlice);
}

template <typename Io, typename Gbif>
GbifResult enableGpuCache(Io &io, const Gbif &gbif, GpuSlices &owned, GbifRoute &route)
{
    const uint32_t control0 = gbif.read(gbifCacheControl0);
    if (control0 == UINT32_MAX || gbif.read(gbifCacheControl1) == UINT32_MAX) return GbifResult::Uncertain;
    // A live route may be inherited from firmware or a failed release.
    // Verify it without issuing a new vote or touching an inactive slice.
    if (control0 & gbifCacheEnable) return configureGbif(gbif, gpuSlicesReady(io), route);
    // A previous release may have stopped after disabling CNTL0. Finish
    // rollback before revoting. Do not carry an old saved route across CX.
    if (route.changed && !restoreGbif(gbif, route)) return GbifResult::Uncertain;
    const bool enabled = activateGpuSlices(io, owned) && gpuSlicesReady(io);
    auto result = configureGbif(gbif, enabled, route);
    if (result == GbifResult::Installed && !gpuSlicesReady(io)) {
        if (!route.changed || !restoreGbif(gbif, route)) return GbifResult::Uncertain;
        result = GbifResult::Disabled;
    }
    if (result == GbifResult::Disabled && owned.pending())
        (void)deactivateGpuSlices(io, owned);
    return result;
}

template <typename Io, typename Gbif>
bool releaseGpuCache(Io &io, const Gbif &gbif, GpuSlices &owned, GbifRoute &route)
{
    // The caller has drained GBIF. Drop driver-written routes before votes.
    if (!restoreGbif(gbif, route)) return false;
    if (!owned.pending()) return true;
    // A foreign route can appear between activation and publication. It
    // does not belong to us, but may still depend on our newly active SCIDs.
    const uint32_t control0 = gbif.read(gbifCacheControl0);
    if (control0 == UINT32_MAX || (control0 & gbifCacheEnable)) return false;
    return deactivateGpuSlices(io, owned);
}

inline bool shouldEnableDispSlice(bool hasDispArg, unsigned dispArg, unsigned gpuArg)
{
    return hasDispArg ? (dispArg == 1U) : (gpuArg == 1U);
}

template <typename Io>
inline bool dispSliceReady(const Io &io)
{
    return active(readSlice(io, kDispSlice.sid)) && configurationMatches(io, kDispSlice);
}

template <typename Io>
inline bool activateDispSlice(Io &io, SliceLease &owned)
{
    if (owned.pending() && !releaseSlice(io, kDispSlice, owned)) return false;
    if (activateSlice(io, kDispSlice, owned) && dispSliceReady(io)) return true;
    (void)releaseSlice(io, kDispSlice, owned);
    return false;
}

template <typename Io>
inline bool deactivateDispSlice(Io &io, SliceLease &owned)
{
    return releaseSlice(io, kDispSlice, owned);
}

} // namespace infiniti_llcc

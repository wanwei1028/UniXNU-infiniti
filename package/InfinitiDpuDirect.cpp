// SPDX-License-Identifier: BSD-2-Clause-Patent
// SM8850 (OnePlus 15 / PLK110) DPU 13.0 Zero-Copy Hardware Direct Scanout
// and Command-Mode Hardware VBlank IRQ (INTF_1_TEAR_INTR, GICv3 SPI 83 / INTID 115).
#include "InfinitiDpuDirect.h"
#include "InfinitiFrameTimeline.h"
#include "InfinitiLlcc.h"
#include "NativeDpuBackend.h"

#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOLocks.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <kern/clock.h>
#include <kern/task.h>
#include <pexpert/pexpert.h>
#include <string.h>

extern "C" {
IOLock *native_infiniti_apps_smmu_lock(void);
uint64_t mach_continuous_time(void);
IOReturn armcpu_spi_attach(uint32_t intid, bool edge, void (*handler)(void *), void *context,
                           uint32_t *readback, uint64_t *router) __attribute__((weak_import));
IOReturn armcpu_spi_mask(uint32_t intid, bool masked) __attribute__((weak_import));
uint64_t armcpu_spi_count(uint32_t intid) __attribute__((weak_import));
void native_infiniti_gpu_note_display_sleep(bool sleeping) __attribute__((weak_import));
void native_infiniti_gpu_note_display_wait(void);
void native_infiniti_touch_display_changed(void);

volatile uint32_t native_ufs_dpu_state = 0U;
}

namespace {

struct MapWin {
    IOMemoryMap *map = nullptr;
    uintptr_t va = 0;
};

bool mapMmio(MapWin &w, uint64_t pa, uint64_t sz)
{
    if (w.va) return true;
    auto *mem = IODeviceMemory::withRange(pa, sz);
    w.map = mem ? mem->map(kIOMapAnywhere | kIOMapInhibitCache) : nullptr;
    if (mem) mem->release();
    if (w.map && (!w.map->getVirtualAddress() || w.map->getLength() < sz)) {
        OSSafeReleaseNULL(w.map);
    }
    w.va = w.map ? static_cast<uintptr_t>(w.map->getVirtualAddress()) : 0;
    return w.va != 0;
}

void unmapMmio(MapWin &w)
{
    OSSafeReleaseNULL(w.map);
    w.va = 0;
}

__attribute__((noinline)) uint32_t rd(uintptr_t base, uint32_t off)
{
#if defined(__aarch64__)
    uint32_t v = 0U;
    __asm__ volatile("ldr %w0, [%1]" : "=r"(v) : "r"(base + off) : "memory");
    __asm__ volatile("dsb ld" ::: "memory");
    return v;
#else
    const uint32_t v = *reinterpret_cast<const volatile uint32_t *>(base + off);
    __asm__ volatile("dsb ld" ::: "memory");
    return v;
#endif
}

__attribute__((noinline)) void wr(uintptr_t base, uint32_t off, uint32_t v)
{
#if defined(__aarch64__)
    __asm__ volatile("str %w0, [%1]" :: "r"(v), "r"(base + off) : "memory");
    __asm__ volatile("dsb sy" ::: "memory");
#else
    *reinterpret_cast<volatile uint32_t *>(base + off) = v;
    __asm__ volatile("dsb sy" ::: "memory");
#endif
}

void cleanRangeToPoc(uintptr_t va, size_t size)
{
    uint64_t ctr = 0;
    __asm__ volatile("mrs %0, ctr_el0" : "=r"(ctr));
    const uintptr_t line = uintptr_t(4) << ((ctr >> 16) & 15U);
    for (uintptr_t a = va & ~(line - 1U); a < va + size; a += line) {
        __asm__ volatile("dc civac, %0" :: "r"(a) : "memory");
    }
    __asm__ volatile("dsb sy" ::: "memory");
}

struct DpuDirectState {
    MapWin mdss;
    MapWin smmu;
    MapWin llccOr;
    MapWin llccAnd;
    infiniti_llcc::SliceLease dispLlccOwned{};
    bool dispLlccActive = false;
    uint32_t ubwcSkipLogged = 0U;
    uintptr_t cbVa = 0;
    IOBufferMemoryDescriptor *ptBuf = nullptr;
    uintptr_t ptVa = 0;
    uint64_t  ptPa = 0;
    uint64_t  paLimit = (1ULL << 40);
    uint32_t  panel = 0xFC800000U;
    uint32_t  width = 1272U;
    uint32_t  height = 2772U;
    uint32_t  stride = 0x13E0U;
    uint32_t  oldBank = 0U;
    uint32_t  newBank = 0U;
    uint16_t  asid = INFINITI_DPU_SMMU_ASID;
    uint32_t  smrIdx = 0U;
    uint32_t  oldS2cr = 0U;
    bool      s2crSwitched = false;
    InfinitiDpuMatchedPipes pipes{};
    int       ctlIdx = -1;
    uint32_t  ctlOff = INFINITI_DPU_CTL_BASE;
    uint32_t  flushMask = 0U;
    bool      needCtlStart = false;
    int       intfIdx = -1;
    uint32_t  intfOff = INFINITI_DPU_INTF1_BASE;
    bool      live = false;
    bool      reverting = false;
    bool      tried = false;
    bool      backendRegistered = false;
    uint32_t  faults = 0U;
    uint32_t  flips = 0U;
    uint32_t  lastFlipIova = 0U;
    uint32_t  ubwcHwVer = 0U;
    bool      ubwcReady = false;
    bool      ubwcFaulted = false;
    bool      curModeUbwc = false;
    bool      forcePipeStaticWrite = false;
    uint32_t  ubwcFlips = 0U;
    uint32_t  ubwcFallbacks = 0U;
    struct SavedPipeBaseline {
        uint32_t format;
        uint32_t unpack;
        uint32_t opMode;
        uint32_t cdpCntl;
        uint32_t ubwcStatic;
        uint32_t sysCacheMode;
    } savedPipes[INFINITI_DPU_SSPP_COUNT]{};
    uint32_t  heldSlotMask = 0U;
    uint32_t  retireDrainWakePending = 0U;
    uint64_t  nextMappingSerial = 0ULL;
    uint64_t  slotRetireState[INFINITI_DPU_SLOT_COUNT]{};
    InfinitiDpuSlotMeta slotMeta[INFINITI_DPU_SLOT_COUNT]{};
    uint32_t  autorefReg = 0U;
    uint32_t  hwHzBefore = 0U;
    uint32_t  hwHzAfter = 0U;
    bool      sleepAutorefChecked = false;
    bool      sleepAutorefEnabled = true;
    volatile uint32_t autorefPaused = 0U;
    uint32_t  autorefPausedIntfOff = INFINITI_DPU_INTF1_BASE;
    uint32_t  savedAutorefReg = 0U;
    uint32_t  autorefPauses = 0U;
    uint32_t  autorefResumes = 0U;
    uint32_t  autorefSkips = 0U;
    char      status[256] = "not-started";
} gDpu;

struct VsyncIrqState {
    void (*cb)(void *) = nullptr;
    void *ctx = nullptr;
    uint64_t ticksPerSec = 19200000ULL;
    uint32_t intfIdx = 1U;
    uint32_t intfOff = INFINITI_DPU_INTF1_BASE;
    uint32_t tearIntrBase = INFINITI_DPU_INTF1_TEAR_INTR_EN;
    uint32_t otherTearIntrBase = INFINITI_DPU_INTF2_TEAR_INTR_EN;
    uint32_t mode = INFINITI_DPU_VSYNC_MODE_OFF;
    uint32_t targetMask = 0U;
    uint32_t attachRb = 0U;
    uint64_t attachRouter = 0ULL;
    uint32_t spiAttached = 0U;
    uint32_t enabled = 0U;
    uint32_t sleeping = 0U;
    uint32_t isrActive = 0U;
    uint32_t seq = 0U;
    InfinitiDpuVsyncStats stats{};
    InfinitiDpuCtlProbe ctlProbe{};
} gVsyncIrq;

uint32_t gDisplaySleeping = 0U;
uint32_t gDisplaySleepCount = 0U;
uint32_t gDisplayWakeCount = 0U;
uint64_t gDisplaySleepStartAbs = 0ULL;

constexpr unsigned kMaxScanoutAnchors = 64U;
constexpr unsigned kMaxUbwcEntries = 64U;

struct ScanoutAnchorEntry {
    uint64_t pa;
    uint32_t refs;
};

struct UbwcSurfaceEntry {
    uint64_t firstPa;
    InfinitiDpuUbwcParams params;
};

struct UbwcCompanionEntry {
    uint64_t anchorPa;
    IOMemoryDescriptor *desc;
    InfinitiDpuUbwcParams params;
    uint32_t lastEpoch;
    uint32_t lastProducer;
};

IOLock *gUbwcLock = nullptr;
bool gUbwcRegistered = false;
ScanoutAnchorEntry gScanoutAnchors[kMaxScanoutAnchors]{};
UbwcSurfaceEntry gUbwcSurfaces[kMaxUbwcEntries]{};
UbwcCompanionEntry gUbwcCompanions[kMaxUbwcEntries]{};

void clearUbwcRegistry(void)
{
    if (!gUbwcLock) return;
    IOMemoryDescriptor *toRelease[kMaxUbwcEntries]{};
    unsigned releaseCount = 0U;
    IOLockLock(gUbwcLock);
    for (unsigned i = 0U; i < kMaxScanoutAnchors; ++i) {
        gScanoutAnchors[i] = {};
    }
    for (unsigned i = 0U; i < kMaxUbwcEntries; ++i) {
        gUbwcSurfaces[i] = {};
        if (gUbwcCompanions[i].desc) {
            toRelease[releaseCount++] = gUbwcCompanions[i].desc;
        }
        gUbwcCompanions[i] = {};
    }
    IOLockUnlock(gUbwcLock);
    for (unsigned i = 0U; i < releaseCount; ++i) {
        toRelease[i]->release();
    }
}

bool programMdssUbwcTop(bool logExisting)
{
    if (!gDpu.mdss.va) return false;
    const uint32_t ver    = rd(gDpu.mdss.va, INFINITI_DPU_MDSS_UBWC_DEC_HW_VER);
    const uint32_t oldSt  = rd(gDpu.mdss.va, INFINITI_DPU_MDSS_UBWC_STATIC);
    const uint32_t oldC2  = rd(gDpu.mdss.va, INFINITI_DPU_MDSS_UBWC_CTRL_2);
    const uint32_t oldPr  = rd(gDpu.mdss.va, INFINITI_DPU_MDSS_UBWC_PRED_MODE);
    if (logExisting) {
        gDpu.ubwcHwVer = ver;
    }
    if (!infiniti_dpu_ubwc_hw_ver_ok(ver)) {
        if (logExisting) {
            IOLog("Infiniti DPU13: UBWC dec ver=%#x unsupported (static=%#x ctrl2=%#x pred=%#x)\n",
                  ver, oldSt, oldC2, oldPr);
        }
        return false;
    }
    const bool needWrite = logExisting ||
                           oldSt != INFINITI_DPU_UBWC_STATIC_VAL ||
                           oldC2 != INFINITI_DPU_UBWC_CTRL_2_VAL ||
                           oldPr != INFINITI_DPU_UBWC_PRED_MODE_VAL;
    if (!needWrite) return true;
    wr(gDpu.mdss.va, INFINITI_DPU_MDSS_UBWC_STATIC, INFINITI_DPU_UBWC_STATIC_VAL);
    wr(gDpu.mdss.va, INFINITI_DPU_MDSS_UBWC_CTRL_2, INFINITI_DPU_UBWC_CTRL_2_VAL);
    wr(gDpu.mdss.va, INFINITI_DPU_MDSS_UBWC_PRED_MODE, INFINITI_DPU_UBWC_PRED_MODE_VAL);
    const uint32_t rbSt = rd(gDpu.mdss.va, INFINITI_DPU_MDSS_UBWC_STATIC);
    const uint32_t rbC2 = rd(gDpu.mdss.va, INFINITI_DPU_MDSS_UBWC_CTRL_2);
    const uint32_t rbPr = rd(gDpu.mdss.va, INFINITI_DPU_MDSS_UBWC_PRED_MODE);
    IOLog("Infiniti DPU13: UBWC top %s ver=%#x static=%#x->%#x ctrl2=%#x->%#x pred=%#x->%#x\n",
          logExisting ? "init" : "restored", ver, oldSt, rbSt, oldC2, rbC2, oldPr, rbPr);
    return infiniti_dpu_ubwc_decoder_matches(ver, rbSt, rbC2, rbPr);
}

struct LlccWindowIo {
    uintptr_t orVa;
    uintptr_t andVa;
    uint32_t readOr(unsigned off) const { return rd(orVa, off); }
    uint32_t readAnd(unsigned off) const { return rd(andVa, off); }
    void writeOr(unsigned off, uint32_t val) const { wr(orVa, off, val); }
    void delayUs(unsigned us) const { IODelay(us); }
};

void initDispLlcc(void)
{
    unsigned dispArg = 0U, gpuArg = 0U;
    const bool hasDispArg = PE_parse_boot_argn("llcc-disp", &dispArg, sizeof(dispArg));
    (void)PE_parse_boot_argn("llcc-gpu", &gpuArg, sizeof(gpuArg));
    if (!infiniti_llcc::shouldEnableDispSlice(hasDispArg, dispArg, gpuArg)) {
        return;
    }
    if (!mapMmio(gDpu.llccOr, infiniti_llcc::bcastOrPa, infiniti_llcc::windowSize) ||
        !mapMmio(gDpu.llccAnd, infiniti_llcc::bcastAndPa, infiniti_llcc::windowSize)) {
        IOLog("Infiniti DPU13: LLCC_DISP map failed or=%u and=%u\n",
              unsigned(gDpu.llccOr.va != 0), unsigned(gDpu.llccAnd.va != 0));
        unmapMmio(gDpu.llccOr);
        unmapMmio(gDpu.llccAnd);
        return;
    }
    LlccWindowIo io{gDpu.llccOr.va, gDpu.llccAnd.va};
    const auto info = infiniti_llcc::probe(io);
    if (!info.ok) {
        IOLog("Infiniti DPU13: LLCC_DISP probe failed hw=%#x sts0=%#x banks=%u\n",
              info.hwInfo, info.status0, info.numBanks);
        unmapMmio(gDpu.llccOr);
        unmapMmio(gDpu.llccAnd);
        return;
    }
    const bool ok = infiniti_llcc::activateDispSlice(io, gDpu.dispLlccOwned);
    const auto st = infiniti_llcc::readSlice(io, infiniti_llcc::kDispSlice.sid);
    if (!ok) {
        IOLog("Infiniti DPU13: LLCC_DISP(scid=16) activation failed sts=%#x/%#x attr=(%#x,%#x,%#x,%#x) pending=%u\n",
              st.statusOr, st.statusAnd, st.attr0, st.attr1, st.attr2, st.attr3,
              unsigned(gDpu.dispLlccOwned.pending()));
        if (!gDpu.dispLlccOwned.pending()) {
            unmapMmio(gDpu.llccOr);
            unmapMmio(gDpu.llccAnd);
        }
        return;
    }
    uint32_t firstOld = 0U, firstRb = 0U;
    for (uint32_t p = 0U; p < gDpu.pipes.count; ++p) {
        const uint32_t base = gDpu.pipes.base_offs[p];
        const uint32_t cur = gDpu.savedPipes[p].sysCacheMode;
        const uint32_t want = infiniti_dpu_pack_sys_cache_mode(
            cur, true, INFINITI_DPU_SSPP_SYS_CACHE_DISP_SCID, false);
        if (cur == 0xFFFFFFFFU) {
            for (uint32_t q = 0U; q < p; ++q) {
                if (gDpu.savedPipes[q].sysCacheMode != 0xFFFFFFFFU) {
                    wr(gDpu.mdss.va, gDpu.pipes.base_offs[q] + INFINITI_DPU_SSPP_SYS_CACHE_MODE,
                       gDpu.savedPipes[q].sysCacheMode);
                }
            }
            const bool rel = infiniti_llcc::deactivateDispSlice(io, gDpu.dispLlccOwned);
            IOLog("Infiniti DPU13: LLCC_DISP pipe[%u] syscache unreadable; released=%u\n", p, unsigned(rel));
            if (!gDpu.dispLlccOwned.pending()) {
                unmapMmio(gDpu.llccOr);
                unmapMmio(gDpu.llccAnd);
            }
            return;
        }
        wr(gDpu.mdss.va, base + INFINITI_DPU_SSPP_SYS_CACHE_MODE, want);
        const uint32_t rb = rd(gDpu.mdss.va, base + INFINITI_DPU_SSPP_SYS_CACHE_MODE);
        if (p == 0U) {
            firstOld = cur;
            firstRb = rb;
        }
        if (rb != want) {
            for (uint32_t q = 0U; q <= p; ++q) {
                const uint32_t qbase = gDpu.pipes.base_offs[q];
                if (gDpu.savedPipes[q].sysCacheMode != 0xFFFFFFFFU) {
                    wr(gDpu.mdss.va, qbase + INFINITI_DPU_SSPP_SYS_CACHE_MODE, gDpu.savedPipes[q].sysCacheMode);
                }
            }
            const bool rel = infiniti_llcc::deactivateDispSlice(io, gDpu.dispLlccOwned);
            IOLog("Infiniti DPU13: LLCC_DISP pipe[%u] syscache rb mismatch want=%#x got=%#x; released=%u\n",
                  p, want, rb, unsigned(rel));
            if (!gDpu.dispLlccOwned.pending()) {
                unmapMmio(gDpu.llccOr);
                unmapMmio(gDpu.llccAnd);
            }
            return;
        }
    }
    gDpu.dispLlccActive = true;
    IOLog("Infiniti DPU13: LLCC_DISP(scid=16) active sts=%#x/%#x vote=%u pipes=%u syscache=%#x->%#x\n",
          st.statusOr, st.statusAnd, unsigned(gDpu.dispLlccOwned.voted), gDpu.pipes.count, firstOld, firstRb);
}

void restoreAndReleaseDispLlcc(void)
{
    if (gDpu.dispLlccActive && gDpu.mdss.va) {
        for (uint32_t p = 0U; p < gDpu.pipes.count; ++p) {
            const uint32_t saved = gDpu.savedPipes[p].sysCacheMode;
            if (saved != 0xFFFFFFFFU) {
                wr(gDpu.mdss.va, gDpu.pipes.base_offs[p] + INFINITI_DPU_SSPP_SYS_CACHE_MODE, saved);
            }
        }
        gDpu.dispLlccActive = false;
    }
    if (gDpu.dispLlccOwned.pending() && gDpu.llccOr.va && gDpu.llccAnd.va) {
        LlccWindowIo io{gDpu.llccOr.va, gDpu.llccAnd.va};
        const bool ok = infiniti_llcc::probe(io).ok && infiniti_llcc::deactivateDispSlice(io, gDpu.dispLlccOwned);
        IOLog("Infiniti DPU13: LLCC_DISP(scid=16) release=%u pending=%u\n",
              unsigned(ok), unsigned(gDpu.dispLlccOwned.pending()));
    }
    if (!gDpu.dispLlccOwned.pending()) {
        unmapMmio(gDpu.llccOr);
        unmapMmio(gDpu.llccAnd);
    }
}

void saveAndProgramPipeQos(bool logExisting, bool forceLinearCdp)
{
    if (!gDpu.mdss.va) return;
    const bool curUbwc = !forceLinearCdp && __atomic_load_n(&gDpu.curModeUbwc, __ATOMIC_ACQUIRE);
    const uint32_t wantCdp = curUbwc ? INFINITI_DPU_CDP_CNTL_UBWC : INFINITI_DPU_CDP_CNTL_LINEAR;
    for (uint32_t p = 0U; p < gDpu.pipes.count; ++p) {
        const uint32_t base = gDpu.pipes.base_offs[p];
        const uint32_t rec  = gDpu.pipes.rec0_offs[p];
        if (logExisting) {
            auto &b = gDpu.savedPipes[p];
            b.format       = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_FORMAT);
            b.unpack       = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_UNPACK);
            b.opMode       = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_OP_MODE);
            b.cdpCntl      = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_CDP_CNTL);
            b.ubwcStatic   = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_UBWC_STATIC_CTRL);
            b.sysCacheMode = rd(gDpu.mdss.va, base + INFINITI_DPU_SSPP_SYS_CACHE_MODE);
            IOLog("Infiniti DPU13: pipe[%u] baseline base=%#x rec=%#x fmt=%#x unpack=%#x op=%#x cdp=%#x ubwc=%#x syscache=%#x\n",
                  p, base, rec, b.format, b.unpack, b.opMode, b.cdpCntl, b.ubwcStatic, b.sysCacheMode);
        }
        const uint32_t curDanger = rd(gDpu.mdss.va, base + INFINITI_DPU_SSPP_DANGER_LUT);
        const uint32_t curSafe   = rd(gDpu.mdss.va, base + INFINITI_DPU_SSPP_SAFE_LUT);
        const uint32_t curCreq0  = rd(gDpu.mdss.va, base + INFINITI_DPU_SSPP_CREQ_LUT_0);
        const uint32_t curCreq1  = rd(gDpu.mdss.va, base + INFINITI_DPU_SSPP_CREQ_LUT_1);
        const uint32_t curQos    = rd(gDpu.mdss.va, base + INFINITI_DPU_SSPP_QOS_CTRL);
        const uint32_t curCdp    = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_CDP_CNTL);
        const bool qosDiff = logExisting ||
                             curDanger != INFINITI_DPU_DANGER_LUT_VAL ||
                             curSafe   != INFINITI_DPU_SAFE_LUT_VAL ||
                             curCreq0  != INFINITI_DPU_CREQ_LUT_0_VAL ||
                             curCreq1  != INFINITI_DPU_CREQ_LUT_1_VAL ||
                             curQos    != INFINITI_DPU_QOS_CTRL_DANGER_SAFE_EN ||
                             curCdp    != wantCdp;
        if (qosDiff) {
            wr(gDpu.mdss.va, base + INFINITI_DPU_SSPP_DANGER_LUT, INFINITI_DPU_DANGER_LUT_VAL);
            wr(gDpu.mdss.va, base + INFINITI_DPU_SSPP_SAFE_LUT, INFINITI_DPU_SAFE_LUT_VAL);
            wr(gDpu.mdss.va, base + INFINITI_DPU_SSPP_CREQ_LUT_0, INFINITI_DPU_CREQ_LUT_0_VAL);
            wr(gDpu.mdss.va, base + INFINITI_DPU_SSPP_CREQ_LUT_1, INFINITI_DPU_CREQ_LUT_1_VAL);
            wr(gDpu.mdss.va, base + INFINITI_DPU_SSPP_QOS_CTRL, INFINITI_DPU_QOS_CTRL_DANGER_SAFE_EN);
            wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_CDP_CNTL, wantCdp);
            if (!logExisting) {
                IOLog("Infiniti DPU13: pipe[%u] QoS/CDP restored (qos=%#x danger=%#x safe=%#x cdp=%#x->%#x)\n",
                      p, curQos, curDanger, curSafe, curCdp, wantCdp);
            }
        }
        if (!logExisting && curUbwc) {
            const uint32_t curFmt = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_FORMAT);
            const uint32_t curSt  = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_UBWC_STATIC_CTRL);
            if (curFmt != INFINITI_DPU_UBWC_FORMAT_RGB8 || curSt != INFINITI_DPU_UBWC_STATIC_CTRL_RGB8) {
                gDpu.forcePipeStaticWrite = true;
            }
        }
        if (!logExisting && gDpu.dispLlccActive && gDpu.llccOr.va && gDpu.llccAnd.va) {
            LlccWindowIo io{gDpu.llccOr.va, gDpu.llccAnd.va};
            if (infiniti_llcc::dispSliceReady(io)) {
                const uint32_t curSc = rd(gDpu.mdss.va, base + INFINITI_DPU_SSPP_SYS_CACHE_MODE);
                const uint32_t wantSc = infiniti_dpu_pack_sys_cache_mode(
                    curSc, true, INFINITI_DPU_SSPP_SYS_CACHE_DISP_SCID, false);
                if (curSc != 0xFFFFFFFFU && curSc != wantSc) {
                    wr(gDpu.mdss.va, base + INFINITI_DPU_SSPP_SYS_CACHE_MODE, wantSc);
                }
            }
        }
    }
}

bool checkAndLatchUbwcErrors(const char *where)
{
    if (!gDpu.mdss.va || !__atomic_load_n(&gDpu.curModeUbwc, __ATOMIC_ACQUIRE)) {
        return false;
    }
    bool tripped = false;
    for (uint32_t p = 0U; p < gDpu.pipes.count; ++p) {
        const uint32_t rec = gDpu.pipes.rec0_offs[p];
        const uint32_t ubwcErr = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_UBWC_ERROR_STATUS);
        const uint32_t metaErr = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_META_ERROR_STATUS);
        const bool uBad = (ubwcErr != 0xFFFFFFFFU) && ((ubwcErr & INFINITI_DPU_UBWC_ERR_MASK) != 0U);
        const bool mBad = (metaErr != 0xFFFFFFFFU) && ((metaErr & INFINITI_DPU_UBWC_ERR_MASK) != 0U);
        if (!uBad && !mBad) continue;
        wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_UBWC_ERROR_STATUS, INFINITI_DPU_UBWC_ERR_CLEAR);
        wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_META_ERROR_STATUS, INFINITI_DPU_UBWC_ERR_CLEAR);
        __atomic_store_n(&gDpu.ubwcReady, false, __ATOMIC_RELEASE);
        __atomic_fetch_add(&gDpu.ubwcFallbacks, 1U, __ATOMIC_RELAXED);
        if (!__atomic_exchange_n(&gDpu.ubwcFaulted, true, __ATOMIC_ACQ_REL)) {
            IOLog("Infiniti DPU13: UBWC decode fault (%s) pipe=%u iova=%#x ubwc_err=%#x meta_err=%#x; disabling UBWC\n",
                  where ? where : "?", p, __atomic_load_n(&gDpu.lastFlipIova, __ATOMIC_RELAXED), ubwcErr, metaErr);
        }
        tripped = true;
    }
    return tripped;
}

uint32_t readIntfFrames(uintptr_t mdssVa, uint32_t intfOff)
{
    const uint32_t cfg = rd(mdssVa, intfOff + INFINITI_DPU_INTF_CONFIG);
    const uint32_t ar  = rd(mdssVa, intfOff + INFINITI_DPU_INTF_TEAR_AUTOREF);
    if (((cfg | ar) & (1U << 31)) != 0U) {
        const uint32_t mdpFc = rd(mdssVa, intfOff + INFINITI_DPU_INTF_MDP_FRAMES);
        if (mdpFc != 0xFFFFFFFFU) {
            return mdpFc;
        }
    }
    return rd(mdssVa, intfOff + INFINITI_DPU_INTF_FRAMES);
}

bool readIntfFramesActive(uintptr_t mdssVa, uint32_t intfOff, uint32_t *fcOut)
{
    if (fcOut) *fcOut = 0U;
    if (!mdssVa) return false;
    const uint32_t timingEn = rd(mdssVa, intfOff + INFINITI_DPU_INTF_TIMING_EN);
    const uint32_t cfg      = rd(mdssVa, intfOff + INFINITI_DPU_INTF_CONFIG);
    const uint32_t ar       = rd(mdssVa, intfOff + INFINITI_DPU_INTF_TEAR_AUTOREF);
    bool useMdp = false;
    if (!infiniti_dpu_intf_fc_active(timingEn, cfg, ar, &useMdp)) {
        return false;
    }
    const uint32_t fc = rd(mdssVa, intfOff + (useMdp ? INFINITI_DPU_INTF_MDP_FRAMES : INFINITI_DPU_INTF_FRAMES));
    if (fc == 0xFFFFFFFFU) {
        return false;
    }
    if (fcOut) *fcOut = fc;
    return true;
}

bool adaptiveWaitStep(uint32_t &elapsedUs, uint32_t budgetUs)
{
    bool shouldSleep = false;
    const uint32_t stepUs = infiniti_dpu_wait_next_step_us(elapsedUs, budgetUs, &shouldSleep);
    if (stepUs == 0U) {
        return false;
    }
    if (shouldSleep) {
        delay_for_interval(stepUs, kMicrosecondScale);
    } else {
        IODelay(stepUs);
    }
    elapsedUs += stepUs;
    return true;
}

// SM8850 QSMMU-v500: strictly CB_TLBIASID (0x610) + CB_TLBSYNC (0x7F0)=1.
// NEVER write CB_TLBIALL (0x618).
bool tlbInvalidate(uintptr_t cbVa, uint16_t asid)
{
    if (!cbVa || asid == 0U) return false;
    wr(cbVa, INFINITI_DPU_SMMU_CB_TLBIASID, static_cast<uint32_t>(asid));
    wr(cbVa, INFINITI_DPU_SMMU_CB_TLBSYNC, 1U);
    uint32_t elapsedUs = 0U;
    for (;;) {
        if ((rd(cbVa, INFINITI_DPU_SMMU_CB_TLBSTATUS) & 1U) == 0U) {
            return true;
        }
        if (!adaptiveWaitStep(elapsedUs, 10000U)) {
            break;
        }
    }
    return (rd(cbVa, INFINITI_DPU_SMMU_CB_TLBSTATUS) & 1U) == 0U;
}

int slotIndexOfIova(uint32_t iova)
{
    if (iova < INFINITI_DPU_SLOT_BASE) return -1;
    const uint64_t off = static_cast<uint64_t>(iova) - INFINITI_DPU_SLOT_BASE;
    const uint64_t idx = off / INFINITI_DPU_SLOT_BYTES;
    if (idx >= INFINITI_DPU_SLOT_COUNT) return -1;
    return static_cast<int>(idx);
}

bool waitFlushClear(uint32_t mask, int maxLoops, unsigned delayUs)
{
    if (!gDpu.mdss.va || !mask) return true;
    const uint64_t budget64 = (maxLoops > 0) ? (static_cast<uint64_t>(maxLoops) * delayUs) : 0ULL;
    const uint32_t budgetUs = (budget64 > 0xFFFFFFFFULL) ? 0xFFFFFFFFU : static_cast<uint32_t>(budget64);
    uint32_t elapsedUs = 0U;
    for (;;) {
        if ((rd(gDpu.mdss.va, gDpu.ctlOff + INFINITI_DPU_CTL_FLUSH) & mask) == 0U) {
            return true;
        }
        if (!adaptiveWaitStep(elapsedUs, budgetUs)) {
            break;
        }
    }
    return (rd(gDpu.mdss.va, gDpu.ctlOff + INFINITI_DPU_CTL_FLUSH) & mask) == 0U;
}

bool sleepAutorefEnabled(void)
{
    if (!gDpu.sleepAutorefChecked) {
        unsigned en = 1U;
        PE_parse_boot_argn("dpu-sleep-autoref", &en, sizeof(en));
        gDpu.sleepAutorefEnabled = (en != 0U);
        gDpu.sleepAutorefChecked = true;
    }
    return gDpu.sleepAutorefEnabled;
}

uint32_t activeCommandIntfOff(void)
{
    if (gVsyncIrq.spiAttached != 0U || gVsyncIrq.mode != INFINITI_DPU_VSYNC_MODE_OFF) {
        return gVsyncIrq.intfOff;
    }
    if (gDpu.intfIdx >= 0) {
        return gDpu.intfOff;
    }
    return INFINITI_DPU_INTF1_BASE;
}

// Run only across a sleep transition, never per frame. FLUSH clearing is
// not enough to conclude the split pipes have both left the last slot.
// Check the same MDP frame source on each read. While AUTOREF is disabled
// readIntfFrames() can otherwise switch to the unrelated INTF counter.
bool waitPanelFrame(uint32_t intfOff, uint32_t frames, uint32_t &advanced)
{
    advanced = 0U;
    const uintptr_t mdss = gDpu.mdss.va;
    if (!mdss) return false;
    const uint32_t first = rd(mdss, intfOff + INFINITI_DPU_INTF_MDP_FRAMES);
    if (first == 0xFFFFFFFFU) return false;
    uint32_t elapsedUs = 0U;
    do {
        const uint32_t now = rd(mdss, intfOff + INFINITI_DPU_INTF_MDP_FRAMES);
        if (infiniti_dpu_frames_advanced(first, now, frames)) {
            advanced = now - first;
            const uint32_t line = rd(mdss, intfOff + INFINITI_DPU_INTF_TEAR_LINE);
            if (!infiniti_dpu_transfer_idle(line, gDpu.height)) continue;
            if (!__atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE)) return true;
            if (gDpu.pipes.count == 0U || gDpu.pipes.count > INFINITI_DPU_SSPP_COUNT ||
                __atomic_load_n(&gDpu.lastFlipIova, __ATOMIC_ACQUIRE) != gDpu.panel) return false;
            bool onPanel = true;
            for (uint32_t p = 0U; p < gDpu.pipes.count; ++p) {
                const uint32_t rec = gDpu.pipes.rec0_offs[p];
                if (rd(mdss, rec + INFINITI_DPU_REC_CUR_SRC0_ADDR) != gDpu.panel ||
                    rd(mdss, rec + INFINITI_DPU_REC_SRC0_ADDR) != gDpu.panel) {
                    onPanel = false;
                    break;
                }
            }
            if (onPanel) return true;
        }
    } while (adaptiveWaitStep(elapsedUs, frames == 1U ? 20000U : 26000U));
    return false;
}

void pauseAutorefForSleep(void)
{
    if (!gDpu.mdss.va || __atomic_load_n(&gDpu.autorefPaused, __ATOMIC_ACQUIRE) != 0U) return;
    if (!sleepAutorefEnabled()) return;

    const uint32_t intfOff = activeCommandIntfOff();
    const uint32_t timingEn = rd(gDpu.mdss.va, intfOff + INFINITI_DPU_INTF_TIMING_EN);
    const uint32_t teEn     = rd(gDpu.mdss.va, intfOff + INFINITI_DPU_INTF_TEAR_EN);
    const uint32_t curAr    = rd(gDpu.mdss.va, intfOff + INFINITI_DPU_INTF_TEAR_AUTOREF);
    if (!infiniti_dpu_autoref_should_pause(true,
                                           __atomic_load_n(&gDpu.autorefPaused, __ATOMIC_ACQUIRE) != 0U,
                                           timingEn, teEn, curAr)) {
        return;
    }

    // A failed blank drain must leave refresh running. Stopping while a
    // slot is still active lets wake issue a flush against stale pipe state.
    bool flushed = true;
    if (__atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE) && gDpu.pipes.pipe_flush_mask != 0U) {
        flushed = waitFlushClear(gDpu.pipes.pipe_flush_mask, 40, 500U);
    }
    uint32_t advanced = 0U;
    if (!flushed || !waitPanelFrame(intfOff, 2U, advanced)) {
        if (++gDpu.autorefSkips <= 8U)
            IOLog("Infiniti DPU13: keeping autoref active, blank not drained flush=%u df=%u\n",
                  unsigned(flushed), advanced);
        return;
    }

    gDpu.savedAutorefReg = curAr;
    gDpu.autorefPausedIntfOff = intfOff;
    const uint32_t paused = infiniti_dpu_autoref_pause_value(curAr);
    wr(gDpu.mdss.va, intfOff + INFINITI_DPU_INTF_TEAR_AUTOREF, paused);
    const uint32_t rb = rd(gDpu.mdss.va, intfOff + INFINITI_DPU_INTF_TEAR_AUTOREF);
    if (rb != paused) {
        // Do not leave the interface with an indeterminate cadence.
        wr(gDpu.mdss.va, intfOff + INFINITI_DPU_INTF_TEAR_AUTOREF, curAr);
        const uint32_t restored = rd(gDpu.mdss.va, intfOff + INFINITI_DPU_INTF_TEAR_AUTOREF);
        gDpu.sleepAutorefEnabled = false;
        __atomic_store_n(&gDpu.autorefPaused, restored == curAr ? 0U : 1U, __ATOMIC_RELEASE);
        IOLog("Infiniti DPU13: autoref pause mismatch want=%#x rb=%#x restore=%#x\n",
              paused, rb, restored);
        return;
    }
    __atomic_store_n(&gDpu.autorefPaused, 1U, __ATOMIC_RELEASE);
    gDpu.autorefPauses++;
    if (gDpu.autorefPauses <= 8U || (gDpu.autorefPauses & 15U) == 0U) {
        IOLog("Infiniti DPU13: sleep autoref paused off=%#x ar=%#x->%#x flushed=%u df=%u cnt=%u\n",
              intfOff, curAr, rb, unsigned(flushed),
              advanced, gDpu.autorefPauses);
    }
}

void resumeAutorefIfPaused(const char *reason, bool triggerFlush, bool waking = false)
{
    if (!gDpu.mdss.va) return;
    if (__atomic_exchange_n(&gDpu.autorefPaused, 0U, __ATOMIC_ACQ_REL) == 0U) return;

    const uint32_t intfOff = gDpu.autorefPausedIntfOff;
    const uint32_t restoreVal = infiniti_dpu_autoref_restore_value(gDpu.savedAutorefReg);
    wr(gDpu.mdss.va, intfOff + INFINITI_DPU_INTF_TEAR_AUTOREF, restoreVal);
    uint32_t rb = rd(gDpu.mdss.va, intfOff + INFINITI_DPU_INTF_TEAR_AUTOREF);
    if (rb != restoreVal) {
        wr(gDpu.mdss.va, intfOff + INFINITI_DPU_INTF_TEAR_AUTOREF, restoreVal);
        rb = rd(gDpu.mdss.va, intfOff + INFINITI_DPU_INTF_TEAR_AUTOREF);
        if (rb != restoreVal) {
            gDpu.sleepAutorefEnabled = false;
            __atomic_store_n(&gDpu.autorefPaused, 1U, __ATOMIC_RELEASE);
            IOLog("Infiniti DPU13: autoref restore mismatch want=%#x rb=%#x\n", restoreVal, rb);
            return;
        }
    }
    gDpu.autorefResumes++;

    uint32_t flushWritten = 0U;
    bool kickedStart = false;
    bool latched = true;
    const bool isLive = __atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE);
    if (triggerFlush && isLive && gDpu.flushMask != 0U) {
        flushWritten = gDpu.flushMask;
        wr(gDpu.mdss.va, gDpu.ctlOff + INFINITI_DPU_CTL_FLUSH, flushWritten);
        if (gDpu.needCtlStart) {
            wr(gDpu.mdss.va, gDpu.ctlOff + INFINITI_DPU_CTL_START, 1U);
            kickedStart = true;
        }
        latched = waitFlushClear(gDpu.pipes.pipe_flush_mask, 32, 500U);
        if (infiniti_dpu_autoref_need_wake_kick(triggerFlush, isLive, gDpu.flushMask,
                                                gDpu.needCtlStart, latched)) {
            wr(gDpu.mdss.va, gDpu.ctlOff + INFINITI_DPU_CTL_START, 1U);
            kickedStart = true;
            latched = waitFlushClear(gDpu.pipes.pipe_flush_mask, 32, 500U);
        }
        if (!latched) {
            gDpu.sleepAutorefEnabled = false;
            gDpu.sleepAutorefChecked = true;
            IOLog("Infiniti DPU13: wake autoref latch timeout (off=%#x kick=%u); disabling sleep autoref pause\n",
                  intfOff, unsigned(kickedStart));
        }
    }
    if (waking && latched && isLive && flushWritten) {
        // Delay backlight traffic until a fresh frame and an idle WR_PTR.
        // This is not a TX_COMPLETE IRQ and cannot count distinct frames.
        uint32_t advanced = 0U;
        const bool settled = waitPanelFrame(intfOff, 1U, advanced);
        if (!settled) gDpu.sleepAutorefEnabled = false;
        if (!settled || gDpu.autorefResumes <= 8U)
            IOLog("Infiniti DPU13: wake panel settled=%u df=%u\n", unsigned(settled), advanced);
    }
    if (gDpu.autorefResumes <= 8U || (gDpu.autorefResumes & 15U) == 0U) {
        IOLog("Infiniti DPU13: wake autoref resumed (%s) off=%#x ar=%#x rb=%#x flush=%#x kick=%u latched=%u cnt=%u\n",
              reason ? reason : "?", intfOff, restoreVal, rb, flushWritten,
              unsigned(kickedStart), unsigned(latched), gDpu.autorefResumes);
    }
}

bool writePipesAndFlush(uint32_t slotIova, uint32_t stride, const InfinitiDpuUbwcParams *ubwc, bool waitPrev)
{
    if (waitPrev && gDpu.pipes.pipe_flush_mask != 0U) {
        // Prevent writing split-pipe REC0 addresses across an in-flight previous latch.
        const bool clear = waitFlushClear(gDpu.pipes.pipe_flush_mask, 100, 100U);
        if (!clear && ubwc) return false;
    }
    if (checkAndLatchUbwcErrors("flip") && ubwc != nullptr) {
        return false;
    }
    const bool prevUbwc = __atomic_load_n(&gDpu.curModeUbwc, __ATOMIC_ACQUIRE);
    const bool wantUbwc = (ubwc != nullptr);
    const bool modeChange = (wantUbwc != prevUbwc) || gDpu.forcePipeStaticWrite;
    const uint32_t prevIova = __atomic_load_n(&gDpu.lastFlipIova, __ATOMIC_RELAXED);
    const int prevSlot = (slotIova != prevIova) ? slotIndexOfIova(prevIova) : -1;
    const int newSlot  = (slotIova != prevIova) ? slotIndexOfIova(slotIova) : -1;
    if (prevSlot >= 0) {
        uint32_t rFrame = 0U;
        const bool hasFc = (gDpu.intfIdx >= 0 && gDpu.mdss.va) &&
                           readIntfFramesActive(gDpu.mdss.va, gDpu.intfOff, &rFrame);
        const uint64_t oldSt = __atomic_load_n(&gDpu.slotRetireState[prevSlot], __ATOMIC_RELAXED);
        const uint32_t nextGen = infiniti_dpu_retire_gen(oldSt) + 1U;
        __atomic_store_n(&gDpu.slotRetireState[prevSlot],
                         infiniti_dpu_retire_pack(nextGen, true, hasFc, rFrame),
                         __ATOMIC_RELEASE);
    }
    // Always record the slot base IOVA (never slotIova + pixelOffset) so scanout-sync equality checks hold.
    if (slotIova != prevIova) {
        __atomic_store_n(&gDpu.lastFlipIova, slotIova, __ATOMIC_RELEASE);
    }
    for (uint32_t p = 0U; p < gDpu.pipes.count; ++p) {
        const uint32_t rec = gDpu.pipes.rec0_offs[p];
        if (wantUbwc) {
            if (modeChange) {
                wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_FORMAT, INFINITI_DPU_UBWC_FORMAT_RGB8);
                wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_UNPACK, INFINITI_DPU_UBWC_UNPACK_RGBA);
                wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_OP_MODE, gDpu.savedPipes[p].opMode | INFINITI_DPU_REC_OP_BWC_EN | INFINITI_DPU_REC_OP_PE_OVERRIDE);
                wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_CDP_CNTL, INFINITI_DPU_CDP_CNTL_UBWC);
                wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_UBWC_STATIC_CTRL, INFINITI_DPU_UBWC_STATIC_CTRL_RGB8);
                wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_UBWC_ERROR_STATUS, INFINITI_DPU_UBWC_ERR_CLEAR);
                wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_META_ERROR_STATUS, INFINITI_DPU_UBWC_ERR_CLEAR);
            }
            wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_SRC0_ADDR, infiniti_dpu_ubwc_flip_src0_iova(slotIova, ubwc));
            wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_SRC1_ADDR, 0U);
            wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_SRC2_ADDR, slotIova);
            wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_SRC3_ADDR, 0U);
            wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_YSTRIDE0, infiniti_dpu_pack_ystride0(ubwc->pixelPitch, ubwc->metaPitch));
            wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_YSTRIDE1, 0U);
        } else {
            if (modeChange) {
                const uint32_t savedCdp = gDpu.savedPipes[p].cdpCntl;
                const uint32_t linCdp = (savedCdp != 0U && savedCdp != 0xFFFFFFFFU &&
                                         savedCdp != INFINITI_DPU_CDP_CNTL_UBWC)
                                            ? savedCdp
                                            : INFINITI_DPU_CDP_CNTL_LINEAR;
                wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_FORMAT, gDpu.savedPipes[p].format);
                wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_UNPACK, gDpu.savedPipes[p].unpack);
                wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_OP_MODE, gDpu.savedPipes[p].opMode & ~INFINITI_DPU_REC_OP_BWC_EN);
                wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_CDP_CNTL, linCdp);
                const uint32_t savedUbwcStatic = gDpu.savedPipes[p].ubwcStatic;
                wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_UBWC_STATIC_CTRL,
                   savedUbwcStatic != 0xFFFFFFFFU ? savedUbwcStatic : 0U);
                wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_SRC1_ADDR, 0U);
                wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_SRC2_ADDR, 0U);
                wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_SRC3_ADDR, 0U);
                wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_YSTRIDE1, 0U);
            }
            wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_SRC0_ADDR, slotIova);
            const uint32_t wantStr = stride & 0xFFFFU;
            if (rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_YSTRIDE0) != wantStr) {
                wr(gDpu.mdss.va, rec + INFINITI_DPU_REC_YSTRIDE0, wantStr);
            }
        }
    }
    gDpu.forcePipeStaticWrite = false;
    __atomic_store_n(&gDpu.curModeUbwc, wantUbwc, __ATOMIC_RELEASE);
    wr(gDpu.mdss.va, gDpu.ctlOff + INFINITI_DPU_CTL_FLUSH, gDpu.flushMask);
    if (gDpu.needCtlStart) {
        wr(gDpu.mdss.va, gDpu.ctlOff + INFINITI_DPU_CTL_START, 1U);
    }
    if (newSlot >= 0) {
        const uint64_t oldSt = __atomic_load_n(&gDpu.slotRetireState[newSlot], __ATOMIC_RELAXED);
        const uint32_t nextGen = infiniti_dpu_retire_gen(oldSt) + 1U;
        __atomic_store_n(&gDpu.slotRetireState[newSlot],
                         infiniti_dpu_retire_pack(nextGen, false, false, 0U),
                         __ATOMIC_RELEASE);
    }
    return true;
}

void releasePageTables(void)
{
    if (gDpu.ptBuf) {
        gDpu.ptBuf->complete();
        OSSafeReleaseNULL(gDpu.ptBuf);
    }
    __atomic_store_n(&gDpu.ptVa, static_cast<uintptr_t>(0), __ATOMIC_RELEASE);
    gDpu.ptPa = 0;
}

// 1-write atomic rollback: restore S2CR[smrIdx] to UEFI's untouched CB3,
// then shut down our private high context bank.
void bankBackLocked(void)
{
    if (gDpu.smmu.va && gDpu.s2crSwitched) {
        wr(gDpu.smmu.va, 0xC00U + 4U * gDpu.smrIdx, gDpu.oldS2cr);
        gDpu.s2crSwitched = false;
    }
    if (gDpu.cbVa) {
        wr(gDpu.cbVa, INFINITI_DPU_SMMU_CB_SCTLR, 0U);
        (void)tlbInvalidate(gDpu.cbVa, gDpu.asid);
        wr(gDpu.cbVa, INFINITI_DPU_SMMU_CB_FSR, rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_FSR));
    }
}

void bankBack(void)
{
    auto *lock = native_infiniti_apps_smmu_lock();
    if (lock) IOLockLock(lock);
    bankBackLocked();
    if (lock) IOLockUnlock(lock);
}

bool probeFlushMode(uint32_t *lastFlushOut)
{
    const uint32_t pipeMask = gDpu.pipes.pipe_flush_mask;
    const uint32_t pipeAndCtl = pipeMask | INFINITI_DPU_CTL_FLUSH_CTL_BIT;

    wr(gDpu.mdss.va, gDpu.ctlOff + INFINITI_DPU_CTL_FLUSH, pipeMask);
    if (waitFlushClear(pipeMask, 50, 500U)) {
        gDpu.flushMask = pipeMask;
        gDpu.needCtlStart = false;
        if (lastFlushOut) *lastFlushOut = rd(gDpu.mdss.va, gDpu.ctlOff + INFINITI_DPU_CTL_FLUSH);
        return true;
    }
    wr(gDpu.mdss.va, gDpu.ctlOff + INFINITI_DPU_CTL_FLUSH, pipeAndCtl);
    if (waitFlushClear(pipeMask, 50, 500U)) {
        gDpu.flushMask = pipeAndCtl;
        gDpu.needCtlStart = false;
        if (lastFlushOut) *lastFlushOut = rd(gDpu.mdss.va, gDpu.ctlOff + INFINITI_DPU_CTL_FLUSH);
        return true;
    }
    wr(gDpu.mdss.va, gDpu.ctlOff + INFINITI_DPU_CTL_START, 1U);
    if (waitFlushClear(pipeMask, 50, 500U)) {
        gDpu.flushMask = pipeAndCtl;
        gDpu.needCtlStart = true;
        if (lastFlushOut) *lastFlushOut = rd(gDpu.mdss.va, gDpu.ctlOff + INFINITI_DPU_CTL_FLUSH);
        return true;
    }
    if (lastFlushOut) *lastFlushOut = rd(gDpu.mdss.va, gDpu.ctlOff + INFINITI_DPU_CTL_FLUSH);
    return false;
}

void maybeCheckAutoref120(void)
{
    if (gDpu.intfIdx < 0 || !gDpu.mdss.va) return;
    uint32_t arArg = 1U;
    (void)PE_parse_boot_argn("dpu-autoref", &arArg, sizeof(arArg));
    const uint32_t ar0 = rd(gDpu.mdss.va, gDpu.intfOff + INFINITI_DPU_INTF_TEAR_AUTOREF);
    gDpu.autorefReg = ar0;
    const uint32_t bf0 = readIntfFrames(gDpu.mdss.va, gDpu.intfOff);
    IOSleep(50);
    const uint32_t bf1 = readIntfFrames(gDpu.mdss.va, gDpu.intfOff);
    gDpu.hwHzBefore = (bf1 - bf0) * 20U;
    gDpu.hwHzAfter  = gDpu.hwHzBefore;
    if (arArg == 1U && (ar0 & 0x80000000U) != 0U && (ar0 & 0xFFFFU) > 1U) {
        wr(gDpu.mdss.va, gDpu.intfOff + INFINITI_DPU_INTF_TEAR_AUTOREF, 0x80000001U);
        const uint32_t af0 = readIntfFrames(gDpu.mdss.va, gDpu.intfOff);
        IOSleep(100);
        const uint32_t af1 = readIntfFrames(gDpu.mdss.va, gDpu.intfOff);
        if (af1 <= af0) {
            wr(gDpu.mdss.va, gDpu.intfOff + INFINITI_DPU_INTF_TEAR_AUTOREF, ar0);
            IOLog("Infiniti DPU13: 120Hz autoref reverted (ar0=%#x af=%u->%u)\n", ar0, af0, af1);
        } else {
            gDpu.autorefReg = rd(gDpu.mdss.va, gDpu.intfOff + INFINITI_DPU_INTF_TEAR_AUTOREF);
            gDpu.hwHzAfter  = (af1 - af0) * 10U;
            IOLog("Infiniti DPU13: 120Hz autoref active (%#x->%#x hwHz=%u->%u)\n",
                  ar0, gDpu.autorefReg, gDpu.hwHzBefore, gDpu.hwHzAfter);
        }
    }
}

void sanitizeStrayDsi(uint64_t pa, unsigned idx)
{
    MapWin dsi;
    if (!mapMmio(dsi, pa, INFINITI_DPU_DSI_SIZE)) {
        IOLog("Infiniti DPU13: stray DSI%u map failed (pa=%#llx)\n", idx, static_cast<unsigned long long>(pa));
        return;
    }
    const uint32_t before = rd(dsi.va, INFINITI_DPU_DSI_INT_CTRL);
    wr(dsi.va, INFINITI_DPU_DSI_ERR_INT_MASK0, 0xFFFFFFFFU);
    wr(dsi.va, INFINITI_DPU_DSI_INT_CTRL, INFINITI_DPU_DSI_INT_CTRL_W1C);
    wr(dsi.va, INFINITI_DPU_DSI_INT_CTRL, 0U);
    const uint32_t after = rd(dsi.va, INFINITI_DPU_DSI_INT_CTRL);
    unmapMmio(dsi);
    IOLog("Infiniti DPU13: sanitized stray DSI%u INT_CTRL %#x->%#x\n", idx, before, after);
}

uint32_t sanitizeMdssIrqs(uintptr_t mdssVa, uint32_t initMdssSt, uint32_t intfIdx, uint32_t intfOff)
{
    // Mask every unused MDP / MDP2 / HIST / INTF0..3 / INTF_TEAR source before clearing.
    wr(mdssVa, INFINITI_DPU_MDP_INTR_EN, 0U);
    wr(mdssVa, INFINITI_DPU_MDP_INTR2_EN, 0U);
    wr(mdssVa, INFINITI_DPU_MDP_HIST_INTR_EN, 0U);
    for (uint32_t i = 0U; i < INFINITI_DPU_INTF_COUNT; ++i) {
        const uint32_t io = INFINITI_DPU_INTF_BASE + i * INFINITI_DPU_INTF_STEP;
        wr(mdssVa, io + INFINITI_DPU_INTF_INTR_EN, 0U);
    }
    wr(mdssVa, INFINITI_DPU_INTF1_TEAR_INTR_EN, 0U);
    wr(mdssVa, INFINITI_DPU_INTF2_TEAR_INTR_EN, 0U);

    // W1C clear all pending status bits.
    wr(mdssVa, INFINITI_DPU_MDP_INTR_CLEAR, 0xFFFFFFFFU);
    wr(mdssVa, INFINITI_DPU_MDP_INTR2_CLEAR, 0xFFFFFFFFU);
    wr(mdssVa, INFINITI_DPU_MDP_HIST_INTR_CLR, 0xFFFFFFFFU);
    for (uint32_t i = 0U; i < INFINITI_DPU_INTF_COUNT; ++i) {
        const uint32_t io = INFINITI_DPU_INTF_BASE + i * INFINITI_DPU_INTF_STEP;
        wr(mdssVa, io + INFINITI_DPU_INTF_INTR_CLR, 0xFFFFFFFFU);
    }
    wr(mdssVa, INFINITI_DPU_INTF1_TEAR_INTR_CLR, 0xFFFFFFFFU);
    wr(mdssVa, INFINITI_DPU_INTF2_TEAR_INTR_CLR, 0xFFFFFFFFU);

    // Only map DSI0/DSI1 if UEFI left stray DSI summary bits asserted.
    if ((initMdssSt & INFINITI_DPU_MDSS_HW_INTR_DSI0) != 0U) {
        sanitizeStrayDsi(INFINITI_DPU_DSI0_PA, 0U);
    }
    if ((initMdssSt & INFINITI_DPU_MDSS_HW_INTR_DSI1) != 0U) {
        sanitizeStrayDsi(INFINITI_DPU_DSI1_PA, 1U);
    }

    uint32_t afterSt = rd(mdssVa, INFINITI_DPU_MDSS_HW_INTR_STATUS);
    if ((afterSt & INFINITI_DPU_MDSS_HW_INTR_DSI0) != 0U && (initMdssSt & INFINITI_DPU_MDSS_HW_INTR_DSI0) == 0U) {
        sanitizeStrayDsi(INFINITI_DPU_DSI0_PA, 0U);
        afterSt = rd(mdssVa, INFINITI_DPU_MDSS_HW_INTR_STATUS);
    }
    if ((afterSt & INFINITI_DPU_MDSS_HW_INTR_DSI1) != 0U && (initMdssSt & INFINITI_DPU_MDSS_HW_INTR_DSI1) == 0U) {
        sanitizeStrayDsi(INFINITI_DPU_DSI1_PA, 1U);
        afterSt = rd(mdssVa, INFINITI_DPU_MDSS_HW_INTR_STATUS);
    }
    if (afterSt != 0U) {
        const uint32_t mdpSt   = rd(mdssVa, INFINITI_DPU_MDP_INTR_STATUS);
        const uint32_t mdp2St  = rd(mdssVa, INFINITI_DPU_MDP_INTR2_STATUS);
        const uint32_t histSt  = rd(mdssVa, INFINITI_DPU_MDP_HIST_INTR_ST);
        const uint32_t intfSt  = rd(mdssVa, intfOff + INFINITI_DPU_INTF_INTR_ST);
        const uint32_t tear1St = rd(mdssVa, INFINITI_DPU_INTF1_TEAR_INTR_ST);
        const uint32_t tear2St = rd(mdssVa, INFINITI_DPU_INTF2_TEAR_INTR_ST);
        IOLog("Infiniti DPU13: sanitizeMdssIrqs residual mdss=%#x->%#x blocking=%u "
              "mdp=%#x mdp2=%#x hist=%#x intf%u=%#x tear1=%#x tear2=%#x\n",
              initMdssSt, afterSt, unsigned(infiniti_dpu_mdss_intr_is_blocking(afterSt)),
              mdpSt, mdp2St, histSt, intfIdx, intfSt, tear1St, tear2St);
    }
    return afterSt;
}

// Primary GICv3 SPI 83 (INTID 115) ISR: O(1), zero locks, zero allocations, zero IOLog.
void infinitiMdssVsyncIsr(void *)
{
    __atomic_fetch_add(&gVsyncIrq.isrActive, 1U, __ATOMIC_ACQ_REL);

    const uintptr_t mdssVa   = gDpu.mdss.va;
    const uint32_t intfOff   = gVsyncIrq.intfOff;
    const uint32_t tearBase  = gVsyncIrq.tearIntrBase;
    const uint32_t otherTear = gVsyncIrq.otherTearIntrBase;
    if (!mdssVa ||
        __atomic_load_n(&gVsyncIrq.enabled, __ATOMIC_ACQUIRE) == 0U ||
        __atomic_load_n(&gVsyncIrq.sleeping, __ATOMIC_ACQUIRE) != 0U ||
        __atomic_load_n(&gVsyncIrq.stats.storm_tripped, __ATOMIC_ACQUIRE) != 0U) {
        if (mdssVa) {
            wr(mdssVa, tearBase + INFINITI_DPU_TEAR_INTR_EN_OFF, 0U);
        }
        if (armcpu_spi_mask) {
            (void)armcpu_spi_mask(INFINITI_DPU_MDSS_INTID, true);
        }
        __atomic_fetch_sub(&gVsyncIrq.isrActive, 1U, __ATOMIC_RELEASE);
        return;
    }

    const uint32_t tearSt = rd(mdssVa, tearBase + INFINITI_DPU_TEAR_INTR_ST_OFF);
    if (tearSt != 0U) {
        wr(mdssVa, tearBase + INFINITI_DPU_TEAR_INTR_CLR_OFF, tearSt);
    }

    uint64_t absNow = 0ULL;
    uint64_t contNow = 0ULL;
    uint32_t frame = 0U;
    uint32_t rdptr = 0U;
    if ((tearSt & gVsyncIrq.targetMask) != 0U) {
        absNow  = mach_absolute_time();
        contNow = mach_continuous_time();
        frame   = readIntfFrames(mdssVa, intfOff);
        rdptr   = rd(mdssVa, intfOff + INFINITI_DPU_INTF_TEAR_RDPTR) & 0xFFFFU;
    }

    // Even/odd seqlock write around stats update for lock-free snapshot reads.
    __atomic_fetch_add(&gVsyncIrq.seq, 1U, __ATOMIC_ACQ_REL);
    const InfinitiDpuVsyncAction act = infiniti_dpu_vsync_stats_step(
        &gVsyncIrq.stats, tearSt, absNow, contNow, gVsyncIrq.ticksPerSec, frame, rdptr);
    // Sample only the existing TE interrupt. Leave interrupt enables, W1C
    // ownership, scanout retirement and the vblank decision unchanged.
    if (act == INFINITI_DPU_VSYNC_ACT_VBLANK && gVsyncIrq.ctlProbe.mask &&
        __atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE)) {
        infiniti_dpu_ctl_probe_sample(&gVsyncIrq.ctlProbe,
                                      rd(mdssVa, INFINITI_DPU_MDP_INTR2_STATUS), frame);
    }
    __atomic_fetch_add(&gVsyncIrq.seq, 1U, __ATOMIC_RELEASE);

    if (act == INFINITI_DPU_VSYNC_ACT_VBLANK) {
        void (*cb)(void *) = __atomic_load_n(&gVsyncIrq.cb, __ATOMIC_ACQUIRE);
        if (cb) {
            cb(gVsyncIrq.ctx);
        }
    } else if (act == INFINITI_DPU_VSYNC_ACT_SPURIOUS) {
        const uint32_t st1 = rd(mdssVa, INFINITI_DPU_MDP_INTR_STATUS);
        if (st1 != 0U) wr(mdssVa, INFINITI_DPU_MDP_INTR_CLEAR, st1);
        const uint32_t st2 = rd(mdssVa, INFINITI_DPU_MDP_INTR2_STATUS);
        if (st2 != 0U) wr(mdssVa, INFINITI_DPU_MDP_INTR2_CLEAR, st2);
        const uint32_t sth = rd(mdssVa, INFINITI_DPU_MDP_HIST_INTR_ST);
        if (sth != 0U) wr(mdssVa, INFINITI_DPU_MDP_HIST_INTR_CLR, sth);
        const uint32_t sti = rd(mdssVa, intfOff + INFINITI_DPU_INTF_INTR_ST);
        if (sti != 0U) wr(mdssVa, intfOff + INFINITI_DPU_INTF_INTR_CLR, sti);
        const uint32_t stOther = rd(mdssVa, otherTear + INFINITI_DPU_TEAR_INTR_ST_OFF);
        if (stOther != 0U) wr(mdssVa, otherTear + INFINITI_DPU_TEAR_INTR_CLR_OFF, stOther);
    } else if (act == INFINITI_DPU_VSYNC_ACT_STORM) {
        wr(mdssVa, tearBase + INFINITI_DPU_TEAR_INTR_EN_OFF, 0U);
        wr(mdssVa, tearBase + INFINITI_DPU_TEAR_INTR_CLR_OFF, 0xFFFFFFFFU);
        if (armcpu_spi_mask) {
            (void)armcpu_spi_mask(INFINITI_DPU_MDSS_INTID, true);
        }
        __atomic_store_n(&gVsyncIrq.enabled, 0U, __ATOMIC_RELEASE);
        void (*cb)(void *) = __atomic_load_n(&gVsyncIrq.cb, __ATOMIC_ACQUIRE);
        if (cb) {
            cb(gVsyncIrq.ctx);
        }
    }

    __atomic_fetch_sub(&gVsyncIrq.isrActive, 1U, __ATOMIC_RELEASE);
}

void drainVsyncIsr(void)
{
    uint32_t elapsedUs = 0U;
    for (;;) {
        if (__atomic_load_n(&gVsyncIrq.isrActive, __ATOMIC_ACQUIRE) == 0U) {
            break;
        }
        if (!adaptiveWaitStep(elapsedUs, 2000U)) {
            break;
        }
    }
}

// Writer checks include wait-loop polls. Count the final answer for a matched
// surface, never a tentative clear on one alias if another alias blocks it.
// No surface identities, page addresses or frame numbers leave the driver.
struct WriterProbe {
    uint32_t enabled;
    uint32_t seen[INFINITI_DPU_SLOT_COUNT];
    uint64_t held, busy, clear, noFc, sameFc, generations;
} gWriterProbe;

struct WriterSample {
    uint64_t sameRetire;
    unsigned slot;
    bool noFc;
};

void noteWriterClear(const WriterSample &sample)
{
    if (!sample.sameRetire) {
        __atomic_fetch_add(sample.noFc ? &gWriterProbe.noFc : &gWriterProbe.clear, 1ULL, __ATOMIC_RELAXED);
        return;
    }
    __atomic_fetch_add(&gWriterProbe.sameFc, 1ULL, __ATOMIC_RELAXED);
    // A delayed reader may lose a race with the next flip. Count only distinct
    // generations we can still match, without touching retirement ownership.
    auto *seen = &gWriterProbe.seen[sample.slot];
    const uint32_t tag = infiniti_dpu_retire_gen(sample.sameRetire) + 1U;
    uint32_t prior = __atomic_load_n(seen, __ATOMIC_RELAXED);
    if (prior != tag &&
        __atomic_load_n(&gDpu.slotRetireState[sample.slot], __ATOMIC_ACQUIRE) == sample.sameRetire &&
        __atomic_compare_exchange_n(seen, &prior, tag, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {
        __atomic_fetch_add(&gWriterProbe.generations, 1ULL, __ATOMIC_RELAXED);
    }
}

bool iovaInUseImpl(uint32_t iova, bool requireFcWhenCurValid, WriterSample *writer = nullptr)
{
    if (!__atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE) || !gDpu.mdss.va || iova == 0U || gDpu.pipes.count == 0U) {
        return false;
    }
    uint32_t srcs[INFINITI_DPU_SSPP_COUNT]{};
    uint32_t curs[INFINITI_DPU_SSPP_COUNT]{};
    uint32_t src2s[INFINITI_DPU_SSPP_COUNT]{};
    uint32_t cur2s[INFINITI_DPU_SSPP_COUNT]{};
    for (uint32_t p = 0U; p < gDpu.pipes.count; ++p) {
        const uint32_t rec = gDpu.pipes.rec0_offs[p];
        srcs[p]  = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_SRC0_ADDR);
        curs[p]  = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_CUR_SRC0_ADDR);
        src2s[p] = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_SRC2_ADDR);
        cur2s[p] = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_CUR_SRC2_ADDR);
    }
    const bool flushPending = (rd(gDpu.mdss.va, gDpu.ctlOff + INFINITI_DPU_CTL_FLUSH) & gDpu.pipes.pipe_flush_mask) != 0U;
    const int sIdx = slotIndexOfIova(iova);
    uint64_t st = (sIdx >= 0) ? __atomic_load_n(&gDpu.slotRetireState[sIdx], __ATOMIC_SEQ_CST) : 0ULL;
    const bool retiring = (sIdx >= 0) && infiniti_dpu_retire_is_valid(st);
    const uint32_t retireFc = retiring ? infiniti_dpu_retire_frame(st) : 0U;
    uint32_t curFc = 0U;
    const bool hasFc = retiring && infiniti_dpu_retire_has_fc(st) &&
                       (gDpu.intfIdx >= 0) && readIntfFramesActive(gDpu.mdss.va, gDpu.intfOff, &curFc);
    const bool busy = infiniti_dpu_slot_hw_busy_planes(iova, srcs, curs, src2s, cur2s, gDpu.pipes.count,
                                                       flushPending, retiring, hasFc, retireFc, curFc,
                                                       requireFcWhenCurValid);
    if (writer && !busy && retiring) {
        // Reuse this decision's register snapshot. No extra MMIO. The only
        // stricter FC check that would change a clear answer is equality here.
        if (!hasFc) {
            writer->noFc = true;
        } else if (curFc == retireFc && !writer->sameRetire) {
            writer->slot = static_cast<unsigned>(sIdx);
            writer->sameRetire = st;
        }
    }
    if (!busy && sIdx >= 0 && retiring &&
        (requireFcWhenCurValid || !hasFc || curFc != retireFc)) {
        const uint64_t cleared = infiniti_dpu_retire_pack(infiniti_dpu_retire_gen(st), false, false, 0U);
        if (__atomic_compare_exchange_n(&gDpu.slotRetireState[sIdx], &st, cleared, false,
                                        __ATOMIC_SEQ_CST, __ATOMIC_RELAXED)) {
            __atomic_store_n(&gDpu.retireDrainWakePending, 1U, __ATOMIC_SEQ_CST);
        }
    }
    return busy;
}

bool infinitiDpuScanoutBusy(void *, uint64_t surfaceKey)
{
    if (!surfaceKey || !__atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE)) {
        return false;
    }
    WriterSample sample{};
    bool observe = false;
    for (uint32_t s = 0U; s < INFINITI_DPU_SLOT_COUNT; ++s) {
        InfinitiDpuSlotKey key{};
        if (!infiniti_dpu_slot_meta_snapshot(&gDpu.slotMeta[s], &key)) {
            continue;
        }
        if (key.first != surfaceKey) {
            continue;
        }
        const uint32_t heldMask = __atomic_load_n(&gDpu.heldSlotMask, __ATOMIC_SEQ_CST);
        const uint32_t lastFlip = __atomic_load_n(&gDpu.lastFlipIova, __ATOMIC_ACQUIRE);
        const bool slotHeld = __atomic_load_n(&gDpu.reverting, __ATOMIC_ACQUIRE) ||
                              ((heldMask & (1U << s)) != 0U) || (lastFlip == key.iova);
        observe = __atomic_load_n(&gWriterProbe.enabled, __ATOMIC_RELAXED) != 0U;
        const bool busy = slotHeld || iovaInUseImpl(key.iova, false, observe ? &sample : nullptr);
        if (infiniti_dpu_slot_is_scanout_busy(true, &key, surfaceKey, slotHeld, busy)) {
            if (observe) {
                __atomic_fetch_add(slotHeld ? &gWriterProbe.held : &gWriterProbe.busy, 1ULL, __ATOMIC_RELAXED);
            }
            return true;
        }
    }
    if (observe) noteWriterClear(sample);
    return false;
}

uint32_t infinitiDpuActiveScanoutKeys(void *, native_dpu::SurfaceKey *outKeys, uint32_t maxKeys)
{
    if (!outKeys || !maxKeys || !__atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE)) {
        return 0U;
    }
    const uint32_t heldMask = __atomic_load_n(&gDpu.heldSlotMask, __ATOMIC_ACQUIRE);
    const uint32_t lastFlip = __atomic_load_n(&gDpu.lastFlipIova, __ATOMIC_ACQUIRE);
    uint32_t count = 0U;
    for (uint32_t s = 0U; s < INFINITI_DPU_SLOT_COUNT && count < maxKeys; ++s) {
        const uint64_t rst = __atomic_load_n(&gDpu.slotRetireState[s], __ATOMIC_ACQUIRE);
        const uint32_t slotIova = INFINITI_DPU_SLOT_BASE + s * INFINITI_DPU_SLOT_BYTES;
        const bool active = __atomic_load_n(&gDpu.reverting, __ATOMIC_ACQUIRE) ||
                            ((heldMask & (1U << s)) != 0U) ||
                            (lastFlip == slotIova) ||
                            infiniti_dpu_retire_is_valid(rst);
        if (!active) {
            continue;
        }
        InfinitiDpuSlotKey key{};
        if (!infiniti_dpu_slot_meta_snapshot(&gDpu.slotMeta[s], &key)) {
            continue;
        }
        outKeys[count].first         = key.first;
        outKeys[count].middle        = key.middle;
        outKeys[count].last          = key.last;
        outKeys[count].iova          = key.iova;
        outKeys[count].pages         = key.pages;
        outKeys[count].mappingSerial = key.mapping_serial;
        ++count;
    }
    return count;
}

const NativeDpuBackendOps gInfinitiDpuBackendOps = {
    native_dpu::kBackendAbiVersion,
    sizeof(NativeDpuBackendOps),
    native_dpu::kCapSmmuLeafAudit,
    "InfinitiDpu13",
    nullptr,
    nullptr,                       // start
    nullptr,                       // stop
    nullptr,                       // canScanout
    nullptr,                       // present
    nullptr,                       // blank
    nullptr,                       // pollLatched
    nullptr,                       // querySurfaceFences
    &infinitiDpuScanoutBusy,       // scanoutBusy
    nullptr,                       // scanoutReleased
    &infinitiDpuActiveScanoutKeys, // activeScanoutKeys
    nullptr,                       // setRefreshRate
    nullptr,                       // getRefreshRate
    nullptr,                       // scheduleVfpDcs
};

void deactivateScanoutSync(void)
{
    __atomic_store_n(&gDpu.live, false, __ATOMIC_RELEASE);
    __atomic_store_n(&gDpu.heldSlotMask, 0U, __ATOMIC_SEQ_CST);
    __atomic_store_n(&gDpu.retireDrainWakePending, 0U, __ATOMIC_RELEASE);
    for (uint32_t s = 0U; s < INFINITI_DPU_SLOT_COUNT; ++s) {
        infiniti_dpu_slot_meta_clear(&gDpu.slotMeta[s]);
        const uint64_t prev = __atomic_load_n(&gDpu.slotRetireState[s], __ATOMIC_RELAXED);
        const uint32_t nextGen = infiniti_dpu_retire_gen(prev) + 1U;
        __atomic_store_n(&gDpu.slotRetireState[s],
                         infiniti_dpu_retire_pack(nextGen, false, false, 0U),
                         __ATOMIC_RELEASE);
    }
    if (gDpu.backendRegistered && native_dpu_unregister_backend) {
        native_dpu_unregister_backend(&gInfinitiDpuBackendOps);
        gDpu.backendRegistered = false;
    }
    if (native_dpu_scanout_released) {
        native_dpu_scanout_released();
    }
}

}  // namespace

extern "C" bool
infiniti_dpu_direct_start(uint64_t panel_pa, uint32_t width, uint32_t height, uint32_t stride, uint32_t mode)
{
    if (__atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE) || gDpu.tried || mode == 0U) {
        return __atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE);
    }
    gDpu.tried = true;
    if (panel_pa == 0ULL || panel_pa > 0xFFFFFFFFULL || (panel_pa & 0xFFFULL) != 0ULL ||
        width == 0U || height == 0U || stride == 0U || stride > 0xFFFFU) {
        snprintf(gDpu.status, sizeof(gDpu.status), "refused:bad-geom");
        IOLog("Infiniti DPU13: refused invalid panel geometry pa=%#llx %ux%u stride=%u\n",
              static_cast<unsigned long long>(panel_pa), width, height, stride);
        return false;
    }
    gDpu.panel  = static_cast<uint32_t>(panel_pa);
    gDpu.width  = width;
    gDpu.height = height;
    gDpu.stride = stride;

    auto *smmuLock = native_infiniti_apps_smmu_lock();
    if (!smmuLock) {
        snprintf(gDpu.status, sizeof(gDpu.status), "refused:no-smmu-lock");
        IOLog("Infiniti DPU13: refused apps_smmu lock unavailable\n");
        return false;
    }

    if (!mapMmio(gDpu.mdss, INFINITI_DPU_MDSS_PA, INFINITI_DPU_MDSS_SIZE) ||
        !mapMmio(gDpu.smmu, INFINITI_DPU_SMMU_PA, INFINITI_DPU_SMMU_SIZE)) {
        snprintf(gDpu.status, sizeof(gDpu.status), "refused:mmio-map");
        IOLog("Infiniti DPU13: refused MMIO map failed\n");
        unmapMmio(gDpu.smmu);
        return false;
    }

    const uint32_t mdssVer = rd(gDpu.mdss.va, INFINITI_DPU_MDSS_HW_VER);
    const uint32_t mdpVer  = rd(gDpu.mdss.va, INFINITI_DPU_MDP_HW_VER);
    if (mdssVer != INFINITI_DPU_HW_VER_DPU13 || mdpVer != INFINITI_DPU_HW_VER_DPU13) {
        snprintf(gDpu.status, sizeof(gDpu.status), "refused:ver=%x/%x", mdssVer, mdpVer);
        IOLog("Infiniti DPU13: refused unexpected version mdss=%#x mdp=%#x\n", mdssVer, mdpVer);
        unmapMmio(gDpu.smmu);
        return false;
    }

    // 1. Dynamic census of all 10 SSPP REC0 blocks (VIG0..3, DMA0..5).
    const InfinitiDpuSsppDesc *table = infiniti_dpu_sspp_table();
    InfinitiDpuPipeSample samples[INFINITI_DPU_SSPP_COUNT]{};
    unsigned nonZeroPipes = 0U;
    for (uint32_t i = 0U; i < INFINITI_DPU_SSPP_COUNT; ++i) {
        const uint32_t rec = table[i].rec0;
        samples[i].addr     = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_SRC0_ADDR);
        samples[i].cur_addr = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_CUR_SRC0_ADDR);
        samples[i].stride   = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_YSTRIDE0);
        samples[i].src_size = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_SRC_SIZE);
        samples[i].src_xy   = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_SRC_XY);
        samples[i].out_size = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_OUT_SIZE);
        samples[i].fmt      = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_FORMAT);
        if ((samples[i].addr != 0U && samples[i].addr != 0xFFFFFFFFU) ||
            (samples[i].src_size != 0U && samples[i].src_size != 0xFFFFFFFFU)) {
            ++nonZeroPipes;
            IOLog("Infiniti DPU13: rec0 %s off=%#x addr=%#x cur=%#x stride=%#x src=%#x xy=%#x out=%#x fmt=%#x\n",
                  table[i].name, rec, samples[i].addr, samples[i].cur_addr, samples[i].stride,
                  samples[i].src_size, samples[i].src_xy, samples[i].out_size, samples[i].fmt);
        }
    }

    // 2. Census of CTL0..5 and active INTF0..3.
    InfinitiDpuCtlSample ctls[INFINITI_DPU_CTL_COUNT]{};
    for (uint32_t c = 0U; c < INFINITI_DPU_CTL_COUNT; ++c) {
        const uint32_t co = INFINITI_DPU_CTL_BASE + c * INFINITI_DPU_CTL_STEP;
        ctls[c].layer0       = rd(gDpu.mdss.va, co + INFINITI_DPU_CTL_LAYER0);
        ctls[c].layer1       = rd(gDpu.mdss.va, co + INFINITI_DPU_CTL_LAYER1);
        ctls[c].top          = rd(gDpu.mdss.va, co + INFINITI_DPU_CTL_TOP);
        ctls[c].flush        = rd(gDpu.mdss.va, co + INFINITI_DPU_CTL_FLUSH);
        ctls[c].intf_active  = rd(gDpu.mdss.va, co + INFINITI_DPU_CTL_INTF_ACTIVE);
        ctls[c].fetch_active = rd(gDpu.mdss.va, co + INFINITI_DPU_CTL_FETCH_ACTIVE);
    }

    uint32_t ifF0[INFINITI_DPU_INTF_COUNT]{}, ifP0[INFINITI_DPU_INTF_COUNT]{};
    for (uint32_t i = 0U; i < INFINITI_DPU_INTF_COUNT; ++i) {
        const uint32_t io = INFINITI_DPU_INTF_BASE + i * INFINITI_DPU_INTF_STEP;
        ifF0[i] = readIntfFrames(gDpu.mdss.va, io);
        ifP0[i] = rd(gDpu.mdss.va, io + INFINITI_DPU_INTF_TEAR_RDPTR);
    }
    IOSleep(25);
    gDpu.intfIdx = -1;
    for (uint32_t i = 0U; i < INFINITI_DPU_INTF_COUNT; ++i) {
        const uint32_t io = INFINITI_DPU_INTF_BASE + i * INFINITI_DPU_INTF_STEP;
        const uint32_t f1 = readIntfFrames(gDpu.mdss.va, io);
        const uint32_t p1 = rd(gDpu.mdss.va, io + INFINITI_DPU_INTF_TEAR_RDPTR);
        if (gDpu.intfIdx < 0 && f1 != 0xFFFFFFFFU && (f1 != ifF0[i] || p1 != ifP0[i])) {
            gDpu.intfIdx = static_cast<int>(i);
            gDpu.intfOff = io;
            IOLog("Infiniti DPU13: active intf%u off=%#x f=%u->%u rdptr=%#x->%#x ar=%#x\n",
                  i, io, ifF0[i], f1, ifP0[i], p1, rd(gDpu.mdss.va, io + INFINITI_DPU_INTF_TEAR_AUTOREF));
        }
    }

    InfinitiDpuMatchedPipes matched{};
    const bool pipesOk = infiniti_dpu_match_pipes(samples, gDpu.panel, width, height, stride, &matched);
    gDpu.pipes = matched;
    gDpu.ctlIdx = infiniti_dpu_pick_active_ctl(ctls, pipesOk ? matched.fetch_active_mask : 0U, gDpu.intfIdx);
    if (gDpu.ctlIdx >= 0) {
        gDpu.ctlOff = INFINITI_DPU_CTL_BASE + static_cast<uint32_t>(gDpu.ctlIdx) * INFINITI_DPU_CTL_STEP;
    }

    maybeCheckAutoref120();

    IOLog("Infiniti DPU13: census active_sspp=%u matched=%u flush_mask=%#x fetch_mask=%#x ctl=%d intf=%d ar=%#x hz=%u->%u\n",
          nonZeroPipes, pipesOk ? matched.count : 0U, matched.pipe_flush_mask, matched.fetch_active_mask,
          gDpu.ctlIdx, gDpu.intfIdx, gDpu.autorefReg, gDpu.hwHzBefore, gDpu.hwHzAfter);

    if (mode < 2U) {
        snprintf(gDpu.status, sizeof(gDpu.status), "census-only(matched=%u,ctl=%d,intf=%d,hz=%u)",
                 pipesOk ? matched.count : 0U, gDpu.ctlIdx, gDpu.intfIdx, gDpu.hwHzAfter);
        unmapMmio(gDpu.smmu);
        return false;
    }
    if (!pipesOk) {
        snprintf(gDpu.status, sizeof(gDpu.status), "refused:pipe-mismatch");
        IOLog("Infiniti DPU13: refused pipe geometry mismatch (want pa=%#x %ux%u stride=%u)\n",
              gDpu.panel, width, height, stride);
        unmapMmio(gDpu.smmu);
        return false;
    }
    if (gDpu.ctlIdx < 0) {
        snprintf(gDpu.status, sizeof(gDpu.status), "refused:no-ctl");
        IOLog("Infiniti DPU13: refused no unique active CTL found\n");
        unmapMmio(gDpu.smmu);
        return false;
    }

    // 3. Read SMMU geometry under native_infiniti_apps_smmu_lock() to check OAS before allocating tables.
    uint32_t id0 = 0U, id1 = 0U, id2 = 0U;
    IOLockLock(smmuLock);
    id0 = rd(gDpu.smmu.va, 0x20U);
    id1 = rd(gDpu.smmu.va, 0x24U);
    id2 = rd(gDpu.smmu.va, 0x28U);
    IOLockUnlock(smmuLock);

    const bool exids = (id0 & (1U << 8)) != 0U;
    const uint32_t nsmr = id0 & 0xFFU;
    const uint32_t ncb  = id1 & 0xFFU;
    const uint32_t page = (id1 & (1U << 31)) ? 0x10000U : 0x1000U;
    const uint32_t numpage = 1U << (((id1 >> 28) & 7U) + 1U);
    const uint32_t cbBase = numpage * page;
    const uint32_t psCode = (id2 >> 4) & 0xFU;
    if (page != 0x1000U || nsmr == 0U || nsmr > 128U || ncb < 3U || ncb > 128U ||
        static_cast<uint64_t>(cbBase) + static_cast<uint64_t>(ncb) * page > INFINITI_DPU_SMMU_SIZE ||
        psCode < 1U || psCode > 5U) {
        snprintf(gDpu.status, sizeof(gDpu.status), "refused:smmu-geom");
        IOLog("Infiniti DPU13: refused unsupported apps_smmu geometry id0=%#x id1=%#x id2=%#x\n", id0, id1, id2);
        unmapMmio(gDpu.smmu);
        return false;
    }

    const uint32_t tcr2Pasize = (psCode >= 2U) ? 2U : 1U;
    const uint32_t paBits = (tcr2Pasize == 2U) ? 40U : 36U;
    gDpu.paLimit = 1ULL << paBits;
    const uint64_t allocMask = (gDpu.paLimit - 1ULL) & ~0xFFFULL;

    // 4. Allocate and build AArch64 4 KiB page tables (exact L3 RO splash + 4x32 MiB RO slots) offline.
    const uint64_t panelBytes = static_cast<uint64_t>(stride) * height;
    const uint32_t nPages = infiniti_dpu_pt_total_pages();
    const size_t totalBytes = static_cast<size_t>(nPages) * 0x1000U;

    gDpu.ptBuf = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(
        kernel_task,
        static_cast<IOOptionBits>(kIOMemoryPhysicallyContiguous) | static_cast<IOOptionBits>(kIODirectionInOut),
        totalBytes, allocMask);
    if (!gDpu.ptBuf || gDpu.ptBuf->prepare(kIODirectionInOut) != kIOReturnSuccess) {
        OSSafeReleaseNULL(gDpu.ptBuf);
        snprintf(gDpu.status, sizeof(gDpu.status), "refused:pt-alloc");
        IOLog("Infiniti DPU13: refused page table alloc failed (%u pages)\n", nPages);
        unmapMmio(gDpu.smmu);
        return false;
    }
    IOByteCount segLen = 0;
    gDpu.ptPa = gDpu.ptBuf->getPhysicalSegment(0, &segLen, kIOMemoryMapperNone);
    __atomic_store_n(&gDpu.ptVa, reinterpret_cast<uintptr_t>(gDpu.ptBuf->getBytesNoCopy()), __ATOMIC_RELEASE);
    if (!gDpu.ptPa || !gDpu.ptVa || segLen < totalBytes ||
        !infiniti_dpu_pt_init_tables(reinterpret_cast<uint64_t *>(gDpu.ptVa), gDpu.ptPa,
                                     gDpu.panel, panelBytes, gDpu.paLimit)) {
        IOLog("Infiniti DPU13: refused page table init failed (pa=%#llx seg=%llu)\n",
              static_cast<unsigned long long>(gDpu.ptPa), static_cast<unsigned long long>(segLen));
        releasePageTables();
        snprintf(gDpu.status, sizeof(gDpu.status), "refused:pt-init");
        unmapMmio(gDpu.smmu);
        return false;
    }
    cleanRangeToPoc(gDpu.ptVa, totalBytes);

    // 5. Under native_infiniti_apps_smmu_lock(): scan SMR/S2CR/CBs, program private high CB offline,
    //    verify SCTLR readback, then atomically redirect S2CR[smrIdx] -> newBank.
    uint32_t oldBank = ~0U, newBank = ~0U, smrIdx = ~0U, oldS2cr = 0U;
    uint32_t oldCbar = 0U, oldCba2r = 0U, oldSctlr = 0U, oldActlr = 0U;
    uint32_t oldSacr = 0U, newSacr = 0U, newInitActlr = 0U, rbNewActlr = 0U;
    uint32_t newInitSctlr = 0U, newInitCbar = 0U, newInitCba2r = 0U, newInitFsr = 0U;
    uint64_t newInitTtbr0 = 0ULL;
    uint16_t pickedAsid = 0U;
    uint32_t rbSctlr = 0U, rbS2cr = 0U;
    uint32_t f0 = 0U, p0 = 0U;
    const char *failReason = nullptr;

    IOLockLock(smmuLock);
    do {
        uint32_t smrs[128]{}, s2crs[128]{}, sctlrs[128]{};
        uint64_t ttbr0s[128]{}, ttbr1s[128]{};
        for (uint32_t i = 0U; i < nsmr; ++i) {
            smrs[i]  = rd(gDpu.smmu.va, 0x800U + 4U * i);
            s2crs[i] = rd(gDpu.smmu.va, 0xC00U + 4U * i);
        }
        for (uint32_t b = 0U; b < ncb; ++b) {
            const uint32_t cbOff = cbBase + b * page;
            sctlrs[b] = rd(gDpu.smmu.va, cbOff + INFINITI_DPU_SMMU_CB_SCTLR);
            const uint32_t t0Lo = rd(gDpu.smmu.va, cbOff + INFINITI_DPU_SMMU_CB_TTBR0_LO);
            const uint32_t t0Hi = rd(gDpu.smmu.va, cbOff + INFINITI_DPU_SMMU_CB_TTBR0_HI);
            const uint32_t t1Lo = rd(gDpu.smmu.va, cbOff + INFINITI_DPU_SMMU_CB_TTBR1_LO);
            const uint32_t t1Hi = rd(gDpu.smmu.va, cbOff + INFINITI_DPU_SMMU_CB_TTBR1_HI);
            ttbr0s[b] = static_cast<uint64_t>(t0Lo) | (static_cast<uint64_t>(t0Hi) << 32);
            ttbr1s[b] = static_cast<uint64_t>(t1Lo) | (static_cast<uint64_t>(t1Hi) << 32);
        }
        oldBank = infiniti_dpu_find_smr_bank(smrs, s2crs, nsmr, ncb, exids, INFINITI_DPU_SMMU_SID, &smrIdx, &oldS2cr);
        if (oldBank == ~0U) {
            oldBank = infiniti_dpu_find_smr_bank(smrs, s2crs, nsmr, ncb, exids, INFINITI_DPU_SMMU_SID_ALT, &smrIdx, &oldS2cr);
        }
        if (oldBank >= ncb) {
            failReason = "no-smr";
            break;
        }
        oldCbar  = rd(gDpu.smmu.va, page + 4U * oldBank);
        oldCba2r = rd(gDpu.smmu.va, page + 0x800U + 4U * oldBank);
        oldSctlr = sctlrs[oldBank];
        oldActlr = rd(gDpu.smmu.va, cbBase + oldBank * page + INFINITI_DPU_SMMU_CB_ACTLR);
        if (((oldCbar >> 16) & 3U) != 1U || (oldSctlr & 1U) != 0U) {
            failReason = "old-cb-state";
            break;
        }

        newBank = infiniti_dpu_pick_free_bank(smrs, s2crs, nsmr, sctlrs, ttbr0s, ncb, exids,
                                              cbBase, page, INFINITI_DPU_SMMU_SIZE);
        if (newBank >= ncb) {
            const uint32_t probeHi = (ncb >= 2U) ? (ncb - 2U) : 0U;
            newInitSctlr = sctlrs[probeHi];
            newInitTtbr0 = ttbr0s[probeHi];
            failReason = "no-free-cb";
            break;
        }
        // Only exclude ASIDs owned by active or S2CR-referenced banks so stale reset
        // values in disabled unused banks cannot spuriously block preferred ASID 0x2D.
        bool s2crUsed[128]{};
        s2crUsed[0] = true;
        for (uint32_t i = 0U; i < nsmr; ++i) {
            const bool valid = exids ? ((s2crs[i] & (1U << 10)) != 0U) : ((smrs[i] & (1U << 31)) != 0U);
            if (valid && (((s2crs[i] >> 16) & 3U) == 0U)) {
                const uint32_t b = s2crs[i] & 0xFFU;
                if (b < ncb) s2crUsed[b] = true;
            }
        }
        uint64_t activeTtbr0s[128]{}, activeTtbr1s[128]{};
        for (uint32_t b = 0U; b < ncb; ++b) {
            if (s2crUsed[b] || (sctlrs[b] & 1U) != 0U) {
                activeTtbr0s[b] = ttbr0s[b];
                activeTtbr1s[b] = ttbr1s[b];
            }
        }
        pickedAsid = infiniti_dpu_pick_free_asid(activeTtbr0s, activeTtbr1s, ncb, INFINITI_DPU_SMMU_ASID);
        if (pickedAsid == 0U) {
            failReason = "no-free-asid";
            break;
        }

        gDpu.oldBank = oldBank;
        gDpu.newBank = newBank;
        gDpu.asid    = pickedAsid;
        gDpu.smrIdx  = smrIdx;
        gDpu.oldS2cr = oldS2cr;
        gDpu.cbVa    = gDpu.smmu.va + static_cast<uintptr_t>(cbBase + newBank * page);

        newInitSctlr = sctlrs[newBank];
        newInitCbar  = rd(gDpu.smmu.va, page + 4U * newBank);
        newInitCba2r = rd(gDpu.smmu.va, page + 0x800U + 4U * newBank);
        newInitTtbr0 = ttbr0s[newBank];
        newInitFsr   = rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_FSR);

        // Configure private high bank completely offline (never modifying UEFI's oldBank).
        // Clear reset SCTLR (0xe0 incl. CFIE=1) before writing CBA2R/CBAR/TCR2/TCR/TTBR.
        wr(gDpu.cbVa, INFINITI_DPU_SMMU_CB_SCTLR, 0U);
        wr(gDpu.smmu.va, page + 0x800U + 4U * newBank, INFINITI_DPU_SMMU_CBA2R_VA64);
        wr(gDpu.smmu.va, page + 4U * newBank, INFINITI_DPU_SMMU_CBAR_S1_BYP);
        const uint32_t tcr2Val = (7U << 15) | ((gDpu.asid > 0xFFU) ? (1U << 4) : 0U) | tcr2Pasize;
        wr(gDpu.cbVa, INFINITI_DPU_SMMU_CB_TCR2, tcr2Val);
        wr(gDpu.cbVa, INFINITI_DPU_SMMU_CB_TCR, INFINITI_DPU_SMMU_TCR_64GB);
        wr(gDpu.cbVa, INFINITI_DPU_SMMU_CB_TTBR0_LO, static_cast<uint32_t>(gDpu.ptPa & 0xFFFFFFFFULL));
        wr(gDpu.cbVa, INFINITI_DPU_SMMU_CB_TTBR0_HI,
           static_cast<uint32_t>(gDpu.ptPa >> 32) | (static_cast<uint32_t>(gDpu.asid) << 16));
        wr(gDpu.cbVa, INFINITI_DPU_SMMU_CB_TTBR1_LO, 0U);
        wr(gDpu.cbVa, INFINITI_DPU_SMMU_CB_TTBR1_HI, 0U);
        wr(gDpu.cbVa, INFINITI_DPU_SMMU_CB_MAIR0, INFINITI_DPU_SMMU_MAIR0);
        wr(gDpu.cbVa, INFINITI_DPU_SMMU_CB_MAIR1, 0U);
        oldSacr = rd(gDpu.smmu.va, INFINITI_DPU_SMMU_GR0_SACR);
        newSacr = oldSacr;
        if ((oldSacr & INFINITI_DPU_SMMU_SACR_CACHE_LOCK) != 0U) {
            wr(gDpu.smmu.va, INFINITI_DPU_SMMU_GR0_SACR, infiniti_dpu_sacr_clear_cache_lock(oldSacr));
            newSacr = rd(gDpu.smmu.va, INFINITI_DPU_SMMU_GR0_SACR);
        }
        newInitActlr = rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_ACTLR);
        wr(gDpu.cbVa, INFINITI_DPU_SMMU_CB_ACTLR, INFINITI_DPU_SMMU_CB_ACTLR_VAL);
        rbNewActlr = rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_ACTLR);
        if (!tlbInvalidate(gDpu.cbVa, gDpu.asid)) {
            failReason = "tlbsync-timeout";
            break;
        }
        wr(gDpu.cbVa, INFINITI_DPU_SMMU_CB_FSR, rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_FSR));
        wr(gDpu.cbVa, INFINITI_DPU_SMMU_CB_SCTLR, INFINITI_DPU_SMMU_SCTLR_ON);

        rbSctlr = rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_SCTLR);
        if ((rbSctlr & 1U) == 0U) {
            wr(gDpu.cbVa, INFINITI_DPU_SMMU_CB_SCTLR, 0U);
            failReason = "cb-sctlr-rb";
            break;
        }

        // Single atomic S2CR write redirects display stream from UEFI CB3 -> private high CB.
        if (gDpu.intfIdx >= 0) {
            f0 = readIntfFrames(gDpu.mdss.va, gDpu.intfOff);
            p0 = rd(gDpu.mdss.va, gDpu.intfOff + INFINITI_DPU_INTF_TEAR_RDPTR);
        }
        const uint32_t newS2cr = (oldS2cr & ~0xFFU) | newBank;
        wr(gDpu.smmu.va, 0xC00U + 4U * smrIdx, newS2cr);
        wr(gDpu.smmu.va, 0x70U, 0U); // GR0 sTLBGSYNC (never TLBIALL)
        {
            uint32_t elapsedUs = 0U;
            for (;;) {
                if ((rd(gDpu.smmu.va, 0x74U) & 1U) == 0U) {
                    break;
                }
                if (!adaptiveWaitStep(elapsedUs, 10000U)) {
                    break;
                }
            }
        }
        gDpu.s2crSwitched = true;
        rbS2cr = rd(gDpu.smmu.va, 0xC00U + 4U * smrIdx);
        if ((rbS2cr & 0xFFU) != newBank) {
            bankBackLocked();
            failReason = "s2cr-rb";
            break;
        }
    } while (false);
    IOLockUnlock(smmuLock);

    if (failReason) {
        IOLog("Infiniti DPU13: refused %s (smr=%u old_cb=%u cbar=%#x cba2r=%#x sctlr=%#x actlr=%#x "
              "new_cb=%u asid=%#x init_sctlr=%#x init_cbar=%#x init_cba2r=%#x init_ttbr0=%#llx init_fsr=%#x "
              "rb_sctlr=%#x rb_s2cr=%#x)\n",
              failReason, smrIdx, oldBank, oldCbar, oldCba2r, oldSctlr, oldActlr,
              newBank, static_cast<unsigned>(pickedAsid), newInitSctlr, newInitCbar, newInitCba2r,
              static_cast<unsigned long long>(newInitTtbr0), newInitFsr, rbSctlr, rbS2cr);
        snprintf(gDpu.status, sizeof(gDpu.status), "refused:%s", failReason);
        gDpu.cbVa = 0;
        releasePageTables();
        unmapMmio(gDpu.smmu);
        return false;
    }

    IOLog("Infiniti DPU13: picked free cb=%u (init sctlr=%#x cbar=%#x cba2r=%#x actlr=%#x->%#x ttbr0=%#llx fsr=%#x) "
          "sacr=%#x->%#x asid=%#x smr=%u old_cb=%u rb_sctlr=%#x rb_s2cr=%#x\n",
          newBank, newInitSctlr, newInitCbar, newInitCba2r, newInitActlr, rbNewActlr,
          static_cast<unsigned long long>(newInitTtbr0), newInitFsr, oldSacr, newSacr,
          static_cast<unsigned>(pickedAsid), smrIdx, oldBank, rbSctlr, rbS2cr);

    // 6. Verify 100 ms under live display traffic: zero SMMU faults & INTF frame counter keeps advancing.
    for (int i = 0; i < 100; ++i) {
        IOSleep(1);
        if ((rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_FSR) & INFINITI_DPU_SMMU_FSR_FAULT) != 0U) {
            break;
        }
    }
    const uint32_t fsr = rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_FSR);
    const uint32_t f1  = (gDpu.intfIdx >= 0) ? readIntfFrames(gDpu.mdss.va, gDpu.intfOff) : 1U;
    const uint32_t p1  = (gDpu.intfIdx >= 0) ? rd(gDpu.mdss.va, gDpu.intfOff + INFINITI_DPU_INTF_TEAR_RDPTR) : 1U;
    if ((fsr & INFINITI_DPU_SMMU_FSR_FAULT) != 0U ||
        (gDpu.intfIdx >= 0 && f1 == f0 && p1 == p0)) {
        const uint32_t farHi = rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_FAR_HI);
        const uint32_t farLo = rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_FAR_LO);
        const uint32_t fsynr = rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_FSYNR0);
        bankBack();
        gDpu.cbVa = 0;
        releasePageTables();
        unmapMmio(gDpu.smmu);
        snprintf(gDpu.status, sizeof(gDpu.status), "reverted:fsr=%x-f=%u->%u", fsr, f0, f1);
        IOLog("Infiniti DPU13: FAULT/STALL on CB%u FSR=%#x FAR=%08x%08x FSYNR0=%#x f=%u->%u: atomically reverted to CB%u\n",
              newBank, fsr, farHi, farLo, fsynr, f0, f1, oldBank);
        return false;
    }

    // 7. Verify CTL_FLUSH latches cleanly while still scanning UEFI panel_pa (0xfc800000).
    uint32_t flushRem = 0U;
    if (!probeFlushMode(&flushRem) ||
        (rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_FSR) & INFINITI_DPU_SMMU_FSR_FAULT) != 0U) {
        const uint32_t fsr2 = rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_FSR);
        bankBack();
        gDpu.cbVa = 0;
        releasePageTables();
        unmapMmio(gDpu.smmu);
        snprintf(gDpu.status, sizeof(gDpu.status), "reverted:ctl%d-flush=%x-fsr=%x", gDpu.ctlIdx, flushRem, fsr2);
        IOLog("Infiniti DPU13: CTL%d flush probe failed (rem=%#x fsr=%#x): atomically reverted to CB%u\n",
              gDpu.ctlIdx, flushRem, fsr2, oldBank);
        return false;
    }

    if (!gUbwcLock) {
        gUbwcLock = IOLockAlloc();
    }
    saveAndProgramPipeQos(true, true);
    initDispLlcc();
    uint32_t ubwcArg = 0U;
    (void)PE_parse_boot_argn("dpu-ubwc", &ubwcArg, sizeof(ubwcArg));
    const bool tlReady = infinitiTimelineEnabled();
    const bool topOk = gUbwcLock && ubwcArg == 1U && width == 1272U && height == 2772U &&
                       programMdssUbwcTop(true);
    // The producer can mirror the full-panel linear source when both devices are ready.
    const bool ubwcReady = topOk;
    __atomic_store_n(&gDpu.ubwcReady, ubwcReady, __ATOMIC_RELEASE);
    __atomic_store_n(&gDpu.ubwcFaulted, false, __ATOMIC_RELEASE);
    __atomic_store_n(&gDpu.curModeUbwc, false, __ATOMIC_RELEASE);
    gDpu.forcePipeStaticWrite = false;
    IOLog("Infiniti DPU13: UBWC ready=%u arg=%u lock=%u geom=%ux%u tl=%u top=%u ver=%#x\n",
          unsigned(ubwcReady), ubwcArg, unsigned(gUbwcLock != nullptr), width, height,
          unsigned(tlReady), unsigned(topOk), gDpu.ubwcHwVer);

    __atomic_store_n(&gDpu.lastFlipIova, gDpu.panel, __ATOMIC_RELEASE);
    __atomic_store_n(&gDpu.heldSlotMask, 0U, __ATOMIC_SEQ_CST);
    __atomic_store_n(&gDpu.retireDrainWakePending, 0U, __ATOMIC_RELEASE);
    for (uint32_t s = 0U; s < INFINITI_DPU_SLOT_COUNT; ++s) {
        infiniti_dpu_slot_meta_clear(&gDpu.slotMeta[s]);
        __atomic_store_n(&gDpu.slotRetireState[s], infiniti_dpu_retire_pack(0U, false, false, 0U), __ATOMIC_RELEASE);
    }
    __atomic_store_n(&gDpu.live, true, __ATOMIC_RELEASE);
    if (native_dpu_register_backend) {
        const int regRc = native_dpu_register_backend(&gInfinitiDpuBackendOps);
        gDpu.backendRegistered = (regRc == 0);
        IOLog("Infiniti DPU13: scanout-sync backend register rc=%d\n", regRc);
    }
    __atomic_store_n(&native_ufs_dpu_state,
                     (1U << 31) | (static_cast<uint32_t>(gDpu.ctlIdx) << 16) |
                         (gDpu.needCtlStart ? 0x100U : 0U) | gDpu.newBank,
                     __ATOMIC_RELEASE);
    snprintf(gDpu.status, sizeof(gDpu.status), "ACTIVE(cb=%u<-%u,asid=%#x,smr=%u,ctl=%d,pipes=%u,mask=%#x,start=%u)",
             gDpu.newBank, gDpu.oldBank, static_cast<unsigned>(gDpu.asid), gDpu.smrIdx, gDpu.ctlIdx,
             gDpu.pipes.count, gDpu.flushMask, gDpu.needCtlStart ? 1U : 0U);
    IOLog("Infiniti DPU13: %s f=%u->%u pa_bits=%u pt_pa=%#llx pt_pages=%u\n",
          gDpu.status, f0, f1, paBits, static_cast<unsigned long long>(gDpu.ptPa), nPages);
    return true;
}

extern "C" void
infiniti_dpu_direct_stop(void)
{
    if (!__atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE)) {
        return;
    }
    deactivateScanoutSync();
    __atomic_store_n(&gDpu.ubwcReady, false, __ATOMIC_RELEASE);
    __atomic_store_n(&native_ufs_dpu_state, 0U, __ATOMIC_RELEASE);
    resumeAutorefIfPaused("stop", false);
    (void)writePipesAndFlush(gDpu.panel, gDpu.stride, nullptr, true);
    const bool latched = waitFlushClear(gDpu.pipes.pipe_flush_mask, 60, 500U);
    const uint64_t slotsLo = INFINITI_DPU_SLOT_BASE;
    const uint64_t slotsHi = slotsLo + static_cast<uint64_t>(INFINITI_DPU_SLOT_COUNT) * INFINITI_DPU_SLOT_BYTES;
    uint32_t stopFc = 0U;
    const bool stopHasFc = (gDpu.intfIdx >= 0 && gDpu.mdss.va) &&
                           readIntfFramesActive(gDpu.mdss.va, gDpu.intfOff, &stopFc);
    uint32_t stopElapsedUs = 0U;
    while (gDpu.mdss.va) {
        bool onSlot = false;
        bool curLive = (gDpu.pipes.count > 0U);
        for (uint32_t p = 0U; p < gDpu.pipes.count; ++p) {
            const uint32_t rec = gDpu.pipes.rec0_offs[p];
            const uint32_t cur = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_CUR_SRC0_ADDR);
            const uint32_t cur2 = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_CUR_SRC2_ADDR);
            if (cur == 0U || cur == 0xFFFFFFFFU) {
                curLive = false;
            } else if ((cur >= slotsLo && cur < slotsHi) || (cur2 >= slotsLo && cur2 < slotsHi)) {
                onSlot = true;
            }
        }
        uint32_t nowFc = 0U;
        const bool fcDone = !stopHasFc || !readIntfFramesActive(gDpu.mdss.va, gDpu.intfOff, &nowFc) || nowFc != stopFc;
        if (!onSlot && (curLive || fcDone)) {
            break;
        }
        if (!adaptiveWaitStep(stopElapsedUs, 30000U)) {
            break;
        }
    }
    restoreAndReleaseDispLlcc();
    bankBack();
    clearUbwcRegistry();
    IOLog("Infiniti DPU13: stopped (panel_latched=%u reverted_cb=%u flips=%u faults=%u)\n",
          unsigned(latched), gDpu.oldBank, gDpu.flips, gDpu.faults);
}

extern "C" bool
infiniti_dpu_iova_in_use(uint32_t iova)
{
    return iovaInUseImpl(iova, true);
}

extern "C" bool
infiniti_dpu_iova_in_use_for_latch(uint32_t iova)
{
    return iovaInUseImpl(iova, false);
}

extern "C" const uint64_t *
infiniti_dpu_slot_l3_leaves(uint32_t iova)
{
    if (!__atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE)) return nullptr;
    const uintptr_t ptVa = __atomic_load_n(&gDpu.ptVa, __ATOMIC_ACQUIRE);
    if (!ptVa) return nullptr;
    return infiniti_dpu_pt_slot_l3_leaves(reinterpret_cast<const uint64_t *>(ptVa), iova);
}

extern "C" void
infiniti_dpu_slot_unmap(unsigned slot)
{
    if (slot >= INFINITI_DPU_SLOT_COUNT) return;
    infiniti_dpu_slot_meta_clear(&gDpu.slotMeta[slot]);
}

extern "C" void
infiniti_dpu_note_slots(int shown_slot, int pending_slot, uint32_t boot_retiring_mask)
{
    const uint32_t mask = infiniti_dpu_held_slot_mask(shown_slot, pending_slot, boot_retiring_mask);
    __atomic_store_n(&gDpu.heldSlotMask, mask, __ATOMIC_SEQ_CST);
}

extern "C" bool
infiniti_dpu_poll_retiring_slots(void)
{
    if (!__atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE)) {
        if (__atomic_load_n(&gDpu.retireDrainWakePending, __ATOMIC_ACQUIRE) != 0U) {
            return __atomic_exchange_n(&gDpu.retireDrainWakePending, 0U, __ATOMIC_SEQ_CST) != 0U;
        }
        return false;
    }
    bool released = false;
    for (uint32_t s = 0U; s < INFINITI_DPU_SLOT_COUNT; ++s) {
        const uint64_t st = __atomic_load_n(&gDpu.slotRetireState[s], __ATOMIC_ACQUIRE);
        if (!infiniti_dpu_retire_is_valid(st)) continue;
        const uint32_t slotIova = INFINITI_DPU_SLOT_BASE + s * INFINITI_DPU_SLOT_BYTES;
        if (!iovaInUseImpl(slotIova, true)) {
            released = true;
        }
    }
    if (__atomic_load_n(&gDpu.retireDrainWakePending, __ATOMIC_ACQUIRE) != 0U &&
        __atomic_exchange_n(&gDpu.retireDrainWakePending, 0U, __ATOMIC_SEQ_CST) != 0U) {
        released = true;
    }
    return released;
}

// Strong consumer-side scanout-sync exports overriding NativeAdrenoUserClient weak defaults.
// Layout matches NativeAdrenoScanoutSurface in Adreno740/NativeAdrenoScanoutSync.h (verified below).
struct NativeAdrenoScanoutSurface {
    uint64_t first, middle, last;
    uint32_t iova, pages;
    uint64_t mapping;
};
static_assert(sizeof(NativeAdrenoScanoutSurface) == sizeof(native_dpu::SurfaceKey), "scanout key size");
static_assert(__builtin_offsetof(NativeAdrenoScanoutSurface, first) == __builtin_offsetof(native_dpu::SurfaceKey, first), "first");
static_assert(__builtin_offsetof(NativeAdrenoScanoutSurface, middle) == __builtin_offsetof(native_dpu::SurfaceKey, middle), "middle");
static_assert(__builtin_offsetof(NativeAdrenoScanoutSurface, last) == __builtin_offsetof(native_dpu::SurfaceKey, last), "last");
static_assert(__builtin_offsetof(NativeAdrenoScanoutSurface, iova) == __builtin_offsetof(native_dpu::SurfaceKey, iova), "iova");
static_assert(__builtin_offsetof(NativeAdrenoScanoutSurface, pages) == __builtin_offsetof(native_dpu::SurfaceKey, pages), "pages");
static_assert(__builtin_offsetof(NativeAdrenoScanoutSurface, mapping) == __builtin_offsetof(native_dpu::SurfaceKey, mappingSerial), "mapping");

extern "C" unsigned
native_adreno_scanout_keys(struct NativeAdrenoScanoutSurface *out, unsigned capacity)
{
    if (!out || !capacity) return 0U;
    native_dpu::SurfaceKey tmp[INFINITI_DPU_SLOT_COUNT]{};
    const uint32_t cap = capacity < INFINITI_DPU_SLOT_COUNT ? capacity : INFINITI_DPU_SLOT_COUNT;
    const uint32_t n = infinitiDpuActiveScanoutKeys(nullptr, tmp, cap);
    for (uint32_t i = 0U; i < n; ++i) {
        out[i].first   = tmp[i].first;
        out[i].middle  = tmp[i].middle;
        out[i].last    = tmp[i].last;
        out[i].iova    = tmp[i].iova;
        out[i].pages   = tmp[i].pages;
        out[i].mapping = tmp[i].mappingSerial;
    }
    return n;
}

extern "C" const uint64_t *
native_adreno_scanout_leaves(uint32_t iova)
{
    return infiniti_dpu_slot_l3_leaves(iova);
}

extern "C" bool
native_adreno_dpu_ubwc_ready(void)
{
    return __atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE) &&
           __atomic_load_n(&gDpu.ubwcReady, __ATOMIC_ACQUIRE) &&
           __atomic_load_n(&gDpu.faults, __ATOMIC_RELAXED) == 0U;
}

extern "C" void
infiniti_dpu_note_scanout_anchor(uint64_t anchor_pa, bool add)
{
    anchor_pa &= 0x0000FFFFFFFFF000ULL;
    if (!anchor_pa || !gUbwcLock) return;
    IOLockLock(gUbwcLock);
    int found = -1;
    int empty = -1;
    for (unsigned i = 0U; i < kMaxScanoutAnchors; ++i) {
        if (gScanoutAnchors[i].pa == anchor_pa) {
            found = static_cast<int>(i);
            break;
        }
        if (gScanoutAnchors[i].pa == 0ULL && empty < 0) {
            empty = static_cast<int>(i);
        }
    }
    if (add) {
        if (found >= 0) {
            gScanoutAnchors[found].refs++;
        } else if (empty >= 0) {
            gScanoutAnchors[empty].pa = anchor_pa;
            gScanoutAnchors[empty].refs = 1U;
        }
    } else if (found >= 0) {
        if (gScanoutAnchors[found].refs > 1U) {
            gScanoutAnchors[found].refs--;
        } else {
            gScanoutAnchors[found] = {};
        }
    }
    IOLockUnlock(gUbwcLock);
}

extern "C" bool
native_adreno_is_dpu_scanout_surface(uint64_t first_pa)
{
    first_pa &= 0x0000FFFFFFFFF000ULL;
    if (!first_pa || !gUbwcLock || !native_adreno_dpu_ubwc_ready()) return false;
    bool found = false;
    IOLockLock(gUbwcLock);
    for (unsigned i = 0U; i < kMaxScanoutAnchors; ++i) {
        if (gScanoutAnchors[i].pa == first_pa && gScanoutAnchors[i].refs > 0U) {
            found = true;
            break;
        }
    }
    IOLockUnlock(gUbwcLock);
    return found;
}

extern "C" bool
native_adreno_note_ubwc_surface(uint64_t first_pa, uint32_t bytes, uint32_t m0, uint32_t m1, uint32_t m2)
{
    first_pa &= 0x0000FFFFFFFFF000ULL;
    if (!first_pa || !gUbwcLock || !native_adreno_dpu_ubwc_ready()) return false;
    if (!infiniti_dpu_validate_ubwc_params(m0, m1, m2, bytes)) return false;
    bool ok = false;
    IOLockLock(gUbwcLock);
    int found = -1;
    int empty = -1;
    for (unsigned i = 0U; i < kMaxUbwcEntries; ++i) {
        if (gUbwcSurfaces[i].firstPa == first_pa) {
            found = static_cast<int>(i);
            break;
        }
        if (gUbwcSurfaces[i].firstPa == 0ULL && empty < 0) {
            empty = static_cast<int>(i);
        }
    }
    const int idx = (found >= 0) ? found : empty;
    if (idx >= 0) {
        gUbwcSurfaces[idx].firstPa = first_pa;
        gUbwcSurfaces[idx].params = { m0, m1, m2, bytes };
        ok = true;
    }
    IOLockUnlock(gUbwcLock);
    return ok;
}

extern "C" bool
native_adreno_note_ubwc_companion(uint64_t anchor_pa, void *companion_desc, uint32_t bytes,
                                  uint32_t m0, uint32_t m1, uint32_t m2)
{
    anchor_pa &= 0x0000FFFFFFFFF000ULL;
    if (!anchor_pa || !companion_desc || !gUbwcLock || !native_adreno_dpu_ubwc_ready()) return false;
    if (!infiniti_dpu_validate_ubwc_params(m0, m1, m2, bytes)) return false;
    auto *desc = static_cast<IOMemoryDescriptor *>(companion_desc);
    if (desc->getLength() < bytes) return false;
    bool ok = false;
    IOLockLock(gUbwcLock);
    bool knownAnchor = false;
    for (const auto &anchor : gScanoutAnchors) {
        if (anchor.pa == anchor_pa && anchor.refs) {
            knownAnchor = true;
            break;
        }
    }
    int found = -1;
    int empty = -1;
    for (unsigned i = 0U; i < kMaxUbwcEntries; ++i) {
        if (gUbwcCompanions[i].anchorPa == anchor_pa) {
            found = static_cast<int>(i);
            break;
        }
        if (gUbwcCompanions[i].anchorPa == 0ULL && empty < 0) {
            empty = static_cast<int>(i);
        }
    }
    const int idx = (found >= 0) ? found : empty;
    if (knownAnchor && idx >= 0 && __atomic_load_n(&gDpu.ubwcReady, __ATOMIC_ACQUIRE)) {
        auto &entry = gUbwcCompanions[idx];
        // Keep the first live companion paired until its import is released.
        if (!entry.desc) {
            desc->retain();
            entry = {anchor_pa, desc, {m0, m1, m2, bytes}, 0U, 0U};
            __atomic_store_n(&gUbwcRegistered, true, __ATOMIC_RELEASE);
        }
        ok = entry.desc == desc;
    }
    IOLockUnlock(gUbwcLock);
    return ok;
}

extern "C" void
native_adreno_clear_ubwc_surface(uint64_t first_pa)
{
    first_pa &= 0x0000FFFFFFFFF000ULL;
    if (!first_pa || !gUbwcLock) return;
    IOLockLock(gUbwcLock);
    for (unsigned i = 0U; i < kMaxUbwcEntries; ++i) {
        if (gUbwcSurfaces[i].firstPa == first_pa) {
            gUbwcSurfaces[i] = {};
        }
    }
    IOLockUnlock(gUbwcLock);
}

extern "C" void
native_adreno_clear_ubwc_by_companion(void *companion_desc)
{
    if (!companion_desc || !gUbwcLock) return;
    auto *target = static_cast<IOMemoryDescriptor *>(companion_desc);
    IOMemoryDescriptor *toRelease[kMaxUbwcEntries]{};
    unsigned releaseCount = 0U;
    IOLockLock(gUbwcLock);
    for (unsigned i = 0U; i < kMaxUbwcEntries; ++i) {
        if (gUbwcCompanions[i].desc == target) {
            toRelease[releaseCount++] = gUbwcCompanions[i].desc;
            gUbwcCompanions[i] = {};
        }
    }
    IOLockUnlock(gUbwcLock);
    for (unsigned i = 0U; i < releaseCount; ++i) {
        toRelease[i]->release();
    }
}

extern "C" bool
infiniti_dpu_lookup_ubwc_companion(uint64_t anchor_pa, void **companion_desc_out,
                                   struct InfinitiDpuUbwcParams *params_out)
{
    if (companion_desc_out) *companion_desc_out = nullptr;
    anchor_pa &= 0x0000FFFFFFFFF000ULL;
    if (!anchor_pa || !gUbwcLock || !__atomic_load_n(&gUbwcRegistered, __ATOMIC_ACQUIRE)) return false;
    IOMemoryDescriptor *foundDesc = nullptr;
    InfinitiDpuUbwcParams foundParams{};
    IOLockLock(gUbwcLock);
    for (unsigned i = 0U; i < kMaxUbwcEntries; ++i) {
        if (gUbwcCompanions[i].anchorPa == anchor_pa && gUbwcCompanions[i].desc) {
            foundDesc = gUbwcCompanions[i].desc;
            foundDesc->retain();
            foundParams = gUbwcCompanions[i].params;
            break;
        }
    }
    IOLockUnlock(gUbwcLock);
    if (!foundDesc) return false;
    if (companion_desc_out) {
        *companion_desc_out = foundDesc;
    } else {
        foundDesc->release();
    }
    if (params_out) *params_out = foundParams;
    return true;
}

extern "C" bool
infiniti_dpu_claim_ubwc_frame(uint64_t anchor_pa, void *companion_desc, uint32_t epoch, uint32_t producer)
{
    anchor_pa &= 0x0000FFFFFFFFF000ULL;
    if (!anchor_pa || !companion_desc || !producer || !gUbwcLock ||
        !__atomic_load_n(&gUbwcRegistered, __ATOMIC_ACQUIRE) || !native_adreno_dpu_ubwc_ready()) return false;
    bool fresh = false;
    IOLockLock(gUbwcLock);
    for (auto &entry : gUbwcCompanions) {
        if (entry.anchorPa != anchor_pa || entry.desc != companion_desc) continue;
        fresh = infiniti_dpu_ubwc_claim_check(entry.lastEpoch, entry.lastProducer, epoch, producer);
        if (fresh) {
            entry.lastEpoch = epoch;
            entry.lastProducer = producer;
        }
        break;
    }
    IOLockUnlock(gUbwcLock);
    return fresh;
}

extern "C" bool
infiniti_dpu_ubwc_matches_claimed(uint64_t anchor_pa, void *companion_desc, uint32_t epoch, uint32_t producer)
{
    anchor_pa &= 0x0000FFFFFFFFF000ULL;
    if (!anchor_pa || !companion_desc || !producer || !gUbwcLock ||
        !__atomic_load_n(&gUbwcRegistered, __ATOMIC_ACQUIRE) || !native_adreno_dpu_ubwc_ready()) return false;
    bool matched = false;
    IOLockLock(gUbwcLock);
    for (const auto &entry : gUbwcCompanions) {
        if (entry.anchorPa != anchor_pa || entry.desc != companion_desc) continue;
        matched = infiniti_dpu_ubwc_matches_claimed_check(entry.lastEpoch, entry.lastProducer, epoch, producer);
        break;
    }
    IOLockUnlock(gUbwcLock);
    return matched;
}

extern "C" uint32_t
native_ufs_dpu_map(unsigned slot, const uint64_t *pages, unsigned count)
{
    const uintptr_t ptVa = __atomic_load_n(&gDpu.ptVa, __ATOMIC_ACQUIRE);
    if (!__atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE) ||
        __atomic_load_n(&gDpu.reverting, __ATOMIC_ACQUIRE) ||
        !ptVa || !gDpu.cbVa || slot >= INFINITI_DPU_SLOT_COUNT) {
        return 0U;
    }
    const uint32_t slotIova = INFINITI_DPU_SLOT_BASE + slot * INFINITI_DPU_SLOT_BYTES;
    if (infiniti_dpu_iova_in_use(slotIova)) {
        uint32_t elapsedUs = 0U;
        while (adaptiveWaitStep(elapsedUs, 12000U)) {
            if (!__atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE) || infiniti_dpu_faulted()) return 0U;
            if (!infiniti_dpu_iova_in_use(slotIova)) break;
        }
        if (infiniti_dpu_iova_in_use(slotIova)) {
            return 0U;
        }
    }
    infiniti_dpu_slot_meta_clear(&gDpu.slotMeta[slot]);
    auto *pt = reinterpret_cast<uint64_t *>(ptVa);
    const uint32_t iova = infiniti_dpu_pt_map_slot(pt, slot, pages, count, gDpu.paLimit);
    if (!iova) return 0U;
    const uintptr_t l3Va = ptVa +
        static_cast<uintptr_t>(INFINITI_DPU_PT_L3_FIRST_PAGE + slot * INFINITI_DPU_SLOT_L3_PER_SLOT) * 0x1000U;
    cleanRangeToPoc(l3Va, static_cast<size_t>(INFINITI_DPU_SLOT_PAGES) * sizeof(uint64_t));
    // Caller is Display IOWorkLoop (non-atomic); apps_smmu lock is a leaf lock (no reverse edge).
    auto *smmuLock = native_infiniti_apps_smmu_lock();
    if (smmuLock) IOLockLock(smmuLock);
    const bool synced = (__atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE) && gDpu.cbVa)
                            ? tlbInvalidate(gDpu.cbVa, gDpu.asid)
                            : false;
    if (smmuLock) IOLockUnlock(smmuLock);
    if (!synced) return 0U;
    uint64_t serial = ++gDpu.nextMappingSerial;
    if (serial == 0ULL) serial = ++gDpu.nextMappingSerial;
    infiniti_dpu_slot_meta_publish(&gDpu.slotMeta[slot], pages, count, iova, serial);
    return iova;
}

extern "C" bool
infiniti_dpu_faulted(void)
{
    if (!__atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE) || !gDpu.cbVa ||
        __atomic_load_n(&gDpu.reverting, __ATOMIC_ACQUIRE)) return true;
    const uint32_t fsr = rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_FSR);
    if ((fsr & INFINITI_DPU_SMMU_FSR_FAULT) == 0U) return false;

    if (__atomic_exchange_n(&gDpu.reverting, true, __ATOMIC_ACQ_REL)) return true;
    gDpu.faults++;
    const uint32_t farHi = rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_FAR_HI);
    const uint32_t farLo = rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_FAR_LO);
    const uint32_t fsynr = rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_FSYNR0);
    // Snapshot both syndromes before bankBack clears the fault. The stream ID
    // is in GR1, independent of the table walk level reported by FSYNR0.
    const uint32_t fsynr1 = rd(gDpu.cbVa, INFINITI_DPU_SMMU_CB_FSYNR1);
    const uint32_t stream = rd(gDpu.smmu.va, INFINITI_DPU_SMMU_CBFRSYNRA(gDpu.newBank));
    IOLog("Infiniti DPU13: SMMU FAULT #%u CB%u FSR=%#x FAR=%08x%08x FSYNR0=%#x: reverting to CB%u/xMetalScanout\n",
          gDpu.faults, gDpu.newBank, fsr, farHi, farLo, fsynr, gDpu.oldBank);
    IOLog("Infiniti DPU13: fault source CB%u FSYNR1=%#x CBFRSYNRA=%#x sid=%#x\n",
          gDpu.newBank, fsynr1, stream, stream & 0xFFFFU);
    snprintf(gDpu.status, sizeof(gDpu.status), "fault-reverted(#%u,fsr=%x)", gDpu.faults, fsr);

    // Do not release pinned surfaces to the producer before both SSPPs
    // switch away. Refuse new maps/flips but retain the scanout keys until
    // the stream has been routed back to the original panel bank.
    __atomic_store_n(&gDpu.ubwcReady, false, __ATOMIC_RELEASE);
    __atomic_store_n(&native_ufs_dpu_state, 0U, __ATOMIC_RELEASE);
    resumeAutorefIfPaused("fault", false);
    (void)writePipesAndFlush(gDpu.panel, gDpu.stride, nullptr, false);
    const bool latched = waitFlushClear(gDpu.pipes.pipe_flush_mask, 60, 500U);
    uint32_t advanced = 0U;
    const bool settled = latched && gDpu.intfIdx >= 0 && waitPanelFrame(gDpu.intfOff, 1U, advanced);
    restoreAndReleaseDispLlcc();
    bankBack();
    deactivateScanoutSync();
    IOLog("Infiniti DPU13: fallback panel latch=%u settled=%u df=%u\n",
          unsigned(latched), unsigned(settled), advanced);
    return true;
}

void logFirstUbwcLinearSkip(uint32_t iova, uint32_t stride)
{
    if (gDpu.width != 1272U || gDpu.height != 2772U || iova == gDpu.panel) return;
    if (__atomic_exchange_n(&gDpu.ubwcSkipLogged, 1U, __ATOMIC_ACQ_REL) != 0U) return;
    const bool ready = __atomic_load_n(&gDpu.ubwcReady, __ATOMIC_ACQUIRE);
    const bool faulted = __atomic_load_n(&gDpu.ubwcFaulted, __ATOMIC_ACQUIRE);
    const bool tl = infinitiTimelineEnabled();
    const bool reg = __atomic_load_n(&gUbwcRegistered, __ATOMIC_ACQUIRE);
    const int slot = slotIndexOfIova(iova);
    const char *reason = "unknown";
    unsigned anchors = 0U, companions = 0U;
    bool anchorKnown = false, anchorPaired = false;
    uint32_t lastEpoch = 0U, lastProd = 0U;
    uint64_t firstPa = 0ULL;
    if (slot >= 0) {
        InfinitiDpuSlotKey key{};
        if (infiniti_dpu_slot_meta_snapshot(&gDpu.slotMeta[slot], &key)) firstPa = key.first;
    }
    if (gUbwcLock) {
        IOLockLock(gUbwcLock);
        for (const auto &a : gScanoutAnchors) {
            if (a.pa && a.refs) {
                ++anchors;
                if (firstPa && a.pa == firstPa) anchorKnown = true;
            }
        }
        for (const auto &c : gUbwcCompanions) {
            if (c.anchorPa && c.desc) {
                ++companions;
                if (firstPa && c.anchorPa == firstPa) {
                    anchorPaired = true;
                    lastEpoch = c.lastEpoch;
                    lastProd = c.lastProducer;
                }
            }
        }
        IOLockUnlock(gUbwcLock);
    }
    if (!ready) reason = faulted ? "ubwc-faulted" : "dpu-ubwc-not-ready";
    else if (!tl) reason = "no-timeline";
    else if (gDpu.faults != 0U) reason = "dpu-smmu-faulted";
    else if (slot < 0) reason = "non-slot-iova";
    else if (!reg || companions == 0U) reason = "no-companion-registered";
    else if (anchorPaired) reason = "linear-despite-companion";
    else reason = anchorKnown ? "anchor-known-no-companion" : "anchor-unknown";
    IOLog("Infiniti DPU13: first 1272x2772 linear flip reason=%s iova=%#x slot=%d stride=%u "
          "ready=%u tl=%u reg=%u anchors=%u comps=%u anchor_known=%u paired=%u ep=%u prod=%u\n",
          reason, iova, slot, stride, unsigned(ready), unsigned(tl), unsigned(reg),
          anchors, companions, unsigned(anchorKnown), unsigned(anchorPaired), lastEpoch, lastProd);
}

extern "C" bool
infiniti_dpu_flip(uint32_t iova, uint32_t stride)
{
    if (!__atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE) || infiniti_dpu_faulted()) return false;
    if (!iova || (stride != 0U && stride > 0xFFFFU)) return false;
    logFirstUbwcLinearSkip(iova, stride ? stride : gDpu.stride);
    if (__atomic_load_n(&gDpu.autorefPaused, __ATOMIC_ACQUIRE) != 0U) {
        resumeAutorefIfPaused("flip", true);
    }
    (void)writePipesAndFlush(iova, stride ? stride : gDpu.stride, nullptr, true);
    gDpu.flips++;
    if (__atomic_load_n(&gDisplaySleeping, __ATOMIC_ACQUIRE) != 0U) {
        (void)waitFlushClear(gDpu.pipes.pipe_flush_mask, 40, 500U);
        pauseAutorefForSleep();
    }
    return true;
}

extern "C" bool
infiniti_dpu_flip_ubwc(uint32_t slot_iova, const struct InfinitiDpuUbwcParams *ubwc)
{
    if (!__atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE) || infiniti_dpu_faulted()) return false;
    if (!ubwc || !__atomic_load_n(&gDpu.ubwcReady, __ATOMIC_ACQUIRE)) return false;
    const int slot = slotIndexOfIova(slot_iova);
    if (slot < 0 ||
        ((slot_iova - INFINITI_DPU_SLOT_BASE) % INFINITI_DPU_SLOT_BYTES) != 0U) {
        return false;
    }
    InfinitiDpuSlotKey key{};
    if (!infiniti_dpu_slot_meta_snapshot(&gDpu.slotMeta[slot], &key) || key.iova != slot_iova ||
        !infiniti_dpu_ubwc_covers_mapping(ubwc, key.pages)) {
        return false;
    }
    if (__atomic_load_n(&gDpu.autorefPaused, __ATOMIC_ACQUIRE) != 0U) {
        resumeAutorefIfPaused("flip-ubwc", true);
    }
    if (!writePipesAndFlush(slot_iova, ubwc->pixelPitch, ubwc, true)) {
        return false;
    }
    gDpu.flips++;
    gDpu.ubwcFlips++;
    if (__atomic_load_n(&gDisplaySleeping, __ATOMIC_ACQUIRE) != 0U) {
        (void)waitFlushClear(gDpu.pipes.pipe_flush_mask, 40, 500U);
        pauseAutorefForSleep();
    }
    return true;
}

extern "C" bool
infiniti_dpu_ubwc_present_failed(void)
{
    (void)checkAndLatchUbwcErrors("latch");
    return __atomic_load_n(&gDpu.ubwcFaulted, __ATOMIC_ACQUIRE);
}

extern "C" bool
infiniti_dpu_flush_pending(uint32_t *raw_flush)
{
    if (!__atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE) || infiniti_dpu_faulted()) {
        if (raw_flush) *raw_flush = 0U;
        return false;
    }
    (void)checkAndLatchUbwcErrors("poll");
    const uint32_t fl = rd(gDpu.mdss.va, gDpu.ctlOff + INFINITI_DPU_CTL_FLUSH);
    if (raw_flush) *raw_flush = fl;
    return (fl & gDpu.pipes.pipe_flush_mask) != 0U;
}

extern "C" uint32_t
infiniti_dpu_active_addr(void)
{
    if (!gDpu.mdss.va || gDpu.pipes.count == 0U) return 0U;
    const uint32_t rec = gDpu.pipes.rec0_offs[0];
    const uint32_t cur = rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_CUR_SRC0_ADDR);
    if (cur != 0U && cur != 0xFFFFFFFFU) {
        return cur;
    }
    return rd(gDpu.mdss.va, rec + INFINITI_DPU_REC_SRC0_ADDR);
}

extern "C" uint32_t
infiniti_dpu_panel_iova(void)
{
    return gDpu.panel;
}

extern "C" uint32_t
infiniti_dpu_panel_stride(void)
{
    return gDpu.stride;
}

extern "C" int
infiniti_dpu_vsync_irq_start(void (*cb)(void *), void *ctx, uint32_t mode)
{
    const uint32_t mask = infiniti_dpu_vsync_mode_mask(mode);
    if (mask == 0U) return -2;
    if (!armcpu_spi_attach || !armcpu_spi_mask) {
        IOLog("Infiniti DPU13: vsync IRQ refused (armcpu_spi_attach/mask unavailable)\n");
        return -3;
    }
    if (__atomic_load_n(&gVsyncIrq.enabled, __ATOMIC_ACQUIRE) != 0U) {
        infiniti_dpu_vsync_irq_stop();
    }
    if (!mapMmio(gDpu.mdss, INFINITI_DPU_MDSS_PA, INFINITI_DPU_MDSS_SIZE)) {
        IOLog("Infiniti DPU13: vsync IRQ MDSS map failed\n");
        return -1;
    }

    const uintptr_t mdssVa = gDpu.mdss.va;
    const uint32_t mdssVer = rd(mdssVa, INFINITI_DPU_MDSS_HW_VER);
    const uint32_t mdpVer  = rd(mdssVa, INFINITI_DPU_MDP_HW_VER);
    int probeIdx = gDpu.intfIdx;
    uint32_t probeOff = gDpu.intfOff;
    if (probeIdx < 0) {
        const uint32_t t1 = rd(mdssVa, INFINITI_DPU_INTF1_BASE + INFINITI_DPU_INTF_TEAR_EN);
        const uint32_t intf2Base = INFINITI_DPU_INTF_BASE + 2U * INFINITI_DPU_INTF_STEP;
        const uint32_t t2 = rd(mdssVa, intf2Base + INFINITI_DPU_INTF_TEAR_EN);
        if (((t1 & 1U) == 0U || t1 == 0xFFFFFFFFU) && (t2 & 1U) != 0U && t2 != 0xFFFFFFFFU) {
            probeIdx = 2;
            probeOff = intf2Base;
        }
    }
    uint32_t intfIdx = 1U, intfOff = INFINITI_DPU_INTF1_BASE;
    uint32_t tearBase = INFINITI_DPU_INTF1_TEAR_INTR_EN, otherTear = INFINITI_DPU_INTF2_TEAR_INTR_EN;
    infiniti_dpu_resolve_tear_intf(probeIdx, probeOff, &intfIdx, &intfOff, &tearBase, &otherTear);

    const uint32_t timingEn = rd(mdssVa, intfOff + INFINITI_DPU_INTF_TIMING_EN);
    const uint32_t teEn     = rd(mdssVa, intfOff + INFINITI_DPU_INTF_TEAR_EN);
    if (mdssVer != INFINITI_DPU_HW_VER_DPU13 || mdpVer != INFINITI_DPU_HW_VER_DPU13 ||
        timingEn != 0U || (teEn & 1U) == 0U || teEn == 0xFFFFFFFFU) {
        IOLog("Infiniti DPU13: vsync IRQ refused (ver=%#x/%#x intf=%u off=%#x timing_en=%#x te_en=%#x)\n",
              mdssVer, mdpVer, intfIdx, intfOff, timingEn, teEn);
        return -4;
    }

    uint64_t freq = 0ULL;
    __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(freq));
    if (freq == 0ULL) freq = 19200000ULL;

    const uint32_t initMdssSt = rd(mdssVa, INFINITI_DPU_MDSS_HW_INTR_STATUS);
    const uint32_t initTearSt = rd(mdssVa, tearBase + INFINITI_DPU_TEAR_INTR_ST_OFF);
    const uint32_t teInit     = rd(mdssVa, intfOff + INFINITI_DPU_INTF_TEAR_INIT) & 0xFFFFU;
    const uint32_t syncH      = rd(mdssVa, intfOff + INFINITI_DPU_INTF_TEAR_SYNC_H) & 0xFFFFU;
    const uint32_t rdPtrCfg0  = rd(mdssVa, intfOff + INFINITI_DPU_INTF_TEAR_RD_IRQ);
    const uint32_t wrPtrCfg0  = rd(mdssVa, intfOff + INFINITI_DPU_INTF_TEAR_WR_IRQ);
    const uint32_t arReg      = rd(mdssVa, intfOff + INFINITI_DPU_INTF_TEAR_AUTOREF);

    const uint32_t afterSanitizeSt = sanitizeMdssIrqs(mdssVa, initMdssSt, intfIdx, intfOff);
    if (infiniti_dpu_mdss_intr_is_blocking(afterSanitizeSt)) {
        IOLog("Infiniti DPU13: vsync IRQ refused (MDSS MDP/DSI summary still asserted %#x->%#x)\n",
              initMdssSt, afterSanitizeSt);
        return -5;
    }
    if (afterSanitizeSt != 0U) {
        IOLog("Infiniti DPU13: vsync IRQ proceeding with non-MDP/DSI residual mdss=%#x->%#x (storm_limit=%u)\n",
              initMdssSt, afterSanitizeSt, INFINITI_DPU_VSYNC_STORM_LIMIT);
    }

    uint32_t rdPtrCfg1 = rdPtrCfg0;
    if (mode == INFINITI_DPU_VSYNC_MODE_RD_PTR) {
        const uint32_t wantCfg = infiniti_dpu_vsync_rdptr_cfg_sanitize(
            rdPtrCfg0, teInit, syncH, gDpu.height ? gDpu.height : 2772U);
        if (wantCfg != (rdPtrCfg0 & 0xFFFFU)) {
            wr(mdssVa, intfOff + INFINITI_DPU_INTF_TEAR_RD_IRQ, wantCfg);
            rdPtrCfg1 = rd(mdssVa, intfOff + INFINITI_DPU_INTF_TEAR_RD_IRQ);
        }
    }

    unsigned observeArg = 0U;
    const bool observe = PE_parse_boot_argn("infiniti.display-observe", &observeArg, sizeof(observeArg))
                         && observeArg == 1U && __atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE);
    __atomic_fetch_add(&gVsyncIrq.seq, 1U, __ATOMIC_ACQ_REL);
    infiniti_dpu_vsync_stats_init(&gVsyncIrq.stats, mode, INFINITI_DPU_VSYNC_STORM_LIMIT);
    gVsyncIrq.ctlProbe = {};
    gVsyncIrq.ctlProbe.mask = infiniti_dpu_ctl_probe_mask(observe, gDpu.ctlIdx);
    __atomic_store_n(&gWriterProbe.enabled, observe ? 1U : 0U, __ATOMIC_RELAXED);
    gVsyncIrq.ticksPerSec       = freq;
    gVsyncIrq.intfIdx           = intfIdx;
    gVsyncIrq.intfOff           = intfOff;
    gVsyncIrq.tearIntrBase      = tearBase;
    gVsyncIrq.otherTearIntrBase = otherTear;
    gVsyncIrq.mode              = mode;
    gVsyncIrq.targetMask        = mask;
    gVsyncIrq.ctx               = ctx;
    __atomic_store_n(&gVsyncIrq.cb, cb, __ATOMIC_RELEASE);
    __atomic_store_n(&gVsyncIrq.sleeping, 0U, __ATOMIC_RELEASE);
    __atomic_store_n(&gVsyncIrq.enabled, 1U, __ATOMIC_RELEASE);
    __atomic_fetch_add(&gVsyncIrq.seq, 1U, __ATOMIC_RELEASE);

    wr(mdssVa, tearBase + INFINITI_DPU_TEAR_INTR_CLR_OFF, 0xFFFFFFFFU);
    wr(mdssVa, tearBase + INFINITI_DPU_TEAR_INTR_EN_OFF, mask);

    IOReturn rc = kIOReturnSuccess;
    if (gVsyncIrq.spiAttached == 0U) {
        uint32_t rb = 0U;
        uint64_t router = 0ULL;
        rc = armcpu_spi_attach(INFINITI_DPU_MDSS_INTID, false, &infinitiMdssVsyncIsr, nullptr, &rb, &router);
        if (rc != kIOReturnSuccess) {
            wr(mdssVa, tearBase + INFINITI_DPU_TEAR_INTR_EN_OFF, 0U);
            __atomic_store_n(&gVsyncIrq.enabled, 0U, __ATOMIC_RELEASE);
            IOLog("Infiniti DPU13: vsync IRQ attach failed rc=%#x intid=%u mode=%u\n",
                  static_cast<unsigned>(rc), INFINITI_DPU_MDSS_INTID, mode);
            return static_cast<int>(rc);
        }
        gVsyncIrq.spiAttached  = 1U;
        gVsyncIrq.attachRb     = rb;
        gVsyncIrq.attachRouter = router;
    } else {
        rc = armcpu_spi_mask(INFINITI_DPU_MDSS_INTID, false);
        if (rc != kIOReturnSuccess) {
            wr(mdssVa, tearBase + INFINITI_DPU_TEAR_INTR_EN_OFF, 0U);
            __atomic_store_n(&gVsyncIrq.enabled, 0U, __ATOMIC_RELEASE);
            IOLog("Infiniti DPU13: vsync IRQ unmask failed rc=%#x intid=%u\n",
                  static_cast<unsigned>(rc), INFINITI_DPU_MDSS_INTID);
            return static_cast<int>(rc);
        }
    }

    const uint32_t enRb = rd(mdssVa, tearBase + INFINITI_DPU_TEAR_INTR_EN_OFF);
    IOLog("Infiniti DPU13: vsync IRQ armed intid=%u rb=%#x router=%#llx intf=%u off=%#x tear_base=%#x "
          "mode=%u mask=%#x en=%#x mdss=%#x->%#x tear=%#x te_en=%#x te_init=%u sync_h=%#x "
          "rd_cfg=%u->%u wr_cfg=%u ar=%#x\n",
          INFINITI_DPU_MDSS_INTID, gVsyncIrq.attachRb,
          static_cast<unsigned long long>(gVsyncIrq.attachRouter),
          intfIdx, intfOff, tearBase, mode, mask, enRb, initMdssSt, afterSanitizeSt, initTearSt,
          teEn, teInit, syncH, rdPtrCfg0 & 0xFFFFU, rdPtrCfg1 & 0xFFFFU, wrPtrCfg0 & 0xFFFFU, arReg);
    return 0;
}

extern "C" void
infiniti_dpu_vsync_irq_stop(void)
{
    __atomic_store_n(&gVsyncIrq.enabled, 0U, __ATOMIC_RELEASE);
    if (gDpu.mdss.va) {
        wr(gDpu.mdss.va, gVsyncIrq.tearIntrBase + INFINITI_DPU_TEAR_INTR_EN_OFF, 0U);
        wr(gDpu.mdss.va, gVsyncIrq.tearIntrBase + INFINITI_DPU_TEAR_INTR_CLR_OFF, 0xFFFFFFFFU);
    }
    if (gVsyncIrq.spiAttached != 0U && armcpu_spi_mask) {
        (void)armcpu_spi_mask(INFINITI_DPU_MDSS_INTID, true);
    }
    drainVsyncIsr();
    __atomic_store_n(&gVsyncIrq.cb, static_cast<void (*)(void *)>(nullptr), __ATOMIC_RELEASE);
    gVsyncIrq.ctx = nullptr;
}

extern "C" void
infiniti_dpu_vsync_irq_set_sleep(bool sleeping)
{
    const bool prevDispSleeping = __atomic_load_n(&gDisplaySleeping, __ATOMIC_ACQUIRE) != 0U;
    if (!gDpu.mdss.va) {
        __atomic_store_n(&gDisplaySleeping, sleeping ? 1U : 0U, __ATOMIC_RELEASE);
        if (sleeping && !prevDispSleeping) {
            gDisplaySleepStartAbs = mach_absolute_time();
            const uint32_t sc = ++gDisplaySleepCount;
            IOLog("Infiniti DPU13: display sleep #%u (no-mdss)\n", sc);
            if (native_infiniti_gpu_note_display_sleep) {
                native_infiniti_gpu_note_display_sleep(true);
            }
            native_infiniti_touch_display_changed();
        } else if (!sleeping && prevDispSleeping) {
            uint64_t sleptNs = 0ULL;
            const uint64_t now = mach_absolute_time();
            if (now > gDisplaySleepStartAbs && gDisplaySleepStartAbs != 0ULL) {
                absolutetime_to_nanoseconds(now - gDisplaySleepStartAbs, &sleptNs);
            }
            const uint32_t wc = ++gDisplayWakeCount;
            IOLog("Infiniti DPU13: display wake #%u slept_ms=%llu (no-mdss)\n",
                  wc, static_cast<unsigned long long>(sleptNs / 1000000ULL));
            if (native_infiniti_gpu_note_display_sleep) {
                native_infiniti_gpu_note_display_sleep(false);
            }
            native_infiniti_touch_display_changed();
        }
        return;
    }
    const bool attached     = gVsyncIrq.spiAttached != 0U;
    const bool enabled      = __atomic_load_n(&gVsyncIrq.enabled, __ATOMIC_ACQUIRE) != 0U;
    const bool stormTripped = __atomic_load_n(&gVsyncIrq.stats.storm_tripped, __ATOMIC_ACQUIRE) != 0U;
    const bool wasSleeping  = __atomic_load_n(&gVsyncIrq.sleeping, __ATOMIC_ACQUIRE) != 0U;
    bool nextSleeping = wasSleeping;
    const InfinitiDpuSleepOp op = infiniti_dpu_vsync_sleep_transition(
        attached, enabled, stormTripped, gVsyncIrq.targetMask, wasSleeping, sleeping, &nextSleeping);

    if (sleeping) {
        __atomic_store_n(&gDisplaySleeping, 1U, __ATOMIC_RELEASE);
        if (op == INFINITI_DPU_SLEEP_OP_SLEEP) {
            __atomic_store_n(&gVsyncIrq.sleeping, 1U, __ATOMIC_RELEASE);
            wr(gDpu.mdss.va, gVsyncIrq.tearIntrBase + INFINITI_DPU_TEAR_INTR_EN_OFF, 0U);
            wr(gDpu.mdss.va, gVsyncIrq.tearIntrBase + INFINITI_DPU_TEAR_INTR_CLR_OFF, 0xFFFFFFFFU);
            if (armcpu_spi_mask) (void)armcpu_spi_mask(INFINITI_DPU_MDSS_INTID, true);
            drainVsyncIsr();
        } else if (attached && nextSleeping != wasSleeping) {
            __atomic_store_n(&gVsyncIrq.sleeping, nextSleeping ? 1U : 0U, __ATOMIC_RELEASE);
        }
        pauseAutorefForSleep();
        if (!prevDispSleeping) {
            gDisplaySleepStartAbs = mach_absolute_time();
            const uint32_t sc = ++gDisplaySleepCount;
            IOLog("Infiniti DPU13: display sleep #%u (vbl_op=%u ar_paused=%u)\n",
                  sc, unsigned(op),
                  __atomic_load_n(&gDpu.autorefPaused, __ATOMIC_ACQUIRE) != 0U ? 1U : 0U);
            if (native_infiniti_gpu_note_display_sleep) {
                native_infiniti_gpu_note_display_sleep(true);
            }
            native_infiniti_touch_display_changed();
        }
        return;
    }

    // Wake: re-verify UBWC top/QoS regs and restore TEAR_AUTOREF + flush before VSync IRQ unmasks.
    if (__atomic_load_n(&gDpu.live, __ATOMIC_ACQUIRE) && gDpu.mdss.va) {
        if (__atomic_load_n(&gDpu.ubwcReady, __ATOMIC_ACQUIRE) && !programMdssUbwcTop(false)) {
            __atomic_store_n(&gDpu.ubwcReady, false, __ATOMIC_RELEASE);
            __atomic_store_n(&gDpu.ubwcFaulted, true, __ATOMIC_RELEASE);
        }
        saveAndProgramPipeQos(false, false);
    }
    resumeAutorefIfPaused("wake", true, true);
    __atomic_store_n(&gDisplaySleeping, 0U, __ATOMIC_RELEASE);

    if (op == INFINITI_DPU_SLEEP_OP_WAKE) {
        const uintptr_t mdssVa = gDpu.mdss.va;
        const uint32_t intfOff = gVsyncIrq.intfOff;
        if (gVsyncIrq.mode == INFINITI_DPU_VSYNC_MODE_RD_PTR) {
            const uint32_t teInit  = rd(mdssVa, intfOff + INFINITI_DPU_INTF_TEAR_INIT) & 0xFFFFU;
            const uint32_t syncH   = rd(mdssVa, intfOff + INFINITI_DPU_INTF_TEAR_SYNC_H) & 0xFFFFU;
            const uint32_t rdCfg   = rd(mdssVa, intfOff + INFINITI_DPU_INTF_TEAR_RD_IRQ);
            const uint32_t wantCfg = infiniti_dpu_vsync_rdptr_cfg_sanitize(
                rdCfg, teInit, syncH, gDpu.height ? gDpu.height : 2772U);
            if (wantCfg != (rdCfg & 0xFFFFU)) {
                wr(mdssVa, intfOff + INFINITI_DPU_INTF_TEAR_RD_IRQ, wantCfg);
            }
        }
        __atomic_fetch_add(&gVsyncIrq.seq, 1U, __ATOMIC_ACQ_REL);
        infiniti_dpu_vsync_stats_on_wake(&gVsyncIrq.stats);
        gVsyncIrq.ctlProbe.saw_low = false; // Do not bridge an unobserved sleep interval.
        __atomic_fetch_add(&gVsyncIrq.seq, 1U, __ATOMIC_RELEASE);
        wr(mdssVa, gVsyncIrq.tearIntrBase + INFINITI_DPU_TEAR_INTR_CLR_OFF, 0xFFFFFFFFU);
        wr(mdssVa, gVsyncIrq.tearIntrBase + INFINITI_DPU_TEAR_INTR_EN_OFF, gVsyncIrq.targetMask);
        __atomic_store_n(&gVsyncIrq.sleeping, 0U, __ATOMIC_RELEASE);
        if (armcpu_spi_mask) (void)armcpu_spi_mask(INFINITI_DPU_MDSS_INTID, false);
    } else if (attached && nextSleeping != wasSleeping) {
        __atomic_store_n(&gVsyncIrq.sleeping, nextSleeping ? 1U : 0U, __ATOMIC_RELEASE);
    }

    if (prevDispSleeping) {
        uint64_t sleptNs = 0ULL;
        const uint64_t now = mach_absolute_time();
        if (now > gDisplaySleepStartAbs && gDisplaySleepStartAbs != 0ULL) {
            absolutetime_to_nanoseconds(now - gDisplaySleepStartAbs, &sleptNs);
        }
        const uint32_t wc = ++gDisplayWakeCount;
        IOLog("Infiniti DPU13: display wake #%u slept_ms=%llu (vbl_op=%u ar_paused=%u)\n",
              wc, static_cast<unsigned long long>(sleptNs / 1000000ULL), unsigned(op),
              __atomic_load_n(&gDpu.autorefPaused, __ATOMIC_ACQUIRE) != 0U ? 1U : 0U);
        if (native_infiniti_gpu_note_display_sleep) {
            native_infiniti_gpu_note_display_sleep(false);
        }
        native_infiniti_touch_display_changed();
    }
}

extern "C" bool
native_infiniti_display_is_sleeping(void)
{
    return __atomic_load_n(&gDisplaySleeping, __ATOMIC_ACQUIRE) != 0U;
}

extern "C" bool
infiniti_dpu_vsync_irq_active(void)
{
    return __atomic_load_n(&gVsyncIrq.enabled, __ATOMIC_ACQUIRE) != 0U &&
           __atomic_load_n(&gVsyncIrq.sleeping, __ATOMIC_ACQUIRE) == 0U &&
           __atomic_load_n(&gVsyncIrq.stats.storm_tripped, __ATOMIC_ACQUIRE) == 0U &&
           __atomic_load_n(&gVsyncIrq.stats.count, __ATOMIC_ACQUIRE) > 0ULL;
}

static bool vsyncSnapshot(InfinitiDpuVsyncSnap *out, InfinitiDpuCtlProbe *probe)
{
    if (probe) *probe = {};
    if (!out) return false;
    if (gVsyncIrq.mode == INFINITI_DPU_VSYNC_MODE_OFF) {
        infiniti_dpu_vsync_stats_to_snap(nullptr, out);
        return false;
    }
    for (unsigned tries = 0U; tries < 64U; ++tries) {
        const uint32_t s0 = __atomic_load_n(&gVsyncIrq.seq, __ATOMIC_ACQUIRE);
        if ((s0 & 1U) != 0U) {
            __asm__ volatile("yield" ::: "memory");
            continue;
        }
        InfinitiDpuVsyncSnap tmp{};
        infiniti_dpu_vsync_stats_to_snap(&gVsyncIrq.stats, &tmp);
        InfinitiDpuCtlProbe observation{};
        if (probe) observation = gVsyncIrq.ctlProbe;
        __atomic_thread_fence(__ATOMIC_ACQUIRE);
        const uint32_t s1 = __atomic_load_n(&gVsyncIrq.seq, __ATOMIC_ACQUIRE);
        if (s0 == s1) {
            *out = tmp;
            if (probe) *probe = observation;
            return true;
        }
    }
    // A preempted writer may still be updating both clocks and the IRQ count.
    // Only publish a sample from a single, stable, even generation.
    infiniti_dpu_vsync_stats_to_snap(nullptr, out);
    return false;
}

extern "C" bool
infiniti_dpu_vsync_irq_snapshot(struct InfinitiDpuVsyncSnap *out)
{
    return vsyncSnapshot(out, nullptr);
}

extern "C" uint32_t
infiniti_dpu_vsync_irq_count32(void)
{
    if (gVsyncIrq.mode == INFINITI_DPU_VSYNC_MODE_OFF) return 0U;
    return static_cast<uint32_t>(__atomic_load_n(&gVsyncIrq.stats.count, __ATOMIC_ACQUIRE));
}

extern "C" void
infiniti_dpu_log_diag(void)
{
    if (!gDpu.tried && gVsyncIrq.mode == INFINITI_DPU_VSYNC_MODE_OFF) return;
    InfinitiDpuVsyncSnap snap{};
    InfinitiDpuCtlProbe probe{};
    // Do not report a transient read failure as a counter reset or an IRQ shutdown.
    if (!vsyncSnapshot(&snap, &probe) && gVsyncIrq.mode != INFINITI_DPU_VSYNC_MODE_OFF) return;
    if (__atomic_load_n(&gWriterProbe.enabled, __ATOMIC_RELAXED)) {
        IOLog("Infiniti DPU13: writer held=%llu busy=%llu clear=%llu no_fc=%llu same_fc=%llu generations=%llu\n",
              static_cast<unsigned long long>(__atomic_load_n(&gWriterProbe.held, __ATOMIC_RELAXED)),
              static_cast<unsigned long long>(__atomic_load_n(&gWriterProbe.busy, __ATOMIC_RELAXED)),
              static_cast<unsigned long long>(__atomic_load_n(&gWriterProbe.clear, __ATOMIC_RELAXED)),
              static_cast<unsigned long long>(__atomic_load_n(&gWriterProbe.noFc, __ATOMIC_RELAXED)),
              static_cast<unsigned long long>(__atomic_load_n(&gWriterProbe.sameFc, __ATOMIC_RELAXED)),
              static_cast<unsigned long long>(__atomic_load_n(&gWriterProbe.generations, __ATOMIC_RELAXED)));
    }
    if (probe.mask) {
        IOLog("Infiniti DPU13: CTL_DONE passive mask=%#x samples=%llu high=%llu rises=%llu invalid=%llu "
              "last_intr2=%#x last_intf_frame=%u\n", probe.mask,
              static_cast<unsigned long long>(probe.samples), static_cast<unsigned long long>(probe.high),
              static_cast<unsigned long long>(probe.rises), static_cast<unsigned long long>(probe.invalid),
              probe.last_status, probe.last_frame);
    }
    const uint64_t spiCnt = (gVsyncIrq.spiAttached != 0U && armcpu_spi_count)
                                ? armcpu_spi_count(INFINITI_DPU_MDSS_INTID)
                                : 0ULL;
    IOLog("Infiniti DPU13: status=%s flips=%u faults=%u sync=%u held=%#x ubwc=%u/%u/%u/%u ubwc_reg=%u tl=%u "
          "disp_llcc=%u/%u vbl_mode=%u vbl_cnt=%llu spi=%llu "
          "vbl_dt_us=%u/%u/%u spur=%u storm=%u ar_pause=%u ar_resume=%u ar_paused=%u slp=%u\n",
          gDpu.status, gDpu.flips, gDpu.faults, unsigned(gDpu.backendRegistered),
          __atomic_load_n(&gDpu.heldSlotMask, __ATOMIC_RELAXED),
          unsigned(__atomic_load_n(&gDpu.ubwcReady, __ATOMIC_RELAXED)),
          unsigned(__atomic_load_n(&gDpu.curModeUbwc, __ATOMIC_RELAXED)),
          gDpu.ubwcFlips, gDpu.ubwcFallbacks,
          unsigned(__atomic_load_n(&gUbwcRegistered, __ATOMIC_RELAXED)),
          unsigned(infinitiTimelineEnabled()),
          unsigned(gDpu.dispLlccActive), unsigned(gDpu.dispLlccOwned.voted), snap.mode,
          static_cast<unsigned long long>(snap.count), static_cast<unsigned long long>(spiCnt),
          snap.dt_last_us, snap.dt_min_us, snap.dt_max_us, snap.spurious, snap.storm_tripped,
          gDpu.autorefPauses, gDpu.autorefResumes,
          __atomic_load_n(&gDpu.autorefPaused, __ATOMIC_ACQUIRE) != 0U ? 1U : 0U,
          __atomic_load_n(&gDisplaySleeping, __ATOMIC_ACQUIRE) != 0U ? 1U : 0U);
}

// Upstream GopFramebuffer optional Sheng hooks: arm64e static kernel links emit chained
// fixup imports if weak_import callers bind to weak_def symbols across TUs, which XnuPrelink
// rejects. Infiniti owns its DPU13 VBlank and panel sleep natively, so define strong stubs.
extern "C" void sheng_gpu_note_display_wait(void)
{
    if (!__atomic_load_n(&gDisplaySleeping, __ATOMIC_ACQUIRE)) {
        native_infiniti_gpu_note_display_wait();
    }
}
extern "C" int sheng_dpu_vblank_register(void (*cb)(void *), void *ctx)
{
    (void)cb;
    (void)ctx;
    return -1;
}
extern "C" void sheng_dpu_vblank_arm(bool enable) { (void)enable; }
extern "C" uint64_t sheng_dpu_vblank_last_abs(void) { return 0; }
extern "C" void sheng_display_standby_notify(bool off) { (void)off; }
extern "C" void sheng_display_standby_wait_awake(void) {}

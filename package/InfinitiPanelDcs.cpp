// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "InfinitiPanelDcs.h"
#include "InfinitiDpuDirect.h"

#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOLocks.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <kern/clock.h>
#include <mach/mach_time.h>
#include <pexpert/pexpert.h>
#include <sys/errno.h>
#include <sys/kauth.h>
#include <sys/sysctl.h>

extern struct sysctl_oid_list sysctl__kern_children;

namespace {

constexpr uint32_t kMaxErrLogs = 32u;

IOMemoryMap *gMap = nullptr;
volatile uint32_t *gDsi = nullptr;
IOLock *gLock = nullptr;
uint32_t gTimeoutLogs = 0;
uint32_t gLastRecovered = 0;
InfinitiDsiTransfer gPanelTransfer{};

// Protected by the same lock as the two DCS packets. This records host DMA
// completion, never panel acknowledgement or an optical brightness reading.
struct DbvStats {
    uint64_t attempts, completed, failed, skipped;
    uint64_t attemptUs, completedUs;
    int target, lastComplete, result;
    bool pending;
};

DbvStats gDbv{};
bool gObserveDbv = false;
sysctl_oid gDbvOid{};

void recordDbv(uint16_t dbv, int rc)
{
    if (!gObserveDbv) return;
    uint64_t ns = 0;
    absolutetime_to_nanoseconds(mach_absolute_time(), &ns);
    ++gDbv.attempts;
    gDbv.attemptUs = ns / 1000U;
    gDbv.target = dbv;
    gDbv.result = rc;
    gDbv.pending = gPanelTransfer.pending;
    if (rc == 0) {
        ++gDbv.completed;
        gDbv.lastComplete = dbv;
        gDbv.completedUs = gDbv.attemptUs;
    } else {
        ++gDbv.failed;
        if (rc == -2) ++gDbv.skipped;
    }
}

int readDbv(sysctl_oid *, void *, int, sysctl_req *req)
{
    if (req->newptr || !kauth_cred_issuser(kauth_cred_get())) return EPERM;
    char text[320];
    if (!req->oldptr) return SYSCTL_OUT(req, nullptr, sizeof(text));
    IOLockLock(gLock);
    const DbvStats snap = gDbv;
    IOLockUnlock(gLock);
    const int n = snprintf(text, sizeof(text),
        "attempts=%llu completed=%llu failed=%llu skipped=%llu target_dbv=%d completed_dbv=%d "
        "result=%d pending=%u attempt_us=%lld completed_us=%lld",
        static_cast<unsigned long long>(snap.attempts), static_cast<unsigned long long>(snap.completed),
        static_cast<unsigned long long>(snap.failed), static_cast<unsigned long long>(snap.skipped),
        snap.attempts ? snap.target : -1, snap.completed ? snap.lastComplete : -1,
        snap.attempts ? snap.result : -1, unsigned(snap.pending),
        snap.attempts ? static_cast<long long>(snap.attemptUs) : -1LL,
        snap.completed ? static_cast<long long>(snap.completedUs) : -1LL);
    if (n < 0 || static_cast<size_t>(n) >= sizeof(text)) return EIO;
    return SYSCTL_OUT(req, text, static_cast<size_t>(n) + 1U);
}

void registerDbvObserver()
{
    unsigned value = 0;
    if (!PE_parse_boot_argn("infiniti.display-observe", &value, sizeof(value)) || value != 1) return;
    gDbvOid.oid_parent = &sysctl__kern_children;
    gDbvOid.oid_number = OID_AUTO;
    gDbvOid.oid_kind = static_cast<int>(CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED | CTLFLAG_OID2);
    gDbvOid.oid_name = "infiniti_panel_dbv";
    gDbvOid.oid_handler = readDbv;
    gDbvOid.oid_fmt = "A";
    gDbvOid.oid_descr = "PLK110 panel command DMA completions (root diagnostics)";
    gDbvOid.oid_version = SYSCTL_OID_VERSION;
    sysctl_register_oid(&gDbvOid);
    gObserveDbv = true;
}

uint32_t dsiRead(void *ctx, uint32_t reg)
{
    auto *dsi = static_cast<volatile uint32_t *>(ctx);
    return dsi[reg / 4u];
}

void dsiWrite(void *ctx, uint32_t reg, uint32_t value)
{
    auto *dsi = static_cast<volatile uint32_t *>(ctx);
    dsi[reg / 4u] = value;
    __asm__ volatile("dsb sy" ::: "memory");
}

void dsiDelayUs(void *, uint32_t us)
{
    IODelay(us);
}

inline uint32_t longHeader(unsigned bytes)
{
    return 0xC0000000u | (0x39u << 16) | bytes;
}

int sendPacket(volatile uint32_t *dsi, const uint32_t *words, unsigned count)
{
    const InfinitiDsiIoOps ops = {
        &dsiRead,
        &dsiWrite,
        &dsiDelayUs,
        const_cast<uint32_t *>(dsi),
    };
    uint32_t postInt = 0u;
    uint32_t postStatus = 0u;
    const int rc = infiniti_dsi_send_tracked(&ops, words, count, &postInt, &postStatus, &gPanelTransfer);
    if (rc != 0 && gTimeoutLogs < kMaxErrLogs) {
        ++gTimeoutLogs;
        IOLog("Infiniti PanelDCS: TPG DMA fail #%u status=%#x int_ctrl=%#x ctrl=%#x dma_ctrl=%#x trig=%#x tpg=%#x dma_offset=%#x pending=%u command=%#x skipped=%u\n",
              gTimeoutLogs, postStatus, postInt,
              dsiRead(ops.ctx, INFINITI_DSI_REG_CTRL),
              dsiRead(ops.ctx, INFINITI_DSI_REG_DMA_CTRL),
              dsiRead(ops.ctx, INFINITI_DSI_REG_TRIG_CTRL),
              dsiRead(ops.ctx, INFINITI_DSI_REG_TPG_CTRL),
              dsiRead(ops.ctx, INFINITI_DSI_REG_DMA_OFFSET),
              unsigned(gPanelTransfer.pending), words && count > 1U ? (words[1] & 0xffU) : 0U,
              unsigned(rc == -2));
    }
    return rc;
}

} // namespace

extern "C" int infiniti_panel_open(void)
{
    if (__atomic_load_n(&gDsi, __ATOMIC_ACQUIRE) != nullptr) {
        return 0;
    }

    IOLock *lock = IOLockAlloc();
    IODeviceMemory *memory = IODeviceMemory::withRange(INFINITI_DPU_DSI0_PA, INFINITI_DPU_DSI_SIZE);
    IOMemoryMap *map = memory ? memory->map(kIOMapAnywhere | kIOMapInhibitCache) : nullptr;
    if (memory) {
        memory->release();
    }
    volatile uint32_t *dsi = map ? reinterpret_cast<volatile uint32_t *>(map->getVirtualAddress()) : nullptr;
    if (!lock || !dsi) {
        OSSafeReleaseNULL(map);
        if (lock) {
            IOLockFree(lock);
        }
        IOLog("Infiniti PanelDCS: dsi0 map/lock failed\n");
        return -1;
    }

    const uint32_t hwVersion = dsiRead(const_cast<uint32_t *>(dsi), INFINITI_DSI_REG_HW_VER);
    const uint32_t ctrl = dsiRead(const_cast<uint32_t *>(dsi), INFINITI_DSI_REG_CTRL);
    const uint32_t dmaCtrl = dsiRead(const_cast<uint32_t *>(dsi), INFINITI_DSI_REG_DMA_CTRL);
    const uint32_t tpgCtrl = dsiRead(const_cast<uint32_t *>(dsi), INFINITI_DSI_REG_TPG_CTRL);
    const uint32_t status = dsiRead(const_cast<uint32_t *>(dsi), INFINITI_DSI_REG_STATUS);
    const uint32_t clkCtrl = dsiRead(const_cast<uint32_t *>(dsi), INFINITI_DSI_REG_CLK_CTRL);
    IOLog("Infiniti PanelDCS: dsi0 hw_ver=%#x ctrl=%#x status=%#x clk=%#x dma_ctrl=%#x tpg_ctrl=%#x\n",
          hwVersion, ctrl, status, clkCtrl, dmaCtrl, tpgCtrl);

    if (ctrl == 0xFFFFFFFFu || !(ctrl & INFINITI_DSI_CTRL_ENABLE)) {
        OSSafeReleaseNULL(map);
        IOLockFree(lock);
        IOLog("Infiniti PanelDCS: dsi0 disabled or unreadable (ctrl=%#x)\n", ctrl);
        return -1;
    }

    gLock = lock;
    gMap = map;
    registerDbvObserver();
    __atomic_store_n(&gDsi, dsi, __ATOMIC_RELEASE);
    return 0;
}

extern "C" int infiniti_panel_set_level(uint16_t dbv)
{
    volatile uint32_t *dsi = __atomic_load_n(&gDsi, __ATOMIC_ACQUIRE);
    if (!dsi || !gLock) {
        return -1;
    }
    dbv = infiniti_panel_clamp_dbv(dbv);

    const uint8_t hi = static_cast<uint8_t>((dbv >> 8) & 0xFFu);
    const uint8_t lo = static_cast<uint8_t>(dbv & 0xFFu);
    const uint32_t page[2] = {
        longHeader(4u),
        0xFFu | (0x5Au << 8) | (0xA5u << 16) | (0x00u << 24),
    };
    const uint32_t brightness[2] = {
        longHeader(3u),
        0x51u | (static_cast<uint32_t>(hi) << 8) | (static_cast<uint32_t>(lo) << 16) | (0xFFu << 24),
    };

    IOLockLock(gLock);
    int rc = sendPacket(dsi, page, 2u);
    if (rc == 0) {
        rc = sendPacket(dsi, brightness, 2u);
    }
    recordDbv(dbv, rc);
    if (rc == 0 && gTimeoutLogs != gLastRecovered) {
        gLastRecovered = gTimeoutLogs;
        IOLog("Infiniti PanelDCS: page and brightness complete after logged failure #%u\n",
              gLastRecovered);
    }
    IOLockUnlock(gLock);
    return rc;
}

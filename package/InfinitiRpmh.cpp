// SPDX-License-Identifier: BSD-2-Clause-Patent
// Global SM8850 (PLK110 / OnePlus 15) CMD-DB (0x81C60000) & APPS RSC DRV2 (0x18920000)
// Active TCS 0..2 shared lock and transaction helpers.
// Zero static C++ constructors; -Wall -Wextra -Werror -mgeneral-regs-only clean.

#include "InfinitiRpmh.h"
#include "InfinitiRpmhTcs.h"

#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOLocks.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/errno.h>

namespace {

using namespace infiniti_rpmh;

constexpr uint64_t kCmdDbPa          = 0x81C60000ULL;
constexpr uint32_t kCmdDbSize        = 0x00020000U;
constexpr uint32_t kCmdDbMagic       = 0x0C0330DBU;
constexpr uint32_t kCmdDbHeaderBytes = 0x90U;
constexpr uint32_t kCmdDbSlaves      = 8U;
constexpr uint32_t kCmdDbEntryBytes  = 24U;
constexpr uint16_t kCmdDbTypeVrm     = 4U;

constexpr uint64_t kAppsRscPa        = 0x18920000ULL;
constexpr uint32_t kAppsRscSize      = 0x00010000U;

constexpr uint32_t kRscIrqClear      = 0x08U;

constexpr uint32_t kTcsCtrlAmcMode   = 1U << 16;
constexpr uint32_t kTcsCtrlTrigger   = 1U << 24;
constexpr uint32_t kTcsMsgIdWrResp   = 8U | (1U << 8) | (1U << 16);

constexpr uint32_t kVrmRegVoltage    = 0x00U;
constexpr uint32_t kVrmRegEnable     = 0x04U;
constexpr uint32_t kVrmRegMode       = 0x08U;

inline uint32_t tcsCmdMsgId(uint32_t c) { return 0x34U + kRscCmdStride * c; }
inline uint32_t tcsCmdData(uint32_t c)  { return 0x3CU + kRscCmdStride * c; }
inline uint32_t tcsCmdStatus(uint32_t c){ return 0x40U + kRscCmdStride * c; }

// Gunyah-safe single-instruction 32-bit MMIO helpers (no ldp/stp or post-index).
uint32_t __attribute__((noinline)) mmioRd32(uintptr_t addr)
{
    uint32_t v = 0U;
    __asm__ volatile("ldr %w0, [%1]" : "=r"(v) : "r"(addr) : "memory");
    __asm__ volatile("dsb ld" ::: "memory");
    return v;
}

void __attribute__((noinline)) mmioWr32(uintptr_t addr, uint32_t v)
{
    __asm__ volatile("str %w0, [%1]" :: "r"(v), "r"(addr) : "memory");
    __asm__ volatile("dsb sy" ::: "memory");
}

IOLock *gRpmhLock;
IOMemoryMap *gCmdDbMap;
uintptr_t gCmdDbVa;
IOMemoryMap *gRscMap;
uintptr_t gRscVa;
uint32_t gRscValidated; // 0 = unchecked, 1 = valid, 2 = invalid

IOLock *ensureRpmhLock()
{
    IOLock *cur = __atomic_load_n(&gRpmhLock, __ATOMIC_ACQUIRE);
    if (cur) return cur;
    IOLock *made = IOLockAlloc();
    if (!made) return nullptr;
    if (__atomic_compare_exchange_n(&gRpmhLock, &cur, made, false,
                                    __ATOMIC_RELEASE, __ATOMIC_ACQUIRE)) {
        return made;
    }
    IOLockFree(made);
    return cur;
}

uintptr_t mapOnce(uint64_t pa, uint32_t size, IOOptionBits opts,
                  uintptr_t *vaSlot, IOMemoryMap **mapSlot)
{
    uintptr_t cur = __atomic_load_n(vaSlot, __ATOMIC_ACQUIRE);
    if (cur) return cur;
    IODeviceMemory *mem = IODeviceMemory::withRange(pa, size);
    IOMemoryMap *map = mem ? mem->map(opts) : nullptr;
    if (mem) mem->release();
    if (!map) return 0U;
    const uintptr_t va = static_cast<uintptr_t>(map->getVirtualAddress());
    if (!va || map->getLength() < size) {
        map->release();
        return 0U;
    }
    uintptr_t expected = 0U;
    if (__atomic_compare_exchange_n(vaSlot, &expected, va, false,
                                    __ATOMIC_RELEASE, __ATOMIC_ACQUIRE)) {
        *mapSlot = map;
        return va;
    }
    map->release();
    return expected;
}

uintptr_t ensureCmdDb()
{
    return mapOnce(kCmdDbPa, kCmdDbSize,
                   kIOMapAnywhere | kIOMapInhibitCache | kIOMapReadOnly,
                   &gCmdDbVa, &gCmdDbMap);
}

uintptr_t ensureRscLocked()
{
    const uintptr_t va = mapOnce(kAppsRscPa, kAppsRscSize,
                                 kIOMapAnywhere | kIOMapInhibitCache,
                                 &gRscVa, &gRscMap);
    if (!va) return 0U;
    if (gRscValidated == 0U) {
        const uint32_t id = mmioRd32(va + 0x00U);
        const uint32_t cfg = mmioRd32(va + 0x0CU);
        const uint32_t major = (id >> 16) & 0xFFU;
        const bool ok = (major == 3U || major == 4U) &&
                        ((cfg >> 12) & 0x3FU) >= 8U &&
                        (cfg >> 27) >= 2U;
        gRscValidated = ok ? 1U : 2U;
        if (!ok) {
            IOLog("Infiniti RPMh: unexpected DRV2 id=%#x config=%#x\n", id, cfg);
        }
    }
    return (gRscValidated == 1U) ? va : 0U;
}

uint32_t cmdDbLookupBySlave(const char *name, uint16_t slaveType)
{
    if (!name || name[0] == '\0') return 0U;
    uint32_t key[2] = {0U, 0U};
    unsigned len = 0U;
    while (name[len] != '\0') {
        if (len >= 8U) return 0U;
        key[len / 4U] |= static_cast<uint32_t>(static_cast<uint8_t>(name[len])) << (8U * (len % 4U));
        ++len;
    }

    const uintptr_t db = ensureCmdDb();
    if (!db) return 0U;
    if (mmioRd32(db + 4U) != kCmdDbMagic) return 0U;

    for (unsigned s = 0U; s < kCmdDbSlaves; ++s) {
        const uint32_t hdr = 8U + 16U * s;
        const uint32_t w0 = mmioRd32(db + hdr);
        const uint32_t w1 = mmioRd32(db + hdr + 4U);
        const uint16_t id = static_cast<uint16_t>(w0 & 0xFFFFU);
        if (id == 0U || (slaveType != 0U && id != slaveType)) continue;
        const uint32_t start = kCmdDbHeaderBytes + (w0 >> 16);
        const uint32_t count = w1 >> 16;
        if ((start & 3U) != 0U || start > kCmdDbSize ||
            count > (kCmdDbSize - start) / kCmdDbEntryBytes) {
            continue;
        }
        for (uint32_t i = 0U; i < count; ++i) {
            const uint32_t at = start + i * kCmdDbEntryBytes;
            if (mmioRd32(db + at) == key[0] && mmioRd32(db + at + 4U) == key[1]) {
                return mmioRd32(db + at + 16U);
            }
        }
    }
    return 0U;
}

} // namespace

extern "C" void native_infiniti_rpmh_lock(void)
{
    if (IOLock *lock = ensureRpmhLock()) {
        IOLockLock(lock);
    }
}

extern "C" void native_infiniti_rpmh_unlock(void)
{
    if (IOLock *lock = __atomic_load_n(&gRpmhLock, __ATOMIC_ACQUIRE)) {
        IOLockUnlock(lock);
    }
}

extern "C" uint32_t native_infiniti_rpmh_cmd_db_lookup(const char *name)
{
    return cmdDbLookupBySlave(name, 0U);
}

extern "C" int native_infiniti_rpmh_send_batch_wait(const InfinitiRpmhCmd *cmds, uint32_t count,
                                                    uint32_t wait_mask)
{
    if (!cmds || count == 0U || count > kRscMaxCmds) return -EINVAL;
    for (uint32_t i = 0U; i < count; ++i) {
        if (cmds[i].addr == 0U) return -EINVAL;
    }

    native_infiniti_rpmh_lock();
    const uintptr_t rsc = ensureRscLocked();
    if (!rsc) {
        native_infiniti_rpmh_unlock();
        return -ENODEV;
    }

    const int picked = selectActiveTcs(
        [rsc](uint32_t offset) { return mmioRd32(rsc + offset); }, cmds, count);
    if (picked < 0) {
        native_infiniti_rpmh_unlock();
        IOLog("Infiniti RPMh: batch count=%u addr0=%#x TCS unavailable (%d)\n", count, cmds[0].addr, picked);
        return picked;
    }

    const uint32_t slot = static_cast<uint32_t>(picked);
    const uint32_t bit = 1U << slot;
    const uint32_t tcsOff = kRscTcsBase + slot * kRscTcsStride;
    const uint32_t mask = (1U << count) - 1U;
    const uint32_t effectiveWait = wait_mask & mask;

    uint32_t ctrl = mmioRd32(rsc + tcsOff + kTcsControl);
    ctrl &= ~kTcsCtrlTrigger;
    mmioWr32(rsc + tcsOff + kTcsControl, ctrl);
    (void)mmioRd32(rsc + tcsOff + kTcsControl);
    ctrl &= ~kTcsCtrlAmcMode;
    mmioWr32(rsc + tcsOff + kTcsControl, ctrl);
    (void)mmioRd32(rsc + tcsOff + kTcsControl);
    mmioWr32(rsc + tcsOff + kTcsWaitForCmpl, 0U);
    mmioWr32(rsc + tcsOff + kTcsCmdEnable, 0U);
    mmioWr32(rsc + kRscTcsBase + kRscIrqClear, bit);

    for (uint32_t c = 0U; c < count; ++c) {
        mmioWr32(rsc + tcsOff + tcsCmdMsgId(c), kTcsMsgIdWrResp);
        mmioWr32(rsc + tcsOff + tcsCmdAddr(c),  cmds[c].addr);
        mmioWr32(rsc + tcsOff + tcsCmdData(c),  cmds[c].data);
    }
    mmioWr32(rsc + tcsOff + kTcsWaitForCmpl, effectiveWait);
    mmioWr32(rsc + tcsOff + kTcsCmdEnable,   mask);

    ctrl |= kTcsCtrlAmcMode;
    mmioWr32(rsc + tcsOff + kTcsControl, ctrl);
    (void)mmioRd32(rsc + tcsOff + kTcsControl);
    mmioWr32(rsc + tcsOff + kTcsControl, ctrl | kTcsCtrlTrigger);

    const auto completion = waitForActiveTcs(
        [rsc](uint32_t offset) { return mmioRd32(rsc + offset); },
        [](unsigned stepUs) { IODelay(stepUs); }, slot);
    bool cmdOk = completion.done;
    uint32_t badSt = 0U;
    if (completion.done) {
        for (uint32_t c = 0U; c < count; ++c) {
            const uint32_t st = mmioRd32(rsc + tcsOff + tcsCmdStatus(c));
            if (!tcsCommandComplete(st)) {
                cmdOk = false;
                badSt = st;
            }
        }
    }
    if (completion.idle) {
        mmioWr32(rsc + kRscTcsBase + kRscIrqClear, bit);
        ctrl = mmioRd32(rsc + tcsOff + kTcsControl);
        mmioWr32(rsc + tcsOff + kTcsControl, ctrl & ~(kTcsCtrlTrigger | kTcsCtrlAmcMode));
        mmioWr32(rsc + tcsOff + kTcsWaitForCmpl, 0U);
        mmioWr32(rsc + tcsOff + kTcsCmdEnable,   0U);
    }

    native_infiniti_rpmh_unlock();

    if (!completion.done) {
        IOLog("Infiniti RPMh: TCS %u timed out count=%u addr0=%#x\n", slot, count, cmds[0].addr);
        return -ETIMEDOUT;
    }
    if (!cmdOk) {
        IOLog("Infiniti RPMh: TCS %u cmd status error count=%u addr0=%#x st=%#x\n",
              slot, count, cmds[0].addr, badSt);
        return -EIO;
    }
    return 0;
}

extern "C" int native_infiniti_rpmh_send_batch(const InfinitiRpmhCmd *cmds, uint32_t count)
{
    if (!cmds || count == 0U || count > kRscMaxCmds) return -EINVAL;
    return native_infiniti_rpmh_send_batch_wait(cmds, count, (1U << count) - 1U);
}

extern "C" int native_infiniti_rpmh_send_one(uint32_t addr, uint32_t data)
{
    if (addr == 0U) return -EINVAL;
    const InfinitiRpmhCmd cmd = {addr, data};
    return native_infiniti_rpmh_send_batch(&cmd, 1U);
}

extern "C" int native_infiniti_rpmh_vrm_set(const char *name, uint32_t mv, uint32_t mode, bool enable)
{
    if (!name || name[0] == '\0') return -EINVAL;
    const uint32_t addr = cmdDbLookupBySlave(name, kCmdDbTypeVrm);
    if (addr == 0U || addr > UINT32_MAX - kVrmRegMode) return -ENOENT;

    InfinitiRpmhCmd cmds[3]{};
    uint32_t count = 0U;
    if (enable) {
        if (mv > 0U)   cmds[count++] = {addr + kVrmRegVoltage, mv};
        if (mode > 0U) cmds[count++] = {addr + kVrmRegMode, mode};
        cmds[count++] = {addr + kVrmRegEnable, 1U};
    } else {
        cmds[count++] = {addr + kVrmRegEnable, 0U};
        if (mode > 0U) cmds[count++] = {addr + kVrmRegMode, mode};
        if (mv > 0U)   cmds[count++] = {addr + kVrmRegVoltage, mv};
    }
    return native_infiniti_rpmh_send_batch(cmds, count);
}

extern "C" int native_infiniti_rpmh_vrm_enable(const char *name, bool enable)
{
    if (!name || name[0] == '\0') return -EINVAL;
    const uint32_t addr = cmdDbLookupBySlave(name, kCmdDbTypeVrm);
    if (addr == 0U || addr > UINT32_MAX - kVrmRegEnable) return -ENOENT;
    return native_infiniti_rpmh_send_one(addr + kVrmRegEnable, enable ? 1U : 0U);
}

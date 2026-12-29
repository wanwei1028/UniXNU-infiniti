// SPDX-License-Identifier: BSD-2-Clause-Patent
// PLK110 SM8850 real CPU DVFS governor over PDP SCMI Protocol 0x13,
// Mini-CLPC 120 Hz Work Interval & TG steer bridge, fastGet LMh readback,
// Q8 EMA IOPM thermal notifications, and isolated MC4/SH5 DDR/LLCC BCM voting.
#include "InfinitiCpuDvfs.h"
#include "InfinitiBatteryGuards.h"
#include "InfinitiCpuLoadObserver.h"
#include "InfinitiMiniClpc.h"
#include "InfinitiRpmh.h"
#include "InfinitiTsensObserver.h"
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOLocks.h>
#include <IOKit/pwr_mgt/RootDomain.h>
#include <kern/clock.h>
#include <kern/thread_call.h>
#include <libkern/c++/OSDictionary.h>
#include <libkern/c++/OSNumber.h>
#include <libkern/c++/OSSymbol.h>
#include <pexpert/pexpert.h>
#include <string.h>
#include <sys/errno.h>
#include <sys/reboot.h>
#include <sys/sysctl.h>

extern struct sysctl_oid_list sysctl__kern_children;

extern "C" {
int g_infiniti_thermal_pressure = 0;

bool infiniti_cpu_recount_sample(unsigned int cpu, uint64_t *busy_mach, uint64_t *idle_mach);
uint32_t native_infiniti_read_retired_swaps(void) __attribute__((weak_import));
bool native_infiniti_display_is_sleeping(void) __attribute__((weak_import));
void native_infiniti_cpu_dvfs_start(void);
void native_infiniti_note_touch_activity(void);
void native_infiniti_note_gpu_submit(void);
void infiniti_dvfs_update_battery_temp_cC(int32_t temp_cC);
void infiniti_dvfs_update_bat12_sample_cC(int32_t temp_cC, uint64_t sampledUs);
void infiniti_dvfs_update_subboard_temp_cC(int32_t temp_cC, uint64_t sampledUs);
}

namespace {
using namespace infiniti_dvfs;

constexpr uint64_t kThermalPollIntervalUs = 100000ULL; // 100 ms

// SM8850 CMD-DB (read-only lookup at boot only, unmapped right after).
constexpr uint64_t kCmdDbPa = 0x81C60000ULL;
constexpr uint32_t kCmdDbSize = 0x00020000u;
constexpr uint32_t kCmdDbMagic = 0x0C0330DBu;
constexpr uint32_t kCmdDbHeaderBytes = 0x90u;
constexpr uint32_t kCmdDbSlaves = 8u;
constexpr uint32_t kCmdDbEntryBytes = 24u;
constexpr uint16_t kCmdDbTypeBcm = 5u;

volatile uint64_t gTouchActivity;
GpuSubmitBursts gGpuBursts;
volatile uint32_t gStarted;
volatile uint32_t gSleepingIdle;
volatile uint32_t gTouchFloorReady;
volatile uint32_t gTouchWakeQueued;
unsigned gIopmThermalLogs;
constexpr unsigned kMaxIopmThermalLogs = 64u;
constexpr uint64_t kTouchHintHoldMs = 150u;
constexpr uint64_t kThermalSysctlFallbackWaitUs = 15000000ULL;

uint64_t gBatSample;
infiniti_odm::SubboardGuard gSubboardSample;

uint64_t continuousMs()
{
    uint64_t ns = 0;
    absolutetime_to_nanoseconds(mach_continuous_time(), &ns);
    return ns / 1000000ULL;
}

uint64_t gTouchHoldMach;
uint32_t gC1ThermalState;
uint64_t gDvfsStartUs;

struct sysctl_oid gOidKernInfiniti;
struct sysctl_oid_list gKernInfinitiList;
struct sysctl_oid gOidThermalPressure;
uint32_t gThermalSysctlRegistered;
uint32_t gThermalNodeOwned;

struct sched_sm8850_hints *schedHintsPtr()
{
    const uintptr_t addr = reinterpret_cast<uintptr_t>(&sched_sm8850_hints);
    return addr ? reinterpret_cast<struct sched_sm8850_hints *>(addr) : nullptr;
}

int sysctlThermalPressure(struct sysctl_oid *, void *, int, struct sysctl_req *req)
{
    if (req->newptr) return EPERM;
    int val = __atomic_load_n(&g_infiniti_thermal_pressure, __ATOMIC_ACQUIRE);
    if (val < 0) val = 0;
    if (val > static_cast<int>(kThermalPressureHeavy)) val = static_cast<int>(kThermalPressureHeavy);
    return SYSCTL_OUT(req, &val, sizeof(val));
}

struct sysctl_oid_list *findInfinitiListIn(struct sysctl_oid_list *list)
{
    if (!list) return nullptr;
    struct sysctl_oid *p = nullptr;
    SLIST_FOREACH(p, list, oid_link) {
        if (p->oid_number == OID_MUTABLE_ANCHOR && p->oid_arg1) {
            if (auto *found = findInfinitiListIn(static_cast<struct sysctl_oid_list *>(p->oid_arg1))) {
                return found;
            }
            continue;
        }
        if (p->oid_name && strcmp(p->oid_name, "infiniti") == 0 &&
            (p->oid_kind & CTLTYPE) == CTLTYPE_NODE &&
            p->oid_handler == nullptr && p->oid_arg1 != nullptr) {
            return static_cast<struct sysctl_oid_list *>(p->oid_arg1);
        }
    }
    return nullptr;
}

void initManualOid(struct sysctl_oid *oid, struct sysctl_oid_list *parent, const char *name,
                   uint32_t kind, int (*handler)(struct sysctl_oid *, void *, int, struct sysctl_req *),
                   void *arg1, const char *fmt, const char *descr)
{
    memset(oid, 0, sizeof(*oid));
    oid->oid_parent = parent;
    oid->oid_number = OID_AUTO;
    oid->oid_kind = static_cast<int>(kind | CTLFLAG_LOCKED | CTLFLAG_OID2);
    oid->oid_arg1 = arg1;
    oid->oid_name = name;
    oid->oid_handler = handler;
    oid->oid_fmt = fmt;
    oid->oid_descr = descr;
    oid->oid_version = SYSCTL_OID_VERSION;
    sysctl_register_oid(oid);
}

void tryRegisterThermalSysctl(uint64_t nowUs)
{
    if (__atomic_load_n(&gThermalSysctlRegistered, __ATOMIC_ACQUIRE)) return;
    struct sysctl_oid_list *parent = findInfinitiListIn(&sysctl__kern_children);
    if (!parent) {
        const uint64_t startUs = __atomic_load_n(&gDvfsStartUs, __ATOMIC_ACQUIRE);
        if (startUs == 0ULL || nowUs < startUs || (nowUs - startUs) < kThermalSysctlFallbackWaitUs) {
            return;
        }
        gKernInfinitiList.slh_first = nullptr;
        initManualOid(&gOidKernInfiniti, &sysctl__kern_children, "infiniti",
                      CTLTYPE_NODE | CTLFLAG_RW, nullptr, &gKernInfinitiList, "N",
                      "PLK110 Infiniti subsystem controls");
        gThermalNodeOwned = 1u;
        parent = &gKernInfinitiList;
    }
    initManualOid(&gOidThermalPressure, parent, "thermal_pressure",
                  CTLTYPE_INT | CTLFLAG_RD, sysctlThermalPressure, nullptr, "I",
                  "PLK110 OSThermalPressureLevel (0, 10, 20, 30)");
    __atomic_store_n(&gThermalSysctlRegistered, 1u, __ATOMIC_RELEASE);
}

void publishSchedHints(infiniti_tsens::Peak c1, bool sleeping, bool bootEscort,
                       const Governor &gov)
{
    const uint32_t prevState = __atomic_load_n(&gC1ThermalState, __ATOMIC_ACQUIRE);
    const uint32_t nextState = gov.primePauseRequested() ? kC1ThermalParked :
        c1.guardSeverity(prevState, updateC1ThermalState(prevState, c1.present(), c1.deciC, sleeping));
    __atomic_store_n(&gC1ThermalState, nextState, __ATOMIC_RELEASE);
    if (auto *h = schedHintsPtr()) {
        if (c1.complete) __atomic_store_n(&h->c1_temp_decic, c1.deciC, __ATOMIC_RELEASE);
        __atomic_store_n(&h->display_sleeping, sleeping ? 1u : 0u, __ATOMIC_RELEASE);
        __atomic_store_n(&h->boot_escort, bootEscort ? 1u : 0u, __ATOMIC_RELEASE);
        // ABI offset 36 is the DVFS floor. Publish before the state, so a
        // concurrent scheduler evaluation cannot undo a partial hot scan.
        __atomic_store_n(&h->reserved, nextState, __ATOMIC_RELEASE);
        __atomic_store_n(&h->c1_thermal_state, nextState, __ATOMIC_RELEASE);
    }
}

bool isDisplaySleeping()
{
    return native_infiniti_display_is_sleeping && native_infiniti_display_is_sleeping();
}

uint64_t monotonicUs()
{
    uint64_t ns = 0;
    absolutetime_to_nanoseconds(mach_absolute_time(), &ns);
    return ns / 1000ULL;
}

IOMemoryMap *mapMmio(uint64_t physical, unsigned size, IOOptionBits extraOpts = 0)
{
    if (!size || (physical & 3ULL) || (size & 3u)) return nullptr;
    auto *mem = IODeviceMemory::withRange(physical, size);
    if (!mem) return nullptr;
    auto *map = mem->map(kIOMapAnywhere | kIOMapInhibitCache | extraOpts);
    mem->release();
    if (map && (!map->getVirtualAddress() || (map->getVirtualAddress() & 3u) ||
                map->getLength() < size)) {
        OSSafeReleaseNULL(map);
    }
    return map;
}

uint32_t __attribute__((noinline)) mmioRd32(uintptr_t addr)
{
    uint32_t v = 0u;
    __asm__ volatile("ldr %w0, [%1]" : "=r"(v) : "r"(addr) : "memory");
    __asm__ volatile("dsb ld" ::: "memory");
    return v;
}

uint8_t cmdDbByte(uintptr_t dbVa, uint32_t off)
{
    const uint32_t w = mmioRd32(dbVa + (off & ~3u));
    return static_cast<uint8_t>((w >> (8u * (off & 3u))) & 0xffu);
}

bool cmdDbLookupBcm(uintptr_t dbVa, const char *name, CpuBcmResource &out, bool allowZeroWidth = false)
{
    out = {};
    if (!dbVa || !name || name[0] == '\0') return false;
    if (mmioRd32(dbVa + 4u) != kCmdDbMagic) return false;

    uint32_t key[2] = {0u, 0u};
    for (unsigned i = 0u; i < 8u && name[i] != '\0'; ++i) {
        key[i / 4u] |= static_cast<uint32_t>(static_cast<uint8_t>(name[i])) << (8u * (i % 4u));
    }

    for (unsigned s = 0u; s < kCmdDbSlaves; ++s) {
        const uint32_t hdr = 8u + 16u * s;
        const uint32_t w0 = mmioRd32(dbVa + hdr);
        const uint32_t w1 = mmioRd32(dbVa + hdr + 4u);
        const uint16_t id = static_cast<uint16_t>(w0 & 0xffffu);
        if (id != kCmdDbTypeBcm) continue;
        const uint32_t start = kCmdDbHeaderBytes + (w0 >> 16);
        const uint32_t auxBase = kCmdDbHeaderBytes + (w1 & 0xffffu);
        const uint32_t count = w1 >> 16;
        if ((start & 3u) || start > kCmdDbSize ||
            count > (kCmdDbSize - start) / kCmdDbEntryBytes) {
            continue;
        }
        for (uint32_t i = 0u; i < count; ++i) {
            const uint32_t at = start + i * kCmdDbEntryBytes;
            if (mmioRd32(dbVa + at) != key[0] || mmioRd32(dbVa + at + 4u) != key[1]) continue;
            const uint32_t addr = mmioRd32(dbVa + at + 16u);
            const uint32_t desc = mmioRd32(dbVa + at + 20u);
            const uint32_t auxLen = desc & 0xffffu;
            const uint32_t auxOff = auxBase + (desc >> 16);
            if (((addr >> 16) & 0xFu) != kCmdDbTypeBcm || auxLen < 8u ||
                auxOff > kCmdDbSize || auxLen > kCmdDbSize - auxOff) {
                return false;
            }
            uint8_t aux[8]{};
            for (unsigned j = 0u; j < 8u; ++j) aux[j] = cmdDbByte(dbVa, auxOff + j);
            const uint32_t unit = static_cast<uint32_t>(aux[0]) |
                                  (static_cast<uint32_t>(aux[1]) << 8) |
                                  (static_cast<uint32_t>(aux[2]) << 16) |
                                  (static_cast<uint32_t>(aux[3]) << 24);
            const uint16_t width = static_cast<uint16_t>(aux[4]) |
                                   static_cast<uint16_t>(uint16_t(aux[5]) << 8);
            const uint8_t vcd = aux[6];
            if (!addr || !unit || (!allowZeroWidth && !width)) return false;
            out = {true, addr, unit, width, vcd};
            return true;
        }
    }
    return false;
}

struct PageSubMap {
    IOMemoryMap *map = nullptr;
    uintptr_t va = 0;

    bool attach(uint64_t physAddr, unsigned bytes)
    {
        if (map) return true;
        if (!bytes || physAddr > UINT64_MAX - bytes) return false;
        const uint64_t pageBase = physAddr & ~0xfffULL;
        const uint64_t pageOff = physAddr & 0xfffULL;
        const uint64_t mapSize = (pageOff + bytes + 0xfffULL) & ~0xfffULL;
        if (mapSize > 0x10000ULL) return false;
        map = mapMmio(pageBase, static_cast<unsigned>(mapSize));
        if (!map) return false;
        va = static_cast<uintptr_t>(map->getVirtualAddress()) + static_cast<uintptr_t>(pageOff);
        return true;
    }

    void release()
    {
        OSSafeReleaseNULL(map);
        va = 0;
    }
};

struct KernelScmiIo {
    uintptr_t txBase = 0;
    uintptr_t mboxBase = 0;

    uint32_t readShmem(unsigned offset) const
    {
        const uint32_t v = *reinterpret_cast<const volatile uint32_t *>(txBase + offset);
        __asm__ volatile("dsb ld" ::: "memory");
        return v;
    }
    void writeShmem(unsigned offset, uint32_t value) const
    {
        __asm__ volatile("dsb st" ::: "memory");
        *reinterpret_cast<volatile uint32_t *>(txBase + offset) = value;
    }
    void barrier() const
    {
        __asm__ volatile("dsb sy" ::: "memory");
    }
    void ringDoorbell(uint32_t value) const
    {
        __asm__ volatile("dsb sy" ::: "memory");
        *reinterpret_cast<volatile uint32_t *>(mboxBase + kPdpMboxTxCmd0) = value;
        __asm__ volatile("dsb sy" ::: "memory");
    }
    uint64_t nowUs() const { return monotonicUs(); }
    void delayUs(unsigned us) const { IODelay(us); }
};

struct KernelFastOps {
    PageSubMap chan[kDomains]{};
    PageSubMap db[kDomains]{};
    PageSubMap fastGet[kDomains]{};

    bool map(unsigned d, const FastChannelInfo &info)
    {
        if (d >= kDomains || !info.valid) return false;
        if (!chan[d].attach(info.chanAddr, info.chanSize)) return false;
        if (info.hasDoorbell) {
            const unsigned dbBytes = info.dbWidthBytes;
            if ((dbBytes != 1u && dbBytes != 2u && dbBytes != 4u && dbBytes != 8u) ||
                !db[d].attach(info.dbAddr, dbBytes)) {
                chan[d].release();
                return false;
            }
        }
        return true;
    }

    bool mapGet(unsigned d, const FastChannelInfo &info)
    {
        if (d >= kDomains || !info.valid) return false;
        return fastGet[d].attach(info.chanAddr, info.chanSize);
    }

    bool readLevel(unsigned d, uint32_t &keyOut) const
    {
        if (d >= kDomains || !fastGet[d].va) return false;
        const uint32_t v = *reinterpret_cast<const volatile uint32_t *>(fastGet[d].va);
        __asm__ volatile("dsb ld" ::: "memory");
        keyOut = v;
        return true;
    }

    bool writeLevel(unsigned d, const FastChannelInfo &info, uint32_t key) const
    {
        if (d >= kDomains || !info.valid || !chan[d].va) return false;
        *reinterpret_cast<volatile uint32_t *>(chan[d].va) = key;
        __asm__ volatile("dsb sy" ::: "memory");
        if (info.hasDoorbell) {
            if (!db[d].va) return false;
            const uintptr_t addr = db[d].va;
            return ringFastDoorbell(
                info,
                [addr](uint8_t w) -> uint64_t {
                    uint64_t v = 0;
                    switch (w) {
                    case 1u: v = *reinterpret_cast<const volatile uint8_t *>(addr); break;
                    case 2u: v = *reinterpret_cast<const volatile uint16_t *>(addr); break;
                    case 4u: v = *reinterpret_cast<const volatile uint32_t *>(addr); break;
                    case 8u: v = *reinterpret_cast<const volatile uint64_t *>(addr); break;
                    }
                    __asm__ volatile("dsb ld" ::: "memory");
                    return v;
                },
                [addr](uint8_t w, uint64_t v) {
                    switch (w) {
                    case 1u: *reinterpret_cast<volatile uint8_t *>(addr) = static_cast<uint8_t>(v); break;
                    case 2u: *reinterpret_cast<volatile uint16_t *>(addr) = static_cast<uint16_t>(v); break;
                    case 4u: *reinterpret_cast<volatile uint32_t *>(addr) = static_cast<uint32_t>(v); break;
                    case 8u: *reinterpret_cast<volatile uint64_t *>(addr) = v; break;
                    }
                    __asm__ volatile("dsb sy" ::: "memory");
                });
        }
        return true;
    }

    void releaseAll()
    {
        for (unsigned d = 0; d < kDomains; ++d) {
            chan[d].release();
            db[d].release();
            fastGet[d].release();
        }
    }
};

struct Driver {
    IOLock *rpcLock = nullptr;
    IOMemoryMap *shmemMap = nullptr;
    IOMemoryMap *mboxMap = nullptr;
    KernelScmiIo io{};
    KernelFastOps fastOps{};
    ScmiClient client{};
    ScmiLimitsChannel limitsChannel[kDomains]{};
    uintptr_t limitsVa[kDomains]{};
    Governor gov{};
    CpuUtilTracker util{};
    infiniti_tsens::Observer tsens{};
    IopmThermalTracker iopmThermal{};
    CpuBcmResource mc4Res{};
    CpuBcmResource sh5Res{};
    CpuBcmResource acvRes{};
    CpuBcmTracker bcmTracker{};
    CpuBandwidth cpuBw{};
    CpuStatusLogTracker statusLog{};
    FastLevelWindow levels[kDomains]{};
    thread_call_t govCall = nullptr;
    thread_call_t iopmThermalCall = nullptr;
    uint64_t lastThermalUs = 0;
    infiniti_tsens::Readings latestScan{};
    uint64_t latestScanMs = 0;
    uint64_t lastAlertMs = 0;
    unsigned thermalAlerts = 0;
    bool thermalAlertActive = false;
    int cpuDeciC[kDomains]{INT32_MIN, INT32_MIN};
    int lastGpuDeciC = INT32_MIN;
    infiniti_tsens::Peak c1Reading{};
    infiniti_odm::BatteryGuards guards{};
    infiniti_odm::Battery::Snapshot battery{};
    bool activeControl = false;
    bool iopmThermalEnabled = true;
    bool bcmEnabled = false;
    bool acvEnabled = false;
    bool miniClpcActive = false;

    void schedule(uint64_t delayUs, uint64_t seenTouch, uint64_t seenWakeBurstUs, uint32_t seenUrgentKicks)
    {
        if (!govCall || get_system_inshutdown()) return;
        const bool idleWait = delayUs >= kIdlePollUs;
        uint64_t deadline = 0;
        clock_interval_to_deadline(static_cast<uint32_t>(delayUs), 1000u, &deadline);
        if (!idleWait) {
            __atomic_store_n(&gSleepingIdle, 0u, __ATOMIC_RELEASE);
            thread_call_enter_delayed(govCall, deadline);
            if (!isDisplaySleeping() &&
                !__atomic_load_n(&gTouchFloorReady, __ATOMIC_ACQUIRE) &&
                __atomic_load_n(&gTouchActivity, __ATOMIC_SEQ_CST) != seenTouch) {
                __atomic_store_n(&gTouchWakeQueued, 1u, __ATOMIC_RELEASE);
                thread_call_enter(govCall);
            }
            return;
        }
        if (armGovernorIdleAfterDelay(gSleepingIdle,
                [&] { thread_call_enter_delayed(govCall, deadline); },
                [&] {
                    if (isDisplaySleeping()) return false;
                    const bool touchArrived =
                        __atomic_load_n(&gTouchActivity, __ATOMIC_SEQ_CST) != seenTouch;
                    const bool gpuBurst = gGpuBursts.latestWakeBurstUs() != seenWakeBurstUs;
                    const bool urgentKickArrived =
                        miniClpcActive && (infiniti_mini_clpc_urgent_kicks() != seenUrgentKicks);
                    return touchArrived || gpuBurst || urgentKickArrived;
                })) {
            thread_call_enter(govCall);
        }
    }

    bool dispatchSet(unsigned d, uint32_t key)
    {
        const auto &info = gov.domain(d).info;
        if (findOppByKey(info, key) < 0) return false;
        if (info.mode == TransportMode::FastChannel) {
            return fastOps.writeLevel(d, info.fastSet, key);
        }
        if (info.mode == TransportMode::ScmiMessage) {
            IOLockLock(rpcLock);
            int32_t st = 0;
            const auto rc = client.setLevel(io, d, key, st);
            IOLockUnlock(rpcLock);
            return rc == ScmiError::Ok;
        }
        return false;
    }

    void initCpuBcm()
    {
        unsigned enabled = 1u;
        PE_parse_boot_argn("infiniti.cpu-ddr-bcm", &enabled, sizeof(enabled));
        if (enabled == 0u) {
            bcmEnabled = false;
            acvEnabled = false;
            return;
        }
        IOMemoryMap *dbMap = mapMmio(kCmdDbPa, kCmdDbSize, kIOMapReadOnly);
        if (!dbMap) {
            IOLog("Infiniti CPU DVFS: MC4/SH5/ACV BCM disabled (CMD-DB map failed)\n");
            return;
        }
        const uintptr_t dbVa = static_cast<uintptr_t>(dbMap->getVirtualAddress());
        CpuBcmResource mc0{};
        CpuBcmResource sh0{};
        (void)cmdDbLookupBcm(dbVa, "MC0", mc0);
        (void)cmdDbLookupBcm(dbVa, "SH0", sh0);
        (void)cmdDbLookupBcm(dbVa, "MC4", mc4Res);
        (void)cmdDbLookupBcm(dbVa, "SH5", sh5Res);
        (void)cmdDbLookupBcm(dbVa, "ACV", acvRes, true);
        dbMap->release();

        bcmEnabled = isolateCpuBcm(mc0, sh0, mc4Res, sh5Res, acvRes);
        acvEnabled = acvRes.located();
        if (bcmEnabled || acvEnabled) {
            IOLog("Infiniti CPU DVFS: isolated BCM MC4=(%u,%#x,u=%u,w=%u,v=%u) SH5=(%u,%#x,u=%u,w=%u,v=%u) "
                  "ACV=(%u,%#x,u=%u,w=%u,v=%u)\n",
                  unsigned(mc4Res.valid), mc4Res.addr, mc4Res.unit, unsigned(mc4Res.width), unsigned(mc4Res.vcd),
                  unsigned(sh5Res.valid), sh5Res.addr, sh5Res.unit, unsigned(sh5Res.width), unsigned(sh5Res.vcd),
                  unsigned(acvRes.valid), acvRes.addr, acvRes.unit, unsigned(acvRes.width), unsigned(acvRes.vcd));
        } else {
            IOLog("Infiniti CPU DVFS: MC4/SH5/ACV BCM absent in CMD-DB, gracefully disabled\n");
        }
    }

    void updateCpuBandwidth(uint64_t nowUs, bool sleeping, bool allIdle, bool activeLoad,
                            bool renderActive, bool touchActive)
    {
        if (!bcmEnabled) return;
        const unsigned sm0 = gov.smoothedBusyPermille(0);
        const unsigned sm1 = gov.smoothedBusyPermille(1);
        const unsigned peakSmoothed = sm0 > sm1 ? sm0 : sm1;
        unsigned targetTier = bcmTracker.currentTier();
        const bool changed = bcmTracker.evaluate(
            nowUs, sleeping, allIdle,
            gov.effectiveFreqPct(0), gov.effectiveFreqPct(1),
            activeLoad, targetTier, renderActive, peakSmoothed, touchActive);
        const bool active = !sleeping && (!allIdle || renderActive || activeLoad);
        const auto plan = cpuBw.plan(
            nowUs, mc4Res, sh5Res, acvRes,
            changed, targetTier, active,
            gov.effectiveFreqKHz(0), gov.effectiveFreqKHz(1));
        if (plan.batch.count == 0u) return;
        InfinitiRpmhCmd cmds[3]{};
        for (unsigned i = 0u; i < plan.batch.count; ++i) {
            cmds[i] = {plan.batch.cmds[i].addr, plan.batch.cmds[i].data};
        }
        const int rc = native_infiniti_rpmh_send_batch_wait(cmds, plan.batch.count, plan.batch.waitMask);
        cpuBw.finish(nowUs, plan, rc);
        if (rc == 0) {
            if (plan.pair) bcmTracker.recordCommitted(plan.tier);
        } else if (cpuBw.failures == 1u || cpuBw.failures == 8u) {
            IOLog("Infiniti CPU DVFS: MC4/SH5/ACV RPMh batch failed (rc=%d, failures=%u, tier=%u)\n",
                  rc, cpuBw.failures, plan.tier);
        }
    }

    void reportTsens(uint64_t nowMs) const
    {
        // All fields refer to the original read. Never reread a status
        // register to explain a previously captured peak.
        const auto age = nowMs >= latestScanMs ? nowMs - latestScanMs : UINT64_MAX;
        for (unsigned i = 0; i < infiniti_tsens::bankCount(latestScan.binding); ++i) {
            const auto &e = latestScan.evidence[i];
            const auto peak = latestScan.group[i];
            IOLog("Infiniti thermal: group=%u peak_dC=%d complete=%u mask=%#x "
                  "channel=%d raw=%#x age_ms=%llu\n", i, peak.deciC, unsigned(peak.complete),
                  e.validMask, e.channel, e.raw, static_cast<unsigned long long>(age));
        }
    }

    void discoverFirmwareLimits(const DiscoveryResult &disc)
    {
        for (unsigned d = 0; d < kDomains; ++d)
            client.discoverLimitsChannel(io, disc, d, limitsChannel[d]);
        for (unsigned d = 0; d < kDomains; ++d) {
            const auto &channel = limitsChannel[d];
            limitsVa[d] = channel.bind(d, disc.domains, fastOps.fastGet[d].va, limitsChannel);
            IOLog("Infiniti CPU DVFS: LIMITS_GET d%u fast=%u addr=%#llx interval_us=%u\n",
                  d, unsigned(limitsVa[d] != 0), static_cast<unsigned long long>(channel.physical),
                  channel.rateUs);
        }
    }

    void sampleThermal(uint64_t nowUs)
    {
        for (unsigned d = 0; d < kDomains; ++d) {
            const auto addr = limitsVa[d];
            if (addr) gov.observeFirmwareLimits(d, nowUs, limitsChannel[d].rateUs,
                [addr](unsigned off) { return mmioRd32(addr + off); });
        }
        gov.refreshOdmPolicy(); // every decision, independent of TSENS polling
        // Each governor tick uses one coherent sample for OPP, pressure,
        // scheduler and logs. The 100 ms divisor applies to TSENS only.
        const auto word = __atomic_load_n(&gBatSample, __ATOMIC_ACQUIRE);
        const auto subboard = gSubboardSample.load();
        battery = guards.update(word, subboard, continuousMs());
        gov.updateBatteryThermal(battery.guardCentiC != INT32_MIN, battery.guardCentiC, battery.fresh);
        if (lastThermalUs && nowUs >= lastThermalUs &&
            nowUs - lastThermalUs < kThermalPollIntervalUs) return;
        lastThermalUs = nowUs;

        tryRegisterThermalSysctl(nowUs);

        latestScanMs = continuousMs();
        latestScan = tsens.sampleAll();
        const auto &scan = latestScan;
        const auto gpu = scan.group[infiniti_tsens::gpuBank];
        // A partial maximum is a lower bound. Keep it for protection and
        // diagnostics, but do not publish the previous full scan as current.
        lastGpuDeciC = gpu.complete ? gpu.deciC : INT32_MIN;
        for (unsigned d = 0; d < kDomains; ++d)
            cpuDeciC[d] = scan.group[d].complete ? scan.group[d].deciC : INT32_MIN;
        const auto peak = scan.die();
        const bool alert = !peak.complete || peak.deciC >= kThermalTier1Enter;
        if (alert && !thermalAlertActive && thermalAlerts < 32 &&
            (!thermalAlerts || latestScanMs - lastAlertMs >= 1000)) {
            ++thermalAlerts;
            lastAlertMs = latestScanMs;
            reportTsens(continuousMs());
        }
        thermalAlertActive = alert;
        gov.updateDieThermal(nowUs, scan);
        c1Reading = scan.group[1];
        const auto die = scan.die();
        const auto ioAct = iopmThermal.evaluate(nowUs, die.present(), die.deciC, die.complete);
        const int emaDie = iopmThermal.filteredDeciC();
        const bool emaDieValid = (emaDie != INT32_MIN);
        const uint32_t prevPressure = static_cast<uint32_t>(
            __atomic_load_n(&g_infiniti_thermal_pressure, __ATOMIC_ACQUIRE));
        const auto held = battery.guardCentiC;
        const uint32_t nextPressure = die.guardSeverity(prevPressure, stepThermalPressureLevel(
            prevPressure, emaDieValid, emaDie, held != INT32_MIN, held));
        const bool pressureChanged = (nextPressure != prevPressure);
        if (pressureChanged) {
            __atomic_store_n(&g_infiniti_thermal_pressure, static_cast<int>(nextPressure), __ATOMIC_RELEASE);
        }

        if (iopmThermalEnabled && iopmThermalCall &&
            (ioAct.shouldDispatch || pressureChanged) &&
            IOService::getPMRootDomain() != nullptr) {
            iopmThermal.queueNotification(nowUs, ioAct, nextPressure, pressureChanged);
            thread_call_enter(iopmThermalCall);
        }
    }

    void tick()
    {
        if (!gov.ready() || get_system_inshutdown()) return;
        __atomic_store_n(&gSleepingIdle, 0u, __ATOMIC_RELEASE);
        __atomic_store_n(&gTouchWakeQueued, 0u, __ATOMIC_RELEASE);

        const uint64_t nowUs = monotonicUs();

        // 1. Apply deferred Mini-CLPC Edge TG steering safely in govCall normal thread context.
        if (miniClpcActive) {
            (void)infiniti_mini_clpc_apply_pending_tg_steer();
        }

        // 2. Zero-overhead 8 ms fastGet LMh effective-frequency readback.
        for (unsigned d = 0; d < kDomains; ++d) {
            uint32_t hwKey = 0u;
            const bool accepted = fastOps.readLevel(d, hwKey) && gov.observeHardwareLevel(d, hwKey, nowUs);
            const auto &state = gov.domain(d);
            levels[d].observe(accepted, state.info, state.hwIdx);
        }

        // 3. Per-CPU recount load sampling.
        CpuSample samples[kCpus]{};
        for (unsigned c = 0; c < kCpus; ++c) {
            uint64_t busy = 0, idle = 0;
            if (infiniti_cpu_recount_sample(c, &busy, &idle)) {
                samples[c] = {busy, idle, true};
            }
        }
        const auto load = util.update(samples);
        sampleThermal(nowUs);

        // 4. Snapshot wait-free Mini-CLPC Work Interval telemetry.
        InfinitiMiniClpcSnapshot clpcSnap{};
        WorkIntervalSnapshot wiSnap{};
        if (miniClpcActive) {
            infiniti_mini_clpc_snapshot(&clpcSnap);
            wiSnap.valid = clpcSnap.active;
            wiSnap.caRenderLastUs = clpcSnap.ch[INFINITI_WI_CH_CA_RENDER].last_notify_us;
            wiSnap.caRenderPeakPermille = clpcSnap.ch[INFINITI_WI_CH_CA_RENDER].peak_util_permille
                ? clpcSnap.ch[INFINITI_WI_CH_CA_RENDER].peak_util_permille
                : clpcSnap.ch[INFINITI_WI_CH_CA_RENDER].last_util_permille;
            wiSnap.caRenderMissDelta = clpcSnap.ch[INFINITI_WI_CH_CA_RENDER].miss_delta;
            wiSnap.caRenderNotifyDelta = clpcSnap.ch[INFINITI_WI_CH_CA_RENDER].notify_delta;

            wiSnap.caClientLastUs = clpcSnap.ch[INFINITI_WI_CH_CA_CLIENT].last_notify_us;
            wiSnap.caClientPeakPermille = clpcSnap.ch[INFINITI_WI_CH_CA_CLIENT].peak_util_permille
                ? clpcSnap.ch[INFINITI_WI_CH_CA_CLIENT].peak_util_permille
                : clpcSnap.ch[INFINITI_WI_CH_CA_CLIENT].last_util_permille;
            wiSnap.caClientMissDelta = clpcSnap.ch[INFINITI_WI_CH_CA_CLIENT].miss_delta;
            wiSnap.caClientNotifyDelta = clpcSnap.ch[INFINITI_WI_CH_CA_CLIENT].notify_delta;

            wiSnap.audioLastUs = clpcSnap.ch[INFINITI_WI_CH_COREAUDIO].last_notify_us;
            wiSnap.audioPeakPermille = clpcSnap.ch[INFINITI_WI_CH_COREAUDIO].peak_util_permille
                ? clpcSnap.ch[INFINITI_WI_CH_COREAUDIO].peak_util_permille
                : clpcSnap.ch[INFINITI_WI_CH_COREAUDIO].last_util_permille;
            wiSnap.audioMissDelta = clpcSnap.ch[INFINITI_WI_CH_COREAUDIO].miss_delta;
            wiSnap.audioNotifyDelta = clpcSnap.ch[INFINITI_WI_CH_COREAUDIO].notify_delta;

            wiSnap.rtRunnableLatUs = clpcSnap.max_runnable_lat_us[3];
            wiSnap.normalRunnableLatUs = clpcSnap.max_runnable_lat_us[2];
        }

        // Read the wake token first so an urgent event cannot be seen without its frame token.
        const uint64_t wakeBurstUs = gGpuBursts.latestWakeBurstUs();
        const uint64_t frameBurstUs = gGpuBursts.latestFrameBurstUs();
        const uint64_t stepNowUs = monotonicUs();
        const bool sleeping = isDisplaySleeping();
        const uint64_t touchCnt = __atomic_load_n(&gTouchActivity, __ATOMIC_ACQUIRE);
        const uint32_t retiredSwaps = native_infiniti_read_retired_swaps
            ? native_infiniti_read_retired_swaps()
            : kBootEscortMaxSwaps;
        const auto act = gov.step(stepNowUs, load.peakPermille, touchCnt, frameBurstUs,
                                  retiredSwaps, sleeping, load.meanPermille,
                                  miniClpcActive ? &wiSnap : nullptr);
        publishSchedHints(c1Reading, sleeping, act.bootEscortActive, gov);

        for (unsigned d = 0; d < kDomains; ++d) {
            if (!act.setRequested[d]) continue;
            const auto prevMode = gov.domain(d).info.mode;
            const bool ok = dispatchSet(d, act.targetKey[d]);
            gov.recordSetResult(d, act.targetIdx[d], monotonicUs(), ok);
            if (!ok && prevMode != TransportMode::ObserverOnly &&
                gov.domain(d).info.mode == TransportMode::ObserverOnly) {
                IOLog("Infiniti CPU DVFS: domain %u downgraded to observer-only after %u errors\n",
                      d, gov.domain(d).totalErrors);
            }
        }
        __atomic_store_n(&gTouchFloorReady, gov.touchFloorMet(stepNowUs, sleeping) ? 1u : 0u, __ATOMIC_RELEASE);

        const bool activeLoad = (load.peakPermille[0] >= kIdleBusyPermille) ||
                                (load.peakPermille[1] >= kIdleBusyPermille) ||
                                act.touchBoostActive || act.frameBoostActive ||
                                act.wiBoostActive || act.latBoostActive || act.bootEscortActive;
        updateCpuBandwidth(stepNowUs, sleeping, act.allIdle, activeLoad, act.renderActive,
                           act.touchBoostActive);

        const unsigned capPct[kDomains]{gov.ceilingPct(0, stepNowUs), gov.ceilingPct(1, stepNowUs)};
        const uint64_t wiNotifies = wiSnap.valid ? static_cast<uint64_t>(wiSnap.caRenderNotifyDelta) +
            wiSnap.caClientNotifyDelta + wiSnap.audioNotifyDelta : 0ULL;
        const bool wiMiss = wiSnap.valid &&
            (wiSnap.caRenderMissDelta || wiSnap.caClientMissDelta || wiSnap.audioMissDelta);
        const auto status = statusLog.observe(nowUs, sleeping, act.touchBoostActive,
                                              wiNotifies, wiMiss, capPct, load.peakPermille, load.validMask);
        if (status) {
            reportTsens(continuousMs());
            const auto &d0 = gov.domain(0);
            const auto &d1 = gov.domain(1);
            const uint32_t mhz0 = d0.info.count ? d0.info.opps[d0.curIdx].freqKHz / 1000u : 0u;
            const uint32_t mhz1 = d1.info.count ? d1.info.opps[d1.curIdx].freqKHz / 1000u : 0u;
            // A missing or unsettled reading is 0 with hwvalid=0. Avoid
            // echoing our new LEVEL_SET or a stale key into the feedback column.
            const uint32_t hw0 = levels[0].currentKHz / 1000u;
            const uint32_t hw1 = levels[1].currentKHz / 1000u;
            char live[96]{};
            if (!status.startup) {
                snprintf(live, sizeof(live), " live=(touch=%u,capchg=0x%x,wi=%u) tcap_min=%u/%u%% busy_src=tick",
                         unsigned(status.touch), status.changedCaps, unsigned(status.wi),
                         status.minCapPct[0], status.minCapPct[1]);
            }
            IOLog("Infiniti CPU DVFS: c0=%u/%uMHz(chg=%u,busy=%u%%,lmh=%u) "
                  "c1=%u/%uMHz(chg=%u,busy=%u%%,lmh=%u) T=%d/%d/%d tcap=%u/%u%% slp=%u%s hwvalid=%u/%u\n",
                  mhz0, hw0, d0.changes, status.busyPct[0], d0.lmhClampEvents,
                  mhz1, hw1, d1.changes, status.busyPct[1], d1.lmhClampEvents,
                  cpuDeciC[0] == INT32_MIN ? -1 : cpuDeciC[0],
                  cpuDeciC[1] == INT32_MIN ? -1 : cpuDeciC[1],
                  lastGpuDeciC == INT32_MIN ? -1 : lastGpuDeciC,
                  capPct[0], capPct[1], unsigned(sleeping), live,
                  unsigned(levels[0].currentKHz != 0u), unsigned(levels[1].currentKHz != 0u));
            IOLog("Infiniti CPU DVFS: pre-vote LEVEL_GET kHz c0=%u..%u samples=%u/%u c1=%u..%u samples=%u/%u "
                  "busy_pm=%u/%u valid_ticks=%u/%u polls=%u c1_state=%u bat_cC=%d\n",
                  levels[0].minKHz, levels[0].maxKHz, levels[0].samples, levels[0].polls,
                  levels[1].minKHz, levels[1].maxKHz, levels[1].samples, levels[1].polls,
                  status.busyPm[0], status.busyPm[1], status.busySamples[0], status.busySamples[1],
                  status.busyPolls, __atomic_load_n(&gC1ThermalState, __ATOMIC_ACQUIRE),
                  gov.thermal().lastBatCentiC());
            const auto &tc = gov.thermal();
            IOLog("Infiniti thermal: gear=%d gear_state=%u cap_kHz=%u/%u die_tier=%u/%u "
                  "guard_fresh=%u guard_cC=%d bat12_cC=%d ntc_cC=%d fresh=%u/%u "
                  "c1_peak_dC=%d complete=%u sustained=%u pause_req=%u sleep=%u "
                  "floor_conflict=%u/%u\n",
                  gov.odmPolicy().selectedGear(), unsigned(gov.odmPolicy().state()),
                  d0.info.count ? d0.info.opps[gov.thermalIndex(0, stepNowUs)].freqKHz : 0u,
                  d1.info.count ? d1.info.opps[gov.thermalIndex(1, stepNowUs)].freqKHz : 0u,
                  tc.tier(0), tc.tier(1), unsigned(battery.fresh), battery.guardCentiC,
                  guards.bat.guardCentiC, guards.ntc.guardCentiC,
                  unsigned(guards.bat.fresh), unsigned(guards.ntc.fresh),
                  c1Reading.deciC, unsigned(c1Reading.complete), unsigned(tc.sustainedHotDieDecayed()),
                  unsigned(gov.primePauseRequested()), unsigned(sleeping),
                  unsigned(gov.thermalIndex(0, stepNowUs) < d0.info.fwMinIdx),
                  unsigned(gov.thermalIndex(1, stepNowUs) < d1.info.fwMinIdx));
            for (unsigned d = 0; d < kDomains; ++d) {
                if (!limitsVa[d]) continue;
                const auto &f = gov.firmwareLimit(d);
                const auto &di = gov.domain(d).info;
                const unsigned idx = f.bound(di.count);
                const uint32_t khz = idx < di.count ? di.opps[idx].freqKHz : 0;
                IOLog("Infiniti CPU DVFS: LIMITS_GET d%u max_kHz=%u valid=%u accepted=%u rejected=%u\n",
                      d, khz, unsigned(f.valid()), f.accepted(), f.rejected());
            }
            for (auto &level : levels) level = {};
            IOLog("Infiniti CPU DVFS-wi: boost=%u/%u wi=(r=%llu/%llu,c=%llu/%llu,a=%llu/%llu,b=%u,m=%u) "
                  "tg=%u/%u/%u(wi=%u,drp=%u,en=%u) lat=%u/%u cb=(%u/%u,%u/%u,a=%u/%u) k=%u bcm=(t%u,c=%u) acv=(%u,c=%u) poll=%ums\n",
                  gov.touchBoostEvents(), gov.frameBoostEvents(),
                  static_cast<unsigned long long>(clpcSnap.ch[INFINITI_WI_CH_CA_RENDER].total_notifies),
                  static_cast<unsigned long long>(clpcSnap.ch[INFINITI_WI_CH_CA_RENDER].total_misses),
                  static_cast<unsigned long long>(clpcSnap.ch[INFINITI_WI_CH_CA_CLIENT].total_notifies),
                  static_cast<unsigned long long>(clpcSnap.ch[INFINITI_WI_CH_CA_CLIENT].total_misses),
                  static_cast<unsigned long long>(clpcSnap.ch[INFINITI_WI_CH_COREAUDIO].total_notifies),
                  static_cast<unsigned long long>(clpcSnap.ch[INFINITI_WI_CH_COREAUDIO].total_misses),
                  gov.wiBoostEvents(), gov.wiMissEvents(),
                  clpcSnap.tg_steer_promoted_p, clpcSnap.tg_steer_pinned_e, clpcSnap.tg_steer_released,
                  clpcSnap.tg_wi_promoted, clpcSnap.tg_queue_drops, unsigned(clpcSnap.tg_steer_enabled),
                  gov.rtLatBoostEvents(), gov.normalLatBoostEvents(),
                  gov.computeBurst().activations(0), gov.computeBurst().sustainedBridges(0),
                  gov.computeBurst().activations(1), gov.computeBurst().sustainedBridges(1),
                  unsigned(gov.computeBurst().active(0)), unsigned(gov.computeBurst().active(1)),
                  clpcSnap.urgent_kicks,
                  bcmTracker.currentTier(), cpuBw.batches,
                  unsigned(cpuBw.acvActive), cpuBw.acvCommits,
                  static_cast<unsigned>(act.nextDelayUs / 1000ULL));
        }

        schedule(act.nextDelayUs, touchCnt, wakeBurstUs, clpcSnap.urgent_kicks);
    }
};

Driver gDriver{};

void govCallback(thread_call_param_t, thread_call_param_t)
{
    gDriver.tick();
}

void miniClpcUrgentKick(void)
{
    if (isDisplaySleeping() || get_system_inshutdown()) return;
    if (__atomic_exchange_n(&gSleepingIdle, 0u, __ATOMIC_SEQ_CST) && gDriver.govCall) {
        thread_call_enter(gDriver.govCall);
    }
}

void iopmThermalCallback(thread_call_param_t, thread_call_param_t)
{
    if (get_system_inshutdown()) return;
    const auto notice = gDriver.iopmThermal.takeNotification();
    if (!notice.shouldDispatch) return;
    const uint32_t warnLevel = notice.warnLevel;
    const uint32_t speedLimit = notice.cpuSpeedPct;
    const bool warnChanged = notice.warnChanged;
    const bool speedChanged = notice.speedChanged;
    // Hard safety guard: never emit kIOPMThermalLevelWarning (100) or kIOPMThermalLevelTrap (110).
    if (warnLevel != kIOPMThermalLevelNormal &&
        warnLevel != kIOPMThermalLevelDanger &&
        warnLevel != kIOPMThermalLevelCritical) {
        return;
    }
    IOPMrootDomain *rd = IOService::getPMRootDomain();
    if (!rd) return;

    if (warnChanged) {
        if (const OSSymbol *warnSym = OSSymbol::withCString(kIOPMThermalLevelWarningKey)) {
            (void)rd->systemPowerEventOccurred(warnSym, warnLevel);
            warnSym->release();
        }
    }
    if (speedChanged) {
        if (const OSSymbol *limitsSym = OSSymbol::withCString(kIOPMCPUPowerLimitsKey)) {
            if (OSDictionary *dict = OSDictionary::withCapacity(3)) {
                auto putU32 = [dict](const char *key, uint32_t val) {
                    if (OSNumber *num = OSNumber::withNumber(val, 32)) {
                        dict->setObject(key, num);
                        num->release();
                    }
                };
                putU32(kIOPMCPUPowerLimitProcessorSpeedKey, speedLimit);
                putU32(kIOPMCPUPowerLimitProcessorCountKey, kCpus);
                putU32(kIOPMCPUPowerLimitSchedulerTimeKey, 100u);
                (void)rd->systemPowerEventOccurred(limitsSym, dict);
                dict->release();
            }
            limitsSym->release();
        }
    }
    if ((warnChanged || speedChanged) && gIopmThermalLogs < kMaxIopmThermalLogs) {
        ++gIopmThermalLogs;
        IOLog("Infiniti CPU DVFS: IOPM thermal notify warn=%u(chg=%u) speed=%u%%(chg=%u)\n",
              warnLevel, unsigned(warnChanged), speedLimit, unsigned(speedChanged));
    }
}

bool bootFlagIsOne(const char *name)
{
    unsigned v = 0;
    return PE_parse_boot_argn(name, &v, sizeof(v)) && v == 1u;
}
} // namespace

namespace infiniti_odm {
static SharedGear gGear{};

bool publishGlobalGear(int selected, uint64_t observedMs, uint32_t maxAgeMs, uint64_t boostUntilMs)
{
    return gGear.publish(selected, observedMs, continuousMs(), maxAgeMs, boostUntilMs);
}

bool publishResolvedGear(int selected, int cpuLevel, int gpuLevel, uint64_t observedMs,
                         uint32_t maxAgeMs, uint64_t boostUntilMs)
{
    return gGear.publishResolved(selected, cpuLevel, gpuLevel, observedMs, continuousMs(),
                                 maxAgeMs, boostUntilMs);
}

void invalidateGlobalGear() { gGear.invalidate(); }

void GlobalPolicy::refresh()
{
    const auto sample = gGear.load();
    observe(sample, continuousMs());
}
} // namespace infiniti_odm

extern "C" void infiniti_dvfs_update_bat12_sample_cC(int32_t temp_cC, uint64_t sampledUs)
{
    const uint64_t now = continuousMs(), at = sampledUs / 1000;
    const auto prior = __atomic_load_n(&gBatSample, __ATOMIC_ACQUIRE);
    const auto sample = infiniti_odm::Battery::encode(temp_cC, at);
    if (!sampledUs || !sample || at > now || now - at > infiniti_odm::Battery::maxAgeMs ||
        ((prior & 0x7fff) && at <= (prior >> 16))) {
        __atomic_fetch_or(&gBatSample, infiniti_odm::Battery::lostLink, __ATOMIC_ACQ_REL);
        return;
    }
    __atomic_store_n(&gBatSample, sample, __ATOMIC_RELEASE);
    // Only BATTMGR publishes the raw temperature. A previous governor
    // tick must not overwrite a newer reply while publishing its floor.
    if (auto *h = schedHintsPtr()) {
        __atomic_store_n(&h->bat_temp_centic, temp_cC, __ATOMIC_RELEASE);
    }
}

extern "C" void infiniti_dvfs_update_battery_temp_cC(int32_t temp_cC)
{
    infiniti_dvfs_update_bat12_sample_cC(temp_cC, continuousMs() * 1000);
}

extern "C" void infiniti_dvfs_update_subboard_temp_cC(int32_t temp_cC, uint64_t sampledUs)
{
    gSubboardSample.publish(temp_cC, sampledUs, continuousMs());
}

extern "C" void native_infiniti_note_touch_activity(void)
{
    if (isDisplaySleeping() || get_system_inshutdown()) return;
    if (auto *h = schedHintsPtr()) {
        uint64_t holdMach = __atomic_load_n(&gTouchHoldMach, __ATOMIC_RELAXED);
        if (holdMach == 0ULL) {
            clock_interval_to_absolutetime_interval(kTouchHintHoldMs, 1000000u, &holdMach);
            if (holdMach != 0ULL) {
                __atomic_store_n(&gTouchHoldMach, holdMach, __ATOMIC_RELAXED);
            }
        }
        const uint64_t nowMach = mach_absolute_time();
        const uint64_t untilMach = (nowMach <= UINT64_MAX - holdMach) ? (nowMach + holdMach) : UINT64_MAX;
        __atomic_store_n(&h->touch_until_mach, untilMach, __ATOMIC_RELEASE);
    }
    __atomic_fetch_add(&gTouchActivity, 1ULL, __ATOMIC_SEQ_CST);
    const bool wasIdle = claimGovernorIdle(gSleepingIdle);
    const bool needImmediateBoost = !__atomic_load_n(&gTouchFloorReady, __ATOMIC_ACQUIRE);
    if ((wasIdle || needImmediateBoost) && gDriver.govCall && markGovernorTouchWake(gTouchWakeQueued, wasIdle)) {
        thread_call_enter(gDriver.govCall);
    }
}

extern "C" void native_infiniti_note_gpu_submit(void)
{
    if (isDisplaySleeping()) return;
    if (gGpuBursts.noteSubmit(monotonicUs()) && claimGovernorIdle(gSleepingIdle) && gDriver.govCall) {
        thread_call_enter(gDriver.govCall);
    }
}

extern "C" void native_infiniti_cpu_dvfs_start(void)
{
    uint32_t expected = 0;
    if (!__atomic_compare_exchange_n(&gStarted, &expected, 1u, false,
                                     __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
        return;

    if (bootFlagIsOne("infiniti.bsd-check") || bootFlagIsOne("infiniti.smp-check")) return;

    unsigned mode = 2u; // 0=off, 1=observer-only, 2=dynamic DVFS
    PE_parse_boot_argn("infiniti.cpu-dvfs", &mode, sizeof(mode));
    if (mode == 0u) return;

    if (!infiniti_cpu::hasPlk110Topology()) {
        IOLog("Infiniti CPU DVFS: skipped (non-PLK110 topology)\n");
        return;
    }

    gDriver.rpcLock = IOLockAlloc();
    gDriver.shmemMap = mapMmio(kPdpShmemPa, kPdpShmemBytes);
    gDriver.mboxMap = mapMmio(kPdp0MboxPa, kPdpMboxBytes);
    if (!gDriver.rpcLock || !gDriver.shmemMap || !gDriver.mboxMap ||
        !infiniti_pdp::mapped(gDriver.shmemMap->getPhysicalAddress(),
                              gDriver.shmemMap->getLength(),
                              gDriver.shmemMap->getVirtualAddress())) {
        IOLog("Infiniti CPU DVFS: observer-only (MMIO map failed)\n");
        OSSafeReleaseNULL(gDriver.shmemMap);
        OSSafeReleaseNULL(gDriver.mboxMap);
        if (gDriver.rpcLock) { IOLockFree(gDriver.rpcLock); gDriver.rpcLock = nullptr; }
        return;
    }

    gDriver.io.txBase = static_cast<uintptr_t>(gDriver.shmemMap->getVirtualAddress()) + kPdpShmemTxOff;
    gDriver.io.mboxBase = static_cast<uintptr_t>(gDriver.mboxMap->getVirtualAddress());

    const infiniti_pdp::Sample pre{
        *reinterpret_cast<const volatile uint32_t *>(gDriver.shmemMap->getVirtualAddress() + infiniti_pdp::rx + infiniti_pdp::status),
        gDriver.io.readShmem(kShmemStatusOff),
        *reinterpret_cast<const volatile uint32_t *>(gDriver.shmemMap->getVirtualAddress() + infiniti_pdp::rx + infiniti_pdp::flags),
        gDriver.io.readShmem(kShmemFlagsOff),
    };
    if (!infiniti_pdp::txFree(pre)) {
        IOLog("Infiniti CPU DVFS: observer-only (TX slot unavailable tx_st=%#x tx_flags=%#x rx_st=%#x rx_flags=%#x)\n",
              pre.txStatus, pre.txFlags, pre.rxStatus, pre.rxFlags);
        OSSafeReleaseNULL(gDriver.shmemMap);
        OSSafeReleaseNULL(gDriver.mboxMap);
        IOLockFree(gDriver.rpcLock);
        gDriver.rpcLock = nullptr;
        return;
    }

    IOLockLock(gDriver.rpcLock);
    auto disc = gDriver.client.discover(gDriver.io);
    if (disc.ok) {
        const bool allowControl = (mode >= 2u);
        for (unsigned d = 0; d < kDomains; ++d) {
            const auto &dom = disc.domains[d];
            IOLog("Infiniti CPU DVFS: before probe d%u idx=%u limits_valid=%u lim=%u..%u "
                  "level_writable=%u limits_writable=%u control=%u\n",
                  d, dom.initialIdx, unsigned(dom.haveLimits), dom.fwMinIdx, dom.fwMaxIdx,
                  unsigned(dom.canSetLevel), unsigned(dom.canSetLimits), unsigned(allowControl));
            gDriver.client.probeDomainControl(gDriver.io, gDriver.fastOps,
                                              disc.domains[d], allowControl);
        }
        if (allowControl) gDriver.discoverFirmwareLimits(disc);
    }
    IOLockUnlock(gDriver.rpcLock);

    if (!disc.ok) {
        IOLog("Infiniti CPU DVFS: observer-only (SCMI discovery err=%u remote=%d ver=%#x domains=%u)\n",
              unsigned(disc.error), disc.remoteStatus, disc.version, disc.totalDomains);
        gDriver.fastOps.releaseAll();
        OSSafeReleaseNULL(gDriver.shmemMap);
        OSSafeReleaseNULL(gDriver.mboxMap);
        IOLockFree(gDriver.rpcLock);
        gDriver.rpcLock = nullptr;
        return;
    }

    const auto &c0 = disc.domains[0];
    const auto &c1 = disc.domains[1];
    const bool fc0 = (c0.mode == TransportMode::FastChannel);
    const bool fc1 = (c1.mode == TransportMode::FastChannel);
    gDriver.activeControl = (c0.mode != TransportMode::ObserverOnly) ||
                            (c1.mode != TransportMode::ObserverOnly);

    IOLog("Infiniti CPU DVFS: domains=%u c0=%u..%uMHz(%u opps) c1=%u..%uMHz(%u opps) fastch=%u/%u ver=%#x mode=%u/%u\n",
          disc.totalDomains,
          c0.count ? c0.opps[0].freqKHz / 1000u : 0u,
          c0.count ? c0.opps[c0.count - 1u].freqKHz / 1000u : 0u, c0.count,
          c1.count ? c1.opps[0].freqKHz / 1000u : 0u,
          c1.count ? c1.opps[c1.count - 1u].freqKHz / 1000u : 0u, c1.count,
          unsigned(fc0), unsigned(fc1), disc.version, unsigned(c0.mode), unsigned(c1.mode));

    for (unsigned d = 0; d < kDomains; ++d) {
        const auto &dom = disc.domains[d];
        const auto &fc = dom.fcDiag;
        const auto &pr = dom.probeDiag;
        IOLog("Infiniti CPU DVFS: d%u mode=%u flags=%#x cur=%u lim=%u..%u rate_us=%u/%u "
              "fc=(%u,rc=%u,st=%d,n=%u,attr=%#x,addr=%#llx,sz=%u,db=%#llx,w=%u,set=%#llx,keep=%#llx) "
              "fg=(%u,%#llx) probe=(want=%#x,fmap=%u,fgot=%#x,mgot=%#x,mrc=%u,mst=%d)\n",
              d, unsigned(dom.mode), dom.flags, dom.initialIdx, dom.fwMinIdx, dom.fwMaxIdx,
              dom.rateLimitUs, dom.fastSet.rateLimitUs,
              unsigned(dom.fastSet.valid), unsigned(fc.fcRc), fc.fcRemote, fc.fcNOut,
              fc.fcAttr, static_cast<unsigned long long>(fc.fcAddr), fc.fcSize,
              static_cast<unsigned long long>(fc.fcDbAddr), unsigned(dom.fastSet.dbWidthBytes),
              static_cast<unsigned long long>(fc.fcDbSet),
              static_cast<unsigned long long>(fc.fcDbKeep),
              unsigned(dom.fastGet.valid), static_cast<unsigned long long>(dom.fastGet.chanAddr),
              pr.probeKey, unsigned(pr.fastMapOk),
              pr.fastGotValid ? pr.fastGotKey : 0xffffffffu,
              pr.msgGotValid ? pr.msgGotKey : 0xffffffffu,
              unsigned(pr.msgRc), pr.msgRemote);
    }

    if (!gDriver.activeControl) return;

    unsigned thermalIopm = 1u;
    PE_parse_boot_argn("infiniti.thermal-iopm", &thermalIopm, sizeof(thermalIopm));
    gDriver.iopmThermalEnabled = (thermalIopm != 0u);
    if (gDriver.iopmThermalEnabled) {
        gDriver.iopmThermalCall = thread_call_allocate_with_options(
            iopmThermalCallback, nullptr, THREAD_CALL_PRIORITY_KERNEL, THREAD_CALL_OPTIONS_ONCE);
    }

    gDriver.tsens.start();
    gDriver.initCpuBcm();

    const uint64_t initWakeBurstUs = gGpuBursts.latestWakeBurstUs();
    const uint64_t initFrameBurstUs = gGpuBursts.latestFrameBurstUs();
    const uint64_t nowUs = monotonicUs();
    __atomic_store_n(&gDvfsStartUs, nowUs, __ATOMIC_RELEASE);
    const uint64_t initTouch = __atomic_load_n(&gTouchActivity, __ATOMIC_ACQUIRE);
    gDriver.gov.init(disc, nowUs, initTouch, initFrameBurstUs);
    gDriver.statusLog = CpuStatusLogTracker(nowUs);
    gDriver.sampleThermal(nowUs);

    // Prime per-CPU recount baseline before the first 8 ms window.
    CpuSample baseline[kCpus]{};
    for (unsigned c = 0; c < kCpus; ++c) {
        uint64_t busy = 0, idle = 0;
        if (infiniti_cpu_recount_sample(c, &busy, &idle)) {
            baseline[c] = {busy, idle, true};
        }
    }
    (void)gDriver.util.update(baseline);

    // Dispatch initial boot-escort OPP immediately so CPUs leave boot-parked clocks before launchd starts.
    const unsigned zeroBusy[kDomains]{0u, 0u};
    const uint32_t retiredSwaps = native_infiniti_read_retired_swaps
        ? native_infiniti_read_retired_swaps()
        : kBootEscortMaxSwaps;
    const bool sleeping = isDisplaySleeping();
    const auto firstAct = gDriver.gov.step(nowUs, zeroBusy, initTouch, initFrameBurstUs,
                                           retiredSwaps, sleeping, zeroBusy);
    publishSchedHints(gDriver.c1Reading, sleeping, firstAct.bootEscortActive, gDriver.gov);
    for (unsigned d = 0; d < kDomains; ++d) {
        if (!firstAct.setRequested[d]) continue;
        const bool ok = gDriver.dispatchSet(d, firstAct.targetKey[d]);
        gDriver.gov.recordSetResult(d, firstAct.targetIdx[d], monotonicUs(), ok);
    }

    gDriver.govCall = thread_call_allocate_with_options(
        govCallback, nullptr, THREAD_CALL_PRIORITY_KERNEL, THREAD_CALL_OPTIONS_ONCE);
    if (!gDriver.govCall) {
        IOLog("Infiniti CPU DVFS: observer-only (thread_call unavailable)\n");
        return;
    }

    gDriver.miniClpcActive = infiniti_mini_clpc_start(miniClpcUrgentKick);
    if (gDriver.miniClpcActive) {
        (void)infiniti_mini_clpc_apply_pending_tg_steer();
    }
    IOLog("Infiniti CPU DVFS: mini-clpc=%u bcm=%u\n",
          unsigned(gDriver.miniClpcActive), unsigned(gDriver.bcmEnabled));

    gDriver.schedule(kActivePollUs, initTouch, initWakeBurstUs, infiniti_mini_clpc_urgent_kicks());
}

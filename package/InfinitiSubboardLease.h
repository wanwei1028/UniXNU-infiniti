// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "InfinitiSubboardSpmi.h"

#if defined(KERNEL)
#include <IOKit/IOLocks.h>
#include <IOKit/IOMessage.h>
#include <IOKit/IOPlatformExpert.h>
#include <IOKit/pwr_mgt/RootDomain.h>
#include <pexpert/device_tree.h>
#include <pexpert/pexpert.h>
#endif

// Only allow the PLK110 awake-only bring-up profile to try this
// route. The stock VADC has no separate regulator or runtime PM transition.
// Its system suspend path is serialized against conversions. No GPIO or
// power configuration is performed here. The transport must independently
// verify APPS ownership, GPIO12 high impedance and an idle SDAM0 every time.
namespace InfinitiSubboardLease {

inline bool matchesProfile(const void *compat, unsigned n,
                           const void *sleepDisabled, unsigned bytes, bool overridePresent)
{
    // Exact /compatible from the board ADT, including the D94AP prefix.
    constexpr char expected[] = "D94AP\0oneplus,infiniti\0qcom,sm8850\0qcom,canoe";
    if (overridePresent || !compat || n != sizeof(expected) ||
        !sleepDisabled || bytes != sizeof(uint32_t)) return false;
    const auto *p = static_cast<const uint8_t *>(compat);
    for (unsigned i = 0; i != n; ++i)
        if (p[i] != static_cast<uint8_t>(expected[i])) return false;
    uint32_t disabled;
    __builtin_memcpy(&disabled, sleepDisabled, sizeof(disabled));
    return disabled == 1;
}

// SDAM0 slot 0 and PMIH010x GPIO12 are reserved together. All PLK110
// kernel clients touching either must share this same gate, including any
// future VADC IRQ handler. The current board installs no such handler.
template <class Mutex>
struct Reservation {
    Mutex mutex;
    uint32_t blocked;
    bool active;

    bool available() const { return !__atomic_load_n(&blocked, __ATOMIC_ACQUIRE); }

    bool begin() {
        if (!available() || !mutex.tryEnter()) return false;
        if (!available() || mutex.shuttingDown()) {
            mutex.leave();
            return false;
        }
        active = true;
        return true;
    }

    void finish(bool quarantine) {
        if (quarantine) __atomic_store_n(&blocked, 1u, __ATOMIC_RELEASE);
        active = false;
        mutex.leave();
    }

    // Close admission first. An in-flight conversion must finish or be
    // quarantined before the priority notification returns to IOPM.
    // Unexpected system sleep requires a fresh boot to qualify the route.
    void drain() {
        __atomic_store_n(&blocked, 1u, __ATOMIC_RELEASE);
        mutex.enter();
        mutex.leave();
    }
};

#if defined(KERNEL)
struct KernelMutex {
    IOLock *lock;
    bool shuttingDown() const { return IOPMRootDomainGetWillShutdown() != 0; }
    bool tryEnter() { return IOLockTryLock(lock); }
    void enter() { IOLockLock(lock); }
    void leave() { IOLockUnlock(lock); }
};

using Gate = Reservation<KernelMutex>;
// Single boot-lifetime instance. There is no detach/unload path.
inline Gate sdam0{};
inline IONotifier *notifier = nullptr;
inline uint32_t started = 0;

inline IOReturn powerEvent(void *target, void *, UInt32 kind, IOService *, void *, vm_size_t)
{
    if (kind == kIOMessageSystemWillSleep || kind == kIOMessageSystemWillPowerOff ||
        kind == kIOMessageSystemWillRestart || kind == kIOMessageSystemPagingOff)
        static_cast<Gate *>(target)->drain();
    return kIOReturnSuccess;
}

inline bool boardMatches()
{
    DTEntry node;
    const void *compat = nullptr, *sleep = nullptr;
    unsigned n = 0, bytes = 0, overrideValue = 0;
    return SecureDTLookupEntry(nullptr, "/", &node) == kSuccess &&
        SecureDTGetProperty(node, "compatible", &compat, &n) == kSuccess &&
        SecureDTLookupEntry(nullptr, "/defaults", &node) == kSuccess &&
        SecureDTGetProperty(node, "sleep-disabled", &sleep, &bytes) == kSuccess &&
        matchesProfile(compat, n, sleep, bytes,
            PE_parse_boot_argn("test_sleep_in_vm", &overrideValue, sizeof(overrideValue)));
}
#endif
} // namespace InfinitiSubboardLease

#if defined(KERNEL)
// Called once by InfinitiBattery::startBattery during bsdinit_task.
inline bool native_infiniti_subboard_init()
{
    using namespace InfinitiSubboardLease;
    if (__atomic_exchange_n(&started, 1u, __ATOMIC_ACQ_REL) || !boardMatches() ||
        !IOService::getPMRootDomain() || sdam0.mutex.shuttingDown()) return false;
    sdam0.mutex.lock = IOLockAlloc();
    if (!sdam0.mutex.lock) return false;
    auto *n = registerPrioritySleepWakeInterest(powerEvent, &sdam0);
    if (!n) {
        IOLockFree(sdam0.mutex.lock);
        sdam0.mutex.lock = nullptr;
        return false;
    }
    __atomic_store_n(&notifier, n, __ATOMIC_RELEASE);
    return sdam0.available();
}

inline bool native_infiniti_subboard_lease(InfinitiSubboardSpmi::Lease *out)
{
    using namespace InfinitiSubboardLease;
    if (!out || !__atomic_load_n(&notifier, __ATOMIC_ACQUIRE) || !sdam0.available())
        return false;
    *out = {
        &sdam0,
        [](void *ctx) { return static_cast<Gate *>(ctx)->begin(); },
        // Only the owner calls valid, synchronously, under the sleepable mutex.
        [](void *ctx) { return static_cast<Gate *>(ctx)->active; },
        [](void *ctx, bool quarantine) { static_cast<Gate *>(ctx)->finish(quarantine); }
    };
    return true;
}
#endif

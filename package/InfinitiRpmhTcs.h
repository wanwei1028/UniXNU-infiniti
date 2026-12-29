// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

#include "InfinitiRpmh.h"
#include <sys/errno.h>

namespace infiniti_rpmh {
constexpr uint32_t kRscTcsBase = 0xd00U;
constexpr uint32_t kRscTcsStride = 0x2a0U;
constexpr uint32_t kRscActiveCount = 3U;
constexpr uint32_t kRscMaxCmds = 16U;
constexpr uint32_t kRscCmdStride = 24U;
constexpr uint32_t kRscIrqStatus = 0x04U;
constexpr uint32_t kTcsWaitForCmpl = 0x20U;
constexpr uint32_t kTcsControl = 0x24U;
constexpr uint32_t kTcsStatus = 0x28U;
constexpr uint32_t kTcsCmdEnable = 0x2cU;
constexpr uint32_t kTcsCmdComplete = 0x10100U;
constexpr unsigned kTcsTimeoutUs = 10000U;

constexpr uint32_t tcsCmdAddr(uint32_t cmd) { return 0x38U + kRscCmdStride * cmd; }

constexpr bool sameResource(uint32_t requested, uint32_t inflight)
{
    // A VRM resource shares up to four consecutive registers: voltage,
    // enable, mode and headroom. This is the CMD-DB resource ID, not its register.
    return requested == inflight ||
        ((requested & 0xf0000U) == 0x40000U && (requested & 0xffff0U) == (inflight & 0xffff0U));
}

// The caller serializes DRV2 accesses. A timed-out command can still be
// running in a slot even though the software lock is available again.
template <typename Read>
int selectActiveTcs(Read read, const InfinitiRpmhCmd *cmds, uint32_t count)
{
    constexpr uint32_t commandMask = (1U << kRscMaxCmds) - 1U;
    int clean = -1;
    int idle = -1;

    for (uint32_t slot = 0; slot < kRscActiveCount; ++slot) {
        const uint32_t offset = kRscTcsBase + slot * kRscTcsStride;
        const uint32_t status = read(offset + kTcsStatus);
        const uint32_t enabled = read(offset + kTcsCmdEnable);
        if (status == UINT32_MAX || enabled == UINT32_MAX) return -EIO;

        if (status != 0U) {
            if (idle < 0) idle = static_cast<int>(slot);
            // UEFI may leave a programmed but idle slot behind.
            if (clean < 0 && enabled == 0U && read(offset + kTcsControl) == 0U &&
                read(offset + kTcsWaitForCmpl) == 0U) {
                clean = static_cast<int>(slot);
            }
            continue;
        }

        for (uint32_t pending = enabled & commandMask; pending; pending &= pending - 1U) {
            const uint32_t address = read(offset + tcsCmdAddr(static_cast<uint32_t>(__builtin_ctz(pending))));
            if (address == UINT32_MAX) return -EIO;
            for (uint32_t cmd = 0; cmd < count; ++cmd) {
                if (sameResource(cmds[cmd].addr, address)) return -EBUSY;
            }
        }
    }
    if (clean >= 0) return clean;
    if (idle >= 0) return idle;
    return -EBUSY;
}

struct TcsCompletion {
    bool done;
    bool idle;
};

template <typename Read, typename Delay>
TcsCompletion waitForActiveTcs(Read read, Delay delay, uint32_t slot)
{
    const uint32_t offset = kRscTcsBase + slot * kRscTcsStride;
    for (unsigned waitedUs = 0U;;) {
        const uint32_t irq = read(kRscTcsBase + kRscIrqStatus);
        const bool asserted = irq != UINT32_MAX && (irq & (1U << slot)) != 0U;
        const bool deadline = waitedUs >= kTcsTimeoutUs;
        // Recheck after the last delay and use the same slot observation to
        // decide whether clearing its command registers is safe on timeout.
        if (asserted || deadline) {
            const uint32_t status = read(offset + kTcsStatus);
            const bool idle = status != 0U && status != UINT32_MAX;
            if (idle || deadline) return {asserted && idle, idle};
        }
        const unsigned stepUs = (waitedUs < 200U) ? 1U : 50U;
        delay(stepUs);
        waitedUs += stepUs;
    }
}

constexpr bool tcsCommandComplete(uint32_t status)
{
    return status != UINT32_MAX && (status & kTcsCmdComplete) == kTcsCmdComplete;
}
} // namespace infiniti_rpmh

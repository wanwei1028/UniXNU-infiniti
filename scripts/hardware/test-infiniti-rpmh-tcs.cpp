// SPDX-License-Identifier: BSD-2-Clause-Patent
// clang++ -std=c++17 -Wall -Wextra -Werror -I package scripts/test-infiniti-rpmh-tcs.cpp
#include "InfinitiRpmhTcs.h"
#include <cassert>
#include <cstdio>

using namespace infiniti_rpmh;

namespace {
struct Controller {
    uint32_t registers[(kRscTcsBase + kRscActiveCount * kRscTcsStride) / 4U]{};

    Controller()
    {
        for (unsigned i = 0; i < kRscActiveCount; ++i) slot(i, kTcsStatus) = 1U;
    }

    uint32_t &slot(unsigned index, uint32_t reg)
    {
        return registers[(kRscTcsBase + index * kRscTcsStride + reg) / 4U];
    }

    int select(const InfinitiRpmhCmd *cmds, unsigned count) const
    {
        return selectActiveTcs([&](unsigned offset) { return registers[offset / 4U]; }, cmds, count);
    }
};

struct CompletionFixture {
    unsigned irqUs = kTcsTimeoutUs, idleUs = kTcsTimeoutUs;
    uint32_t irq = 1U << 2U, status = 1U;
    unsigned elapsedUs = 0;

    TcsCompletion wait()
    {
        return waitForActiveTcs([this](uint32_t offset) {
            if (offset == kRscTcsBase + kRscIrqStatus) return elapsedUs >= irqUs ? irq : 0U;
            assert(offset == kRscTcsBase + 2U * kRscTcsStride + kTcsStatus);
            return elapsedUs >= idleUs ? status : 0U;
        }, [this](unsigned stepUs) { elapsedUs += stepUs; }, 2U);
    }
};

void testCompletion()
{
    CompletionFixture atDeadline;
    auto completion = atDeadline.wait();
    assert(completion.done && completion.idle && atDeadline.elapsedUs == kTcsTimeoutUs);

    CompletionFixture early{24U, 25U};
    completion = early.wait();
    assert(completion.done && completion.idle && early.elapsedUs == 25U);

    // An interrupt may be raised while the TCS is still busy.
    CompletionFixture busy{kTcsTimeoutUs - 50U, kTcsTimeoutUs + 1U};
    completion = busy.wait();
    assert(!completion.done && !completion.idle && busy.elapsedUs == kTcsTimeoutUs);

    CompletionFixture missingIrq;
    missingIrq.irq = 1U << 1U;
    completion = missingIrq.wait();
    assert(!completion.done && completion.idle && missingIrq.elapsedUs == kTcsTimeoutUs);

    CompletionFixture invalidIrq{25U, 24U};
    invalidIrq.irq = UINT32_MAX;
    completion = invalidIrq.wait();
    assert(!completion.done && completion.idle && invalidIrq.elapsedUs == kTcsTimeoutUs);

    CompletionFixture invalidStatus{24U, 25U};
    invalidStatus.status = UINT32_MAX;
    completion = invalidStatus.wait();
    assert(!completion.done && !completion.idle && invalidStatus.elapsedUs == kTcsTimeoutUs);

    assert(tcsCommandComplete(kTcsCmdComplete));
    assert(!tcsCommandComplete(kTcsCmdComplete & ~0x100U));
    assert(!tcsCommandComplete(UINT32_MAX));
}
}

int main()
{
    Controller io;
    const InfinitiRpmhCmd cmds[] = {{0x50030U, 1U}, {0x40124U, 0U}};
    assert(io.select(cmds, 2) == 0);

    const unsigned busy = 2, command = kRscMaxCmds - 1;
    io.slot(busy, kTcsStatus) = 0U;
    io.slot(busy, kTcsCmdEnable) = 1U << command;
    io.slot(busy, tcsCmdAddr(command)) = cmds[0].addr;
    assert(io.select(cmds, 2) == -EBUSY);

    io.slot(busy, tcsCmdAddr(command)) = 0x40128U;
    assert(io.select(cmds, 2) == -EBUSY);
    io.slot(busy, tcsCmdAddr(command)) = 0x40138U;
    assert(io.select(cmds, 2) == 0);
    io.slot(busy, tcsCmdAddr(command)) = 0x50034U;
    assert(io.select(cmds, 2) == 0);
    io.slot(busy, tcsCmdAddr(command)) = UINT32_MAX;
    assert(io.select(cmds, 2) == -EIO);
    io.slot(busy, kTcsCmdEnable) = UINT32_MAX;
    assert(io.select(cmds, 2) == -EIO);
    io.slot(busy, kTcsCmdEnable) = 1U << command;
    io.slot(busy, kTcsStatus) = UINT32_MAX;
    assert(io.select(cmds, 2) == -EIO);

    io.slot(busy, kTcsStatus) = 1U;
    io.slot(busy, tcsCmdAddr(command)) = cmds[0].addr;
    // A stale command address in an idle slot has no effect.
    io.slot(0, kTcsControl) = 1U << 24U;
    assert(io.select(cmds, 2) == 1);
    io.slot(1, kTcsStatus) = 0U;
    assert(io.select(cmds, 2) == 0);
    io.slot(0, kTcsStatus) = 0U;
    io.slot(busy, kTcsStatus) = 0U;
    io.slot(busy, tcsCmdAddr(command)) = 0x40138U;
    assert(io.select(cmds, 2) == -EBUSY);
    testCompletion();
    std::puts("PASS RPMh TCS selection, deadline completion, invalid readback and timeout cleanup");
}

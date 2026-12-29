// SPDX-License-Identifier: BSD-2-Clause-Patent
// Replay late command DMA followed immediately by an MDP command-mode frame.
#include "InfinitiPanelDcs.h"
#include <cassert>
#include <cstdio>
#include <initializer_list>

namespace {
struct Panel {
    uint32_t regs[256]{};
    unsigned polls = 0, idleAfter = 0, newFrame = 0;
    unsigned triggers = 0, writes = 0, waits = 0;
    unsigned faultPoll = 0;
    uint32_t fault = 0;
    uint32_t status = 0, interrupt = 0;
    bool checked = false;
    InfinitiDsiTransfer tx{};

    Panel()
    {
        regs[INFINITI_DSI_REG_CTRL / 4] = 0x1f5;
        regs[INFINITI_DSI_REG_CLK_CTRL / 4] = 0x23f;
        regs[INFINITI_DSI_REG_INT_CTRL / 4] = 0x500;
        regs[INFINITI_DSI_REG_DMA_CTRL / 4] = 0x14000000;
        regs[INFINITI_DSI_REG_DMA_LENGTH / 4] = 64;
    }

    static uint32_t read(void *ctx, uint32_t offset)
    {
        auto &p = *static_cast<Panel *>(ctx);
        if (offset != INFINITI_DSI_REG_STATUS) return p.regs[offset / 4];
        if (!p.checked) return p.triggers ? 0x8007 : 0;
        ++p.polls;
        if (p.polls == p.faultPoll) return p.fault;
        if (p.polls <= p.idleAfter) return 0x5;
        if (p.polls > p.idleAfter + 1 && p.polls <= p.idleAfter + 1 + p.newFrame)
            return 0x5;
        return 0;
    }

    static void delay(void *ctx, uint32_t us)
    {
        auto &p = *static_cast<Panel *>(ctx);
        if (p.checked && us == INFINITI_DSI_POLL_US) ++p.waits;
    }

    static void write(void *ctx, uint32_t offset, uint32_t value)
    {
        auto &p = *static_cast<Panel *>(ctx);
        assert(offset != INFINITI_DSI_REG_DMA_OFFSET);
        if (p.checked) {
            assert(p.polls > p.idleAfter && p.polls != p.faultPoll);
            assert(p.polls == p.idleAfter + 1 || p.polls > p.idleAfter + 1 + p.newFrame);
        } else {
            assert(!p.triggers);
        }
        ++p.writes;
        if (offset == INFINITI_DSI_REG_INT_CTRL) {
            assert(value == INFINITI_DSI_INT_DMA_DONE);
            p.regs[offset / 4] &= ~value;
            return;
        }
        if (offset == INFINITI_DSI_REG_SW_TRIGGER) {
            assert(p.regs[INFINITI_DSI_REG_INT_CTRL / 4] == 0x500);
            assert(p.regs[INFINITI_DSI_REG_TPG_CTRL / 4] == INFINITI_DSI_TPG_FIFO);
            if (++p.triggers == 2) p.regs[INFINITI_DSI_REG_INT_CTRL / 4] |= 1;
        }
        p.regs[offset / 4] = value;
    }

    int send()
    {
        const InfinitiDsiIoOps ops{read, write, delay, this};
        const uint32_t data[2] = {0xc0390003, 0xff100051};
        return infiniti_dsi_send_tracked(&ops, data, 2, &interrupt, &status, &tx);
    }

    void late()
    {
        assert(send() != 0 && tx.pending && status == 0x8007 && interrupt == 0x500);
        regs[INFINITI_DSI_REG_INT_CTRL / 4] |= 1;
        checked = true;
        writes = 0;
    }
};
} // namespace

int main()
{
    unsigned missed = 0;
    for (unsigned i = 0; i < INFINITI_DSI_IDLE_POLLS; ++i) {
        Panel p;
        p.late();
        p.idleAfter = i;
        if (p.send()) {
            ++missed;
            continue;
        }
        assert(p.waits == i && !p.tx.pending && p.triggers == 2);
        assert(p.regs[INFINITI_DSI_REG_DMA_LENGTH / 4] == 64);
        assert(p.regs[INFINITI_DSI_REG_INT_CTRL / 4] == 0x500);
        assert(p.regs[INFINITI_DSI_REG_TPG_CTRL / 4] == 0);
    }
    std::printf("MDP shared idle budget: %u/%u retry windows missed\n",
                missed, INFINITI_DSI_IDLE_POLLS);
    if (missed) return 1;

    for (unsigned i = 1; i < INFINITI_DSI_IDLE_POLLS; ++i) {
        Panel p;
        p.late();
        p.idleAfter = i;
        p.newFrame = INFINITI_DSI_IDLE_POLLS - i;
        assert(p.send() != 0 && !p.tx.pending && p.status == 5);
        assert(p.waits == INFINITI_DSI_IDLE_POLLS && p.triggers == 1);
    }
    for (uint32_t value : {0x8007u, 2u, UINT32_MAX}) {
        for (unsigned i = 1; i <= INFINITI_DSI_IDLE_POLLS; ++i) {
            Panel p;
            p.late();
            p.idleAfter = INFINITI_DSI_IDLE_POLLS;
            p.fault = value;
            p.faultPoll = i;
            assert(p.send() != 0 && p.tx.pending && p.status == value);
            assert(!p.writes && p.waits == i - 1);
        }
    }
    Panel p;
    p.late();
    p.idleAfter = INFINITI_DSI_IDLE_POLLS;
    assert(p.send() != 0 && p.tx.pending && !p.writes);
    assert(p.waits == INFINITI_DSI_IDLE_POLLS);
    std::puts("PASS 6000 late DMA timelines including second MDP frame and invalid reads");
}

// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host-only DSI transaction model. No kernel or framebuffer access.
#include "InfinitiBacklight.h"
#include "InfinitiPanelDcs.h"

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <initializer_list>

namespace {
struct Panel {
    uint32_t regs[256]{};
    uint32_t now = 0;
    uint32_t duration = 0;
    uint32_t done = 0;
    uint32_t triggers = 0;
    uint32_t writes = 0;
    uint32_t start = 0;
    uint32_t irq = 0;
    uint32_t status = 0;
    bool active = false;
    bool loseStatus = false;
    InfinitiDsiTransfer tx{};

    Panel()
    {
        regs[INFINITI_DSI_REG_CTRL / 4] = 0x1f5;
        regs[INFINITI_DSI_REG_CLK_CTRL / 4] = 0x23f;
        regs[INFINITI_DSI_REG_TRIG_CTRL / 4] = 0xff0f0002;
        regs[INFINITI_DSI_REG_DMA_CTRL / 4] = 0x14000000;
        regs[INFINITI_DSI_REG_DMA_LENGTH / 4] = 64;
        regs[INFINITI_DSI_REG_INT_CTRL / 4] = 0x500;
    }

    void advance(uint32_t us)
    {
        now += us;
        if (active && now >= done) {
            regs[INFINITI_DSI_REG_STATUS / 4] = 0;
            regs[INFINITI_DSI_REG_INT_CTRL / 4] |= INFINITI_DSI_INT_DMA_DONE;
            active = false;
        }
    }

    static uint32_t read(void *ctx, uint32_t offset)
    {
        auto &p = *static_cast<Panel *>(ctx);
        if (offset == INFINITI_DSI_REG_STATUS && p.loseStatus && p.triggers) return UINT32_MAX;
        return p.regs[offset / 4];
    }

    static void write(void *ctx, uint32_t offset, uint32_t value)
    {
        auto &p = *static_cast<Panel *>(ctx);
        // In particular, do not change the FIFO source or reset an active DMA.
        assert(!p.active && offset != INFINITI_DSI_REG_DMA_OFFSET);
        ++p.writes;
        if (offset == INFINITI_DSI_REG_INT_CTRL) {
            assert(value == INFINITI_DSI_INT_DMA_DONE);
            p.regs[offset / 4] &= ~value;
            return;
        }
        if (offset == INFINITI_DSI_REG_SW_TRIGGER) {
            assert(value == 1 && p.regs[INFINITI_DSI_REG_INT_CTRL / 4] == 0x500);
            assert(p.regs[INFINITI_DSI_REG_TRIG_CTRL / 4] == 0xff000004);
            assert(p.regs[INFINITI_DSI_REG_TPG_CTRL / 4] == 0x30006);
            p.regs[INFINITI_DSI_REG_STATUS / 4] = 0x8007;
            p.start = p.now;
            p.done = p.now + p.duration;
            p.active = true;
            ++p.triggers;
        }
        p.regs[offset / 4] = value;
    }

    static void delay(void *ctx, uint32_t us) { static_cast<Panel *>(ctx)->advance(us); }

    int send(unsigned count = 2)
    {
        const InfinitiDsiIoOps ops{read, write, delay, this};
        const uint32_t data[17] = {0xc0390003, 0xff660651};
        return infiniti_dsi_send_tracked(&ops, data, count, &irq, &status, &tx);
    }

    void checkRestored() const
    {
        assert(!active && !tx.pending);
        assert(regs[INFINITI_DSI_REG_TPG_CTRL / 4] == 0);
        assert(regs[INFINITI_DSI_REG_DMA_LENGTH / 4] == 64);
        assert(regs[INFINITI_DSI_REG_INT_CTRL / 4] == 0x500);
        assert(regs[INFINITI_DSI_REG_TRIG_CTRL / 4] == 0xff0f0002);
    }
};

void checkLate(uint32_t us)
{
    Panel p;
    p.duration = us;
    InfinitiBlRetryState retry{123, 123, 0, true};
    const int rc = p.send();
    if (us <= (INFINITI_DSI_DONE_POLLS - 1) * INFINITI_DSI_POLL_US) {
        assert(rc == 0 && p.triggers == 1);
        p.checkRestored();
        return;
    }
    assert(rc != 0 && p.irq == 0x500 && p.triggers == 1);
    if (p.active) assert(p.tx.pending && p.status == 0x8007);
    assert(infiniti_bl_apply_result(&retry, 0x666, rc));
    p.duration = 20;
    for (unsigned i = 0; i < INFINITI_BL_MAX_RETRIES; ++i) {
        p.advance(INFINITI_BL_RETRY_DELAY_MS * 1000);
        const unsigned writes = p.writes;
        const int again = p.send();
        const bool retrying = infiniti_bl_apply_result(&retry, 0x666, again);
        if (!again) {
            assert(!retrying && p.triggers == 2 && retry.level == 0x666);
            // The new transfer has to wait for its own completion.
            assert(p.now - p.start >= 20);
            p.checkRestored();
            return;
        }
        assert(p.writes == writes && p.triggers == 1 && retry.level == 123);
        assert(retrying == (i + 1 < INFINITI_BL_MAX_RETRIES));
    }
    // No busy-spin if the delayed retry budget is exhausted. A future
    // brightness request may finish cleanup after the hardware is idle.
    assert(p.tx.pending && p.active && retry.level == 123);
    p.advance(us);
    assert(!p.send() && p.triggers == 2 && p.now - p.start >= 20);
    p.checkRestored();
}
} // namespace

int main()
{
    for (uint32_t us = 10; us <= 50000; us += 10) checkLate(us);
    for (uint32_t us : {4999u, 5001u, 50001u, 200000u}) checkLate(us);
    Panel p;
    assert(p.send(17) != 0 && p.send(0) != 0 && p.writes == 0);
    p.regs[INFINITI_DSI_REG_STATUS / 4] = 2;
    assert(p.send() != 0 && !p.writes);
    p.regs[INFINITI_DSI_REG_STATUS / 4] = 0;
    p.regs[INFINITI_DSI_REG_TPG_CTRL / 4] = 8;
    assert(p.send() != 0 && !p.writes);
    p.regs[INFINITI_DSI_REG_TPG_CTRL / 4] = 0;
    p.duration = 30;
    p.loseStatus = true;
    assert(p.send() != 0 && p.tx.pending);
    const auto before = p.writes;
    assert(p.send() != 0 && p.tx.pending && p.writes == before);
    p.loseStatus = false;
    assert(!p.send());
    p.checkRestored();
    std::puts("PASS panel DMA 5004 timings, lost status, busy DMA, occupied TPG, oversized FIFO");
}

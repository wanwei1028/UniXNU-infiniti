// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define INFINITI_PANEL_MIN_DBV     1U
#define INFINITI_PANEL_MAX_DBV     0x0DBBU
#define INFINITI_PANEL_DEFAULT_DBV 0x0666U

#define INFINITI_DSI_REG_HW_VER        0x000U
#define INFINITI_DSI_REG_CTRL          0x004U
#define INFINITI_DSI_REG_STATUS        0x008U
#define INFINITI_DSI_REG_ACTIVE_V      0x028U
#define INFINITI_DSI_REG_DMA_CTRL      0x03CU
#define INFINITI_DSI_REG_DMA_OFFSET    0x048U
#define INFINITI_DSI_REG_DMA_LENGTH    0x04CU
#define INFINITI_DSI_REG_TRIG_CTRL     0x084U
#define INFINITI_DSI_REG_SW_TRIGGER    0x090U
#define INFINITI_DSI_REG_SCHED_CTRL    0x100U
#define INFINITI_DSI_REG_SCHED_CTRL2   0x104U
#define INFINITI_DSI_REG_INT_CTRL      0x110U
#define INFINITI_DSI_REG_CLK_CTRL      0x11CU
#define INFINITI_DSI_REG_TPG_CTRL      0x15CU
#define INFINITI_DSI_REG_TPG_INIT      0x17CU
#define INFINITI_DSI_REG_TPG_FIFO_RST  0x1ECU
#define INFINITI_DSI_REG_CMD_DMA_MISC  0x390U

#define INFINITI_DSI_CTRL_ENABLE       (1U << 0)
#define INFINITI_DSI_CTRL_VIDEO        (1U << 1)
#define INFINITI_DSI_CTRL_COMMAND      (1U << 2)
// CMD engine, CMD DMA, CMD MDP. DMA can outlive the other two.
#define INFINITI_DSI_STATUS_DMA_BUSY   (1U << 1)
#define INFINITI_DSI_STATUS_BUSY_MASK  (0x5U | INFINITI_DSI_STATUS_DMA_BUSY)
#define INFINITI_DSI_TPG_FIFO          ((1U << 1) | (1U << 2) | (3U << 16))
#define INFINITI_DSI_FIFO_WORDS        16U
#define INFINITI_DSI_INT_DMA_DONE      (1U << 0)
// Qualcomm DSI 2.10 INT_CTRL mixes W1C status with interrupt enables.
#define INFINITI_DSI_INT_ENABLE_MASK   0xA222AA02U
#define INFINITI_DSI_CLK_ACTIVE_MASK   0x3FU
#define INFINITI_DSI_CLK_ENABLE_BITS   0x23FU
#define INFINITI_DSI_IDLE_POLLS        1200U
#define INFINITI_DSI_DONE_POLLS        500U
#define INFINITI_DSI_POLL_US           10U

struct InfinitiDsiIoOps {
    uint32_t (*rd)(void *ctx, uint32_t reg);
    void (*wr)(void *ctx, uint32_t reg, uint32_t value);
    void (*delay_us)(void *ctx, uint32_t us);
    void *ctx;
};

static inline uint16_t infiniti_panel_clamp_dbv(uint16_t dbv)
{
    return (dbv > INFINITI_PANEL_MAX_DBV) ? (uint16_t)INFINITI_PANEL_MAX_DBV : dbv;
}

// A late DMA can finish while the next MDP frame is already transmitting.
// Wait for the MDP idle edge within the normal command budget, but leave
// a still-running DMA untouched for the next delayed retry.
static inline int infiniti_dsi_wait_idle_budget(const struct InfinitiDsiIoOps *ops,
                                                uint32_t *status_out, uint32_t *remaining,
                                                bool recovering)
{
    if (!ops || !ops->rd || !ops->delay_us || !remaining) {
        return -1;
    }
    uint32_t st = 0xFFFFFFFFU;
    while (*remaining) {
        st = ops->rd(ops->ctx, INFINITI_DSI_REG_STATUS);
        if (st == 0xFFFFFFFFU || (recovering && (st & INFINITI_DSI_STATUS_DMA_BUSY))) {
            if (status_out) *status_out = st;
            return -1;
        }
        if ((st & INFINITI_DSI_STATUS_BUSY_MASK) == 0U) {
            if (status_out) *status_out = st;
            return 0;
        }
        --*remaining;
        ops->delay_us(ops->ctx, INFINITI_DSI_POLL_US);
    }
    if (status_out) *status_out = st;
    return -1;
}

static inline int infiniti_dsi_wait_idle(const struct InfinitiDsiIoOps *ops, uint32_t *status_out)
{
    uint32_t remaining = INFINITI_DSI_IDLE_POLLS;
    return infiniti_dsi_wait_idle_budget(ops, status_out, &remaining, false);
}

// Serialized by the panel lock. Only a timed-out transaction owns a
// pending restore. A retry must never reset a FIFO belonging to a new owner.
struct InfinitiDsiTransfer {
    uint32_t origClk, origCtrl, origTrig, origDma, origMisc, origSched, origSched2, origLen, dmaAck;
    bool pending;
};

static inline void infiniti_dsi_restore(const struct InfinitiDsiIoOps *ops,
                                        struct InfinitiDsiTransfer *tx)
{
    ops->wr(ops->ctx, INFINITI_DSI_REG_INT_CTRL, tx->dmaAck);
    ops->wr(ops->ctx, INFINITI_DSI_REG_TPG_CTRL, 0U);
    ops->wr(ops->ctx, INFINITI_DSI_REG_TPG_FIFO_RST, 1U);
    ops->delay_us(ops->ctx, 1U);
    ops->wr(ops->ctx, INFINITI_DSI_REG_TPG_FIFO_RST, 0U);
    ops->wr(ops->ctx, INFINITI_DSI_REG_DMA_LENGTH, tx->origLen);
    if (tx->origMisc != 0xFFFFFFFFU) {
        ops->wr(ops->ctx, INFINITI_DSI_REG_CMD_DMA_MISC, tx->origMisc);
    }
    ops->wr(ops->ctx, INFINITI_DSI_REG_DMA_CTRL, tx->origDma);
    ops->wr(ops->ctx, INFINITI_DSI_REG_TRIG_CTRL, tx->origTrig);
    if (tx->origCtrl & INFINITI_DSI_CTRL_VIDEO) {
        ops->wr(ops->ctx, INFINITI_DSI_REG_SCHED_CTRL2, tx->origSched2);
        ops->wr(ops->ctx, INFINITI_DSI_REG_SCHED_CTRL, tx->origSched);
    }
    if ((tx->origCtrl & INFINITI_DSI_CTRL_COMMAND) == 0U) {
        ops->wr(ops->ctx, INFINITI_DSI_REG_CTRL, tx->origCtrl);
    }
    if ((tx->origClk & INFINITI_DSI_CLK_ACTIVE_MASK) != INFINITI_DSI_CLK_ACTIVE_MASK) {
        ops->wr(ops->ctx, INFINITI_DSI_REG_CLK_CTRL, tx->origClk);
    }
    tx->pending = false;
}

static inline int infiniti_dsi_send_tracked(const struct InfinitiDsiIoOps *ops,
                                            const uint32_t *words, unsigned count,
                                            uint32_t *post_int_out, uint32_t *post_status_out,
                                            struct InfinitiDsiTransfer *tx)
{
    if (!ops || !ops->rd || !ops->wr || !ops->delay_us || !words || !count ||
        count > INFINITI_DSI_FIFO_WORDS || !tx) return -1;
    uint32_t remaining = INFINITI_DSI_IDLE_POLLS;
    if (tx->pending) {
        if (post_int_out) *post_int_out = 0U;
        if (infiniti_dsi_wait_idle_budget(ops, post_status_out, &remaining, true) != 0) return -1;
        const uint32_t tpg = ops->rd(ops->ctx, INFINITI_DSI_REG_TPG_CTRL);
        if (tpg == INFINITI_DSI_TPG_FIFO) {
            infiniti_dsi_restore(ops, tx);
        } else if (tpg != 0U) {
            return -1;
        } else {
            // The controller was reset outside this worker.
            tx->pending = false;
        }
    }
    const uint32_t origClk = ops->rd(ops->ctx, INFINITI_DSI_REG_CLK_CTRL);
    if (origClk == 0xFFFFFFFFU) {
        if (post_int_out) *post_int_out = 0U;
        if (post_status_out) *post_status_out = origClk;
        return -1;
    }
    const bool clkModified = (origClk & INFINITI_DSI_CLK_ACTIVE_MASK) != INFINITI_DSI_CLK_ACTIVE_MASK;
    if (clkModified) {
        ops->wr(ops->ctx, INFINITI_DSI_REG_CLK_CTRL, origClk | INFINITI_DSI_CLK_ENABLE_BITS);
    }

    uint32_t status = 0U;
    if (infiniti_dsi_wait_idle_budget(ops, &status, &remaining, false) != 0) {
        if (clkModified) {
            ops->wr(ops->ctx, INFINITI_DSI_REG_CLK_CTRL, origClk);
        }
        if (post_int_out) *post_int_out = 0U;
        if (post_status_out) *post_status_out = status;
        return -1;
    }

    const uint32_t origCtrl = ops->rd(ops->ctx, INFINITI_DSI_REG_CTRL);
    const uint32_t origTrig = ops->rd(ops->ctx, INFINITI_DSI_REG_TRIG_CTRL);
    const uint32_t origDma = ops->rd(ops->ctx, INFINITI_DSI_REG_DMA_CTRL);
    const uint32_t origInt = ops->rd(ops->ctx, INFINITI_DSI_REG_INT_CTRL);
    const uint32_t origMisc = ops->rd(ops->ctx, INFINITI_DSI_REG_CMD_DMA_MISC);
    const uint32_t origLen = ops->rd(ops->ctx, INFINITI_DSI_REG_DMA_LENGTH);
    const uint32_t origTpg = ops->rd(ops->ctx, INFINITI_DSI_REG_TPG_CTRL);
    const bool video = (origCtrl != 0xFFFFFFFFU) && ((origCtrl & INFINITI_DSI_CTRL_VIDEO) != 0U);
    const uint32_t origSched = video ? ops->rd(ops->ctx, INFINITI_DSI_REG_SCHED_CTRL) : 0U;
    const uint32_t origSched2 = video ? ops->rd(ops->ctx, INFINITI_DSI_REG_SCHED_CTRL2) : 0U;
    const uint32_t activeV = video ? ops->rd(ops->ctx, INFINITI_DSI_REG_ACTIVE_V) : 0U;
    if (origLen == UINT32_MAX || origTpg != 0U || origCtrl == 0xFFFFFFFFU || (origCtrl & INFINITI_DSI_CTRL_ENABLE) == 0U ||
        origTrig == 0xFFFFFFFFU || origDma == 0xFFFFFFFFU || origInt == 0xFFFFFFFFU ||
        origSched == 0xFFFFFFFFU || origSched2 == 0xFFFFFFFFU || activeV == 0xFFFFFFFFU) {
        if (clkModified) ops->wr(ops->ctx, INFINITI_DSI_REG_CLK_CTRL, origClk);
        if (post_int_out) *post_int_out = origInt;
        if (post_status_out) *post_status_out = status;
        return -1;
    }
    const uint32_t dmaAck = (origInt & INFINITI_DSI_INT_ENABLE_MASK) | INFINITI_DSI_INT_DMA_DONE;

    tx->origClk = origClk;
    tx->origCtrl = origCtrl;
    tx->origTrig = origTrig;
    tx->origDma = origDma;
    tx->origMisc = origMisc;
    tx->origSched = origSched;
    tx->origSched2 = origSched2;
    tx->origLen = origLen;
    tx->dmaAck = dmaAck;
    // DSI 2.10 software trigger also clears external trigger selects [19:17].
    ops->wr(ops->ctx, INFINITI_DSI_REG_TRIG_CTRL, (origTrig & ~((0xFU << 16) | 0xFU)) | 0x4U);
    if (video) {
        ops->wr(ops->ctx, INFINITI_DSI_REG_SCHED_CTRL, (1U << 28) | ((activeV >> 16) + 1U));
    }
    if ((origCtrl & INFINITI_DSI_CTRL_COMMAND) == 0U) {
        ops->wr(ops->ctx, INFINITI_DSI_REG_CTRL, origCtrl | INFINITI_DSI_CTRL_COMMAND);
    }
    ops->wr(ops->ctx, INFINITI_DSI_REG_INT_CTRL, dmaAck);
    ops->wr(ops->ctx, INFINITI_DSI_REG_TPG_CTRL, INFINITI_DSI_TPG_FIFO);
    for (unsigned i = 0U; i < count; ++i) {
        ops->wr(ops->ctx, INFINITI_DSI_REG_TPG_INIT, words[i]);
    }
    if (count & 1U) {
        ops->wr(ops->ctx, INFINITI_DSI_REG_TPG_INIT, 0U);
    }
    ops->wr(ops->ctx, INFINITI_DSI_REG_DMA_CTRL,
            (origDma & ~((1U << 31) | (1U << 30) | (1U << 26))) | (1U << 28));
    if (origMisc != 0xFFFFFFFFU) {
        ops->wr(ops->ctx, INFINITI_DSI_REG_CMD_DMA_MISC, origMisc & ~0x2U);
    }
    ops->wr(ops->ctx, INFINITI_DSI_REG_DMA_LENGTH, count * 4U);
    // The firmware DMA offset may be unmapped in our display address
    // space. Never send a software trigger if the FIFO select failed to
    // stick, another command has started, or the controller is unreadable.
    // Restore under the existing delayed idle and ownership checks.
    // A sticky DONE after the W1C acknowledgement could otherwise mark
    // the next command completed before it started.
    const uint32_t armedInt = ops->rd(ops->ctx, INFINITI_DSI_REG_INT_CTRL);
    const uint32_t armedTpg = ops->rd(ops->ctx, INFINITI_DSI_REG_TPG_CTRL);
    status = ops->rd(ops->ctx, INFINITI_DSI_REG_STATUS);
    if (armedTpg != INFINITI_DSI_TPG_FIFO || (status & INFINITI_DSI_STATUS_BUSY_MASK) ||
        (armedInt & INFINITI_DSI_INT_DMA_DONE)) {
        tx->pending = true;
        if (post_status_out) *post_status_out = status;
        if (post_int_out) *post_int_out = armedInt;
        return -2;
    }
    ops->wr(ops->ctx, INFINITI_DSI_REG_SW_TRIGGER, 1U);

    int rc = -1;
    uint32_t postInt = 0U;
    for (uint32_t i = 0U; i < INFINITI_DSI_DONE_POLLS; ++i) {
        postInt = ops->rd(ops->ctx, INFINITI_DSI_REG_INT_CTRL);
        if (postInt == 0xFFFFFFFFU) break;
        if (postInt & INFINITI_DSI_INT_DMA_DONE) {
            rc = 0;
            break;
        }
        ops->delay_us(ops->ctx, INFINITI_DSI_POLL_US);
    }

    // A missed DONE does not establish completion. Turning off TPG with
    // DMA in flight can select the firmware's memory source. Let the
    // existing delayed worker finish cleanup before it retries the level.
    status = ops->rd(ops->ctx, INFINITI_DSI_REG_STATUS);
    if (post_int_out) *post_int_out = postInt;
    if (post_status_out) *post_status_out = status;
    // An unreadable interrupt register is no stronger than a timeout.
    // Even an idle status sample may precede a delayed start.
    if (rc != 0 || status == UINT32_MAX || (status & INFINITI_DSI_STATUS_DMA_BUSY)) {
        tx->pending = true;
        return -1;
    }
    infiniti_dsi_restore(ops, tx);
    return 0;
}

// One-shot host tests only. Live callers must retain the tracked context
// across retries, since a failed packet may still own the FIFO.
static inline int infiniti_dsi_send_packet(const struct InfinitiDsiIoOps *ops,
                                           const uint32_t *words, unsigned count,
                                           uint32_t *post_int_out, uint32_t *post_status_out)
{
#ifdef __cplusplus
    struct InfinitiDsiTransfer tx{};
#else
    struct InfinitiDsiTransfer tx = {0};
#endif
    return infiniti_dsi_send_tracked(ops, words, count, post_int_out, post_status_out, &tx);
}

int infiniti_panel_open(void);
int infiniti_panel_set_level(uint16_t dbv);

#ifdef __cplusplus
}
#endif

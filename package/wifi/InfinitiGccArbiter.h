/* SPDX-License-Identifier: BSD-2-Clause-Patent */
/*
 * PLK110 (OnePlus 15 / SM8850 qcom,canoe) shared GCC+0x52018
 * (GCC_APCS_CLOCK_BRANCH_ENA_VOTE_3) lock-free atomic CAS arbiter.
 *
 * 3-way disjoint bitmask ownership inside GCC+0x52018:
 *   - BT    (QUP3 Wrap3 common + SE5 HSUART0): bits  8..11 (0x00000F00) | bit 17 (0x00020000)
 *   - TOUCH (QUP4 Wrap4 common + SE0 SPI):     bits 22..26 (0x07C00000) [PLK110 uses BIT(26)]
 *   - WIFI  (PCIe0 PHY AUX):                   bit  31     (0x80000000)
 *
 * Companion Wrap3 sibling mask (SE0..SE4, IBI1/2): 0x003DF000.
 * Pure freestanding C11/C++ header (-mgeneral-regs-only, zero FP/SIMD, host-testable).
 */
#ifndef INFINITI_GCC_ARBITER_H
#define INFINITI_GCC_ARBITER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define INFINITI_GCC_BASE_PA               0x00100000ULL
#define INFINITI_GCC_VOTE_REG_52018        0x00052018U
#define INFINITI_GCC_VOTE_REG_52020        0x00052020U

/* Domain bitmasks inside GCC+0x52018 */
#define INFINITI_GCC_52018_QUP3_M_AHB_BIT  (1U << 8)   /* halt/hwcg 0x233F0 */
#define INFINITI_GCC_52018_QUP3_S_AHB_BIT  (1U << 9)   /* halt/hwcg 0x233F4 */
#define INFINITI_GCC_52018_QUP3_CORE_BIT   (1U << 10)  /* halt 0x233F8 */
#define INFINITI_GCC_52018_QUP3_CORE_2X_BIT (1U << 11) /* halt 0x2340C */
#define INFINITI_GCC_52018_QUP3_COMMON     0x00000F00U /* bits 8..11 */
#define INFINITI_GCC_52018_QUP3_SIBLINGS   0x003DF000U /* bits 12..16, 18..21 */
#define INFINITI_GCC_52018_QUP3_SE5_BIT    (1U << 17)  /* halt 0xA8630 (BT HSUART0 0x01994000) */
#define INFINITI_GCC_52018_BT_ALL          (INFINITI_GCC_52018_QUP3_COMMON | INFINITI_GCC_52018_QUP3_SE5_BIT)
#define INFINITI_GCC_52018_QUP4_SE0_BIT    (1U << 26)  /* PLK110 Touch SPI vote */
#define INFINITI_GCC_52018_QUP4_TOUCH_ALL  0x07C00000U /* bits 22..26 (QUP4 common + SE0) */
#define INFINITI_GCC_52018_PCIE0_PHY_AUX_BIT (1U << 31) /* halt 0x6B054 (Wi-Fi PCIe0 PHY AUX) */

/* Compile-time disjointness guarantee across all 3 domains and Wrap3 siblings */
#if defined(__cplusplus)
static_assert((INFINITI_GCC_52018_BT_ALL & INFINITI_GCC_52018_QUP4_TOUCH_ALL) == 0U, "BT/TOUCH overlap");
static_assert((INFINITI_GCC_52018_BT_ALL & INFINITI_GCC_52018_PCIE0_PHY_AUX_BIT) == 0U, "BT/WIFI overlap");
static_assert((INFINITI_GCC_52018_QUP4_TOUCH_ALL & INFINITI_GCC_52018_PCIE0_PHY_AUX_BIT) == 0U, "TOUCH/WIFI overlap");
static_assert((INFINITI_GCC_52018_BT_ALL & INFINITI_GCC_52018_QUP3_SIBLINGS) == 0U, "BT/siblings overlap");
#else
_Static_assert((INFINITI_GCC_52018_BT_ALL & INFINITI_GCC_52018_QUP4_TOUCH_ALL) == 0U, "BT/TOUCH overlap");
_Static_assert((INFINITI_GCC_52018_BT_ALL & INFINITI_GCC_52018_PCIE0_PHY_AUX_BIT) == 0U, "BT/WIFI overlap");
_Static_assert((INFINITI_GCC_52018_QUP4_TOUCH_ALL & INFINITI_GCC_52018_PCIE0_PHY_AUX_BIT) == 0U, "TOUCH/WIFI overlap");
_Static_assert((INFINITI_GCC_52018_BT_ALL & INFINITI_GCC_52018_QUP3_SIBLINGS) == 0U, "BT/siblings overlap");
#endif

/* Non-zero FOURCC owner tags for CAS lock diagnostics and domain enforcement */
#define INFINITI_GCC_OWNER_NONE            0x00000000U
#define INFINITI_GCC_OWNER_BT              0x42545552U /* "BTUR" */
#define INFINITI_GCC_OWNER_TOUCH           0x54554348U /* "TUCH" */
#define INFINITI_GCC_OWNER_WIFI            0x57494649U /* "WIFI" */

#define INFINITI_GCC_ARBITER_DEFAULT_SPINS 1000000U

#define INFINITI_GCC_ERR_PERM              (-1)
#define INFINITI_GCC_ERR_INVAL             (-22)
#define INFINITI_GCC_ERR_TIMEDOUT          (-110)

/* Shared kernel-wide atomic owner word (defined in InfinitiWifiPower.cpp). */
extern volatile uint32_t infiniti_gcc_52018_owner;

typedef uint32_t (*infiniti_gcc_rd32_fn)(void *ctx, uint32_t reg_off);
typedef void     (*infiniti_gcc_wr32_fn)(void *ctx, uint32_t reg_off, uint32_t val);

static inline void
infiniti_gcc_cpu_relax(void)
{
#if defined(__aarch64__)
    __asm__ volatile("yield" ::: "memory");
#elif defined(__x86_64__) || defined(__i386__)
    __asm__ volatile("pause" ::: "memory");
#else
    __asm__ volatile("" ::: "memory");
#endif
}

static inline uint32_t
infiniti_gcc_mmio_rd32(void *ctx, uint32_t reg_off)
{
    (void)reg_off;
    volatile const uint32_t *p = (volatile const uint32_t *)ctx;
    uint32_t v = *p;
#if defined(__aarch64__)
    __asm__ volatile("dsb ld" ::: "memory");
#else
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
#endif
    return v;
}

static inline void
infiniti_gcc_mmio_wr32(void *ctx, uint32_t reg_off, uint32_t val)
{
    (void)reg_off;
    volatile uint32_t *p = (volatile uint32_t *)ctx;
#if defined(__aarch64__)
    __asm__ volatile("dsb st" ::: "memory");
    *p = val;
    __asm__ volatile("dsb sy" ::: "memory");
#else
    __atomic_thread_fence(__ATOMIC_RELEASE);
    *p = val;
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
#endif
}

static inline uint32_t
infiniti_gcc_52018_allowed_mask(uint32_t owner_tag)
{
    switch (owner_tag) {
    case INFINITI_GCC_OWNER_BT:
        return INFINITI_GCC_52018_BT_ALL;
    case INFINITI_GCC_OWNER_TOUCH:
        return INFINITI_GCC_52018_QUP4_TOUCH_ALL;
    case INFINITI_GCC_OWNER_WIFI:
        return INFINITI_GCC_52018_PCIE0_PHY_AUX_BIT;
    default:
        return 0U;
    }
}

static inline int
infiniti_gcc_52018_lock(volatile uint32_t *owner_word, uint32_t owner_tag, uint32_t max_spins)
{
    volatile uint32_t *lock = owner_word ? owner_word : &infiniti_gcc_52018_owner;
    if (owner_tag == INFINITI_GCC_OWNER_NONE || infiniti_gcc_52018_allowed_mask(owner_tag) == 0U) {
        return INFINITI_GCC_ERR_INVAL;
    }
    const uint32_t limit = max_spins ? max_spins : INFINITI_GCC_ARBITER_DEFAULT_SPINS;
    for (uint32_t i = 0U; i < limit; ++i) {
        uint32_t expected = INFINITI_GCC_OWNER_NONE;
        if (__atomic_compare_exchange_n(lock, &expected, owner_tag, false,
                                        __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) {
            return 0;
        }
        infiniti_gcc_cpu_relax();
    }
    return INFINITI_GCC_ERR_TIMEDOUT;
}

static inline int
infiniti_gcc_52018_unlock(volatile uint32_t *owner_word, uint32_t owner_tag)
{
    volatile uint32_t *lock = owner_word ? owner_word : &infiniti_gcc_52018_owner;
    if (owner_tag == INFINITI_GCC_OWNER_NONE || infiniti_gcc_52018_allowed_mask(owner_tag) == 0U) {
        return INFINITI_GCC_ERR_INVAL;
    }
    uint32_t expected = owner_tag;
    if (!__atomic_compare_exchange_n(lock, &expected, INFINITI_GCC_OWNER_NONE, false,
                                     __ATOMIC_RELEASE, __ATOMIC_RELAXED)) {
        return INFINITI_GCC_ERR_PERM;
    }
    return 0;
}

/* Pure host-testable serialized RMW for GCC+0x52018 enforcing strict 3-way domain isolation. */
static inline int
infiniti_gcc_52018_rmw(volatile uint32_t *owner_word,
                       uint32_t owner_tag,
                       uint32_t reg_off,
                       uint32_t set_mask,
                       uint32_t clear_mask,
                       uint32_t max_spins,
                       infiniti_gcc_rd32_fn rd,
                       infiniti_gcc_wr32_fn wr,
                       void *ctx,
                       uint32_t *before_out,
                       uint32_t *after_out)
{
    if (!rd || !wr) {
        return INFINITI_GCC_ERR_INVAL;
    }
    const uint32_t allowed = infiniti_gcc_52018_allowed_mask(owner_tag);
    if (allowed == 0U || ((set_mask | clear_mask) & ~allowed) != 0U) {
        return INFINITI_GCC_ERR_INVAL;
    }
    const int rc = infiniti_gcc_52018_lock(owner_word, owner_tag, max_spins);
    if (rc != 0) {
        return rc;
    }
    const uint32_t before = rd(ctx, reg_off);
    const uint32_t after  = (before & ~clear_mask) | set_mask;
    if (after != before) {
        wr(ctx, reg_off, after);
    }
    (void)infiniti_gcc_52018_unlock(owner_word, owner_tag);
    if (before_out) {
        *before_out = before;
    }
    if (after_out) {
        *after_out = after;
    }
    return 0;
}

/* Kernel convenience helper operating directly on an uncached MMIO pointer to GCC+0x52018. */
static inline int
infiniti_gcc_52018_mmio_rmw(volatile uint32_t *reg_ptr,
                            uint32_t owner_tag,
                            uint32_t set_mask,
                            uint32_t clear_mask,
                            uint32_t *before_out,
                            uint32_t *after_out)
{
    if (!reg_ptr) {
        return INFINITI_GCC_ERR_INVAL;
    }
    return infiniti_gcc_52018_rmw(NULL, owner_tag, 0U, set_mask, clear_mask, 0U,
                                  infiniti_gcc_mmio_rd32, infiniti_gcc_mmio_wr32,
                                  (void *)(uintptr_t)reg_ptr, before_out, after_out);
}

/* Compute bitmask safe to clear inside GCC+0x52018 when releasing QUP3 SE5 (BT):
 *   - Never clears bits already voted in saved_52018.
 *   - Retains QUP3 common bits (8..11) if gate_only is true or any Wrap3 sibling is voted.
 *   - Never touches Touch (22..26), Wi-Fi PHY AUX (31), or Wrap3 siblings. */
static inline uint32_t
infiniti_gcc_52018_qup3_se5_release_mask(uint32_t saved_52018,
                                         uint32_t live_52018,
                                         bool gate_only)
{
    uint32_t candidate = INFINITI_GCC_52018_QUP3_SE5_BIT;
    if (!gate_only && (live_52018 & INFINITI_GCC_52018_QUP3_SIBLINGS) == 0U) {
        candidate |= INFINITI_GCC_52018_QUP3_COMMON;
    }
    return candidate & ~saved_52018;
}

#ifdef __cplusplus
}
#endif

#endif /* INFINITI_GCC_ARBITER_H */

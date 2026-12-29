// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define INFINITI_BL_NITS_MIN         2U
#define INFINITI_BL_NITS_KNOT1       35U
#define INFINITI_BL_NITS_MID         140U
#define INFINITI_BL_NITS_KNOT3       320U
#define INFINITI_BL_NITS_MAX         500U
#define INFINITI_BL_MIN_LIT_DBV      0x10U
#define INFINITI_BL_WAKE_MIN_DBV     0x40U
#define INFINITI_BL_WAKE_ZERO_MS     650ULL
#define INFINITI_BL_FALLBACK_QUIET_MS 250ULL
#define INFINITI_BL_COALESCE_MS      1000ULL
#define INFINITI_BL_MAX_RETRIES      8U
#define INFINITI_BL_RETRY_DELAY_MS   5U

static inline uint16_t infiniti_bl_nits_to_dbv(int32_t fixed_nits_16_16, uint32_t max_nits, uint32_t max_dbv)
{
    if (fixed_nits_16_16 <= 0) {
        return 0U;
    }
    if (max_nits == 0U) {
        max_nits = INFINITI_BL_NITS_MAX;
    }
    const uint64_t denom = (uint64_t)max_nits << 16;
    const uint64_t numer = (uint64_t)(uint32_t)fixed_nits_16_16 * (uint64_t)max_dbv + (denom / 2U);
    uint64_t lvl = numer / denom;
    if (lvl < 1U) lvl = 1U;
    if (lvl > max_dbv) lvl = max_dbv;
    return (uint16_t)lvl;
}

static inline uint16_t infiniti_bl_dict_nits_to_dbv(int32_t nv, uint32_t max_nits, uint32_t max_dbv)
{
    if (nv <= 0) {
        return 0U;
    }
    if (max_nits == 0U) {
        max_nits = INFINITI_BL_NITS_MAX;
    }
    int32_t fixed;
    if (nv < 0x10000) {
        const uint32_t clamped = ((uint32_t)nv > max_nits) ? max_nits : (uint32_t)nv;
        fixed = (int32_t)(clamped << 16);
    } else {
        fixed = nv;
    }
    return infiniti_bl_nits_to_dbv(fixed, max_nits, max_dbv);
}

static inline uint16_t infiniti_bl_millinits_to_dbv(int32_t milli_nits, uint32_t max_nits, uint32_t max_dbv)
{
    if (milli_nits <= 0) {
        return 0U;
    }
    if (max_nits == 0U) {
        max_nits = INFINITI_BL_NITS_MAX;
    }
    const uint64_t denom = (uint64_t)max_nits * 1000ULL;
    const uint64_t numer = (uint64_t)(uint32_t)milli_nits * (uint64_t)max_dbv + (denom / 2U);
    uint64_t lvl = numer / denom;
    if (lvl < 1U) lvl = 1U;
    if (lvl > max_dbv) lvl = max_dbv;
    return (uint16_t)lvl;
}

static inline uint16_t infiniti_bl_slider_to_dbv(int32_t fixed_frac_16_16, uint32_t max_nits, uint32_t max_dbv)
{
    if (fixed_frac_16_16 <= 0) {
        return 0U;
    }
    if (max_nits == 0U) {
        max_nits = INFINITI_BL_NITS_MAX;
    }
    uint32_t f = (uint32_t)fixed_frac_16_16;
    if (f > 0x10000U) {
        f = 0x10000U;
    }
    const uint32_t knots[5] = {
        INFINITI_BL_NITS_MIN,
        INFINITI_BL_NITS_KNOT1,
        INFINITI_BL_NITS_MID,
        INFINITI_BL_NITS_KNOT3,
        max_nits,
    };
    const uint32_t seg = (f == 0x10000U) ? 3U : (f >> 14);
    const uint32_t rem = (f == 0x10000U) ? 0x4000U : (f & 0x3FFFU);
    const uint64_t n0 = (uint64_t)knots[seg] << 16;
    const uint64_t n1 = (uint64_t)knots[seg + 1U] << 16;
    const uint64_t nits_16_16 = n0 + ((n1 - n0) * (uint64_t)rem) / 0x4000ULL;
    return infiniti_bl_nits_to_dbv((int32_t)nits_16_16, max_nits, max_dbv);
}

static inline uint32_t infiniti_bl_nits_q16_from_dbv(uint32_t dbv, uint32_t max_nits, uint32_t max_dbv)
{
    if (max_dbv == 0U) return 0U;
    if (dbv > max_dbv) dbv = max_dbv;
    return (uint32_t)(((uint64_t)dbv * ((uint64_t)max_nits << 16) + (max_dbv / 2U)) / max_dbv);
}

static inline bool infiniti_bl_allow_fallback_props(uint64_t last_direct_ms, uint64_t now_ms)
{
    return (last_direct_ms == 0ULL) ||
           (now_ms >= last_direct_ms && (now_ms - last_direct_ms) >= INFINITI_BL_FALLBACK_QUIET_MS);
}

// A saved low-light level is already a valid panel setting. Raising it to the
// cold-start default can flash the panel before the first CoreBrightness update.
static inline uint32_t infiniti_bl_restore_dbv(uint32_t saved, uint32_t default_dbv, uint32_t max_dbv)
{
    const uint32_t target = saved < INFINITI_BL_MIN_LIT_DBV ? default_dbv : saved;
    return target > max_dbv ? max_dbv : target;
}

static inline bool infiniti_bl_ignore_wake_zero(uint32_t goal_dbv, bool sleeping,
                                                uint64_t last_wake_ms, uint64_t now_ms)
{
    return goal_dbv == 0U && !sleeping && last_wake_ms != 0ULL &&
           now_ms >= last_wake_ms && (now_ms - last_wake_ms) < INFINITI_BL_WAKE_ZERO_MS;
}

static inline bool infiniti_bl_should_coalesce(bool force_write, bool has_applied,
                                               uint32_t goal_dbv, uint32_t last_applied_dbv,
                                               uint32_t last_dbv, uint64_t last_write_ms,
                                               uint64_t now_ms)
{
    return !force_write && has_applied && goal_dbv == last_applied_dbv &&
           goal_dbv == last_dbv && now_ms >= last_write_ms &&
           (now_ms - last_write_ms) < INFINITI_BL_COALESCE_MS;
}

struct InfinitiBlRetryState {
    int32_t last_written_dbv;
    uint32_t level;
    uint32_t retry_streak;
    bool has_applied;
};

static inline bool infiniti_bl_apply_result(struct InfinitiBlRetryState *st,
                                            uint16_t goal_dbv, int rc)
{
    if (!st) return false;
    if (rc == 0) {
        st->last_written_dbv = (int32_t)goal_dbv;
        st->level = (uint32_t)goal_dbv;
        st->retry_streak = 0U;
        st->has_applied = true;
        return false;
    }
    // A timeout does not cancel a DMA already in flight. Keep the last
    // confirmed DBV for restoration but require the next write to run.
    st->has_applied = false;
    st->retry_streak += 1U;
    if (st->retry_streak <= INFINITI_BL_MAX_RETRIES) {
        return true;
    }
    st->retry_streak = 0U;
    return false;
}

void infiniti_backlight_start(void);
void infiniti_backlight_set_display_power(bool on);
uint16_t infiniti_backlight_get_current_dbv(void);
bool infiniti_backlight_set_auto_millinits(uint32_t millinits);

#ifdef __cplusplus
}
#endif

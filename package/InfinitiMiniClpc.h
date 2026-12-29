/* SPDX-License-Identifier: BSD-2-Clause-Patent */
/* Native SM8850 Mini-CLPC bridge: safe XNU 12377 perfcontrol registration,
 * wait-free 3-channel Work Interval telemetry, runnable latency observation,
 * and asynchronous Edge thread-group preferred-pset steering.
 * Pure C header (no kernel headers) so host C++17 ASan/UBSan tests include it directly. */
#ifndef INFINITI_MINI_CLPC_H
#define INFINITI_MINI_CLPC_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    INFINITI_WI_CH_CA_RENDER = 0, /* CA_RENDER_SERVER / FRAME_COMPOSITOR */
    INFINITI_WI_CH_CA_CLIENT = 1, /* CA_CLIENT */
    INFINITI_WI_CH_COREAUDIO = 2, /* COREAUDIO */
    INFINITI_WI_CH_COUNT     = 3,
} InfinitiWiChannel;

typedef struct {
    uint64_t last_notify_us;      /* monotonic us of last notify (0 = never) */
    uint32_t last_util_permille;  /* [0..2000]: (finish - start) * 1000 / (deadline - start) */
    uint32_t peak_util_permille;  /* peak util permille since last snapshot drain */
    uint32_t miss_delta;          /* deadline misses since last snapshot drain */
    uint32_t notify_delta;        /* notifies since last snapshot drain */
    uint64_t total_notifies;      /* lifetime notify count */
    uint64_t total_misses;        /* lifetime miss count */
} InfinitiWiChannelSnap;

typedef enum {
    INFINITI_TG_STEER_EDGE = 0, /* unpinned: leave scheduling to native Edge weights */
    INFINITI_TG_STEER_P    = 1, /* prefer P (NONUI/UTILITY/BACKGROUND on E) */
    INFINITI_TG_STEER_E    = 2, /* pin to E */
} InfinitiTgSteer;

/* Mirrors of osfmk/kern/thread_group.h, statically checked in InfinitiMiniClpc.c. */
#define INFINITI_TG_ID_BACKGROUND    1ULL
#define INFINITI_TG_FLAG_EFFICIENT   0x1u
#define INFINITI_TG_FLAG_CRITICAL    0x4u
#define INFINITI_TG_FLAG_BEST_EFFORT 0x8u
#define INFINITI_TG_FLAG_UI_APP      0x100u
#define INFINITI_TG_FLAG_GAME_MODE   0x800u

static inline InfinitiTgSteer
infiniti_mini_clpc_tg_steer(uint64_t tg_id, uint32_t flags, bool render_wi)
{
    if (render_wi ||
        (flags & (INFINITI_TG_FLAG_GAME_MODE | INFINITI_TG_FLAG_CRITICAL | INFINITI_TG_FLAG_UI_APP)) != 0u) {
        return INFINITI_TG_STEER_P;
    }
    if (tg_id == INFINITI_TG_ID_BACKGROUND ||
        (flags & (INFINITI_TG_FLAG_EFFICIENT | INFINITI_TG_FLAG_BEST_EFFORT)) != 0u) {
        return INFINITI_TG_STEER_E;
    }
    return INFINITI_TG_STEER_EDGE;
}

typedef struct {
    InfinitiTgSteer steer;
    bool apply;
    bool prefer_p;
    bool override_utility_e;
    bool override_background_e;
    bool override_nonui_e;
    bool migrate_runnable;
    bool migrate_running;
    bool release_p;
} InfinitiTgSteerPlan;

static inline InfinitiTgSteerPlan
infiniti_mini_clpc_tg_plan(uint64_t tg_id, uint32_t flags, bool render_wi, bool was_promoted_p)
{
    InfinitiTgSteerPlan plan = {
        INFINITI_TG_STEER_EDGE, false, false, false, false, false, false, false, false
    };
    plan.steer = infiniti_mini_clpc_tg_steer(tg_id, flags, render_wi);
    if (plan.steer == INFINITI_TG_STEER_P) {
        plan.apply = true;
        plan.prefer_p = true;
        plan.override_utility_e = true;
        plan.override_background_e = true;
        plan.override_nonui_e = true;
        plan.migrate_runnable = true;
        plan.migrate_running = true;
    } else if (plan.steer == INFINITI_TG_STEER_E) {
        plan.apply = true;
        plan.prefer_p = false;
        plan.migrate_runnable = true;
    } else if (was_promoted_p) {
        plan.apply = true;
        plan.prefer_p = false;
        plan.release_p = true;
    }
    return plan;
}

#define INFINITI_TG_POLICY_NONE        0u
#define INFINITI_TG_POLICY_VALID_BIT   0x80u
#define INFINITI_TG_POLICY_NONUI_E_BIT 0x08u
#define INFINITI_TG_POLICY_STEER_MASK  0x03u

static inline uint32_t
infiniti_mini_clpc_plan_policy(const InfinitiTgSteerPlan *plan)
{
    if (!plan) {
        return INFINITI_TG_POLICY_NONE;
    }
    return INFINITI_TG_POLICY_VALID_BIT |
           ((uint32_t)plan->steer & INFINITI_TG_POLICY_STEER_MASK) |
           (plan->override_nonui_e ? INFINITI_TG_POLICY_NONUI_E_BIT : 0u);
}

static inline bool
infiniti_mini_clpc_policy_unchanged(uint32_t applied_policy, const InfinitiTgSteerPlan *plan)
{
    if (applied_policy == INFINITI_TG_POLICY_NONE || !plan) {
        return false;
    }
    return applied_policy == infiniti_mini_clpc_plan_policy(plan);
}

typedef struct {
    bool active;
    bool tg_steer_enabled;
    InfinitiWiChannelSnap ch[INFINITI_WI_CH_COUNT];
    uint32_t max_runnable_lat_us[4]; /* THREAD_URGENCY_{NONE,BG,NORMAL,RT}, drained per snapshot */
    uint32_t tg_steer_promoted_p;
    uint32_t tg_steer_pinned_e;
    uint32_t tg_steer_released;
    uint32_t tg_wi_promoted;
    uint32_t tg_queue_drops;
    uint32_t urgent_kicks;
} InfinitiMiniClpcSnapshot;

/* Shared sched_sm8850 hints ABI (40 bytes, identical in C11 and C++17). */
#ifndef SCHED_SM8850_HINTS_DEFINED
#define SCHED_SM8850_HINTS_DEFINED
typedef struct sched_sm8850_hints {
    uint64_t touch_until_mach;
    uint64_t render_wi_until_mach;
    uint32_t c1_thermal_state;   /* 0=C1_OPEN, 1=C1_CONSTRAINED, 2=C1_PARKED */
    uint32_t display_sleeping;   /* 0=awake, 1=sleeping */
    uint32_t boot_escort;        /* 0=normal, 1=parallel boot */
    int32_t  c1_temp_decic;      /* TSENS C1 deci-C */
    int32_t  bat_temp_centic;    /* Battery temp centi-C */
    uint32_t reserved;
} sched_sm8850_hints_t;
#ifdef __cplusplus
static_assert(sizeof(struct sched_sm8850_hints) == 40, "sched_sm8850_hints must be 40 bytes");
#else
_Static_assert(sizeof(struct sched_sm8850_hints) == 40, "sched_sm8850_hints must be 40 bytes");
#endif
#endif /* SCHED_SM8850_HINTS_DEFINED */

extern struct sched_sm8850_hints sched_sm8850_hints __attribute__((weak));

typedef void (*infiniti_mini_clpc_kick_fn)(void);

bool infiniti_mini_clpc_start(infiniti_mini_clpc_kick_fn urgent_kick_fn);
bool infiniti_mini_clpc_is_active(void);
uint32_t infiniti_mini_clpc_urgent_kicks(void);
void infiniti_mini_clpc_snapshot(InfinitiMiniClpcSnapshot *out);
uint32_t infiniti_mini_clpc_apply_pending_tg_steer(void);

#ifdef __cplusplus
}
#endif

#endif /* INFINITI_MINI_CLPC_H */

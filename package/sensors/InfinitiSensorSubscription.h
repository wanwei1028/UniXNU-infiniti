/* SPDX-License-Identifier: BSD-2-Clause-Patent */
#ifndef INFINITI_SENSOR_SUBSCRIPTION_H
#define INFINITI_SENSOR_SUBSCRIPTION_H

#include <stdbool.h>
#include <stdint.h>

/* One in-flight QMI configuration per SUID; applied state changes only on ACK. */
typedef struct InfinitiSensorSubscription {
    bool active, pending, requested_active, uncertain;
    uint16_t transaction;
    uint32_t rate_mhz, delivery, requested_rate_mhz, requested_delivery;
    uint64_t deadline_ms, retry_ms;
} InfinitiSensorSubscription;

static inline bool infiniti_sensor_subscription_needed(InfinitiSensorSubscription *s,
    bool active, uint32_t rate_mhz, uint32_t delivery, uint64_t now_ms)
{
    if (s->pending && now_ms >= s->deadline_ms) {
        s->pending = false;
        /* SSC may have applied the request even though its ACK was lost. */
        s->uncertain = true;
        s->retry_ms = now_ms + 1000ULL;
    }
    if (s->pending || now_ms < s->retry_ms) return false;
    return s->uncertain || (active ? (!s->active || s->rate_mhz != rate_mhz || s->delivery != delivery)
                                  : s->active);
}

static inline void infiniti_sensor_subscription_start(InfinitiSensorSubscription *s,
    uint16_t transaction, bool active, uint32_t rate_mhz, uint32_t delivery, uint64_t now_ms)
{
    s->pending = true;
    s->transaction = transaction;
    s->requested_active = active;
    s->requested_rate_mhz = rate_mhz;
    s->requested_delivery = delivery;
    s->deadline_ms = now_ms + 2000ULL;
}

static inline bool infiniti_sensor_subscription_response(InfinitiSensorSubscription *s,
    uint16_t transaction, bool accepted, uint64_t now_ms)
{
    if (!s->pending || s->transaction != transaction) return false;
    s->pending = false;
    if (accepted) {
        s->active = s->requested_active;
        s->rate_mhz = s->active ? s->requested_rate_mhz : 0U;
        s->delivery = s->requested_delivery;
        s->uncertain = false;
        s->retry_ms = 0ULL;
    } else {
        /* A refused replacement leaves the last acknowledged config intact. */
        s->retry_ms = now_ms + 1000ULL;
    }
    return true;
}

static inline bool infiniti_sensor_subscription_transport_failed(InfinitiSensorSubscription *s,
    uint16_t transaction, uint64_t now_ms)
{
    if (!s->pending || s->transaction != transaction) return false;
    s->uncertain = true;
    return infiniti_sensor_subscription_response(s, transaction, false, now_ms);
}

#endif

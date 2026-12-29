// SPDX-License-Identifier: BSD-2-Clause-Patent
#ifndef INFINITI_APSS_RESIDENCY_H
#define INFINITI_APSS_RESIDENCY_H

#include <stdint.h>

namespace infiniti_apss {

// Stock SM8850 qcom_stats.c: global SMEM item 631, struct sleep_stats.
// The firmware record has no sequence word. Compare two bounded sets of aligned
// 32-bit reads, and use only completed, monotonic records for residency deltas.
constexpr uint16_t kSmemItem = 631u;
constexpr uint32_t kRecordWords = 8u;
constexpr uint32_t kRecordBytes = kRecordWords * sizeof(uint32_t);

struct Record {
    uint32_t type;
    uint32_t count;
    uint64_t entered;
    uint64_t exited;
    uint64_t accumulated;
};

enum class Status {
    Unavailable,
    Unstable,
    Invalid,
    Uninitialized,
    InProgress,
    Baseline,
    Unchanged,
    Advanced,
    Discontinuity,
};

struct Observation {
    Status status;
    Record record;
    uint32_t countDelta;
    uint64_t tickDelta;
};

static inline bool same(const Record &a, const Record &b)
{
    return a.type == b.type && a.count == b.count && a.entered == b.entered &&
           a.exited == b.exited && a.accumulated == b.accumulated;
}

static inline uint64_t wordPair(const uint32_t *words)
{
    return (static_cast<uint64_t>(words[1]) << 32) | words[0];
}

struct Tracker {
    bool hasBaseline = false;
    Record completed{};

    template<typename ReadWord>
    Observation sample(ReadWord read, uint32_t bytes)
    {
        if (bytes < kRecordBytes) return {Status::Invalid, {}, 0u, 0u};

        uint32_t first[kRecordWords];
        for (uint32_t i = 0u; i < kRecordWords; ++i) first[i] = read(i);
        for (uint32_t i = 0u; i < kRecordWords; ++i) {
            if (read(i) != first[i]) return {Status::Unstable, {}, 0u, 0u};
        }

        const Record current{
            first[0], first[1], wordPair(first + 2u), wordPair(first + 4u), wordPair(first + 6u),
        };
        if (current.count == 0u && current.entered == 0u && current.exited == 0u &&
            current.accumulated == 0u) {
            return {Status::Uninitialized, current, 0u, 0u};
        }
        // The stock driver interprets entered > exited as a sleep in progress.
        if (current.entered > current.exited) {
            return {Status::InProgress, current, 0u, 0u};
        }
        if (current.count == 0u || current.entered == 0u || current.exited == current.entered ||
            current.accumulated < current.exited - current.entered) {
            return {Status::Invalid, current, 0u, 0u};
        }
        if (!hasBaseline) {
            completed = current;
            hasBaseline = true;
            return {Status::Baseline, current, 0u, 0u};
        }
        if (same(current, completed)) return {Status::Unchanged, current, 0u, 0u};
        if (current.type != completed.type || current.count <= completed.count ||
            current.entered < completed.exited || current.exited <= completed.exited ||
            current.accumulated <= completed.accumulated) {
            return {Status::Discontinuity, current, 0u, 0u};
        }
        const uint32_t count = current.count - completed.count;
        const uint64_t ticks = current.accumulated - completed.accumulated;
        // All completed intervals are disjoint and lie between these exits.
        // With just one new completion the latest interval is the entire delta.
        // A stable double-read alone cannot rule out a partial firmware update.
        const uint64_t last = current.exited - current.entered;
        if (ticks < last || ticks > current.exited - completed.exited ||
            (count == 1u && ticks != last)) {
            return {Status::Discontinuity, current, 0u, 0u};
        }
        completed = current;
        return {Status::Advanced, current, count, ticks};
    }
};

static inline const char *statusName(Status status)
{
    switch (status) {
        case Status::Unavailable: return "unavailable";
        case Status::Unstable: return "unstable";
        case Status::Invalid: return "invalid";
        case Status::Uninitialized: return "uninitialized";
        case Status::InProgress: return "in-progress";
        case Status::Baseline: return "baseline";
        case Status::Unchanged: return "unchanged";
        case Status::Advanced: return "advanced";
        case Status::Discontinuity: return "discontinuity";
    }
    return "unknown";
}

} // namespace infiniti_apss
#endif

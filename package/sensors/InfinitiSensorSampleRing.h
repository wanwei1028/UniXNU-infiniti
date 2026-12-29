/* SPDX-License-Identifier: BSD-2-Clause-Patent */
#ifndef INFINITI_SENSOR_SAMPLE_RING_H
#define INFINITI_SENSOR_SAMPLE_RING_H

#include "InfinitiSensorSamples.h"

namespace infiniti_sensors {

constexpr uint32_t kSeqRingSize = 128U;

struct SeqRing {
    infiniti_imu_sample buf[kSeqRingSize];
    uint64_t head;
    uint64_t freshHead;
    uint32_t dropped;

    void updateClients(bool wasActive, bool isActive)
    {
        if (!isActive) freshHead = 0ULL;
        else if (!wasActive) freshHead = head;
    }
};

inline void pushSeqLocked(SeqRing &ring, uint64_t ts, int32_t v0, int32_t v1, int32_t v2, int32_t acc)
{
    ring.buf[ring.head & (kSeqRingSize - 1U)] = {ts, v0, v1, v2, acc};
    ring.head++;
}

inline void copySeqBatchLocked(SeqRing &ring, infiniti_imu_batch &batch)
{
    const uint64_t head = ring.head;
    const uint64_t oldest = head > kSeqRingSize ? head - kSeqRingSize : 0ULL;
    const uint64_t first = ring.freshHead > oldest ? ring.freshHead : oldest;
    uint64_t start = batch.since_seq;
    if (start == 0ULL || start > head) {
        // A new cursor sees at most the latest batch of this acquisition.
        start = head - first > INFINITI_SNS_BATCH_MAX ? head - INFINITI_SNS_BATCH_MAX : first;
    } else {
        if (start < ring.freshHead) start = ring.freshHead;
        if (start < oldest) {
            ring.dropped += static_cast<uint32_t>(oldest - start);
            start = oldest;
        }
    }
    const uint64_t available = head - start;
    batch.count = available > INFINITI_SNS_BATCH_MAX ? INFINITI_SNS_BATCH_MAX : static_cast<uint32_t>(available);
    batch.since_seq = start + batch.count;
    batch.dropped = ring.dropped;
    for (uint32_t i = 0U; i < batch.count; ++i) {
        batch.samples[i] = ring.buf[(start + i) & (kSeqRingSize - 1U)];
    }
}

} // namespace infiniti_sensors

#endif

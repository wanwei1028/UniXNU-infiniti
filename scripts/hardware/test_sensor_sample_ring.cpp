/* SPDX-License-Identifier: BSD-2-Clause-Patent */
#include "InfinitiSensorSampleRing.h"
#include <cassert>
#include <cstdio>

using infiniti_sensors::kSeqRingSize;
using infiniti_sensors::SeqRing;

static void pushThrough(SeqRing &ring, uint64_t timestamp)
{
    while (ring.head < timestamp) {
        const uint64_t next = ring.head + 1;
        pushSeqLocked(ring, next, static_cast<int32_t>(next), 0, 0, 0);
    }
}

int main()
{
    SeqRing ring{};
    pushThrough(ring, 40);
    ring.updateClients(false, true);
    infiniti_imu_batch first{};
    copySeqBatchLocked(ring, first);
    assert(first.count == 0 && first.since_seq == 40 && first.dropped == 0);

    pushThrough(ring, 43);
    ring.updateClients(true, true);
    copySeqBatchLocked(ring, first);
    assert(first.count == 3 && first.since_seq == 43 && first.dropped == 0);
    for (uint32_t i = 0; i < first.count; ++i) {
        assert(first.samples[i].timestamp_abs == 41 + i);
    }
    infiniti_imu_batch second{};
    copySeqBatchLocked(ring, second);
    assert(second.count == 3 && second.samples[0].timestamp_abs == 41);

    ring.updateClients(true, false);
    infiniti_imu_batch diagnostic{};
    copySeqBatchLocked(ring, diagnostic);
    assert(diagnostic.count == INFINITI_SNS_BATCH_MAX && diagnostic.since_seq == 43);

    pushThrough(ring, 50);
    ring.updateClients(false, true);
    pushThrough(ring, 51);
    copySeqBatchLocked(ring, first);
    assert(first.count == 1 && first.since_seq == 51 && first.dropped == 0);
    assert(first.samples[0].timestamp_abs == 51 && first.samples[0].v0 == 51);

    pushThrough(ring, 55 + kSeqRingSize);
    copySeqBatchLocked(ring, first);
    assert(first.count == INFINITI_SNS_BATCH_MAX && first.dropped == 4);
    assert(first.samples[0].timestamp_abs == 56 && first.since_seq == 55 + INFINITI_SNS_BATCH_MAX);
    std::puts("PASS IMU reacquisition boundaries, overlapping clients, diagnostics and ring wrap");
}

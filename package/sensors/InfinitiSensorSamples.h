// SPDX-License-Identifier: BSD-2-Clause-Patent
// Sample and batch data shared by the portable sensor ring.
#pragma once
#include <stdint.h>

#define INFINITI_SNS_BATCH_MAX          32U

typedef struct infiniti_imu_sample {
    uint64_t timestamp_abs;
    int32_t  v0;
    int32_t  v1;
    int32_t  v2;
    int32_t  accuracy;
} infiniti_imu_sample;

typedef struct infiniti_imu_batch {
    uint64_t since_seq;
    uint32_t count;
    uint32_t dropped;
    infiniti_imu_sample samples[INFINITI_SNS_BATCH_MAX];
} infiniti_imu_batch;

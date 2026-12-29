// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "Sm8850Irq.h"

extern "C" int32_t native_infiniti_gpu_irq_attach(uintptr_t gx, uintptr_t gmuItcm, uintptr_t smmu,
    sm8850gpu::GpuIrqCallback callback, void *cookie);
extern "C" bool native_infiniti_gpu_irq_snapshot(sm8850gpu::IrqSource, sm8850gpu::IrqRecord *);

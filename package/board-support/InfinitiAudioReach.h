/* SPDX-License-Identifier: BSD-2-Clause-Patent */
#pragma once
#include "Sm8850Gpr.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Populates default PLK110 Primary MI2S speaker sink config (LPAIF, PRIMARY, SD0, internal WS). */
void sm8850_ar_default_speaker_i2s_cfg(Sm8850ArI2sCfg *cfg);

/* Populates default PLK110 WCD939x mic capture config (LPAIF_VA or LPAIF_RXTX). */
void sm8850_ar_default_mic_dma_cfg(Sm8850ArCodecDmaCfg *cfg, uint32_t lpaif_type,
                                   uint32_t intf_idx, uint32_t channel_mask);

#ifdef __cplusplus
}
#endif

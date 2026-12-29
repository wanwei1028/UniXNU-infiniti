/* SPDX-License-Identifier: BSD-2-Clause-Patent */
#include "InfinitiAudioReach.h"

/* ---- Defaults ---------------------------------------------------------- */

void sm8850_ar_default_speaker_i2s_cfg(Sm8850ArI2sCfg *cfg)
{
    if (!cfg) return;
    cfg->lpaif_type = SM8850_AR_LPAIF_TYPE_LPAIF;
    cfg->intf_idx = SM8850_AR_I2S_INTF_PRIMARY;
    cfg->sd_line_idx = SM8850_AR_I2S_SD0;
    cfg->ws_src = SM8850_AR_I2S_WS_INTERNAL;
}

void sm8850_ar_default_mic_dma_cfg(Sm8850ArCodecDmaCfg *cfg, uint32_t lpaif_type,
                                   uint32_t intf_idx, uint32_t channel_mask)
{
    if (!cfg) return;
    cfg->lpaif_type = lpaif_type;
    cfg->intf_idx = intf_idx;
    cfg->channel_mask = channel_mask ? channel_mask : 1u;
    cfg->power_mode = 0u;
}

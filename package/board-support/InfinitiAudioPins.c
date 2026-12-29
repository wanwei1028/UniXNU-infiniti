/* SPDX-License-Identifier: BSD-2-Clause-Patent */
#include "InfinitiAudioPins.h"

int
sm8850_tlmm_config_pri_mi2s_pins(const Sm8850Mmio *sck_pin, const Sm8850Mmio *data0_pin,
                                 const Sm8850Mmio *data1_pin, const Sm8850Mmio *ws_pin,
                                 Sm8850TlmmSavedPin saved[4])
{
    if (!sck_pin || !data0_pin || !data1_pin || !ws_pin) {
        return SM8850_I2C_ERR_INVAL;
    }
    /* Verified from PLK110 fdt.dtb + infiniti-24831-audio-canoe-overlay.dtsi:
     * GPIO122 (SCK), GPIO123 (DATA0), GPIO125 (WS): func=1, 4mA, bias-disable
     * GPIO124 (DATA1):                              func=1, 4mA, bias-pull-down */
    const Sm8850Mmio *pins[4] = { sck_pin, data0_pin, data1_pin, ws_pin };
    const uint8_t pulls[4] = {
        SM8850_TLMM_PULL_NONE,
        SM8850_TLMM_PULL_NONE,
        SM8850_TLMM_PULL_DOWN,
        SM8850_TLMM_PULL_NONE,
    };
    for (unsigned i = 0U; i < 4U; ++i) {
        int rc = sm8850_tlmm_config_mux(pins[i], SM8850_PLK110_FUNC_PRI_MI2S,
                                        SM8850_TLMM_DRV_4MA, pulls[i], false,
                                        saved ? &saved[i] : NULL);
        if (rc != SM8850_I2C_OK) {
            return rc;
        }
    }
    return SM8850_I2C_OK;
}

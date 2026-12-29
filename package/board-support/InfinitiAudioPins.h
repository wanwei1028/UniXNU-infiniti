/* SPDX-License-Identifier: BSD-2-Clause-Patent */
#pragma once
#include "Sm8850GeniI2c.h"

/* Verified PLK110 TLMM GPIO numbers & mux functions (fdt.dtb + pinctrl-kaanapali) */
#define SM8850_PLK110_GPIO_I2C0_SDA     80U
#define SM8850_PLK110_GPIO_I2C0_SCL     83U
#define SM8850_PLK110_FUNC_QUP1_SE0     1U

#define SM8850_PLK110_GPIO_AMP0_RST     2U
#define SM8850_PLK110_GPIO_AMP1_RST     160U
#define SM8850_PLK110_GPIO_WCD_RST      161U

#define SM8850_PLK110_GPIO_I2S0_SCK     122U
#define SM8850_PLK110_GPIO_I2S0_DATA0   123U
#define SM8850_PLK110_GPIO_I2S0_DATA1   124U
#define SM8850_PLK110_GPIO_I2S0_WS      125U
#define SM8850_PLK110_FUNC_PRI_MI2S     1U

#ifdef __cplusplus
extern "C" {
#endif

int  sm8850_tlmm_config_pri_mi2s_pins(const Sm8850Mmio *sck_pin, const Sm8850Mmio *data0_pin,
                                      const Sm8850Mmio *data1_pin, const Sm8850Mmio *ws_pin,
                                      Sm8850TlmmSavedPin saved[4]);

#ifdef __cplusplus
}
#endif

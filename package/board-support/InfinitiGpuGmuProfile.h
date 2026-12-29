// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "Sm8850GmuProtocol.h"

namespace sm8850gpu {
// PLK110 bin 0xfc operating points and bandwidth votes from the board device tree.
inline constexpr Opp gxBinFc[gxEntries] = {{0,0}, {160000,0x32}, {191000,0x33}, {222000,0x34},
    {282000,0x36}, {342000,0x38}, {382000,0x3c}, {422000,0x40}, {461000,0x4c},
    {500000,0x50}, {578000,0x80}, {646000,0x90}, {726000,0xc0}, {826000,0xe0},
    {902000,0x100}, {1000000,0x180}, {1050000,0x1a0}, {1100000,0x1b0}, {1200000,0x1c0}};
inline constexpr Opp gmuOpp[gmuEntries] = {{0,0}, {475000,0x38}, {575000,0x40}, {700000,0x80}, {750000,0x100}};
inline constexpr DdrTable ddrKbps = {0,0x209a8e,0x50a524,0x5caf6a,0x65ce03,0x7cb163,
    0xa3140c,0xbdf5c2,0xdbb3e5,0xfbc520,0x11ce903,0x13ddf1f};
inline constexpr uint32_t acvThresholdKbps = 10687500;
}

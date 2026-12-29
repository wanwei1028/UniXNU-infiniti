// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdint.h>

namespace infiniti_pdp {
// Fixed PLK110 DT qcom,pdp-scmi. Synchronous A2P commands use the TX slot
// (+0x100); the P2A RX slot (+0x000) is recorded for diagnostics only because
// SM8850 firmware may set vendor flag bits (e.g. bit 16) on the async RX slot.
constexpr uint64_t base = 0x81f08000ULL;
constexpr unsigned bytes = 0x200;
constexpr unsigned rx = 0, tx = 0x100;
constexpr unsigned status = 4, flags = 16;
static_assert(tx + 128 <= bytes && flags + 4 <= 128);
inline bool mapped(uint64_t physical, uint64_t logicalLength, uintptr_t address)
{
    return physical == base && logicalLength == bytes && address && !(address & 3) &&
        address <= UINTPTR_MAX - (bytes - 1);
}
struct Sample {
    uint32_t rxStatus, txStatus, rxFlags, txFlags;
};
enum class State { Stable, Changed, Reserved };
constexpr bool txValid(Sample s)
{
    return !(s.txStatus & ~3u) && !(s.txFlags & ~1u);
}
constexpr bool rxValid(Sample s)
{
    return !(s.rxStatus & ~3u) && !(s.rxFlags & ~1u);
}
constexpr bool txFree(Sample s)
{
    return s.txStatus == 1u && !(s.txFlags & ~1u);
}
constexpr bool valid(Sample s)
{
    return txValid(s);
}
constexpr State compare(Sample a, Sample b)
{
    if (!txValid(a) || !txValid(b)) return State::Reserved;
    if (a.txStatus != b.txStatus || a.txFlags != b.txFlags) return State::Changed;
    return State::Stable;
}
template<class Load>
Sample sample(Load read)
{
    // Only the four existing status/flag words. No header, token or data.
    return {read(rx + status), read(tx + status), read(rx + flags), read(tx + flags)};
}
} // namespace infiniti_pdp

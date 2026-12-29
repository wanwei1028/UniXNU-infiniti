// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "../System/TextureSlices.hpp"

using xmetal::driver::LinearSliceLayout;
constexpr auto limit = std::numeric_limits<std::size_t>::max();
constexpr auto faces = LinearSliceLayout::measure(64, 8);
static_assert(faces.stride == 4096);
static_assert(faces.contains(6 * 4096, 0, 0, 6));
static_assert(faces.contains(7 * 4096, 4096, 5, 1));
static_assert(!faces.contains(6 * 4096, 0, 6, 1));
static_assert(!faces.contains(6 * 4096 - 1, 0, 5, 1));
static_assert(!faces.contains(6 * 4096, 4096, 5, 1));
static_assert(!faces.contains(6 * 4096, 0, 5, 2));
static_assert(!faces.contains(6 * 4096, 0, 5, 0));
static_assert(!faces.contains(6 * 4096, limit, 0, 1));
static_assert(!faces.contains(limit, 0, limit, 1));
static_assert(!faces.contains(limit, 0, 1, limit));
static_assert(LinearSliceLayout::measure(1024, 5).stride == 8192);
static_assert(!LinearSliceLayout::measure(0, 8).stride);
static_assert(!LinearSliceLayout::measure(64, 0).stride);
static_assert(!LinearSliceLayout::measure(64, limit).stride);
static_assert(!LinearSliceLayout::measure(limit, 4).stride);
static_assert(LinearSliceLayout::measure((limit - 4095) / 4, 4).stride == limit - 4095);
static_assert(!LinearSliceLayout::measure((limit - 4095) / 4 + 1, 4).stride);

int main() {}

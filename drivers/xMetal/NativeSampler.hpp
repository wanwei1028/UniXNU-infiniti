// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "xMetalSampler.h"
#include "A840SampledFragment.hpp"

namespace xmetal::driver {
// Extract into a value owned by the recorded draw. Never retain an external
// descriptor or store a mutable slot in the sampler. The caller checks the
// shader's declared sampler index and keeps the owning device alive.
[[nodiscard]] bool fragmentSampler(xMetalDevice *device, xMetalSamplerState *state, NSUInteger index,
                                   sm8850gpu::draw::FragmentSampler &out) noexcept;

// A missing texel contributes a positive value to the R8 hole mask.
// Min-reduction can erase that contribution. A nonzero border can invent
// it, and cubic kernels can cancel it with a negative weight.
inline bool validSparseSampler(const sm8850gpu::draw::FragmentSampler &s)
{
    using namespace sm8850gpu::draw;
    return !s.compare && s.reductionMode!=SampleReduction::Minimum &&
           s.minFilter!=SampleFilter::Cubic && s.magFilter!=SampleFilter::Cubic &&
           (s.borderColor!=SampleBorderColor::OpaqueWhite ||
            (s.s!=SampleWrap::ClampToZero && s.t!=SampleWrap::ClampToZero && s.r!=SampleWrap::ClampToZero));
}
}

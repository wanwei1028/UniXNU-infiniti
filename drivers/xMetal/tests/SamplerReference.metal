// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;

// Apple-only reference. Samples are away from texel boundaries and use
// exact binary coordinates. The two footprints exercise magnification and
// minification independently on a one-level texture.
kernel void samplerGrid(texture2d<float> image [[texture(0)]],
                        sampler binding [[sampler(15)]],
                        device float4 *output [[buffer(0)]],
                        uint tid [[thread_position_in_grid]])
{
    int2 cell = int2(tid % 12, (tid / 12) % 12) - 4;
    float2 uv = (float2(cell) + 0.75f) * 0.25f;
    float d = tid < 144 ? 0.0625f : 0.75f;
    output[tid] = image.sample(binding, uv, gradient2d(float2(d,0),float2(0,d)));
}

// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;
extern "C" float airVisible(float);
kernel void preloadedKernel(device const float *x [[buffer(0)]],device float *y [[buffer(1)]],
                            uint i [[thread_position_in_grid]]) { y[i]=airVisible(x[i]); }
fragment float4 preloadedFragment(float4 p [[position]]) { return float4(airVisible(p.y)); }

// These are two distinct reference mechanisms. Resolve scaleValue via a
// static MTL4FunctionDescriptor and airVisible via the preloaded dylib.
[[visible]] float scaleValue(float);
kernel void mixedKernel(device const float *x [[buffer(0)]], device float *y [[buffer(1)]],
                       uint i [[thread_position_in_grid]])
{
    y[i]=scaleValue(airVisible(x[i]));
}
fragment float4 mixedFragment(float4 p [[position]])
{
    return float4(scaleValue(airVisible(p.y))/64.0f);
}

struct LinkedAttributes {
    float4 clip [[attribute(0)]];
    float4 color [[attribute(1)]];
};
struct LinkedVarying {
    float4 clip [[position]];
    float4 color;
};
vertex LinkedVarying preloadedVertex(LinkedAttributes v [[stage_in]])
{
    return { v.clip, float4(airVisible(v.color.x)) };
}
vertex LinkedVarying mixedVertex(LinkedAttributes v [[stage_in]])
{
    return { v.clip, float4(scaleValue(airVisible(v.color.x))) };
}
fragment float4 linkedEcho(LinkedVarying v [[stage_in]])
{
    return v.color/64.0f;
}
fragment float4 linkedTint(LinkedVarying v [[stage_in]])
{
    return float4(airVisible(v.color.x)/64.0f);
}

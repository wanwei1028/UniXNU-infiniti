// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;
using Callback = float(float);
[[visible]] float incrementValue(float x) { return x+1; }
[[visible]] float scaleValue(float x) { return x*4; }
[[visible]] float differentArity(float x, float y) { return x*y; }

kernel void invokeRuntime(device const float *x [[buffer(0)]], device float *y [[buffer(1)]],
                          visible_function_table<Callback> funcs [[buffer(2)]],
                          uint i [[thread_position_in_grid]])
{
    y[i]=funcs[i&1](x[i]);
}

fragment float4 shadeRuntime(float4 p [[position]], visible_function_table<Callback> funcs [[buffer(2)]])
{
    return float4(funcs[uint(p.x)&1](p.y));
}

struct RuntimeIn { float4 position [[attribute(0)]], control [[attribute(1)]]; };
struct RuntimeOut { float4 position [[position]]; float value; };
vertex RuntimeOut vertexRuntime(RuntimeIn v [[stage_in]], visible_function_table<Callback> funcs [[buffer(2)]])
{
    return {v.position, funcs[uint(v.control.x)&1](v.control.y)*0.25f};
}
fragment float4 pixelRuntime(RuntimeOut v [[stage_in]], visible_function_table<Callback> funcs [[buffer(2)]])
{
    return float4(v.value, funcs[uint(v.position.x)&1](0.5f)*0.25f, 0.0f, 1.0f);
}

// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;

kernel void matrixSample(texture2d<float> t [[texture(0)]], device float4 *out [[buffer(0)]],
                         uint2 xy [[thread_position_in_grid]])
{
    constexpr sampler nearest(coord::normalized, address::clamp_to_edge, filter::nearest);
    out[xy.x] = t.sample(nearest, (float2(xy) + 0.5f) / 64.0f, level(0.0f));
}

kernel void matrixReadUint(texture2d<uint, access::read> t [[texture(0)]],
                           device uint4 *out [[buffer(0)]], uint2 xy [[thread_position_in_grid]])
{
    out[xy.x] = t.read(xy);
}

kernel void matrixWrite(texture2d<float, access::write> t [[texture(0)]],
                        device const float4 *in [[buffer(0)]], uint2 xy [[thread_position_in_grid]])
{
    t.write(in[xy.x], xy);
}

kernel void matrixWriteU16(texture2d<ushort, access::write> t [[texture(0)]],
                           device const uint4 *in [[buffer(0)]], uint2 xy [[thread_position_in_grid]])
{
    t.write(ushort4(in[xy.x]), xy);
}

kernel void matrixReadWrite(texture2d<float, access::read_write> t [[texture(0)]],
                            device const float4 *in [[buffer(0)]], uint2 xy [[thread_position_in_grid]])
{
    t.write(t.read(xy) + in[xy.x], xy);
}

kernel void matrixBufferPair(texture_buffer<float, access::read> src [[texture(0)]],
                             texture_buffer<float, access::write> dst [[texture(1)]],
                             uint x [[thread_position_in_grid]])
{
    dst.write(src.read(x).zyxw, x);
}

kernel void matrixSampleArray(texture2d_array<float> t [[texture(0)]], device float4 *out [[buffer(0)]],
                              uint2 xy [[thread_position_in_grid]])
{
    constexpr sampler nearest(coord::normalized, address::clamp_to_edge, filter::nearest);
    out[xy.x] = t.sample(nearest, (float2(xy) + 0.5f) / 64.0f, 1, level(0.0f));
}

kernel void matrixSampleVolume(texture3d<float> t [[texture(0)]], device float4 *out [[buffer(0)]],
                               uint2 xy [[thread_position_in_grid]])
{
    constexpr sampler nearest(coord::normalized, address::clamp_to_edge, filter::nearest);
    out[xy.x] = t.sample(nearest, float3((float2(xy) + 0.5f) / 64.0f, 0.75f), level(0.0f));
}

vertex float4 matrixVertex(uint i [[vertex_id]])
{
    return float4(float2(i & 1, i >> 1) * 2.0f - 1.0f, 0.0f, 1.0f);
}

fragment float4 matrixColor() { return float4(0.125f, 0.5f, 0.75f, 1.0f); }
fragment uint2 matrixUintColor(float4 p [[position]], texture2d<uint, access::read> t [[texture(0)]])
{
    return t.read(uint2(p.xy)).xy;
}

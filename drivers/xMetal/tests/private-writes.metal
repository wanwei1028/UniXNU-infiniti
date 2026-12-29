// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;

kernel void copyColor(texture2d<float,access::read> src [[texture(0)]],
                      texture2d<float,access::write> dst [[texture(1)]],
                      uint2 p [[thread_position_in_grid]])
{
    dst.write(src.read(p),p);
}

kernel void writeColor(texture2d<float,access::write> dst [[texture(0)]],
                       constant float4 &color [[buffer(0)]], uint2 p [[thread_position_in_grid]])
{
    dst.write(color,p);
}

kernel void updateColor(texture2d<float,access::read_write> dst [[texture(0)]],
                        uint2 p [[thread_position_in_grid]])
{
    dst.write(dst.read(p)*float4(0.5f,1,1,1),p);
}

kernel void sampleColor(texture2d<float> src [[texture(0)]], device float4 *values [[buffer(0)]],
                        uint2 p [[thread_position_in_grid]])
{
    constexpr sampler s(coord::pixel,filter::nearest,address::clamp_to_edge);
    values[p.y*src.get_width()+p.x]=src.sample(s,float2(p)+0.5f);
}

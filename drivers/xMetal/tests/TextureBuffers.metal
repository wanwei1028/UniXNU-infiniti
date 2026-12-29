// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;
kernel void tint(texture_buffer<float,access::read> source [[texture(0)]],
                 texture_buffer<float,access::write> image [[texture(1)]],
                 uint i [[thread_position_in_grid]])
{
   image.write(source.read(i).zyxw,i);
}

struct Line { float4 p [[position]]; float x; };

vertex Line lineVertex(uint i [[vertex_id]])
{
    return {float4(float2(i&1,i>>1)*2.0f-1.0f,0,1),float(i&1)*64.f};
}

fragment float4 lineRead(texture1d<ushort,access::read> table [[texture(0)]],Line p [[stage_in]])
{
    return float4(float(table.read(table.get_width()-1-uint(p.x)).r)/65535.0f,0,0,1);
}

fragment float4 lineRead32(texture1d<uint,access::read> table [[texture(0)]],Line p [[stage_in]])
{
    return float4(float(table.read(ushort(p.x)).r)/65535.0f,0,0,1);
}

fragment float4 read565(texture2d<float,access::read> table [[texture(0)]],Line p [[stage_in]])
{
    return table.read(uint2(uint(p.x),0));
}

fragment float4 sample565(texture2d<float> table [[texture(0)]],Line p [[stage_in]])
{
    constexpr sampler linearSampler(coord::normalized,filter::linear,address::clamp_to_edge);
    return table.sample(linearSampler,float2(p.x+0.5f,0.5f)/256.0f);
}

// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;

struct ProbeVertex {
    float4 position [[position]];
    float2 uv;
};

vertex ProbeVertex cube_probe_vertex(uint id [[vertex_id]])
{
    const float2 p=float2(id==1 ? 3.0 : -1.0,id==2 ? 3.0 : -1.0);
    return {float4(p,0.0,1.0),p};
}

static float3 cubeDirection(uint face)
{
    // Every direction addresses texel (1,5), not a face seam.
    switch (face) {
    case 0: return float3(1.0, -0.375, 0.625);
    case 1: return float3(-1.0, -0.375, -0.625);
    case 2: return float3(-0.625, 1.0, 0.375);
    case 3: return float3(-0.625, -1.0, -0.375);
    case 4: return float3(-0.625, -0.375, 1.0);
    default: return float3(0.625, -0.375, -1.0);
    }
}

fragment float4 cube_probe_fragment(float4 position [[position]], texturecube<float> cube [[texture(0)]])
{
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::nearest);
    return cube.sample(s, cubeDirection(uint(position.x)));
}

fragment half4 cube_array_probe_fragment(float4 position [[position]], texturecube_array<half> cube [[texture(0)]])
{
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::nearest);
    return cube.sample(s,cubeDirection(uint(position.x)),1,level(0));
}

fragment float4 cube_query_probe_fragment(texturecube_array<float> cube [[texture(0)]], sampler s [[sampler(0)]])
{
    return cube.sample(s,float3(1,0,0),0,bias(0.125f))+float4(cube.get_width(),cube.get_array_size(),0,0);
}

fragment float4 cube_face_probe_fragment(texture2d<float> face [[texture(0)]])
{
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::nearest);
    return face.sample(s,float2(0.1875f,0.6875f));
}

kernel void private_cube_probe(texturecube<float> src [[texture(0)]],
                               texturecube<float,access::read> faces [[texture(1)]],
                               texturecube<float,access::write> dst [[texture(2)]],
                               texture2d<float,access::read> last [[texture(3)]],
                               texture2d<float,access::write> outFace [[texture(4)]],
                               uint face [[thread_position_in_grid]])
{
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::nearest);
    float value=src.sample(s,cubeDirection(face),level(0)).x+faces.read(uint2(0),face).x+last.read(uint2(0)).x;
    dst.write(float4(value),uint2(0),face);
    outFace.write(float4(value),uint2(face,0));
}

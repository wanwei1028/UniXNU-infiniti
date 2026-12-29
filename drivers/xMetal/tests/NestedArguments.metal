// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;

struct Textures {
    texture2d<float> diffuse [[id(3)]];
    sampler state [[id(9)]];
};
struct Material {
    uint tag [[id(2)]];
    device Textures *textures [[id(5)]];
};
kernel void nestedSample(device Material &m [[buffer(3)]],
                         device float4 *out [[buffer(0)]],uint i [[thread_position_in_grid]])
{
    out[i]=m.textures->diffuse.sample(m.textures->state,float2(0.5f),level(0));
}
struct ReadonlyMaterial {device const Textures *textures;};
kernel void nestedConst(constant ReadonlyMaterial &m [[buffer(1)]],
                         device float4 *out [[buffer(0)]],uint i [[thread_position_in_grid]])
{
    out[i]=m.textures->diffuse.sample(m.textures->state,float2(0.5f),level(0));
}
struct Layers {
    array<texture2d<float>,3> color [[id(4)]];
    array<sampler,2> states [[id(11)]];
};
struct LayerMaterial {device Layers *textures;};
kernel void nestedLayers(device LayerMaterial &m [[buffer(1)]],
                         device float4 *out [[buffer(0)]],uint i [[thread_position_in_grid]])
{
    out[i]=m.textures->color[i%3].sample(m.textures->states[i&1],float2(0.5f),level(0));
}
struct PairMaterial {device Textures *first; device Textures *second;};
kernel void nestedPair(device PairMaterial &m [[buffer(1)]],
                       device float4 *out [[buffer(0)]],uint i [[thread_position_in_grid]])
{
    out[i]=m.first->diffuse.sample(m.first->state,float2(0.5f),level(0))+
           m.second->diffuse.sample(m.second->state,float2(0.5f),level(0));
}
struct ImageTarget { texture2d<float,access::write> target; };
struct OutputMaterial { device ImageTarget *images; };
kernel void nestedWrite(device OutputMaterial &m [[buffer(1)]],uint i [[thread_position_in_grid]])
{
    m.images->target.write(float4(1),uint2(i,0));
}

kernel void nestedWriteConst(constant OutputMaterial &m [[buffer(4)]],
                             device float4 *out [[buffer(0)]],uint i [[thread_position_in_grid]])
{
    m.images->target.write(float4(0,1,0,1),uint2(i,0));
    out[i]=float4(i);
}
kernel void nestedWriteOffset(constant OutputMaterial &m [[buffer(4)]],uint i [[thread_position_in_grid]])
{
    m.images[1].target.write(float4(1),uint2(i,0));
}
struct MutableImage { texture2d<float,access::write> target; uint marker; };
struct MutableOutput { device MutableImage *images; };
kernel void nestedWriteField(constant MutableOutput &m [[buffer(4)]],uint i [[thread_position_in_grid]])
{
    m.images->target.write(float4(1),uint2(i,0));
    if (!i) m.images->marker=1;
}

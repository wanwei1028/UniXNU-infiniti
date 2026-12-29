// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;

struct Pixel { float4 position [[position]]; float4 color; };
inline float4 position(uint id) {
    return float4(float2((id<<1)&2,id&2)*float2(2,-2)+float2(-1,1),0,1);
}
vertex Pixel materialBase(uint id [[vertex_id]]) { return {position(id),float4(1)}; }
fragment float4 materialColor(Pixel p [[stage_in]]) { return p.color; }

struct Textures { texture2d<float> diffuse [[id(3)]]; sampler state [[id(9)]]; };
struct Material { uint tag [[id(2)]]; device Textures *textures [[id(5)]]; };
struct ConstMaterial { device const Textures *textures [[id(5)]]; };
struct Pair { device Textures *first [[id(2)]]; device Textures *second [[id(5)]]; };
fragment float4 materialSample(Pixel p [[stage_in]],device Material &m [[buffer(4)]]) {
    return p.color*m.textures->diffuse.sample(m.textures->state,float2(0.375f));
}
fragment float4 materialPair(Pixel p [[stage_in]],constant Pair &m [[buffer(4)]]) {
    return p.color*(m.first->diffuse.sample(m.first->state,float2(0.375f))+
                    m.second->diffuse.sample(m.second->state,float2(0.375f)))*0.5f;
}
vertex Pixel materialSampleVertex(uint id [[vertex_id]],constant ConstMaterial &m [[buffer(4)]]) {
    return {position(id),m.textures->diffuse.sample(m.textures->state,float2(0.375f),level(0))};
}
struct Layers { array<texture2d<float>,2> colors [[id(3)]]; array<sampler,2> states [[id(9)]]; };
struct LayerMaterial { device Layers *textures [[id(5)]]; };
fragment float4 materialLayers(Pixel p [[stage_in]],constant LayerMaterial &m [[buffer(4)]]) {
    return p.color*m.textures->colors[uint(p.position.x)&1].sample(
        m.textures->states[uint(p.position.y)&1],float2(0.375f));
}
vertex Pixel materialLayersVertex(uint id [[vertex_id]],uint j [[instance_id]],constant LayerMaterial &m [[buffer(4)]]) {
    return {position(id),m.textures->colors[j&1].sample(m.textures->states[(j>>1)&1],float2(0.375f),level(0))};
}
struct Grid { array<texture2d<float>,32> colors [[id(3)]]; array<sampler,17> states [[id(35)]]; };
struct GridMaterial { device Grid *textures [[id(5)]]; };
fragment float4 materialGrid(Pixel p [[stage_in]],constant GridMaterial &m [[buffer(4)]]) {
    return p.color*m.textures->colors[uint(p.position.x)&31].sample(
        m.textures->states[uint(p.position.y)%17],float2(0.375f));
}
vertex Pixel materialGridVertex(uint id [[vertex_id]],uint j [[instance_id]],constant GridMaterial &m [[buffer(4)]]) {
    return {position(id),m.textures->colors[j&31].sample(m.textures->states[(j>>5)%17],float2(0.375f),level(0))};
}
struct Writable { texture2d<float,access::write> target; };
struct Destination { device Writable *textures; };
fragment float4 materialWrite(Pixel p [[stage_in]],constant Destination &m [[buffer(4)]]) {
    m.textures->target.write(float4(1),uint2(p.position.xy));
    return p.color;
}

vertex Pixel directImage(uint i [[vertex_id]],texture2d<float> t [[texture(5)]],sampler s [[sampler(3)]]) {
    return {position(i),t.sample(s,float2(0.375f),level(0))};
}
vertex Pixel directCube(uint i [[vertex_id]],texturecube<float> t [[texture(5)]],sampler s [[sampler(3)]]) {
    return {position(i),t.sample(s,float3(1,0,0),level(0))};
}
vertex Pixel directCubeArray(uint i [[vertex_id]],texturecube_array<float> t [[texture(5)]],sampler s [[sampler(3)]]) {
    return {position(i),t.sample(s,float3(1,0,0),1,level(0))};
}

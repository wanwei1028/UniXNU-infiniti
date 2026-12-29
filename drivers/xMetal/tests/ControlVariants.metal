// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;

struct Input { float4 position [[position]]; float4 tint; };
struct Config { float gain; uint mode; };
struct Vertex { float4 position [[attribute(0)]]; float4 tint [[attribute(1)]]; };

vertex Input panel(Vertex v [[stage_in]], constant float4x4 &m [[buffer(2)]])
{
    return {m * v.position, v.tint};
}

fragment float4 controlled(Input v [[stage_in]], constant uint &enable [[buffer(30)]],
                           constant Config &cfg [[buffer(7)]], constant float &bias [[buffer(19)]])
{
    if (!(enable & 1u)) return v.tint + bias;
    if (cfg.mode & 1u) return v.tint * cfg.gain;
    return v.tint + cfg.gain;
}

fragment float4 disabled(Input v [[stage_in]], constant float &bias [[buffer(19)]])
{
    return v.tint + bias;
}

fragment float4 evenMode(Input v [[stage_in]], constant Config &cfg [[buffer(7)]])
{
    return v.tint + cfg.gain;
}

fragment float4 oddMode(Input v [[stage_in]], constant Config &cfg [[buffer(7)]])
{
    return v.tint * cfg.gain;
}

fragment float4 selectImage(Input v [[stage_in]], constant uint &mode [[buffer(30)]],
                            texture2d<float> a [[texture(3)]], texture2d<float> b [[texture(4)]],
                            sampler s [[sampler(0)]])
{
    if (mode & 1u) return b.sample(s, v.tint.xy);
    return a.sample(s, v.tint.xy);
}

// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;
struct Sub { device float *vals [[id(1)]]; };
struct Args {
    device float *values [[id(2)]];
    array<texture2d<float>,2> tex [[id(4)]];
    sampler samp [[id(6)]];
    uint k [[id(9)]];
    float4 val [[id(11)]];
    constant Sub *sub [[id(12)]];
};
kernel void go(constant Args &args [[buffer(2)]],device float4 *dst [[buffer(0)]],
               uint i [[thread_position_in_grid]])
{
    dst[i]=args.tex[i%2].sample(args.samp,float2(i))+args.values[i]+args.val+args.k+args.sub->vals[i];
}
struct ArraySource {
    uint unused [[id(1)]];
    device uint *input [[id(4)]];
};
kernel void addIndirect(constant ArraySource &src [[buffer(0)]], device uint *dst [[buffer(1)]],
                        uint i [[thread_position_in_grid]])
{
    dst[i]=src.input[i]+3;
}

struct BranchLeaf {
    constant uint *src [[id(1)]];
    device float4 *dst [[id(4)]];
    uint index [[id(7)]];
};
struct Branches {
    array<constant BranchLeaf *,3> children [[id(3)]];
    uint first [[id(6)]];
};
struct BranchRoot { constant Branches *links [[id(1)]]; };
kernel void nestedBranches(constant BranchRoot &r [[buffer(1)]], uint i [[thread_position_in_grid]])
{
    auto leaf=r.links->children[r.links->first%3];
    leaf->dst[i]=leaf->src[leaf->index+i];
}

constant bool useExtra [[function_constant(26)]];
constant bool useBase=!useExtra;
struct Samples {
    texture2d<float> source [[id(1)]];
    texture2d<float> paired [[id(2)]];
    uint selector [[id(5)]];
};
struct Results {
    texture2d<float,access::write> dst [[id(1)]];
    texture2d<float,access::write> copy [[id(2)]];
};
struct Curves {
    texture1d<float> ramp [[id(7)]];
    texture3d<float> lut [[id(9)]];
};
kernel void selectBlocks(constant Samples &input [[buffer(1)]],constant Results &output [[buffer(3)]],
                         constant Curves &curves [[buffer(6),function_constant(useExtra)]],
                         constant Curves &backup [[buffer(8),function_constant(useBase)]],
                         constant Curves &unused [[buffer(9)]],
                         uint2 i [[thread_position_in_grid]]) {
    constexpr sampler s(coord::normalized,address::clamp_to_edge,filter::nearest);
    float4 v=input.selector?input.paired.sample(s,float2(i)):input.source.sample(s,float2(i));
    if (useExtra) v+=curves.lut.sample(s,curves.ramp.sample(s,v.x).xyz);
    else v+=backup.lut.sample(s,backup.ramp.sample(s,v.y).xyz);
    output.dst.write(v,i);
    output.copy.write(v.wzyx,i);
}
kernel void sameSlot(constant Samples &a [[buffer(2),function_constant(useExtra)]],
                     constant Curves &b [[buffer(2),function_constant(useBase)]],
                     device float4 *dst [[buffer(4)]],uint i [[thread_position_in_grid]]){
    constexpr sampler s(coord::normalized,address::clamp_to_edge,filter::nearest);
    if(useExtra)dst[i]=a.source.sample(s,float2(i));
    else dst[i]=b.lut.sample(s,float3(i));
}

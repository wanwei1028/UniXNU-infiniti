// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;

template<unsigned N> struct ReadViews {
    array<texture2d<float,access::read>,N> src [[id(0)]];
};
template<unsigned N> struct SampleViews {
    array<texture2d<float>,N> src [[id(0)]];
};
#define READ_TABLE(n) \
kernel void tableRead##n(constant ReadViews<n> &views [[buffer(0)]], device float4 *out [[buffer(1)]], \
                         uint i [[thread_position_in_grid]]) { \
    auto v=views.src[i].sparse_read(uint2(0,0)); \
    out[i]=v.resident() ? v.value() : float4(-1); \
}
#define SAMPLE_TABLE(n) \
kernel void tableSample##n(constant SampleViews<n> &views [[buffer(0)]], device float4 *out [[buffer(1)]], \
                           sampler state [[sampler(1)]], uint i [[thread_position_in_grid]]) { \
    auto v=views.src[i].sparse_sample(state,float2(0.125f,0.25f),level(0.0f)); \
    out[i]=v.resident() ? v.value() : float4(-1); \
}
READ_TABLE(4)
READ_TABLE(17)
READ_TABLE(33)
READ_TABLE(64)
READ_TABLE(65)
SAMPLE_TABLE(4)
SAMPLE_TABLE(17)
SAMPLE_TABLE(33)
SAMPLE_TABLE(64)
// Raw color without residency needs no mirrored slots.
kernel void tableColor129(constant ReadViews<129> &views [[buffer(0)]], device float4 *out [[buffer(1)]],
                          uint i [[thread_position_in_grid]]) {
    out[i]=views.src[i].read(uint2(0,0));
}
READ_TABLE(16)
SAMPLE_TABLE(32)

template<unsigned N> struct DualViews {
    array<texture2d<float>,N> src [[id(0)]];
    array<sampler,2> states [[id(N)]];
};
#define DUAL_TABLE(n) \
kernel void tableDual##n(constant DualViews<n> &views [[buffer(0)]], device float4 *out [[buffer(1)]], \
                         uint i [[thread_position_in_grid]]) { \
    auto v=views.src[i].sparse_sample(views.states[i&1u],float2(0.125f,0.25f),level(0.0f)); \
    out[i]=v.resident() ? v.value() : float4(-1); \
}
DUAL_TABLE(33)
DUAL_TABLE(129)

// Keep a literal high Metal slot beside a dynamic table. The hidden
// descriptor for entry 61 would collide with texture(127) if keyed by
// physical slot alone.
kernel void tableMixed66(constant ReadViews<65> &views [[buffer(0)]], device float4 *out [[buffer(1)]],
                         texture2d<float,access::read> fixed [[texture(127)]],
                         uint i [[thread_position_in_grid]]) {
    if (!i) {
        auto v=fixed.sparse_read(uint2(0,0));
        out[i]=v.resident() ? v.value() : float4(-1);
    } else {
        auto v=views.src[i-1].sparse_read(uint2(0,0));
        out[i]=v.resident() ? v.value() : float4(-1);
    }
}
SAMPLE_TABLE(65)
READ_TABLE(127)
READ_TABLE(128)
SAMPLE_TABLE(128)
READ_TABLE(129)
SAMPLE_TABLE(129)
READ_TABLE(257)
SAMPLE_TABLE(257)
READ_TABLE(524288)
READ_TABLE(524289)

// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;
struct Vec { float4 value [[attribute(0)]]; };
struct Scalar { float value [[attribute(0)]]; };
kernel void vectorIn(Vec a [[stage_in]],device float4 *dst [[buffer(1)]],
                     uint i [[thread_position_in_grid]])
{
    dst[i]=a.value*2.0f;
}
kernel void scalarIn(Scalar a [[stage_in]],device float *dst [[buffer(1)]],
                     uint i [[thread_position_in_grid]])
{
    dst[i]=a.value*2.0f;
}

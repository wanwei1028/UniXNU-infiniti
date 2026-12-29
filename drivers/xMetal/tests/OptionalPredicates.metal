// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;
constant uchar a [[function_constant(3)]];
constant uchar b [[function_constant(4)]];
constant bool toggle [[function_constant(5)]];
constant bool below = a < 10;
constant bool zero = a == 0;
constant bool nonzero = a != 0;
constant bool sum = a+b < 12;
constant bool exact = a+b == 3;
constant bool above = a+b > 14;
constant bool inverted = !toggle;
constant bool choice = toggle ? a < 10 : b > 1;
constant bool guarded = a < 10 && a+b < 12;
constant bool reverse = b < 10 && a+b < 12;
struct Input {
    float4 base [[attribute(0)]];
    float4 v1 [[attribute(1),function_constant(below)]];
    float4 v2 [[attribute(2),function_constant(zero)]];
    float4 v3 [[attribute(3),function_constant(nonzero)]];
    float4 v4 [[attribute(4),function_constant(sum)]];
    float4 v5 [[attribute(5),function_constant(exact)]];
    float4 v6 [[attribute(6),function_constant(above)]];
    float4 v7 [[attribute(7),function_constant(inverted)]];
    float4 v8 [[attribute(8),function_constant(choice)]];
    float4 v9 [[attribute(9),function_constant(guarded)]];
    float4 v10 [[attribute(10),function_constant(reverse)]];
};
vertex float4 probes(Input p [[stage_in]]) {
    const bool complete = is_function_constant_defined(a) && is_function_constant_defined(b) &&
                          is_function_constant_defined(toggle);
    auto value = p.base;
    if (below) value += p.v1;
    if (zero) value += p.v2;
    if (nonzero) value += p.v3;
    if (sum) value += p.v4;
    if (exact) value += p.v5;
    if (above) value += p.v6;
    if (inverted) value += p.v7;
    if (choice) value += p.v8;
    if (guarded) value += p.v9;
    if (reverse) value += p.v10;
    return value * (complete ? 1.0f : 0.5f);
}

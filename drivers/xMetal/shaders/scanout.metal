// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;

// 1D buffer compute kernels compiled natively to A840 IR3 via compileDirectBuffers.
// Force alpha to 0xff for panel SSPP SRC_FORMAT 0x237ff so translucent compositor alpha
// does not blend against the background layer.
kernel void scanout_opaque(device const uint *src [[buffer(0)]],
                           device uint *dst [[buffer(1)]],
                           uint gid [[thread_position_in_grid]])
{
    dst[gid] = src[gid] | 0xff000000u;
}

kernel void scanout_opaque_vec4(device const uint4 *src [[buffer(0)]],
                                device uint4 *dst [[buffer(1)]],
                                uint gid [[thread_position_in_grid]])
{
    dst[gid] = src[gid] | uint4(0xff000000u);
}

struct ScanoutStridedParams {
    uint width;
    uint height;
    uint srcStrideWords;
    uint dstStrideWords;
};

kernel void scanout_opaque_strided(device const uint *src [[buffer(0)]],
                                   device uint *dst [[buffer(1)]],
                                   constant ScanoutStridedParams &p [[buffer(2)]],
                                   uint2 gid [[thread_position_in_grid]])
{
    if (gid.x < p.width && gid.y < p.height) {
        dst[gid.y * p.dstStrideWords + gid.x] = src[gid.y * p.srcStrideWords + gid.x] | 0xff000000u;
    }
}

// 1D function-constant-specialized strided BGRA8 -> BGRX8 scanout kernels.
// Compiled natively to A840 IR3 via compileDirectBuffers with proven per-buffer
// bounds, executing arbitrary mismatched-stride frames in one single dispatch.
constant uint kStridedRowElems [[function_constant(0)]];
constant uint kStridedSrcStrideElems [[function_constant(1)]];
constant uint kStridedDstStrideElems [[function_constant(2)]];
constant uint kStridedRows [[function_constant(3)]];

kernel void scanout_opaque_strided_vec4(device const uint4 *src [[buffer(0)]],
                                        device uint4 *dst [[buffer(1)]],
                                        uint gid [[thread_position_in_grid]])
{
    const uint total = kStridedRows * kStridedRowElems;
    if (gid < total) {
        const uint y = gid / kStridedRowElems;
        const uint srcIdx = gid + y * (kStridedSrcStrideElems - kStridedRowElems);
        const uint dstIdx = gid + y * (kStridedDstStrideElems - kStridedRowElems);
        dst[dstIdx] = src[srcIdx] | uint4(0xff000000u);
    }
}

kernel void scanout_opaque_strided_u32(device const uint *src [[buffer(0)]],
                                       device uint *dst [[buffer(1)]],
                                       uint gid [[thread_position_in_grid]])
{
    const uint total = kStridedRows * kStridedRowElems;
    if (gid < total) {
        const uint y = gid / kStridedRowElems;
        const uint srcIdx = gid + y * (kStridedSrcStrideElems - kStridedRowElems);
        const uint dstIdx = gid + y * (kStridedDstStrideElems - kStridedRowElems);
        dst[dstIdx] = src[srcIdx] | 0xff000000u;
    }
}

// Already-encoded half values use NativeHalfCodes::kEncoded thresholds.
// For a positive normalized half <= 1, value = (1024 + mantissa) / 2^(25-exp).
// The implicit bit at exponent zero still rounds to code zero. Saturate +Inf,
// zero negative values and NaNs, and keep every shift in [9,25].
static inline uint encoded_channel(uint bits)
{
    const uint limited = min(bits, 0x3c00u);
    const uint shift = 25u - (limited >> 10);
    const uint scaled = ((limited & 1023u) | 1024u) * 255u;
    const uint rounded = (scaled + (1u << (shift - 1u))) >> shift;
    return bits <= 0x7c00u ? rounded : 0u;
}

// Tight RGhA -> tight BGRA. Read raw bits so NaNs survive until classification.
// The presenter issues only complete groups within both logical spans.
kernel void scanout_encoded(device const uint2 *src [[buffer(0)]],
                            device uint *dst [[buffer(1)]],
                            uint gid [[thread_position_in_grid]])
{
    uint2 pixel = src[gid];
    const uint r = encoded_channel(pixel.x & 0xffffu);
    const uint g = encoded_channel(pixel.x >> 16);
    const uint b = encoded_channel(pixel.y & 0xffffu);
    dst[gid] = 0xff000000u | (r << 16) | (g << 8) | b;
}

// 2D fullscreen graphics scanout shaders compiled natively to A840 IR3 via compileGraphics.
// Handles RGBA16Float -> BGRA8Unorm via the exact 65536-entry NativeHalfCodes lookup table
// (131072 bytes, R16_UINT buffer view) as well as mismatched-stride BGRA8Unorm with alpha=1.
struct ScanoutVertex {
    float4 position [[position]];
    float2 uv;
};

struct ScanoutHalfTable {
    ushort entries[65536];
};

vertex ScanoutVertex scanout_vs(uint id [[vertex_id]])
{
    float2 uv = float2((id << 1) & 2, id & 2);
    return { float4(uv * 2.0f - 1.0f, 0.0f, 1.0f), uv };
}

fragment float4 scanout_convert_fs(ScanoutVertex in [[stage_in]],
                                   texture2d<half, access::read> src [[texture(0)]],
                                   constant ScanoutHalfTable &table [[buffer(0)]])
{
    half4 px = src.read(uint2(in.position.xy));
    float r = float(table.entries[as_type<ushort>(px.r)]) * (1.0f / 255.0f);
    float g = float(table.entries[as_type<ushort>(px.g)]) * (1.0f / 255.0f);
    float b = float(table.entries[as_type<ushort>(px.b)]) * (1.0f / 255.0f);
    return float4(r, g, b, 1.0f);
}

fragment half4 scanout_opaque_fs(ScanoutVertex in [[stage_in]],
                                 texture2d<half, access::read> src [[texture(0)]])
{
    half4 px = src.read(uint2(in.position.xy));
    return half4(px.rgb, 1.0h);
}

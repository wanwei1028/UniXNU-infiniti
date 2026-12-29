// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include "A840Compute.hpp"
#include "A840TransformedGraphics.hpp"
#include <array>
#include <cstring>
#include <string_view>
#include <unistd.h>

struct MTLTargetDeviceArch {
    uint64_t target;
    uint32_t version;
    const char *name;
};
static_assert(sizeof(MTLTargetDeviceArch) == 24 && offsetof(MTLTargetDeviceArch, name) == 16);

@protocol xMetalArchiveTarget <NSObject>
@property(nonatomic, readonly) uint32_t cpuType, subType;
@property(nonatomic) uint64_t driverVersion;
@end

namespace xmetal::driver::profile {
// CA checks the *external* IOSurface row stride before asking us to
// make a texture. A compact 1272-wide BGRA capture uses 5088 bytes and
// a 204-wide icon uses 816. SurfaceImport repacks compact rows into
// aligned GPU storage. Buffer textures still require their native pitch.
inline constexpr uint32_t surfaceAlignment = 16;
inline constexpr uint32_t linearAlignment = 64;
// There is no AGX slice for A840. Request the loader's generic AIR path.
inline id target()
{
    Class cls = objc_lookUpClass("MTLTargetDeviceArchitecture");
    id<xMetalArchiveTarget> arch = [cls new];
    if (![arch respondsToSelector:@selector(cpuType)] || ![arch respondsToSelector:@selector(subType)] ||
        ![arch respondsToSelector:@selector(driverVersion)] || ![arch respondsToSelector:@selector(setDriverVersion:)] ||
        arch.cpuType || arch.subType) return nil;
    arch.driverVersion = 1;
    return arch.driverVersion == 1 ? arch : nil;
}

// The Metal base getters and some clients read the embedded _limits directly.
// Bind fields by their runtime names, never by an OS-specific byte offset.
inline bool limits(id device, Class base, uint64_t bufferSize, sm8850gpu::compute::Limits compute)
{
    namespace draw = sm8850gpu::graphics::transformed;
    struct Bound { std::string_view name; uint32_t value; };
    const Bound bounds[] = {
        {"maxColorAttachments", draw::maxTargets}, {"maxFramebufferStorageBits", 32 * draw::maxTargets},
        {"maxVertexAttributes", draw::maxAttributes}, {"maxVertexBuffers", 31}, {"maxVertexInlineDataSize", 4096},
        {"maxInterpolants", draw::maxVaryings}, {"maxInterpolatedComponents", 4 * draw::maxVaryings},
        {"maxFragmentBuffers", 31}, {"maxFragmentInlineDataSize", 4096}, {"maxFragmentTextures", 32},
        {"maxFragmentSamplers", 16}, {"maxComputeBuffers", 31}, {"maxComputeTextures", 32},
        {"maxComputeInlineDataSize", 4096},
        {"maxTotalComputeThreadsPerThreadgroup", compute.total}, {"maxComputeThreadgroupMemory", compute.sharedBytes},
        {"maxTextureWidth2D", 16384}, {"maxTextureHeight2D", 16384}, {"maxTextureLayers", 2048},
        {"maxViewportCount", 1}, {"maxVertexAmplificationCount", 1}, {"maxVertexAmplificationFactor", 1},
        {"minBufferNoCopyAlignmentBytes", uint32_t(getpagesize())}, {"minConstantBufferAlignmentBytes", 4},
        {"linearTextureAlignmentBytes", linearAlignment}, {"iosurfaceTextureAlignmentBytes", surfaceAlignment},
        {"deviceLinearReadOnlyTextureAlignmentBytes", 256}
    };
    if (!device || !base || ![device isKindOfClass:base] || !bufferSize ||
        !compute.x || !compute.y || !compute.z || !compute.total || !compute.sharedBytes)
        return false;
    Ivar ivar = class_getInstanceVariable(base, "_limits");
    const char *fields = ivar ? ivar_getTypeEncoding(ivar) : nullptr;
    if (!fields || std::strncmp(fields, "{?=", 3)) return false;
    fields += 3;
    std::array<uint8_t, 512> bytes{};
    size_t used = 0, hits = 0;
    bool hasLength = false;
    while (*fields == '"') {
        const char *end = std::strchr(++fields, '"');
        if (!end) return false;
        std::string_view name(fields, end - fields);
        const char type = end[1];
        if (type != 'I' && type != 'f' && type != 'Q') return false;
        size_t width = type == 'Q' ? 8 : 4;
        used = (used + width - 1) & ~(width - 1);
        if (used + width > bytes.size()) return false;
        if (name == "maxBufferLength") {
            if (type != 'Q' || hasLength) return false;
            std::memcpy(bytes.data() + used, &bufferSize, width);
            hasLength = true;
        }
        for (size_t i = 0; i < std::size(bounds); ++i) {
            if (name != bounds[i].name) continue;
            if (type != 'I' || (hits & (1ULL << i))) return false;
            std::memcpy(bytes.data() + used, &bounds[i].value, width);
            hits |= 1ULL << i;
        }
        used += width;
        fields = end + 2;
    }
    const auto offset = ivar_getOffset(ivar);
    if (std::strcmp(fields, "}") || !hasLength || hits != (1ULL << std::size(bounds)) - 1 ||
        offset <= 0 || size_t(offset) + used > class_getInstanceSize(base)) return false;
    auto *storage = static_cast<uint8_t *>((__bridge void *)device);
    std::memcpy(storage + offset, bytes.data(), used);
    return true;
}
} // namespace xmetal::driver::profile

// SPDX-License-Identifier: BSD-2-Clause-Patent
// Included exactly once, at the end of xMetalRender.mm.
#include "NativeSampler.hpp"
#import <objc/runtime.h>

namespace {
// Pool only the configuration quota. Labels and resource IDs belong to
// individual states, even when distinct device connections share a slot.
// Use the descriptor values before A840 LOD rounding and mip clamping.
auto samplerConfiguration(MTLSamplerDescriptor *d)
{
    return std::make_tuple(d.minFilter, d.magFilter, d.mipFilter, d.maxAnisotropy,
        d.sAddressMode, d.tAddressMode, d.rAddressMode, d.borderColor, d.reductionMode,
        d.normalizedCoordinates, d.lodMinClamp, d.lodMaxClamp, d.lodAverage, d.lodBias,
        d.compareFunction);
}

struct ArgumentSamplerSlot {
    decltype(samplerConfiguration(nil)) configuration{};
    NSUInteger owners = 0;
};
std::mutex argumentSamplerMutex;
ArgumentSamplerSlot argumentSamplerSlots[capabilities::argumentBufferSamplerCount];

ArgumentSamplerSlot *reserveArgumentSampler(MTLSamplerDescriptor *descriptor)
{
    const auto configuration = samplerConfiguration(descriptor);
    std::lock_guard guard(argumentSamplerMutex);
    ArgumentSamplerSlot *available = nullptr;
    for (auto &slot : argumentSamplerSlots) {
        if (!slot.owners) {
            if (!available) available = &slot;
        } else if (slot.configuration == configuration) {
            if (slot.owners == NSUIntegerMax) return nullptr;
            ++slot.owners;
            return &slot;
        }
    }
    if (available) {
        available->configuration = configuration;
        available->owners = 1;
    }
    return available;
}

sm8850gpu::draw::SampleFilter samplerFilter(MTLSamplerMinMagFilter filter)
{
    using sm8850gpu::draw::SampleFilter;
    switch (NSUInteger(filter)) {
    case MTLSamplerMinMagFilterNearest: return SampleFilter::Nearest;
    case MTLSamplerMinMagFilterLinear: return SampleFilter::Linear;
    case 2: return SampleFilter::Cubic; // MTLSamplerMinMagFilterCubic in 24A446.
    default: return SampleFilter::Invalid;
    }
}

sm8850gpu::draw::SampleWrap samplerWrap(MTLSamplerAddressMode mode)
{
    using sm8850gpu::draw::SampleWrap;
    switch (mode) {
    case MTLSamplerAddressModeClampToEdge: return SampleWrap::ClampToEdge;
    case MTLSamplerAddressModeRepeat: return SampleWrap::Repeat;
    case MTLSamplerAddressModeMirrorRepeat: return SampleWrap::MirrorRepeat;
    case MTLSamplerAddressModeClampToZero: return SampleWrap::ClampToZero;
    default: return SampleWrap::Invalid;
    }
}

#if defined(XMETAL_DRIVER_BUNDLE)
void logSamplerReject(const char *reason, MTLSamplerDescriptor *d)
{
    constexpr auto relaxed = std::memory_order_relaxed;
    static std::atomic<uint64_t> seen[16]{};
    uint64_t h = 14695981039346656037ull;
    for (const char *c = reason ? reason : ""; *c; ++c) h = (h ^ uint8_t(*c)) * 1099511628211ull;
    if (d) {
        const uint64_t fields = (uint64_t(d.minFilter & 7) << 0) | (uint64_t(d.magFilter & 7) << 3) |
            (uint64_t(d.mipFilter & 7) << 6) | (uint64_t(d.sAddressMode & 7) << 9) |
            (uint64_t(d.tAddressMode & 7) << 12) | (uint64_t(d.rAddressMode & 7) << 15) |
            (uint64_t(d.normalizedCoordinates ? 1 : 0) << 18) | (uint64_t(d.maxAnisotropy & 31) << 19) |
            (uint64_t(d.borderColor & 7) << 24) | (uint64_t(d.compareFunction & 15) << 27) |
            (uint64_t(d.reductionMode & 7) << 31);
        h ^= fields * 1099511628211ull;
    }
    const uint64_t key = h ? h : 1ull;
    for (auto &slot : seen) {
        auto old = slot.load(relaxed);
        if (!old && slot.compare_exchange_strong(old, key, relaxed)) {
            if (d) {
                os_log_error(OS_LOG_DEFAULT,
                    "xMetal sampler nil reason=%{public}s min=%{public}lu mag=%{public}lu mip=%{public}lu "
                    "wrap=%{public}lu/%{public}lu/%{public}lu norm=%{public}d aniso=%{public}lu "
                    "border=%{public}lu cmp=%{public}lu red=%{public}lu lod=%.3f..%.3f bias=%.3f",
                    reason, (unsigned long)d.minFilter, (unsigned long)d.magFilter, (unsigned long)d.mipFilter,
                    (unsigned long)d.sAddressMode, (unsigned long)d.tAddressMode, (unsigned long)d.rAddressMode,
                    int(d.normalizedCoordinates), (unsigned long)d.maxAnisotropy,
                    (unsigned long)d.borderColor, (unsigned long)d.compareFunction,
                    (unsigned long)d.reductionMode, double(d.lodMinClamp), double(d.lodMaxClamp),
                    double(d.lodBias));
            } else {
                os_log_error(OS_LOG_DEFAULT, "xMetal sampler nil reason=%{public}s", reason);
            }
            break;
        }
        if (old == key) break;
    }
}
#endif
} // namespace

@interface xMetalSamplerState ()
- (instancetype)initWithDevice:(xMetalDevice *)device descriptor:(MTLSamplerDescriptor *)descriptor;
- (void)copyFragmentBinding:(sm8850gpu::draw::FragmentSampler &)out;
@end

@implementation xMetalSamplerState {
    sm8850gpu::draw::FragmentSampler _binding;
    ArgumentSamplerSlot *_argumentSlot;
}
- (instancetype)initWithDevice:(xMetalDevice *)device descriptor:(MTLSamplerDescriptor *)descriptor
{
    auto reject = []([[maybe_unused]] const char *reason, [[maybe_unused]] MTLSamplerDescriptor *desc = nil) -> xMetalSamplerState * {
#if defined(XMETAL_DRIVER_BUNDLE)
        logSamplerReject(reason, desc);
#endif
        return nil;
    };
    if (!(self = [super init])) return nil;
    if (object_getClass(device) != xMetalDevice.class || device.chipID != XMETAL_A840_CHIP_ID)
        return reject("device");
    // The SDK may use a class cluster. Compare with its public factory's
    // concrete result before sending any message to the supplied object.
    Class type = object_getClass([MTLSamplerDescriptor new]);
    if (!type || object_getClass(descriptor) != type) return reject("descriptor-class");
    MTLSamplerDescriptor *d = [descriptor copy];
    if (object_getClass(d) != type || d == descriptor) return reject("descriptor-copy");
    if (d.maxAnisotropy > 16) return reject("anisotropy", d);
    sm8850gpu::draw::FragmentSampler candidate;
    using sm8850gpu::draw::SampleMip;
    using sm8850gpu::draw::SampleBorderColor;
    using sm8850gpu::draw::SampleCompare;
    using sm8850gpu::draw::SampleReduction;
    switch (d.mipFilter) {
    case MTLSamplerMipFilterNotMipmapped: break;
    case MTLSamplerMipFilterNearest: candidate.mip = SampleMip::Nearest; break;
    case MTLSamplerMipFilterLinear: candidate.mip = SampleMip::Linear; break;
    default: return reject("mip-filter", d);
    }
    switch (d.borderColor) {
    case MTLSamplerBorderColorTransparentBlack: candidate.borderColor = SampleBorderColor::TransparentBlack; break;
    case MTLSamplerBorderColorOpaqueBlack: candidate.borderColor = SampleBorderColor::OpaqueBlack; break;
    case MTLSamplerBorderColorOpaqueWhite: candidate.borderColor = SampleBorderColor::OpaqueWhite; break;
    default: return reject("border-color", d);
    }
    switch (d.reductionMode) {
    case MTLSamplerReductionModeWeightedAverage:
        candidate.reductionMode = SampleReduction::Average;
        candidate.weightedAverage = true;
        break;
    case MTLSamplerReductionModeMinimum:
        candidate.reductionMode = SampleReduction::Minimum;
        candidate.weightedAverage = false;
        break;
    case MTLSamplerReductionModeMaximum:
        candidate.reductionMode = SampleReduction::Maximum;
        candidate.weightedAverage = false;
        break;
    default: return reject("reduction-mode", d);
    }
    switch (d.compareFunction) {
    case MTLCompareFunctionNever: candidate.compareFunction = SampleCompare::Never; break;
    case MTLCompareFunctionLess: candidate.compareFunction = SampleCompare::Less; break;
    case MTLCompareFunctionEqual: candidate.compareFunction = SampleCompare::Equal; break;
    case MTLCompareFunctionLessEqual: candidate.compareFunction = SampleCompare::LessEqual; break;
    case MTLCompareFunctionGreater: candidate.compareFunction = SampleCompare::Greater; break;
    case MTLCompareFunctionNotEqual: candidate.compareFunction = SampleCompare::NotEqual; break;
    case MTLCompareFunctionGreaterEqual: candidate.compareFunction = SampleCompare::GreaterEqual; break;
    case MTLCompareFunctionAlways: candidate.compareFunction = SampleCompare::Always; break;
    default: return reject("compare-function", d);
    }
    candidate.compare = d.compareFunction != MTLCompareFunctionNever;
    candidate.maxAnisotropy = uint32_t(d.maxAnisotropy);
    candidate.index = 0; // Validate the immutable fields before any slot is assigned.
    candidate.minFilter = samplerFilter(d.minFilter);
    candidate.magFilter = samplerFilter(d.magFilter);
    candidate.s = samplerWrap(d.sAddressMode);
    candidate.t = samplerWrap(d.tAddressMode);
    candidate.r = samplerWrap(d.rAddressMode);
    candidate.normalized = d.normalizedCoordinates;
    candidate.lodMin = d.lodMinClamp;
    candidate.lodMax = d.lodMaxClamp;
    candidate.lodBias = d.lodBias;
    uint32_t words[4];
    if (!sm8850gpu::draw::detail::sampledSampler(candidate, words)) return reject("hardware-encode", d);
    NSString *label = d.label;
    if (label && ![label isKindOfClass:NSString.class]) return reject("label", d);
    _label = [label copy];
    _device = device;
    _supportArgumentBuffers = d.supportArgumentBuffers;
    if (_supportArgumentBuffers) {
        _argumentSlot = reserveArgumentSampler(d);
        if (!_argumentSlot) return reject("argument-sampler-capacity", d);
    }
    candidate.index = UINT32_MAX;
    _binding = candidate;
    return self;
}
- (void)dealloc
{
    if (_argumentSlot) {
        std::lock_guard guard(argumentSamplerMutex);
        --_argumentSlot->owners;
    }
}
- (MTLResourceID)gpuResourceID { return xMetalIDForResource(_device,self); }
- (void)copyFragmentBinding:(sm8850gpu::draw::FragmentSampler &)out
{
    out = _binding;
}
@end

@implementation xMetalDevice (NativeSampler)
- (xMetalSamplerState *)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)descriptor
{
    return [[xMetalSamplerState alloc] initWithDevice:self descriptor:descriptor];
}
@end

namespace xmetal::driver {
bool fragmentSampler(xMetalDevice *device, xMetalSamplerState *state, NSUInteger index,
                     sm8850gpu::draw::FragmentSampler &out) noexcept
{
    out = {};
    if (index >= 16 || object_getClass(device) != xMetalDevice.class ||
        object_getClass(state) != xMetalSamplerState.class || state.device != device) return false;
    [state copyFragmentBinding:out];
    out.index = uint32_t(index);
    return true;
}
} // namespace xmetal::driver

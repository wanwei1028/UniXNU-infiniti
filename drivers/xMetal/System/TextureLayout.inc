// SPDX-License-Identifier: BSD-2-Clause-Patent
// Plain ASTC storage has no device-specific row or allocation padding.
// The A840 sampler uses a separate linear layout when FDL requires one.
// Image encoders provide the blocks. No encoder, color conversion or
// format reinterpretation is implied by this interface.
namespace xmetal::driver {
namespace {
// A caller can reopen a completed layout from a read-only mapping. With one
// mapping, XNU reports O_RDONLY + MAP_SHARED as an external, unshadowed
// SM_PRIVATE leaf. Accept that shape only as a synchronous layout source.
// The caller must keep the complete file and mapping alive and unchanged.
bool readOnlyLayoutSource(uintptr_t base, size_t bytes, const char *&vm) noexcept
{
    vm_address_t region = 0;
    vm_size_t size = 0;
    vm_region_submap_info_data_64_t info{};
    uint64_t object = 0;
    if (!queryLeafRegion(base, region, size, info, object) || !object) vm = "unavailable";
    else if (bytes > region + size - base) vm = "split";
    else if (info.user_tag) vm = "tagged";
    else if (!info.external_pager || info.shadow_depth) vm = "other";
    else if (info.share_mode != SM_PRIVATE) vm = "shared";
    else if (info.protection != VM_PROT_READ ||
             (info.max_protection & (VM_PROT_READ | VM_PROT_WRITE)) != VM_PROT_READ) vm = "protection";
    else {
        vm = "external-ro";
        return true;
    }
    return false;
}

struct LayoutTrace {
    enum Op { Initialize, Upload, Readback, Ops } op;
    enum Reason { Bounds, TextureClaim, LinearClaim, TextureVM, LinearVM, Spans, Alias, ReadOnly, Reasons };
    Reason reason = Bounds;
    const char *vm = "unchecked";

    // Called after releasing the caller reservations. A normal success bypasses this entirely.
    void emit(NSUInteger width, NSUInteger height, AstcBlock block) const noexcept
    {
#if defined(XMETAL_DRIVER_BUNDLE)
        static std::atomic<unsigned> seen[Ops][Reasons]{};
        auto &counter = seen[op][reason];
        const unsigned cap = reason == ReadOnly ? 1 : 8;
        auto n = counter.load(std::memory_order_relaxed);
        do {
            if (n >= cap) return;
        } while (!counter.compare_exchange_strong(n, n + 1, std::memory_order_relaxed));
        if (n && n != 7) return;
        static constexpr const char *ops[]{"init", "upload", "readback"};
        static constexpr const char *reasons[]{"bounds", "texture-claim", "linear-claim", "texture-vm",
                                                "linear-vm", "spans", "alias", "accepted"};
        os_log(OS_LOG_DEFAULT, "xMetal layout transfer op=%{public}s reason=%{public}s vm=%{public}s "
            "size=%{public}lux%{public}lu block=%{public}ux%{public}u n=%{public}u",
            ops[op], reasons[reason], vm, (unsigned long)width, (unsigned long)height,
            unsigned(block.width), unsigned(block.height), n + 1);
#else
        (void)width; (void)height; (void)block;
#endif
    }
};

struct SnapshotLayout {
    static constexpr NSUInteger alignment = 64;
    static constexpr NSUInteger gpuAlignment = 16384;
    NSUInteger width, height, pitch, bytes, paddedBytes;
    PackedBlocks blocks;
    AstcBlock block;

    const char *measure(MTLTextureDescriptor *d, NSUInteger limit)
    {
        DrawableFlags flags{};
        if (auto error = flags.error(d)) return error;
        if (flags.drawable || flags.framebufferOnly) return "drawable";
        block = astcBlock(d.pixelFormat);
        if (!block) return "format";
        if (d.textureType != MTLTextureType2D || d.arrayLength != 1 || d.depth != 1 ||
            d.sampleCount != 1 || d.mipmapLevelCount != 1) return "shape";
        width = d.width;
        height = d.height;
        if (!width || width > 16384 || !height || height > 16384) return "dimensions";
        if (d.resourceOptions != MTLResourceStorageModeShared || d.usage != MTLTextureUsageShaderRead ||
            d.compressionType != MTLTextureCompressionTypeLossless) return "options";
        if (@available(macOS 26.0, iOS 26.0, *)) {
            if (d.placementSparsePageSize) return "sparse";
        }
        const auto sw = d.swizzle;
        if (unsigned(sw.red) > MTLTextureSwizzleAlpha || unsigned(sw.green) > MTLTextureSwizzleAlpha ||
            unsigned(sw.blue) > MTLTextureSwizzleAlpha || unsigned(sw.alpha) > MTLTextureSwizzleAlpha)
            return "swizzle";
        pitch = block.rowBytes(uint32_t(width));
        const uint32_t rows = block.rows(uint32_t(height));
        const uint32_t gpuPitch = (uint32_t(pitch) + 255u) & ~255u;
        bytes = pitch * rows;
        a8xx::ImageSpec spec{static_cast<a8xx::Format>(d.pixelFormat), a8xx::Placement::Linear,
                             uint32_t(width), uint32_t(height), a8xx::Sampled, 1, gpuPitch, 0};
        spec.swizzle = sampledSwizzle(sw);
        a8xx::ImageLayout layout{};
        if (!a8xx::layoutImage(spec, layout) || layout.tiled || layout.compressed || layout.pixelOffset ||
            layout.rowBytes != gpuPitch || !layout.alignment || gpuAlignment % layout.alignment ||
            layout.bytes < uint64_t(gpuPitch) * rows ||
            layout.bytes > NSUIntegerMax - (gpuAlignment - 1)) return "fdl";
        blocks = {uint32_t(pitch), rows, gpuPitch, layout.bytes};
        paddedBytes = (layout.bytes + gpuAlignment - 1) & ~(gpuAlignment - 1);
        return paddedBytes <= limit ? nullptr : "limit";
    }

    bool copy(LayoutTrace &trace, uintptr_t memory, uintptr_t linear, NSUInteger offset, NSUInteger stride,
              NSUInteger image, NSUInteger slice, NSUInteger level, MTLRegion r) const
    {
        if (!linear || !memory || level || slice || r.origin.z || r.size.depth != 1 ||
            !r.size.width || !r.size.height || !blockRegion(block, width, height, r.origin, r.size))
            return false;
        const NSUInteger row = 16 * r.size.width, rows = r.size.height;
        if (!stride && rows == 1) stride = row;
        if (stride < row || stride % 16 || rows - 1 > (NSUIntegerMax - row) / stride) return false;
        const NSUInteger span = (rows - 1) * stride + row;
        if ((image && (image < span || image % 16)) || offset > UINTPTR_MAX - linear ||
            std::max(image, span) > UINTPTR_MAX - (linear + offset) || bytes > UINTPTR_MAX - memory) return false;
        linear += offset;
        const NSUInteger start = r.origin.y * pitch + 16 * r.origin.x;
        if (start > bytes || row > bytes - start || rows - 1 > (bytes - start - row) / pitch ||
            (memory < linear + span && linear < memory + bytes)) return false;

        CallerRange texture(memory, bytes), caller(linear, span);
        const auto rw = VM_PROT_READ | VM_PROT_WRITE;
        const bool upload = trace.op == LayoutTrace::Upload;
        trace.reason = LayoutTrace::TextureClaim;
        if (!texture.reserve()) return false;
        trace.reason = LayoutTrace::LinearClaim;
        if (!caller.reserve()) return false;
        const bool ordinary = hostMemoryAccessible(memory, bytes, upload ? rw : VM_PROT_READ, true);
        trace.reason = LayoutTrace::TextureVM;
        if (!ordinary && (upload || !readOnlyLayoutSource(memory, bytes, trace.vm))) return false;
        if (ordinary) trace.vm = "ordinary";
        trace.reason = LayoutTrace::LinearVM;
        if (!hostMemoryAccessible(linear, span, upload ? VM_PROT_READ : rw, true)) return false;
        // A second VA may denote the same VM object. Inspect both spans
        // without setting VM behavior or changing their protections.
        VMRegionSpan tm{}, lm{};
        std::vector<VMRegionSpan> te, le;
        bool writable;
        trace.reason = LayoutTrace::Spans;
        if (!captureHostSpans(memory, bytes, tm, te, writable, false) ||
            !captureHostSpans(linear, span, lm, le, writable, false)) return false;
        trace.reason = LayoutTrace::Alias;
        if (claimSpansOverlapBacking(tm, te, lm, le)) return false;
        for (NSUInteger y = 0; y < rows; ++y) {
            auto *t = reinterpret_cast<void *>(memory + start + y * pitch);
            auto *l = reinterpret_cast<void *>(linear + y * stride);
            if (upload) std::memcpy(t, l, row);
            else std::memcpy(l, t, row);
        }
        if (!ordinary) trace.reason = LayoutTrace::ReadOnly;
        return true;
    }
};

void reportTextureLayout(MTLTextureDescriptor *d, const char *reason, bool backed)
{
#if defined(XMETAL_DRIVER_BUNDLE)
    if (object_getClass(d) != objc_lookUpClass("MTLTextureDescriptorInternal")) return;
    static std::atomic<const char *> seen[12]{};
    for (auto &slot : seen) {
        const char *empty = nullptr;
        if (!slot.compare_exchange_strong(empty, reason, std::memory_order_relaxed)) {
            if (empty == reason) break;
            continue;
        }
        os_log(OS_LOG_DEFAULT, "xMetal texture layout result=%{public}s backed=%{public}d "
            "type=%{public}lu format=%{public}lu size=%{public}lux%{public}lux%{public}lu "
            "levels=%{public}lu layers=%{public}lu samples=%{public}lu usage=%{public}lx options=%{public}lx",
            reason, int(backed), (unsigned long)d.textureType, (unsigned long)d.pixelFormat,
            (unsigned long)d.width, (unsigned long)d.height, (unsigned long)d.depth,
            (unsigned long)d.mipmapLevelCount, (unsigned long)d.arrayLength, (unsigned long)d.sampleCount,
            (unsigned long)d.usage, (unsigned long)d.resourceOptions);
        break;
    }
#else
    (void)d; (void)reason; (void)backed;
#endif
}
} // namespace
} // namespace xmetal::driver

@interface xMetalASTCLayout : NSObject <xMetalTextureLayout>
- (instancetype)initWithShape:(const SnapshotLayout &)shape;
@end

@implementation xMetalASTCLayout {
    SnapshotLayout _shape;
}
- (instancetype)initWithShape:(const SnapshotLayout &)shape
{
    if ((self = [super init])) _shape = shape;
    return self;
}
- (NSUInteger)size { return _shape.bytes; }
- (NSUInteger)alignment { return SnapshotLayout::alignment; }
- (MTLSize)copyGranularity { return MTLSizeMake(_shape.block.width, _shape.block.height, 1); }
// Plain storage: exactly one level of tightly packed, unmodified blocks.
- (xMetalLayoutWatermark)watermark { return {{0, 0}}; }
- (void)initializeTextureMemory:(void *)memory
{
    LayoutTrace trace{LayoutTrace::Initialize};
    const uintptr_t base = uintptr_t(memory);
    if (base && _shape.bytes <= UINTPTR_MAX - base) {
        CallerRange range(base, _shape.bytes);
        trace.reason = LayoutTrace::TextureClaim;
        if (range.reserve()) {
            trace.reason = LayoutTrace::TextureVM;
            if (hostMemoryAccessible(base, _shape.bytes, VM_PROT_READ | VM_PROT_WRITE, true)) {
                std::memset(memory, 0, _shape.bytes);
                return;
            }
        }
    }
    trace.emit(_shape.width, _shape.height, _shape.block);
    [NSException raise:NSInvalidArgumentException format:@"Invalid texture layout storage"];
}
- (void)finalizeTextureMemory:(void *)memory { (void)memory; }
- (void)copyFromLinearBytes:(const void *)bytes linearOffset:(NSUInteger)offset
          linearBytesPerRow:(NSUInteger)row linearBytesPerImage:(NSUInteger)image
            toTextureMemory:(void *)memory textureSlice:(NSUInteger)slice
               textureLevel:(NSUInteger)level textureRegion:(MTLRegion)region
{
    LayoutTrace trace{LayoutTrace::Upload};
    const bool ok = _shape.copy(trace, uintptr_t(memory), uintptr_t(bytes), offset, row, image, slice, level, region);
    if (!ok) trace.emit(_shape.width, _shape.height, _shape.block);
    if (!ok) [NSException raise:NSInvalidArgumentException format:@"Invalid texture layout upload"];
}
- (void)copyFromTextureMemory:(const void *)memory textureSlice:(NSUInteger)slice
                 textureLevel:(NSUInteger)level textureRegion:(MTLRegion)region
                toLinearBytes:(void *)bytes linearOffset:(NSUInteger)offset
            linearBytesPerRow:(NSUInteger)row linearBytesPerImage:(NSUInteger)image
{
    LayoutTrace trace{LayoutTrace::Readback};
    const bool ok = _shape.copy(trace, uintptr_t(memory), uintptr_t(bytes), offset, row, image, slice, level, region);
    if (!ok || trace.reason == LayoutTrace::ReadOnly) trace.emit(_shape.width, _shape.height, _shape.block);
    if (!ok) [NSException raise:NSInvalidArgumentException format:@"Invalid texture layout readback"];
}
@end

// SPDX-License-Identifier: BSD-2-Clause-Patent
// Included by xMetalRender.mm. No shader address or buffer mapping is
// retained by the recording. The worker resolves those only at submission.
#include "NativeInline.hpp"
#include "System/TextureSlices.hpp"
namespace {
template<size_t Capacity> struct Snapshot final : InlineData {
    alignas(16) uint8_t storage[Capacity];
    explicit Snapshot(size_t bytes) : InlineData(storage, bytes) {}
    static CapturedData copy(Session &session, const void *source, size_t length)
    {
        if (!length || length > Capacity) return {};
        auto snapshot = std::make_shared<Snapshot>(length);
        if (!copyInlineBytes(session, snapshot->storage, source, length)) return {};
        return snapshot;
    }
};

struct ArenaInlineData final : InlineData {
    ArenaInlineData(const uint8_t *p, size_t n) : InlineData(p, n) {}
};
static_assert(sizeof(ArenaInlineData) == 16 && alignof(ArenaInlineData) <= 16);
static_assert(__STDCPP_DEFAULT_NEW_ALIGNMENT__ >= 16);

// Bump arena for setVertexBytes:/setFragmentBytes:. Aliased shared_ptrs keep
// the backing slab alive until every referencing draw record drops it.
struct InlineArena {
    std::shared_ptr<uint8_t[]> chunk;
    size_t used = 0;
    size_t cap = 0;
    bool grew = false;
    CapturedData capture(Session &session, const void *source, size_t length)
    {
        if (!length || length > 4096) return {};
        const size_t need = (sizeof(ArenaInlineData) + length + 15u) & ~size_t(15u);
        if (!chunk || need > cap - used) {
            const size_t nextCap = std::max(need, grew ? size_t(16384) : size_t(4096));
            auto storage = std::shared_ptr<uint8_t[]>(new uint8_t[nextCap]);
            chunk = std::move(storage);
            used = 0;
            cap = nextCap;
            grew = true;
        }
        uint8_t *slot = chunk.get() + used;
        uint8_t *payload = slot + sizeof(ArenaInlineData);
        if (!copyInlineBytes(session, payload, source, length)) return {};
        auto *header = ::new (slot) ArenaInlineData(payload, length);
        used += need;
        return CapturedData(chunk, header);
    }
};
void destroyInlineArena(void *ptr) noexcept
{
    delete static_cast<InlineArena *>(ptr);
}
InlineArena *encoderInlineArena(void **slot)
{
    if (!slot) return nullptr;
    if (!*slot) *slot = new InlineArena();
    return static_cast<InlineArena *>(*slot);
}

struct CachedFragTexture {
    const void *texture = nullptr;
    const Buffer *backing = nullptr;
    const char *inputReason = nullptr;
    bool validInput = false;
    bool validOutput16F = false;
    bool validOutputR16U = false;
    bool valid = false;
};
struct CachedFragSampler {
    const void *sampler = nullptr;
    sm8850gpu::draw::FragmentSampler state{};
    bool valid = false;
};

const CapturedData &zeroUniformPage()
{
    static const CapturedData page = [] {
        struct ZeroPage final : InlineData {
            alignas(16) uint8_t storage[XMETAL_IR3_UNIFORM_BYTES]{};
            ZeroPage() : InlineData(storage, sizeof(storage)) {}
        };
        return std::make_shared<ZeroPage>();
    }();
    return page;
}

using Transformed = NativeDraw::Transformed;
const char *fragmentInputReason(xMetalDevice *device, xMetalTexture *texture)
{
    if (!texture) return "nil";
    if (object_getClass(texture) != xMetalTexture.class || texture.device != device) return "device";
    if (texture.isFramebufferOnly && !texture.displayShaderRead) return "framebuffer-only";
    if (!(shaderUsage(texture.usage) & 1)) return "usage";
    if (texture.storageMode == MTLStorageModeMemoryless) return "memoryless";
    if (texture.sampleCount != 1) return "samples";
    if (sampledFormat(texture.pixelFormat) == air::TextureFormat::Invalid) return "format";
    auto t = texture.textureType;
    if (t != MTLTextureType2D && t != MTLTextureType1D && t != MTLTextureType2DArray && t != MTLTextureType3D &&
        !cubeTextureType(t))
        return "type";
    return nullptr;
}
bool fragmentInput(xMetalDevice *device,xMetalTexture *texture)
{
    return !fragmentInputReason(device,texture);
}
bool vertexSampleInput(xMetalDevice *device,xMetalTexture *texture,uint8_t shape)
{
    using Sample=air::InterpolatedLayout::Sample;
    const auto expected=shape==Sample::cube ? MTLTextureTypeCube :
                        shape==Sample::cubeArray ? MTLTextureTypeCubeArray :
                        shape==Sample::array2D ? MTLTextureType2DArray :
                        shape==Sample::volume ? MTLTextureType3D :
                        shape==air::InterpolatedLayout::GraphicsGroup::line ? MTLTextureType1D : MTLTextureType2D;
    using Group=air::InterpolatedLayout::GraphicsGroup;
    if (shape>Group::readUInt2D || !fragmentInput(device,texture) || texture.textureType!=expected)
        return false;
    const auto format=sampledFormat(texture.pixelFormat);
    if (shape==Group::depth2D) return air::sampledDepth(format);
    if (shape==Group::read2D || shape==Group::readUInt2D)
        return !air::sampledDepth(format) && (air::unsignedColor(format) || format==air::TextureFormat::R16Uint)==
               (shape==Group::readUInt2D);
    return true;
}
bool displayFeedback(xMetalTexture *target, xMetalTexture *source)
{
    return source && target.displayShaderRead && source.backing == target.backing &&
           source.pixelFormat == target.pixelFormat && source.width == target.width &&
           source.height == target.height && source.bytesPerRow == target.bytesPerRow &&
           !source.bufferOffset && !source.mipRoot;
}
bool renderTargetAlias(xMetalTexture *target, xMetalTexture *source)
{
    if (!source || !target || !source.backing || source.backing != target.backing ||
        target.sampleCount != 1 || target.storageMode == MTLStorageModeMemoryless ||
        (target.isFramebufferOnly && !target.displayShaderRead) ||
        source.textureType != MTLTextureType2D || source.bufferOffset || source.bufferBytesPerRow)
        return false;
    if (![xMetalTexture format:target.pixelFormat compatibleWith:source.pixelFormat
                       storage:target.storageMode optimized:target.allowGPUOptimizedContents] ||
        colorImageFormat(source.pixelFormat) == xmetal::a8xx::Format::Invalid)
        return false;
    if (!target.mipRoot) {
        return !source.mipRoot && source.width == target.width && source.height == target.height &&
               source.bytesPerRow == target.bytesPerRow;
    }
    return source.mipRoot && source.mipRoot.backing == target.mipRoot.backing &&
           source.mipBase <= target.mipRoot.mipmapLevelCount &&
           source.mipmapLevelCount <= target.mipRoot.mipmapLevelCount - source.mipBase;
}
bool fragmentOutput(xMetalDevice *device,xMetalTexture *texture,MTLPixelFormat format=MTLPixelFormatRGBA16Float)
{
    return object_getClass(texture)==xMetalTexture.class && texture.device==device &&
           (shaderUsage(texture.usage)&2) && texture.storageMode==MTLStorageModeShared &&
           texture.textureType==MTLTextureType2D && texture.pixelFormat==format &&
           texture.sampleCount==1 && texture.mipmapLevelCount==1 && !texture.mipRoot && !texture.bufferOffset &&
           sampledSwizzle(texture.swizzle) == xmetal::a8xx::identitySwizzle;
}
using VertexStrides = std::array<uint32_t,31>;
struct SamplerClamp { float low=-1, high=0; };
using SamplerClamps = std::array<SamplerClamp,16>;

struct StageSamples {
    xMetalTexture *textures[32]{};
    xMetalSamplerState *samplers[16]{};
    SamplerClamps clamps{};
};

struct StageBindings {
    xMetalBuffer *buffers[31]{};
    id tables[31]{};
    NSUInteger offsets[31]{};
    CapturedData bytes[31]{};
    uint32_t bufferMask = 0, tableMask = 0, bytesMask = 0;

    bool bind(xMetalDevice *device, xMetalBuffer *buffer, NSUInteger offset, NSUInteger index)
    {
        if (index >= 31 || (!buffer && offset) ||
            (buffer && (object_getClass(buffer) != xMetalBuffer.class || buffer.device != device ||
                        offset >= buffer.length))) return false;
        const uint32_t bit = 1u << index;
        buffers[index] = buffer;
        if (buffer) {
            bufferMask |= bit;
            if (tableMask & bit) {
                tables[index] = nil;
                tableMask &= ~bit;
            }
        } else {
            bufferMask &= ~bit;
            if (tableMask & bit) tables[index] = nil;
            tableMask |= bit; // TableBindings.inc assigns tables[index] directly after bind(nil,0,index).
        }
        offsets[index] = offset;
        if (bytesMask & bit) {
            bytes[index].reset();
            bytesMask &= ~bit;
        }
        return true;
    }
    IOReturn capture(Session *session, const void *src, NSUInteger length, NSUInteger index,
                     InlineArena *arena = nullptr)
    {
        if (index >= 31 || !session || !src || !length || length > 4096) return kIOReturnBadArgument;
        try {
            auto data = arena ? arena->capture(*session, src, length) :
                        length <= 64 ? Snapshot<64>::copy(*session, src, length) :
                        length <= 256 ? Snapshot<256>::copy(*session, src, length) :
                                        Snapshot<4096>::copy(*session, src, length);
            if (!data) return kIOReturnBadArgument;
            bytes[index] = std::move(data);
        } catch (const std::bad_alloc &) {
            return kIOReturnNoMemory;
        }
        const uint32_t bit = 1u << index;
        bytesMask |= bit;
        offsets[index] = 0;
        if (bufferMask & bit) { buffers[index] = nil; bufferMask &= ~bit; }
        if (tableMask & bit) { tables[index] = nil; tableMask &= ~bit; }
        return kIOReturnSuccess;
    }
    void clear()
    {
        for (uint32_t m = bufferMask; m; m &= m - 1) buffers[__builtin_ctz(m)] = nil;
        for (uint32_t m = tableMask; m; m &= m - 1) tables[__builtin_ctz(m)] = nil;
        for (uint32_t m = bytesMask; m; m &= m - 1) bytes[__builtin_ctz(m)].reset();
        bufferMask = tableMask = bytesMask = 0;
    }
};

// Only the driver can create these records. Application setBytes retains
// its 4096-byte limit and cannot substitute a pointer table or a stream.
struct InstanceRecords final : InlineData {
    std::unique_ptr<uint8_t[]> storage;
    InstanceRecords(std::unique_ptr<uint8_t[]> data,size_t length)
        : InlineData(data.get(),length), storage(std::move(data)) {}
};

// setBytes snapshots contain resource IDs, never a borrowed CPU pointer.
// Both kinds of source are resolved against the same submission residency.
template<class BufferRef> struct GraphicsTable {
    BufferRef buffer{};
    NSUInteger offset=0;
    CapturedData bytes{};
};

struct GraphicsArguments {
    using Table = GraphicsTable<xMetalBuffer *>;
    std::vector<Table> tables;
    std::vector<xMetalBuffer *> buffers;
    std::vector<xMetalTexture *> textures;
    // A direct texture is a captured binding, not a declaration that
    // authorizes other indirect accesses to the same resource.
    std::vector<xMetalTexture *> bankTextures;
};

struct TransformInputs {
    LiveProgram variant;
    xMetalBuffer *indices = nil, *lookup = nil, *byteBuffer = nil;
    xMetalBuffer *triangleFactors = nil;
    NSUInteger triangleOffset = 0;
    xMetalBuffer *vertexLookup=nil, *vertexBytes=nil;
    xMetalBuffer *extraReads[Transformed::extraReadLimit]{};
    xMetalBuffer *vertexExtra[Transformed::extraReadLimit]{};
    GraphicsArguments indirect[2];
    xMetalTexture *vertexTextures[Transformed::maxSamples]{};
    xMetalSamplerState *vertexSamplers[Transformed::maxSamples]{};
    xMetalBuffer *vertices[geometry::maxAttributes]{};
    xMetalBuffer *vs[geometry::maxUniforms]{}, *fs[geometry::maxUniforms]{};
    xMetalTexture *target[geometry::maxTargets]{};
    xMetalTexture *storage=nil, *packedStorage=nil;
    xMetalTexture *textures[Transformed::maxSamples]{};
    GraphicsArguments::Table arguments[Transformed::maxSamples]{};
    xMetalSamplerState *samplers[Transformed::maxSamples]{};
};

#if defined(XMETAL_DRIVER_BUNDLE)
// Only accepted encodes. Extents do not identify UV transforms or retired frames.
static void traceDisplay(xMetalRenderPipelineState *state,const air::InterpolatedLayout &f,
                         const TransformInputs &in,const Transformed &p)
{
    constexpr auto relaxed=std::memory_order_relaxed;
    static std::atomic<uint64_t> seen[12]{};
    if (seen[11].load(relaxed) || !p.targetCount) return;
    auto scale=[](const auto &s) -> unsigned {
        for (unsigned n=1;n<=4;++n)
            if (s.width*n==OwnedSurface::width && s.height*n==OwnedSurface::height) return n;
        return 0;
    };
    const auto &dst=p.targets[0];
    const unsigned to=scale(dst);
    if (!to) return;
    const unsigned family=state.displayFamily, msaa=unsigned(in.target[0].sampleCount);
    const bool gamma=f.lookupIndex==7 && f.lookupBytes==131072;
    const bool partial=p.scissor && (p.scissor->width!=dst.width || p.scissor->height!=dst.height);
    const unsigned flags=gamma | (partial<<1) | ((p.raster.width!=0)<<2) | (f.explicitLevel()<<3);
    unsigned mask=0;
    for (unsigned i=0;i<f.sampleCount();++i) if (scale(p.sources[i])) mask|=1u<<i;
    if (!mask && !family && !f.framebufferMask) return;
    do {
        const unsigned i=mask ? __builtin_ctz(mask) : 0;
        const auto &src=p.sources[i];
        const unsigned from=mask ? scale(src) : 0;
        const auto a=from ? f.sample(i).inlineSampler : air::InlineSampler{};
        const auto &s=p.samplers[i];
        const unsigned min=a.enabled ? (a.bicubic ? 3u : 1u+a.linearMin) : unsigned(s.minFilter);
        const unsigned mag=a.enabled ? (a.bicubic ? 3u : 1u+a.linearMag) : unsigned(s.magFilter);
        const unsigned mip=a.enabled ? (a.mipLinear ? 2u : unsigned(a.mipNearest)) : unsigned(s.mip);
        const unsigned norm=a.enabled ? !a.pixel : s.normalized;
        const unsigned filter=from ? min | (mag<<2) | (mip<<4) | (norm<<6) | (a.enabled<<7) : 0;
        const unsigned mips=from ? src.levels | (src.chain.base<<4) : 0;
        const uint64_t key=(from?uint64_t(src.format):0) | (uint64_t(dst.format)<<8) | (uint64_t(p.storage.format)<<16) |
            (uint64_t(filter)<<24) | (uint64_t(family)<<32) | (uint64_t(to)<<36) | (uint64_t(from)<<39) |
            (uint64_t(flags)<<42) | (uint64_t(msaa)<<46) | (uint64_t(mips)<<49) |
            (uint64_t(f.framebufferMask!=0)<<57) | (uint64_t(f.sampleCount())<<58);
        for (auto &slot : seen) {
            auto old=slot.load(relaxed);
            if (!old && slot.compare_exchange_strong(old,key,relaxed)) {
                os_log(OS_LOG_DEFAULT,"xMetal display family=%u src=%ux%u/%u rt0=%ux%u/%u store=%u msaa=%u reads=%u "
                    "view=%ux%u clipped=%u min=%u mag=%u mip=%u norm=%u inline=%u levels=%u base=%u explicit=%u fetch=%u lut7=%u",
                    family,from?src.width:0u,from?src.height:0u,from?unsigned(in.textures[i].pixelFormat):0u,
                    dst.width,dst.height,
                    unsigned(in.target[0].pixelFormat),unsigned(in.storage.pixelFormat),msaa,f.sampleCount(),
                    p.raster.width?unsigned(p.raster.width):dst.width,p.raster.height?unsigned(p.raster.height):dst.height,
                    unsigned(partial),filter&3,(filter>>2)&3,(filter>>4)&3,(filter>>6)&1,filter>>7,
                    mips&15,mips>>4,unsigned(f.explicitLevel()),
                    f.framebufferMask,unsigned(gamma));
                break;
            }
            if (old==key) break;
        }
        mask&=mask-1;
    } while (mask);
}
#endif

// Keep references in a separate object so that an unretained command can
// copy all values, including setBytes snapshots, without capturing its owner.
struct TransformHandles {
    LiveProgram variant;
    using BufferHandle = BorrowedResources::Handle<xMetalBuffer>;
    BufferHandle indices{}, lookup{}, byteBuffer{};
    BufferHandle triangleFactors{};
    NSUInteger triangleOffset = 0;
    BufferHandle vertexLookup{}, vertexBytes{};
    BufferHandle extraReads[Transformed::extraReadLimit]{};
    BufferHandle vertexExtra[Transformed::extraReadLimit]{};
    struct Arguments {
        std::vector<GraphicsTable<BufferHandle>> tables;
        std::vector<BufferHandle> buffers;
        std::vector<BorrowedResources::Handle<xMetalTexture>> textures,bankTextures;
    } indirect[2];
    BorrowedResources::Handle<xMetalTexture> vertexTextures[Transformed::maxSamples]{};
    BorrowedResources::Handle<xMetalSamplerState> vertexSamplers[Transformed::maxSamples]{};
    GraphicsTable<BufferHandle> arguments[Transformed::maxSamples]{};
    BufferHandle vertices[geometry::maxAttributes]{};
    BufferHandle vs[geometry::maxUniforms]{}, fs[geometry::maxUniforms]{};
    BorrowedResources::Handle<xMetalTexture> target[geometry::maxTargets]{}, textures[Transformed::maxSamples]{};
    BorrowedResources::Handle<xMetalTexture> storage{}, packedStorage{};
    BorrowedResources::Handle<xMetalSamplerState> samplers[Transformed::maxSamples]{};

    TransformHandles(BorrowedResources &bindings, const TransformInputs &input) : variant(input.variant)
    {
        indices = bindings.bind(input.indices);
        triangleFactors=bindings.bind(input.triangleFactors);
        triangleOffset=input.triangleOffset;
        storage = bindings.bind(input.storage);
        packedStorage = bindings.bind(input.packedStorage);
        lookup = bindings.bind(input.lookup);
        byteBuffer = bindings.bind(input.byteBuffer);
        vertexLookup=bindings.bind(input.vertexLookup);
        vertexBytes=bindings.bind(input.vertexBytes);
        for (size_t i=0;i<std::size(extraReads);++i) {
            extraReads[i]=bindings.bind(input.extraReads[i]);
            vertexExtra[i]=bindings.bind(input.vertexExtra[i]);
        }
        for (unsigned i=0;i<2;++i) {
            for (const auto &t:input.indirect[i].tables)
                indirect[i].tables.push_back({bindings.bind(t.buffer),t.offset,t.bytes});
            for (auto *b:input.indirect[i].buffers) indirect[i].buffers.push_back(bindings.bind(b));
            for (auto *t:input.indirect[i].textures) indirect[i].textures.push_back(bindings.bind(t));
            for (auto *t:input.indirect[i].bankTextures) indirect[i].bankTextures.push_back(bindings.bind(t));
        }
        for (size_t i = 0; i < std::size(vertices); ++i) vertices[i] = bindings.bind(input.vertices[i]);
        for (size_t i = 0; i < std::size(vs); ++i) {
            vs[i] = bindings.bind(input.vs[i]);
            fs[i] = bindings.bind(input.fs[i]);
        }
        for (size_t i = 0; i < std::size(target); ++i) target[i] = bindings.bind(input.target[i]);
        for (size_t i = 0; i < std::size(textures); ++i) {
            textures[i] = bindings.bind(input.textures[i]);
            const auto &t=input.arguments[i];
            arguments[i]={bindings.bind(t.buffer),t.offset,t.bytes};
            samplers[i] = bindings.descriptor(input.samplers[i]);
            vertexTextures[i]=bindings.bind(input.vertexTextures[i]);
            vertexSamplers[i]=bindings.descriptor(input.vertexSamplers[i]);
        }
    }
    TransformInputs resolve(NSArray *objects) const
    {
        TransformInputs inputs{};
        inputs.variant = variant;
        inputs.indices = indices(objects);
        inputs.triangleFactors=triangleFactors(objects);
        inputs.triangleOffset=triangleOffset;
        inputs.storage = storage(objects);
        inputs.packedStorage = packedStorage(objects);
        inputs.lookup = lookup(objects);
        inputs.byteBuffer = byteBuffer(objects);
        inputs.vertexLookup=vertexLookup(objects);
        inputs.vertexBytes=vertexBytes(objects);
        for (size_t i=0;i<std::size(extraReads);++i) {
            inputs.extraReads[i]=extraReads[i](objects);
            inputs.vertexExtra[i]=vertexExtra[i](objects);
        }
        for (unsigned i=0;i<2;++i) {
            for (const auto &t:indirect[i].tables)
                inputs.indirect[i].tables.push_back({t.buffer(objects),t.offset,t.bytes});
            for (auto b:indirect[i].buffers) inputs.indirect[i].buffers.push_back(b(objects));
            for (auto t:indirect[i].textures) inputs.indirect[i].textures.push_back(t(objects));
            for (auto t:indirect[i].bankTextures) inputs.indirect[i].bankTextures.push_back(t(objects));
        }
        for (size_t i = 0; i < std::size(vertices); ++i) inputs.vertices[i] = vertices[i](objects);
        for (size_t i = 0; i < std::size(vs); ++i) {
            inputs.vs[i] = vs[i](objects);
            inputs.fs[i] = fs[i](objects);
        }
        for (size_t i = 0; i < std::size(target); ++i) inputs.target[i] = target[i](objects);
        for (size_t i = 0; i < std::size(textures); ++i) {
            inputs.textures[i] = textures[i](objects);
            const auto &t=arguments[i];
            inputs.arguments[i]={t.buffer(objects),t.offset,t.bytes};
            inputs.samplers[i] = samplers[i](objects);
            inputs.vertexTextures[i]=vertexTextures[i](objects);
            inputs.vertexSamplers[i]=vertexSamplers[i](objects);
        }
        return inputs;
    }
};

bool captureDraw(xMetalRenderPipelineState *state, const RenderTextures &targets, unsigned targetCount,
                 const StageBindings &vertexInputs, const StageBindings &fragmentInputs, const StageSamples *vertexSamples,
                 xMetalTexture *const (&textures)[32],
                 xMetalSamplerState *const (&samplers)[16], const VertexStrides &strides, const SamplerClamps &clamps,
                 MTLPrimitiveType type, NSUInteger first,
                 NSUInteger count, TransformInputs &in, Transformed &p, const char **reason = nullptr,
                 uint32_t rejectedTextures = 0, const CachedFragTexture *cachedTextures = nullptr,
                 const CachedFragSampler *cachedSamplers = nullptr)
{
    auto fail = [&](const char *why) {
        if (reason) *reason = why;
        return false;
    };
    using sm8850gpu::draw::Primitive;
    switch (type) {
    case MTLPrimitiveTypePoint:
        if (!state.vertex->interpolated().pointSize) return fail("point-size");
        p.primitive = Primitive::Points;
        break;
    case MTLPrimitiveTypeLine: p.primitive = Primitive::Lines; break;
    case MTLPrimitiveTypeLineStrip: p.primitive = Primitive::LineStrip; break;
    case MTLPrimitiveTypeTriangle: p.primitive = Primitive::Triangles; break;
    case MTLPrimitiveTypeTriangleStrip: p.primitive = Primitive::TriangleStrip; break;
    default: return fail("primitive");
    }
    if (count > UINT32_MAX || !sm8850gpu::draw::transformed::validCount(p.primitive,uint32_t(count)) ||
        first > UINT32_MAX - (count - 1)) return fail("count");
    p.first = uint32_t(first);
    p.count = uint32_t(count);
    p.layout = *state.geometry;
    p.targetCount = targetCount;
    for (unsigned i=0;i<targetCount;++i) in.target[i] = targets[i];
    const auto writes = [&](const Buffer *b) {
        if (!b) return false;
        for (unsigned i=0;i<targetCount;++i) if (targets[i] && targets[i].backing==b) return true;
        return false;
    };
    uint32_t used = 0;
    for (unsigned i = 0; i < p.layout.count; ++i) {
        auto &attribute = p.layout.attributes[i];
        const auto index = attribute.buffer;
        if (index >= 31 || (!vertexInputs.buffers[index] && !vertexInputs.bytes[index])) return fail("vertex-buffer");
        if (bool(state.dynamicStrides & (1u << index)) != bool(strides[index])) return fail("vertex-stride");
        if (strides[index]) attribute.stride=strides[index];
        if (used & (1u << index)) continue;
        used |= 1u << index;
        const auto slot = p.bufferCount++;
        in.vertices[slot] = vertexInputs.buffers[index];
        p.vertices[slot] = {nullptr, vertexInputs.offsets[index], vertexInputs.bytes[index], index};
    }
    const auto &v = state.vertex->interpolated(), &f = state.fragment->interpolated();
    // Resolve only the live AIR visible-function-table slots. Do not mutate
    // encoder state: a subsequent pipeline may use the same index for an
    // ordinary buffer. The existing capture and borrowing paths retain the
    // validated backing allocation through submission.
    std::optional<StageBindings> vertexTables, fragmentTables;
    auto resolveTables=[&](uint32_t mask,MTLRenderStages stage,const StageBindings &src,
                           std::optional<StageBindings> &out) {
        if (!mask) return true;
        out.emplace(src);
        for (;mask;mask&=mask-1) {
            const unsigned slot=__builtin_ctz(mask);
            id table=src.tables[slot];
            if (!table || src.buffers[slot] || src.bytes[slot] || src.offsets[slot]) return false;
            auto *buffer=xMetalVisibleTableBuffer(table,state,stage);
            if (!buffer || buffer.length<8 || (buffer.length&7u) || !buffer.backing ||
                buffer.isAliasable || writes(buffer.backing) ||
                !out->bind(state.device,buffer,0,slot)) return false;
        }
        return true;
    };
    if ((used & state.vertexVisibleTables) ||
        !resolveTables(state.vertexVisibleTables,MTLRenderStageVertex,vertexInputs,vertexTables))
        return fail("vertex-function-table");
    if (!resolveTables(state.fragmentVisibleTables,MTLRenderStageFragment,fragmentInputs,fragmentTables))
        return fail("fragment-function-table");
    const auto &vs=vertexTables ? *vertexTables : vertexInputs;
    const auto &fs=fragmentTables ? *fragmentTables : fragmentInputs;
    if (v.trianglePatch!=bool(in.triangleFactors)) return fail("triangle-factors");
    auto captureTable=[&](const auto &layout,const StageBindings &stage,unsigned slot,NSUInteger field,unsigned count,
                          bool allowInline,GraphicsArguments::Table &out) {
        if (slot>=31 || !count || (field&7u)) return false;
        // Record the parent word, never a child address from CPU-visible
        // memory. Its value may still be produced by earlier GPU work.
        uint32_t required=0, seen=0;
        while (const auto *child=layout.sampleTable(slot)) {
            if (child->parent>=31 || (seen&(1u<<slot)) || field>child->bytes ||
                count>(child->bytes-field)/8 || required>child->bytes) return false;
            seen|=1u<<slot;
            required=child->parentBytes;
            slot=child->parent;
            field=child->offset;
            count=1;
            allowInline=child->constantParent;
        }
        auto *buffer=stage.buffers[slot];
        const auto &bytes=stage.bytes[slot];
        const auto base=stage.offsets[slot];
        const auto length=bytes ? bytes->size() : buffer.length;
        if (bytes ? (!allowInline || buffer) : (!buffer.backing || buffer.isAliasable || writes(buffer.backing)))
            return false;
        if ((base&7u) || base>length || required>length-base ||
            field>length-base || count>(length-base-field)/8) return false;
        out={buffer,base+field,bytes};
        return true;
    };
    for (unsigned i=0;i<2;++i) {
        const auto &layout=i ? f : v;
        const auto &stage=i ? fs : vs;
        if (layout.argumentReads.empty() && layout.sampleTables.empty() && !layout.graphicsTable.enabled()) continue;
        if ((layout.singleInstanceArguments() && (p.instanceCount!=1 || p.baseInstance)) ||
            !layout.validArgumentReads() || (!i && !layout.validVertexArguments()) ||
            (i && layout.lookupCount())) return fail("indirect-stage");
        for (const auto &r:layout.argumentReads) {
            GraphicsArguments::Table table;
            if (!captureTable(layout,stage,r.buffer,r.offset,r.count,i && (r.texture || r.sampler),table))
                return fail("indirect-table");
            in.indirect[i].tables.push_back(table);
        }
        if (layout.graphicsTable.enabled()) {
            if (!layout.graphicsTable.valid()) return fail("graphics-table");
            std::shared_ptr<Transformed::GraphicsBank> saved;
            for (const auto &bank:layout.graphicsTable.groups) {
                if (bank.directView()) {
                    const auto j=bank.directTexture;
                    auto texture=i ? textures[j] : vertexSamples ? vertexSamples->textures[j] : nil;
                    if ((i && (rejectedTextures&(1u<<j))) || !vertexSampleInput(state.device,texture,bank.shape) ||
                        writes(texture.backing)) return fail("graphics-bank-texture");
                    in.indirect[i].bankTextures.push_back(texture);
                }
                if (bank.fixed()) {
                    using namespace sm8850gpu::draw;
                    FragmentSampler s{};
                    if (bank.constantSampler) {
                        air::InlineSampler a{};
                        if (!bank.decoded(a)) return fail("graphics-bank-inline");
                        constexpr SampleWrap wraps[]{SampleWrap::ClampToZero,SampleWrap::ClampToEdge,
                                                     SampleWrap::Repeat,SampleWrap::MirrorRepeat};
                        s.s=wraps[unsigned(a.s)];
                        s.t=wraps[unsigned(a.t)];
                        s.r=wraps[unsigned(a.r)];
                        s.minFilter=a.bicubic ? SampleFilter::Cubic : a.linearMin ? SampleFilter::Linear : SampleFilter::Nearest;
                        s.magFilter=a.bicubic ? SampleFilter::Cubic : a.linearMag ? SampleFilter::Linear : SampleFilter::Nearest;
                        s.mip=a.mipLinear ? SampleMip::Linear : a.mipNearest ? SampleMip::Nearest : SampleMip::None;
                        s.normalized=true;
                    } else {
                        const auto j=bank.directSampler;
                        auto stateObject=i ? samplers[j] : vertexSamples ? vertexSamples->samplers[j] : nil;
                        if (!stateObject || !fragmentSampler(state.device,stateObject,j,s) ||
                            !s.normalized || s.compare) return fail("graphics-bank-sampler");
                        const auto &range=i ? clamps[j] : vertexSamples->clamps[j];
                        if (range.low>=0) { s.lodMin=range.low; s.lodMax=range.high; }
                    }
                    s.index=0;
                    // Capture the immutable state and any draw-time LOD override.
                    // Views still resolve at submission, after producer writes.
                    if (!saved) saved=std::make_shared<Transformed::GraphicsBank>();
                    saved->samplers.push_back(s);
                }
                for (const auto &r:{bank.textures,bank.samplers}) {
                    if (r.buffer==UINT32_MAX) continue;
                    GraphicsArguments::Table table;
                    if (!captureTable(layout,stage,r.buffer,r.offset,r.coveredIDs(),i,table)) return fail("graphics-table-span");
                    in.indirect[i].tables.push_back(table);
                }
            }
            p.banks[i ? 0 : 1]=std::move(saved);
        }
        // A shader can retain a numeric load even when all texture
        // operations were specialized away. Keep its parent independently.
        for (const auto &child:layout.sampleTables) if (child.inlineFields) {
            GraphicsArguments::Table table;
            if (!captureTable(layout,stage,child.index,0,1,false,table)) return fail("child-uniform");
            in.indirect[i].tables.push_back(table);
        }
    }
    for (const auto &record : v.vertexStreams) {
        if (record.offset) continue;
        const auto index = record.index;
        const bool indirect=v.indirectSlot(index);
        if (index >= 31 || p.bufferCount >= p.vertices.size() ||
            (!indirect && !vs.buffers[index] && !vs.bytes[index]))
            return fail("vertex-stream");
        const auto slot = p.bufferCount++;
        if (indirect) {
            p.vertices[slot].index=index;
            continue;
        }
        in.vertices[slot] = vs.buffers[index];
        p.vertices[slot] = {nullptr, vs.offsets[index], vs.bytes[index], index};
    }
    if (v.instanceSource != UINT32_MAX) {
        const auto index = v.instanceSource;
        const bool indirect=v.indirectSlot(index);
        if (index>=31 || p.bufferCount || (!indirect && !vs.buffers[index] && !vs.bytes[index]))
            return fail("instance-buffer");
        p.bufferCount=1;
        if (indirect) {
            if (!v.instanceSpan(0,UINT64_MAX,p.baseInstance,p.instanceCount)) return fail("instance-range");
            p.vertices[0].index=index;
        } else {
            const auto offset=vs.offsets[index];
            const size_t bytes=vs.bytes[index] ? vs.bytes[index]->size() : vs.buffers[index].length;
            if (!v.instanceSpan(offset,bytes,p.baseInstance,p.instanceCount)) return fail("instance-span");
            in.vertices[0]=vs.buffers[index];
            p.vertices[0]={nullptr,offset,vs.bytes[index],index};
        }
    }
    auto uniforms = [](const air::InterpolatedLayout &layout, const StageBindings &stage,
                       auto &buffers, auto &bindings) {
        if (layout.buffers.size() > bindings.size()) return false;
        unsigned i = 0;
        for (const auto &u : layout.buffers) {
            const auto index = u.index;
            if (index >= 31 || !u.alignment) return false;
            if (layout.indirectSlot(index) || layout.sampleTable(index)) {
                bindings[i++].index=index;
                continue;
            }
            const auto offset = stage.offsets[index];
            const auto data = stage.bytes[index];
            auto buffer = stage.buffers[index];
            if (layout.graphicsTable.runtime()) {
                if (!layout.validSampleAxes() || bool(data)==bool(buffer) || (offset&7)) return false;
                const auto bytes=data ? data->size() : buffer.length;
                if (offset>bytes) return false;
                const auto rows=layout.graphicsTable.completeRows(bytes-offset);
                if (!rows) return false;
                // Only the driver constructs this uniform. The application's
                // actual argument records are captured separately above.
                try {
                    auto word=std::make_shared<Snapshot<16>>(16);
                    std::memset(word->storage,0,sizeof(word->storage));
                    std::memcpy(word->storage,&rows,sizeof(rows));
                    buffers[i]=nil;
                    bindings[i++]={nullptr,0,std::move(word),index};
                } catch (const std::bad_alloc &) { return false; }
                continue;
            }
            if (!buffer && !data) {
                if (stage.tables[index] || u.bytes > XMETAL_IR3_UNIFORM_BYTES) return false;
                buffers[i] = nil;
                bindings[i++] = {nullptr, 0, zeroUniformPage(), index};
                continue;
            }
            const size_t length = data ? data->size() : buffer.length;
            const size_t requiredAlign = (buffer && buffer.storageMode == MTLStorageModePrivate)
                                             ? size_t(4) : size_t(u.alignment);
            if (offset % requiredAlign || offset > length || u.bytes > length - offset) return false;
            buffers[i] = buffer;
            bindings[i++] = {nullptr, offset, data, index};
        }
        return true;
    };
    if (!uniforms(v, vs, in.vs, p.vs)) return fail("vs-uniform");
    auto vertexRead=[&](uint32_t i,size_t alignment,size_t need,xMetalBuffer *__strong &input,
                        Transformed::Binding &binding) {
        if (i>=31 || !alignment || !need) return false;
        if (v.indirectSlot(i)) {
            binding.index=i;
            return true;
        }
        auto b=vs.buffers[i];
        const auto offset=vs.offsets[i];
        const auto length=b ? b.length : vs.bytes[i] ? vs.bytes[i]->size() : 0;
        if ((b && writes(b.backing)) || offset%alignment || offset>length || need>length-offset) return false;
        input=b;
        binding={nullptr,offset,vs.bytes[i],i};
        return true;
    };
    if (v.lookupIndex==v.immutableIndex) {
        auto b=state.immutableVertexLookup;
        if (!b || b.length!=v.lookupBytes) return fail("vs-immutable-lookup");
        in.vertexLookup=b;
        p.vertexLookup={nullptr,0,{},v.immutableIndex};
    } else if (v.lookupIndex!=UINT32_MAX &&
               (v.vertexLookupShift>2 || !vertexRead(v.lookupIndex,1u<<v.vertexLookupShift,
                                                      v.lookupBytes,in.vertexLookup,p.vertexLookup)))
        return fail("vs-lookup");
    if (v.sampleCount()>std::size(in.vertexTextures)) return fail("vs-samples");
    uint32_t indirectViews=0;
    for (const auto &arg:v.argumentTextures) {
        if (arg.sample>=v.sampleCount()) return fail("vs-table-slot");
        indirectViews|=1u<<arg.sample;
    }
    for (unsigned i=0;i<v.sampleCount();++i) {
        const auto slot=v.sample(i);
        if (!slot.valid() || (slot.shape && !slot.cubemap())) return fail("vs-sample-slot");
        if (!(indirectViews&(1u<<i))) {
            auto texture=vertexSamples ? vertexSamples->textures[slot.textureIndex] : nil;
            if (v.sparseFeedback&(1u<<i)) texture=xMetalSparseFeedback(texture);
            if (!vertexSampleInput(state.device,texture,slot.shape) || writes(texture.backing)) {
#if defined(XMETAL_DRIVER_BUNDLE)
                static std::atomic<unsigned> failures{};
                if (failures.load(std::memory_order_relaxed)<8 && failures.fetch_add(1,std::memory_order_relaxed)<8) {
                    const char *why=fragmentInputReason(state.device,texture);
                    auto t=object_getClass(texture)==xMetalTexture.class ? texture : nil;
                    os_log_error(OS_LOG_DEFAULT,
                        "xMetal vertex texture rejected slot=%{public}u shape=%{public}u reason=%{public}s "
                        "pixel=%{public}lu type=%{public}lu storage=%{public}lu usage=%{public}lx samples=%{public}lu",
                        unsigned(slot.textureIndex),unsigned(slot.shape),why ?: (writes(texture.backing)?"alias":"shape"),
                        t.pixelFormat,t.textureType,t.storageMode,t.usage,t.sampleCount);
                }
#endif
                return fail("vs-texture");
            }
            in.vertexTextures[i]=texture;
        }
        if (slot.inlineSampler.enabled || v.indirectSampler(i)) continue;
        auto sampler=vertexSamples ? vertexSamples->samplers[slot.samplerIndex] : nil;
        if (!sampler || !fragmentSampler(state.device,sampler,slot.samplerIndex,p.vertexSamplers[i]))
            return fail("vs-sampler");
        if ((v.sparseFeedback&(1u<<i)) && !validSparseSampler(p.vertexSamplers[i])) return fail("vs-sparse-filter");
        in.vertexSamplers[i]=sampler;
        const auto &range=vertexSamples->clamps[slot.samplerIndex];
        if (range.low>=0) {
            p.vertexSamplers[i].lodMin=range.low;
            p.vertexSamplers[i].lodMax=range.high;
        }
    }
    if (v.byteBufferIndex!=UINT8_MAX) {
        if (v.bufferElementShift>2) return fail("vs-bytes");
        const auto width=1u<<v.bufferElementShift;
        if (!vertexRead(v.byteBufferIndex,width,width,in.vertexBytes,p.vertexBytes)) return fail("vs-bytes");
    }
    for (unsigned i=0;i<v.extraReadCount();++i) {
        const auto r=v.extraReads[i];
        if (r.shift>2 || !vertexRead(r.index,1u<<r.shift,1u<<r.shift,in.vertexExtra[i],p.vertexExtra[i]))
            return fail("vs-extra-buffer");
    }
    auto fsUniformsValid = [&]() -> bool {
        if (f.buffers.size() > p.fs.size()) return false;
        for (const auto &u : f.buffers) {
            const auto index = u.index;
            if (index >= 31 || !u.alignment) return false;
            if (f.indirectSlot(index) || f.sampleTable(index)) continue;
            const auto offset = fs.offsets[index];
            const auto &data = fs.bytes[index];
            auto buffer = fs.buffers[index];
            if (f.graphicsTable.runtime()) {
                if (!f.validSampleAxes() || bool(data) == bool(buffer) || (offset & 7)) return false;
                const auto bytes = data ? data->size() : buffer.length;
                if (offset > bytes || !f.graphicsTable.completeRows(bytes - offset)) return false;
                continue;
            }
            if (!buffer && !data) {
                if (fs.tables[index] || u.bytes > XMETAL_IR3_UNIFORM_BYTES) return false;
                continue;
            }
            const size_t length = data ? data->size() : buffer.length;
            const size_t requiredAlign = (buffer && buffer.storageMode == MTLStorageModePrivate)
                                             ? size_t(4) : size_t(u.alignment);
            if (offset % requiredAlign || offset > length || u.bytes > length - offset) return false;
        }
        return true;
    };
    if (!fsUniformsValid()) return fail("fs-uniform");
    if (auto variant = f.argumentReads.empty() && f.sampleTables.empty() && !f.graphicsTable.enabled() ? [state controlVariant:fs.bytes] : LiveProgram{}) {
        if (uniforms(variant->primary->interpolated(), fs, in.fs, p.fs)) {
            in.variant = std::move(variant);
        } else {
            p.fs = {};
            for (auto &b : in.fs) b = nil;
            if (!uniforms(f, fs, in.fs, p.fs)) return fail("fs-uniform");
        }
    } else if (!uniforms(f, fs, in.fs, p.fs)) {
        return fail("fs-uniform");
    }
    const auto &liveShader = in.variant ? *in.variant->primary : *state.fragment;
    const auto &live = liveShader.interpolated();
    if (live.storageIndex!=UINT32_MAX) {
        if (live.storageIndex>=std::size(textures) || targetCount!=live.framebufferCount()) return fail("storage-slot");
        auto t=textures[live.storageIndex];
        const auto *ct = cachedTextures ? &cachedTextures[live.storageIndex] : nullptr;
        const bool outOk = (ct && ct->valid && ct->texture == (__bridge const void *)t)
                               ? ct->validOutput16F : fragmentOutput(state.device,t);
        const Buffer *tBacking = (ct && ct->valid && ct->texture == (__bridge const void *)t)
                                     ? ct->backing : t.backing;
        if (!outOk || writes(tBacking) || t.width!=targets[0].width ||
            t.height!=targets[0].height) return fail("storage-output");
        in.storage=t;
        if (live.packedStorageIndex!=UINT32_MAX) {
            if (live.packedStorageIndex>=std::size(textures)) return fail("packed-storage-slot");
            auto packed=textures[live.packedStorageIndex];
            const auto *cp = cachedTextures ? &cachedTextures[live.packedStorageIndex] : nullptr;
            const bool packedOk = (cp && cp->valid && cp->texture == (__bridge const void *)packed)
                                      ? cp->validOutputR16U : fragmentOutput(state.device,packed,MTLPixelFormatR16Uint);
            const Buffer *pBacking = (cp && cp->valid && cp->texture == (__bridge const void *)packed)
                                         ? cp->backing : packed.backing;
            if (!packedOk || writes(pBacking) ||
                pBacking==tBacking || packed.width!=t.width || packed.height!=t.height)
                return fail("packed-storage-output");
            in.packedStorage=packed;
        }
    }
    if (live.lookupIndex != UINT32_MAX) {
        const auto slot = live.lookupIndex;
        const bool immutable=slot==live.immutableIndex;
        if ((!immutable && slot>=31) || !live.lookupBytes) return fail("fs-lookup-slot");
        auto b = immutable ? state.immutableLookup : fs.buffers[slot];
        const auto data = immutable ? CapturedData{} : fs.bytes[slot];
        const auto offset = immutable ? 0 : fs.offsets[slot];
        const size_t length = data ? data->size() : b.length;
        if ((!b && !data) || (offset & 1) || offset > length || live.lookupBytes > length - offset ||
            (b && writes(b.backing))) return fail("fs-lookup-range");
        in.lookup = b;
        p.lookup = {nullptr, offset, data, slot};
    }
    if (live.byteBufferIndex != UINT8_MAX) {
        const auto slot = live.byteBufferIndex;
        if (slot >= 31) return fail("fs-bytes-slot");
        auto b = fs.buffers[slot];
        const auto data = fs.bytes[slot];
        const auto offset = fs.offsets[slot];
        const size_t length = data ? data->size() : b.length;
        if ((!b && !data) || !live.byteBufferSpan(offset,length) || (b && writes(b.backing)))
            return fail("fs-bytes-range");
        in.byteBuffer = b;
        p.byteBuffer = {nullptr, offset, data, slot};
    }
    for (unsigned i=0;i<live.extraReadCount();++i) {
        const auto &read=live.extraReads[i];
        const auto slot=read.index;
        if (slot>=31 || read.shift>2) return fail("fs-extra-buffer-slot");
        auto b=fs.buffers[slot];
        const auto data=fs.bytes[slot];
        const auto offset=fs.offsets[slot];
        const auto width=1u<<read.shift;
        if ((!b && !data) || offset%width || live.byteBufferSpan(offset,data ? data->size() : b.length)<width ||
            (b && writes(b.backing))) return fail("fs-extra-buffer-range");
        in.extraReads[i]=b;
        p.extraReads[i]={nullptr,offset,data,slot};
    }
    if (live.sampleCount() > std::size(in.textures)) return fail("sample-count");
    for (const auto &a:live.argumentTextures) {
        if (a.sample>=live.sampleCount() || !captureTable(live,fs,a.buffer,a.offset,1,true,in.arguments[a.sample]))
            return fail("arg-range");
    }
    for (unsigned i = 0; i < live.sampleCount(); ++i) {
        const auto slot = live.sample(i);
        if (!slot.valid()) return fail("sample-slot");
        if (!in.arguments[i].buffer && !in.arguments[i].bytes) {
            if (!in.textures[i] && slot.textureIndex < 32 &&
                (rejectedTextures & (1u << slot.textureIndex))) {
                return fail("sample-texture-rejected-at-bind");
            }
            auto texture = in.textures[i] ?: textures[slot.textureIndex];
            const bool fromBound = !in.textures[i] && !(live.sparseFeedback & (1u << i));
            if (live.sparseFeedback&(1u<<i)) texture=xMetalSparseFeedback(texture);
            if (!texture) {
                if (!(live.nullCheckedSamples & (1u << i)))
                    return fail("sample-texture-nil");
                p.sources[i].nullTexture = true;
            } else {
                const auto *ct = (fromBound && cachedTextures && slot.textureIndex < 32)
                                     ? &cachedTextures[slot.textureIndex] : nullptr;
                const bool cacheHit = ct && ct->valid && ct->texture == (__bridge const void *)texture;
                const char *why = cacheHit ? ct->inputReason : fragmentInputReason(state.device, texture);
                if (why) {
                    return fail(std::strcmp(why, "framebuffer-only") == 0 ? "sample-texture-fb-only" :
                                std::strcmp(why, "usage") == 0 ? "sample-texture-usage" :
                                std::strcmp(why, "format") == 0 ? "sample-texture-format" :
                                std::strcmp(why, "type") == 0 ? "sample-texture-type" : "sample-texture");
                }
                const Buffer *texBacking = cacheHit ? ct->backing : texture.backing;
                if (writes(texBacking)) {
                    unsigned match = targetCount;
                    unsigned matches = 0;
                    for (unsigned t = 0; t < targetCount; ++t) {
                        if (targets[t] && targets[t].backing == texBacking) {
                            match = t;
                            ++matches;
                        }
                    }
                    if (matches != 1 || match >= targetCount || !renderTargetAlias(targets[match], texture))
                        return fail("sample-texture-target-alias");
                }
                in.textures[i] = texture;
            }
        }
        if (!slot.inlineSampler.enabled && !live.indirectSampler(i)) {
            in.samplers[i] = samplers[slot.samplerIndex];
            if (in.samplers[i]) {
                const auto *cs = cachedSamplers ? &cachedSamplers[slot.samplerIndex] : nullptr;
                if (cs && cs->valid && cs->sampler == (__bridge const void *)in.samplers[i]) {
                    p.samplers[i] = cs->state;
                    p.samplers[i].index = uint32_t(slot.samplerIndex);
                } else if (!fragmentSampler(state.device,in.samplers[i],slot.samplerIndex,p.samplers[i])) {
                    return fail("sample-sampler");
                }
                if ((live.sparseFeedback&(1u<<i)) && !validSparseSampler(p.samplers[i]))
                    return fail("sparse-filter");
                const auto &range=clamps[slot.samplerIndex];
                if (range.low>=0) {
                    p.samplers[i].lodMin=range.low;
                    p.samplers[i].lodMax=range.high;
                }
            } else if (p.sources[i].nullTexture && slot.samplerIndex < 16) {
                auto &s = p.samplers[i];
                s = {};
                s.index = slot.samplerIndex;
                s.minFilter = s.magFilter = sm8850gpu::draw::SampleFilter::Nearest;
                s.s = s.t = s.r = sm8850gpu::draw::SampleWrap::ClampToEdge;
                s.normalized = true;
            } else {
                return fail("sample-sampler");
            }
        }
    }
    return true;
}
}

namespace xmetal::driver {
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
// The encoder owns these references until recordTransform returns. Transfer
// the complete captured values into command-owned, stable storage there.
struct TransformCapture {
    __unsafe_unretained xMetalRenderPipelineState *state = nil;
    TransformInputs *inputs = nullptr;
    Transformed *draw = nullptr;
    void (*build)(void *ctx, xMetalRenderPipelineState *state, TransformInputs &inputs, Transformed &draw) = nullptr;
    void *ctx = nullptr;
    bool *discard = nullptr;
};
#endif

struct RecordedTransform {
    xMetalRenderPipelineState *_state = nil;
    TransformInputs _in;
    std::shared_ptr<const Transformed> _draw;
    // Resolution through queue residency can yield resources absent from
    // the explicit useResource arrays. Keep those alive for batch assembly.
    std::vector<xMetalTexture *> _bankViews;

    RecordedTransform() = default;
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
    explicit RecordedTransform(const TransformCapture &capture)
        : _state(capture.state)
    {
        auto storage = std::make_shared<Transformed>();
        if (capture.build) {
            capture.build(capture.ctx, _state, _in, *storage);
        } else {
            if (capture.inputs) _in = std::move(*capture.inputs);
            if (capture.draw) *storage = std::move(*capture.draw);
        }
        _draw = std::move(storage);
    }
#endif
    bool maySplitBatch() const
    {
        if (_in.triangleFactors || !_in.indirect[0].tables.empty() || !_in.indirect[1].tables.empty())
            return true;
        // Fragment texture IDs are captured separately from parent tables.
        const auto *fs = _in.variant ? _in.variant->primary.get() : _state.fragment;
        return !fs->interpolated().argumentTextures.empty();
    }
    IOReturn append(Session::Batch &, bool commandOwned = false);
};

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
TransformStore::TransformStore() = default;
TransformStore::~TransformStore() = default;
void TransformStore::clear() { blocks_.clear(); }
RecordedTransform *TransformStore::capture(const TransformCapture &capture)
{
    // A single draw pays for a single record. Cap subsequent blocks so
    // a long frame never has to relocate its large, ARC-owned snapshots.
    if (blocks_.empty() || blocks_.back().size() == blocks_.back().capacity()) {
        std::vector<RecordedTransform> block;
        block.reserve(blocks_.empty() ? 1 : std::min<size_t>(16, 2 * blocks_.back().size()));
        blocks_.push_back(std::move(block));
    }
    auto *slot = &blocks_.back().emplace_back(capture);
    if (capture.discard && *capture.discard) {
        blocks_.back().pop_back();
        return nullptr;
    }
    return slot;
}
bool TransformStore::maySplitBatch(const RecordedTransform &draw)
{
    return draw.maySplitBatch();
}
IOReturn TransformStore::append(RecordedTransform &draw, Session::Batch &batch)
{
    return draw.append(batch, true);
}
#endif
}

@interface xMetalTransformDraw : NSObject <xMetalRecordedWork>
- (instancetype)initWithState:(xMetalRenderPipelineState *)state inputs:(const TransformInputs &)inputs
                         draw:(const Transformed &)draw;
@end

@implementation xMetalTransformDraw {
    RecordedTransform _record;
}
- (BOOL)maySplitBatch { return _record.maySplitBatch(); }
- (instancetype)initWithState:(xMetalRenderPipelineState *)state inputs:(const TransformInputs &)inputs
                   sharedDraw:(std::shared_ptr<const Transformed>)draw
{
    if ((self = [super init])) {
        _record._state = state;
        _record._in = inputs;
        _record._draw = std::move(draw);
    }
    return self;
}
- (instancetype)initWithState:(xMetalRenderPipelineState *)state inputs:(const TransformInputs &)inputs
                         draw:(const Transformed &)draw
{
    return [self initWithState:state inputs:inputs sharedDraw:std::make_shared<Transformed>(draw)];
}
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    const auto state = bindings.pipeline(_record._state);
    const TransformHandles handles(bindings, _record._in);
    const std::shared_ptr<const Transformed> draw = _record._draw;
    return ^id<xMetalRecordedWork>(NSArray *resolved) {
        return [[xMetalTransformDraw alloc] initWithState:state(resolved) inputs:handles.resolve(resolved) sharedDraw:draw];
    };
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    return _record.append(batch);
}
@end

IOReturn xmetal::driver::RecordedTransform::append(Session::Batch &batch, bool commandOwned)
{
    if (!_draw) return kIOReturnBadArgument;
    const auto *fs = _in.variant ? _in.variant->primary.get() : _state.fragment;
    const auto &fragment = fs->interpolated();
    const auto &vertex = _state.vertex->interpolated();
    const auto direct = [](const air::InterpolatedLayout &layout) {
        return layout.argumentReads.empty() && layout.argumentTextures.empty() &&
               layout.sampleTables.empty() && !layout.graphicsTable.enabled();
    };
    std::shared_ptr<Transformed> resolved;
    if (commandOwned && _draw.use_count()==1 && !_in.triangleFactors && direct(vertex) && direct(fragment)) {
        // TransformStore created this object as writable. Only direct bindings
        // are updated here, and reapplying them is idempotent. A prior batch
        // that still owns the draw, or any deferred resource lookup, needs an
        // independent snapshot.
        resolved = std::const_pointer_cast<Transformed>(_draw);
    } else {
        try {
            resolved = std::make_shared<Transformed>(*_draw);
        } catch (const std::bad_alloc &) {
            return kIOReturnNoMemory;
        }
    }
    auto &p = *resolved;
    // Resolve inputs only after preceding uploads. A pending GPU producer
    // must retire before inspecting a factor, selector or pointer.
    auto read=[&](const Buffer *b,size_t offset,void *dst,size_t size)->IOReturn {
        if (batch.hasPendingWrite(b,offset,size)) return kXMetalBatchSplitRequired;
        return batch.readBuildInput(b,offset,dst,size) ? kIOReturnSuccess : kIOReturnBadArgument;
    };
    auto readID=[&](const GraphicsArguments::Table &table,NSUInteger extra,MTLResourceID &token)->IOReturn {
        const auto &bytes=table.bytes;
        const auto length=bytes ? bytes->size() : table.buffer.length;
        if (table.offset>length || extra>length-table.offset || sizeof(token)>length-table.offset-extra)
            return kIOReturnBadArgument;
        const auto at=table.offset+extra;
        if (!bytes) return read(table.buffer.backing,at,&token,sizeof(token));
        std::memcpy(&token,bytes->data()+at,sizeof(token));
        return kIOReturnSuccess;
    };
    if (_in.triangleFactors) {
        p.triangleFactors.emplace();
        static_assert(sizeof(*p.triangleFactors)==sizeof(MTLTriangleTessellationFactorsHalf));
        if (auto e=read(_in.triangleFactors.backing,_in.triangleOffset,
                        p.triangleFactors->data(),sizeof(*p.triangleFactors))) return e;
    }
    if (_in.indices) p.indices.buffer = _in.indices.backing;
    if (_in.lookup) p.lookup.buffer = _in.lookup.backing;
    if (_in.byteBuffer) p.byteBuffer.buffer = _in.byteBuffer.backing;
    for (unsigned i=0;i<p.extraReads.size();++i)
        if (_in.extraReads[i]) p.extraReads[i].buffer=_in.extraReads[i].backing;
    for (unsigned i=0;i<p.vertexExtra.size();++i)
        if (_in.vertexExtra[i]) p.vertexExtra[i].buffer=_in.vertexExtra[i].backing;
    if (_in.vertexLookup) p.vertexLookup.buffer=_in.vertexLookup.backing;
    if (_in.vertexBytes) p.vertexBytes.buffer=_in.vertexBytes.backing;
    auto surface = [](xMetalTexture *t) -> Transformed::Surface {
        Transformed::Surface result{t.backing, uint32_t(t.width), uint32_t(t.height), uint32_t(t.bytesPerRow),
                                     storageFormat(t.pixelFormat), shaderUsage(t.usage), t.bufferOffset};
        result.layers=uint32_t(t.textureType==MTLTextureType3D ? t.depth : textureSlices(t.textureType,t.arrayLength));
        if (auto root = t.mipRoot) {
            result.levels = uint32_t(t.mipmapLevelCount);
            result.chain = {uint16_t(root.width),uint16_t(root.height),uint8_t(root.mipmapLevelCount),
                            uint8_t(t.mipBase),root.storageMode==MTLStorageModePrivate && !root.allowGPUOptimizedContents};
        }
        return result;
    };
    for (unsigned i = 0; i < p.bufferCount; ++i)
        if (_in.vertices[i]) p.vertices[i].buffer = _in.vertices[i].backing;
    for (unsigned i = 0; i < p.vs.size(); ++i) {
        if (_in.vs[i]) p.vs[i].buffer = _in.vs[i].backing;
        if (_in.fs[i]) p.fs[i].buffer = _in.fs[i].backing;
    }
    for (unsigned i = 0; i < p.targetCount; ++i) {
        p.targets[i] = surface(_in.target[i]);
        p.targets[i].format = renderFormat(_in.target[i].pixelFormat);
        if (p.scope) {
            if (p.scope->colorBackings[i]) {
                p.targets[i].buffer = p.scope->colorBackings[i];
                p.targets[i].pitch = p.scope->colorRows[i];
            }
            if (_in.target[i].storageMode == MTLStorageModeMemoryless ||
                (i < p.scope->pass.count && p.scope->pass.attachments[i].memoryless)) {
                p.targets[i].width = p.scope->pass.size.width;
                p.targets[i].height = p.scope->pass.size.height;
                p.targets[i].levels = 1;
                p.targets[i].chain = {};
            }
        }
    }
    if (_in.storage) p.storage=surface(_in.storage);
    if (_in.packedStorage) p.packedStorage=surface(_in.packedStorage);
    auto sampled=[&](xMetalTexture *texture,Transformed::Surface &src) {
        if (!texture) return false;
        src=surface(texture);
        src.format=sampledFormat(texture.pixelFormat);
        if (!src.chain.levels) {
            src.chain.uncompressedPrivate=texture.storageMode==MTLStorageModePrivate &&
                src.buffer && src.buffer->privateImageLayout() &&
                texture.textureType==MTLTextureType2D && !texture.allowGPUOptimizedContents;
            NSUInteger offset=0,pitch=0;
            if (![texture mip:0 offset:&offset pitch:&pitch] || pitch!=src.pitch) return false;
            src.offset=offset;
        }
        src.swizzle=sampledSwizzle(texture.swizzle);
        if (wholeBufferTexture(texture)) src.usage=1;
        else if (src.buffer && src.buffer->privateLinearCube()) src.usage&=1;
        return true;
    };
    std::array<NSUInteger,Transformed::maxSamples> selectedBytes{};
    uint32_t indexedTextures=0;
    _bankViews.clear();
    NSSet *sampleReads=nil;
    std::array<GraphicsArguments::Table,Transformed::maxSamples> sources{};
    // Stage declarations and the command's residency snapshot are both
    // available now. Queue residency could still change during recording.
    for (unsigned stage=0;stage<2;++stage) {
        const auto &layout=(stage ? fs : _state.vertex)->interpolated();
        const auto &in=_in.indirect[stage];
        const auto &bank=layout.graphicsTable;
        size_t parent=layout.argumentReads.size()+bank.sourceCount();
        const auto inlineTables=std::count_if(layout.sampleTables.begin(),layout.sampleTables.end(),
                                              [](const auto &c) { return c.inlineFields; });
        if (!bank.valid() || !layout.validSampleTables() || in.tables.size()!=parent+inlineTables)
            return kIOReturnBadArgument;
        if (in.tables.empty() && layout.argumentTextures.empty()) continue;
        // A readable buffer also covers its texture views. Keep stage
        // declarations together for both address and texture lookups.
        auto reads=[NSMutableSet setWithCapacity:in.buffers.size()+in.textures.size()];
        for (auto *buffer:in.buffers) [reads addObject:buffer];
        for (auto *texture:in.textures) [reads addObject:texture];
        if (stage) sampleReads=reads;
        // A parent can feed a sampler and several views. Resolve its
        // address once per stage and expansion, then check each child
        // span. Keep captured parents intact across a batch split/retry.
        std::vector<GraphicsArguments::Table> children;
        if (!layout.sampleTables.empty()) try { children.resize(31); }
        catch (const std::bad_alloc &) { return kIOReturnNoMemory; }
        auto source=[&](uint32_t slot,uint32_t field,uint32_t count,GraphicsArguments::Table &table)->IOReturn {
            const auto *child=layout.sampleTable(slot);
            if (!child) return kIOReturnSuccess;
            if (field>child->bytes || count>(child->bytes-field)/8) return kIOReturnBadArgument;
            // Only the root word is captured. Resolve each immutable link
            // after all prior writes are visible. Reuse validated parents
            // for further fields in this stage, never across batch retries.
            std::array<decltype(child),31> path{};
            unsigned depth=0;
            while (child) {
                if (child->index>=children.size() || depth==path.size()) return kIOReturnBadArgument;
                path[depth++]=child;
                child=layout.sampleTable(child->parent);
            }
            while (depth) {
                child=path[--depth];
                auto &view=children[child->index];
                if (!view.buffer) {
                    MTLGPUAddress address=0;
                    if (table.bytes) {
                        if (table.offset>table.bytes->size() || sizeof(address)>table.bytes->size()-table.offset)
                            return kIOReturnBadArgument;
                        std::memcpy(&address,table.bytes->data()+table.offset,sizeof(address));
                    } else if (auto e=read(table.buffer.backing,table.offset,&address,sizeof(address))) return e;
                    view.buffer=xMetalResolveArgumentAddress(_state.device,address,child->bytes,child->alignment,
                                                             reads,nil,true,false,&view.offset);
                    if (!view.buffer || view.buffer.backing==_in.storage.backing ||
                        view.buffer.backing==_in.packedStorage.backing) return kIOReturnBadArgument;
                    for (unsigned j=0;j<p.targetCount;++j)
                        if (view.buffer.backing==_in.target[j].backing) return kIOReturnBadArgument;
                }
                table=view;
                if (depth) {
                    const auto *next=path[depth-1];
                    if (next->parentBytes>child->bytes || next->offset>child->bytes-8) return kIOReturnBadArgument;
                    table.offset+=next->offset;
                }
            }
            table.offset+=field;
            return kIOReturnSuccess;
        };
        // Shared tables can have pending partial blits. Snapshot only
        // the live UBO ranges via the batch, forwarding complete writes
        // and splitting before unresolved producers. GPU-only tables use
        // the normal private uniform path without a CPU readback.
        for (const auto &child:layout.sampleTables) if (child.inlineFields) {
            auto table=in.tables[parent++];
            if (auto e=source(child.index,0,1,table)) return e;
            for (size_t i=0;i<layout.buffers.size();++i) if (layout.buffers[i].index==child.index) {
                auto &binding=(stage ? p.fs : p.vs).at(i);
                if (binding.index!=child.index || binding.data || binding.buffer) return kIOReturnBadArgument;
                if (table.buffer.storageMode==MTLStorageModePrivate) {
                    binding={table.buffer.backing,table.offset,{},child.index};
                    continue;
                }
                if (child.bytes>XMETAL_IR3_UNIFORM_BYTES) return kIOReturnBadArgument;
                auto snapshot=[&](auto data)->IOReturn {
                    const auto &bin=(stage ? fs : _state.vertex)->binary();
                    for (unsigned k=0;k<bin.uniform_range_count;++k) {
                        const auto &r=bin.uniform_ranges[k];
                        if (r.slot!=i) continue;
                        if (r.source_offset>child.bytes || r.source_bytes>child.bytes-r.source_offset)
                            return kIOReturnBadArgument;
                        if (auto e=read(table.buffer.backing,table.offset+r.source_offset,
                                        data->storage+r.source_offset,r.source_bytes)) return e;
                    }
                    binding={nullptr,0,std::move(data),child.index};
                    return kIOReturnSuccess;
                };
                try {
                    const auto e=child.bytes<=64 ? snapshot(std::make_shared<Snapshot<64>>(child.bytes)) :
                        snapshot(std::make_shared<Snapshot<XMETAL_IR3_UNIFORM_BYTES>>(child.bytes));
                    if (e) return e;
                } catch (const std::bad_alloc &) { return kIOReturnNoMemory; }
            }
        }
        if (stage) for (const auto &a:layout.argumentTextures) {
            if (a.sample>=sources.size()) return kIOReturnBadArgument;
            auto &table=sources[a.sample];
            table=_in.arguments[a.sample];
            if (auto e=source(a.buffer,a.offset,1,table)) return e;
        }
        if (bank.enabled()) try {
            size_t at=layout.argumentReads.size();
            // A complete earlier blit can supply an ID directly. Subdivide
            // a partially overwritten range until each subspan is either
            // resolvable or requires the GPU producer to retire.
            auto snapshot=[&](auto &&self, const Buffer *buffer, size_t start,
                              MTLResourceID *dst, size_t count)->IOReturn {
                if (!batch.hasPendingWrite(buffer,start,count*8))
                    return batch.readBuildInput(buffer,start,dst,count*8) ? kIOReturnSuccess : kIOReturnBadArgument;
                if (count==1 || batch.hasPendingComputeWrite(buffer,start,count*8))
                    return kXMetalBatchSplitRequired;
                const auto first=count/2;
                if (auto e=self(self,buffer,start,dst,first)) return e;
                return self(self,buffer,start+8*first,dst+first,count-first);
            };
            auto out=std::make_shared<Transformed::GraphicsBank>();
            uint32_t runtime=0;
            if (bank.runtime()) {
                if (!stage || !layout.validSampleAxes() || in.tables.size()!=2) return kIOReturnBadArgument;
                const auto &first=in.tables[0], &second=in.tables[1];
                const auto bytes=first.bytes ? first.bytes->size() : first.buffer.length;
                if (first.buffer!=second.buffer || first.bytes!=second.bytes || first.offset>=bytes ||
                    second.offset!=first.offset+8) return kIOReturnBadArgument;
                runtime=bank.completeRows(bytes-first.offset);
                if (!runtime) return kIOReturnBadArgument;
            }
            out->views.resize(runtime ? runtime : bank.textureCount());
            out->samplers.resize(runtime ? runtime : bank.samplerCount());
            _bankViews.reserve(_bankViews.size()+out->views.size());
            // Private readback is bounded by one command page per chunk.
            constexpr size_t pages=sm8850gpu::blit::pageBytes/(sm8850gpu::blit::wordsPerCopy*sizeof(uint32_t));
            constexpr size_t chunk=pages*sm8850gpu::blit::pageBytes/sizeof(MTLResourceID);
            static_assert(chunk && sizeof(MTLResourceID)==8);
            std::vector<MTLResourceID> tokens;
            auto resolve=[&](const auto &span, size_t base, bool sampler, uint8_t shape=0)->IOReturn {
                const auto count=span.count;
                auto table=in.tables[at++];
                if (auto e=source(span.buffer,span.offset,span.coveredIDs(),table)) return e;
                const auto length=table.bytes ? table.bytes->size() : table.buffer.length;
                if (table.offset>length || span.coveredIDs()>(length-table.offset)/8) return kIOReturnBadArgument;
                const size_t step=span.stride/8, batchCount=1+(chunk-1)/step;
                tokens.resize(std::min<size_t>(chunk,span.coveredIDs()));
                for (size_t first=0;first<count;first+=batchCount) {
                    const size_t n=std::min<size_t>(batchCount,count-first), start=table.offset+span.stride*first;
                    const size_t entries=1+step*(n-1);
                    if (table.bytes) std::memcpy(tokens.data(),table.bytes->data()+start,8*entries);
                    else if (auto e=snapshot(snapshot,table.buffer.backing,start,tokens.data(),entries)) return e;
                    for (size_t i=0;i<n;++i) {
                        const auto slot=base+first+i;
                        if (sampler) {
                            id state=xMetalResolveResourceID(_state.device,tokens[step*i]);
                            auto &dst=out->samplers[slot];
                            if (object_getClass(state)!=xMetalSamplerState.class ||
                                ![(xMetalSamplerState *)state supportArgumentBuffers] ||
                                !fragmentSampler(_state.device,state,0,dst)) return kIOReturnBadArgument;
                            dst.index=uint32_t(slot);
                        } else {
                            auto *texture=xMetalResolveArgumentTexture(_state.device,tokens[step*i],reads,nil,true,false);
                            if (!vertexSampleInput(_state.device,texture,shape) || !sampled(texture,out->views[slot]))
                                return kIOReturnBadArgument;
                            for (unsigned j=0;j<p.targetCount;++j)
                                if (texture.backing==_in.target[j].backing) return kIOReturnBadArgument;
                            _bankViews.push_back(texture);
                        }
                    }
                }
                return kIOReturnSuccess;
            };
            const auto &saved=p.banks[stage ? 0 : 1];
            size_t views=0,states=0,fixed=0,direct=0;
            for (auto g:bank.groups) {
                if (g.runtimeRows) g.textures.count=g.samplers.count=runtime;
                if (g.directView()) {
                    if (direct>=in.bankTextures.size()) return kIOReturnBadArgument;
                    auto texture=in.bankTextures[direct++];
                    if (!vertexSampleInput(_state.device,texture,g.shape) || !sampled(texture,out->views[views]))
                        return kIOReturnBadArgument;
                    for (unsigned j=0;j<p.targetCount;++j)
                        if (texture.backing==_in.target[j].backing) return kIOReturnBadArgument;
                    _bankViews.push_back(texture);
                } else if (auto e=resolve(g.textures,views,false,g.shape)) return e;
                if (g.fixed()) {
                    if (!saved || fixed>=saved->samplers.size()) return kIOReturnBadArgument;
                    out->samplers[states]=saved->samplers[fixed++];
                    out->samplers[states].index=uint32_t(states);
                } else if (!g.fetch()) {
                    if (auto e=resolve(g.samplers,states,true)) return e;
                }
                views+=g.textures.count;
                states+=g.samplers.count;
            }
            if (direct!=in.bankTextures.size() || fixed!=(saved ? saved->samplers.size() : 0u)) return kIOReturnBadArgument;
            p.banks[stage ? 0 : 1]=std::move(out);
        } catch (const std::bad_alloc &) { return kIOReturnNoMemory; }
        std::array<Transformed::Binding,31> bound{};
        for (size_t i=0;i<layout.argumentReads.size();++i) {
            const auto &r=layout.argumentReads[i];
            auto table=in.tables[i];
            if (auto e=source(r.buffer,r.offset,r.count,table)) return e;
            if (layout.instanceArgument(r)) {
                if (stage || p.bufferCount!=1 || p.vertices[0].index!=r.index ||
                    !layout.instanceSpan(0,UINT64_MAX,p.baseInstance,p.instanceCount))
                    return kIOReturnBadArgument;
                const uint32_t end=p.baseInstance+p.instanceCount;
                if (r.count>1 && end>r.count) return kIOReturnBadArgument;
                auto resolve=[&](uint32_t entry,xMetalBuffer *__strong &buffer,NSUInteger &offset)->IOReturn {
                    MTLGPUAddress address=0;
                    if (auto e=read(table.buffer.backing,table.offset+8u*entry,&address,sizeof(address))) return e;
                    buffer=xMetalResolveArgumentAddress(_state.device,address,r.bytes,r.alignment,
                                                        reads,nil,true,false,&offset);
                    if (!buffer || buffer.backing==_in.storage.backing || buffer.backing==_in.packedStorage.backing)
                        return kIOReturnBadArgument;
                    for (unsigned n=0;n<p.targetCount;++n)
                        if (buffer.backing==_in.target[n].backing) return kIOReturnBadArgument;
                    return kIOReturnSuccess;
                };
                xMetalBuffer *buffer=nil;
                NSUInteger offset=0;
                if (r.count==1) {
                    // A single address names an ordinary, range-checked
                    // stream. Its data remains GPU resident.
                    if (auto e=resolve(0,buffer,offset)) return e;
                    if (!layout.instanceSpan(offset,buffer.length,p.baseInstance,p.instanceCount))
                        return kIOReturnBadArgument;
                    p.vertices[0]={buffer.backing,offset,{},r.index};
                } else {
                    // Only active instances require a resident pointer. Keep
                    // the prefix zeroed because VFD adds the draw base itself.
                    const size_t length=size_t(end)*r.bytes;
                    try {
                        auto data=std::make_unique<uint8_t[]>(length);
                        for (uint32_t k=p.baseInstance;k<end;++k) {
                            if (auto e=resolve(k,buffer,offset)) return e;
                            if (auto e=read(buffer.backing,offset,data.get()+size_t(k)*r.bytes,r.bytes)) return e;
                        }
                        p.vertices[0]={nullptr,0,std::make_shared<InstanceRecords>(std::move(data),length),r.index};
                    } catch (const std::bad_alloc &) {
                        return kIOReturnNoMemory;
                    }
                }
                continue;
            }
            uint32_t index=0;
            if (r.count>1) {
                const auto &s=bound.at(r.selector);
                if (!s.buffer) return kIOReturnBadArgument;
                if (auto e=read(s.buffer,s.offset+r.word,&index,sizeof(index))) return e;
                if (index>=r.count) return kIOReturnBadArgument;
            }
            if (r.sampler) {
                // Resolve preceding blits through the batch. A dispatch
                // producing the token must retire before this read.
                if (r.index>=layout.sampleCount()) return kIOReturnBadArgument;
                MTLResourceID token{};
                if (auto e=readID(table,0,token)) return e;
                id value=xMetalResolveResourceID(_state.device,token);
                const auto slot=layout.sample(r.index);
                auto &sampler=stage ? p.samplers[r.index] : p.vertexSamplers[r.index];
                if (object_getClass(value)!=xMetalSamplerState.class ||
                    ![(xMetalSamplerState *)value supportArgumentBuffers] ||
                    !fragmentSampler(_state.device,value,slot.samplerIndex,sampler))
                    return kIOReturnBadArgument;
                if (stage) _in.samplers[r.index]=value;
                else _in.vertexSamplers[r.index]=value;
                continue;
            }
            if (r.texture) {
                if (!stage) {
                    if (r.count!=1) return kIOReturnBadArgument;
                    MTLResourceID token{};
                    if (auto e=readID(table,0,token)) return e;
                    auto *texture=xMetalResolveArgumentTexture(_state.device,token,reads,nil,true,false);
                    for (unsigned j=0;j<p.targetCount;++j)
                        if (texture.backing==_in.target[j].backing) return kIOReturnBadArgument;
                    for (const auto &arg:layout.argumentTextures) {
                        if (arg.buffer!=r.buffer || arg.offset!=r.offset) continue;
                        if (arg.sample>=layout.sampleCount() ||
                            !vertexSampleInput(_state.device,texture,layout.sample(arg.sample).shape))
                            return kIOReturnBadArgument;
                        _in.vertexTextures[arg.sample]=texture;
                    }
                    continue;
                }
                for (const auto &arg:layout.argumentTextures) {
                    if (arg.buffer!=r.buffer || arg.offset!=r.offset) continue;
                    if (arg.sample>=layout.sampleCount() || sources[arg.sample].buffer!=table.buffer ||
                        sources[arg.sample].offset!=table.offset ||
                        sources[arg.sample].bytes!=table.bytes || (indexedTextures&(1u<<arg.sample)))
                        return kIOReturnBadArgument;
                    indexedTextures|=1u<<arg.sample;
                    selectedBytes[arg.sample]=8u*index;
                }
                continue;
            }
            MTLGPUAddress address=0;
            if (auto e=read(table.buffer.backing,table.offset+8u*index,&address,sizeof(address))) return e;
            NSUInteger offset=0;
            auto *buffer=xMetalResolveArgumentAddress(_state.device,address,r.bytes,r.alignment,
                                                      reads,nil,true,false,&offset);
            if (!buffer) return kIOReturnBadArgument;
            auto &slot=bound.at(r.index);
            slot={buffer.backing,offset,{},r.index};
            auto bind=[&](Transformed::Binding &b) { if (b.index==r.index) b=slot; };
            for (auto &u:(stage ? p.fs : p.vs)) bind(u);
            if (!stage) {
                for (auto &v:p.vertices) bind(v);
                bind(p.vertexLookup);
                bind(p.vertexBytes);
                for (auto &b:p.vertexExtra) bind(b);
            }
        }
    }
    for (unsigned i=0;i<vertex.sampleCount();++i)
        if (!sampled(_in.vertexTextures[i],p.vertexSources[i])) return kIOReturnBadArgument;
    for (unsigned i = 0; i < fragment.sampleCount(); ++i) {
        const auto &table=sources[i];
        if (table.buffer || table.bytes) {
            MTLResourceID token{};
            if (auto e=readID(table,selectedBytes[i],token)) return e;
            auto *value=xMetalResolveArgumentTexture(_state.device,token,sampleReads,nil,true,false);
            if (!fragmentInput(_state.device,value)) return kIOReturnBadArgument;
            _in.textures[i]=value;
        }
        if (p.sources[i].nullTexture) {
            if (_in.textures[i]) return kIOReturnBadArgument;
            continue;
        }
        if (!_in.textures[i]) return kIOReturnBadArgument;
        const auto &layout=fragment;
        const auto shape=layout.sample(i).shape;
        using Sample=xmetal::air::InterpolatedLayout::Sample;
        auto expected=shape==Sample::array2D ? MTLTextureType2DArray : shape==Sample::volume ? MTLTextureType3D :
            shape==Sample::cube ? MTLTextureTypeCube : shape==Sample::cubeArray ? MTLTextureTypeCubeArray :
            (layout.oneDimensionalTextures&(1u<<i)) ? MTLTextureType1D : MTLTextureType2D;
        if (_in.textures[i].textureType!=expected) return kIOReturnBadArgument;
        for (unsigned n=0;n<p.targetCount;++n)
            if (_in.textures[i].backing==_in.target[n].backing) return kIOReturnBadArgument;
        if (!sampled(_in.textures[i],p.sources[i])) return kIOReturnBadArgument;
    }
    const auto result=NativeDraw::appendTransformed(batch, *_state.vertex, *fs,
                                                    std::shared_ptr<const Transformed>(resolved));
#if defined(XMETAL_DRIVER_BUNDLE)
    if (!result && displayProcess()) traceDisplay(_state,fragment,_in,p);
#endif
    return result;
}

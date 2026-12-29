// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "NativeCompute.hpp"
#include "NativePrograms.hpp"
#include "NativeUpload.hpp"
#include "A840IndirectCompute.hpp"
#include "A840GeneralCompute.hpp"
#include "A840Texture.hpp"
#include "A840VectorReduction.hpp"
#include "xMetalAir.hpp"
#include <algorithm>
#include <array>
#include <cstring>
#include <functional>

namespace xmetal::driver {
namespace cs = sm8850gpu::compute;

bool NativeCompute::supports(const air::Shader &shader)
{
    return cs::elementWidth(shader) != 0;
}

IOReturn NativeCompute::execute(Session &s, const air::Shader &shader,
                                const Buffer &src, uint64_t from,
                                const Buffer &dst, uint64_t to,
                                uint32_t groupsX, uint64_t timeoutNs,
                                Completion &result, SubmissionNotice notice)
{
    result = {};
    Session::Batch batch(s, Session::Programs::OneShot);
    if (auto error = append(batch, shader, src, from, dst, to, groupsX)) return error;
    return batch.execute(timeoutNs, result, notice);
}

IOReturn NativeCompute::append(Session::Batch &batch, const air::Shader &shader,
                               const Buffer &src, uint64_t from, const Buffer &dst,
                               uint64_t to, uint32_t groupsX)
{
    return appendGrid(batch,shader,src,from,dst,to,groupsX,nullptr);
}

IOReturn NativeCompute::appendGrid(Session::Batch &batch,const air::Shader &shader,
                                   const Buffer &src,uint64_t from,const Buffer &dst,
                                   uint64_t to,uint32_t groupsX,const Buffer *scene,
                                   const std::vector<const Buffer *> &children)
{
    auto &s = batch.owner_;
    if (!groupsX || &src == &dst || src.owner_.get() != &s || dst.owner_.get() != &s)
        return batch.reject(kIOReturnBadArgument);
    const uint32_t width = cs::elementWidth(shader);
    auto *ray=shader.rayQuery();
    if (!width || bool(ray)!=bool(scene)) return batch.reject(kIOReturnUnsupported);
    if (scene && (scene->owner_.get()!=&s || scene==&src || scene==&dst || scene->contents() ||
                  !scene->storage_ || scene->storage_->privateImage || scene->storage_->surface))
        return batch.reject(kIOReturnBadArgument);
    cs::BufferExtents extent{};
    if (!cs::extents(shader, groupsX, extent) || from%(width==32?16:width) || to%cs::outputWidth(shader,width))
        return batch.reject(kIOReturnBadArgument);
    if (from > src.length_ || to > dst.length_ ||
        uint64_t(extent.sourceWords) * 4 > src.length_ - from ||
        uint64_t(extent.destinationWords) * 4 > dst.length_ - to)
        return batch.reject(kIOReturnBadArgument);
    if (!cs::supportedDevice(s.device_)) return batch.reject(kIOReturnUnsupported);
    const bool packed = cs::packsWords(shader);
    const bool strided = cs::stridedScanout(shader);
    if (packed) {
        if (!encodedScanoutBuffers(src,dst)) return batch.reject(kIOReturnNotPermitted);
        const auto pixels = dst.length_ / 4;
        // A partial final group reuses the final 64 pixels within both
        // spans. The two dispatches compute identical overlapping writes.
        if (pixels < cs::localX || from != 2*to ||
            (!to ? groupsX != pixels/cs::localX :
                   groupsX != 1 || !(pixels%cs::localX) || to/4 != pixels-cs::localX))
            return batch.reject(kIOReturnBadArgument);
    } else if (strided) {
        if (from || to) return batch.reject(kIOReturnBadArgument);
        if (!stridedScanoutBuffers(src, dst, shader.strided()))
            return batch.reject(kIOReturnNotPermitted);
    }
    Session::Batch::Access access{Session::Batch::Engine::Buffers,&src,scene,&dst,&shader,nullptr};
    if (!children.empty()) {
        if (!ray || !ray->instanced) return batch.reject(kIOReturnBadArgument);
        for (const auto *child:children) {
            if (!child || child==scene || child==&src || child==&dst || child->owner_.get()!=&s ||
                child->contents() || !child->storage_ || child->storage_->privateImage || child->storage_->surface)
                return batch.reject(kIOReturnBadArgument);
        }
        try {
            auto refs=std::make_shared<Session::Batch::DrawAccess>();
            refs->textures=children;
            access.additional=std::move(refs);
        } catch (const std::bad_alloc &) {
            return batch.reject(kIOReturnNoMemory);
        }
    } else if (ray && ray->instanced) return batch.reject(kIOReturnBadArgument);
    return batch.record(access, {},
        [&s, &shader, &src, &dst, from, to, groupsX,scene,packed,strided](auto &stage, auto &ib, NativeRenderStream *) {
            if (packed && (!stage.scanout || !encodedScanoutBuffers(src, dst)))
                return IOReturn(kIOReturnNotPermitted);
            if (strided && (!stage.scanout || !stridedScanoutBuffers(src, dst, shader.strided())))
                return IOReturn(kIOReturnNotPermitted);
            auto encode=[&](auto staging, auto &image) {
                const cs::Dispatch dispatch{
                    s.device_.chip_id, &s, s.device_.va_start, s.device_.va_size,
                    staging(0), staging(1), staging(2),
                    {&s, src.storage_->mapping, packed ? 2*dst.length_ : src.length_, (packed || strided) ? 1u : 3u},
                    {&s, dst.storage_->mapping, dst.length_, 3},
                    from, to, {groupsX, 1, 1}, {shader.binary().local_size[0], 1, 1}};
                if constexpr (std::is_same_v<std::decay_t<decltype(image)>,cs::RayImage>)
                    return cs::planRay(shader,dispatch,{&s,scene->storage_->mapping,scene->length_,3},image);
                else return cs::planBuffers(shader, dispatch, image);
            };
            if (scene) return prepare<cs::RayImage>(stage,ib,shader,encode);
            return prepare<cs::Image>(stage,ib,shader,encode);
        });
}

bool NativeCompute::supportsTextures(const air::Shader &shader)
{
    return cs::supportsTextures(shader);
}

bool NativeCompute::supportsIndirect(const air::Shader &shader)
{
    return cs::supportsIndirectCompute(shader);
}

bool NativeCompute::supportsGeneral(const air::Shader &shader)
{
    return cs::supportsGeneralCompute(shader);
}

IOReturn NativeCompute::appendVector(Session::Batch &batch,const air::Shader &shader,
                                     const Buffer &constants,uint64_t offset,
                                     const Buffer &src,uint64_t from,const Buffer &dst,uint64_t to,
                                     const a8xx::ImageSpec &view,uint32_t gx,uint32_t gy,uint32_t shared)
{
    auto &s=batch.owner_;
    if (!cs::supportedDevice(s.device_) || !cs::supportsVector(shader)) return batch.reject(kIOReturnUnsupported);
    const bool image=shader.vectorReduction()==air::VectorReduction::Texture2D;
    if (!gx || !gy || gx>UINT16_MAX || gy>UINT16_MAX || (!image && (gx!=1 || gy!=1)) ||
        shared!=shader.binary().shared_bytes) return batch.reject(kIOReturnBadArgument);
    for (auto *buffer:{&constants,&src,&dst}) {
        const auto *bo=buffer->storage_;
        if (buffer->owner_.get()!=&s || !bo || !bo->external || bo->residentProgram ||
            buffer->length_>bo->mapping.bytes || (bo->privateImage && !(image && buffer==&src)))
            return batch.reject(kIOReturnBadArgument);
    }
    const auto *u=constants.storage_;
    constexpr uint32_t bytes=sizeof(air::ReductionBounds);
    const uint64_t written=uint64_t(gx)*gy*16;
    if ((!u->surface && u->clientLength!=constants.length_) || offset%4 ||
        offset>constants.length_ || bytes>constants.length_-offset || to%16 || to>dst.length_ ||
        written>dst.length_-to || (dst.storage_==u && offset<to+written && to<offset+bytes) ||
        (image && (src.storage_==dst.storage_ || src.storage_==u || from ||
                   src.storage_->privateImage!=(view.placement!=a8xx::Placement::Linear))))
        return batch.reject(kIOReturnBadArgument);
    Session::Batch::Access access{image?Session::Batch::Engine::TextureToBuffer:Session::Batch::Engine::VectorPartials,
                                  &src,nullptr,&dst,&shader,nullptr,&constants};
    access.constantRange={offset,bytes};
    access.writeRange={to,written};
    return batch.record(access,{},[&s,&shader,&constants,&src,&dst,offset,from,to,view,gx,gy,image]
                        (auto &stage,auto &ib,NativeRenderStream *) {
        air::ReductionBounds snapshot{};
        if (!constants.storage_->readShared(offset,&snapshot,sizeof(snapshot)) ||
            (dst.storage_->surface && (dst.storage_->surface->detachIfStale() ?
                !dst.storage_->surface->detachedWritable() : !dst.storage_->surface->hostBuffer(true))) ||
            (!image && &src!=&dst && &src!=&constants && src.storage_->surface &&
             !src.storage_->surface->detachIfStale() && !src.storage_->surface->hostBuffer(false)))
            return kIOReturnBadArgument;
        return prepare<cs::VectorImage>(stage,ib,shader,[&](auto staging,auto &result) {
            const auto &size=shader.binary().local_size;
            const cs::Dispatch dispatch{
                s.device_.chip_id,&s,s.device_.va_start,s.device_.va_size,staging(0),staging(1),staging(2),
                {&s,src.storage_->mapping,src.length_,3},{&s,dst.storage_->mapping,dst.length_,3},
                from,to,{gx,gy,1},{size[0],size[1],size[2]}};
            return cs::planVector(shader,dispatch,view,snapshot,result);
        });
    });
}

IOReturn NativeCompute::executeTextures(Session &s, const air::Shader &shader, const TextureView *views,
                                        uint32_t count, uint32_t gx, uint32_t gy, uint64_t timeoutNs,
                                        Completion &result, SubmissionNotice notice,
                                        uint32_t imageblockWidth, uint32_t imageblockHeight,
                                        const air::TileArguments *tileArguments)
{
    result = {};
    Session::Batch batch(s, Session::Programs::OneShot);
    if (auto error = appendTextures(batch, shader, views, count, gx, gy, imageblockWidth,
                                    imageblockHeight, tileArguments)) return error;
    return batch.execute(timeoutNs, result, notice);
}

IOReturn NativeCompute::appendTextures(Session::Batch &batch, const air::Shader &shader,
                                       const TextureView *views, uint32_t count, uint32_t gx, uint32_t gy,
                                       uint32_t imageblockWidth, uint32_t imageblockHeight,
                                       const air::TileArguments *tileArguments, Uniforms uniforms)
{
    auto &s = batch.owner_;
    if (!supportsTextures(shader) || !cs::supportedDevice(s.device_)) return batch.reject(kIOReturnUnsupported);
    auto layout = shader.textures();
    const bool filter = layout.imageblockFilter();
    const auto side = layout.blockSide(), height = layout.blockHeight();
    std::optional<air::TileArguments> args;
    if (tileArguments) args = *tileArguments;
    if (!layout.bindTile(args) || !views || !count || count > 3 || count != layout.readCount + 1 ||
        !layout.acceptsImageblock(imageblockWidth, imageblockHeight) ||
        !gx || !gy || gx > layout.maxDimension / side || gy > layout.maxDimension / height)
        return batch.reject(kIOReturnBadArgument);
    // The native interface permits unsorted argument indices. Determine
    // the writer from the compiled layout rather than the array position.
    uint32_t x = gx * side, y = gy * height;
    for (uint32_t i = 0; i < count; ++i)
        layout.clipToSource(x, y, views[i].index, views[i].width, views[i].height);
    std::array<TextureView, 3> snapshot{};
    Session::Batch::Access access{Session::Batch::Engine::Textures, nullptr, nullptr, nullptr, &shader, nullptr};
    for (uint32_t i = 0; i < count; ++i) {
        const auto &v = views[i];
        uint32_t slot = 0;
        while (slot < layout.readCount && layout.readIndex[slot] != v.index) ++slot;
        if (!v.backing || !v.backing->storage_ || v.backing->storage_->privateImage ||
            v.backing->owner_.get() != &s || v.format != layout.format ||
            !layout.covers(slot, x, y, v.width, v.height) || !v.usage || (v.usage & ~3u))
            return batch.reject(kIOReturnBadArgument);
        if (v.bufferOffset) {
            const auto offset = *v.bufferOffset;
            if (slot >= layout.readCount || v.usage != 1 || filter || layout.implicitTile() ||
                offset > UINT32_MAX || (offset & 63) || offset > v.backing->length_ ||
                v.bytesPerRow < uint64_t(v.width) * air::colorTexelBytes(v.format) ||
                v.bytesPerRow > (v.backing->length_ - offset) / v.height)
                return batch.reject(kIOReturnBadArgument);
        }
        if (layout.mipFilter()) {
            if (v.levels<2 || v.levels>15 || v.usage!=3 || v.backing->storage_->surface ||
                v.backing!=views[0].backing || v.swizzle != a8xx::identitySwizzle) return batch.reject(kIOReturnBadArgument);
        } else if (v.levels!=1) return batch.reject(kIOReturnBadArgument);
        if (layout.implicitTile()) {
            // An imported IOSurface is never an implicit attachment or a
            // tile output. Verify private storage even for the C++ entry.
            auto *storage = v.backing->storage_;
            if (!storage || storage->surface || !storage->external || !storage->address ||
                !storage->token || storage->clientLength != v.backing->length_ ||
                v.swizzle != a8xx::identitySwizzle)
                return batch.reject(kIOReturnNotPermitted);
        }
        for (uint32_t j = 0; j < i; ++j)
            if ((!layout.mipFilter() && snapshot[j].backing == v.backing) || snapshot[j].index == v.index)
                return batch.reject(kIOReturnBadArgument);
        if (slot == layout.readCount) {
            if (v.index != layout.writeIndex || !(v.usage & 2) || v.swizzle != a8xx::identitySwizzle)
                return batch.reject(kIOReturnBadArgument);
            if (layout.readWriteImage) {
                if (!filter || !(v.usage & 1)) return batch.reject(kIOReturnBadArgument);
                access.other = v.backing;
            }
            access.write = v.backing;
        } else if (slot == 0 && (v.usage & 1)) access.read = v.backing;
        else if (layout.readCount == 2 && slot == 1 && (v.usage & 1))
            access.other = v.backing;
        else return batch.reject(kIOReturnBadArgument);
        snapshot[i] = v;
    }
    if (!access.write || (filter && !uniforms[0].buffer) ||
        (layout.filterWeights && (!filter || !uniforms[1].buffer))) return batch.reject(kIOReturnBadArgument);
    for (unsigned i = 0; i < uniforms.size(); ++i) {
        const auto &[buffer, offset, length] = uniforms[i];
        if (!buffer && !offset && !length) continue;
        const auto *bo = buffer ? buffer->storage_ : nullptr;
        const auto &slots = shader.interpolated().buffers;
        if (filter && (i >= slots.size() || slots[i].index != i)) return batch.reject(kIOReturnBadArgument);
        const uint32_t expected = filter ? slots[i].bytes : i ? 2u : 4u;
        const uint32_t alignment = filter ? slots[i].alignment : expected;
        if ((!filter && !args) || !bo || buffer->owner_.get() != &s || bo->surface || !bo->external ||
            bo->privateImage || !bo->address || !bo->token || bo->clientLength != buffer->length_ ||
            !length || length != expected || !alignment || offset % alignment || offset > buffer->length_ ||
            length > buffer->length_ - offset || access.writes(buffer))
            return batch.reject(kIOReturnBadArgument);
        if (!access.constant) {
            access.constant = buffer;
            access.constantRange = {offset, length};
        } else {
            try {
                auto extra = std::make_shared<Session::Batch::DrawAccess>();
                extra->readRanges[0] = {offset, length};
                extra->reads[extra->count++] = buffer;
                access.additional = std::move(extra);
            } catch (const std::bad_alloc &) { return batch.reject(kIOReturnNoMemory); }
        }
    }
    return batch.record(access, {}, [&s, &shader, snapshot, count, gx, gy, imageblockWidth,
                                     imageblockHeight, args, uniforms, side, height, filter](auto &stage, auto &ib, NativeRenderStream *) {
        auto constants = args;
        if (constants) {
            if (const auto &u = uniforms[0]; u.buffer) {
                const auto *p = static_cast<const uint8_t *>(u.buffer->contents()) + u.offset;
                std::memcpy(&constants->x, p, 2);
                std::memcpy(&constants->y, p + 2, 2);
            }
            if (const auto &u = uniforms[1]; u.buffer)
                std::memcpy(&constants->gain, static_cast<const uint8_t *>(u.buffer->contents()) + u.offset, 2);
        }
        auto encode = [&](auto staging, auto &image) {
            cs::TextureDispatch dispatch{
                s.device_.chip_id, &s, s.device_.va_start, s.device_.va_size,
                staging(0), staging(1), staging(2), count, {}, {gx, gy, 1}, {side, height, 1},
                imageblockWidth, imageblockHeight, constants};
            std::array<uint8_t,air::TextureLayout::filterBytes> packed;
            if (filter) {
                const auto &u = uniforms[0];
                const auto *src = static_cast<const uint8_t *>(u.buffer->contents()) + u.offset;
                if (shader.textures().mipFilter()) {
                    if (u.length!=16) return cs::Status::BadRange;
                    packed.fill(0);
                    std::memcpy(packed.data(), src, u.length);
                    uint16_t extent[2];
                    std::memcpy(extent,packed.data()+4,sizeof(extent));
                    // Paired taps overlap the next shared row at odd widths. A 1x1 mip samples directly.
                    if ((extent[0]&1) && !(extent[0]==1 && extent[1]==1)) return cs::Status::BadGrid;
                    src = packed.data();
                } else if (shader.textures().filterWeights) {
                    const auto &w = uniforms[1];
                    if (u.length != 20 || w.length != 2u*shader.textures().filterWeights || w.length > packed.size()-32)
                        return cs::Status::BadRange;
                    packed.fill(0);
                    std::memcpy(packed.data(), src, u.length);
                    std::memcpy(packed.data()+32, static_cast<const uint8_t *>(w.buffer->contents()) + w.offset, w.length);
                    src = packed.data();
                } else if (u.length != packed.size()) return cs::Status::BadRange;
                dispatch.filterBytes = src;
                dispatch.filterLength = air::TextureLayout::filterBytes;
            }
            for (uint32_t i = 0; i < count; ++i) {
                const auto &v = snapshot[i];
                const auto &bo = v.backing->storage_->mapping;
                // The caller only supplies an owned texture. Mapping identity and
                // address always come from the session while its lock is held.
                dispatch.textures[i] = {
                    {&s, bo, v.backing->length_, 3},
                    {v.index, v.format, v.usage, v.width, v.height, v.levels, 1, 1,
                     bo.handle, bo.gpuAddr, bo.bytes, v.bufferOffset.value_or(0), v.bytesPerRow, true, {}, v.swizzle},
                    v.bufferOffset.has_value()};
            }
            return cs::planTextures(shader, dispatch, image);
        };
        if (filter) return prepare<cs::FilterImage>(stage, ib, shader, encode);
        return shader.textures().implicitTile() ? prepare<cs::TileImage>(stage, ib, shader, encode)
                                                : prepare<cs::TextureImage>(stage, ib, shader, encode);
    });
}

IOReturn NativeCompute::appendIndirect(Session::Batch &batch, std::shared_ptr<const ProgramSet> program,
                                       const IndirectDispatch &d)
{
    auto &s = batch.owner_;
    if (!program || !program->primary) return batch.reject(kIOReturnBadArgument);
    const auto &shader = *program->primary;
    if (!cs::supportedDevice(s.device_) || !cs::supportsIndirectCompute(shader))
        return batch.reject(kIOReturnUnsupported);
    const auto &layout = shader.indirectCompute();
    cs::IndirectComputeCapacity cap{};
    if (!cs::indirectComputeCapacity(shader, cap)) return batch.reject(kIOReturnUnsupported);

    if (d.bufferCount != layout.buffers.size() || (d.bufferCount && !d.buffers) ||
        d.sampleCount != layout.samples.size() || (d.sampleCount && !d.samples) ||
        d.storageCount != layout.storages.size() || (d.storageCount && !d.storages))
        return batch.reject(kIOReturnBadArgument);

    for (unsigned axis = 0; axis < 3; ++axis) {
        if (!d.groups[axis] || d.groups[axis] > UINT16_MAX ||
            d.threads[axis] != layout.localSize[axis] ||
            uint64_t(d.groups[axis]) * layout.localSize[axis] > UINT32_MAX)
            return batch.reject(kIOReturnBadArgument);
    }

    std::shared_ptr<Session::Batch::ComputeAccess> compute;
    try {
        compute = std::make_shared<Session::Batch::ComputeAccess>();
        compute->buffers.resize(d.bufferCount);
        compute->textures.resize(d.sampleCount);
        compute->outputs.resize(d.storageCount);
    } catch (const std::bad_alloc &) {
        return batch.reject(kIOReturnNoMemory);
    }

    std::array<IndirectBufferView, air::IndirectComputeLayout::maxBuffers> snapBufs{};
    std::array<IndirectSampleView, air::IndirectComputeLayout::maxSamples> snapSamples{};
    std::array<IndirectStorageView, air::IndirectComputeLayout::maxStorages> snapStorages{};

    auto validOwned = [&](const Buffer *buf) -> const Allocation * {
        if (!buf || buf->owner_.get() != &s) return nullptr;
        const auto *bo = buf->storage_;
        if (!bo || !bo->external || bo->residentProgram || buf->length_ > bo->mapping.bytes)
            return nullptr;
        return bo;
    };

    for (uint32_t i = 0; i < d.bufferCount; ++i) {
        const auto &slot = layout.buffers[i];
        const auto &b = d.buffers[i];
        const auto *bo = validOwned(b.backing);
        const uint64_t requiredBytes = (uint64_t(slot.minimumBytes) + 3u) & ~3ull;
        if (!bo || bo->privateImage || b.index != slot.index ||
            (b.offset & 3) || (b.offset % slot.alignment) || (b.bytes & 3) ||
            b.offset > b.backing->length_ || b.bytes > b.backing->length_ - b.offset ||
            b.bytes < requiredBytes || b.bytes > uint64_t(0x3fffffffu) * 4ull)
            return batch.reject(kIOReturnBadArgument);
        snapBufs[i] = b;
        compute->buffers[compute->bufferCount++] = b.backing;
    }

    for (uint32_t i = 0; i < d.sampleCount; ++i) {
        const auto &slot = layout.samples[i];
        const auto &sm = d.samples[i];
        const auto *bo = validOwned(sm.backing);
        const uint64_t cpp = air::colorTexelBytes(sm.format);
        if (!bo || bo->privateBuffer || sm.backing->privateImageLayout() != sm.privateColor ||
            !cpp || air::unsignedColor(sm.format) || sm.format == air::TextureFormat::R16Uint ||
            !(sm.usage & 1u) || (sm.usage & ~3u) ||
            !sm.width || !sm.height ||
            sm.width > air::TextureLayout::maxDimension || sm.height > air::TextureLayout::maxDimension)
            return batch.reject(kIOReturnBadArgument);

        if (slot.dimension == air::TextureDimension::Tex1D) {
            if (sm.privateColor || sm.height != 1 || sm.layers != 1 ||
                (sm.bufferView && sm.usage != 1) ||
                sm.offset > UINT32_MAX || (sm.offset & 63) || sm.offset > sm.backing->length_ ||
                sm.bytesPerRow < uint64_t(sm.width) * cpp || sm.bytesPerRow > 0xffffffu / 8 ||
                sm.bytesPerRow > sm.backing->length_ - sm.offset)
                return batch.reject(kIOReturnBadArgument);
        } else if (slot.dimension == air::TextureDimension::Tex2D) {
            if (sm.layers != 1) return batch.reject(kIOReturnBadArgument);
            if (sm.privateColor) {
                if (sm.bufferView || sm.offset || sm.usage != 1 || !air::renderableTexture(sm.format))
                    return batch.reject(kIOReturnBadArgument);
            } else {
                if ((sm.bufferView && sm.usage != 1) ||
                    sm.offset > UINT32_MAX || (sm.offset & 63) || sm.offset > sm.backing->length_ ||
                    sm.bytesPerRow < uint64_t(sm.width) * cpp || sm.bytesPerRow > 0xffffffu / 8 ||
                    sm.bytesPerRow > (sm.backing->length_ - sm.offset) / sm.height)
                    return batch.reject(kIOReturnBadArgument);
            }
        } else if (slot.dimension == air::TextureDimension::Tex3D) {
            if (sm.privateColor || sm.bufferView || sm.offset || sm.usage != 1 ||
                !sm.layers || sm.layers > 2048 || sm.width > 2048 || sm.height > 2048 ||
                sm.bytesPerRow < uint64_t(sm.width) * cpp || sm.bytesPerRow > UINT32_MAX)
                return batch.reject(kIOReturnBadArgument);
            const uint64_t rows = (uint64_t(sm.height) + 3u) & ~3ull;
            if (sm.bytesPerRow > UINT64_MAX / rows) return batch.reject(kIOReturnBadArgument);
            const uint64_t slice = (sm.bytesPerRow * rows + 4095u) & ~4095ull;
            if (!slice || slice > 15u * 4096u || slice > sm.backing->length_ / sm.layers)
                return batch.reject(kIOReturnBadArgument);
        } else {
            return batch.reject(kIOReturnUnsupported);
        }
        snapSamples[i] = sm;
        compute->textures[compute->textureCount++] = sm.backing;
    }

    auto aliases = [](const Allocation *a, const Allocation *b) {
        return a == b || a->mapping.handle == b->mapping.handle || a->liveHandle() == b->liveHandle() ||
               (a->mapping.gpuAddr < b->mapping.gpuAddr + b->mapping.bytes &&
                b->mapping.gpuAddr < a->mapping.gpuAddr + a->mapping.bytes);
    };

    for (uint32_t i = 0; i < d.storageCount; ++i) {
        const auto &slot = layout.storages[i];
        const auto &st = d.storages[i];
        const auto *bo = validOwned(st.backing);
        const uint64_t cpp = air::colorTexelBytes(st.format);
        if (!bo || bo->privateImage || bo->privateBuffer ||
            (bo->surface && bo->surface->mapMode == SurfaceMap::ReadOnly) ||
            !cpp || st.format != slot.format || !(st.usage & 2u) || (st.usage & ~3u) ||
            !st.width || !st.height ||
            st.width > air::TextureLayout::maxDimension || st.height > air::TextureLayout::maxDimension ||
            st.offset > UINT32_MAX || (st.offset & 63) || st.offset > st.backing->length_ ||
            st.bytesPerRow < uint64_t(st.width) * cpp || st.bytesPerRow > 0xffffffu / 8 ||
            st.bytesPerRow > (st.backing->length_ - st.offset) / st.height)
            return batch.reject(kIOReturnBadArgument);
        const uint64_t rows = (uint64_t(st.height) + 3u) & ~3ull;
        if (st.bytesPerRow > UINT64_MAX / rows) return batch.reject(kIOReturnBadArgument);
        const uint64_t layer = (st.bytesPerRow * rows + 4095u) & ~4095ull;
        if (layer > UINT32_MAX || layer > bo->mapping.bytes - st.offset)
            return batch.reject(kIOReturnBadArgument);
        for (uint32_t j = 0; j < d.bufferCount; ++j)
            if (aliases(bo, snapBufs[j].backing->storage_)) return batch.reject(kIOReturnBadArgument);
        for (uint32_t j = 0; j < d.sampleCount; ++j)
            if (aliases(bo, snapSamples[j].backing->storage_)) return batch.reject(kIOReturnBadArgument);
        for (uint32_t j = 0; j < i; ++j)
            if (aliases(bo, snapStorages[j].backing->storage_)) return batch.reject(kIOReturnBadArgument);
        snapStorages[i] = st;
        compute->outputs[compute->outputCount++] = st.backing;
    }

    Session::Batch::Access access{Session::Batch::Engine::IndirectCompute, nullptr, nullptr, nullptr, &shader, nullptr};
    access.compute = std::move(compute);

    const uint32_t bufCount = d.bufferCount, sampleCount = d.sampleCount, storageCount = d.storageCount;
    const std::array<uint32_t, 3> groups{d.groups[0], d.groups[1], d.groups[2]};
    const std::array<uint32_t, 3> threads{d.threads[0], d.threads[1], d.threads[2]};

    return batch.record(access, {},
        [program = std::move(program), &s, snapBufs, snapSamples, snapStorages,
         bufCount, sampleCount, storageCount, groups, threads,
         imageblockExtent = d.imageblockExtent](auto &stage, auto &ib, NativeRenderStream *) -> IOReturn {
            const auto &compiled = *program->primary;
            cs::IndirectComputeCapacity capacity{};
            if (!cs::indirectComputeCapacity(compiled, capacity)) return kIOReturnUnsupported;
            const size_t descBytes = size_t(capacity.descriptorWords) * sizeof(uint32_t);
            const size_t cmdBytes = size_t(capacity.commandWords) * sizeof(uint32_t);
            Allocation *codeBO = nullptr, *descBO = nullptr, *cmdBO = nullptr;
            if (auto err = stage.program(compiled, codeBO)) return err;
            if (auto err = stage.descriptors(descBytes, descBO)) return err;
            if (auto err = stage.allocate(cmdBytes, cmdBO)) return err;

            std::array<cs::IndirectBufferBinding, air::IndirectComputeLayout::maxBuffers> bufs{};
            for (uint32_t i = 0; i < bufCount; ++i) {
                const auto &b = snapBufs[i];
                const auto *bo = b.backing->storage_;
                const uint32_t perms = bo->surface && bo->surface->mapMode == SurfaceMap::ReadOnly ? 1u : 3u;
                bufs[i] = {{&s, bo->mapping, b.backing->length_, perms}, b.offset, b.bytes, b.index};
            }

            std::array<cs::IndirectSampleBinding, air::IndirectComputeLayout::maxSamples> samples{};
            for (uint32_t i = 0; i < sampleCount; ++i) {
                const auto &sm = snapSamples[i];
                const auto *bo = sm.backing->storage_;
                const uint32_t perms = bo->surface && bo->surface->mapMode == SurfaceMap::ReadOnly ? 1u : 3u;
                samples[i] = {
                    {&s, bo->mapping, sm.backing->length_, perms},
                    {sm.index, sm.format, sm.usage, sm.width, sm.height, 1u, sm.layers, 1u,
                     bo->mapping.handle, bo->mapping.gpuAddr, bo->mapping.bytes,
                     sm.offset, sm.bytesPerRow, !sm.privateColor, {}, sm.swizzle},
                    sm.privateColor,
                    sm.bufferView
                };
            }

            std::array<cs::IndirectStorageBinding, air::IndirectComputeLayout::maxStorages> storages{};
            for (uint32_t i = 0; i < storageCount; ++i) {
                const auto &st = snapStorages[i];
                const auto *bo = st.backing->storage_;
                if (bo->surface && bo->surface->mapMode == SurfaceMap::ReadOnly) return kIOReturnNotPermitted;
                storages[i] = {
                    {&s, bo->mapping, st.backing->length_, 3u},
                    {st.index, st.format, st.usage, st.width, st.height, 1u, 1u, 1u,
                     bo->mapping.handle, bo->mapping.gpuAddr, bo->mapping.bytes,
                     st.offset, st.bytesPerRow, true, {}, a8xx::identitySwizzle},
                    false
                };
            }

            cs::IndirectComputeDispatch dispatch{};
            dispatch.imageblockExtent = imageblockExtent;
            dispatch.chipId = s.device_.chip_id;
            dispatch.owner = &s;
            dispatch.vaStart = s.device_.va_start;
            dispatch.vaBytes = s.device_.va_size;
            dispatch.code = {&s, codeBO->mapping, compiled.binary().code_bytes, 1u};
            dispatch.descriptors = {&s, descBO->mapping, descBytes, 1u};
            dispatch.commands = {&s, cmdBO->mapping, cmdBytes, 1u};
            dispatch.buffers = bufs.data();
            dispatch.bufferCount = bufCount;
            dispatch.samples = samples.data();
            dispatch.sampleCount = sampleCount;
            dispatch.storages = storages.data();
            dispatch.storageCount = storageCount;
            dispatch.groups[0] = groups[0];
            dispatch.groups[1] = groups[1];
            dispatch.groups[2] = groups[2];
            dispatch.threads[0] = threads[0];
            dispatch.threads[1] = threads[1];
            dispatch.threads[2] = threads[2];

            uint32_t descUsed = 0, cmdUsed = 0;
            const auto status = cs::emitIndirectCompute(
                compiled, dispatch,
                static_cast<uint32_t *>(descBO->address), capacity.descriptorWords, descUsed,
                static_cast<uint32_t *>(cmdBO->address), capacity.commandWords, cmdUsed);
            if (status != cs::Status::Ok || descUsed != capacity.descriptorWords ||
                cmdUsed != capacity.commandWords)
                return kIOReturnBadArgument;

            ib = {cmdBO->mapping.handle, cmdBO->mapping.gpuAddr, cmdBytes};
            return kIOReturnSuccess;
        });
}

IOReturn NativeCompute::appendGeneral(Session::Batch &batch, std::shared_ptr<const ProgramSet> program,
                                      const GeneralDispatch &d, std::vector<GeneralSampleView> snapSamples)
{
    auto &s = batch.owner_;
    if (!program || !program->primary) return batch.reject(kIOReturnBadArgument);
    const auto &shader = *program->primary;
    if (!cs::supportedDevice(s.device_) || !cs::supportsGeneralCompute(shader))
        return batch.reject(kIOReturnUnsupported);
    const auto &layout = shader.generalCompute();
    cs::GeneralComputeCapacity cap{};
    if (!cs::generalComputeCapacity(shader, cap)) return batch.reject(kIOReturnUnsupported);

    const uint32_t expectedSamplers = layout.dispatchedSamplerCount();
    if (d.bufferCount != layout.buffers.size() || (d.bufferCount && !d.buffers) ||
        d.sampleCount != layout.sampleCount() || (d.sampleCount && !d.samples) ||
        (!snapSamples.empty() && (snapSamples.size()!=d.sampleCount || snapSamples.data()!=d.samples)) ||
        uint64_t(cap.descriptorWords)*sizeof(uint32_t)>s.maxBufferLength() ||
        d.storageCount != layout.storages.size() || (d.storageCount && !d.storages) ||
        d.samplerCount != expectedSamplers || (d.samplerCount && !d.samplers))
        return batch.reject(kIOReturnBadArgument);

    for (unsigned axis = 0; axis < 3; ++axis) {
        if (!d.groups[axis] || d.groups[axis] > UINT16_MAX ||
            d.threads[axis] != layout.localSize[axis] ||
            uint64_t(d.groups[axis]) * layout.localSize[axis] > UINT32_MAX)
            return batch.reject(kIOReturnBadArgument);
    }
    if (layout.nonUniformGrid) {
        for (unsigned axis = 0; axis < 3; ++axis) {
            if (!d.gridSize[axis]) return batch.reject(kIOReturnBadArgument);
            const uint64_t expectedGroups = (uint64_t(d.gridSize[axis]) + layout.localSize[axis] - 1u) / layout.localSize[axis];
            if (expectedGroups != d.groups[axis]) return batch.reject(kIOReturnBadArgument);
        }
    } else {
        const bool anyGrid = d.gridSize[0] || d.gridSize[1] || d.gridSize[2];
        if (anyGrid && (d.gridSize[0] != d.groups[0] * layout.localSize[0] ||
                        d.gridSize[1] != d.groups[1] * layout.localSize[1] ||
                        d.gridSize[2] != d.groups[2] * layout.localSize[2]))
            return batch.reject(kIOReturnBadArgument);
    }

    uint64_t pointerCount=0;
    for (const auto &slot:layout.buffers) {
        if (slot.pointerCount>s.maxBufferLength()/sizeof(air::GeneralComputeLayout::PointerRecord))
            return batch.reject(kIOReturnBadArgument);
        pointerCount+=slot.targetCount();
    }
    if (pointerCount!=d.pointerCount || (pointerCount && !d.pointerTargets) ||
        pointerCount>air::GeneralComputeLayout::maxPointerTargets)
        return batch.reject(kIOReturnBadArgument);
    struct Target { GeneralBufferView view; bool write; };
    std::vector<Target> targets;
    std::vector<const Target *> order;
    std::vector<cs::GeneralSamplerBinding> snapSamplers;
    std::shared_ptr<Session::Batch::ComputeAccess> compute;
    try {
        compute = std::make_shared<Session::Batch::ComputeAccess>();
        compute->buffers.resize(d.bufferCount+pointerCount);
        compute->textures.resize(d.sampleCount+d.storageCount);
        if (snapSamples.empty() && d.sampleCount)
            snapSamples.assign(d.samples,d.samples+d.sampleCount);
        compute->outputs.resize(d.bufferCount+pointerCount+d.storageCount);
        snapSamplers.resize(d.samplerCount);
        targets.reserve(d.bufferCount+pointerCount);
        if (pointerCount) order.reserve(d.bufferCount+pointerCount);
    } catch (const std::bad_alloc &) {
        return batch.reject(kIOReturnNoMemory);
    }

    std::array<GeneralStorageView, air::GeneralComputeLayout::maxStorages> snapStorages{};

    auto validOwned = [&](const Buffer *buf) -> const Allocation * {
        if (!buf || buf->owner_.get() != &s) return nullptr;
        const auto *bo = buf->storage_;
        if (!bo || !bo->external || bo->residentProgram || buf->length_ > bo->mapping.bytes)
            return nullptr;
        return bo;
    };
    auto aliases = [](const Allocation *a, const Allocation *b) {
        return a == b || a->mapping.handle == b->mapping.handle || a->liveHandle() == b->liveHandle() ||
               (a->mapping.gpuAddr < b->mapping.gpuAddr + b->mapping.bytes &&
                b->mapping.gpuAddr < a->mapping.gpuAddr + a->mapping.bytes);
    };

    // Resolve every leaf before recording work. A descriptor represents an
    // entire pointer table, but hazards and lifetime follow each target BO.
    uint32_t cursor=0;
    for (uint32_t i=0;i<d.bufferCount;++i) {
        const auto &slot=layout.buffers[i];
        const auto &direct=d.buffers[i];
        if (direct.index!=slot.index || (slot.pointerCount && (direct.backing || direct.offset || direct.bytes)))
            return batch.reject(kIOReturnBadArgument);
        const bool read=!slot.pointerCount || !slot.write || (shader.binary().buffers_read & (1u<<i));
        const auto count=slot.pointerCount ? slot.targetCount() : 1u;
        for (uint32_t j=0;j<count;++j) {
            const bool parent=j<slot.rows.count;
            const bool write=!parent && slot.write;
            const auto alignment=parent ? slot.rows.alignment : slot.alignment;
            const uint64_t minimum=parent ? slot.rows.bytes : slot.minimumBytes;
            const auto requiredBytes=(minimum+3u)&~3ull;
            const auto &b=slot.pointerCount ? d.pointerTargets[cursor++] : direct;
            const auto *bo=validOwned(b.backing);
            if (!bo || bo->privateImage || b.index!=slot.index ||
                (write && bo->surface && bo->surface->mapMode==SurfaceMap::ReadOnly) ||
                (b.offset&3) || (b.offset%alignment) || (b.bytes&3) ||
                b.offset>b.backing->length_ || b.bytes>b.backing->length_-b.offset ||
                b.bytes<requiredBytes || b.bytes>air::GeneralComputeLayout::maxBufferBytes)
                return batch.reject(kIOReturnBadArgument);
            if (slot.pointerCount && (!sm8850gpu::blit::validMapping(bo->mapping) ||
                bo->mapping.gpuAddr<s.device_.va_start ||
                bo->mapping.gpuAddr+bo->mapping.bytes>s.device_.va_start+s.device_.va_size))
                return batch.reject(kIOReturnBadArgument);
            if (!pointerCount) for (const auto &target:targets) {
                const auto &prior=target.view;
                const auto *priorBo=prior.backing->storage_;
                if (priorBo==bo) {
                    if ((write || target.write) &&
                        b.offset<prior.offset+prior.bytes && prior.offset<b.offset+b.bytes)
                        return batch.reject(kIOReturnBadArgument);
                } else if (aliases(bo,priorBo)) return batch.reject(kIOReturnBadArgument);
            }
            targets.push_back({b,write});
            if (parent || (slot.read && read)) compute->buffers[compute->bufferCount++]=b.backing;
            if (write) compute->outputs[compute->outputCount++]=b.backing;
        }
    }

    if (pointerCount) {
        // Preserve the original slot/element order for the GPU. Sort only
        // references, grouping all overlapping ranges of each allocation.
        for (const auto &target:targets) order.push_back(&target);
        auto allocation=[](const Target *t) { return t->view.backing->storage_; };
        std::sort(order.begin(),order.end(),[&](const Target *a,const Target *b) {
            if (allocation(a)==allocation(b)) return a->view.offset<b->view.offset;
            return std::less<const Allocation *>{}(allocation(a),allocation(b));
        });
        const Allocation *current=nullptr;
        uint64_t end=0, writtenEnd=0;
        size_t unique=0;
        for (const auto *t:order) {
            if (current!=allocation(t)) {
                current=allocation(t);
                end=writtenEnd=0;
                order[unique++]=t;
            }
            // Checking only the previous interval would miss a long read
            // spanning several shorter reads followed by a write.
            if (t->view.offset<(t->write ? end : writtenEnd))
                return batch.reject(kIOReturnBadArgument);
            end=std::max(end,t->view.offset+t->view.bytes);
            if (t->write) writtenEnd=end;
        }
        order.resize(unique);
        // Distinct allocations must not share a handle, a backing handle,
        // or any portion of their mapped VA, even if both are read-only.
        auto repeated=[&](auto key) {
            auto get=[&](const Target *t) { return key(*allocation(t)); };
            std::sort(order.begin(),order.end(),[&](auto a,auto b) { return get(a)<get(b); });
            return std::adjacent_find(order.begin(),order.end(),[&](auto a,auto b) {
                return get(a)==get(b);
            })!=order.end();
        };
        if (repeated([](const Allocation &a) { return a.mapping.handle; }) ||
            repeated([](const Allocation &a) { return a.liveHandle(); }))
            return batch.reject(kIOReturnBadArgument);
        std::sort(order.begin(),order.end(),[&](auto a,auto b) {
            return allocation(a)->mapping.gpuAddr<allocation(b)->mapping.gpuAddr;
        });
        for (size_t i=1;i<order.size();++i) {
            const auto &a=allocation(order[i-1])->mapping, &b=allocation(order[i])->mapping;
            if (b.gpuAddr-a.gpuAddr<a.bytes) return batch.reject(kIOReturnBadArgument);
        }
        // Dependency tracking uses Buffer identity. Keep distinct wrappers
        // even when the allocation is the same, and separate read/write sets.
        auto deduplicate=[](auto &buffers,uint32_t &count) {
            const auto last=buffers.begin()+count;
            std::sort(buffers.begin(),last,std::less<const Buffer *>{});
            count=uint32_t(std::unique(buffers.begin(),last)-buffers.begin());
        };
        deduplicate(compute->buffers,compute->bufferCount);
        deduplicate(compute->outputs,compute->outputCount);
    }

    // A large texture table may coexist with an independently indexed
    // pointer table. Keep the same three alias checks without scanning
    // every pointer target once per sampled view.
    const bool orderedViews=layout.orderedSampleViews();
    const bool indexedWrites=orderedViews && pointerCount;
    std::vector<uint64_t> writeHandles,writeLive;
    if (indexedWrites) {
        order.clear();
        try {
            for (const auto &t:targets) if (t.write) {
                const auto &a=*t.view.backing->storage_;
                writeHandles.push_back(a.mapping.handle);
                writeLive.push_back(a.liveHandle());
                order.push_back(&t);
            }
        } catch (const std::bad_alloc &) { return batch.reject(kIOReturnNoMemory); }
        std::sort(writeHandles.begin(),writeHandles.end());
        std::sort(writeLive.begin(),writeLive.end());
        std::sort(order.begin(),order.end(),[](auto a,auto b) {
            return a->view.backing->storage_->mapping.gpuAddr<b->view.backing->storage_->mapping.gpuAddr;
        });
    }
    std::array<const Buffer *,64> recentReads{};
    for (uint32_t i = 0; i < d.sampleCount; ++i) {
        const auto slot = layout.sampleAt(i);
        const auto &sm = snapSamples[i];
        const auto *bo = validOwned(sm.backing);
        const uint64_t cpp = air::colorTexelBytes(sm.format);
        const bool isAstc = bool(xmetal::astcBlock(sm.format));
        const bool isUnsigned = air::unsignedColor(sm.format) || sm.format == air::TextureFormat::R16Uint;
        if (!bo || bo->privateBuffer || sm.backing->privateImageLayout() != sm.privateColor ||
            sm.index != slot.index || slot.depth!=air::sampledDepth(sm.format) ||
            (slot.depth && (!sm.privateColor || sm.levels!=1 || sm.usage!=1 || sm.chain.levels)) ||
            (!slot.depth && !cpp && !isAstc) || slot.unsignedInteger != isUnsigned ||
            !sm.levels || sm.levels > 15 || !(sm.usage & 1u) || (sm.usage & ~3u) ||
            !sm.width || !sm.height ||
            sm.width > air::TextureLayout::maxDimension || sm.height > air::TextureLayout::maxDimension)
            return batch.reject(kIOReturnBadArgument);

        if (slot.dimension == air::TextureDimension::Tex1D) {
            if (sm.privateColor || sm.height != 1 || sm.layers != 1 || sm.levels != 1 || sm.chain.levels ||
                isAstc || (sm.bufferView && sm.usage != 1) ||
                sm.offset > UINT32_MAX || (sm.offset & 63) || sm.offset > sm.backing->length_ ||
                sm.bytesPerRow < uint64_t(sm.width) * cpp || sm.bytesPerRow > 0xffffffu / 8 ||
                sm.bytesPerRow > sm.backing->length_ - sm.offset)
                return batch.reject(kIOReturnBadArgument);
        } else if (slot.dimension == air::TextureDimension::Tex2D && !slot.array) {
            if (sm.layers != 1) return batch.reject(kIOReturnBadArgument);
            if (sm.privateColor) {
                if (sm.bufferView || sm.offset)
                    return batch.reject(kIOReturnBadArgument);
            } else if (!sm.chain.levels) {
                if ((sm.bufferView && sm.usage != 1) ||
                    sm.offset > UINT32_MAX || (sm.offset & 63) || sm.offset > sm.backing->length_)
                    return batch.reject(kIOReturnBadArgument);
                if (!isAstc && (sm.bytesPerRow < uint64_t(sm.width) * cpp || sm.bytesPerRow > 0xffffffu / 8 ||
                                sm.bytesPerRow > (sm.backing->length_ - sm.offset) / sm.height))
                    return batch.reject(kIOReturnBadArgument);
            }
        } else {
            const bool volume = slot.dimension == air::TextureDimension::Tex3D;
            const bool cube = slot.dimension == air::TextureDimension::TexCube;
            if (sm.privateColor || sm.bufferView || (sm.offset & 4095u) || sm.offset>=sm.backing->length_ ||
                (sm.levels==1 && sm.chain.levels) || isAstc || !sm.layers || sm.layers > 2048 ||
                (cube && (sm.width!=sm.height || sm.layers%a8xx::cubeFaces ||
                          (!slot.array && sm.layers!=a8xx::cubeFaces))) ||
                (volume && (sm.width > 2048 || sm.height > 2048)) ||
                sm.bytesPerRow < uint64_t(sm.width) * cpp || sm.bytesPerRow > UINT32_MAX)
                return batch.reject(kIOReturnBadArgument);
            if (sm.levels>1) {
                a8xx::ImageSpec spec{cs::texture_detail::imageFormat(sm.format),a8xx::Placement::Linear,
                                      sm.width,sm.height,a8xx::Sampled};
                spec.levels=sm.levels;
                a8xx::ImageLayout image{};
                const bool ok=volume ? a8xx::layoutVolumeMips(spec,sm.layers,image) :
                    a8xx::layoutLayeredMips(spec,sm.layers,image);
                if (sm.usage!=1 || sm.offset || sm.chain.base || sm.chain.uncompressedPrivate ||
                    sm.chain.width!=sm.width || sm.chain.height!=sm.height || sm.chain.levels!=sm.levels ||
                    !ok || image.bytes!=sm.backing->length_ || image.rowBytes!=sm.bytesPerRow)
                    return batch.reject(kIOReturnBadArgument);
            } else {
                const uint64_t rows = (uint64_t(sm.height) + 3u) & ~3ull;
                if (sm.bytesPerRow > UINT64_MAX / rows) return batch.reject(kIOReturnBadArgument);
                const uint64_t slice = (sm.bytesPerRow * rows + 4095u) & ~4095ull;
                if (!slice || (volume && slice > 15u * 4096u) || slice > (sm.backing->length_-sm.offset) / sm.layers)
                    return batch.reject(kIOReturnBadArgument);
            }
        }
        if (indexedWrites) {
            const auto after=std::lower_bound(order.begin(),order.end(),bo->mapping.gpuAddr+bo->mapping.bytes,
                       [](const Target *t,uint64_t end) { return t->view.backing->storage_->mapping.gpuAddr<end; });
            if (std::binary_search(writeHandles.begin(),writeHandles.end(),bo->mapping.handle) ||
                std::binary_search(writeLive.begin(),writeLive.end(),bo->liveHandle()) ||
                (after!=order.begin() && aliases(bo,after[-1]->view.backing->storage_)))
                return batch.reject(kIOReturnBadArgument);
        } else for (const auto &target:targets)
            if (target.write && aliases(bo,target.view.backing->storage_))
                return batch.reject(kIOReturnBadArgument);
        if (orderedViews) {
            auto &prior=recentReads[bo->mapping.handle%recentReads.size()];
            if (prior==sm.backing) continue;
            prior=sm.backing;
        }
        compute->textures[compute->textureCount++] = sm.backing;
    }
    if (orderedViews) {
        // Keep every view and index in the descriptor table. Only the
        // residency and dependency lists are keyed by Buffer identity.
        // Sort the remaining references to handle cache collisions.
        auto &reads=compute->textures;
        const auto last=reads.begin()+compute->textureCount;
        std::sort(reads.begin(),last,std::less<const Buffer *>{});
        compute->textureCount=uint32_t(std::unique(reads.begin(),last)-reads.begin());
        // Keep the tail reserved for read/write storage images.
        reads.resize(compute->textureCount+d.storageCount);
    }

    for (uint32_t i = 0; i < d.storageCount; ++i) {
        const auto &slot = layout.storages[i];
        const auto &st = d.storages[i];
        const auto *bo = validOwned(st.backing);
        const uint64_t cpp = air::colorTexelBytes(st.format);
        if (!bo || bo->privateBuffer || st.backing->privateImageLayout() != st.privateColor ||
            st.index != slot.index || !st.layers || st.layers>2048 ||
            (layout.dualMip ? (st.levels<2 || st.levels>15 || st.privateColor || st.offset ||
                               st.usage!=3 || bo->surface) : st.levels!=1) ||
            (!slot.layered() && st.layers!=1) ||
            (slot.dimension==air::TextureDimension::Tex1D && (st.height!=1 || st.privateColor)) ||
            (slot.layered() && (st.privateColor || (st.offset & 4095u))) ||
            (slot.dimension==air::TextureDimension::TexCube && (st.width!=st.height || st.layers!=a8xx::cubeFaces)) ||
            (slot.dimension==air::TextureDimension::Tex3D && (st.width>2048 || st.height>2048)) ||
            (bo->surface && bo->surface->mapMode == SurfaceMap::ReadOnly) ||
            !cpp || st.format != slot.format || !air::generalComputeStorageFormat(st.format) ||
            !(st.usage & 2u) || (st.usage & ~3u) || (slot.read && !(st.usage & 1u)) ||
            !st.width || !st.height ||
            st.width > air::TextureLayout::maxDimension || st.height > air::TextureLayout::maxDimension)
            return batch.reject(kIOReturnBadArgument);
        if (st.privateColor) {
            if (st.offset || st.format == air::TextureFormat::R16Uint)
                return batch.reject(kIOReturnBadArgument);
        } else {
            if (st.offset > UINT32_MAX || (st.offset & 63) || st.offset > st.backing->length_ ||
                st.bytesPerRow < uint64_t(st.width) * cpp || st.bytesPerRow > 0xffffffu / 8 ||
                st.bytesPerRow > (st.backing->length_ - st.offset) / st.height)
                return batch.reject(kIOReturnBadArgument);
            const uint64_t rows = (uint64_t(st.height) + 3u) & ~3ull;
            if (st.bytesPerRow > UINT64_MAX / rows) return batch.reject(kIOReturnBadArgument);
            const uint64_t layer = (st.bytesPerRow * rows + 4095u) & ~4095ull;
            if (layer > UINT32_MAX || layer > bo->mapping.bytes - st.offset ||
                (slot.layered() && layer>(st.backing->length_-st.offset)/st.layers) ||
                (slot.dimension==air::TextureDimension::Tex3D && layer>15u*4096u))
                return batch.reject(kIOReturnBadArgument);
        }
        for (const auto &target:targets)
            if (aliases(bo,target.view.backing->storage_)) return batch.reject(kIOReturnBadArgument);
        for (uint32_t j = 0; j < d.sampleCount; ++j)
            if (aliases(bo, snapSamples[j].backing->storage_)) return batch.reject(kIOReturnBadArgument);
        for (uint32_t j = 0; j < i; ++j)
            if (aliases(bo, snapStorages[j].backing->storage_)) return batch.reject(kIOReturnBadArgument);
        snapStorages[i] = st;
        compute->outputs[compute->outputCount++] = st.backing;
        if (slot.read) compute->textures[compute->textureCount++] = st.backing;
    }

    for (uint32_t i = 0; i < d.samplerCount; ++i)
        snapSamplers[i].sampler = d.samplers[i].sampler;

    cs::DualMipUniforms dualMip{};
    if (layout.dualMip) {
        const auto &buf=targets.front().view;
        const auto &src=snapSamples[0];
        const auto &dst=snapStorages[0];
        // Retire an earlier GPU producer before reading the selector on CPU.
        if (batch.hasPendingWrite(buf.backing,buf.offset,sizeof(dualMip)))
            return kXMetalBatchSplitRequired;
        if (!batch.readBuildInput(buf.backing,buf.offset,&dualMip,sizeof(dualMip)) ||
            !dualMip.valid(src.width,src.height,dst.width,dst.height,dst.levels,
                           d.groups[0],d.groups[1],d.groups[2]))
            return batch.reject(kIOReturnBadArgument);
    }

    Session::Batch::Access access{Session::Batch::Engine::GeneralCompute, nullptr, nullptr, nullptr, &shader, nullptr};
    access.compute = std::move(compute);

    const uint32_t bufCount = d.bufferCount, sampleCount = d.sampleCount;
    const uint32_t storageCount = d.storageCount, samplerCount = d.samplerCount;
    const std::array<uint32_t, 3> groups{d.groups[0], d.groups[1], d.groups[2]};
    const std::array<uint32_t, 3> threads{d.threads[0], d.threads[1], d.threads[2]};
    const std::array<uint32_t, 3> gridSize{d.gridSize[0], d.gridSize[1], d.gridSize[2]};

    return batch.record(access, {},
        [program = std::move(program), &s, targets=std::move(targets), snapSamples=std::move(snapSamples),
         snapStorages, snapSamplers=std::move(snapSamplers),
         bufCount, sampleCount, storageCount, samplerCount, groups, threads, gridSize, dualMip]
        (auto &stage, auto &ib, NativeRenderStream *) -> IOReturn {
            const auto &compiled = *program->primary;
            const auto &compiledLayout = compiled.generalCompute();
            cs::GeneralComputeCapacity capacity{};
            if (!cs::generalComputeCapacity(compiled, capacity)) return kIOReturnUnsupported;
            const size_t descBytes = size_t(capacity.descriptorWords) * sizeof(uint32_t);
            const size_t cmdBytes = size_t(capacity.commandWords) * sizeof(uint32_t);
            Allocation *codeBO = nullptr, *descBO = nullptr, *cmdBO = nullptr;
            if (auto err = stage.program(compiled, codeBO)) return err;
            if (descBytes) {
                if (auto err = stage.descriptors(descBytes, descBO)) return err;
            }
            if (auto err = stage.allocate(cmdBytes, cmdBO)) return err;

            std::array<cs::GeneralBufferBinding, air::GeneralComputeLayout::maxBuffers> bufs{};
            size_t cursor=0;
            for (uint32_t i = 0; i < bufCount; ++i) {
                const auto &slot=compiledLayout.buffers[i];
                if (slot.pointerCount) {
                    // The table belongs to staging until GPU retirement. Only
                    // addresses from the validated, retained targets enter it.
                    using Record=air::GeneralComputeLayout::PointerRecord;
                    const size_t bytes=sizeof(Record)*slot.pointerCount;
                    Allocation *table=nullptr;
                    if (auto err=stage.descriptors(bytes,table)) return err;
                    auto *records=static_cast<Record *>(table->address);
                    cursor+=slot.rows.count;
                    for (uint32_t j=0;j<slot.pointerCount;++j) {
                        const auto &v=targets[cursor++].view;
                        const auto *bo=v.backing->storage_;
                        if (slot.write && bo->surface && bo->surface->mapMode==SurfaceMap::ReadOnly)
                            return kIOReturnNotPermitted;
                        records[j]={bo->mapping.gpuAddr+v.offset,uint32_t(v.bytes),0};
                    }
                    bufs[i]={{&s,table->mapping,bytes,1u},0,bytes,slot.index};
                    continue;
                }
                const auto &b=targets[cursor++].view;
                const auto *bo = b.backing->storage_;
                if (compiledLayout.buffers[i].write && bo->surface && bo->surface->mapMode == SurfaceMap::ReadOnly)
                    return kIOReturnNotPermitted;
                const uint32_t perms = bo->surface && bo->surface->mapMode == SurfaceMap::ReadOnly ? 1u : 3u;
                bufs[i] = {{&s, bo->mapping, b.backing->length_, perms}, b.offset, b.bytes, b.index};
            }

            std::vector<cs::GeneralSampleBinding> samples;
            try { samples.reserve(sampleCount); }
            catch (const std::bad_alloc &) { return kIOReturnNoMemory; }
            for (uint32_t i = 0; i < sampleCount; ++i) {
                const auto &sm = snapSamples[i];
                const auto *bo = sm.backing->storage_;
                const uint32_t perms = bo->surface && bo->surface->mapMode == SurfaceMap::ReadOnly ? 1u : 3u;
                samples.push_back({
                    {&s, bo->mapping, sm.backing->length_, perms},
                    {sm.index, sm.format, sm.usage, sm.width, sm.height, sm.levels, sm.layers, 1u,
                     bo->mapping.handle, bo->mapping.gpuAddr, bo->mapping.bytes,
                     sm.offset, sm.bytesPerRow, !sm.privateColor, sm.chain, sm.swizzle},
                    sm.privateColor,
                    sm.bufferView
                });
            }

            std::array<cs::GeneralStorageBinding, air::GeneralComputeLayout::maxStorages> storages{};
            for (uint32_t i = 0; i < storageCount; ++i) {
                const auto &st = snapStorages[i];
                const auto *bo = st.backing->storage_;
                if (bo->surface && bo->surface->mapMode == SurfaceMap::ReadOnly) return kIOReturnNotPermitted;
                storages[i] = {
                    {&s, bo->mapping, st.backing->length_, 3u},
                    {st.index, st.format, st.usage, st.width, st.height, st.levels, st.layers, 1u,
                     bo->mapping.handle, bo->mapping.gpuAddr, bo->mapping.bytes,
                     st.offset, st.bytesPerRow, !st.privateColor, st.chain, a8xx::identitySwizzle},
                    st.privateColor
                };
            }

            cs::GeneralComputeDispatch dispatch{};
            dispatch.dualMipUniforms=dualMip;
            if (capacity.privateBytes) {
                // A distinct writable BO per dispatch. Staging retains it until
                // successful retirement or quarantine, including on timeouts.
                Allocation *scratch = nullptr;
                if (auto err = stage.allocate(capacity.privateBytes, scratch, false, Session::Placement::Scratch))
                    return err;
                dispatch.scratch = {&s, scratch->mapping, capacity.privateBytes, 3u};
            }
            dispatch.chipId = s.device_.chip_id;
            dispatch.owner = &s;
            dispatch.vaStart = s.device_.va_start;
            dispatch.vaBytes = s.device_.va_size;
            dispatch.code = {&s, codeBO->mapping, compiled.binary().code_bytes, 1u};
            if (descBO) dispatch.descriptors = {&s, descBO->mapping, descBytes, 1u};
            dispatch.commands = {&s, cmdBO->mapping, cmdBytes, 1u};
            dispatch.buffers = bufs.data();
            dispatch.bufferCount = bufCount;
            dispatch.samples = samples.data();
            dispatch.sampleCount = sampleCount;
            dispatch.storages = storages.data();
            dispatch.storageCount = storageCount;
            dispatch.samplers = snapSamplers.data();
            dispatch.samplerCount = samplerCount;
            for (unsigned axis = 0; axis < 3; ++axis) {
                dispatch.groups[axis] = groups[axis];
                dispatch.threads[axis] = threads[axis];
                dispatch.gridSize[axis] = gridSize[axis];
            }

            uint32_t descUsed = 0, cmdUsed = 0;
            const auto status = cs::emitGeneralCompute(
                compiled, dispatch,
                descBO ? static_cast<uint32_t *>(descBO->address) : nullptr, capacity.descriptorWords, descUsed,
                static_cast<uint32_t *>(cmdBO->address), capacity.commandWords, cmdUsed);
            if (status != cs::Status::Ok || descUsed != capacity.descriptorWords ||
                cmdUsed != capacity.commandWords)
                return kIOReturnBadArgument;

            ib = {cmdBO->mapping.handle, cmdBO->mapping.gpuAddr, cmdBytes};
            return kIOReturnSuccess;
        });
}

template<class Image, class Encode>
IOReturn NativeCompute::prepare(Session::Staging &stage, NativeAdrenoAbiSubmitBuffer &ib,
                                const air::Shader &shader, Encode encode)
{
    // Only immutable code may be shared within this submission.
    Image image{};
    const size_t lengths[] = {shader.binary().code_bytes, sizeof(image.descriptors), sizeof(image.commands)};
    Allocation *privateBOs[3]{};
    if (auto error = stage.program(shader, privateBOs[0])) return error;
    for (unsigned i = 1; i < 3; ++i)
        if (auto error = (cs::packsWords(shader) || cs::stridedScanout(shader)) ?
                         stage.allocateScanout(lengths[i], privateBOs[i]) :
                         stage.allocate(lengths[i], privateBOs[i])) return error;
    auto staging = [&](unsigned i) {
        return cs::Mapping{&stage.owner, privateBOs[i]->mapping, lengths[i], 1};
    };
    if (encode(staging, image) != cs::Status::Ok) return kIOReturnBadArgument;
    std::memcpy(privateBOs[1]->address, image.descriptors.data(), lengths[1]);
    std::memcpy(privateBOs[2]->address, image.commands.data(), lengths[2]);
    ib = {privateBOs[2]->mapping.handle, privateBOs[2]->mapping.gpuAddr, lengths[2]};
    return kIOReturnSuccess;
}
} // namespace xmetal::driver

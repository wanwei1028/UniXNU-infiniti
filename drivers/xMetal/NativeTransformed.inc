// SPDX-License-Identifier: BSD-2-Clause-Patent
IOReturn NativeDraw::appendTransformed(Session::Batch &batch, const air::Shader &vs, const air::Shader &fs,
                                        const Transformed &p)
{
    try {
        return appendTransformed(batch, vs, fs, std::make_shared<Transformed>(p));
    } catch (const std::bad_alloc &) {
        return batch.reject(kIOReturnNoMemory);
    }
}

IOReturn NativeDraw::appendTransformed(Session::Batch &batch, const air::Shader &vs, const air::Shader &fs,
                                        std::shared_ptr<const Transformed> drawPtr)
{
    if (!drawPtr) return batch.reject(kIOReturnBadArgument);
    const Transformed &p = *drawPtr;
    namespace tg = draw::transformed;
    auto &s=batch.owner_;
    const auto &v=vs.interpolated(), &f=fs.interpolated();
    const auto colors=p.colors.mask ? p.colors : p.scope && p.scope->colors.mask ? p.scope->colors :
                      a8xx::ColorSlots::first(p.targetCount);
    auto unsupported=[&]([[maybe_unused]] const char *gate) {
#if defined(XMETAL_DRIVER_BUNDLE)
        constexpr auto relaxed = std::memory_order_relaxed;
        static std::atomic<uint64_t> seen[24]{};
        static std::atomic<unsigned> total{0};
        uint64_t hash = 14695981039346656037ull;
        for (const char *c = gate ? gate : ""; *c; ++c) hash = (hash ^ uint8_t(*c)) * 1099511628211ull;
        const unsigned samples = p.scope ? unsigned(p.scope->pass.attachments[0].image.samples) : 0u;
        const uint64_t sig = (hash << 24) ^ (uint64_t(bool(p.scope)) << 23) ^ (uint64_t(p.targetCount & 15u) << 19) ^
                             (uint64_t(colors.mask & 0xffu) << 11) ^ (uint64_t(f.framebufferMask & 0xffu) << 3) ^
                             (uint64_t(samples & 7u) << 1) ^ uint64_t(p.tests.discard);
        const uint64_t key = sig ? sig : 1ull;
        for (auto &slot : seen) {
            auto old = slot.load(relaxed);
            if (!old && slot.compare_exchange_strong(old, key, relaxed)) {
                const auto n = total.fetch_add(1, relaxed) + 1;
                os_log_error(OS_LOG_DEFAULT,
                    "xMetal transform rejected gate=%{public}s op=%{public}zu scope=%{public}u "
                    "targets=%{public}u mask=%{public}x fetch=%{public}x samples=%{public}u "
                    "discard=%{public}u vertexBuffers=%{public}u textures=%{public}u n=%{public}u",
                    gate,batch.items_.size(),unsigned(bool(p.scope)),unsigned(p.targetCount),unsigned(colors.mask),
                    unsigned(f.framebufferMask),samples,unsigned(p.tests.discard),
                    unsigned(p.bufferCount),unsigned(f.sampleCount()),n);
                break;
            }
            if (old == key) break;
        }
#endif
        return batch.reject(kIOReturnUnsupported);
    };
    if (!colors.valid() || (p.colors.mask && (!p.scope || p.scope->colors.count()!=colors.count())))
        return unsupported("colors");
    if (fs.binary().has_kill && (!p.scope ||
        ((p.tests.write || p.tests.stencil) && !p.tests.discard))) return unsupported("kill");
    if (f.writesDepth != (fs.binary().depth_reg != XMETAL_IR3_NO_REG) ||
        (f.writesDepth && (!p.scope || !p.tests.writesDepth))) return unsupported("depth-write");
    if (f.framebufferMask && (!p.scope || (f.framebufferMask&~colors.mask) ||
        fs.binary().sample_shading!=(p.scope->pass.attachments[0].image.samples!=1)))
        return unsupported("fetch");
    if (!draw::supportedDevice(s.device_)) return unsupported("device");
    if (!vs.connects(fs)) return unsupported("link");
    if (!v.enabled() || !f.enabled() || !v.graphicsTable.valid() || !f.graphicsTable.valid())
        return unsupported("layout");
    if (v.buffers.size()>p.vs.size() || f.buffers.size()>p.fs.size()) return unsupported("uniforms");
    const bool depthStencilOnly = !p.targetCount && p.scope && p.scope->pass.count &&
        (p.scope->attachments[PassAttachments::depth] || p.scope->attachments[PassAttachments::stencil]);
    if ((!p.targetCount && !depthStencilOnly) || p.targetCount!=colors.count() || (p.targetCount>2 && !p.scope))
        return unsupported("targets");
    if ((!p.bufferCount && !v.constantPosition && vs.binary().vertex_id_reg==XMETAL_IR3_NO_REG) ||
        p.bufferCount>p.vertices.size()) return unsupported("vertex-input");
    if (f.sampleCount()>p.sources.size() || v.sampleCount()>p.vertexSources.size()) return unsupported("textures");
    if ((v.layer || v.viewport) && (p.baseInstance || p.instanceCount!=1)) return unsupported("raster-index");
    const auto &first=p.targets[0];
    auto valid=[&](const Buffer *b){return b && b->owner_.get()==&s && b->storage_ && b->length_;};
    if ((f.storageIndex!=UINT32_MAX)!=bool(p.storage.buffer) ||
        (f.packedStorageIndex!=UINT32_MAX)!=bool(p.packedStorage.buffer)) return batch.reject(kIOReturnBadArgument);
    for (unsigned i=0;i<f.storageCount();++i) {
        const auto &t=i ? p.packedStorage : p.storage;
        const auto *out=t.buffer;
        if (!valid(out) || out->storage_->privateImage || out->storage_->surface || !p.scope ||
            p.targetCount!=f.storageCount() || colors.mask!=f.framebufferMask || p.scope->pass.count!=p.targetCount ||
            p.scope->pass.attachments[i].load!=a8xx::LoadOp::Load ||
            p.scope->pass.attachments[i].store!=a8xx::StoreOp::Store ||
            p.scope->pass.attachments[i].image.placement!=a8xx::Placement::Linear ||
            (i && out->storage_==p.storage.buffer->storage_) || t.width!=first.width || t.height!=first.height ||
            t.format!=(i ? air::TextureFormat::R16Uint : air::TextureFormat::RGBA16Float) ||
            t.levels!=1 || t.layers!=1 || t.offset || !(t.usage&2) || p.blend.targets[i].enabled || p.blend.targets[i].mask)
            return batch.reject(kIOReturnBadArgument);
    }
    auto outputAlias=[&](const Buffer *b) {
        return (p.storage.buffer && b->storage_==p.storage.buffer->storage_) ||
               (p.packedStorage.buffer && b->storage_==p.packedStorage.buffer->storage_);
    };
    for (unsigned i=0;i<p.targetCount;++i) {
        const auto &a=p.targets[i];
        const bool transient=p.scope && p.scope->pass.attachments[i].memoryless;
        if (!(transient ? a.buffer && a.buffer->owner_.get()==&s && !a.buffer->storage_ : valid(a.buffer)) ||
            outputAlias(a.buffer) || a.width!=first.width || a.height!=first.height ||
            !air::renderableTexture(a.format) ||
            (i>=2 && a.buffer!=p.scope->attachments[PassAttachments::extraColor(i)]))
            return batch.reject(kIOReturnBadArgument);
        for (unsigned j=0;j<i;++j)
            if (a.buffer==p.targets[j].buffer) return batch.reject(kIOReturnBadArgument);
    }
    std::shared_ptr<const Session::Batch::DrawAccess> reads;
    try {
        auto &readsRef = batch.allocateDrawAccess();
        const size_t texCount = f.sampleCount()+v.sampleCount()+
                                (p.banks[0] ? p.banks[0]->views.size() : 0)+
                                (p.banks[1] ? p.banks[1]->views.size() : 0);
        if (texCount) readsRef.textures.reserve(texCount);
        reads = std::shared_ptr<const Session::Batch::DrawAccess>(std::shared_ptr<void>{}, &readsRef);
    } catch (const std::bad_alloc &) {
        return batch.reject(kIOReturnNoMemory);
    }
    auto *readsMut = const_cast<Session::Batch::DrawAccess *>(reads.get());
    if (p.targetCount>=2) readsMut->secondary=p.targets[1].buffer;
    readsMut->storage=p.storage.buffer;
    readsMut->packedStorage=p.packedStorage.buffer;
    static_assert(std::extent_v<decltype(Session::Batch::DrawAccess::reads)> == 2*geometry::maxUniforms);
    static_assert(std::extent_v<decltype(Session::Batch::DrawAccess::gpuReads)> == geometry::maxAttributes+5+
                  2*Transformed::extraReadLimit+2*geometry::maxUniforms);
    for (unsigned i=0;i<f.sampleCount();++i) {
        if (p.sources[i].nullTexture) {
            if (p.sources[i].buffer || !(f.nullCheckedSamples & (1u<<i)))
                return batch.reject(kIOReturnBadArgument);
            continue;
        }
        auto *b=p.sources[i].buffer;
        if (!valid(b) || outputAlias(b) || b==first.buffer || b==readsMut->secondary) return batch.reject(kIOReturnBadArgument);
        readsMut->textures.push_back(b);
    }
    for (unsigned i=0;i<v.sampleCount();++i) {
        const auto *b=p.vertexSources[i].buffer;
        if (!valid(b) || outputAlias(b) || p.vertexSources[i].nullTexture)
            return batch.reject(kIOReturnBadArgument);
        for (unsigned j=0;j<p.targetCount;++j) if (b==p.targets[j].buffer)
            return batch.reject(kIOReturnBadArgument);
        readsMut->textures.push_back(b);
    }
    for (unsigned set=0;set<2;++set) {
        const auto &bank=p.banks[set];
        const auto &range=(set ? v : f).graphicsTable;
        if (bool(bank)!=range.enabled() || !range.valid()) return batch.reject(kIOReturnBadArgument);
        if (!bank) continue;
        if (!range.accepts(bank->views.size(),bank->samplers.size()))
            return batch.reject(kIOReturnBadArgument);
        for (const auto &source:bank->views) {
            const auto *b=source.buffer;
            if (!valid(b) || outputAlias(b) || source.nullTexture) return batch.reject(kIOReturnBadArgument);
            for (unsigned j=0;j<p.targetCount;++j)
                if (b==p.targets[j].buffer) return batch.reject(kIOReturnBadArgument);
            readsMut->textures.push_back(b);
        }
    }
    auto use=[&](const Transformed::Binding &a, bool prepared, Session::Batch::Access::Range range = {}) {
        if (!a.buffer) {
            if (!a.data || a.data->empty() || a.offset) return false;
            // Only an internal, reflected instance-pointer stream may use
            // a larger immutable snapshot than the public setBytes limit.
            if (&a==&p.vertices[0] && v.instanceSource==a.index && v.indirectSlot(a.index)) {
                if (prepared || p.bufferCount!=1 || !v.validArgumentReads() ||
                    !v.instanceSpan(0,a.data->size(),p.baseInstance,p.instanceCount)) return false;
                for (const auto &r:v.argumentReads) if (v.instanceArgument(r)) {
                    const size_t end=size_t(p.baseInstance)+p.instanceCount;
                    return r.count>1 && end<=r.count && a.data->size()==end*r.bytes;
                }
                return false;
            }
            return a.data->size()<=4096;
        }
        if (a.data || !valid(a.buffer) || readsMut->samples(a.buffer) || a.buffer==first.buffer ||
            outputAlias(a.buffer) ||
            a.buffer==readsMut->secondary || a.offset>=a.buffer->length_) return false;
        auto *list = prepared ? readsMut->reads : readsMut->gpuReads;
        auto &n = prepared ? readsMut->count : readsMut->gpuCount;
        const size_t cap = prepared ? std::size(readsMut->reads) : std::size(readsMut->gpuReads);
        if (prepared) {
            for (unsigned j=0;j<n;++j)
                if (list[j]==a.buffer &&
                    readsMut->readRanges[j].offset==range.offset && readsMut->readRanges[j].bytes==range.bytes)
                    return true;
            if (n==cap) return false;
            readsMut->readRanges[n]=range;
            list[n++]=a.buffer;
            return true;
        }
        for (unsigned j=0;j<n;++j) if (list[j]==a.buffer) return true;
        if (n==cap) return false;
        list[n++]=a.buffer;
        return true;
    };
    for (unsigned i=0;i<p.bufferCount;++i)
        if (!use(p.vertices[i], false)) return batch.reject(kIOReturnBadArgument);
    readsMut->indexed=p.indexWidth!=0;
    readsMut->framebufferFetch=f.framebufferMask!=0;
    for (unsigned bits=f.framebufferMask;bits;bits&=bits-1) {
        const auto slot=colors.packed(__builtin_ctz(bits));
        if (slot>=p.targetCount) return batch.reject(kIOReturnBadArgument);
        readsMut->physicalFetchMask|=1u<<slot;
    }
    if (readsMut->indexed ? (!p.indices.buffer || !use(p.indices, false)) :
        (p.indices.buffer || p.indices.offset || p.baseVertex)) return batch.reject(kIOReturnBadArgument);
    if (readsMut->indexed) {
        const auto *begin=readsMut->gpuReads;
        readsMut->indexSlot=uint8_t(std::find(begin,begin+readsMut->gpuCount,p.indices.buffer)-begin);
    }
    if (f.lookupIndex!=UINT32_MAX) {
        const auto &a=p.lookup;
        if ((!a.buffer && !a.data) || a.index!=f.lookupIndex || !use(a, false) || (a.offset&1) || !f.lookupBytes)
            return batch.reject(kIOReturnBadArgument);
        const size_t length=a.buffer ? a.buffer->length_ : a.data->size();
        if (a.offset>length || f.lookupBytes>length-a.offset) return batch.reject(kIOReturnBadArgument);
    } else if (p.lookup.buffer || p.lookup.data || p.lookup.offset) {
        return batch.reject(kIOReturnBadArgument);
    }
    if (f.byteBufferIndex!=UINT8_MAX) {
        const auto &a=p.byteBuffer;
        if ((!a.buffer && !a.data) || a.index!=f.byteBufferIndex || !use(a, false))
            return batch.reject(kIOReturnBadArgument);
        const size_t length=a.buffer ? a.buffer->length_ : a.data->size();
        if (!f.byteBufferSpan(a.offset,length)) return batch.reject(kIOReturnBadArgument);
    } else if (p.byteBuffer.buffer || p.byteBuffer.data || p.byteBuffer.offset) {
        return batch.reject(kIOReturnBadArgument);
    }
    for (unsigned i=0;i<p.extraReads.size();++i) {
        const auto &a=p.extraReads[i];
        const auto &r=f.extraReads[i];
        if (!r.enabled()) {
            if (a.buffer || a.data || a.offset) return batch.reject(kIOReturnBadArgument);
            continue;
        }
        if (a.index!=r.index || r.shift>2 || !use(a,false) || (a.offset&((1u<<r.shift)-1)) ||
            f.byteBufferSpan(a.offset,a.buffer ? a.buffer->length_ : a.data->size())<(1u<<r.shift))
            return batch.reject(kIOReturnBadArgument);
    }
    auto vertexRead=[&](const Transformed::Binding &a,uint32_t index,size_t width,size_t required) {
        if (index==UINT32_MAX) return !a.buffer && !a.data && !a.offset;
        if ((index>=31 && index!=v.immutableIndex) || a.index!=index ||
            !required || a.offset%width || !use(a, false)) return false;
        const auto length=a.buffer ? a.buffer->length_ : a.data->size();
        return required<=v.byteBufferSpan(a.offset,length);
    };
    if (v.bufferElementShift>2 || v.vertexLookupShift>2 ||
        !vertexRead(p.vertexLookup,v.lookupIndex,1u<<v.vertexLookupShift,v.lookupBytes) ||
        !vertexRead(p.vertexBytes,v.byteBufferIndex==UINT8_MAX ? UINT32_MAX : v.byteBufferIndex,
                    1u<<v.bufferElementShift,1u<<v.bufferElementShift)) return batch.reject(kIOReturnBadArgument);
    for (unsigned i=0;i<p.vertexExtra.size();++i) {
        const auto r=v.extraReads[i];
        if (r.shift>2 || !vertexRead(p.vertexExtra[i],r.enabled() ? r.index : UINT32_MAX,
                                     1u<<r.shift,1u<<r.shift)) return batch.reject(kIOReturnBadArgument);
    }
    uint32_t gpuVsUniforms = 0, gpuFsUniforms = 0;
    auto gpuUniformOK = [&](const air::Shader &shader, unsigned slotIndex, const Transformed::Binding &a) -> bool {
        if (!a.buffer || !a.buffer->storage_ || (a.offset & 3u)) return false;
        if (shader.interpolated().levelBufferIndex == a.index) return false;
        const auto &b = shader.binary();
        const uint64_t boBytes = a.buffer->storage_->mapping.bytes;
        for (unsigned k = 0; k < b.uniform_range_count; ++k) {
            const auto &r = b.uniform_ranges[k];
            if (r.slot != slotIndex) continue;
            const uint64_t srcOff = a.offset + r.source_offset;
            const bool direct = !(srcOff & 15u) && r.source_bytes == r.constant_bytes &&
                                srcOff <= boBytes && r.constant_bytes <= boBytes - srcOff;
            if (direct) continue;
            const uint64_t copyBytes = (uint64_t(r.source_bytes) + 3u) & ~3ull;
            if ((srcOff & 3u) || srcOff > boBytes || copyBytes > boBytes - srcOff) return false;
        }
        return true;
    };
    auto useUniform=[&](const air::Shader &shader, unsigned slotIndex, const Transformed::Binding &a,
                        const auto &u, uint32_t &gpuMask) {
        if (!a.buffer) return use(a, true);
        if (a.offset > a.buffer->length_ || u.bytes > a.buffer->length_ - a.offset) return false;
        const bool isPrivate = a.buffer->storage_ && a.buffer->storage_->privateBuffer;
        const bool pendingGpuWrite = !isPrivate && batch.hasPendingComputeWrite(a.buffer, a.offset, u.bytes) &&
                                     gpuUniformOK(shader, slotIndex, a);
        if (isPrivate || pendingGpuWrite) {
            if (use(a, false)) {
                gpuMask |= 1u << slotIndex;
                return true;
            }
            if (pendingGpuWrite) return false;
        }
        const Session::Batch::Access::Range range =
            (shader.interpolated().levelBufferIndex == a.index)
                ? Session::Batch::Access::Range{0, 0}
                : Session::Batch::Access::Range{a.offset, u.bytes};
        return use(a, true, range);
    };
    for (size_t i=0;i<v.buffers.size();++i)
        if (!useUniform(vs, unsigned(i), p.vs[i], v.buffers[i], gpuVsUniforms)) return batch.reject(kIOReturnBadArgument);
    for (size_t i=0;i<f.buffers.size();++i)
        if (!useUniform(fs, unsigned(i), p.fs[i], f.buffers[i], gpuFsUniforms)) return batch.reject(kIOReturnBadArgument);
    readsMut->gpuUniforms = gpuVsUniforms || gpuFsUniforms; // May stage a range via CP_MEMCPY.

    Session::DrawReceipt receipt{};
    if (p.targetCount && !p.storage.buffer && draw::bgra(first.format) && first.buffer->storage_ &&
        !first.buffer->storage_->privateImage &&
        (!p.scope || p.scope->pass.attachments[0].store == a8xx::StoreOp::Store))
        receipt={first.buffer->storage_,0,first.width,first.height,first.pitch};
    const Buffer *primaryWrite = p.targetCount ? first.buffer
        : (p.scope->attachments[PassAttachments::depth] ? p.scope->attachments[PassAttachments::depth]
                                                        : p.scope->attachments[PassAttachments::stencil]);
    Session::Batch::Access access{Session::Batch::Engine::Draw,nullptr,nullptr,primaryWrite,
                                  &vs,&fs,nullptr,std::move(reads)};
    if (p.scope) access.attachments=&p.scope->attachments;
    access.order=p.tests.order();
    access.testOrder=p.tests.testOrder();
    access.depthBiasOrClamp=p.tests.depthBiasOrClamp || p.raster.bias!=0.0f || p.raster.slope!=0.0f || p.raster.clamp;
    access.writesStencil=p.tests.writesStencil();
    if (access.depthBiasOrClamp) access.order = access.testOrder = a8xx::DepthOrder::None;
    access.dynamicRaster=p.raster.dynamic();
    access.dynamicBlend=p.blend.active();
    access.inPassBarrier=p.inPassBarrier;
    access.query=p.query;
    access.destinationReads=uint8_t(p.blend.destinationReads());
    access.storedColorMask=storedColorMask(p.scope);
    access.fullOverwriteMask=fullOverwriteColorMask(p.scope);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
    if (p.targetCount && icontrace::traced(first.buffer->storage_)) {
        access.iconState = icontrace::output(p,first.width,first.height);
        if (f.framebufferMask) access.iconState |= icontrace::Destination;
        for (unsigned i=0;i<f.sampleCount();++i)
            access.iconState |= p.sources[i].nullTexture ? icontrace::NullSample : icontrace::input(p.sources[i].format);
    }
#endif
    access.privateColorStore=!access.destinationReads && !f.framebufferMask &&
                             privateColorStore(p.scope,p.scissor);
    if ((access.dynamicRaster || access.dynamicBlend) && !p.scope) return batch.reject(kIOReturnBadArgument);
#if XMETAL_ESTIMATED_FRAGMENTS
    if (p.scope && p.primitive == draw::Primitive::TriangleStrip && p.count == 4 && !p.indexWidth && p.instanceCount == 1)
        access.estimatedFragments = p.scope->estimate(p.scissor);
#endif
    return batch.record(access,receipt,[&s,&vs,&fs,drawPtr=std::move(drawPtr),colors,gpuVsUniforms,gpuFsUniforms](auto &storage,auto &ib,NativeRenderStream *stream)->IOReturn {
        const Transformed &p = *drawPtr;
        static thread_local tg::Image image{};
        tg::Pass d{};
        d.chipId=s.device_.chip_id; d.owner=&s;
        d.vaStart=s.device_.va_start; d.vaBytes=s.device_.va_size;
        d.firstVertex=p.first; d.vertexCount=p.count;
        d.instanceCount=p.instanceCount;
        d.firstInstance=p.baseInstance;
        d.triangleFactors=p.triangleFactors ? &*p.triangleFactors : nullptr;
        d.primitive=p.primitive;
        d.width=p.targetCount ? p.targets[0].width : p.scope->pass.size.width;
        d.height=p.targetCount ? p.targets[0].height : p.scope->pass.size.height;
        d.layout=p.layout;
        auto data=[&](const Buffer *b){return draw::Mapping{&s,b->storage_->mapping,b->length_,3};};
        tg::IndexBuffer indices{};
        if (p.indexWidth) {
            indices={data(p.indices.buffer),p.indices.offset,p.indexWidth,p.baseVertex};
            d.indices=&indices;
        }
        d.targetCount=p.targetCount;
        d.colors=colors;
        uint32_t transient=0;
        for (unsigned i=0;i<p.targetCount;++i) {
            const auto &t=p.targets[i];
            if (!t.buffer->storage_) transient|=1u<<i;
            auto mapping=t.buffer->storage_ ? data(t.buffer) : draw::Mapping{};
            const auto output=geometry::outputIndex(fs.binary(),colors.logical(i));
            const unsigned mask=output!=UINT32_MAX ? fs.binary().outputs[output].mask : 0u;
            if (p.blend.targets[i].mask & ~mask) return kIOReturnBadArgument;
            d.targets[i]={mapping,mapping.bo.handle,0,t.format,t.pitch,draw::Load::Load,draw::Store::Store,mask};
        }
        d.bufferCount=p.bufferCount;
        for (unsigned i=0;i<p.bufferCount;++i) {
            const auto &a=p.vertices[i];
            if (a.buffer) {
                auto m=data(a.buffer);
                d.vertices[i]={a.index,m,a.offset,m.bo.handle};
            } else {
                // Reuse only immutable bytes. Each draw revalidates its own fetch layout and extent.
                const bool single=stream && p.bufferCount==1;
                Allocation *snapshot=single && stream->inlineVertices==a.data ? stream->vertexSnapshot : nullptr;
                if (!snapshot) {
                    if (auto e=storage.allocate(a.data->size(),snapshot)) return e;
                    std::memcpy(snapshot->address,a.data->data(),a.data->size());
                    if (single) {
                        stream->inlineVertices=a.data;
                        stream->vertexSnapshot=snapshot;
                    }
                }
                d.vertices[i]={a.index,{&s,snapshot->mapping,a.data->size(),1},0,snapshot->mapping.handle};
            }
        }
        // Fetch constant bytes under the VM lock. CPU snapshots live in
        // the recorded work, while an MTLBuffer can change until commit.
        // Deduplicate imported buffer validation across VS/FS slots and
        // draws of the same render pass while holding Session::lock_.
        std::array<NativeRenderStream::HostBytesEntry, 16> localHostCache{};
        unsigned localHostCount = 0;
        auto resolveHostBytes=[&](Allocation &bo) -> const void * {
            if (!bo.surface) return bo.address;
            auto &cache = stream ? stream->hostBytesCache : localHostCache;
            auto &count = stream ? stream->hostBytesCount : localHostCount;
            for (unsigned i = 0; i < count; ++i)
                if (cache[i].bo == &bo) return cache[i].bytes;
            const void *bytes = bo.surface->readableHostBytes(bo.address);
            if (bytes && count < cache.size()) cache[count++] = {&bo, bytes};
            return bytes;
        };
        auto populate=[&](const auto &bindings,const air::Shader &shader,auto &slots,uint32_t gpuMask) {
            unsigned n=0;
            for (const auto &u:shader.interpolated().buffers) {
                const unsigned slotIdx=n;
                const auto &a=bindings[n];
                auto &dst=slots[n++];
                if (a.buffer) {
                    auto m=data(a.buffer);
                    if (a.buffer->storage_->privateBuffer || (gpuMask & (1u << slotIdx))) {
                        dst={a.index,nullptr,size_t(m.length),a.offset,m,m.bo.handle};
                    } else {
                        const void *bytes=resolveHostBytes(*a.buffer->storage_);
                        if (!bytes) return 0u;
                        dst={a.index,bytes,size_t(m.length),a.offset,m,m.bo.handle};
                    }
                } else dst={a.index,a.data->data(),a.data->size()};
                const size_t reqAlign = dst.bytes ? size_t(u.alignment) : size_t(4);
                if (a.index!=u.index || (!dst.bytes && !dst.allocation) || dst.offset>dst.length ||
                    u.bytes>dst.length-dst.offset || !u.alignment || dst.offset%reqAlign) return 0u;
            }
            return n;
        };
        d.vsCount=populate(p.vs,vs,d.vs,gpuVsUniforms);
        d.fsCount=populate(p.fs,fs,d.fs,gpuFsUniforms);
        if (d.vsCount!=vs.interpolated().buffers.size() || d.fsCount!=fs.interpolated().buffers.size())
            return kIOReturnBadArgument;
        const uint64_t scratchBytes = tg::uniformScratchBytes(vs,fs,d);
        Allocation *uniformScratch = nullptr;
        draw::Mapping scratchMapping{};
        if (scratchBytes) {
            if (auto e=storage.allocate(scratchBytes,uniformScratch,false,Session::Placement::Scratch)) return e;
            scratchMapping={&s,uniformScratch->mapping,scratchBytes,3};
            d.uniformScratch=&scratchMapping;
            d.uniformScratchOffset=0;
        }
        Allocation *vertex=nullptr,*fragment=nullptr,*commands=nullptr,*table=nullptr;
        if (auto e=storage.program(vs,vertex)) return e;
        if (auto e=storage.program(fs,fragment)) return e;
        if (stream) commands=&stream->bo;
        else {
            // The direct pass header (prefix + sysmem), eight targets, raster state and tail fit in prefixWords + 312 words.
            const auto words=sm8850gpu::context::prefixWords+312+ib2Capacity(vs.binary(),fs.binary(),true)+
                             privateUniformExtraWords(vs.binary(),fs.binary())+(d.indices?14:0);
            const auto bytes=std::min(sizeof(image.commands),words*sizeof(uint32_t));
            if (auto e=storage.allocate(bytes,commands)) return e;
        }
        d.vertexCode={&s,vertex->mapping,vs.binary().code_bytes,1};
        d.fragmentCode={&s,fragment->mapping,fs.binary().code_bytes,1};
        d.commands={&s,commands->mapping,commands->mapping.bytes,1};
        const auto &layout=fs.interpolated();
        const auto slots=layout.descriptorCount();
        storage.beginDraw();
        uint32_t fragmentOffset=0;
        draw::Mapping descriptors{};
        if (slots) {
            const size_t bytes=slots*sizeof(image.descriptors);
            if (auto e=storage.fragmentDescriptors(bytes,table,fragmentOffset)) return e;
            descriptors={&s,table->mapping,bytes,1};
        }
        const auto vertexSlots=vs.interpolated().descriptorCount();
        Allocation *vertexTable=nullptr;
        tg::Lookup vertexLut{},vertexView{};
        std::array<tg::Lookup,Transformed::extraReadLimit> vertexExtra{};
        draw::Mapping vertexDescriptors{};
        if (vertexSlots) {
            const auto bytes=sizeof(image.descriptors)*vertexSlots;
            if (auto e=storage.descriptors(bytes,vertexTable)) return e;
            vertexDescriptors={&s,vertexTable->mapping,bytes,1};
            auto view=[&](const Transformed::Binding &b,tg::Lookup &out)->IOReturn {
                draw::Mapping binding{};
                if (b.buffer) binding=data(b.buffer);
                else {
                    Allocation *temp=nullptr;
                    if (auto e=storage.allocate(b.data->size(),temp)) return e;
                    memcpy(temp->address,b.data->data(),b.data->size());
                    binding={&s,temp->mapping,b.data->size(),1};
                }
                out={binding,b.offset,binding.bo.handle,vertexDescriptors};
                return kIOReturnSuccess;
            };
            if (p.vertexLookup.buffer || p.vertexLookup.data) {
                if (auto e=view(p.vertexLookup,vertexLut)) return e;
                d.vertexLookup=&vertexLut;
            }
            if (p.vertexBytes.buffer || p.vertexBytes.data) {
                if (auto e=view(p.vertexBytes,vertexView)) return e;
                d.vertexBytes=&vertexView;
            }
            for (unsigned i=0;i<vs.interpolated().extraReadCount();++i) {
                if (auto e=view(p.vertexExtra[i],vertexExtra[i])) return e;
                d.vertexExtra[i]=&vertexExtra[i];
            }
        }
        auto stageLookup=[&](const Transformed::Binding &b,tg::Lookup &out)->IOReturn {
            draw::Mapping binding{};
            if (b.buffer) binding=data(b.buffer);
            else {
                Allocation *temp=nullptr;
                if (auto e=storage.allocate(b.data->size(),temp)) return e;
                std::memcpy(temp->address,b.data->data(),b.data->size());
                binding={&s,temp->mapping,b.data->size(),1};
            }
            out={binding,b.offset,binding.bo.handle,descriptors};
            return kIOReturnSuccess;
        };
        tg::Lookup lut{};
        if (p.lookup.buffer || p.lookup.data) {
            if (auto e=stageLookup(p.lookup,lut)) return e;
            d.lookup=&lut;
        }
        tg::Lookup byteView{};
        if (p.byteBuffer.buffer || p.byteBuffer.data) {
            if (auto e=stageLookup(p.byteBuffer,byteView)) return e;
            d.byteBuffer=&byteView;
        }
        std::array<tg::Lookup,Transformed::extraReadLimit> extra{};
        for (unsigned i=0;i<layout.extraReadCount();++i) {
            if (auto e=stageLookup(p.extraReads[i],extra[i])) return e;
            d.extraReads[i]=&extra[i];
        }
        tg::Framebuffer fb{};
        if (layout.framebufferMask) {
            if (!stream) return kIOReturnBadArgument;
            fb={descriptors,&stream->inputs,p.scope->pass.attachments[0].image.samples};
            d.framebuffer=&fb;
        }
        using Samples=std::array<draw::SampledBinding,Transformed::maxSamples>;
        Samples bindings{}, vertexBindings{};
        auto sample=[&](const auto &stage,const auto &sources,const auto &samplers,const auto &uniforms,
                        unsigned count,const draw::Mapping &table,Samples &out) {
            out[0].descriptors=table;
            for (unsigned i=0;i<stage.sampleCount();++i) {
                const auto &src=sources[i];
                auto &binding=out[i];
                const auto slot=stage.sample(i);
                binding.sampler=samplers[i];
                if (src.nullTexture) {
                    binding.nullTexture=true;
                    binding.texture.index=slot.textureIndex;
                    binding.sampler.index=slot.samplerIndex;
                    continue;
                }
                binding.source=data(src.buffer);
                binding.privateColor=src.buffer->privateImageLayout();
                const auto &bo=binding.source.bo;
                binding.texture={slot.textureIndex,src.format,src.usage,src.width,src.height,src.levels,src.layers,1,
                                 bo.handle,bo.gpuAddr,bo.bytes,src.offset,src.pitch,!binding.privateColor,src.chain,src.swizzle};
            }
            if (stage.levelBufferIndex!=UINT32_MAX) {
                for (unsigned i=0;i<count;++i) if (uniforms[i].index==stage.levelBufferIndex) {
                    const auto &u=uniforms[i];
                    if (!u.bytes || u.offset>u.length) return false;
                    out[0].levelUniform=static_cast<const uint8_t *>(u.bytes)+u.offset;
                    out[0].levelBytes=u.length-u.offset;
                    return true;
                }
                return false;
            }
            return true;
        };
        d.vertexSampleCount=vs.interpolated().sampleCount();
        if (d.vertexSampleCount) {
            if (!sample(vs.interpolated(),p.vertexSources,p.vertexSamplers,d.vs,d.vsCount,
                        vertexDescriptors,vertexBindings)) return kIOReturnBadArgument;
            d.vertexSample=vertexBindings.data();
        }
        d.sampleCount=layout.sampleCount();
        if (d.sampleCount) {
            if (!sample(layout,p.sources,p.samplers,d.fs,d.fsCount,descriptors,bindings))
                return kIOReturnBadArgument;
            d.sample=bindings.data();
        }
        Allocation *banks[2]{};
        for (unsigned set=0;set<2;++set) if (const auto &input=p.banks[set]) {
            auto &out=d.banks[set];
            const auto bytes=64u*(input->views.size()+input->samplers.size());
            if (auto e=storage.descriptors(bytes,banks[set])) return e;
            out.descriptors={&s,banks[set]->mapping,bytes,1};
            try {
                out.views.resize(input->views.size());
                out.samplers=input->samplers;
            } catch (const std::bad_alloc &) { return kIOReturnNoMemory; }
            for (uint32_t i=0;i<input->views.size();++i) {
                const auto &src=input->views[i];
                auto &binding=out.views[i];
                binding.source=data(src.buffer);
                binding.privateColor=src.buffer->privateImageLayout();
                const auto &bo=binding.source.bo;
                binding.texture={i,src.format,src.usage,src.width,src.height,src.levels,src.layers,1,
                                 bo.handle,bo.gpuAddr,bo.bytes,src.offset,src.pitch,!binding.privateColor,src.chain,src.swizzle};
            }
        }
        tg::Storage output{};
        Allocation *uav=nullptr;
        if (p.storage.buffer) {
            const size_t bytes=64*layout.storageCount();
            if (auto e=storage.descriptors(bytes,uav)) return e;
            const auto &t=p.storage;
            output={data(t.buffer),{&s,uav->mapping,bytes,1},t.width,t.height,t.pitch};
            if (p.packedStorage.buffer) {
                output.packed=data(p.packedStorage.buffer);
                output.packedPitch=p.packedStorage.pitch;
            }
            d.storage=&output;
        }
        const bool emitPrologue = !(stream && stream->draws > 0 &&
            stream->targetsBegin == sm8850gpu::context::prefixWords + sm8850gpu::draw::detail::sysmemWords &&
            stream->width == d.width && stream->height == d.height);
        geometry::Pipeline cachedPipeline{};
        auto packAttrs = [](const geometry::VertexLayout &vl) {
            std::array<std::array<uint32_t, 7>, 8> packed{};
            for (unsigned i = 0; i < vl.count && i < 8; ++i) {
                const auto &a = vl.attributes[i];
                packed[i] = {a.index, a.buffer, a.offset, a.stride, uint32_t(a.format),
                             uint32_t(a.instanced), a.stepRate};
            }
            return packed;
        };
        bool pipeHit = false;
        const auto attrKey = packAttrs(d.layout);
        for (auto &entry : s.pipelineCache_) {
            if (entry.vs == &vs && entry.fs == &fs && entry.attrCount == d.layout.count &&
                entry.attrs == attrKey && entry.pipeline.size() == sizeof(cachedPipeline)) {
                std::memcpy(&cachedPipeline, entry.pipeline.data(), sizeof(cachedPipeline));
                entry.stamp = ++s.pipelineCacheClock_;
                pipeHit = true;
                break;
            }
        }
        if (!pipeHit) {
            if (!tg::linkPipeline(vs, fs, d.layout, cachedPipeline)) return kIOReturnBadArgument;
            try {
                constexpr size_t kMaxPipelines = 256;
                Session::PipelineCacheEntry entry{&vs, &fs, d.layout.count, attrKey, {}, ++s.pipelineCacheClock_};
                entry.pipeline.resize(sizeof(cachedPipeline));
                std::memcpy(entry.pipeline.data(), &cachedPipeline, sizeof(cachedPipeline));
                if (s.pipelineCache_.size() < kMaxPipelines) {
                    s.pipelineCache_.push_back(std::move(entry));
                } else {
                    auto victim = std::min_element(s.pipelineCache_.begin(), s.pipelineCache_.end(),
                        [](const auto &a, const auto &b) { return a.stamp < b.stamp; });
                    *victim = std::move(entry);
                }
            } catch (const std::bad_alloc &) {
            }
        }
        if ((transient && !stream) ||
            tg::planInto(vs,fs,d,cachedPipeline,image,transient,stream && stream->blendColors && !uav,
                         fragmentOffset,emitPrologue)!=draw::Status::Ok ||
            !image.words || image.words>image.commands.size())
            return kIOReturnBadArgument;
        for (unsigned set=0;set<2;++set) if (banks[set]) {
            const auto &words=image.graphicsDescriptors[set];
            if (words.size()*sizeof(uint32_t)!=d.banks[set].descriptors.length) return kIOReturnBadArgument;
            std::memcpy(banks[set]->address,words.data(),d.banks[set].descriptors.length);
        }
        if (uav) std::memcpy(uav->address,image.storageDescriptor.data(),output.descriptors.length);
        if (vertexTable) std::memcpy(vertexTable->address,image.vertexDescriptors.data(),sizeof(image.descriptors)*vertexSlots);
        if (table) {
            auto *dst=static_cast<uint8_t *>(table->address)+fragmentOffset;
            const auto *src=slots>1 ? image.multiDescriptors.data() : image.descriptors.data();
            std::memcpy(dst,src,sizeof(image.descriptors)*slots);
        }
#if XMETAL_VSC
        if (stream && stream->binning) {
            xMetalBinningView drawVs{};
            const uint64_t drawCode = vertex && vertex->binningOffset ? vertex->mapping.gpuAddr + vertex->binningOffset : 0;
            if (vertexSlots || p.banks[1] || !drawCode ||
                !xmetal_binary_binning(&vs.binary(),&drawVs,nullptr,0) ||
                !stream->binning->append(d,vs,drawVs,drawCode,p.scissor,stream->data(),
                                         stream->dynamicRaster ? &p.raster : nullptr))
                stream->binning = nullptr;
        }
#endif
        if (stream) return stream->append(image, {d.width,d.height}, p.scissor, p.tests, p.raster, p.blend,
                                          layout.framebufferMask != 0 || p.inPassBarrier, emitPrologue);
        if (p.scissor && !NativeRenderStream::clip(image, {d.width,d.height}, *p.scissor))
            return kIOReturnBadArgument;
        const size_t bytes=image.words*sizeof(uint32_t);
        if (bytes>commands->mapping.bytes) return kIOReturnNoSpace;
        std::memcpy(commands->address,image.commands.data(),bytes);
        ib={commands->mapping.handle,commands->mapping.gpuAddr,bytes};
        storage.rootSpace={commands,commands->mapping.bytes};
        return kIOReturnSuccess;
    }, p.scope, group);
}

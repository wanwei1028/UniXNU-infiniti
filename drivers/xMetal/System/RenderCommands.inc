// SPDX-License-Identifier: BSD-2-Clause-Patent
- (void)setViewport:(MTLViewport)v
{
    [self checkActive];
    if (!_raster.viewport(v.originX, v.originY, v.width, v.height, v.znear, v.zfar, _scope->pass.size))
        [_owner recordEncodeError:kIOReturnBadArgument source:"viewport"];
}
- (void)setViewports:(const MTLViewport *)views count:(NSUInteger)count
{
    [self checkActive];
    if (views && count == 1) [self setViewport:*views];
    else [_owner recordEncodeError:kIOReturnBadArgument source:"viewport"];
}
- (void)setScissorRects:(const MTLScissorRect *)rects count:(NSUInteger)count
{
    [self checkActive];
    if (rects && count == 1) [self setScissorRect:*rects];
    else [_owner recordEncodeError:kIOReturnBadArgument source:"scissor"];
}
- (void)setCullMode:(MTLCullMode)mode
{
    [self checkActive];
    if (mode <= MTLCullModeBack) _raster.cull = uint8_t(mode);
    else [_owner recordEncodeError:kIOReturnBadArgument source:"raster-state"];
}
- (void)setFrontFacingWinding:(MTLWinding)winding
{
    [self checkActive];
    if (winding <= MTLWindingCounterClockwise) _raster.ccw = winding == MTLWindingCounterClockwise;
    else [_owner recordEncodeError:kIOReturnBadArgument source:"raster-state"];
}
- (void)setTriangleFillMode:(MTLTriangleFillMode)fill
{
    [self checkActive];
    if (fill <= MTLTriangleFillModeLines) _raster.lines = fill == MTLTriangleFillModeLines;
    else [_owner recordEncodeError:kIOReturnBadArgument source:"raster-state"];
}
- (void)setDepthClipMode:(MTLDepthClipMode)mode
{
    [self checkActive];
    if (mode <= MTLDepthClipModeClamp) _raster.clamp = mode == MTLDepthClipModeClamp;
    else [_owner recordEncodeError:kIOReturnBadArgument source:"raster-state"];
}
- (void)setDepthBias:(float)bias slopeScale:(float)slope clamp:(float)limit
{
    [self checkActive];
    if (!std::isfinite(bias) || !std::isfinite(slope) || !std::isfinite(limit)) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"raster-state"];
        return;
    }
    _raster.bias = bias;
    _raster.slope = slope;
    _raster.limit = limit;
}
#include "EncoderCommands.inc"
#include "MeshRenderState.inc"
- (void)sampleCountersInBuffer:(id<MTLCounterSampleBuffer>)samples atSampleIndex:(NSUInteger)i withBarrier:(BOOL)wait
{
    [self checkActive];
    if (_childWork) { [_owner recordEncoderError:kIOReturnUnsupported]; return; }
    [_owner recordTimestamp:samples index:i barrier:wait];
    if (_hasDraw) _barrierPending=true;
}
- (void)setVertexAmplificationCount:(NSUInteger)count viewMappings:(const MTLVertexAmplificationViewMapping *)views
{
    [self checkActive];
    if (!capabilities::vertexAmplificationCount(count) ||
        (views && (views->viewportArrayIndexOffset || views->renderTargetArrayIndexOffset)))
        [_owner recordEncoderError:kIOReturnUnsupported];
}
- (void)setColorStoreActionOptions:(MTLStoreActionOptions)options atIndex:(NSUInteger)index
{
    [self checkActive];
    if (index>=_pass.colors.size() || !_pass.colors[index].texture) [_owner recordEncoderError:kIOReturnBadArgument];
    else if (options) [_owner recordEncoderError:kIOReturnUnsupported];
}
- (void)setDepthStoreActionOptions:(MTLStoreActionOptions)options
{
    [self checkActive];
    if (!_pass.depthTexture) [_owner recordEncoderError:kIOReturnBadArgument];
    else if (options) [_owner recordEncoderError:kIOReturnUnsupported];
}
- (void)setStencilStoreActionOptions:(MTLStoreActionOptions)options
{
    [self checkActive];
    if (!_pass.stencilTexture) [_owner recordEncoderError:kIOReturnBadArgument];
    else if (options) [_owner recordEncoderError:kIOReturnUnsupported];
}
- (BOOL)validBarrierAfter:(MTLRenderStages)after before:(MTLRenderStages)before
{
    [self checkActive];
    const MTLRenderStages stages=[self renderFenceStages];
    if (after && before && !((after|before)&~stages)) return YES;
    [_owner recordEncoderError:kIOReturnBadArgument];
    return NO;
}
- (void)memoryBarrierWithScope:(MTLBarrierScope)scope afterStages:(MTLRenderStages)after
                  beforeStages:(MTLRenderStages)before
{
    if (![self validBarrierAfter:after before:before]) return;
    constexpr MTLBarrierScope renderTargets = MTLBarrierScope(1UL << 2);
    if (!scope || (scope & ~(MTLBarrierScopeBuffers | MTLBarrierScopeTextures | renderTargets)))
        [_owner recordEncoderError:kIOReturnBadArgument];
    // Current render programs write attachments only. Vertex and uniform inputs are read-only.
    // Fragment-only MTLBarrierScopeRenderTargets stays on-chip inside the render pass (CCU/raster
    // barrier, works natively with memoryless attachments) instead of splitting and flushing to DDR.
    else if (_hasDraw && (after & MTLRenderStageFragment) &&
             (scope & (MTLBarrierScopeTextures | renderTargets))) {
        if (!(scope & MTLBarrierScopeTextures) &&
            after == MTLRenderStageFragment && before == MTLRenderStageFragment)
            _inPassBarrierPending = true;
        else
            _barrierPending = true;
    }
}
- (void)textureBarrier
{
    [self checkActive];
    if (_hasDraw) _inPassBarrierPending = true;
}
- (void)memoryBarrierWithResources:(const id<MTLResource> __unsafe_unretained *)resources count:(NSUInteger)count
                       afterStages:(MTLRenderStages)after beforeStages:(MTLRenderStages)before
{
    if (![self validBarrierAfter:after before:before]) return;
    if (!resources || !count || count>NSUIntegerMax/sizeof(id)) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    for (NSUInteger i=0;i<count;++i) {
        id resource=resources[i];
        const auto cls=object_getClass(resource);
        if (cls!=xMetalTexture.class && cls!=xMetalBuffer.class) {
            [_owner recordEncoderError:kIOReturnBadArgument];
            return;
        }
        [_owner trackEncoderResource:resource];
        if (!_hasDraw || !(after & MTLRenderStageFragment)) continue;
        const auto backing=cls==xMetalTexture.class ? [static_cast<xMetalTexture *>(resource) backing]
                                                   : [static_cast<xMetalBuffer *>(resource) backing];
        for (unsigned j=0;j<_scope->colors.count();++j)
            if (backing==_targets[j].backing) _barrierPending=true;
        if (backing==_pass.depthTexture.backing || backing==_pass.stencilTexture.backing)
            _barrierPending=true;
    }
}
- (BOOL)resumeAfterBarrier
{
    // Retire the preceding writes before reloading. Only the last segment may resolve or discard.
    xMetalRenderPassDescriptor *head=[_pass copy];
    xMetalRenderPassDescriptor *tail=[_pass copy];
    if (!head || !tail) return NO;
    const auto passSize = _scope->pass.size;
    const bool uncompressedSpill = _pass.executionMode == xMetalRenderModeGmem;
    auto makeSpill = [&](xMetalTexture *orig) -> xMetalTexture * {
        auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:orig.pixelFormat
            width:passSize.width height:passSize.height mipmapped:NO];
        d.textureType = orig.sampleCount > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
        d.sampleCount = orig.sampleCount;
        d.storageMode = MTLStorageModePrivate;
        d.usage = MTLTextureUsageRenderTarget;
        const bool depthSpill = orig.pixelFormat == MTLPixelFormatDepth16Unorm ||
            orig.pixelFormat == MTLPixelFormatDepth32Float ||
            orig.pixelFormat == MTLPixelFormatDepth32Float_Stencil8;
        if (uncompressedSpill && (colorImageFormat(orig.pixelFormat) != gpu::Format::Invalid || depthSpill)) {
            d.allowGPUOptimizedContents = NO;
            return [_device newSpillTextureWithDescriptor:d];
        }
        return [_device newTextureWithDescriptor:d];
    };
    RenderTextures newColorSpill{};
    for (unsigned i=0;i<_pass.colors.size();++i) {
        const auto c=_pass.colors[i];
        if (!c.texture) continue;
        xMetalTexture *tex = c.texture;
        const bool memColor = (_memorylessColorMask & (1u << i)) != 0 ||
                              tex.storageMode == MTLStorageModeMemoryless;
        if (tex.storageMode == MTLStorageModeMemoryless) {
            auto spill = _colorSpill[i] ?: (newColorSpill[i] = makeSpill(tex));
            if (!spill) return NO;
            tex = spill;
        }
        const MTLStoreAction tailStore =
            (memColor && c.store == MTLStoreActionUnknown && !(c.resolve && tex.sampleCount > 1))
                ? MTLStoreActionDontCare : c.store;
        [head setColorTexture:tex resolveTexture:nil loadAction:c.load storeAction:MTLStoreActionStore
                   clearColor:c.clear atIndex:i];
        [tail setColorTexture:tex resolveTexture:c.resolve loadAction:MTLLoadActionLoad storeAction:tailStore
                   clearColor:c.clear atIndex:i];
    }
    xMetalTexture *newDepthSpill = nil, *newStencilSpill = nil;
    auto depth = _pass.depthTexture;
    auto stencil = _pass.stencilTexture;
    const bool combinedMemDS = depth && stencil && depth.backing == stencil.backing &&
        depth.storageMode == MTLStorageModeMemoryless &&
        depth.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 &&
        stencil.pixelFormat == MTLPixelFormatDepth32Float_Stencil8;
    if (combinedMemDS) {
        if (_depthWritten || _stencilWritten) {
            auto spill = _depthSpill ?: (newDepthSpill = makeSpill(depth));
            if (!spill) return NO;
            head.depthTexture = spill;
            tail.depthTexture = spill;
            head.stencilTexture = spill;
            tail.stencilTexture = spill;
            if (_depthWritten) {
                head.depthStoreAction = MTLStoreActionStore;
                tail.depthLoadAction = MTLLoadActionLoad;
            } else {
                head.depthStoreAction = MTLStoreActionDontCare;
            }
            tail.depthStoreAction = _pass.depthStoreAction == MTLStoreActionUnknown
                                        ? MTLStoreActionUnknown : MTLStoreActionDontCare;
            if (_stencilWritten) {
                head.stencilStoreAction = MTLStoreActionStore;
                tail.stencilLoadAction = MTLLoadActionLoad;
            } else {
                head.stencilStoreAction = MTLStoreActionDontCare;
            }
            tail.stencilStoreAction = _pass.stencilStoreAction == MTLStoreActionUnknown
                                          ? MTLStoreActionUnknown : MTLStoreActionDontCare;
        } else {
            head.depthStoreAction = MTLStoreActionDontCare;
            head.stencilStoreAction = MTLStoreActionDontCare;
        }
    } else {
        if (depth) {
            if (depth.storageMode == MTLStorageModeMemoryless) {
                if (_depthWritten) {
                    auto spill = _depthSpill ?: (newDepthSpill = makeSpill(depth));
                    if (!spill) return NO;
                    head.depthTexture = spill;
                    head.depthStoreAction = MTLStoreActionStore;
                    tail.depthTexture = spill;
                    tail.depthLoadAction = MTLLoadActionLoad;
                    tail.depthStoreAction = _pass.depthStoreAction == MTLStoreActionUnknown
                                                ? MTLStoreActionUnknown : MTLStoreActionDontCare;
                } else {
                    head.depthStoreAction = MTLStoreActionDontCare;
                }
            } else {
                head.depthStoreAction = MTLStoreActionStore;
                tail.depthLoadAction = MTLLoadActionLoad;
            }
        }
        if (stencil) {
            if (stencil.storageMode == MTLStorageModeMemoryless) {
                if (_stencilWritten) {
                    auto spill = _stencilSpill ?: (newStencilSpill = makeSpill(stencil));
                    if (!spill) return NO;
                    head.stencilTexture = spill;
                    head.stencilStoreAction = MTLStoreActionStore;
                    tail.stencilTexture = spill;
                    tail.stencilLoadAction = MTLLoadActionLoad;
                    tail.stencilStoreAction = _pass.stencilStoreAction == MTLStoreActionUnknown
                                                  ? MTLStoreActionUnknown : MTLStoreActionDontCare;
                } else {
                    head.stencilStoreAction = MTLStoreActionDontCare;
                }
            } else {
                head.stencilStoreAction = MTLStoreActionStore;
                tail.stencilLoadAction = MTLLoadActionLoad;
            }
        }
    }
    auto headScope = renderScope(head, _device);
    bool tailDeferred = false;
    auto tailScope = renderScope(tail, _device, &tailDeferred);
    if (!headScope || !tailScope) return NO;
    for (unsigned i = 0; i < newColorSpill.size(); ++i) {
        if (newColorSpill[i]) {
            _colorSpill[i] = newColorSpill[i];
            [_owner keepInternalResource:_colorSpill[i]];
        }
    }
    if (newDepthSpill) {
        _depthSpill = newDepthSpill;
        [_owner keepInternalResource:_depthSpill];
    }
    if (newStencilSpill) {
        _stencilSpill = newStencilSpill;
        [_owner keepInternalResource:_stencilSpill];
    }
    *_scope = *headScope;
    _scope = std::move(tailScope);
    _pass = tail;
    for (unsigned k = 0; k < _scope->colors.count(); ++k) {
        const auto slot = _scope->colors.logical(k);
        if (_colorSpill[slot]) _targets[k] = _colorSpill[slot];
    }
    _deferred = tailDeferred;
    _depthWritten = false;
    _stencilWritten = false;
    [_owner recordWork:[xMetalRenderBarrier new] error:kIOReturnSuccess];
    _barrierPending = false;
    _inPassBarrierPending = false;
    return YES;
}
- (void)setColorStoreAction:(MTLStoreAction)action atIndex:(NSUInteger)index
{
    [self checkActive];
    if (index>=gpu::maxColorTargets || !_pass.colors[index].texture || action==MTLStoreActionUnknown) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    const bool mem = (_memorylessColorMask & (1u << index)) != 0 ||
                     _pass.colors[index].texture.storageMode == MTLStorageModeMemoryless;
    if (mem && (action == MTLStoreActionStore || action == MTLStoreActionStoreAndMultisampleResolve)) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    const auto c=_pass.colors[index];
    [_pass setColorTexture:c.texture resolveTexture:c.resolve loadAction:c.load storeAction:action
                clearColor:c.clear atIndex:index];
    _deferred=true;
}
- (void)setDepthStoreAction:(MTLStoreAction)action
{
    [self checkActive];
    if (!_pass.depthTexture || action==MTLStoreActionUnknown) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    const bool mem = _memorylessDepth || _pass.depthTexture.storageMode == MTLStorageModeMemoryless;
    if (mem && (action == MTLStoreActionStore || action == MTLStoreActionStoreAndMultisampleResolve)) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    _pass.depthStoreAction=action;
    _deferred=true;
}
- (void)setStencilStoreAction:(MTLStoreAction)action
{
    [self checkActive];
    if (!_pass.stencilTexture || action==MTLStoreActionUnknown) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    const bool mem = _memorylessStencil || _pass.stencilTexture.storageMode == MTLStorageModeMemoryless;
    if (mem && (action == MTLStoreActionStore || action == MTLStoreActionStoreAndMultisampleResolve)) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    _pass.stencilStoreAction=action;
    _deferred=true;
}
- (void)setAttributeStride:(NSUInteger)stride atIndex:(NSUInteger)index
{
    if (index>=31 || (stride!=MTLAttributeStrideStatic && (!stride || stride>=4096))) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    _strides[index]=stride==MTLAttributeStrideStatic ? 0 : uint32_t(stride);
}
- (void)setVertexBuffer:(xMetalBuffer *)buffer offset:(NSUInteger)offset attributeStride:(NSUInteger)stride
                atIndex:(NSUInteger)index
{
    [self setVertexBuffer:buffer offset:offset atIndex:index];
    [self setAttributeStride:stride atIndex:index];
}
- (void)setVertexBufferOffset:(NSUInteger)offset attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index
{
    [self setVertexBufferOffset:offset atIndex:index];
    [self setAttributeStride:stride atIndex:index];
}
- (void)setVertexBytes:(const void *)bytes length:(NSUInteger)length attributeStride:(NSUInteger)stride
               atIndex:(NSUInteger)index
{
    [self setVertexBytes:bytes length:length atIndex:index];
    [self setAttributeStride:stride atIndex:index];
}
- (void)setVertexBuffers:(const id<MTLBuffer> __unsafe_unretained *)buffers offsets:(const NSUInteger *)offsets
        attributeStrides:(const NSUInteger *)strides withRange:(NSRange)r
{
    if (![self validRange:r capacity:31 data:offsets && strides ? buffers : nullptr]) return;
    for (NSUInteger i=0;i<r.length;++i)
        [self setVertexBuffer:(xMetalBuffer *)buffers[i] offset:offsets[i] attributeStride:strides[i] atIndex:r.location+i];
}
- (void)setFragmentSamplerState:(xMetalSamplerState *)sampler lodMinClamp:(float)low
                     lodMaxClamp:(float)high atIndex:(NSUInteger)index
{
    [self setFragmentSamplerState:sampler atIndex:index];
    if (index>=16 || !sm8850gpu::draw::detail::validLod(low,high))
        [_owner recordEncoderError:kIOReturnBadArgument];
    else _clamps[index]={low,high};
}
- (void)setFragmentSamplerStates:(const id<MTLSamplerState> __unsafe_unretained *)samplers
                     lodMinClamps:(const float *)low lodMaxClamps:(const float *)high withRange:(NSRange)r
{
    if (![self validRange:r capacity:16 data:low && high ? samplers : nullptr]) return;
    for (NSUInteger i=0;i<r.length;++i)
        [self setFragmentSamplerState:(xMetalSamplerState *)samplers[i] lodMinClamp:low[i] lodMaxClamp:high[i]
                               atIndex:r.location+i];
}
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage stages:(MTLRenderStages)stages
{
    [self checkActive];
    if (!stages || (stages & ~(MTLRenderStageVertex|MTLRenderStageFragment|MTLRenderStageObject|MTLRenderStageMesh|MTLRenderStageTile)) ||
        !usage || (usage & ~NSUInteger(7)) || object_getClass(resource)==xMetalHeap.class)
        [_owner recordEncoderError:kIOReturnBadArgument];
    else {
        [_owner trackEncoderResource:resource];
        // Bit 2 is the legacy sampled-texture usage.
        if (((object_getClass(resource)==xMetalBuffer.class && (usage&MTLResourceUsageRead)) ||
             (object_getClass(resource)==xMetalTexture.class && (usage&(MTLResourceUsageRead|4u)))) &&
            resource.device==_device) {
            for (unsigned i=0;i<2;++i) if (stages&(i ? MTLRenderStageFragment : MTLRenderStageVertex)) {
                if (!_stageResidents[i]) _stageResidents[i]=[NSMutableOrderedSet orderedSet];
                [_stageResidents[i] addObject:resource];
            }
        }
    }
}
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage
{
    [self useResource:resource usage:usage stages:MTLRenderStageVertex|MTLRenderStageFragment];
}
- (void)useResources:(const id<MTLResource> __unsafe_unretained *)resources count:(NSUInteger)count
               usage:(MTLResourceUsage)usage stages:(MTLRenderStages)stages
{
    [self checkActive];
    if (count && !resources) { [_owner recordEncoderError:kIOReturnBadArgument]; return; }
    for (NSUInteger i=0;i<count;++i) [self useResource:resources[i] usage:usage stages:stages];
}
- (void)useResources:(const id<MTLResource> __unsafe_unretained *)resources count:(NSUInteger)count usage:(MTLResourceUsage)usage
{
    [self useResources:resources count:count usage:usage stages:MTLRenderStageVertex|MTLRenderStageFragment];
}
- (void)useHeap:(id<MTLHeap>)heap stages:(MTLRenderStages)stages
{
    [self checkActive];
    if (!stages || (stages & ~(MTLRenderStageVertex|MTLRenderStageFragment|MTLRenderStageObject|MTLRenderStageMesh|MTLRenderStageTile)) ||
        object_getClass(heap)!=xMetalHeap.class || (id)heap.device!=_device)
        [_owner recordEncoderError:kIOReturnBadArgument];
    else {
        [_owner trackEncoderResource:heap];
        for (id item in xMetalHeapArguments((xMetalHeap *)heap)) {
            if (object_getClass(item)==xMetalTexture.class &&
                ([(xMetalTexture *)item usage] & MTLTextureUsageShaderWrite)) continue;
            [self useResource:item usage:MTLResourceUsageRead stages:stages];
        }
    }
}
- (void)useHeap:(id<MTLHeap>)heap
{
    [self useHeap:heap stages:MTLRenderStageVertex|MTLRenderStageFragment];
}
- (void)useHeaps:(const id<MTLHeap> __unsafe_unretained *)heaps count:(NSUInteger)count stages:(MTLRenderStages)stages
{
    [self checkActive];
    if (count && !heaps) { [_owner recordEncoderError:kIOReturnBadArgument]; return; }
    for (NSUInteger i=0;i<count;++i) [self useHeap:heaps[i] stages:stages];
}
- (void)useHeaps:(const id<MTLHeap> __unsafe_unretained *)heaps count:(NSUInteger)count
{
    [self useHeaps:heaps count:count stages:MTLRenderStageVertex|MTLRenderStageFragment];
}
- (void)setVertexBuffers:(const id<MTLBuffer> __unsafe_unretained *)buffers
                 offsets:(const NSUInteger *)offsets withRange:(NSRange)r
{
    if (![self validRange:r capacity:31 data:offsets ? buffers : nullptr]) return;
    for (NSUInteger i=0; i<r.length; ++i)
        [self setVertexBuffer:(xMetalBuffer *)buffers[i] offset:offsets[i] atIndex:r.location+i];
}
- (void)setFragmentBuffers:(const id<MTLBuffer> __unsafe_unretained *)buffers
                   offsets:(const NSUInteger *)offsets withRange:(NSRange)r
{
    if (![self validRange:r capacity:31 data:offsets ? buffers : nullptr]) return;
    for (NSUInteger i=0; i<r.length; ++i)
        [self setFragmentBuffer:(xMetalBuffer *)buffers[i] offset:offsets[i] atIndex:r.location+i];
}
- (void)setFragmentTextures:(const id<MTLTexture> __unsafe_unretained *)textures withRange:(NSRange)r
{
    if (![self validRange:r capacity:32 data:textures]) return;
    for (NSUInteger i=0; i<r.length; ++i)
        [self setFragmentTexture:(xMetalTexture *)textures[i] atIndex:r.location+i];
}
- (void)setFragmentSamplerStates:(const id<MTLSamplerState> __unsafe_unretained *)samplers withRange:(NSRange)r
{
    if (![self validRange:r capacity:16 data:samplers]) return;
    for (NSUInteger i=0; i<r.length; ++i)
        [self setFragmentSamplerState:(xMetalSamplerState *)samplers[i] atIndex:r.location+i];
}
- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)first vertexCount:(NSUInteger)count
{
    [self drawPrimitives:type vertexStart:first vertexCount:count instanceCount:1 baseInstance:0];
}
- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)first vertexCount:(NSUInteger)count
          instanceCount:(NSUInteger)instances
{
    [self drawPrimitives:type vertexStart:first vertexCount:count instanceCount:instances baseInstance:0];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)count indexType:(MTLIndexType)format
                  indexBuffer:(xMetalBuffer *)buffer indexBufferOffset:(NSUInteger)offset
{
    [self drawIndexedPrimitives:type indexCount:count indexType:format indexBuffer:buffer
             indexBufferOffset:offset instanceCount:1 baseVertex:0 baseInstance:0];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)count indexType:(MTLIndexType)format
                  indexBuffer:(xMetalBuffer *)buffer indexBufferOffset:(NSUInteger)offset instanceCount:(NSUInteger)instances
{
    [self drawIndexedPrimitives:type indexCount:count indexType:format indexBuffer:buffer
             indexBufferOffset:offset instanceCount:instances baseVertex:0 baseInstance:0];
}
- (void)setTessellationFactorBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset
                     instanceStride:(NSUInteger)instanceStride
{
    [self checkActive];
    if (instanceStride || (offset&3) || (!buffer && offset) || (buffer &&
        (object_getClass(buffer)!=xMetalBuffer.class || buffer.device!=_device ||
         offset>buffer.length || buffer.length-offset<sizeof(MTLTriangleTessellationFactorsHalf))))
        [NSException raise:NSInvalidArgumentException format:@"Expected constant triangle factors"];
    _triangleFactors=(xMetalBuffer *)buffer;
    _triangleOffset=offset;
}
- (void)setTessellationFactorScale:(float)scale
{
    [self checkActive];
    if (!std::isfinite(scale) || scale<0.0f)
        [NSException raise:NSInvalidArgumentException format:@"Invalid tessellation factor scale"];
}
- (void)drawPatches:(NSUInteger)numberOfPatchControlPoints patchStart:(NSUInteger)patchStart
         patchCount:(NSUInteger)patchCount patchIndexBuffer:(id<MTLBuffer>)patchIndexBuffer
patchIndexBufferOffset:(NSUInteger)patchIndexBufferOffset instanceCount:(NSUInteger)instanceCount
       baseInstance:(NSUInteger)baseInstance
{
    [self checkActive];
    if (!patchCount || !instanceCount) return;
    if (numberOfPatchControlPoints!=3 || patchIndexBuffer || patchIndexBufferOffset ||
        instanceCount!=1 || baseInstance || !_triangleFactors || !_state.geometry) {
        [_owner recordEncodeError:kIOReturnUnsupported source:"triangle-patches"];
        return;
    }
    [self recordDraw:MTLPrimitiveTypeTriangle start:0 count:3 instances:patchCount base:patchStart
             indices:nil width:0 offset:0 vertex:0 meshGroups:0 grid:nil gridOffset:0 patch:YES];
}
- (void)drawPatches:(NSUInteger)numberOfPatchControlPoints patchIndexBuffer:(id<MTLBuffer>)patchIndexBuffer
patchIndexBufferOffset:(NSUInteger)patchIndexBufferOffset indirectBuffer:(id<MTLBuffer>)indirectBuffer
indirectBufferOffset:(NSUInteger)indirectBufferOffset
{
    (void)numberOfPatchControlPoints; (void)patchIndexBuffer; (void)patchIndexBufferOffset;
    (void)indirectBuffer; (void)indirectBufferOffset;
    [self checkActive];
    [NSException raise:NSInvalidArgumentException format:@"Tessellation is not supported"];
}
- (void)drawIndexedPatches:(NSUInteger)numberOfPatchControlPoints patchStart:(NSUInteger)patchStart
                patchCount:(NSUInteger)patchCount patchIndexBuffer:(id<MTLBuffer>)patchIndexBuffer
    patchIndexBufferOffset:(NSUInteger)patchIndexBufferOffset
   controlPointIndexBuffer:(id<MTLBuffer>)controlPointIndexBuffer
controlPointIndexBufferOffset:(NSUInteger)controlPointIndexBufferOffset instanceCount:(NSUInteger)instanceCount
              baseInstance:(NSUInteger)baseInstance
{
    (void)numberOfPatchControlPoints; (void)patchStart; (void)patchCount; (void)patchIndexBuffer;
    (void)patchIndexBufferOffset; (void)controlPointIndexBuffer; (void)controlPointIndexBufferOffset;
    (void)instanceCount; (void)baseInstance;
    [self checkActive];
    [NSException raise:NSInvalidArgumentException format:@"Tessellation is not supported"];
}
- (void)drawIndexedPatches:(NSUInteger)numberOfPatchControlPoints patchIndexBuffer:(id<MTLBuffer>)patchIndexBuffer
    patchIndexBufferOffset:(NSUInteger)patchIndexBufferOffset
   controlPointIndexBuffer:(id<MTLBuffer>)controlPointIndexBuffer
controlPointIndexBufferOffset:(NSUInteger)controlPointIndexBufferOffset
            indirectBuffer:(id<MTLBuffer>)indirectBuffer indirectBufferOffset:(NSUInteger)indirectBufferOffset
{
    (void)numberOfPatchControlPoints; (void)patchIndexBuffer; (void)patchIndexBufferOffset;
    (void)controlPointIndexBuffer; (void)controlPointIndexBufferOffset;
    (void)indirectBuffer; (void)indirectBufferOffset;
    [self checkActive];
    [NSException raise:NSInvalidArgumentException format:@"Tessellation is not supported"];
}

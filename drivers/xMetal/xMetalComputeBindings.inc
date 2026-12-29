// SPDX-License-Identifier: BSD-2-Clause-Patent
- (void)setStageInRegion:(MTLRegion)region
{
    [self checkActive];
    if (!stageRegion1D(region)) { [_owner recordEncoderError:kIOReturnBadArgument]; return; }
    _stageRegion=region;
    _stageIndirect=nil;
}
- (void)setStageInRegionWithIndirectBuffer:(xMetalBuffer *)buffer indirectBufferOffset:(NSUInteger)offset
{
    [self checkActive];
    if (!indirectArguments(_device,buffer,offset,sizeof(MTLStageInRegionIndirectArguments))) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    _stageIndirect=buffer;
    _stageIndirectOffset=offset;
}
- (void)sampleCountersInBuffer:(id<MTLCounterSampleBuffer>)samples atSampleIndex:(NSUInteger)i withBarrier:(BOOL)b
{
    [self checkActive];
    [_owner recordTimestamp:samples index:i barrier:b];
}
- (BOOL)acceptStride:(NSUInteger)stride
{
    [self checkActive];
    if (stride == MTLAttributeStrideStatic) return YES;
    [_owner recordWork:nil error:kIOReturnUnsupported];
    return NO;
}
- (void)setBuffer:(xMetalBuffer *)buffer offset:(NSUInteger)offset attributeStride:(NSUInteger)stride
          atIndex:(NSUInteger)index
{
    if ([self acceptStride:stride]) [self setBuffer:buffer offset:offset atIndex:index];
}
- (void)setBufferOffset:(NSUInteger)offset attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index
{
    if ([self acceptStride:stride]) [self setBufferOffset:offset atIndex:index];
}
- (void)setBytes:(const void *)bytes length:(NSUInteger)length attributeStride:(NSUInteger)stride
         atIndex:(NSUInteger)index
{
    if ([self acceptStride:stride]) [self setBytes:bytes length:length atIndex:index];
}
- (void)setBuffers:(const id<MTLBuffer> __unsafe_unretained *)buffers offsets:(const NSUInteger *)offsets
    attributeStrides:(const NSUInteger *)strides withRange:(NSRange)range
{
    if (![self validRange:range capacity:maxBufferSlots data:strides]) return;
    for (NSUInteger i=0; i<range.length; ++i) if (![self acceptStride:strides[i]]) return;
    [self setBuffers:buffers offsets:offsets withRange:range];
}
- (void)setSamplerStates:(const id<MTLSamplerState> __unsafe_unretained *)samplers withRange:(NSRange)range
{
    if (![self validRange:range capacity:16 data:samplers]) return;
    for (NSUInteger i=0; i<range.length; ++i)
        [self setSamplerState:(xMetalSamplerState *)samplers[i] atIndex:range.location+i];
}
- (void)setSamplerState:(xMetalSamplerState *)sampler lodMinClamp:(float)minimum lodMaxClamp:(float)maximum
                atIndex:(NSUInteger)index
{
    [self checkActive];
    if (sampler && !sm8850gpu::draw::detail::validLod(minimum,maximum)) {
        [_owner recordWork:nil error:kIOReturnBadArgument];
        return;
    }
    [self setSamplerState:sampler atIndex:index];
}
- (void)setSamplerStates:(const id<MTLSamplerState> __unsafe_unretained *)samplers
    lodMinClamps:(const float *)minimum lodMaxClamps:(const float *)maximum withRange:(NSRange)range
{
    if (![self validRange:range capacity:16 data:minimum && maximum ? samplers : nullptr]) return;
    for (NSUInteger i=0; i<range.length; ++i)
        [self setSamplerState:(xMetalSamplerState *)samplers[i] lodMinClamp:minimum[i]
                  lodMaxClamp:maximum[i] atIndex:range.location+i];
}
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage
{
    [self checkActive];
    const auto cls = object_getClass(resource);
    if ((cls != xMetalTexture.class && cls != xMetalBuffer.class && !xMetalTableResource(resource)) ||
        !usage || (usage & ~NSUInteger(7)) || (id)resource.device != _device ||
        (cls == xMetalTexture.class &&
         (resource.storageMode == MTLStorageModeMemoryless || ![(xMetalTexture *)resource backing]))) {
        [_owner recordWork:nil error:kIOReturnBadArgument];
        return;
    }
    [_owner trackEncoderResource:resource];
    if (cls == xMetalBuffer.class) {
        if (usage & MTLResourceUsageRead) {
            if (!_readBuffers) _readBuffers = [NSMutableSet set];
            [_readBuffers addObject:(xMetalBuffer *)resource];
        }
        if (usage & MTLResourceUsageWrite) {
            if (!_writeBuffers) _writeBuffers = [NSMutableSet set];
            [_writeBuffers addObject:(xMetalBuffer *)resource];
        }
    } else if (cls == xMetalTexture.class) {
        auto *texture = (xMetalTexture *)resource;
        if (usage & (MTLResourceUsageRead | NSUInteger(4))) {
            if (!_readTextures) _readTextures = [NSMutableSet set];
            [_readTextures addObject:texture];
        }
        if (usage & MTLResourceUsageWrite) {
            if (!_writeTextures) _writeTextures = [NSMutableSet set];
            [_writeTextures addObject:texture];
        }
    }
}
- (void)useResources:(const id<MTLResource> __unsafe_unretained *)resources count:(NSUInteger)count
               usage:(MTLResourceUsage)usage
{
    if (![self validRange:NSMakeRange(0,count) capacity:NSUIntegerMax/sizeof(id) data:resources]) return;
    for (NSUInteger i=0; i<count; ++i) [self useResource:resources[i] usage:usage];
}
- (void)useHeap:(id<MTLHeap>)heap
{
    [self checkActive];
    if (object_getClass(heap) != xMetalHeap.class || (id)heap.device != _device) {
        [_owner recordWork:nil error:kIOReturnBadArgument];
        return;
    }
    [_owner trackEncoderResource:heap];
    // useHeap grants read access. Writable textures need an explicit
    // useResource declaration, even if a particular dispatch only reads.
    for (id item in xMetalHeapArguments((xMetalHeap *)heap)) {
        if (object_getClass(item) == xMetalTexture.class &&
            ([(xMetalTexture *)item usage] & MTLTextureUsageShaderWrite)) continue;
        [self useResource:item usage:MTLResourceUsageRead];
    }
}
- (void)useHeaps:(const id<MTLHeap> __unsafe_unretained *)heaps count:(NSUInteger)count
{
    if (![self validRange:NSMakeRange(0,count) capacity:NSUIntegerMax/sizeof(id) data:heaps]) return;
    for (NSUInteger i=0; i<count; ++i) [self useHeap:heaps[i]];
}
// Serial dispatch dependencies are resolved by Session::Batch, including
// when callers omit a memory barrier or name only a subset of resources.
- (void)memoryBarrierWithScope:(MTLBarrierScope)scope
{
    [self checkActive];
    if (!scope || (scope & ~(MTLBarrierScopeBuffers | MTLBarrierScopeTextures)))
        [_owner recordWork:nil error:kIOReturnBadArgument];
}
- (void)memoryBarrierWithResources:(const id<MTLResource> __unsafe_unretained *)resources count:(NSUInteger)count
{
    if (![self validRange:NSMakeRange(0,count) capacity:NSUIntegerMax/sizeof(id) data:resources]) return;
    for (NSUInteger i=0; i<count; ++i) {
        id<MTLResource> resource = resources[i];
        const auto cls = object_getClass(resource);
        if ((cls != xMetalTexture.class && cls != xMetalBuffer.class && !xMetalTableResource(resource)) ||
            (id)resource.device != _device ||
            (cls == xMetalTexture.class &&
             (resource.storageMode == MTLStorageModeMemoryless || ![(xMetalTexture *)resource backing]))) {
            [_owner recordWork:nil error:kIOReturnBadArgument];
            return;
        }
        [_owner trackEncoderResource:resource];
    }
}

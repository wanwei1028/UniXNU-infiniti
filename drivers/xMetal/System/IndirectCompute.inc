// SPDX-License-Identifier: BSD-2-Clause-Patent
- (instancetype)initIndirect:(xMetalComputeCommandEncoder *)source owner:(xMetalIndirectWork *)owner inherit:(BOOL)inherit
{
    if ((self=[super init])) {
        _owner=(id)owner;
        _device=source.device;
        _state=source->_state;
        _dynamicBytes=source->_dynamicBytes;
        _readBuffers=[source->_readBuffers mutableCopy];
        _writeBuffers=[source->_writeBuffers mutableCopy];
        _readTextures=[source->_readTextures mutableCopy];
        _writeTextures=[source->_writeTextures mutableCopy];
        for (unsigned i=0;i<maxBufferSlots;++i) _threadgroupMemory[i]=source->_threadgroupMemory[i];
        if (inherit) for (unsigned i=0;i<maxBufferSlots;++i) {
            _buffers[i]=source->_buffers[i];
            _tables[i]=source->_tables[i];
            _offsets[i]=source->_offsets[i];
            _inline[i]=source->_inline[i];
        }
        for (unsigned i=0;i<maxTextureSlots;++i) _textures[i]=source->_textures[i];
        for (unsigned i=0;i<16;++i) _samplers[i]=source->_samplers[i];
        _imageblock=source->_imageblock;
        _stageRegion=source->_stageRegion;
        _stageIndirect=source->_stageIndirect;
        _stageIndirectOffset=source->_stageIndirectOffset;
    }
    return self;
}
- (BOOL)resolveStageInput:(Session::Batch &)batch
{
    if (!_stageIndirect || !_state.usesStageInput) return YES;
    MTLStageInRegionIndirectArguments a{};
    if (!batch.readIndirect(_stageIndirect.backing,_stageIndirectOffset,a)) return NO;
    auto p=a.stageInOrigin, s=a.stageInSize;
    auto region=MTLRegionMake3D(p[0],p[1],p[2],s[0],s[1],s[2]);
    if (!stageRegion1D(region)) return NO;
    [self setStageInRegion:region];
    return YES;
}
- (void)executeIndirect:(xMetalIndirectCommandBuffer *)icb range:(NSRange)range
                 buffer:(xMetalBuffer *)buffer offset:(NSUInteger)offset
{
    [self checkActive];
    NSSet *resident=indirectResidency4(self);
    if (object_getClass(icb)!=xMetalIndirectCommandBuffer.class || icb.device!=(id)_device ||
        (resident && ![resident containsObject:icb]) ||
        (buffer ? !indirectArguments4(resident,_device,buffer,offset,sizeof(MTLIndirectCommandBufferExecutionRange)) :
                  ![icb validRange:range])) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    auto saved=[[xMetalComputeCommandEncoder alloc] initIndirect:self owner:nil inherit:icb.descriptor.inheritBuffers];
    [_owner recordWork:[xMetalIndirectWork replay:^IOReturn(xMetalIndirectWork *sink,Session::Batch &batch) {
        auto r=range;
        if (buffer) {
            MTLIndirectCommandBufferExecutionRange args{};
            if (auto status=readIndirect4(batch,resident,buffer,offset,args,true)) return status;
            r=NSMakeRange(args.location,args.length);
        }
        auto *context=&batch;
        return [icb visit:r compute:YES encode:^(const IndirectCommand &c) {
            if (!validIndirectCommand4(resident,c,saved->_state)) {
                [sink recordEncoderError:kIOReturnBadArgument];
                return;
            }
            auto e=[[xMetalComputeCommandEncoder alloc] initIndirect:saved owner:sink inherit:YES];
            if (c.pipeline) [e setComputePipelineState:c.pipeline];
            if (c.imageblock.width) [e setImageblockWidth:c.imageblock.width height:c.imageblock.height];
            for (unsigned i=0;i<maxBufferSlots;++i) {
                if (c.threadgroupMemory[i]) [e setThreadgroupMemoryLength:c.threadgroupMemory[i] atIndex:i];
                const auto &b=c.first[i];
                if (b.buffer) [e setBuffer:b.buffer offset:b.offset attributeStride:b.stride atIndex:i];
            }
            if (c.grid.width && c.grid.height && c.grid.depth) {
                if (e->_state.usesStageInput && !e->_state.supportIndirectCommandBuffers) {
                    [sink recordEncoderError:kIOReturnUnsupported];
                    return;
                }
                if (c.stageRegion().size.width) [e setStageInRegion:c.stageRegion()];
                if (![e resolveStageInput:*context]) { [sink recordEncoderError:kIOReturnBadArgument]; return; }
                if (c.type==MTLIndirectCommandTypeConcurrentDispatchThreads)
                    [e dispatchThreads:c.grid threadsPerThreadgroup:c.threads];
                else [e dispatchThreadgroups:c.grid threadsPerThreadgroup:c.threads];
            }
            if (c.barrier) [sink boundary];
        }];
    } maySplit:resident!=nil] error:kIOReturnSuccess];
}
- (void)executeCommandsInBuffer:(xMetalIndirectCommandBuffer *)icb withRange:(NSRange)range
{
    [self executeIndirect:icb range:range buffer:nil offset:0];
}
- (void)executeCommandsInBuffer:(xMetalIndirectCommandBuffer *)icb indirectBuffer:(xMetalBuffer *)buffer
           indirectBufferOffset:(NSUInteger)offset
{
    [self executeIndirect:icb range:NSMakeRange(NSUIntegerMax,0) buffer:buffer offset:offset];
}
- (void)dispatchThreadgroupsWithIndirectBuffer:(xMetalBuffer *)buffer indirectBufferOffset:(NSUInteger)offset
                         threadsPerThreadgroup:(MTLSize)threads
{
    [self checkActive];
    NSSet *resident=indirectResidency4(self);
    if (!indirectArguments4(resident,_device,buffer,offset,sizeof(MTLDispatchThreadgroupsIndirectArguments))) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    auto saved=[[xMetalComputeCommandEncoder alloc] initIndirect:self owner:nil inherit:YES];
    [_owner recordWork:[xMetalIndirectWork replay:^IOReturn(xMetalIndirectWork *sink,Session::Batch &batch) {
        MTLDispatchThreadgroupsIndirectArguments args{};
        if (auto status=readIndirect4(batch,resident,buffer,offset,args,true)) return status;
        const auto g=args.threadgroupsPerGrid;
        if (g[0] && g[1] && g[2]) {
            auto e=[[xMetalComputeCommandEncoder alloc] initIndirect:saved owner:sink inherit:YES];
            if (![e resolveStageInput:batch]) return kIOReturnBadArgument;
            [e dispatchThreadgroups:MTLSizeMake(g[0],g[1],g[2]) threadsPerThreadgroup:threads];
        }
        return kIOReturnSuccess;
    } maySplit:resident!=nil] error:kIOReturnSuccess];
}
- (void)dispatchIndirectThreads:(xMetalBuffer *)buffer offset:(NSUInteger)offset
{
    [self checkActive];
    NSSet *resident=indirectResidency4(self);
    if (!indirectArguments4(resident,_device,buffer,offset,sizeof(MTLDispatchThreadsIndirectArguments))) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    auto saved=[[xMetalComputeCommandEncoder alloc] initIndirect:self owner:nil inherit:YES];
    [_owner recordWork:[xMetalIndirectWork replay:^IOReturn(xMetalIndirectWork *sink,Session::Batch &batch) {
        MTLDispatchThreadsIndirectArguments args{};
        if (auto status=readIndirect4(batch,resident,buffer,offset,args,true)) return status;
        const auto g=args.threadsPerGrid, t=args.threadsPerThreadgroup;
        if (!g[0] || !g[1] || !g[2]) return kIOReturnSuccess;
        if (!t[0] || !t[1] || !t[2]) return kIOReturnBadArgument;
        auto e=[[xMetalComputeCommandEncoder alloc] initIndirect:saved owner:sink inherit:YES];
        if (![e resolveStageInput:batch]) return kIOReturnBadArgument;
        [e dispatchThreads:MTLSizeMake(g[0],g[1],g[2]) threadsPerThreadgroup:MTLSizeMake(t[0],t[1],t[2])];
        return kIOReturnSuccess;
    } maySplit:resident!=nil] error:kIOReturnSuccess];
}

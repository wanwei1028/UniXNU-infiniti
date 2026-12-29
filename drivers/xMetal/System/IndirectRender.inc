// SPDX-License-Identifier: BSD-2-Clause-Patent
- (instancetype)initIndirect:(xMetalRenderCommandEncoder *)source owner:(xMetalIndirectWork *)owner inherit:(BOOL)inherit
{
    if ((self=[super init])) {
        _owner=(id)owner;
        _device=source.device;
        _state=source->_state;
        _scope=source->_scope;
        _targets=source->_targets;
        _formats=source->_formats;
        _pass=source->_pass;
        _depthStencil=source->_depthStencil;
        _minBound=source->_minBound;
        _maxBound=source->_maxBound;
        _colorMap=source->_colorMap;
        _frontReference=source->_frontReference;
        _backReference=source->_backReference;
        _scissor=source->_scissor;
        _raster=source->_raster;
        _blendColor=source->_blendColor;
        _clamps=source->_clamps;
        for (unsigned i=0;i<2;++i) _stageResidents[i]=[source->_stageResidents[i] mutableCopy];
        if (source->_vertexSamples) _vertexSamples=std::make_unique<StageSamples>(*source->_vertexSamples);
        for (unsigned i=0;i<32;++i) _fragmentTextures[i]=source->_fragmentTextures[i];
        for (unsigned i=0;i<16;++i) _samplers[i]=source->_samplers[i];
        if (inherit) {
            _vs=source->_vs;
            _fs=source->_fs;
            if (source->_object) _object=std::make_unique<ObjectBindings>(*source->_object);
            if (source->_mesh) _mesh=std::make_unique<MeshBindings>(*source->_mesh);
            _strides=source->_strides;
            for (unsigned i=0;i<31;++i) _levels[i]=source->_levels[i];
        } else {
            if (source->_object) {
                _object=std::make_unique<ObjectBindings>();
                static_cast<StageSamples &>(*_object)=*source->_object;
            }
            if (source->_mesh) {
                _mesh=std::make_unique<MeshBindings>();
                static_cast<StageSamples &>(*_mesh)=*source->_mesh;
            }
        }
    }
    return self;
}
- (xMetalRenderCommandEncoder *)snapshotIndirectWithBuffers:(BOOL)inherit
{
    // Switch to the load/store continuation before capturing the draw. A
    // preceding all-indirect pass may still turn out to be empty at replay.
    if (_visibility || _childWork || (_barrierPending &&
        (!indirectResidency4(self) || _indirectOnly || ![self resumeAfterBarrier]))) {
        [_owner recordEncoderError:kIOReturnUnsupported];
        return nil;
    }
    return [[xMetalRenderCommandEncoder alloc] initIndirect:self owner:nil inherit:inherit];
}
- (void)appendIndirect:(xMetalIndirectWork *)work
{
    if (!_hasDraw) _indirectOnly=[NSMutableArray array];
    [_indirectOnly addObject:work];
    _hasDraw=true;
    [self appendDraw:work];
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
    auto saved=[self snapshotIndirectWithBuffers:icb.descriptor.inheritBuffers];
    if (!saved) return;
    const bool canSplit=resident && !_hasDraw;
    [self appendIndirect:[xMetalIndirectWork replay:^IOReturn(xMetalIndirectWork *sink,Session::Batch &batch) {
        auto r=range;
        if (buffer) {
            MTLIndirectCommandBufferExecutionRange args{};
            if (auto status=readIndirect4(batch,resident,buffer,offset,args,canSplit)) return status;
            r=NSMakeRange(args.location,args.length);
        }
        return [icb visit:r compute:NO encode:^(const IndirectCommand &c) {
            if (!validIndirectCommand4(resident,c,saved->_state)) {
                [sink recordEncoderError:kIOReturnBadArgument];
                return;
            }
            auto e=[[xMetalRenderCommandEncoder alloc] initIndirect:saved owner:sink inherit:YES];
            if (c.pipeline) [e setRenderPipelineState:c.pipeline];
            auto d=icb.descriptor;
            if (e->_state.inheritsColorMap && !d.supportColorAttachmentMapping) {
                [sink recordEncoderError:kIOReturnBadArgument];
                return;
            }
            if (!d.inheritDepthStencilState) [e setDepthStencilState:c.depthStencil];
            if (!d.inheritDepthBias) [e setDepthBias:c.bias slopeScale:c.slope clamp:c.clamp];
            if (!d.inheritDepthClipMode) [e setDepthClipMode:c.clip];
            if (!d.inheritCullMode) [e setCullMode:c.cull];
            if (!d.inheritFrontFacingWinding) [e setFrontFacingWinding:c.winding];
            if (!d.inheritTriangleFillMode) [e setTriangleFillMode:c.fill];
            id<MTLRenderCommandEncoder> render=(id)e;
            for (unsigned i=0;i<31;++i) {
                const auto &v=c.first[i],&f=c.fragment[i];
                if (v.buffer) [e setVertexBuffer:v.buffer offset:v.offset attributeStride:v.stride atIndex:i];
                if (f.buffer) [e setFragmentBuffer:f.buffer offset:f.offset atIndex:i];
                if (c.mesh) {
                    const auto &a=c.mesh->object[i], &b=c.mesh->mesh[i];
                    if (a.buffer) [render setObjectBuffer:(id)a.buffer offset:a.offset atIndex:i];
                    if (b.buffer) [render setMeshBuffer:(id)b.buffer offset:b.offset atIndex:i];
                    if (c.mesh->memory[i]) [render setObjectThreadgroupMemoryLength:c.mesh->memory[i] atIndex:i];
                }
            }
            if (c.type==MTLIndirectCommandTypeDrawMeshThreadgroups)
                [render drawMeshThreadgroups:c.grid threadsPerObjectThreadgroup:c.threads threadsPerMeshThreadgroup:c.meshThreads];
            else if (c.type==MTLIndirectCommandTypeDrawMeshThreads)
                [render drawMeshThreads:c.grid threadsPerObjectThreadgroup:c.threads threadsPerMeshThreadgroup:c.meshThreads];
            else if (c.type==MTLIndirectCommandTypeDraw)
                [e drawPrimitives:c.primitive vertexStart:c.start vertexCount:c.count instanceCount:c.instances baseInstance:c.base];
            else [e drawIndexedPrimitives:c.primitive indexCount:c.count indexType:c.indexType indexBuffer:c.indices
                        indexBufferOffset:c.start instanceCount:c.instances baseVertex:c.vertex baseInstance:c.base];
            if (c.barrier) [sink boundary];
        }];
    } maySplit:canSplit]];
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
- (void)drawIndirectMesh4:(xMetalBuffer *)buffer offset:(NSUInteger)offset object:(MTLSize)o mesh:(MTLSize)m
{
    [self checkActive];
    auto resident=indirectResidency4(self);
    if (!resident || !_state.meshExport ||
        !indirectArguments4(resident,_device,buffer,offset,sizeof(MTLDispatchThreadgroupsIndirectArguments))) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    auto saved=[self snapshotIndirectWithBuffers:YES];
    if (!saved) return;
    const bool canSplit=!_hasDraw;
    [self appendIndirect:[xMetalIndirectWork replay:^IOReturn(xMetalIndirectWork *sink,Session::Batch &batch) {
        MTLDispatchThreadgroupsIndirectArguments args{};
        if (auto status=readIndirect4(batch,resident,buffer,offset,args,canSplit)) return status;
        auto e=[[xMetalRenderCommandEncoder alloc] initIndirect:saved owner:sink inherit:YES];
        const auto *g=args.threadgroupsPerGrid;
        // The regular mesh path validates group sizes before treating a zero
        // grid as an empty draw. finishPass still emits any required clear.
        [(id<MTLRenderCommandEncoder>)e drawMeshThreadgroups:MTLSizeMake(g[0],g[1],g[2])
                               threadsPerObjectThreadgroup:o threadsPerMeshThreadgroup:m];
        return kIOReturnSuccess;
    } maySplit:canSplit]];
}
- (void)drawPrimitives:(MTLPrimitiveType)type indirectBuffer:(xMetalBuffer *)buffer
   indirectBufferOffset:(NSUInteger)offset
{
    [self checkActive];
    NSSet *resident=indirectResidency4(self);
    if (!indirectArguments4(resident,_device,buffer,offset,sizeof(MTLDrawPrimitivesIndirectArguments))) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    auto saved=[self snapshotIndirectWithBuffers:YES];
    if (!saved) return;
    const bool canSplit=resident && !_hasDraw;
    [self appendIndirect:[xMetalIndirectWork replay:^IOReturn(xMetalIndirectWork *sink,Session::Batch &batch) {
        MTLDrawPrimitivesIndirectArguments a{};
        if (auto status=readIndirect4(batch,resident,buffer,offset,a,canSplit)) return status;
        auto e=[[xMetalRenderCommandEncoder alloc] initIndirect:saved owner:sink inherit:YES];
        [e drawPrimitives:type vertexStart:a.vertexStart vertexCount:a.vertexCount
            instanceCount:a.instanceCount baseInstance:a.baseInstance];
        return kIOReturnSuccess;
    } maySplit:canSplit]];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexType:(MTLIndexType)format indexBuffer:(xMetalBuffer *)indices
            indexBufferOffset:(NSUInteger)start indirectBuffer:(xMetalBuffer *)buffer indirectBufferOffset:(NSUInteger)offset
{
    [self drawIndirect:type indexType:format buffer:indices start:start length:indices.length-MIN(start,indices.length)
             arguments:buffer offset:offset];
}
- (void)drawIndirect:(MTLPrimitiveType)type indexType:(MTLIndexType)format buffer:(xMetalBuffer *)indices
               start:(NSUInteger)start length:(NSUInteger)bytes arguments:(xMetalBuffer *)buffer offset:(NSUInteger)offset
{
    [self checkActive];
    const unsigned width=format==MTLIndexTypeUInt16 ? 2 : format==MTLIndexTypeUInt32 ? 4 : 0;
    NSSet *resident=indirectResidency4(self);
    if (!width || start%width || object_getClass(indices)!=xMetalBuffer.class || indices.device!=_device ||
        start>indices.length || bytes>indices.length-start ||
        !indirectArguments4(resident,_device,buffer,offset,sizeof(MTLDrawIndexedPrimitivesIndirectArguments))) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    auto saved=[self snapshotIndirectWithBuffers:YES];
    if (!saved) return;
    const bool canSplit=resident && !_hasDraw;
    [self appendIndirect:[xMetalIndirectWork replay:^IOReturn(xMetalIndirectWork *sink,Session::Batch &batch) {
        MTLDrawIndexedPrimitivesIndirectArguments a{};
        if (auto status=readIndirect4(batch,resident,buffer,offset,a,canSplit)) return status;
        const auto delta=NSUInteger(a.indexStart)*width;
        if (delta>bytes || a.indexCount>(bytes-delta)/width) return kIOReturnBadArgument;
        auto e=[[xMetalRenderCommandEncoder alloc] initIndirect:saved owner:sink inherit:YES];
        [e drawIndexedPrimitives:type indexCount:a.indexCount indexType:format indexBuffer:indices
               indexBufferOffset:start+delta instanceCount:a.instanceCount baseVertex:a.baseVertex baseInstance:a.baseInstance];
        return kIOReturnSuccess;
    } maySplit:canSplit]];
}

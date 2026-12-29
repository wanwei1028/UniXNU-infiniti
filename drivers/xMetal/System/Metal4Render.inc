// SPDX-License-Identifier: BSD-2-Clause-Patent
@interface xMetalCommandBuffer (Metal4Replay)
- (xMetalRenderCommandEncoder *)replayRenderPass:(MTLRenderPassDescriptor *)pass;
@end
@interface xMetalRenderCommandEncoder (Metal4Replay)
- (void)resumeMetal4Render;
@end
namespace {
MTLRenderPassDescriptor *metal4Pass(MTL4RenderPassDescriptor *input)
{
    if (![input isKindOfClass:MTL4RenderPassDescriptor.class]) return nil;
    MTL4RenderPassDescriptor *d=[input copy];
    if (d.rasterizationRateMap || (d.visibilityResultBuffer && (d.tileWidth || d.tileHeight)) ||
        [d getSamplePositions:nullptr count:0]) return nil;
    auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
    for (NSUInteger i=0;i<8;++i) pass.colorAttachments[i]=d.colorAttachments[i];
    pass.depthAttachment=d.depthAttachment;
    pass.stencilAttachment=d.stencilAttachment;
    pass.renderTargetWidth=d.renderTargetWidth;
    pass.renderTargetHeight=d.renderTargetHeight;
    pass.renderTargetArrayLength=d.renderTargetArrayLength;
    pass.imageblockSampleLength=d.imageblockSampleLength;
    pass.threadgroupMemoryLength=d.threadgroupMemoryLength;
    pass.tileWidth=d.tileWidth;
    pass.tileHeight=d.tileHeight;
    pass.defaultRasterSampleCount=d.defaultRasterSampleCount;
    pass.visibilityResultBuffer=d.visibilityResultBuffer;
    pass.visibilityResultType=d.visibilityResultType;
    pass.supportColorAttachmentMapping=d.supportColorAttachmentMapping;
    return pass;
}

struct Metal4Draw {
    xMetalRenderCommandEncoder *encoder;
    NSSet *resident;
    xMetalCommandBuffer *cmd;
    Metal4Bindings previous[5]{};
};
using Metal4RasterOp=void (^)(Metal4Draw &);
}

@interface xMetal4RenderCommandEncoder : NSObject <MTL4RenderCommandEncoder>
@property (nonatomic,readonly) xMetalDevice *device;
@property (atomic,copy) NSString *label;
@end

@implementation xMetal4RenderCommandEncoder {
    uint64_t _traceID;
    xMetal4CommandBuffer *_buffer;
    MTLRenderPassDescriptor *_pass;
    xMetal4ArgumentTable *_vertex,*_fragment,*_object,*_mesh,*_tile;
    NSMutableArray *_operations;
    NSUInteger _groups;
    MTL4RenderEncoderOptions _options;
    BOOL _outBarrier,_tiles;
}
- (instancetype)initWithBuffer:(xMetal4CommandBuffer *)buffer pass:(MTLRenderPassDescriptor *)pass
                       options:(MTL4RenderEncoderOptions)options
{
    if ((self=[super init])) {
        _traceID=xMetalNextTraceObjectID();
        _buffer=buffer;
        _device=buffer.device;
        _pass=pass;
        _options=options;
        _tiles=!options && pass.tileWidth && pass.tileHeight && !pass.supportColorAttachmentMapping &&
               pass.colorAttachments[0].loadAction==MTLLoadActionLoad &&
               pass.colorAttachments[0].storeAction==MTLStoreActionStore;
        _operations=[NSMutableArray array];
    }
    return self;
}
- (id<MTL4CommandBuffer>)commandBuffer { return (id)_buffer; }
- (uint64_t)globalTraceObjectID { return _traceID; }
- (NSUInteger)getType { return 0; }
- (uint64_t)getDriverUniqueID { return _traceID; }
- (NSUInteger)tileWidth
{
    if (_pass.tileWidth) return _pass.tileWidth;
    xMetalTexture *input=(id)_pass.colorAttachments[0].texture;
    if (![xMetalTileCommandEncoder acceptsColorTexture:input device:_device] ||
        _pass.colorAttachments[0].resolveTexture || _pass.depthAttachment.texture || _pass.stencilAttachment.texture ||
        (_pass.renderTargetWidth && _pass.renderTargetWidth!=input.width) ||
        (_pass.renderTargetHeight && _pass.renderTargetHeight!=input.height)) return 0;
    for (NSUInteger i=1;i<8;++i) if (_pass.colorAttachments[i].texture) return 0;
    return xMetalTileCommandEncoder.tileSide;
}
- (NSUInteger)tileHeight { return _pass.tileHeight ?: self.tileWidth; }
- (void)recordAny:(Metal4RasterOp)op
{
    require4(_buffer!=nil,@"Metal 4 render encoder has ended");
    [_operations addObject:[op copy]];
}
- (void)record:(Metal4RasterOp)op
{
    _tiles=NO;
    [self recordAny:op];
}
- (void)writeTimestampWithGranularity:(MTL4TimestampGranularity)g afterStage:(MTLRenderStages)stage
                             intoHeap:(id<MTL4CounterHeap>)heap atIndex:(NSUInteger)i
{
    constexpr auto stages=MTLRenderStageVertex|MTLRenderStageFragment|MTLRenderStageMesh|MTLRenderStageObject|MTLRenderStageTile;
    require4(stage && !(stage & ~stages) &&
             (g==MTL4TimestampGranularityPrecise || g==MTL4TimestampGranularityRelaxed) &&
             object_getClass(heap)==xMetal4CounterHeap.class && [(xMetal4CounterHeap *)heap storage].device==_device &&
             i<heap.count,@"Invalid render timestamp");
    [self recordAny:^(Metal4Draw &d){
        [(id<MTLRenderCommandEncoder>)d.encoder sampleCountersInBuffer:(id)heap atSampleIndex:i withBarrier:YES];
    }];
}
- (void)insertDebugSignpost:(NSString *)name
{
    require4(name!=nil,@"Missing debug signpost");
    NSString *text=[name copy];
    [self recordAny:^(Metal4Draw &d){ [(id<MTLRenderCommandEncoder>)d.encoder insertDebugSignpost:text]; }];
}
- (void)pushDebugGroup:(NSString *)name
{
    require4(name!=nil,@"Missing debug group name");
    NSString *text=[name copy];
    [self recordAny:^(Metal4Draw &d){ [(id<MTLRenderCommandEncoder>)d.encoder pushDebugGroup:text]; }];
    ++_groups;
}
- (void)popDebugGroup
{
    require4(_groups,@"Missing debug group");
    [self recordAny:^(Metal4Draw &d){ [(id<MTLRenderCommandEncoder>)d.encoder popDebugGroup]; }];
    --_groups;
}
- (void)updateFence:(id<MTLFence>)fence afterEncoderStages:(MTLStages)stages
{
    validateFence4(fence,_device,stages,renderStages4);
    [self recordAny:^(Metal4Draw &d){ [d.encoder updateFence:(id)fence afterStages:MTLRenderStages(stages)]; }];
}
- (void)waitForFence:(id<MTLFence>)fence beforeEncoderStages:(MTLStages)stages
{
    validateFence4(fence,_device,stages,renderStages4);
    [self recordAny:^(Metal4Draw &d){ [d.encoder waitForFence:(id)fence beforeStages:MTLRenderStages(stages)]; }];
}
- (void)barrierAfterEncoderStages:(MTLStages)after beforeEncoderStages:(MTLStages)before
                visibilityOptions:(MTL4VisibilityOptions)options
{
    validateBarrier4(after,before,options,renderStages4);
    require4(!(options&MTL4VisibilityOptionResourceAlias),@"Unsupported intra-pass alias barrier");
    [self record:^(Metal4Draw &d){
        [(id<MTLRenderCommandEncoder>)d.encoder memoryBarrierWithScope:MTLBarrierScopeTextures|MTLBarrierScopeBuffers
                                                           afterStages:MTLRenderStages(after) beforeStages:MTLRenderStages(before)];
    }];
}
- (void)barrierAfterQueueStages:(MTLStages)after beforeStages:(MTLStages)before
              visibilityOptions:(MTL4VisibilityOptions)options
{
    validateBarrier4(after,before,options);
    [self recordAny:^(Metal4Draw &d){
        [(id<MTLRenderCommandEncoder>)d.encoder barrierAfterQueueStages:after beforeStages:before];
    }];
}
- (void)barrierAfterStages:(MTLStages)after beforeQueueStages:(MTLStages)before
         visibilityOptions:(MTL4VisibilityOptions)options
{
    require4(_buffer!=nil,@"Metal 4 render encoder has ended");
    validateBarrier4(after,before,options);
    _outBarrier=YES;
}
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)state
{
    const bool raster=object_getClass(state)==xMetalRenderPipelineState.class;
    require4((raster || object_getClass(state)==xMetalTilePipelineState.class) && state.device==(id)_device,
             @"Foreign Metal 4 render pipeline");
    if (raster) _tiles=NO;
    [self recordAny:^(Metal4Draw &d){ [(id<MTLRenderCommandEncoder>)d.encoder setRenderPipelineState:state]; }];
}
- (void)setArgumentTable:(id<MTL4ArgumentTable>)table atStages:(MTLRenderStages)stages
{
    const MTLRenderStages allowed=MTLRenderStageTile|MTLRenderStageVertex|MTLRenderStageFragment|
                                  MTLRenderStageObject|MTLRenderStageMesh;
    require4(_buffer && stages && !(stages&~allowed) &&
             (!table || (object_getClass(table)==xMetal4ArgumentTable.class && table.device==(id)_device)),
             @"Invalid Metal 4 render argument table");
    if (stages&MTLRenderStageVertex) _vertex=(xMetal4ArgumentTable *)table;
    if (stages&MTLRenderStageFragment) _fragment=(xMetal4ArgumentTable *)table;
    if (stages&MTLRenderStageObject) _object=(xMetal4ArgumentTable *)table;
    if (stages&MTLRenderStageMesh) _mesh=(xMetal4ArgumentTable *)table;
    if (stages&MTLRenderStageTile) _tile=(xMetal4ArgumentTable *)table;
}
- (void)setObjectThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)index
{
    [self record:^(Metal4Draw &d){
        [(id<MTLRenderCommandEncoder>)d.encoder setObjectThreadgroupMemoryLength:length atIndex:index];
    }];
}
- (void)setThreadgroupMemoryLength:(NSUInteger)length offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    [self recordAny:^(Metal4Draw &d){
        [(id<MTLRenderCommandEncoder>)d.encoder setThreadgroupMemoryLength:length offset:offset atIndex:index];
    }];
}
- (void)dispatchThreadsPerTile:(MTLSize)threads
{
    auto args=_tile ? [_tile snapshot] : Metal4Bindings{};
    [self recordAny:^(Metal4Draw &d){
        auto encoder=(xMetalTileCommandEncoder *)(id)d.encoder;
        if (args.apply(nil,d.cmd,d.resident,d.encoder,MTLRenderStageTile,d.previous+4)) {
            [encoder dispatchThreadsPerTile:threads];
            d.previous[4]=args;
        }
        else [d.cmd recordEncoderError:kIOReturnBadArgument];
    }];
}
- (void)setViewport:(MTLViewport)v { [self record:^(Metal4Draw &d){ [d.encoder setViewport:v]; }]; }
- (void)setVertexAmplificationCount:(NSUInteger)n viewMappings:(const MTLVertexAmplificationViewMapping *)views
{
    require4(n==1,@"Expected one amplified view");
    const auto view=views ? views[0] : MTLVertexAmplificationViewMapping{};
    [self record:^(Metal4Draw &d){
        [(id<MTLRenderCommandEncoder>)d.encoder setVertexAmplificationCount:n viewMappings:&view];
    }];
}
- (void)setVisibilityResultMode:(MTLVisibilityResultMode)mode offset:(NSUInteger)offset
{
    [self record:^(Metal4Draw &d){
        [(id<MTLRenderCommandEncoder>)d.encoder setVisibilityResultMode:mode offset:offset];
    }];
}
- (void)setViewports:(const MTLViewport *)v count:(NSUInteger)n
{
    require4(v && n==1,@"Expected one viewport");
    [self setViewport:v[0]];
}
- (void)setScissorRect:(MTLScissorRect)r { [self record:^(Metal4Draw &d){ [d.encoder setScissorRect:r]; }]; }
- (void)setScissorRects:(const MTLScissorRect *)r count:(NSUInteger)n
{
    require4(r && n==1,@"Expected one scissor");
    [self setScissorRect:r[0]];
}
- (void)setCullMode:(MTLCullMode)v { [self record:^(Metal4Draw &d){ [d.encoder setCullMode:v]; }]; }
- (void)setFrontFacingWinding:(MTLWinding)v
{
    [self record:^(Metal4Draw &d){ [d.encoder setFrontFacingWinding:v]; }];
}
- (void)setDepthClipMode:(MTLDepthClipMode)v
{
    [self record:^(Metal4Draw &d){ [d.encoder setDepthClipMode:v]; }];
}
- (void)setTriangleFillMode:(MTLTriangleFillMode)v
{
    [self record:^(Metal4Draw &d){ [d.encoder setTriangleFillMode:v]; }];
}
- (void)setDepthBias:(float)b slopeScale:(float)s clamp:(float)c
{
    [self record:^(Metal4Draw &d){ [d.encoder setDepthBias:b slopeScale:s clamp:c]; }];
}
- (void)setDepthTestMinBound:(float)minimum maxBound:(float)maximum
{
    [self record:^(Metal4Draw &d){ [d.encoder setDepthTestMinBound:minimum maxBound:maximum]; }];
}
- (void)setColorAttachmentMap:(MTLLogicalToPhysicalColorAttachmentMap *)mapping
{
    require4(_pass.supportColorAttachmentMapping &&
             (!mapping || object_getClass(mapping)==MTLLogicalToPhysicalColorAttachmentMap.class),
             @"Invalid color attachment map");
    MTLLogicalToPhysicalColorAttachmentMap *value=[mapping copy];
    [self record:^(Metal4Draw &d){ [d.encoder setColorAttachmentMap:value]; }];
}
- (void)setBlendColorRed:(float)r green:(float)g blue:(float)b alpha:(float)a
{
    [self record:^(Metal4Draw &d){ [d.encoder setBlendColorRed:r green:g blue:b alpha:a]; }];
}
- (void)setDepthStencilState:(id<MTLDepthStencilState>)state
{
    [self record:^(Metal4Draw &d){ [d.encoder setDepthStencilState:(id)state]; }];
}
- (void)setStencilReferenceValue:(uint32_t)v
{
    [self record:^(Metal4Draw &d){ [d.encoder setStencilReferenceValue:v]; }];
}
- (void)setStencilFrontReferenceValue:(uint32_t)front backReferenceValue:(uint32_t)back
{
    [self record:^(Metal4Draw &d){ [d.encoder setStencilFrontReferenceValue:front backReferenceValue:back]; }];
}
- (void)recordStore:(Metal4RasterOp)op
{
    [self record:op];
}
- (void)setColorStoreAction:(MTLStoreAction)action atIndex:(NSUInteger)index
{
    [self recordStore:^(Metal4Draw &d){ [d.encoder setColorStoreAction:action atIndex:index]; }];
}
- (void)setDepthStoreAction:(MTLStoreAction)action
{
    [self recordStore:^(Metal4Draw &d){ [d.encoder setDepthStoreAction:action]; }];
}
- (void)setStencilStoreAction:(MTLStoreAction)action
{
    [self recordStore:^(Metal4Draw &d){ [d.encoder setStencilStoreAction:action]; }];
}
- (void)draw:(Metal4RasterOp)draw
{
    auto vertex=_vertex ? [_vertex snapshot] : Metal4Bindings{};
    auto fragment=_fragment ? [_fragment snapshot] : Metal4Bindings{};
    [self record:^(Metal4Draw &d){
        if (!vertex.apply(nil,d.cmd,d.resident,d.encoder,MTLRenderStageVertex,d.previous) ||
            !fragment.apply(nil,d.cmd,d.resident,d.encoder,MTLRenderStageFragment,d.previous+1)) {
            [d.cmd recordEncoderError:kIOReturnBadArgument];
            return;
        }
        d.previous[0]=vertex;
        d.previous[1]=fragment;
        draw(d);
    }];
}
- (void)drawMesh:(Metal4RasterOp)draw
{
    auto object=_object ? [_object snapshot] : Metal4Bindings{};
    auto mesh=_mesh ? [_mesh snapshot] : Metal4Bindings{};
    auto fragment=_fragment ? [_fragment snapshot] : Metal4Bindings{};
    [self record:^(Metal4Draw &d){
        if (!object.apply(nil,d.cmd,d.resident,d.encoder,MTLRenderStageObject,d.previous+2) ||
            !mesh.apply(nil,d.cmd,d.resident,d.encoder,MTLRenderStageMesh,d.previous+3) ||
            !fragment.apply(nil,d.cmd,d.resident,d.encoder,MTLRenderStageFragment,d.previous+1)) {
            [d.cmd recordEncoderError:kIOReturnBadArgument];
            return;
        }
        d.previous[2]=object;
        d.previous[3]=mesh;
        d.previous[1]=fragment;
        draw(d);
    }];
}
- (void)drawMeshThreadgroups:(MTLSize)groups threadsPerObjectThreadgroup:(MTLSize)o threadsPerMeshThreadgroup:(MTLSize)m
{
    [self drawMesh:^(Metal4Draw &d) {
        [(id<MTLRenderCommandEncoder>)d.encoder drawMeshThreadgroups:groups
                                        threadsPerObjectThreadgroup:o threadsPerMeshThreadgroup:m];
    }];
}
- (void)drawMeshThreads:(MTLSize)threads threadsPerObjectThreadgroup:(MTLSize)o threadsPerMeshThreadgroup:(MTLSize)m
{
    [self drawMesh:^(Metal4Draw &d) {
        [(id<MTLRenderCommandEncoder>)d.encoder drawMeshThreads:threads
                                  threadsPerObjectThreadgroup:o threadsPerMeshThreadgroup:m];
    }];
}
- (void)drawMeshThreadgroupsWithIndirectBuffer:(MTLGPUAddress)address
                   threadsPerObjectThreadgroup:(MTLSize)o threadsPerMeshThreadgroup:(MTLSize)m
{
    [self drawMesh:^(Metal4Draw &d) {
        NSUInteger offset=0;
        setIndirectResidency4(d.encoder,d.resident);
        auto args=residentBuffer(d.resident,address,offset,sizeof(MTLDispatchThreadgroupsIndirectArguments),4);
        [d.encoder drawIndirectMesh4:args offset:offset object:o mesh:m];
    }];
}
- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)first vertexCount:(NSUInteger)count
{
    [self drawPrimitives:type vertexStart:first vertexCount:count instanceCount:1 baseInstance:0];
}
- (void)drawPrimitives:(MTLPrimitiveType)type indirectBuffer:(MTLGPUAddress)address
{
    [self draw:^(Metal4Draw &d) {
        NSUInteger offset=0;
        setIndirectResidency4(d.encoder,d.resident);
        auto args=residentBuffer(d.resident,address,offset,sizeof(MTLDrawPrimitivesIndirectArguments),4);
        [(id<MTLRenderCommandEncoder>)d.encoder drawPrimitives:type indirectBuffer:(id)args indirectBufferOffset:offset];
    }];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexType:(MTLIndexType)format
                  indexBuffer:(MTLGPUAddress)indexAddress indexBufferLength:(NSUInteger)bytes
               indirectBuffer:(MTLGPUAddress)address
{
    [self draw:^(Metal4Draw &d) {
        NSUInteger start=0,offset=0;
        setIndirectResidency4(d.encoder,d.resident);
        auto indices=residentBuffer(d.resident,indexAddress,start,bytes,format==MTLIndexTypeUInt16?2:4);
        auto args=residentBuffer(d.resident,address,offset,sizeof(MTLDrawIndexedPrimitivesIndirectArguments),4);
        [d.encoder drawIndirect:type indexType:format buffer:indices start:start length:bytes arguments:args offset:offset];
    }];
}
- (void)drawIndirect4:(id<MTLIndirectCommandBuffer>)commands operation:(Metal4RasterOp)draw
{
    auto icb=object_getClass(commands)==xMetalIndirectCommandBuffer.class ? (xMetalIndirectCommandBuffer *)commands : nil;
    auto desc=icb.descriptor;
    // Only the declared command families can inherit the corresponding tables.
    // Capture at encode time just like drawMesh and drawPrimitives.
    const auto types=desc.commandTypes;
    const bool raster=types&(MTLIndirectCommandTypeDraw|MTLIndirectCommandTypeDrawIndexed);
    const bool mesh=types&(MTLIndirectCommandTypeDrawMeshThreadgroups|MTLIndirectCommandTypeDrawMeshThreads);
    auto v=raster && _vertex ? [_vertex snapshot] : Metal4Bindings{};
    auto f=(mesh || raster) && _fragment ? [_fragment snapshot] : Metal4Bindings{};
    auto o=mesh && _object ? [_object snapshot] : Metal4Bindings{};
    auto m=mesh && _mesh ? [_mesh snapshot] : Metal4Bindings{};
    if (!desc.inheritBuffers) {
        v.clearBufferSlots();
        f.clearBufferSlots();
        o.clearBufferSlots();
        m.clearBufferSlots();
    }
    [self record:^(Metal4Draw &d) {
        if ((raster && !v.apply(nil,d.cmd,d.resident,d.encoder,MTLRenderStageVertex,d.previous)) ||
            (mesh && (!o.apply(nil,d.cmd,d.resident,d.encoder,MTLRenderStageObject,d.previous+2) ||
                      !m.apply(nil,d.cmd,d.resident,d.encoder,MTLRenderStageMesh,d.previous+3))) ||
            ((mesh || raster) && !f.apply(nil,d.cmd,d.resident,d.encoder,MTLRenderStageFragment,d.previous+1))) {
            [d.cmd recordEncoderError:kIOReturnBadArgument];
            return;
        }
        if (raster) d.previous[0]=v;
        if (mesh || raster) d.previous[1]=f;
        if (mesh) { d.previous[2]=o; d.previous[3]=m; }
        setIndirectResidency4(d.encoder,d.resident);
        draw(d);
    }];
}
- (void)executeCommandsInBuffer:(id<MTLIndirectCommandBuffer>)commands withRange:(NSRange)range
{
    [self drawIndirect4:commands operation:^(Metal4Draw &d) {
        [(id<MTLRenderCommandEncoder>)d.encoder executeCommandsInBuffer:commands withRange:range];
    }];
}
- (void)executeCommandsInBuffer:(id<MTLIndirectCommandBuffer>)commands indirectBuffer:(MTLGPUAddress)address
{
    [self drawIndirect4:commands operation:^(Metal4Draw &d) {
        NSUInteger offset=0;
        auto args=residentBuffer(d.resident,address,offset,sizeof(MTLIndirectCommandBufferExecutionRange),4);
        [(id<MTLRenderCommandEncoder>)d.encoder executeCommandsInBuffer:commands indirectBuffer:(id)args indirectBufferOffset:offset];
    }];
}
- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)first vertexCount:(NSUInteger)count
          instanceCount:(NSUInteger)n
{
    [self drawPrimitives:type vertexStart:first vertexCount:count instanceCount:n baseInstance:0];
}
- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)first vertexCount:(NSUInteger)count
          instanceCount:(NSUInteger)n baseInstance:(NSUInteger)base
{
    [self draw:^(Metal4Draw &d){
        [d.encoder drawPrimitives:type vertexStart:first vertexCount:count instanceCount:n baseInstance:base];
    }];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)count indexType:(MTLIndexType)format
                  indexBuffer:(MTLGPUAddress)address indexBufferLength:(NSUInteger)bytes
{
    [self drawIndexedPrimitives:type indexCount:count indexType:format indexBuffer:address
             indexBufferLength:bytes instanceCount:1 baseVertex:0 baseInstance:0];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)count indexType:(MTLIndexType)format
                  indexBuffer:(MTLGPUAddress)address indexBufferLength:(NSUInteger)bytes instanceCount:(NSUInteger)n
{
    [self drawIndexedPrimitives:type indexCount:count indexType:format indexBuffer:address
             indexBufferLength:bytes instanceCount:n baseVertex:0 baseInstance:0];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)count indexType:(MTLIndexType)format
                  indexBuffer:(MTLGPUAddress)address indexBufferLength:(NSUInteger)bytes instanceCount:(NSUInteger)n
                   baseVertex:(NSInteger)vertex baseInstance:(NSUInteger)base
{
    [self draw:^(Metal4Draw &d){
        const unsigned width=format==MTLIndexTypeUInt16 ? 2 : format==MTLIndexTypeUInt32 ? 4 : 0;
        NSUInteger offset=0;
        auto buffer=residentBuffer(d.resident,address,offset,bytes,width);
        if (!buffer || !width || offset%width || bytes>buffer.length-offset || count>bytes/width) {
            [d.cmd recordEncoderError:kIOReturnBadArgument];
            return;
        }
        [d.encoder drawIndexedPrimitives:type indexCount:count indexType:format indexBuffer:buffer
                      indexBufferOffset:offset instanceCount:n baseVertex:vertex baseInstance:base];
    }];
}
- (void)endEncoding
{
    require4(_buffer!=nil,@"Metal 4 render encoder has ended");
    require4(!_groups,@"Unclosed debug group");
    auto pass=_pass;
    xMetalTexture *color=(id)pass.colorAttachments[0].texture,*secondary=(id)pass.colorAttachments[1].texture;
    const BOOL tile=_tiles;
    const auto options=_options;
    if (tile) {
        require4(object_getClass(color)==xMetalTexture.class && color.device==_device,@"Invalid tile attachment");
        pass.colorAttachments[0].texture=nil;
    }
    bool direct=!options && !tile && color && !pass.depthAttachment.texture && !pass.stencilAttachment.texture;
    for (NSUInteger i=0;direct && i<8;++i)
        if (pass.colorAttachments[i].resolveTexture || (i>=2 && pass.colorAttachments[i].texture)) direct=false;
    if (direct) {
        require4(object_getClass(color)==xMetalTexture.class && color.device==_device &&
                 (!secondary || (object_getClass(secondary)==xMetalTexture.class && secondary.device==_device)),
                 @"Foreign Metal 4 attachment");
        pass.colorAttachments[0].texture=nil;
        pass.colorAttachments[1].texture=nil;
    }
    NSArray *ops=[_operations copy];
    const BOOL barrier=_outBarrier;
    NSString *label=self.label;
    [_buffer emit:^(xMetalCommandBuffer *cmd,NSSet *resident,Metal4Replay &replay){
        xMetalRenderCommandEncoder *encoder;
        if (options&MTL4RenderEncoderOptionResuming) {
            // Compare unmodified SDK snapshots, including attachment objects,
            // subresources, actions, clear values, extents and resolve state.
            require4([replay.pass isEqual:pass],@"Mismatched Metal 4 render pass continuation");
            encoder=replay.encoder;
            [encoder resumeMetal4Render];
        } else if (tile) encoder=(id)[cmd tileRenderCommandEncoderWithDescriptor:pass colorTexture:color];
        else if (direct) encoder=[cmd renderCommandEncoderWithDescriptor:pass colorTexture:color secondaryTexture:secondary];
        else encoder=[cmd replayRenderPass:pass];
        const bool suspend=options&MTL4RenderEncoderOptionSuspending;
        replay.pass=suspend ? pass : nil;
        replay.encoder=suspend ? encoder : nil;
        if (!encoder) return;
        encoder.label=label;
        if (!tile) for (id item in resident)
            if (object_getClass(item)==xMetalBuffer.class || object_getClass(item)==xMetalTexture.class)
                [encoder useResource:item usage:MTLResourceUsageRead];
        Metal4Draw draw{encoder,resident,cmd};
        if (pass.visibilityResultBuffer && ![resident containsObject:pass.visibilityResultBuffer])
            [cmd recordEncodeError:kIOReturnBadArgument source:"visibility-residency"];
        else for (Metal4RasterOp op in ops) op(draw);
        replay.barrier|=barrier;
        if (suspend) return;
        [encoder endEncoding];
        if (replay.barrier) {
            auto boundary=[cmd blitCommandEncoder];
            [cmd recordQueueBarrier];
            [boundary endEncoding];
            replay.barrier=NO;
        }
    }];
    [_buffer endEncoder];
    _buffer=nil;
    _operations=nil;
    _pass=nil;
    _vertex=_fragment=_object=_mesh=_tile=nil;
}
@end

@implementation xMetal4CommandBuffer (Render)
- (id<MTL4RenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTL4RenderPassDescriptor *)descriptor
                                                           options:(MTL4RenderEncoderOptions)options
{
    if (options&~(MTL4RenderEncoderOptionSuspending|MTL4RenderEncoderOptionResuming)) return nil;
    auto pass=metal4Pass(descriptor);
    if (!pass || (!pass.tileWidth != !pass.tileHeight)) return nil;
    auto encoder=[[xMetal4RenderCommandEncoder alloc] initWithBuffer:self pass:pass options:options];
    if (encoder) [self beginEncoderWithRenderOptions:options];
    return (id)encoder;
}
- (id<MTL4RenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTL4RenderPassDescriptor *)descriptor
{
    return [self renderCommandEncoderWithDescriptor:descriptor options:MTL4RenderEncoderOptions(0)];
}
@end

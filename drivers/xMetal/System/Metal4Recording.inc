// SPDX-License-Identifier: BSD-2-Clause-Patent
@interface xMetal4CommandBuffer : NSObject
@property (readonly) xMetalDevice *device;
@property (atomic,copy) NSString *label;
- (void)emit:(Metal4Command)command;
- (void)beginEncoder;
- (void)beginEncoderWithRenderOptions:(MTL4RenderEncoderOptions)options;
- (void)endEncoder;
@end

@implementation xMetalCommandBuffer (Metal4Continuation)
- (void)resumeMetal4ArgumentResidency:(NSSet *)residents
{
    // Keep one encoder index for the native pass. stageWork snapshots this
    // set independently for each draw, including worker-side ICB expansion.
    @synchronized (self) {
        [self checkMutable];
        checkState(_nativeEncoding && _metal4Residency && residents,@"Missing suspended Metal 4 pass");
        _metal4Residency=[residents copy];
    }
}
@end

namespace {
constexpr MTLStages computeStages4=MTLStageDispatch|MTLStageBlit|MTLStageAccelerationStructure;
constexpr MTLStages renderStages4=MTLStageVertex|MTLStageFragment|MTLStageTile|MTLStageObject|MTLStageMesh;

void validateBarrier4(MTLStages after,MTLStages before,MTL4VisibilityOptions options,MTLStages allowed=MTLStageAll)
{
    require4(after && before && !((after|before)&~allowed) &&
             !(options&~(MTL4VisibilityOptionDevice|MTL4VisibilityOptionResourceAlias)),@"Invalid Metal 4 barrier");
}

void validateFence4(id<MTLFence> fence,xMetalDevice *device,MTLStages stages,MTLStages allowed)
{
    require4(stages && !(stages&~allowed) && object_getClass(fence)==xMetalFence.class &&
             fence.device==(id)device,@"Invalid Metal 4 fence or stages");
}
}

@interface xMetal4CommandEncoder : NSObject <MTL4CommandEncoder> {
@protected
    uint64_t _traceID;
    xMetal4CommandBuffer *_buffer;
    xMetalDevice *_device;
    NSUInteger _groups;
    BOOL _barrier;
}
@property (readonly) xMetalDevice *device;
@property (atomic,copy) NSString *label;
- (instancetype)initWithBuffer:(xMetal4CommandBuffer *)buffer;
- (void)active;
- (MTLStages)supportedStages;
- (void)emitBlit:(void (^)(xMetalBlitCommandEncoder *))record;
@end

@interface xMetal4ComputeCommandEncoder : xMetal4CommandEncoder <MTL4ComputeCommandEncoder>
@end

@implementation xMetal4CommandBuffer {
    uint64_t _traceID;
    xMetal4CommandAllocator *_allocator;
    NSRange _commands;
    NSUInteger _generation;
    NSMutableSet *_sets;
    BOOL _recording,_encoding,_hasWork;
    MTL4RenderEncoderOptions _split;
    NSUInteger _debugDepth;
}
- (instancetype)initWithDevice:(xMetalDevice *)device
{
    if ((self=[super init])) {
        _traceID=xMetalNextTraceObjectID();
        _device=device;
    }
    return self;
}
- (uint64_t)globalTraceObjectID { return _traceID; }
- (void)dealloc { if (_recording) [_allocator finish]; }
- (void)beginCommandBufferWithAllocator:(id<MTL4CommandAllocator>)allocator options:(MTL4CommandBufferOptions *)options
{
    @synchronized (self) {
        require4(!_recording && object_getClass(allocator)==xMetal4CommandAllocator.class &&
                 allocator.device==(id)_device && (!options || ([options isKindOfClass:MTL4CommandBufferOptions.class] &&
                 validLog(options.logState,_device))),@"Invalid allocator or shader log state");
        _commands.location=[(xMetal4CommandAllocator *)allocator begin:&_generation];
        _allocator=(xMetal4CommandAllocator *)allocator;
        _sets=nil;
        _split=MTL4RenderEncoderOptionNone;
        _hasWork=NO;
        _recording=YES;
        if (options.logState) {
            auto state=(xMetalLogState *)options.logState;
            [self emit:^(xMetalCommandBuffer *cmd,NSSet *,Metal4Replay &) { cmd.logState=state; }];
        }
    }
}
- (void)beginCommandBufferWithAllocator:(id<MTL4CommandAllocator>)allocator
{
    [self beginCommandBufferWithAllocator:allocator options:nil];
}
- (void)endCommandBuffer
{
    @synchronized (self) {
        require4(_recording && !_encoding && !_debugDepth,@"Unfinished Metal 4 encoder or debug group");
        _commands.length=[_allocator finish]-_commands.location;
        _recording=NO;
    }
}
- (void)emit:(Metal4Command)command
{
    @synchronized (self) {
        require4(_recording,@"Metal 4 command buffer is closed");
        [_allocator append:command];
    }
}
- (void)endEncoder { @synchronized (self) { _encoding=NO; } }
- (void)writeTimestampIntoHeap:(id<MTL4CounterHeap>)heap atIndex:(NSUInteger)i
{
    @synchronized (self) {
        require4(!_encoding && !(_split&MTL4RenderEncoderOptionSuspending) &&
                 object_getClass(heap)==xMetal4CounterHeap.class &&
                 [(xMetal4CounterHeap *)heap storage].device==_device && i<heap.count,@"Invalid counter heap sample");
        _hasWork=YES;
        [self emit:^(xMetalCommandBuffer *cmd,NSSet *,Metal4Replay &) {
            auto enc=[cmd blitCommandEncoder];
            [cmd recordTimestamp:heap index:i barrier:YES];
            [enc endEncoding];
        }];
    }
}
- (void)resolveCounterHeap:(id<MTL4CounterHeap>)heap withRange:(NSRange)r intoBuffer:(MTL4BufferRange)range
                  waitFence:(id<MTLFence>)wait updateFence:(id<MTLFence>)update
{
    @synchronized (self) {
        auto h=(xMetal4CounterHeap *)heap;
        require4(!_encoding && !(_split&MTL4RenderEncoderOptionSuspending) &&
                 object_getClass(h)==xMetal4CounterHeap.class && h.storage.device==_device &&
                 [h valid:r] && !(range.bufferAddress&7) && r.length && r.length<=range.length/8,
                 @"Invalid timestamp resolve range");
        _hasWork=YES;
        [self emit:^(xMetalCommandBuffer *cmd,NSSet *resident,Metal4Replay &) {
            auto enc=[cmd blitCommandEncoder];
            NSUInteger offset=0;
            auto dest=residentBuffer(resident,range.bufferAddress,offset,range.length,8);
            if (!dest || range.length>dest.length-offset) [cmd recordEncoderError:kIOReturnBadArgument];
            else {
                if (wait) [enc waitForFence:(id)wait];
                [enc copyFromBuffer:h.storage sourceOffset:8*r.location toBuffer:dest
                  destinationOffset:offset size:8*r.length];
                if (update) [enc updateFence:(id)update];
            }
            [enc endEncoding];
        }];
    }
}
- (void)beginEncoder
{
    [self beginEncoderWithRenderOptions:MTL4RenderEncoderOptionNone];
}
- (void)beginEncoderWithRenderOptions:(MTL4RenderEncoderOptions)options
{
    @synchronized (self) {
        require4(_recording && !_encoding,@"Metal 4 command buffer unavailable");
        // Resuming must be the first GPU work and suspending the last.
        // Bracketing debug groups and residency declarations remain legal.
        require4(!(_split&MTL4RenderEncoderOptionSuspending) &&
                 !(options && _split) && !(_hasWork && (options&MTL4RenderEncoderOptionResuming)),
                 @"Interleaved suspended Metal 4 render pass");
        if (options) _split=options;
        _hasWork=YES;
        _encoding=YES;
    }
}
- (id<MTL4ComputeCommandEncoder>)computeCommandEncoder
{
    @synchronized (self) {
        [self beginEncoder];
        auto encoder=[[xMetal4ComputeCommandEncoder alloc] initWithBuffer:self];
        _encoding=encoder!=nil;
        return (id)encoder;
    }
}
- (void)useResidencySet:(id<MTLResidencySet>)set
{
    __unsafe_unretained id<MTLResidencySet> entry=set;
    [self useResidencySets:&entry count:1];
}
- (void)useResidencySets:(const id<MTLResidencySet> __unsafe_unretained *)values count:(NSUInteger)n
{
    @synchronized (self) {
        require4(_recording,@"Metal 4 residency outside recording");
        editResidency(_sets,_device,values,n,true);
    }
}
- (void)pushDebugGroup:(NSString *)name
{
    @synchronized (self) {
        require4(_recording && name,@"Invalid debug group");
        NSString *text=[name copy];
        [self emit:^(xMetalCommandBuffer *cmd,NSSet *,Metal4Replay &) { [cmd pushDebugGroup:text]; }];
        ++_debugDepth;
    }
}
- (void)popDebugGroup
{
    @synchronized (self) {
        require4(_recording && _debugDepth,@"Missing debug group");
        [self emit:^(xMetalCommandBuffer *cmd,NSSet *,Metal4Replay &) { [cmd popDebugGroup]; }];
        --_debugDepth;
    }
}
- (void)encode:(xMetalCommandBuffer *)cmd sets:(NSSet *)sets leases:(NSMutableArray *)leases
        replay:(Metal4Replay &)replay first:(BOOL)first last:(BOOL)last
{
    @synchronized (self) {
        require4(_allocator && !_recording && cmd.device==_device,@"Unfinished or foreign Metal 4 command buffer");
        if (replay.pass) {
            const auto expected=MTL4RenderEncoderOptionResuming | (last ? 0 : MTL4RenderEncoderOptionSuspending);
            require4(_split==expected,@"Incomplete Metal 4 render pass sequence");
        } else if (_split)
            require4(first && !last && _split==MTL4RenderEncoderOptionSuspending,
                     @"Missing initial or final Metal 4 render pass segment");
        auto ops=[_allocator acquire:_commands generation:_generation];
        [leases addObject:_allocator];
        auto res=[NSMutableSet set];
        for (xMetalResidencySet *set in sets) [res addObjectsFromArray:set.snapshot];
        for (xMetalResidencySet *set in _sets) {
            [res addObjectsFromArray:set.snapshot];
            [cmd useResidencySet:set];
        }
        // Heap children are weakly registered. Take one strong snapshot per
        // command buffer so addresses, resource IDs and ICB expansion see the
        // same live bindings. Only committed sets contribute to this snapshot.
        xMetalExpandResidentHeaps(res);
        NSSet *resident=[res copy];
        if (replay.encoder) [cmd resumeMetal4ArgumentResidency:resident];
        else [cmd setMetal4ArgumentResidency:resident];
        for (Metal4Command op in ops) op(cmd,resident,replay);
        if (!replay.encoder) [cmd setMetal4ArgumentResidency:nil];
    }
}
@end

@implementation xMetal4CommandEncoder
@synthesize device=_device;
- (instancetype)initWithBuffer:(xMetal4CommandBuffer *)buffer
{
    if (!buffer || !(self=[super init])) return nil;
    _traceID=xMetalNextTraceObjectID();
    _buffer=buffer;
    _device=buffer.device;
    return self;
}
- (uint64_t)globalTraceObjectID { return _traceID; }
- (NSUInteger)getType { return 1; }
- (uint64_t)getDriverUniqueID { return _traceID; }
- (MTLStages)supportedStages { return MTLStageAll; }
- (void)active { require4(_buffer!=nil,@"Metal 4 encoder has ended"); }
- (void)emitBlit:(void (^)(xMetalBlitCommandEncoder *))record
{
    [self active];
    BOOL barrier=_barrier;
    NSString *label=self.label;
    [_buffer emit:^(xMetalCommandBuffer *cmd,NSSet *,Metal4Replay &) {
        auto encoder=[cmd blitCommandEncoder];
        if (barrier) [cmd recordQueueBarrier];
        if (label) encoder.label=label;
        record(encoder);
        [encoder endEncoding];
    }];
    _barrier=NO;
}
#include "Metal4EncoderCommands.inc"
@end

#include "Metal4Sparse.inc"

@implementation xMetal4ComputeCommandEncoder {
    xMetalComputePipelineState *_pipeline;
    xMetal4ArgumentTable *_table;
    NSMutableDictionary<NSNumber *,NSNumber *> *_memory;
    NSUInteger _width,_height;
    MTLStages _stages;
    BOOL _hasAcceleration;
}
@synthesize label=_computeLabel;
- (MTLStages)supportedStages { return computeStages4; }
- (MTLStages)stages { return _stages|(_hasAcceleration?MTLStageAccelerationStructure:0); }
#include "Metal4EncoderCommands.inc"
#include "AccelerationRecording.inc"
- (void)setComputePipelineState:(id<MTLComputePipelineState>)state
{
    [self active];
    require4(object_getClass(state)==xMetalComputePipelineState.class && state.device==(id)_device,
             @"Invalid Metal 4 compute pipeline");
    _pipeline=(xMetalComputePipelineState *)state;
}
- (void)setArgumentTable:(id<MTL4ArgumentTable>)table
{
    [self active];
    require4(!table || (object_getClass(table)==xMetal4ArgumentTable.class && table.device==(id)_device),
             @"Invalid Metal 4 argument table");
    _table=(xMetal4ArgumentTable *)table;
}
- (void)setThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)index
{
    [self active];
    require4(index<31,@"Invalid threadgroup memory index");
    if (!_memory) _memory=[NSMutableDictionary dictionary];
    _memory[@(index)]=@(length);
}
- (void)setImageblockWidth:(NSUInteger)width height:(NSUInteger)height
{
    [self active];
    _width=width;
    _height=height;
}
- (void)compute:(void (^)(xMetalComputeCommandEncoder *,NSSet *))encode pipelineRequired:(BOOL)required
       indirect:(id<MTLIndirectCommandBuffer>)commands
{
    [self active];
    require4(!required || _pipeline!=nil,@"Missing Metal 4 compute pipeline");
    auto pipeline=_pipeline;
    auto bindings=_table ? [_table snapshot] : Metal4Bindings{};
    if (object_getClass(commands)==xMetalIndirectCommandBuffer.class &&
        ![(xMetalIndirectCommandBuffer *)commands descriptor].inheritBuffers)
        bindings.clearBufferSlots();
    NSDictionary<NSNumber *,NSNumber *> *memory=[_memory copy];
    auto width=_width,height=_height;
    BOOL barrier=_barrier;
    NSString *label=self.label;
    [_buffer emit:^(xMetalCommandBuffer *cmd,NSSet *resident,Metal4Replay &) {
        auto encoder=[cmd computeCommandEncoder];
        if (barrier) [cmd recordQueueBarrier];
        if (label) encoder.label=label;
        if (pipeline) [encoder setComputePipelineState:pipeline];
        if (width || height) [encoder setImageblockWidth:width height:height];
        for (NSNumber *i in memory)
            [encoder setThreadgroupMemoryLength:memory[i].unsignedIntegerValue atIndex:i.unsignedIntegerValue];
        if (!bindings.apply(encoder,cmd,resident)) [cmd recordEncoderError:kIOReturnBadArgument];
        else {
            // Resolve only resources in committed residency sets. The actual
            // shader slots determine write hazards during command expansion.
            if (!required || pipeline.usesIndirectSource || pipeline.isGeneralCompute || pipeline.isIndirectCompute) {
                for (id item in resident) {
                    if (object_getClass(item)==xMetalBuffer.class) {
                        const auto usage = !required || pipeline.isGeneralCompute ?
                            MTLResourceUsageRead | MTLResourceUsageWrite : MTLResourceUsageRead;
                        [encoder useResource:item usage:usage];
                    } else if ((!required || pipeline.isIndirectCompute || pipeline.isGeneralCompute) &&
                               object_getClass(item)==xMetalTexture.class &&
                               [(xMetalTexture *)item storageMode]!=MTLStorageModeMemoryless) {
                        auto texture=(xMetalTexture *)item;
                        MTLResourceUsage usage=MTLResourceUsage(0);
                        if (texture.usage&MTLTextureUsageShaderRead) usage|=MTLResourceUsageRead;
                        if (texture.usage&MTLTextureUsageShaderWrite) usage|=MTLResourceUsageWrite;
                        if (usage) [encoder useResource:item usage:usage];
                    }
                }
            }
            encode(encoder,resident);
        }
        [encoder endEncoding];
    }];
    _stages|=MTLStageDispatch;
    _barrier=NO;
}
- (void)dispatchThreads:(MTLSize)grid threadsPerThreadgroup:(MTLSize)threads
{
    [self compute:^(xMetalComputeCommandEncoder *e,NSSet *) {
        [e dispatchThreads:grid threadsPerThreadgroup:threads];
    } pipelineRequired:YES indirect:nil];
}
- (void)dispatchThreadgroups:(MTLSize)groups threadsPerThreadgroup:(MTLSize)threads
{
    [self compute:^(xMetalComputeCommandEncoder *e,NSSet *) {
        [e dispatchThreadgroups:groups threadsPerThreadgroup:threads];
    } pipelineRequired:YES indirect:nil];
}
- (void)dispatchThreadgroupsWithIndirectBuffer:(MTLGPUAddress)address threadsPerThreadgroup:(MTLSize)threads
{
    [self compute:^(xMetalComputeCommandEncoder *e,NSSet *resident) {
        NSUInteger offset=0;
        setIndirectResidency4(e,resident);
        auto args=residentBuffer(resident,address,offset,sizeof(MTLDispatchThreadgroupsIndirectArguments),4);
        [(id<MTLComputeCommandEncoder>)e dispatchThreadgroupsWithIndirectBuffer:(id)args indirectBufferOffset:offset
                                                          threadsPerThreadgroup:threads];
    } pipelineRequired:YES indirect:nil];
}
- (void)dispatchThreadsWithIndirectBuffer:(MTLGPUAddress)address
{
    [self compute:^(xMetalComputeCommandEncoder *e,NSSet *resident) {
        NSUInteger offset=0;
        setIndirectResidency4(e,resident);
        auto args=residentBuffer(resident,address,offset,sizeof(MTLDispatchThreadsIndirectArguments),4);
        [e dispatchIndirectThreads:args offset:offset];
    } pipelineRequired:YES indirect:nil];
}
- (void)executeCommandsInBuffer:(id<MTLIndirectCommandBuffer>)commands withRange:(NSRange)range
{
    [self compute:^(xMetalComputeCommandEncoder *e,NSSet *resident) {
        setIndirectResidency4(e,resident);
        [(id<MTLComputeCommandEncoder>)e executeCommandsInBuffer:commands withRange:range];
    } pipelineRequired:NO indirect:commands];
}
- (void)executeCommandsInBuffer:(id<MTLIndirectCommandBuffer>)commands indirectBuffer:(MTLGPUAddress)address
{
    [self compute:^(xMetalComputeCommandEncoder *e,NSSet *resident) {
        NSUInteger offset=0;
        setIndirectResidency4(e,resident);
        auto args=residentBuffer(resident,address,offset,sizeof(MTLIndirectCommandBufferExecutionRange),4);
        [(id<MTLComputeCommandEncoder>)e executeCommandsInBuffer:commands indirectBuffer:(id)args indirectBufferOffset:offset];
    } pipelineRequired:NO indirect:commands];
}
- (void)resetCommandsInBuffer:(id<MTLIndirectCommandBuffer>)buffer withRange:(NSRange)range
{
    [self blit:^(xMetalBlitCommandEncoder *e) {
        [(id<MTLBlitCommandEncoder>)e resetCommandsInBuffer:buffer withRange:range];
    }];
}
- (void)optimizeIndirectCommandBuffer:(id<MTLIndirectCommandBuffer>)buffer withRange:(NSRange)range
{
    [self blit:^(xMetalBlitCommandEncoder *e) {
        [(id<MTLBlitCommandEncoder>)e optimizeIndirectCommandBuffer:buffer withRange:range];
    }];
}
- (void)copyIndirectCommandBuffer:(id<MTLIndirectCommandBuffer>)source sourceRange:(NSRange)range
                      destination:(id<MTLIndirectCommandBuffer>)dest destinationIndex:(NSUInteger)index
{
    [self blit:^(xMetalBlitCommandEncoder *e) {
        [(id<MTLBlitCommandEncoder>)e copyIndirectCommandBuffer:source sourceRange:range destination:dest destinationIndex:index];
    }];
}
- (void)sparseTransfer:(sparse4::Transfer)transfer
{
    [self active];
    const BOOL barrier=_barrier;
    [_buffer emit:^(xMetalCommandBuffer *cmd,NSSet *resident,Metal4Replay &) {
        auto work=[[xMetalSparseBlit alloc] initWithTransfer:transfer device:cmd.device residents:resident];
        [cmd beginNativeEncoding];
        if (barrier) [cmd recordQueueBarrier];
        [cmd recordWork:work error:work ? kIOReturnSuccess : kIOReturnBadArgument];
        [cmd endNativeEncoding];
    }];
    _barrier=NO;
    _stages|=MTLStageBlit;
}
- (void)blit:(void (^)(xMetalBlitCommandEncoder *))record
{
    [self emitBlit:record];
    _stages|=MTLStageBlit;
}
- (void)writeTimestampWithGranularity:(MTL4TimestampGranularity)g intoHeap:(id<MTL4CounterHeap>)heap
                             atIndex:(NSUInteger)i
{
    [self active];
    require4((g==MTL4TimestampGranularityPrecise || g==MTL4TimestampGranularityRelaxed) &&
             object_getClass(heap)==xMetal4CounterHeap.class && [(xMetal4CounterHeap *)heap storage].device==_device &&
             i<heap.count,@"Invalid compute timestamp");
    BOOL barrier=_barrier;
    [_buffer emit:^(xMetalCommandBuffer *cmd,NSSet *,Metal4Replay &) {
        auto enc=[cmd blitCommandEncoder];
        if (barrier) [cmd recordQueueBarrier];
        [cmd recordTimestamp:heap index:i barrier:g==MTL4TimestampGranularityPrecise];
        [enc endEncoding];
    }];
    _barrier=NO;
}
- (void)copyFromBuffer:(id<MTLBuffer>)src sourceOffset:(NSUInteger)from toBuffer:(id<MTLBuffer>)dst
     destinationOffset:(NSUInteger)to size:(NSUInteger)length
{
    if (sparse4::resource(src) || sparse4::resource(dst)) {
        [self sparseTransfer:sparse4::Transfer{sparse4::End::buffer(src,from),sparse4::End::buffer(dst,to),length}];
        return;
    }
    [self blit:^(xMetalBlitCommandEncoder *e) {
        [e copyFromBuffer:(id)src sourceOffset:from toBuffer:(id)dst destinationOffset:to size:length];
    }];
}
- (void)fillBuffer:(id<MTLBuffer>)dst range:(NSRange)range value:(uint8_t)value
{
    if (sparse4::resource(dst)) {
        [self sparseTransfer:sparse4::Transfer{{},sparse4::End::buffer(dst,range.location),range.length,1,value,true,true}];
        return;
    }
    [self blit:^(xMetalBlitCommandEncoder *e) { [e fillBuffer:(id)dst range:range value:value]; }];
}
- (void)copyFromTexture:(id<MTLTexture>)src toTexture:(id<MTLTexture>)dst
{
    if (sparse4::resource(src) || sparse4::resource(dst)) {
        require4((object_getClass(src)==xMetal4SparseTexture.class || object_getClass(src)==xMetalTexture.class) &&
                 (object_getClass(dst)==xMetal4SparseTexture.class || object_getClass(dst)==xMetalTexture.class) &&
                 src.mipmapLevelCount==dst.mipmapLevelCount &&
                 textureSlices(src.textureType,src.arrayLength)==textureSlices(dst.textureType,dst.arrayLength),
                 @"Mismatched sparse images");
        [self copyFromTexture:src sourceSlice:0 sourceLevel:0 toTexture:dst destinationSlice:0 destinationLevel:0
                  sliceCount:textureSlices(src.textureType,src.arrayLength) levelCount:src.mipmapLevelCount];
        return;
    }
    [self blit:^(xMetalBlitCommandEncoder *e) { [e copyFromTexture:(id)src toTexture:(id)dst]; }];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl
              toTexture:(id<MTLTexture>)dst destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl
             sliceCount:(NSUInteger)slices levelCount:(NSUInteger)levels
{
    if (sparse4::resource(src) || sparse4::resource(dst)) {
        require4((object_getClass(src)==xMetal4SparseTexture.class || object_getClass(src)==xMetalTexture.class) &&
                 (object_getClass(dst)==xMetal4SparseTexture.class || object_getClass(dst)==xMetalTexture.class) &&
                 sparse4::bounds(ss,slices,textureSlices(src.textureType,src.arrayLength)) &&
                 sparse4::bounds(ds,slices,textureSlices(dst.textureType,dst.arrayLength)) &&
                 sparse4::bounds(sl,levels,src.mipmapLevelCount) && sparse4::bounds(dl,levels,dst.mipmapLevelCount) &&
                 sparse4::extent(src.depth,sl)==sparse4::extent(dst.depth,dl) &&
                 sparse4::extent(src.width,sl)==sparse4::extent(dst.width,dl) &&
                 sparse4::extent(src.height,sl)==sparse4::extent(dst.height,dl),@"Invalid sparse texture copy");
        for (NSUInteger i=0;i<slices;++i) for (NSUInteger l=0;l<levels;++l)
            [self sparseTransfer:sparse4::Transfer::image(sparse4::End::image(src,ss+i,sl+l),
                sparse4::End::image(dst,ds+i,dl+l),
                MTLSizeMake(sparse4::extent(src.width,sl+l),sparse4::extent(src.height,sl+l),
                            sparse4::extent(src.depth,sl+l)))];
        return;
    }
    [self blit:^(xMetalBlitCommandEncoder *e) {
        [e copyFromTexture:(id)src sourceSlice:ss sourceLevel:sl toTexture:(id)dst
          destinationSlice:ds destinationLevel:dl sliceCount:slices levelCount:levels];
    }];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl
           sourceOrigin:(MTLOrigin)so sourceSize:(MTLSize)size toTexture:(id<MTLTexture>)dst
       destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)target
{
    if (sparse4::resource(src) || sparse4::resource(dst)) {
        [self sparseTransfer:sparse4::Transfer::image(sparse4::End::image(src,ss,sl,so),
            sparse4::End::image(dst,ds,dl,target),size)];
        return;
    }
    [self blit:^(xMetalBlitCommandEncoder *e) {
        [e copyFromTexture:(id)src sourceSlice:ss sourceLevel:sl sourceOrigin:so sourceSize:size
                 toTexture:(id)dst destinationSlice:ds destinationLevel:dl destinationOrigin:target];
    }];
}
- (void)generateMipmapsForTexture:(id<MTLTexture>)t
{
    [self blit:^(xMetalBlitCommandEncoder *e) { [e generateMipmapsForTexture:(id)t]; }];
}
- (void)copyFromBuffer:(id<MTLBuffer>)src sourceOffset:(NSUInteger)offset sourceBytesPerRow:(NSUInteger)pitch
   sourceBytesPerImage:(NSUInteger)bytes sourceSize:(MTLSize)size toTexture:(id<MTLTexture>)dst
      destinationSlice:(NSUInteger)slice destinationLevel:(NSUInteger)level destinationOrigin:(MTLOrigin)origin
{
    [self copyFromBuffer:src sourceOffset:offset sourceBytesPerRow:pitch sourceBytesPerImage:bytes sourceSize:size
               toTexture:dst destinationSlice:slice destinationLevel:level destinationOrigin:origin options:MTLBlitOptionNone];
}
- (void)copyFromBuffer:(id<MTLBuffer>)src sourceOffset:(NSUInteger)offset sourceBytesPerRow:(NSUInteger)pitch
   sourceBytesPerImage:(NSUInteger)bytes sourceSize:(MTLSize)size toTexture:(id<MTLTexture>)dst
      destinationSlice:(NSUInteger)slice destinationLevel:(NSUInteger)level destinationOrigin:(MTLOrigin)origin
               options:(MTLBlitOption)options
{
    if (sparse4::resource(src) || sparse4::resource(dst)) {
        [self sparseTransfer:sparse4::Transfer::image(sparse4::End::buffer(src,offset,pitch),
            sparse4::End::image(dst,slice,level,origin),size,bytes,options)];
        return;
    }
    [self blit:^(xMetalBlitCommandEncoder *e) {
        [e copyFromBuffer:(id)src sourceOffset:offset sourceBytesPerRow:pitch sourceBytesPerImage:bytes sourceSize:size
                toTexture:(id)dst destinationSlice:slice destinationLevel:level destinationOrigin:origin options:options];
    }];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)slice sourceLevel:(NSUInteger)level
           sourceOrigin:(MTLOrigin)origin sourceSize:(MTLSize)size toBuffer:(id<MTLBuffer>)dst
      destinationOffset:(NSUInteger)offset destinationBytesPerRow:(NSUInteger)pitch destinationBytesPerImage:(NSUInteger)bytes
{
    [self copyFromTexture:src sourceSlice:slice sourceLevel:level sourceOrigin:origin sourceSize:size toBuffer:dst
        destinationOffset:offset destinationBytesPerRow:pitch destinationBytesPerImage:bytes options:MTLBlitOptionNone];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)slice sourceLevel:(NSUInteger)level
           sourceOrigin:(MTLOrigin)origin sourceSize:(MTLSize)size toBuffer:(id<MTLBuffer>)dst
      destinationOffset:(NSUInteger)offset destinationBytesPerRow:(NSUInteger)pitch destinationBytesPerImage:(NSUInteger)bytes
                options:(MTLBlitOption)options
{
    if (sparse4::resource(src) || sparse4::resource(dst)) {
        [self sparseTransfer:sparse4::Transfer::image(sparse4::End::image(src,slice,level,origin),
            sparse4::End::buffer(dst,offset,pitch),size,bytes,options)];
        return;
    }
    [self blit:^(xMetalBlitCommandEncoder *e) {
        [e copyFromTexture:(id)src sourceSlice:slice sourceLevel:level sourceOrigin:origin sourceSize:size
                  toBuffer:(id)dst destinationOffset:offset destinationBytesPerRow:pitch
  destinationBytesPerImage:bytes options:options];
    }];
}
- (void)optimizeContentsForGPUAccess:(id<MTLTexture>)t
{
    [self blit:^(xMetalBlitCommandEncoder *e) { [e optimizeContentsForGPUAccess:(id)t]; }];
}
- (void)optimizeContentsForGPUAccess:(id<MTLTexture>)t slice:(NSUInteger)slice level:(NSUInteger)level
{
    [self blit:^(xMetalBlitCommandEncoder *e) { [e optimizeContentsForGPUAccess:(id)t slice:slice level:level]; }];
}
- (void)optimizeContentsForCPUAccess:(id<MTLTexture>)t
{
    [self blit:^(xMetalBlitCommandEncoder *e) { [e optimizeContentsForCPUAccess:(id)t]; }];
}
- (void)optimizeContentsForCPUAccess:(id<MTLTexture>)t slice:(NSUInteger)slice level:(NSUInteger)level
{
    [self blit:^(xMetalBlitCommandEncoder *e) { [e optimizeContentsForCPUAccess:(id)t slice:slice level:level]; }];
}
- (void)copyFromTensor:(id<MTLTensor>)src sourceOrigin:(MTLTensorExtents *)o sourceDimensions:(MTLTensorExtents *)n
              toTensor:(id<MTLTensor>)dst destinationOrigin:(MTLTensorExtents *)p destinationDimensions:(MTLTensorExtents *)m
{
    [self blit:^(xMetalBlitCommandEncoder *e) {
        [e copyFromTensor:src sourceOrigin:o sourceDimensions:n toTensor:dst destinationOrigin:p destinationDimensions:m];
    }];
}
- (void)copyFromTensor:(id<MTLTensor>)src sourceOrigin:(MTLTensorExtents *)o sourceDimensions:(MTLTensorExtents *)n
           sourcePlane:(MTLTensorPlaneType)a toTensor:(id<MTLTensor>)dst destinationOrigin:(MTLTensorExtents *)p
 destinationDimensions:(MTLTensorExtents *)m destinationPlane:(MTLTensorPlaneType)b
{
    [self blit:^(xMetalBlitCommandEncoder *e) {
        [e copyFromTensor:src sourceOrigin:o sourceDimensions:n sourcePlane:a toTensor:dst
        destinationOrigin:p destinationDimensions:m destinationPlane:b];
    }];
}
@end

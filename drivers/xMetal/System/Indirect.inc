// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "xMetalResourceID.h"
using xmetal::driver::IndirectCommand;
using xmetal::driver::IndirectBinding;

#if !defined(XMETAL_DRIVER_BUNDLE)
@implementation xMetalDevice (Indirect)
- (id<MTLIndirectCommandBuffer>)newIndirectCommandBufferWithDescriptor:(MTLIndirectCommandBufferDescriptor *)d
                                                      maxCommandCount:(NSUInteger)n options:(MTLResourceOptions)o
{
    return [[xMetalIndirectCommandBuffer alloc] initWithDevice:self descriptor:d count:n options:o];
}
@end
#endif

@implementation xMetalIndirectWork {
    xMetalReplay _replay;
    NSMutableArray *_expanded;
    Session::Batch *_batch;
    IOReturn _error;
    BOOL _maySplit;
}
+ (instancetype)replay:(xMetalReplay)replay
{
    return [self replay:replay maySplit:NO];
}
+ (instancetype)replay:(xMetalReplay)replay maySplit:(BOOL)split
{
    auto w=[xMetalIndirectWork new];
    w->_replay=[replay copy];
    w->_maySplit=split;
    return w;
}
- (BOOL)maySplitBatch { return _maySplit; }
- (BOOL)emitted { return _expanded.count!=0; }
- (void)recordEncoderError:(IOReturn)error { if (!_error) _error=error; }
- (void)recordEncodeError:(IOReturn)error source:(const char *)source
{
    (void)source;
    [self recordEncoderError:error];
}
- (void)recordWork:(id<xMetalRecordedWork>)work error:(IOReturn)error
{
    if (_error) return;
    if (!work || error) { _error=error ?: kIOReturnNoMemory; return; }
    _error=[work appendToBatch:*_batch];
    if (_error) return;
    if (!_expanded) _expanded=[NSMutableArray array];
    [_expanded addObject:work];
}
- (void)boundary { _batch->encoderBoundary(); }
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    _batch=&batch;
    auto error=_replay(self,batch);
    _batch=nullptr;
    // Only a preflight read may request a retry. A partially expanded ICB
    // cannot be replayed from its first command after submitting a prefix.
    if (!error && _error==kXMetalBatchSplitRequired) {
        if (!_maySplit || _expanded.count) return kIOReturnBadArgument;
        _error=kIOReturnSuccess;
        return kXMetalBatchSplitRequired;
    }
    if (error==kXMetalBatchSplitRequired && _expanded.count) return kIOReturnBadArgument;
    return error ?: _error;
}
@end

namespace {
constexpr auto icbMesh=MTLIndirectCommandTypeDrawMeshThreadgroups | MTLIndirectCommandTypeDrawMeshThreads;
constexpr auto icbGraphics=MTLIndirectCommandTypeDraw | MTLIndirectCommandTypeDrawIndexed | icbMesh;
constexpr auto icbCompute=MTLIndirectCommandTypeConcurrentDispatch | MTLIndirectCommandTypeConcurrentDispatchThreads;
void icbRequire(bool valid)
{
    if (!valid) [NSException raise:NSInvalidArgumentException format:@"Invalid xMetal indirect command"];
}
}
@interface xMetalIndirectSlot : NSObject {
@protected
    xMetalIndirectCommandBuffer *_buffer;
    NSUInteger _index;
}
@property(nonatomic,strong) xMetalIndirectCommandBuffer *buffer;
@property(nonatomic) NSUInteger index;
@end
@interface xMetalIndirectRenderCommand : xMetalIndirectSlot @end
@interface xMetalIndirectComputeCommand : xMetalIndirectSlot @end

@implementation xMetalIndirectCommandBuffer {
    uint64_t _traceID;
    std::vector<IndirectCommand> _commands;
    NSMutableIndexSet *_active;
    MTLPurgeableState _purge;
}
#if !defined(XMETAL_DRIVER_BUNDLE)
@synthesize label=_label;
#endif
@synthesize device=_device, resourceOptions=_resourceOptions;
- (instancetype)initWithDevice:(xMetalDevice *)device descriptor:(MTLIndirectCommandBufferDescriptor *)desc
                         count:(NSUInteger)n options:(MTLResourceOptions)options
{
    if (!device || !n || n>device.maxBufferLength/sizeof(IndirectCommand) ||
        ![desc isKindOfClass:MTLIndirectCommandBufferDescriptor.class] ||
        (options & ~(MTLResourceCPUCacheModeWriteCombined|MTLResourceHazardTrackingModeTracked))) return nil;
    if (!(self=[super init])) return nil;
    MTLIndirectCommandBufferDescriptor *d=[desc copy];
    const auto types=[d commandTypes];
    if (!types || ((types&~icbGraphics) && (types&~icbCompute)) ||
        [d supportRayTracing] || ([d supportColorAttachmentMapping] && !(types&icbGraphics)) ||
        [d maxVertexBufferBindCount]>31 || [d maxFragmentBufferBindCount]>31 ||
        [d maxKernelBufferBindCount]>31 || [d maxObjectBufferBindCount]>31 || [d maxMeshBufferBindCount]>31 ||
        [d maxObjectThreadgroupMemoryBindCount]>31 || [d maxKernelThreadgroupMemoryBindCount]>31 ||
        (!(types&icbMesh) && ([d maxObjectThreadgroupMemoryBindCount] || [d maxObjectBufferBindCount] ||
                              [d maxMeshBufferBindCount]))) return nil;
    try { _commands.resize(n); } catch (const std::bad_alloc &) { return nil; }
    _traceID = xMetalNextTraceObjectID();
    _descriptor=d;
    _device=(id)device;
    _resourceOptions=options|MTLResourceHazardTrackingModeTracked;
    _purge=MTLPurgeableStateNonVolatile;
    return self;
}
- (NSUInteger)size { return _commands.size(); }
- (NSUInteger)allocatedSize { return _commands.size()*sizeof(IndirectCommand); }
- (MTLResourceID)gpuResourceID { return xMetalIDForResource((id)_device,self); }
- (MTLResourceOptions)unfilteredResourceOptions { return _resourceOptions; }
- (uint64_t)allocationID { return _traceID; }
- (uint64_t)resourceIndex { return _traceID; }
- (uint64_t)uniqueIdentifier { return _traceID; }
- (uint64_t)gpuHandle { return self.gpuResourceID._impl; }
- (BOOL)isComplete { return YES; }
- (BOOL)isWriteComplete { return YES; }
- (BOOL)isPurgeable { @synchronized (self) { return _purge == MTLPurgeableStateVolatile || _purge == MTLPurgeableStateEmpty; } }
- (void)waitUntilComplete {}
- (BOOL)doesAliasResource:(id<MTLResource>)resource { return resource == (id)self; }
- (BOOL)doesAliasAllResources:(const id<MTLResource> *)resources count:(NSUInteger)count
{
    if (!count) return YES;
    if (!resources) return NO;
    for (NSUInteger i = 0; i < count; ++i) if (resources[i] != (id)self) return NO;
    return YES;
}
- (BOOL)doesAliasAnyResources:(const id<MTLResource> *)resources count:(NSUInteger)count
{
    if (!count || !resources) return NO;
    for (NSUInteger i = 0; i < count; ++i) if (resources[i] == (id)self) return YES;
    return NO;
}
- (MTLStorageMode)storageMode { return MTLStorageModeShared; }
- (MTLCPUCacheMode)cpuCacheMode { return MTLCPUCacheMode(_resourceOptions&MTLResourceCPUCacheModeMask); }
- (MTLHazardTrackingMode)hazardTrackingMode { return MTLHazardTrackingModeTracked; }
- (id<MTLHeap>)heap { return nil; }
- (NSUInteger)heapOffset { return 0; }
- (BOOL)isAliasable { return NO; }
- (void)makeAliasable { icbRequire(false); }
- (kern_return_t)setOwnerWithIdentity:(task_id_token_t)t { return MACH_PORT_VALID(t) ? KERN_NOT_SUPPORTED : KERN_INVALID_ARGUMENT; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state
{
    @synchronized (self) {
        const auto prior=_purge;
        if (state==MTLPurgeableStateEmpty) [self resetWithRange:NSMakeRange(0,self.size)];
        if (state!=MTLPurgeableStateKeepCurrent) _purge=state;
        return prior;
    }
}
- (BOOL)validRange:(NSRange)range
{
    return range.location<=self.size && range.length<=self.size-range.location;
}
- (void)resetWithRange:(NSRange)range
{
    icbRequire([self validRange:range]);
    @synchronized (self) {
        for (NSUInteger i=range.location;i<NSMaxRange(range);++i) _commands[i]={};
        [_active removeIndexesInRange:range];
    }
}
- (xMetalIndirectSlot *)slot:(NSUInteger)i types:(NSUInteger)types
{
    icbRequire(i<self.size && (_descriptor.commandTypes&types));
    xMetalIndirectSlot *slot=types==icbGraphics ? [xMetalIndirectRenderCommand new] : [xMetalIndirectComputeCommand new];
    slot.buffer=self;
    slot.index=i;
    return slot;
}
- (id<MTLIndirectRenderCommand>)indirectRenderCommandAtIndex:(NSUInteger)i { return (id)[self slot:i types:icbGraphics]; }
- (id<MTLIndirectComputeCommand>)indirectComputeCommandAtIndex:(NSUInteger)i { return (id)[self slot:i types:icbCompute]; }
- (IndirectCommand &)edit:(NSUInteger)i
{
    _active=nil;
    return _commands[i];
}
- (void)optimize
{
    @synchronized (self) {
        _active=[NSMutableIndexSet indexSet];
        for (NSUInteger i=0;i<self.size;++i) if (_commands[i].type) [_active addIndex:i];
    }
}
- (IOReturn)copyFrom:(xMetalIndirectCommandBuffer *)source range:(NSRange)range index:(NSUInteger)index
{
    std::vector<IndirectCommand> copy;
    @synchronized (source) {
        try { copy.assign(source->_commands.begin()+range.location,source->_commands.begin()+NSMaxRange(range)); }
        catch (const std::bad_alloc &) { return kIOReturnNoMemory; }
    }
    @synchronized (self) {
        _active=nil;
        std::copy(copy.begin(),copy.end(),_commands.begin()+index);
    }
    return kIOReturnSuccess;
}
- (IOReturn)visit:(NSRange)range compute:(BOOL)compute encode:(void (^)(const IndirectCommand &))encode
{
    if (![self validRange:range] || !(_descriptor.commandTypes&(compute ? icbCompute : icbGraphics)))
        return kIOReturnBadArgument;
    @synchronized (self) {
        auto i=range.location;
        while (i<NSMaxRange(range)) {
            if (_active) i=[_active indexGreaterThanOrEqualToIndex:i];
            if (i>=NSMaxRange(range)) break;
            const auto &c=_commands[i++];
            if (!c.type) continue;
            if (!_descriptor.inheritPipelineState && !c.pipeline) return kIOReturnBadArgument;
            encode(c);
        }
    }
    return kIOReturnSuccess;
}
@end

@implementation xMetalIndirectSlot
- (void)reset { [_buffer resetWithRange:NSMakeRange(_index,1)]; }
- (void)setPipeline:(id)state mask:(NSUInteger)mask
{
    auto d=_buffer.descriptor;
    const auto cls=mask==icbGraphics ? objc_lookUpClass("xMetalRenderPipelineState") : objc_lookUpClass("xMetalComputePipelineState");
    icbRequire((d.commandTypes&mask) && !d.inheritPipelineState && state &&
               object_getClass(state)==cls && [state device]==(id)_buffer.device);
    @synchronized (_buffer) { [_buffer edit:_index].pipeline=state; }
}
- (void)bind:(xMetalBuffer *)buffer offset:(NSUInteger)offset index:(NSUInteger)i
       stage:(NSUInteger)stage stride:(NSUInteger)stride
{
    auto d=_buffer.descriptor;
    auto limit=stage==0 ? d.maxVertexBufferBindCount : stage==1 ? d.maxFragmentBufferBindCount :
        stage==2 ? d.maxKernelBufferBindCount : stage==3 ? d.maxObjectBufferBindCount : d.maxMeshBufferBindCount;
    icbRequire(!d.inheritBuffers && (d.commandTypes&(stage==2 ? icbCompute : icbGraphics)) &&
               i<31 && i<limit && object_getClass(buffer)==xMetalBuffer.class && buffer.device==(id)_buffer.device &&
               offset<buffer.length && !(offset%4) && (stride==MTLAttributeStrideStatic ||
               (d.supportDynamicAttributeStride && stride && stride<4096)));
    @synchronized (_buffer) {
        auto &slot=[_buffer edit:_index];
        auto &entry=stage==3 ? slot.meshInputs().object[i] : stage==4 ? slot.meshInputs().mesh[i] :
            stage==1 ? slot.fragment[i] : slot.first[i];
        entry={buffer,offset,stride};
    }
}
- (void)setBarrier { @synchronized (_buffer) { [_buffer edit:_index].barrier=true; } }
- (void)clearBarrier { @synchronized (_buffer) { [_buffer edit:_index].barrier=false; } }
@end

@implementation xMetalIndirectRenderCommand
- (void)reset { [super reset]; }
- (void)setBarrier { [super setBarrier]; }
- (void)clearBarrier { [super clearBarrier]; }
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)state { [self setPipeline:state mask:icbGraphics]; }
- (void)setDepthStencilState:(id<MTLDepthStencilState>)state
{
    icbRequire(!_buffer.descriptor.inheritDepthStencilState && (!state ||
        (object_getClass(state)==objc_lookUpClass("xMetalDepthStencilState") && state.device==_buffer.device)));
    @synchronized (_buffer) { [_buffer edit:_index].depthStencil=state; }
}
- (void)setDepthBias:(float)bias slopeScale:(float)slope clamp:(float)limit
{
    icbRequire(!_buffer.descriptor.inheritDepthBias && std::isfinite(bias) &&
               std::isfinite(slope) && std::isfinite(limit));
    @synchronized (_buffer) {
        auto &c=[_buffer edit:_index];
        c.bias=bias; c.slope=slope; c.clamp=limit;
    }
}
- (void)setDepthClipMode:(MTLDepthClipMode)value
{
    icbRequire(!_buffer.descriptor.inheritDepthClipMode && value<=MTLDepthClipModeClamp);
    @synchronized (_buffer) { [_buffer edit:_index].clip=value; }
}
- (void)setFrontFacingWinding:(MTLWinding)value
{
    icbRequire(!_buffer.descriptor.inheritFrontFacingWinding && value<=MTLWindingCounterClockwise);
    @synchronized (_buffer) { [_buffer edit:_index].winding=value; }
}
- (void)setCullMode:(MTLCullMode)value
{
    icbRequire(!_buffer.descriptor.inheritCullMode && value<=MTLCullModeBack);
    @synchronized (_buffer) { [_buffer edit:_index].cull=value; }
}
- (void)setTriangleFillMode:(MTLTriangleFillMode)value
{
    icbRequire(!_buffer.descriptor.inheritTriangleFillMode && value<=MTLTriangleFillModeLines);
    @synchronized (_buffer) { [_buffer edit:_index].fill=value; }
}
- (void)setVertexBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i
{ [self bind:(id)b offset:o index:i stage:0 stride:MTLAttributeStrideStatic]; }
- (void)setVertexBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o attributeStride:(NSUInteger)s atIndex:(NSUInteger)i
{ [self bind:(id)b offset:o index:i stage:0 stride:s]; }
- (void)setFragmentBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i
{ [self bind:(id)b offset:o index:i stage:1 stride:MTLAttributeStrideStatic]; }
- (void)setObjectBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i
{ [self bind:(id)b offset:o index:i stage:3 stride:MTLAttributeStrideStatic]; }
- (void)setMeshBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i
{ [self bind:(id)b offset:o index:i stage:4 stride:MTLAttributeStrideStatic]; }
- (void)setObjectThreadgroupMemoryLength:(NSUInteger)n atIndex:(NSUInteger)i
{
    icbRequire(i<_buffer.descriptor.maxObjectThreadgroupMemoryBindCount && n%16==0 &&
               n<=_buffer.device.maxThreadgroupMemoryLength);
    @synchronized (_buffer) { [_buffer edit:_index].meshInputs().memory[i]=n; }
}
- (void)meshCommand:(MTLIndirectCommandType)type grid:(MTLSize)g object:(MTLSize)o mesh:(MTLSize)m
{
    icbRequire(_buffer.descriptor.commandTypes&type);
    @synchronized (_buffer) {
        auto &c=[_buffer edit:_index];
        c.type=type; c.grid=g; c.threads=o; c.meshThreads=m;
    }
}
- (void)drawMeshThreadgroups:(MTLSize)g threadsPerObjectThreadgroup:(MTLSize)o threadsPerMeshThreadgroup:(MTLSize)m
{ [self meshCommand:MTLIndirectCommandTypeDrawMeshThreadgroups grid:g object:o mesh:m]; }
- (void)drawMeshThreads:(MTLSize)g threadsPerObjectThreadgroup:(MTLSize)o threadsPerMeshThreadgroup:(MTLSize)m
{ [self meshCommand:MTLIndirectCommandTypeDrawMeshThreads grid:g object:o mesh:m]; }
- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)start vertexCount:(NSUInteger)count
          instanceCount:(NSUInteger)n baseInstance:(NSUInteger)base
{
    icbRequire(_buffer.descriptor.commandTypes&MTLIndirectCommandTypeDraw);
    @synchronized (_buffer) {
        auto &c=[_buffer edit:_index];
        c.type=MTLIndirectCommandTypeDraw;
        c.primitive=type; c.start=start; c.count=count; c.instances=n; c.base=base;
        c.indices=nil; c.vertex=0;
    }
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)count indexType:(MTLIndexType)indexType
                  indexBuffer:(id<MTLBuffer>)buffer indexBufferOffset:(NSUInteger)offset
                instanceCount:(NSUInteger)n baseVertex:(NSInteger)vertex baseInstance:(NSUInteger)base
{
    icbRequire((_buffer.descriptor.commandTypes&MTLIndirectCommandTypeDrawIndexed) &&
               object_getClass(buffer)==xMetalBuffer.class && [buffer device]==_buffer.device);
    @synchronized (_buffer) {
        auto &c=[_buffer edit:_index];
        c.type=MTLIndirectCommandTypeDrawIndexed;
        c.primitive=type; c.start=offset; c.count=count; c.instances=n; c.base=base;
        c.indices=(id)buffer; c.indexType=indexType; c.vertex=vertex;
    }
}
- (void)drawPatches:(NSUInteger)numberOfPatchControlPoints patchStart:(NSUInteger)patchStart
         patchCount:(NSUInteger)patchCount patchIndexBuffer:(id<MTLBuffer>)patchIndexBuffer
patchIndexBufferOffset:(NSUInteger)patchIndexBufferOffset instanceCount:(NSUInteger)instanceCount
       baseInstance:(NSUInteger)baseInstance tessellationFactorBuffer:(id<MTLBuffer>)buffer
tessellationFactorBufferOffset:(NSUInteger)offset
tessellationFactorBufferInstanceStride:(NSUInteger)instanceStride
{
    (void)numberOfPatchControlPoints; (void)patchStart; (void)patchCount; (void)patchIndexBuffer;
    (void)patchIndexBufferOffset; (void)instanceCount; (void)baseInstance;
    (void)buffer; (void)offset; (void)instanceStride;
    icbRequire(false);
}
- (void)drawIndexedPatches:(NSUInteger)numberOfPatchControlPoints patchStart:(NSUInteger)patchStart
                patchCount:(NSUInteger)patchCount patchIndexBuffer:(id<MTLBuffer>)patchIndexBuffer
    patchIndexBufferOffset:(NSUInteger)patchIndexBufferOffset
   controlPointIndexBuffer:(id<MTLBuffer>)controlPointIndexBuffer
controlPointIndexBufferOffset:(NSUInteger)controlPointIndexBufferOffset instanceCount:(NSUInteger)instanceCount
              baseInstance:(NSUInteger)baseInstance tessellationFactorBuffer:(id<MTLBuffer>)buffer
tessellationFactorBufferOffset:(NSUInteger)offset
tessellationFactorBufferInstanceStride:(NSUInteger)instanceStride
{
    (void)numberOfPatchControlPoints; (void)patchStart; (void)patchCount; (void)patchIndexBuffer;
    (void)patchIndexBufferOffset; (void)controlPointIndexBuffer; (void)controlPointIndexBufferOffset;
    (void)instanceCount; (void)baseInstance; (void)buffer; (void)offset; (void)instanceStride;
    icbRequire(false);
}
@end

@implementation xMetalIndirectComputeCommand
- (void)reset { [super reset]; }
- (void)setBarrier { [super setBarrier]; }
- (void)clearBarrier { [super clearBarrier]; }
- (void)setComputePipelineState:(id<MTLComputePipelineState>)state { [self setPipeline:state mask:icbCompute]; }
- (void)setKernelBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i
{ [self bind:(id)b offset:o index:i stage:2 stride:MTLAttributeStrideStatic]; }
- (void)setKernelBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o attributeStride:(NSUInteger)s atIndex:(NSUInteger)i
{ [self bind:(id)b offset:o index:i stage:2 stride:s]; }
- (void)setThreadgroupMemoryLength:(NSUInteger)n atIndex:(NSUInteger)i
{
    icbRequire(i<_buffer.descriptor.maxKernelThreadgroupMemoryBindCount && n%16==0 &&
               n<=_buffer.device.maxThreadgroupMemoryLength);
    @synchronized (_buffer) { [_buffer edit:_index].threadgroupMemory[i]=n; }
}
- (void)setImageblockWidth:(NSUInteger)w height:(NSUInteger)h
{
    icbRequire(w && h);
    @synchronized (_buffer) { [_buffer edit:_index].imageblock=MTLSizeMake(w,h,1); }
}
- (void)setStageInRegion:(MTLRegion)region
{
    icbRequire(xmetal::driver::stageRegion1D(region));
    @synchronized (_buffer) { [_buffer edit:_index].stageRegion(region); }
}
- (void)dispatch:(MTLIndirectCommandType)type grid:(MTLSize)grid threads:(MTLSize)threads
{
    icbRequire(_buffer.descriptor.commandTypes&type);
    @synchronized (_buffer) {
        auto &c=[_buffer edit:_index];
        c.type=type; c.grid=grid; c.threads=threads;
    }
}
- (void)concurrentDispatchThreads:(MTLSize)grid threadsPerThreadgroup:(MTLSize)threads
{ [self dispatch:MTLIndirectCommandTypeConcurrentDispatchThreads grid:grid threads:threads]; }
- (void)concurrentDispatchThreadgroups:(MTLSize)grid threadsPerThreadgroup:(MTLSize)threads
{ [self dispatch:MTLIndirectCommandTypeConcurrentDispatch grid:grid threads:threads]; }
@end

#include "IndirectBlit.inc"

// SPDX-License-Identifier: BSD-2-Clause-Patent
enum class AccelOp { Build,Refit,Copy,Compact,Size };
constexpr auto updateAll=MTLAccelerationStructureRefitOptionVertexData|MTLAccelerationStructureRefitOptionPerPrimitiveData;
@interface xMetalAccelerationWork : NSObject <xMetalRecordedWork> {
@public
    AccelOp op;
    xMetalDevice *device;
    xMetalAccelerationStructure *source,*target;
    xMetalBuffer *buffer,*upload;
    MTLAccelerationStructureDescriptor *descriptor;
    NSSet *resident;
    MTL4BufferRange range;
    NSUInteger offset,width;
    MTLAccelerationStructureRefitOptions update;
}
@end

@implementation xMetalAccelerationWork
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    using namespace xmetal::bvh;
    try {
        auto valid=[&](xMetalAccelerationStructure *s) {
            return object_getClass(s)==xMetalAccelerationStructure.class && s.device==(id)device && !s.isAliasable &&
                   (!resident || [resident containsObject:s] || (s.heap && [resident containsObject:s.heap]));
        };
        const bool build=op==AccelOp::Build || op==AccelOp::Refit;
        if (resident && (build || op==AccelOp::Size)) buffer=resolve(resident,range,offset);
        if ((op!=AccelOp::Build && !valid(source)) || (op!=AccelOp::Size && !valid(target)) ||
            ((build || op==AccelOp::Size) && (object_getClass(buffer)!=xMetalBuffer.class ||
             buffer.device!=device || buffer.isAliasable || offset>buffer.length))) return kIOReturnBadArgument;
        if (update&~updateAll) return kIOReturnBadArgument;
        if (source && target && !target.heap && (source.heap || source.storageMode!=MTLStorageModePrivate))
            return kIOReturnUnsupported;
        Build context{batch,device,build?buffer.backing:nullptr,target.backing,descriptor,resident,update};
        Header h;
        if (source && !context.header(source,h)) return kIOReturnBadArgument;
        auto make=[&](const void *data,size_t n) {
            upload=[device newBufferWithBytes:data length:n options:MTLResourceStorageModeShared];
            return upload!=nil;
        };
        batch.encoderBoundary();
        if (op==AccelOp::Size) {
            if (!width || offset%width || width>buffer.length-offset || (resident && width>range.length) ||
                (width==4 && h.compacted>UINT32_MAX))
                return kIOReturnBadArgument;
            if (!make(&h.compacted,width)) return kIOReturnNoMemory;
            const Copy size{upload.backing,0,buffer.backing,offset,width};
            return batch.blit(&size,1);
        }
        const auto address=target.backing->gpuAddress();
        if (!build) {
            if (op==AccelOp::Compact) h.size=h.compacted;
            if (source.backing==target.backing || target.size<h.size) return kIOReturnBadArgument;
            h.root=address+(h.root-h.self);
            h.self=address;
            if (!make(&h,sizeof(h))) return kIOReturnNoMemory;
            const Copy copies[]={{upload.backing,0,target.backing,0,sizeof(h)},
                                  {source.backing,sizeof(h),target.backing,sizeof(h),h.compacted-sizeof(h)}};
            return batch.blit(copies,2);
        }
        auto normalized=shape(descriptor);
        const auto plan=sizes(device,normalized);
        const auto scratch=source?plan.refitScratchBufferSize:plan.buildScratchBufferSize;
        if (!scratch || offset%256 || scratch>buffer.length-offset || (resident && scratch>range.length) ||
            target.size<(source?h.size:plan.accelerationStructureSize)) return kIOReturnBadArgument;
        Builder b;
        Header result;
        result.self=address;
        result.size=source?h.size:plan.accelerationStructureSize;
        result.usage=descriptor.usage;
        if ([normalized isKindOfClass:MTLPrimitiveAccelerationStructureDescriptor.class]) {
            if (!context.geometry((id)normalized,result,b)) return kIOReturnBadArgument;
        } else if (!context.instances((id)normalized,b)) return kIOReturnBadArgument;
        if (source && (h.geometryCount!=result.geometryCount || !context.refit(source,h,b)))
            return kIOReturnBadArgument;
        std::vector<uint8_t> bytes;
        if (!b.encode(result,bytes)) return kIOReturnBadArgument;
        if (!make(bytes.data(),bytes.size())) return kIOReturnNoMemory;
        const Copy publish{upload.backing,0,target.backing,0,bytes.size()};
        return batch.blit(&publish,1);
    } catch (const std::bad_alloc &) { return kIOReturnNoMemory; }
}
@end

#if defined(XMETAL_DRIVER_BUNDLE)
@interface xMetalAccelerationStructureCommandEncoder : _MTLCommandEncoder <MTLAccelerationStructureCommandEncoder>
#else
@interface xMetalAccelerationStructureCommandEncoder : NSObject <MTLAccelerationStructureCommandEncoder>
#endif
- (instancetype)initWithCommandBuffer:(xMetalCommandBuffer *)owner;
@end

@implementation xMetalAccelerationStructureCommandEncoder {
    uint64_t _traceID;
    xMetalCommandBuffer *_owner;
    NSMutableArray<NSString *> *_groups;
    NSString *_signpost;
}
#if !defined(XMETAL_DRIVER_BUNDLE)
@synthesize label=_label;
#endif
@synthesize device=_device;
- (instancetype)initWithCommandBuffer:(xMetalCommandBuffer *)owner
{
    if (!owner) return nil;
#if defined(XMETAL_DRIVER_BUNDLE)
    if ((self=[super initWithCommandBuffer:owner])) {
#else
    if ((self=[super init])) {
#endif
        _traceID = xMetalNextTraceObjectID();
        _owner=owner;
        _device=(id)owner.device;
        _groups=[NSMutableArray new];
        [owner beginNativeEncoding];
    }
    return self;
}
- (uint64_t)globalTraceObjectID { return _traceID; }
- (NSUInteger)getType { return 5; }
- (uint64_t)getDriverUniqueID { return _traceID; }
- (id<MTLCommandBuffer>)commandBuffer { return (id<MTLCommandBuffer>)_owner; }
- (void)active { checkState(_owner!=nil,@"Acceleration encoder already ended"); }
- (xMetalAccelerationWork *)record:(AccelOp)op source:(id<MTLAccelerationStructure>)src target:(id<MTLAccelerationStructure>)dst
    descriptor:(MTLAccelerationStructureDescriptor *)desc buffer:(id<MTLBuffer>)buffer
        offset:(NSUInteger)offset width:(NSUInteger)width
{
    [self active];
    auto work=[xMetalAccelerationWork new];
    work->op=op;
    work->device=_owner.device;
    work->source=(id)src;
    work->target=(id)dst;
    work->buffer=(id)buffer;
    work->offset=offset;
    work->width=width;
    work->update=updateAll;
    if ([desc isKindOfClass:MTL4AccelerationStructureDescriptor.class]) [_owner recordEncoderError:kIOReturnBadArgument];
    else work->descriptor=xmetal::bvh::snapshot(desc);
    [_owner recordWork:work error:kIOReturnSuccess];
    return work;
}
- (void)buildAccelerationStructure:(id<MTLAccelerationStructure>)as descriptor:(MTLAccelerationStructureDescriptor *)desc
                     scratchBuffer:(id<MTLBuffer>)scratch scratchBufferOffset:(NSUInteger)off
{
    [self record:AccelOp::Build source:nil target:as descriptor:desc buffer:scratch offset:off width:0];
}
- (void)refitAccelerationStructure:(id<MTLAccelerationStructure>)src descriptor:(MTLAccelerationStructureDescriptor *)desc
                       destination:(id<MTLAccelerationStructure>)dst scratchBuffer:(id<MTLBuffer>)scratch
               scratchBufferOffset:(NSUInteger)off
{
    [self record:AccelOp::Refit source:src target:dst?:src descriptor:desc buffer:scratch offset:off width:0];
}
- (void)refitAccelerationStructure:(id<MTLAccelerationStructure>)src descriptor:(MTLAccelerationStructureDescriptor *)desc
                       destination:(id<MTLAccelerationStructure>)dst scratchBuffer:(id<MTLBuffer>)scratch
               scratchBufferOffset:(NSUInteger)off options:(MTLAccelerationStructureRefitOptions)options
{
    auto work=[self record:AccelOp::Refit source:src target:dst?:src descriptor:desc buffer:scratch offset:off width:0];
    work->update=options;
}
- (void)copyAccelerationStructure:(id<MTLAccelerationStructure>)src toAccelerationStructure:(id<MTLAccelerationStructure>)dst
{
    [self record:AccelOp::Copy source:src target:dst descriptor:nil buffer:nil offset:0 width:0];
}
- (void)copyAndCompactAccelerationStructure:(id<MTLAccelerationStructure>)src toAccelerationStructure:(id<MTLAccelerationStructure>)dst
{
    [self record:AccelOp::Compact source:src target:dst descriptor:nil buffer:nil offset:0 width:0];
}
- (void)writeCompactedAccelerationStructureSize:(id<MTLAccelerationStructure>)src toBuffer:(id<MTLBuffer>)buf
                                         offset:(NSUInteger)offset
{
    [self writeCompactedAccelerationStructureSize:src toBuffer:buf offset:offset sizeDataType:MTLDataTypeUInt];
}
- (void)writeCompactedAccelerationStructureSize:(id<MTLAccelerationStructure>)src toBuffer:(id<MTLBuffer>)buf
                                         offset:(NSUInteger)offset sizeDataType:(MTLDataType)type
{
    [self record:AccelOp::Size source:src target:nil descriptor:nil buffer:buf offset:offset
           width:type==MTLDataTypeUInt?4:type==MTLDataTypeULong?8:0];
}
- (void)endEncoding
{
    [self active];
    if (_groups.count) [_owner recordEncoderError:kIOReturnBadArgument];
    [_owner recordEncoderLabel:self.label];
    [_owner endNativeEncoding];
    _owner=nil;
}
- (void)insertDebugSignpost:(NSString *)s { [self active]; _signpost=[s copy]; [_owner recordSignpost:s]; }
- (void)pushDebugGroup:(NSString *)s { [self active]; [_groups addObject:[s copy]]; }
- (void)popDebugGroup { [self active]; checkState(_groups.count,@"No active group"); [_groups removeLastObject]; }
- (void)updateFence:(id<MTLFence>)f { [self active]; [_owner recordFence:(id)f update:YES]; }
- (void)waitForFence:(id<MTLFence>)f { [self active]; [_owner recordFence:(id)f update:NO]; }
- (void)barrierAfterQueueStages:(MTLStages)after beforeStages:(MTLStages)before
{
    [self active];
    if (after && (before&MTLStageAccelerationStructure)) [_owner recordQueueBarrier];
}
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)usage
{
    [self active];
    if (!usage || (usage&~7u) || r.device!=_device) [_owner recordEncoderError:kIOReturnBadArgument];
    else [_owner trackEncoderResource:r];
}
- (void)useResources:(const id<MTLResource> __unsafe_unretained *)items count:(NSUInteger)n usage:(MTLResourceUsage)usage
{
    [self active];
    if (n && !items) { [_owner recordEncoderError:kIOReturnBadArgument]; return; }
    for (NSUInteger i=0;i<n;++i) [self useResource:items[i] usage:usage];
}
- (void)useHeap:(id<MTLHeap>)heap
{
    [self active];
    if (object_getClass(heap)!=xMetalHeap.class || heap.device!=_device) [_owner recordEncoderError:kIOReturnBadArgument];
    else [_owner trackEncoderResource:heap];
}
- (void)useHeaps:(const id<MTLHeap> __unsafe_unretained *)items count:(NSUInteger)n
{
    [self active];
    if (n && !items) { [_owner recordEncoderError:kIOReturnBadArgument]; return; }
    for (NSUInteger i=0;i<n;++i) [self useHeap:items[i]];
}
- (void)sampleCountersInBuffer:(id<MTLCounterSampleBuffer>)buffer atSampleIndex:(NSUInteger)index withBarrier:(BOOL)barrier
{
    [self active];
    [_owner recordEncoderError:kIOReturnUnsupported];
}
@end

@implementation xMetalCommandBuffer (AccelerationCommands)
- (id<MTLAccelerationStructureCommandEncoder>)accelerationStructureCommandEncoder
{
    if (!self.retainedReferences) return nil;
    return [[xMetalAccelerationStructureCommandEncoder alloc] initWithCommandBuffer:self];
}
- (id<MTLAccelerationStructureCommandEncoder>)accelerationStructureCommandEncoderWithDescriptor:(MTLAccelerationStructurePassDescriptor *)desc
{
    if (!desc) return nil;
    for (unsigned i=0;i<4;++i) if (desc.sampleBufferAttachments[i].sampleBuffer) return nil;
    return [self accelerationStructureCommandEncoder];
}
@end

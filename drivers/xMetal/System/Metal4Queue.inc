// SPDX-License-Identifier: BSD-2-Clause-Patent
@protocol xMetal4FeedbackDelivery <NSObject>
- (void)executeBlocksWithCommitFeedback:(id<MTL4CommitFeedback>)feedback;
@end

@interface MTL4CommitOptions (xMetalDelivery)
- (id<xMetal4FeedbackDelivery>)commitFeedbackDispatch;
@end

@interface xMetal4CommitFeedback : NSObject <MTL4CommitFeedback>
@property (readonly,nonatomic) NSError *error;
@property (readonly,nonatomic) CFTimeInterval GPUStartTime, GPUEndTime;
@end
@implementation xMetal4CommitFeedback
- (instancetype)initWithCompletion:(xMetalCommandBuffer *)cmd
{
    if ((self=[super init])) {
        if (cmd.error) _error=[NSError errorWithDomain:MTL4CommandQueueErrorDomain code:MTL4CommandQueueErrorInternal
                                             userInfo:@{NSUnderlyingErrorKey:cmd.error}];
        _GPUStartTime=cmd.GPUStartTime;
        _GPUEndTime=cmd.GPUEndTime;
    }
    return self;
}
@end

@protocol xMetal4Drawable <MTLDrawable>
- (void)waitOnCommandQueue:(id<MTL4CommandQueue>)queue;
- (void)signalOnCommandQueue:(id<MTL4CommandQueue>)queue;
@end

@interface xMetal4CommandQueue : NSObject
@property (readonly) xMetalDevice *device;
@property (readonly) NSString *label;
@end
@implementation xMetal4CommandQueue {
    uint64_t _traceID;
    xMetalCommandQueue *_queue;
    dispatch_queue_t _feedback;
    NSMutableSet *_sets;
    std::vector<std::shared_ptr<SharedEvents>> _waits;
}
- (instancetype)initWithDevice:(xMetalDevice *)device descriptor:(MTL4CommandQueueDescriptor *)d
{
    if ((self=[super init])) {
        _traceID=xMetalNextTraceObjectID();
        _device=device;
        _label=[d.label copy];
        _queue=[device newCommandQueue];
        if (!_queue) return nil;
        _queue.label=_label;
        _feedback=d.feedbackQueue ?: dispatch_queue_create("org.unixnu.xMetal.feedback",serialQueueAttr());
        if (!_feedback) return nil;
    }
    return self;
}
- (uint64_t)globalTraceObjectID { return _traceID; }
- (void)applyWaits:(xMetalCommandBuffer *)command
{
    // A queue wait covers *all* following work, including signal-only
    // submissions. Discard only observed successes. A failed wait must
    // reach commit feedback instead of silently opening the FIFO.
    _waits.erase(std::remove_if(_waits.begin(), _waits.end(), [](const auto &wait) {
        return wait->status.load(std::memory_order_acquire) == kIOReturnSuccess;
    }), _waits.end());
    for (const auto &wait : _waits) [command requireEvent:wait];
}
- (void)commit:(const id<MTL4CommandBuffer> __unsafe_unretained *)buffers count:(NSUInteger)count
{
    [self commit:buffers count:count options:nil];
}
- (void)commit:(const id<MTL4CommandBuffer> __unsafe_unretained *)buffers count:(NSUInteger)count
       options:(MTL4CommitOptions *)options
{
    require4(buffers && count,@"Missing Metal 4 command buffers");
    id<xMetal4FeedbackDelivery> delivery=nil;
    if (options) {
        require4([options isKindOfClass:MTL4CommitOptions.class] &&
                 [options respondsToSelector:@selector(commitFeedbackDispatch)],@"Unsupported feedback options");
        delivery=[options commitFeedbackDispatch];
        require4(!delivery || [delivery respondsToSelector:@selector(executeBlocksWithCommitFeedback:)],
                 @"Unsupported feedback delivery");
    }
    @synchronized (self) {
        auto cmd=[_queue commandBuffer];
        require4(cmd!=nil,@"Unable to acquire native queue slot");
        [self applyWaits:cmd];
        auto leases=[NSMutableArray arrayWithCapacity:count];
        auto feedback=_feedback;
        @try {
            Metal4Replay replay;
            for (NSUInteger i=0;i<count;++i) {
                auto b=(xMetal4CommandBuffer *)buffers[i];
                require4(object_getClass(b)==xMetal4CommandBuffer.class,@"Foreign Metal 4 command buffer");
                if (!i) cmd.label=b.label;
                [b encode:cmd sets:_sets leases:leases replay:replay first:!i last:i+1==count];
            }
            [cmd addCompletedHandler:^(xMetalCommandBuffer *done) {
                for (xMetal4CommandAllocator *a in leases) [a retire];
                if (delivery) {
                    auto result=[[xMetal4CommitFeedback alloc] initWithCompletion:done];
                    dispatch_async(feedback,^{ [delivery executeBlocksWithCommitFeedback:result]; });
                }
            }];
            [cmd commit];
        } @catch (NSException *exception) {
            for (xMetal4CommandAllocator *a in leases) [a retire];
            @throw;
        }
    }
}
- (void)signalEvent:(id<MTLEvent>)event value:(uint64_t)value
{
    @synchronized (self) {
        auto cmd=[_queue commandBuffer];
        require4(cmd!=nil && event,@"Invalid Metal 4 event signal");
        [self applyWaits:cmd];
        [cmd encodeSignalEvent:event value:value];
        [cmd commit];
    }
}
- (void)waitForEvent:(id<MTLEvent>)event value:(uint64_t)value
{
    @synchronized (self) {
        require4(event!=nil,@"Invalid Metal 4 event wait");
        const bool valid = object_getClass(event) == xMetalQueueEvent.class ?
            (id)event.device == _device : [event conformsToProtocol:@protocol(MTLSharedEvent)];
        try { _waits.push_back(SharedEvents::arm(valid ? event : nil, value, true)); }
        catch (const std::bad_alloc &) { require4(false,@"Unable to record Metal 4 event wait"); }
    }
}
- (id<xMetal4Drawable>)drawable:(id<MTLDrawable>)frame forAction:(SEL)action
{
    require4([frame conformsToProtocol:@protocol(MTLDrawable)] && [frame respondsToSelector:action],
             @"Drawable does not provide queue synchronization");
    if ([frame conformsToProtocol:@protocol(CAMetalDrawable)]) {
        id texture=[(id<CAMetalDrawable>)frame texture];
        require4(object_getClass(texture)==xMetalTexture.class && [(xMetalTexture *)texture device]==_device,
                 @"Foreign drawable");
    }
    return (id)frame;
}
- (void)waitForDrawable:(id<MTLDrawable>)drawable
{
    [[self drawable:drawable forAction:@selector(waitOnCommandQueue:)] waitOnCommandQueue:(id)self];
}
- (void)signalDrawable:(id<MTLDrawable>)drawable
{
    static char signaled;
    auto frame=[self drawable:drawable forAction:@selector(signalOnCommandQueue:)];
    @synchronized (frame) {
        require4(!objc_getAssociatedObject(frame,&signaled) && !frame.presentedTime,@"Drawable already signaled or presented");
        objc_setAssociatedObject(frame,&signaled,@YES,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    @try { [frame signalOnCommandQueue:(id)self]; }
    @catch (NSException *) {
        @synchronized (frame) { objc_setAssociatedObject(frame,&signaled,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
        @throw;
    }
}
- (void)addResidencySet:(id<MTLResidencySet>)set
{
    __unsafe_unretained id<MTLResidencySet> r=set;
    [self addResidencySets:&r count:1];
}
- (void)removeResidencySet:(id<MTLResidencySet>)set
{
    __unsafe_unretained id<MTLResidencySet> r=set;
    [self removeResidencySets:&r count:1];
}
- (void)addResidencySets:(const id<MTLResidencySet> __unsafe_unretained *)values count:(NSUInteger)n
{
    @synchronized (self) {
        editResidency(_sets,_device,values,n,true);
        [_queue addResidencySets:values count:n];
    }
}
- (void)removeResidencySets:(const id<MTLResidencySet> __unsafe_unretained *)values count:(NSUInteger)n
{
    @synchronized (self) {
        editResidency(_sets,_device,values,n,false);
        [_queue removeResidencySets:values count:n];
    }
}
@end

@implementation xMetalDevice (Metal4)
- (id<MTL4ArgumentTable>)newArgumentTableWithDescriptor:(MTL4ArgumentTableDescriptor *)descriptor
                                                  error:(NSError **)error
{
    if (error) *error=nil;
    MTL4ArgumentTableDescriptor *d=[descriptor isKindOfClass:MTL4ArgumentTableDescriptor.class] ? [descriptor copy] : nil;
    if (!d || d.maxBufferBindCount>31 || d.maxTextureBindCount>128 || d.maxSamplerStateBindCount>16)
        return error4(error,@"Metal 4 argument table exceeds binding limits");
    return [[xMetal4ArgumentTable alloc] initWithDevice:self descriptor:d];
}
- (id<MTL4CommandAllocator>)newCommandAllocator
{
    return [self newCommandAllocatorWithDescriptor:[MTL4CommandAllocatorDescriptor new] error:nullptr];
}
- (id<MTL4CommandAllocator>)newCommandAllocatorWithDescriptor:(MTL4CommandAllocatorDescriptor *)descriptor
                                                       error:(NSError **)error
{
    if (error) *error=nil;
    if (![descriptor isKindOfClass:MTL4CommandAllocatorDescriptor.class])
        return error4(error,@"Invalid Metal 4 allocator descriptor");
    return [[xMetal4CommandAllocator alloc] initWithDevice:self label:descriptor.label] ?:
        error4(error,@"Metal 4 allocator creation failed",MTL4CommandQueueErrorOutOfMemory);
}
- (id<MTL4CommandBuffer>)newCommandBuffer
{
    return (id)[[xMetal4CommandBuffer alloc] initWithDevice:self];
}
- (id<MTL4CommandQueue>)newMTL4CommandQueue
{
    return [self newMTL4CommandQueueWithDescriptor:[MTL4CommandQueueDescriptor new] error:nullptr];
}
- (id<MTL4CommandQueue>)newMTL4CommandQueueWithDescriptor:(MTL4CommandQueueDescriptor *)descriptor
                                                   error:(NSError **)error
{
    if (error) *error=nil;
    if (![descriptor isKindOfClass:MTL4CommandQueueDescriptor.class])
        return error4(error,@"Invalid Metal 4 queue descriptor");
    return (id)[[xMetal4CommandQueue alloc] initWithDevice:self descriptor:descriptor] ?:
        error4(error,@"Metal 4 queue creation failed",MTL4CommandQueueErrorOutOfMemory);
}
@end
